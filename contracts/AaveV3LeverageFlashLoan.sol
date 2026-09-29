// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20Leverage {
    function balanceOf(address account) external view returns (uint256);

    function approve(address spender, uint256 amount) external returns (bool);
}

interface IAaveV3PoolLeverage {
    function flashLoan(
        address receiverAddress,
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata interestRateModes,
        address onBehalfOf,
        bytes calldata params,
        uint16 referralCode
    ) external;

    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 referralCode
    ) external;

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

interface IUniswapV3SwapRouterLeverage {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(
        ExactInputParams calldata params
    ) external payable returns (uint256 amountOut);
}

/// @notice Testnet prototype: adds swapped collateral to the caller's Aave V3
/// position, then asks Aave to open the borrowed asset as variable-rate debt.
/// @dev This contract is not audited and must not be used with real funds.
contract AaveV3LeverageFlashLoan {
    uint256 public constant VARIABLE_RATE_MODE = 2;
    uint256 public constant MIN_TARGET_HEALTH_FACTOR = 1.5e18;
    uint256 public constant MAX_DEADLINE_WINDOW = 5 minutes;

    struct LeverageRequest {
        address debtAsset;
        address collateralAsset;
        uint256 flashLoanAmount;
        uint256 minCollateralOut;
        uint256 minHealthFactor;
        uint256 deadline;
        bytes path;
    }

    struct LeverageParams {
        address account;
        address debtAsset;
        address collateralAsset;
        uint256 flashLoanAmount;
        uint256 minCollateralOut;
        uint256 minHealthFactor;
        uint256 deadline;
        bytes path;
    }

    IAaveV3PoolLeverage public immutable aavePool;
    IUniswapV3SwapRouterLeverage public immutable swapRouter;

    bool private flashLoanActive;
    address private activeAccount;
    bytes32 private activeParamsHash;
    uint256 private callbackCollateralOut;

    error InvalidAddress();
    error InvalidAmount();
    error InvalidHealthFactor();
    error InvalidDeadline();
    error InvalidSwapPath();
    error SameAssetNotSupported();
    error FlashLoanCallbackRejected();
    error UnexpectedFlashLoanData();
    error SwapOutputTooLow(uint256 actual, uint256 minimum);
    error SwapBalanceMismatch(uint256 returnedAmount, uint256 receivedAmount);
    error HealthFactorTooLow(uint256 actual, uint256 minimum);
    error TokenApprovalFailed(address token);

    event LeveragedPositionAdded(
        address indexed account,
        address indexed debtAsset,
        address indexed collateralAsset,
        uint256 debtAmount,
        uint256 collateralAdded,
        uint256 healthFactor
    );

    constructor(address aavePoolAddress, address swapRouterAddress) {
        if (
            aavePoolAddress == address(0) ||
            swapRouterAddress == address(0) ||
            aavePoolAddress.code.length == 0 ||
            swapRouterAddress.code.length == 0
        ) {
            revert InvalidAddress();
        }

        aavePool = IAaveV3PoolLeverage(aavePoolAddress);
        swapRouter = IUniswapV3SwapRouterLeverage(swapRouterAddress);
    }

    /// @notice Adds collateral to the caller's existing Aave V3 position.
    /// @dev The caller must have delegated enough variable borrowing power to
    /// this contract on the debt asset's variable debt token.
    /// @param debtAsset The asset borrowed from Aave and left as variable debt.
    /// @param collateralAsset The asset bought and supplied as collateral.
    /// @param flashLoanAmount Amount borrowed from Aave.
    /// @param minCollateralOut Minimum collateral tokens accepted from the swap.
    /// @param minHealthFactor Required post-transaction health factor, in 1e18 units.
    /// @param deadline Short expiry for the Uniswap V3 swap.
    /// @param swapPath Uniswap V3 encoded path from debtAsset to collateralAsset.
    function increaseLeverage(LeverageRequest calldata input) external {
        if (flashLoanActive) revert FlashLoanCallbackRejected();
        if (
            input.debtAsset == address(0) ||
            input.collateralAsset == address(0)
        ) {
            revert InvalidAddress();
        }
        if (input.debtAsset == input.collateralAsset) {
            revert SameAssetNotSupported();
        }
        if (input.flashLoanAmount == 0 || input.minCollateralOut == 0) {
            revert InvalidAmount();
        }
        if (input.minHealthFactor < MIN_TARGET_HEALTH_FACTOR) {
            revert InvalidHealthFactor();
        }
        if (
            input.deadline < block.timestamp ||
            input.deadline - block.timestamp > MAX_DEADLINE_WINDOW
        ) {
            revert InvalidDeadline();
        }

        bytes memory path = input.path;
        _validatePath(path, input.debtAsset, input.collateralAsset);

        LeverageParams memory request = LeverageParams({
            account: msg.sender,
            debtAsset: input.debtAsset,
            collateralAsset: input.collateralAsset,
            flashLoanAmount: input.flashLoanAmount,
            minCollateralOut: input.minCollateralOut,
            minHealthFactor: input.minHealthFactor,
            deadline: input.deadline,
            path: path
        });
        _startFlashLoan(request);
    }

    function _startFlashLoan(LeverageParams memory request) private {
        bytes memory params = abi.encode(request);

        flashLoanActive = true;
        activeAccount = request.account;
        activeParamsHash = keccak256(params);
        callbackCollateralOut = 0;

        address[] memory assets = new address[](1);
        assets[0] = request.debtAsset;

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = request.flashLoanAmount;

        // Aave mode 2 converts this flash loan into variable-rate debt for
        // msg.sender after executeOperation returns.
        uint256[] memory interestRateModes = new uint256[](1);
        interestRateModes[0] = VARIABLE_RATE_MODE;

        aavePool.flashLoan(
            address(this),
            assets,
            amounts,
            interestRateModes,
            request.account,
            params,
            0
        );

        (,,,,, uint256 healthFactor) = aavePool.getUserAccountData(
            request.account
        );
        if (healthFactor < request.minHealthFactor) {
            revert HealthFactorTooLow(
                healthFactor,
                request.minHealthFactor
            );
        }

        emit LeveragedPositionAdded(
            request.account,
            request.debtAsset,
            request.collateralAsset,
            request.flashLoanAmount,
            callbackCollateralOut,
            healthFactor
        );

        flashLoanActive = false;
        activeAccount = address(0);
        activeParamsHash = bytes32(0);
        callbackCollateralOut = 0;
    }

    /// @notice Aave V3 flash-loan callback.
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address initiator,
        bytes calldata params
    ) external returns (bool) {
        if (
            msg.sender != address(aavePool) ||
            initiator != address(this) ||
            !flashLoanActive ||
            keccak256(params) != activeParamsHash
        ) {
            revert FlashLoanCallbackRejected();
        }
        if (assets.length != 1 || amounts.length != 1 || premiums.length != 1) {
            revert UnexpectedFlashLoanData();
        }

        LeverageParams memory request = abi.decode(params, (LeverageParams));

        if (
            request.account != activeAccount ||
            assets[0] != request.debtAsset ||
            amounts[0] != request.flashLoanAmount
        ) {
            revert UnexpectedFlashLoanData();
        }
        _executeLeverageCallback(request);
        return true;
    }

    function _executeLeverageCallback(
        LeverageParams memory request
    ) private {
        _validatePath(
            request.path,
            request.debtAsset,
            request.collateralAsset
        );

        uint256 collateralBalanceBefore = IERC20Leverage(
            request.collateralAsset
        )
            .balanceOf(address(this));

        _setApproval(
            request.debtAsset,
            address(swapRouter),
            request.flashLoanAmount
        );
        uint256 routerReportedOut = swapRouter.exactInput(
            IUniswapV3SwapRouterLeverage.ExactInputParams({
                path: request.path,
                recipient: address(this),
                deadline: request.deadline,
                amountIn: request.flashLoanAmount,
                amountOutMinimum: request.minCollateralOut
            })
        );
        _setApproval(request.debtAsset, address(swapRouter), 0);

        uint256 collateralBalanceAfter = IERC20Leverage(
            request.collateralAsset
        )
            .balanceOf(address(this));
        if (collateralBalanceAfter < collateralBalanceBefore) {
            revert SwapBalanceMismatch(routerReportedOut, 0);
        }
        uint256 collateralReceived = collateralBalanceAfter - collateralBalanceBefore;
        if (routerReportedOut != collateralReceived) {
            revert SwapBalanceMismatch(routerReportedOut, collateralReceived);
        }
        if (collateralReceived < request.minCollateralOut) {
            revert SwapOutputTooLow(
                collateralReceived,
                request.minCollateralOut
            );
        }

        _setApproval(
            request.collateralAsset,
            address(aavePool),
            collateralReceived
        );
        aavePool.supply(
            request.collateralAsset,
            collateralReceived,
            request.account,
            0
        );
        _setApproval(request.collateralAsset, address(aavePool), 0);

        callbackCollateralOut = collateralReceived;
    }

    function _validatePath(
        bytes memory path,
        address expectedInput,
        address expectedOutput
    ) private pure {
        // Uniswap V3 path: 20-byte token + one or more (3-byte fee, 20-byte token) hops.
        if (path.length < 43 || (path.length - 20) % 23 != 0) {
            revert InvalidSwapPath();
        }

        address firstToken;
        address lastToken;
        assembly {
            firstToken := shr(96, mload(add(path, 32)))
            lastToken := shr(
                96,
                mload(add(add(path, 32), sub(mload(path), 20)))
            )
        }

        if (firstToken != expectedInput || lastToken != expectedOutput) {
            revert InvalidSwapPath();
        }
    }

    function _setApproval(
        address token,
        address spender,
        uint256 amount
    ) private {
        _callOptionalReturn(
            token,
            abi.encodeWithSelector(IERC20Leverage.approve.selector, spender, 0)
        );
        if (amount != 0) {
            _callOptionalReturn(
                token,
                abi.encodeWithSelector(
                    IERC20Leverage.approve.selector,
                    spender,
                    amount
                )
            );
        }
    }

    function _callOptionalReturn(address token, bytes memory callData) private {
        (bool success, bytes memory returnData) = token.call(callData);
        if (
            !success ||
            (returnData.length != 0 &&
                (returnData.length < 32 || !abi.decode(returnData, (bool))))
        ) {
            revert TokenApprovalFailed(token);
        }
    }
}