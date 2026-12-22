// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {FeeMath} from "../../swap/libraries/FeeMath.sol";

/**
 * @title ReferralMath
 * @notice Pure referral math and its constants: activity epochs, referrer tiers, the give-away terms of
 *         each tier, the discount clamp, and the rebate and discount amounts cut out of a swap's gross
 *         protocol fee.
 * @dev Rates are nominal bps of the total swap fee `F`. The protocol keeps 3500 of every 10_000 bps of
 *      `F`, so a rate of `x` bps of `F` is paid out of the gross protocol fee `P` as
 *      `mulDiv(P, x, 3500)`, rounded down. The Registry and its tests share this library, so they cannot
 *      disagree about a threshold or a formula.
 */
library ReferralMath {
    /// @notice Length of one activity epoch, in seconds.
    uint64 internal constant EPOCH_DURATION = 30 days;

    /// @notice Active referees a referrer needs for tier 2; anything below is tier 1.
    uint32 internal constant TIER_2_MIN_ACTIVE = 15;

    /// @notice Active referees a referrer needs for tier 3.
    uint32 internal constant TIER_3_MIN_ACTIVE = 50;

    /// @notice Largest discount setting a referrer may store, in bps of `F`. A setting is a wish: the
    ///         effective discount is clamped to the tier's range at settlement.
    uint16 internal constant MAX_DISCOUNT_BPS = 1_500;

    // Give-away terms of each tier, in bps of `F`. `carveBps` is the total given away (rebate plus
    // discount); the effective discount is clamped into `[discountFloorBps, carveBps - minRebateBps]`,
    // so the rebate (carve minus discount) always stays at or above `minRebateBps`.
    uint16 internal constant TIER_1_CARVE_BPS = 500;
    uint16 internal constant TIER_1_DISCOUNT_FLOOR_BPS = 0;
    uint16 internal constant TIER_1_MIN_REBATE_BPS = 0;

    uint16 internal constant TIER_2_CARVE_BPS = 1_000;
    uint16 internal constant TIER_2_DISCOUNT_FLOOR_BPS = 250;
    uint16 internal constant TIER_2_MIN_REBATE_BPS = 250;

    uint16 internal constant TIER_3_CARVE_BPS = 1_500;
    uint16 internal constant TIER_3_DISCOUNT_FLOOR_BPS = 500;
    uint16 internal constant TIER_3_MIN_REBATE_BPS = 500;

    /// @notice Returns the activity epoch that contains `timestamp`.
    /// @dev `epochStart` is the first second of epoch 0. Callers only reach this with
    ///      `timestamp >= epochStart`: the epoch clock starts when the hook is bound, and nothing can be
    ///      accounted before that.
    /// @param epochStart Timestamp the epochs are counted from.
    /// @param timestamp Time to place.
    /// @return epoch Index of the epoch, starting at 0.
    function epochOf(uint64 epochStart, uint64 timestamp) internal pure returns (uint64 epoch) {
        epoch = (timestamp - epochStart) / EPOCH_DURATION;
    }

    /// @notice Returns the tier of a referrer with `active` active referees.
    /// @param active Active referees in the epoch that counts.
    /// @return Tier 1, 2 or 3.
    function countTier(uint32 active) internal pure returns (uint8) {
        if (active >= TIER_3_MIN_ACTIVE) {
            return 3;
        }
        if (active >= TIER_2_MIN_ACTIVE) {
            return 2;
        }
        return 1;
    }

    /// @notice Returns the give-away terms of a tier.
    /// @dev Any tier other than 2 and 3 is treated as tier 1, so an unset or zero tier can never unlock
    ///      a larger give-away.
    /// @param tier Tier to look up.
    /// @return carveBps Total give-away, in bps of `F`.
    /// @return discountFloorBps Smallest effective discount of the tier.
    /// @return minRebateBps Smallest rebate of the tier.
    function tierTerms(uint8 tier)
        internal
        pure
        returns (uint16 carveBps, uint16 discountFloorBps, uint16 minRebateBps)
    {
        if (tier == 3) {
            return (TIER_3_CARVE_BPS, TIER_3_DISCOUNT_FLOOR_BPS, TIER_3_MIN_REBATE_BPS);
        }
        if (tier == 2) {
            return (TIER_2_CARVE_BPS, TIER_2_DISCOUNT_FLOOR_BPS, TIER_2_MIN_REBATE_BPS);
        }
        return (TIER_1_CARVE_BPS, TIER_1_DISCOUNT_FLOOR_BPS, TIER_1_MIN_REBATE_BPS);
    }

    /// @notice Splits a tier's give-away into the referrer's rebate and the referee's discount.
    /// @dev The stored `settingBps` is clamped into the tier's effective range, never written back:
    ///      when the tier changes the same setting simply clamps differently. A setting below the floor
    ///      takes the floor (the default setting of 0 therefore means "floor discount"); a setting above
    ///      `carveBps - minRebateBps` is capped so the rebate never drops under `minRebateBps`.
    /// @param tier Tier in force.
    /// @param settingBps Discount setting the referrer stored.
    /// @return rebateBps Rebate rate, in bps of `F`.
    /// @return discountBps Effective discount rate, in bps of `F`.
    function splitBps(uint8 tier, uint16 settingBps) internal pure returns (uint16 rebateBps, uint16 discountBps) {
        (uint16 carveBps, uint16 discountFloorBps, uint16 minRebateBps) = tierTerms(tier);
        discountBps = settingBps;
        if (discountBps < discountFloorBps) {
            discountBps = discountFloorBps;
        } else if (discountBps > carveBps - minRebateBps) {
            discountBps = carveBps - minRebateBps;
        }
        rebateBps = carveBps - discountBps;
    }

    /// @notice Amount paid out of a gross protocol fee for a rate, rounded down.
    /// @dev The two rates of a swap add up to at most 1500 bps, well under the 3500 bps protocol share,
    ///      so rebate plus discount can never exceed the protocol fee; the rounding dust stays with the
    ///      treasury.
    /// @param protocolFee Gross protocol fee of the swap.
    /// @param bps Rate, in bps of the total swap fee.
    /// @return Amount of the protocol fee that belongs to the rate.
    function shareOfFee(uint256 protocolFee, uint16 bps) internal pure returns (uint256) {
        return FullMath.mulDiv(protocolFee, bps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
    }
}
