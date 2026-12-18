// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {LiquidityAmounts} from "../../src/swap/libraries/LiquidityAmounts.sol";

/// @notice Symbolic properties for the zero-liquidity and zero-amount boundaries of liquidity math.
contract LiquidityAmountsFormal is Test {
    /// @notice A zero token1 budget supports zero liquidity across any non-degenerate price range.
    function check_LiquidityForAmount1Zero(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96) external pure {
        vm.assume(sqrtPriceAX96 > 0 && sqrtPriceBX96 > 0 && sqrtPriceAX96 != sqrtPriceBX96);

        assertEq(
            uint256(LiquidityAmounts.getLiquidityForAmount1(sqrtPriceAX96, sqrtPriceBX96, 0)),
            0,
            "zero amount1 must support zero liquidity"
        );
    }

    /// @notice Zero liquidity yields zero token0 and token1 amounts at every price.
    function check_AmountsForZeroLiquidity(uint160 sqrtPriceX96, uint160 sqrtPriceAX96, uint160 sqrtPriceBX96)
        external
        pure
    {
        vm.assume(sqrtPriceX96 > 0 && sqrtPriceAX96 > 0 && sqrtPriceBX96 > 0);

        (uint256 amount0, uint256 amount1) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, 0);

        assertEq(amount0, 0, "zero liquidity must yield zero token0");
        assertEq(amount1, 0, "zero liquidity must yield zero token1");
    }
}
