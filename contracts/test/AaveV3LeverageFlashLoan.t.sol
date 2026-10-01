// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../AaveV3LeverageFlashLoan.sol";

interface Vm {
    function prank(address sender) external;

    function expectRevert() external;

    function chainId(uint256 newChainId) external;

    function warp(uint256 newTimestamp) external;
}

contract MockToken is IERC20Leverage {
    mapping(address => uint256) public override balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(
        address spender,
        uint256 amount
    ) external override returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool) {
        uint256 currentAllowance = allowance[from][msg.sender];
        require(currentAllowance >= amount, "allowance");
        if (currentAllowance != type(uint256).max) {
            allowance[from][msg.sender] = currentAllowance - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) private {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

interface IFlashLoanReceiverMock {
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address initiator,
        bytes calldata params
    ) external returns (bool);
}

contract MockAavePool is IAaveV3PoolLeverage {
    Vm private constant vm = Vm(
        address(uint160(uint256(keccak256("hevm cheat code"))))
    );

    mapping(address => uint256) public collateral;
    mapping(address => uint256) public debt;
    mapping(address => mapping(address => uint256)) public delegation;
    uint256 public callbackTimeAdvance;

    function setInitialCollateral(address account, uint256 amount) external {
        collateral[account] = amount;
    }

    function approveDelegation(
        address account,
        address delegatee,
        uint256 amount
    ) external {
        delegation[account][delegatee] = amount;
    }

    function setCallbackTimeAdvance(uint256 secondsToAdvance) external {
        callbackTimeAdvance = secondsToAdvance;
    }

    function flashLoan(
        address receiverAddress,
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata interestRateModes,
        address onBehalfOf,
        bytes calldata params,
        uint16
    ) external override {
        require(assets.length == 1 && amounts.length == 1, "one asset only");
        require(interestRateModes.length == 1, "one mode only");
        require(interestRateModes[0] == 2, "variable mode only");

        require(
            MockToken(assets[0]).transfer(receiverAddress, amounts[0]),
            "loan transfer"
        );

        if (callbackTimeAdvance != 0) {
            vm.warp(block.timestamp + callbackTimeAdvance);
        }

        uint256[] memory premiums = new uint256[](1);
        require(
            IFlashLoanReceiverMock(receiverAddress).executeOperation(
                assets,
                amounts,
                premiums,
                msg.sender,
                params
            ),
            "callback"
        );

        uint256 approvedAmount = delegation[onBehalfOf][msg.sender];
        require(approvedAmount >= amounts[0], "insufficient delegation");
        delegation[onBehalfOf][msg.sender] = approvedAmount - amounts[0];
        debt[onBehalfOf] += amounts[0];

        (,,,,, uint256 healthFactor) = getUserAccountData(onBehalfOf);
        require(healthFactor >= 1e18, "liquidatable position");
    }

    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16
    ) external override {
        require(
            MockToken(asset).transferFrom(msg.sender, address(this), amount),
            "supply transfer"
        );
        collateral[onBehalfOf] += amount;
    }

    function getUserAccountData(
        address user
    )
        public
        view
        override
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        )
    {
        totalCollateralBase = collateral[user];
        totalDebtBase = debt[user];
        availableBorrowsBase = collateral[user] > debt[user]
            ? collateral[user] - debt[user]
            : 0;
        currentLiquidationThreshold = 8_000;
        ltv = 7_500;
        healthFactor = debt[user] == 0
            ? type(uint256).max
            : (collateral[user] * 8e17) / debt[user];
    }
}

contract MockUniswapV3Router is IUniswapV3SwapRouterLeverage {
    MockToken public immutable inputToken;
    MockToken public immutable outputToken;
    uint256 public rateNumerator = 2;
    uint256 public rateDenominator = 1;

    constructor(MockToken inputToken_, MockToken outputToken_) {
        inputToken = inputToken_;
        outputToken = outputToken_;
    }

    function setRate(uint256 numerator, uint256 denominator) external {
        rateNumerator = numerator;
        rateDenominator = denominator;
    }

    function exactInput(
        ExactInputParams calldata params
    ) external payable override returns (uint256 amountOut) {
        require(
            inputToken.transferFrom(msg.sender, address(this), params.amountIn),
            "input transfer"
        );

        amountOut = (params.amountIn * rateNumerator) / rateDenominator;
        require(amountOut >= params.amountOutMinimum, "slippage");
        outputToken.mint(params.recipient, amountOut);
    }
}

contract AaveV3LeverageFlashLoanTest {
    Vm private constant vm = Vm(
        address(uint160(uint256(keccak256("hevm cheat code"))))
    );
    address private constant ACCOUNT = address(0xA11CE);

    MockToken private debtAsset;
    MockToken private collateralAsset;
    MockAavePool private pool;
    MockUniswapV3Router private router;
    AaveV3LeverageFlashLoan private leverage;

    function setUp() public {
        vm.chainId(11_155_111);
        debtAsset = new MockToken();
        collateralAsset = new MockToken();
        pool = new MockAavePool();
        router = new MockUniswapV3Router(debtAsset, collateralAsset);
        leverage = new AaveV3LeverageFlashLoan(
            address(pool),
            address(router)
        );

        debtAsset.mint(address(pool), 1_000_000 ether);
        pool.setInitialCollateral(ACCOUNT, 1_000 ether);
        pool.approveDelegation(
            ACCOUNT,
            address(leverage),
            1_000_000 ether
        );
    }

    function testAddsCollateralAndLeavesVariableDebt() public {
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();

        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);

        _assertEq(pool.debt(ACCOUNT), 100 ether);
        _assertEq(pool.collateral(ACCOUNT), 1_200 ether);
        _assertEq(
            debtAsset.allowance(address(leverage), address(router)),
            0
        );
        _assertEq(
            collateralAsset.allowance(address(leverage), address(pool)),
            0
        );
    }

    function testConstructorRejectsNonSepoliaChain() public {
        vm.chainId(1);

        vm.expectRevert();
        new AaveV3LeverageFlashLoan(address(pool), address(router));
    }

    function testRevertsWithoutCreditDelegation() public {
        pool.approveDelegation(ACCOUNT, address(leverage), 0);
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function testRevertsWhenDeadlineHasPassed() public {
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();
        request.deadline = block.timestamp - 1;

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function testRevertsWhenDeadlineExpiresBeforeFlashLoanCallback() public {
        pool.setCallbackTimeAdvance(61);
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function testRevertsWhenSwapOutputMissesMinimum() public {
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();
        request.minCollateralOut = 201 ether;

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function testRevertsWhenHealthFactorIsBelowRequestedMinimum() public {
        pool.setInitialCollateral(ACCOUNT, 50 ether);
        router.setRate(1, 1);
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();
        request.minCollateralOut = 100 ether;

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function testRejectsPathWithWrongEndpoints() public {
        AaveV3LeverageFlashLoan.LeverageRequest memory request = _request();
        request.path = abi.encodePacked(
            address(collateralAsset),
            uint24(3_000),
            address(debtAsset)
        );

        vm.expectRevert();
        vm.prank(ACCOUNT);
        leverage.increaseLeverage(request);
    }

    function _request()
        private
        view
        returns (AaveV3LeverageFlashLoan.LeverageRequest memory request)
    {
        request = AaveV3LeverageFlashLoan.LeverageRequest({
            debtAsset: address(debtAsset),
            collateralAsset: address(collateralAsset),
            flashLoanAmount: 100 ether,
            minCollateralOut: 200 ether,
            minHealthFactor: 1.5e18,
            deadline: block.timestamp + 1 minutes,
            path: abi.encodePacked(
                address(debtAsset),
                uint24(3_000),
                address(collateralAsset)
            )
        });
    }

    function _assertEq(uint256 actual, uint256 expected) private pure {
        require(actual == expected, "values differ");
    }
}