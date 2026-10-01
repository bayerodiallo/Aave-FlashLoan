// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../AaveV3LeverageFlashLoan.sol";

interface VmSepolia {
    function createSelectFork(
        string calldata url,
        uint256 blockNumber
    ) external returns (uint256 forkId);

    function envString(string calldata name) external returns (string memory);

    function prank(address sender) external;

    function expectRevert() external;
}

interface IERC20Sepolia {
    function balanceOf(address account) external view returns (uint256);
}

interface IVariableDebtTokenSepolia is IERC20Sepolia {
    function approveDelegation(address delegatee, uint256 amount) external;
}

interface IAavePoolSepolia {
    function getUserAccountData(
        address user
    )
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );
}

/// @notice Historical Sepolia fork regression test for the deployed SwapRouter02.
/// @dev Forks the block immediately before the documented successful test-wallet
/// transaction. No private key or broadcast transaction is used.
contract AaveV3LeverageFlashLoanSepoliaTest {
    VmSepolia private constant vm = VmSepolia(
        address(uint160(uint256(keccak256("hevm cheat code"))))
    );

    uint256 private constant FORK_BLOCK = 11_820_820;
    address private constant TEST_ACCOUNT =
        0xCc57e262D591d9d93cCaffF1fC65d01a753dD82d;
    address private constant AAVE_POOL =
        0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951;
    address private constant DAI =
        0xFF34B3d4Aee8ddCd6F9AFFFB6Fe49bD371b8a357;
    address private constant LINK =
        0xf8Fb3713D459D7C1018BD0A49D19b4C44290EBE5;
    address private constant DAI_VARIABLE_DEBT =
        0x22675C506A8FC26447aFFfa33640f6af5d4D4cF0;
    address private constant A_LINK =
        0x3FfAf50D4F4E96eB78f2407c090b72e86eCaed24;
    address private constant SWAP_ROUTER_02 =
        0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E;

    uint256 private constant LOAN_AMOUNT = 1 ether;
    uint256 private constant MIN_OUTPUT = 0.3 ether;
    uint256 private constant MIN_HEALTH_FACTOR = 1.5e18;

    AaveV3LeverageFlashLoan private leverage;
    IAavePoolSepolia private aavePool;
    IVariableDebtTokenSepolia private variableDebtToken;
    IERC20Sepolia private aLinkToken;

    function setUp() public {
        vm.createSelectFork(
            vm.envString("SEPOLIA_RPC_URL"),
            FORK_BLOCK
        );

        aavePool = IAavePoolSepolia(AAVE_POOL);
        variableDebtToken = IVariableDebtTokenSepolia(DAI_VARIABLE_DEBT);
        aLinkToken = IERC20Sepolia(A_LINK);

        require(AAVE_POOL.code.length != 0, "Aave Pool missing at fork block");
        require(
            SWAP_ROUTER_02.code.length != 0,
            "SwapRouter02 missing at fork block"
        );
        require(
            IERC20Sepolia(DAI).balanceOf(AAVE_POOL) >= LOAN_AMOUNT,
            "Insufficient DAI flash liquidity"
        );
        require(
            aLinkToken.balanceOf(TEST_ACCOUNT) != 0,
            "Test wallet has no supplied LINK collateral"
        );

        leverage = new AaveV3LeverageFlashLoan(AAVE_POOL, SWAP_ROUTER_02);
    }

    function testRealSwapRouter02RouteAndAavePositionAccounting() public {
        uint256 collateralBefore = aLinkToken.balanceOf(TEST_ACCOUNT);
        uint256 debtBefore = variableDebtToken.balanceOf(TEST_ACCOUNT);
        (,,,,, uint256 healthFactorBefore) = aavePool.getUserAccountData(
            TEST_ACCOUNT
        );

        vm.prank(TEST_ACCOUNT);
        variableDebtToken.approveDelegation(address(leverage), LOAN_AMOUNT);

        // This minimum is above the documented route quote. It must revert on
        // the real DAI/LINK 500-fee pool before the valid request is attempted.
        AaveV3LeverageFlashLoan.LeverageRequest memory tooMuchOutput = _request(
            0.5 ether
        );
        vm.expectRevert();
        vm.prank(TEST_ACCOUNT);
        leverage.increaseLeverage(tooMuchOutput);

        AaveV3LeverageFlashLoan.LeverageRequest memory validRequest = _request(
            MIN_OUTPUT
        );
        vm.prank(TEST_ACCOUNT);
        leverage.increaseLeverage(validRequest);

        uint256 collateralAfter = aLinkToken.balanceOf(TEST_ACCOUNT);
        uint256 debtAfter = variableDebtToken.balanceOf(TEST_ACCOUNT);
        (,,,,, uint256 healthFactorAfter) = aavePool.getUserAccountData(
            TEST_ACCOUNT
        );

        require(
            collateralAfter >= collateralBefore + MIN_OUTPUT,
            "Minimum LINK output was not supplied as collateral"
        );
        require(
            debtAfter >= debtBefore + LOAN_AMOUNT,
            "Variable DAI debt did not increase by the flash-loan amount"
        );
        require(
            healthFactorBefore >= MIN_HEALTH_FACTOR,
            "Test wallet health factor is unsafe before the swap"
        );
        require(
            healthFactorAfter >= MIN_HEALTH_FACTOR,
            "Resulting health factor is below the requested minimum"
        );
    }

    function _request(
        uint256 minOutput
    )
        private
        view
        returns (AaveV3LeverageFlashLoan.LeverageRequest memory request)
    {
        request = AaveV3LeverageFlashLoan.LeverageRequest({
            debtAsset: DAI,
            collateralAsset: LINK,
            flashLoanAmount: LOAN_AMOUNT,
            minCollateralOut: minOutput,
            minHealthFactor: MIN_HEALTH_FACTOR,
            deadline: block.timestamp + 1 minutes,
            path: abi.encodePacked(DAI, uint24(500), LINK)
        });
    }
}