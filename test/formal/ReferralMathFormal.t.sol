// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {ReferralMath} from "../../src/referral/libraries/ReferralMath.sol";

/// @notice Symbolic properties for the referral tier split and fee-share math.
contract ReferralMathFormal is Test {
    /// @notice Every tier's split conserves its carve, clamps the discount into the allowed range, and
    ///         keeps the rebate at or above the tier's minimum.
    function check_TierSplitConservesCarveAndBounds(uint8 tier, uint16 settingBps) external pure {
        (uint16 carveBps, uint16 discountFloorBps, uint16 minRebateBps) = ReferralMath.tierTerms(tier);
        (uint16 rebateBps, uint16 discountBps) = ReferralMath.splitBps(tier, settingBps);

        assertEq(uint256(rebateBps) + uint256(discountBps), uint256(carveBps), "rebate plus discount must equal carve");
        assertGe(discountBps, discountFloorBps, "discount below tier floor");
        assertLe(discountBps, carveBps - minRebateBps, "discount above tier ceiling");
        assertGe(rebateBps, minRebateBps, "rebate below tier minimum");
        assertLe(carveBps, ReferralMath.MAX_DISCOUNT_BPS, "carve exceeds global discount ceiling");
    }

    /// @notice Tier thresholds match the documented minimums and only take values 1, 2, or 3.
    function check_CountTierThresholds(uint32 active) external pure {
        uint8 tier = ReferralMath.countTier(active);

        assertTrue(tier >= 1 && tier <= 3, "tier outside 1..3");
        if (active < ReferralMath.TIER_2_MIN_ACTIVE) {
            assertEq(tier, 1, "below tier-2 threshold must be tier 1");
        } else if (active < ReferralMath.TIER_3_MIN_ACTIVE) {
            assertEq(tier, 2, "between tier thresholds must be tier 2");
        } else {
            assertEq(tier, 3, "at or above tier-3 threshold must be tier 3");
        }
    }

    /// @notice A zero protocol fee or a zero rate always pays out zero.
    function check_ShareOfFeeZeroOperands(uint256 protocolFee) external pure {
        assertEq(ReferralMath.shareOfFee(0, ReferralMath.TIER_3_CARVE_BPS), 0, "zero fee must pay zero");
        assertEq(ReferralMath.shareOfFee(protocolFee, 0), 0, "zero rate must pay zero");
    }
}
