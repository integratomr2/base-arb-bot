// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface IMorpho {
    struct MarketParams {
        address loanToken;
        address collateralToken;
        address oracle;
        address irm;
        uint256 lltv;
    }
    function liquidate(
        MarketParams memory marketParams,
        address borrower,
        uint256 seizedAssets,
        uint256 repaidShares,
        bytes calldata data
    ) external returns (uint256, uint256);
}

interface IMorphoLiquidateCallback {
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external;
}

interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    function exactInputSingle(ExactInputSingleParams calldata params) external returns (uint256 amountOut);
}

interface IBalancerVault {
    function flashLoan(
        address recipient,
        address[] memory tokens,
        uint256[] memory amounts,
        bytes memory userData
    ) external;
}

interface IMToken is IERC20 {
    function liquidateBorrow(address borrower, uint256 repayAmount, address mTokenCollateral) external returns (uint256);
    function redeem(uint256 redeemTokens) external returns (uint256);
    function underlying() external view returns (address);
}

interface IAavePool {
    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;
}

contract FlashLiquidationExecutor is IMorphoLiquidateCallback {
    address public immutable owner;
    address public immutable morpho; // Morpho Blue or Longbow Core
    address public immutable swapRouter; // Uniswap V3 / Aerodrome router
    address public immutable balancerVault; // 0% Balancer flash loan vault

    modifier onlyOwner() {
        require(msg.sender == owner, "NOT_OWNER");
        _;
    }

    constructor(
        address _owner,
        address _morpho,
        address _swapRouter,
        address _balancerVault
    ) {
        owner = _owner;
        morpho = _morpho;
        swapRouter = _swapRouter;
        balancerVault = _balancerVault;
    }

    // 1. MORPHO BLUE & LONGBOW FLASH LIQUIDATION
    // Morpho's liquidate() natively flash-seizes collateral before calling onMorphoLiquidate
    function executeMorphoLiquidation(
        IMorpho.MarketParams calldata marketParams,
        address borrower,
        uint256 seizedAssets,
        uint256 repaidShares,
        uint24 swapPoolFee,
        uint256 minProfit
    ) external {
        bytes memory data = abi.encode(marketParams, swapPoolFee, minProfit);
        IMorpho(morpho).liquidate(marketParams, borrower, seizedAssets, repaidShares, data);
    }

    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external override {
        require(msg.sender == morpho, "UNAUTHORIZED_MORPHO");
        (
            IMorpho.MarketParams memory marketParams,
            uint24 swapPoolFee,
            uint256 minProfit
        ) = abi.decode(data, (IMorpho.MarketParams, uint24, uint256));

        // Collateral is already held by this contract!
        uint256 collateralBalance = IERC20(marketParams.collateralToken).balanceOf(address(this));
        require(collateralBalance > 0, "NO_COLLATERAL_SEIZED");

        // Swap seized collateral to loanToken (repayment asset)
        IERC20(marketParams.collateralToken).approve(swapRouter, collateralBalance);
        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: marketParams.collateralToken,
            tokenOut: marketParams.loanToken,
            fee: swapPoolFee,
            recipient: address(this),
            deadline: block.timestamp,
            amountIn: collateralBalance,
            amountOutMinimum: repaidAssets, // Must cover debt at minimum
            sqrtPriceLimitX96: 0
        });

        uint256 receivedLoanTokens = ISwapRouter(swapRouter).exactInputSingle(params);
        require(receivedLoanTokens >= repaidAssets + minProfit, "INSUFFICIENT_PROFIT");

        // Approve Morpho to pull the repaidAssets
        IERC20(marketParams.loanToken).approve(morpho, repaidAssets);

        // Sweep 100% of net profit straight to owner wallet
        uint256 netProfit = receivedLoanTokens - repaidAssets;
        if (netProfit > 0) {
            IERC20(marketParams.loanToken).transfer(owner, netProfit);
        }
    }

    // 2. BALANCER FLASH LOAN CALLBACK (For Moonwell / Aave liquidations)
    function receiveFlashLoan(
        address[] memory tokens,
        uint256[] memory amounts,
        uint256[] memory feeAmounts,
        bytes memory userData
    ) external {
        require(msg.sender == balancerVault, "UNAUTHORIZED_VAULT");
        (
            uint8 protocolType, // 1 = Moonwell, 2 = Aave V3
            address targetProtocol,
            address borrower,
            address collateralToken,
            uint24 swapPoolFee,
            uint256 minProfit
        ) = abi.decode(userData, (uint8, address, address, address, uint24, uint256));

        address debtToken = tokens[0];
        uint256 borrowedAmount = amounts[0];
        uint256 totalDebtToRepay = borrowedAmount + feeAmounts[0];

        if (protocolType == 1) {
            // Moonwell: targetProtocol is mTokenBorrowed
            IERC20(debtToken).approve(targetProtocol, borrowedAmount);
            IMToken(targetProtocol).liquidateBorrow(borrower, borrowedAmount, collateralToken);
            // Redeem seized mToken collateral
            uint256 seizedMTokens = IERC20(collateralToken).balanceOf(address(this));
            IMToken(collateralToken).redeem(seizedMTokens);
            address underlyingCollateral = IMToken(collateralToken).underlying();
            _swapAndSweep(underlyingCollateral, debtToken, totalDebtToRepay, swapPoolFee, minProfit);
        } else if (protocolType == 2) {
            // Aave V3: targetProtocol is Aave Pool
            IERC20(debtToken).approve(targetProtocol, borrowedAmount);
            IAavePool(targetProtocol).liquidationCall(collateralToken, debtToken, borrower, borrowedAmount, false);
            _swapAndSweep(collateralToken, debtToken, totalDebtToRepay, swapPoolFee, minProfit);
        }
    }

    function _swapAndSweep(
        address tokenIn,
        address tokenOut,
        uint256 debtToRepay,
        uint24 fee,
        uint256 minProfit
    ) internal {
        uint256 bal = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).approve(swapRouter, bal);
        uint256 out = ISwapRouter(swapRouter).exactInputSingle(ISwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: fee,
            recipient: address(this),
            deadline: block.timestamp,
            amountIn: bal,
            amountOutMinimum: debtToRepay,
            sqrtPriceLimitX96: 0
        }));

        require(out >= debtToRepay + minProfit, "UNPROFITABLE_LIQUIDATION");
        // Repay Balancer
        IERC20(tokenOut).transfer(balancerVault, debtToRepay);
        // Sweep net profit to owner
        uint256 profit = out - debtToRepay;
        if (profit > 0) {
            IERC20(tokenOut).transfer(owner, profit);
        }
    }

    // Emergency rescue
    function emergencyWithdraw(address token) external onlyOwner {
        IERC20(token).transfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
