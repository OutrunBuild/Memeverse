// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {DynamicFeeMath} from "../../src/swap/libraries/DynamicFeeMath.sol";

/// @notice Symbolic properties for the arithmetic identity helpers in `DynamicFeeMath`.
contract DynamicFeeMathFormal is Test {
    /// @notice Absolute difference is symmetric and never exceeds the larger operand.
    function check_AbsDiffSymmetricAndBounded(uint256 a, uint256 b) external pure {
        uint256 diff = DynamicFeeMath.absDiff(a, b);

        assertEq(diff, DynamicFeeMath.absDiff(b, a), "absDiff must be symmetric");
        assertLe(diff, a > b ? a : b, "absDiff exceeds the larger operand");
    }

    /// @notice Refreshing the volatility anchor resets both the carry and the deviation to the seed.
    function check_VolatilityRefreshApplySeedsAnchorAndCarry(uint160 priceX96, uint24 refreshedCarry, uint40 refreshTs)
        external
        pure
    {
        (uint160 anchor, uint24 carry, uint24 deviation, uint40 lastRefreshTs) =
            DynamicFeeMath.volatilityRefreshApply(priceX96, refreshedCarry, refreshTs);

        assertEq(lastRefreshTs, refreshTs, "refresh timestamp");
        assertEq(uint256(anchor), uint256(priceX96), "anchor must equal the refreshed price");
        assertEq(uint256(carry), uint256(refreshedCarry), "carry must equal the seed");
        assertEq(uint256(deviation), uint256(refreshedCarry), "deviation must equal the seed");
    }
}
