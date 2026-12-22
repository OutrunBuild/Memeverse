// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";

import {ReferralRegistryFixture} from "./ReferralRegistry.t.sol";

/// @title ReferralRegistryTierTest
/// @notice Activity and referrer tiers of the Registry: per-currency activity thresholds, the 30-day
///         epoch, once-per-epoch activity, the 15 / 50 tier boundaries, the `max(current, previous)`
///         epoch rule, upgrades and downgrades, and the tier events.
contract ReferralRegistryTierTest is ReferralRegistryFixture {
    /// @dev Default rebate and discount rates of each tier, in bps of the total swap fee.
    uint256 internal constant T1_REBATE_BPS = 500;
    uint256 internal constant T2_REBATE_BPS = 750;
    uint256 internal constant T2_DISCOUNT_BPS = 250;
    uint256 internal constant T3_REBATE_BPS = 1_000;
    uint256 internal constant T3_DISCOUNT_BPS = 500;

    /// @dev A UUSD protocol fee whose shares are all exact.
    uint256 internal constant SWAP_FEE = 70e6;

    /// @dev A UETH protocol fee below the UETH threshold: its shares are exact and it never makes a
    ///      referee active, so settlement checks do not disturb the tier under test.
    uint256 internal constant QUIET_FEE = 0.007 ether;

    // -----------------------------------------------------------------
    // Activity thresholds
    // -----------------------------------------------------------------

    /// @notice Each eligible currency carries its own threshold, and one unit short is not active.
    function test_Thresholds_EachCurrencyQualifiesOnItsOwn() public {
        address[3] memory currencies = [UUSD, UETH, UBNB];
        uint256[3] memory thresholds = [UUSD_THRESHOLD, UETH_THRESHOLD, UBNB_THRESHOLD];
        for (uint256 i = 0; i < currencies.length; i++) {
            address referrer = _referrerAt(10 + i);
            address referee = _refereeAt(referrer, 0);
            _bindAndTrade(referee, referrer);

            (uint256 rebate,) = _referredSwap(referee, currencies[i], thresholds[i] - 1);
            assertGt(rebate, 0, "a fee below the threshold still earns the rebate");
            assertEq(registry.activeCount(referrer, 0), 0, "one unit short is not active");

            vm.recordLogs();
            _referredSwap(referee, currencies[i], 1);
            _assertRefereeActiveLog(referee, referrer, 0);
            assertEq(registry.activeCount(referrer, 0), 1, "fees of one currency add up within an epoch");
        }
    }

    /// @notice Fees of different currencies never add up: only a single currency reaching its own
    ///         threshold makes a referee active.
    function test_Thresholds_AreNotSummedAcrossCurrencies() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);

        _referredSwap(referee, UUSD, UUSD_THRESHOLD - 1);
        _referredSwap(referee, UETH, UETH_THRESHOLD - 1);
        _referredSwap(referee, UBNB, UBNB_THRESHOLD - 1);
        assertEq(registry.activeCount(referrer, 0), 0, "three near-misses are not one active referee");
        assertEq(registry.referrerTier(referrer), 1);

        vm.recordLogs();
        _referredSwap(referee, UUSD, 1);
        _assertRefereeActiveLog(referee, referrer, 0);
        assertEq(registry.activeCount(referrer, 0), 1);
    }

    /// @notice A currency without a threshold takes no part at all: no rebate, no discount, no activity,
    ///         not even a tier announcement.
    function test_Thresholds_ZeroThreshold_TakesNoPart() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);
        vm.recordLogs();
        uint256 logsBefore = _recordedLogCount();

        (uint256 rebate, uint256 discount) = _referredSwap(referee, PT, 1_000_000_000e6);

        assertEq(rebate, 0, "no rebate");
        assertEq(discount, 0, "no discount");
        assertEq(registry.activeCount(referrer, 0), 0, "no activity");
        assertEq(registry.pendingRebate(referrer, PT), 0, "no ledger entry");
        assertEq(_recordedLogCount(), logsBefore, "no event");

        (uint8 tier, uint256 previewRebate, uint256 previewDiscount, bool eligible) =
            registry.previewReferral(referee, address(0), PT, 1_000_000_000e6);
        assertEq(tier, 0);
        assertEq(previewRebate, 0);
        assertEq(previewDiscount, 0);
        assertFalse(eligible);
    }

    // -----------------------------------------------------------------
    // Epochs and once-per-epoch activity
    // -----------------------------------------------------------------

    /// @notice An epoch is 30 days long and starts at `epochStart`.
    function test_Epoch_IsThirtyDaysLong() public {
        address referrer = _referrerAt(0);
        address first = _refereeAt(referrer, 0);
        address second = _refereeAt(referrer, 1);
        _bindAndTrade(first, referrer);
        _bindAndTrade(second, referrer);

        vm.warp(GENESIS + 30 days - 1);
        vm.recordLogs();
        _referredSwap(first, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(first, referrer, 0);

        vm.warp(GENESIS + 30 days);
        vm.recordLogs();
        _referredSwap(second, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(second, referrer, 1);

        assertEq(registry.activeCount(referrer, 0), 1, "epoch 0");
        assertEq(registry.activeCount(referrer, 1), 1, "epoch 1");
    }

    /// @notice A referee's fee accumulator starts from zero in every epoch.
    function test_Epoch_FeeAccumulatorResets() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);
        _referredSwap(referee, UUSD, UUSD_THRESHOLD - 1);

        vm.warp(GENESIS + 30 days);
        vm.recordLogs();
        // 7 wei earns a 1 wei rebate at tier 1 and stays far below the activity threshold.
        _referredSwap(referee, UUSD, 7);
        assertEq(registry.activeCount(referrer, 1), 0, "last epoch's near-miss does not carry over");
        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 1, "only the rebate event");
        assertEq(topics[0], IMemeverseReferralRegistry.ReferralRebateAccrued.selector);

        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD - 1);
        _assertRefereeActiveLog(referee, referrer, 1);
        assertEq(registry.activeCount(referrer, 1), 1);
    }

    /// @notice A referee counts once per epoch and again in the next epoch.
    function test_Activity_CountsOncePerEpochAndAgainInTheNext() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);

        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(referee, referrer, 0);
        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        assertEq(_recordedLogCount(), 1, "a second qualification in the epoch only earns the rebate");
        assertEq(registry.activeCount(referrer, 0), 1, "counted once");

        vm.warp(GENESIS + 30 days);
        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(referee, referrer, 1);
        assertEq(registry.activeCount(referrer, 1), 1, "counted again in epoch 1");
    }

    /// @notice Qualifying in a second currency of the same epoch does not count the referee twice.
    function test_Activity_CountsOnceAcrossCurrencies() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);

        vm.recordLogs();
        _referredSwap(referee, UETH, UETH_THRESHOLD);

        assertEq(_recordedLogCount(), 1, "only the rebate event, no second RefereeActive");
        assertEq(registry.activeCount(referrer, 0), 1);
    }

    /// @notice Activity is only counted inside the rebate window, however large the fee.
    function test_Activity_IsNotCountedAfterTheRebateWindow() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        uint64 firstTradeAt = _bindAndTrade(referee, referrer);
        vm.warp(firstTradeAt + 730 days);
        vm.recordLogs();
        uint256 logsBefore = _recordedLogCount();

        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, UUSD_THRESHOLD * 10);

        assertEq(rebate, 0, "no rebate");
        assertEq(discount, 0, "no discount");
        assertEq(registry.activeCount(referrer, 24), 0, "epoch 24 starts at day 730");
        assertEq(registry.referrerTier(referrer), 1, "still no tier from an inactive referee");
        assertEq(_recordedLogCount(), logsBefore, "no event, no ledger write");
    }

    /// @notice After the discount lapsed but inside the rebate window, activity still counts.
    function test_Activity_IsCountedAfterTheDiscountWindow() public {
        address referrer = _referrerAt(0);
        address referee = _refereeAt(referrer, 0);
        uint64 firstTradeAt = _bindAndTrade(referee, referrer);
        vm.warp(firstTradeAt + 366 days);

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(referee, referrer, 12);

        assertGt(rebate, 0, "rebate still accrues");
        assertEq(discount, 0, "discount lapsed");
        assertEq(registry.activeCount(referrer, 12), 1);
    }

    // -----------------------------------------------------------------
    // Tiers
    // -----------------------------------------------------------------

    /// @notice 14 active referees is tier 1, 15 is tier 2, 49 is still tier 2, 50 is tier 3, and the
    ///         default split of the next swap follows each boundary.
    function test_Tier_Boundaries_14_15_49_50() public {
        address referrer = _referrerAt(0);

        _activate(referrer, 0, 14, UUSD);
        assertEq(registry.referrerTier(referrer), 1, "14 active referees");
        (uint256 rebate, uint256 discount) = _settledSwap(referrer, 60);
        assertEq(rebate, _share(QUIET_FEE, T1_REBATE_BPS), "tier 1 rebate");
        assertEq(discount, 0, "tier 1 has no discount");

        _activate(referrer, 14, 1, UUSD);
        assertEq(registry.referrerTier(referrer), 2, "15 active referees");
        (rebate, discount) = _settledSwap(referrer, 61);
        assertEq(rebate, _share(QUIET_FEE, T2_REBATE_BPS), "tier 2 rebate");
        assertEq(discount, _share(QUIET_FEE, T2_DISCOUNT_BPS), "tier 2 discount");

        _activate(referrer, 15, 34, UUSD);
        assertEq(registry.activeCount(referrer, 0), 49);
        assertEq(registry.referrerTier(referrer), 2, "49 active referees");
        (rebate, discount) = _settledSwap(referrer, 62);
        assertEq(rebate, _share(QUIET_FEE, T2_REBATE_BPS), "still tier 2 rebate");
        assertEq(discount, _share(QUIET_FEE, T2_DISCOUNT_BPS), "still tier 2 discount");

        _activate(referrer, 49, 1, UUSD);
        assertEq(registry.activeCount(referrer, 0), 50);
        assertEq(registry.referrerTier(referrer), 3, "50 active referees");
        (rebate, discount) = _settledSwap(referrer, 63);
        assertEq(rebate, _share(QUIET_FEE, T3_REBATE_BPS), "tier 3 rebate");
        assertEq(discount, _share(QUIET_FEE, T3_DISCOUNT_BPS), "tier 3 discount");
    }

    /// @notice In epoch 0 there is no previous epoch: the tier reads `activeCount[0]` alone.
    function test_Tier_EpochZero_HasNoPreviousEpoch() public {
        address referrer = _referrerAt(0);
        assertEq(registry.referrerTier(referrer), 1, "nothing counted yet");

        _activate(referrer, 0, 15, UUSD);
        assertEq(registry.activeCount(referrer, 0), 15);
        assertEq(registry.referrerTier(referrer), 2, "15 in epoch 0 alone is tier 2");
    }

    /// @notice A new epoch starts at zero, so the previous epoch's count keeps the tier for one epoch.
    function test_Tier_KeepsThePreviousEpochCountForOneEpoch() public {
        address referrer = _referrerAt(0);
        _activate(referrer, 0, 15, UUSD);

        vm.warp(GENESIS + 30 days);
        assertEq(registry.referrerTier(referrer), 2, "epoch 1: max(0, 15)");

        vm.warp(GENESIS + 60 days);
        assertEq(registry.referrerTier(referrer), 1, "epoch 2: max(0, 0)");
    }

    /// @notice The tier takes the larger of the current and the previous epoch count.
    function test_Tier_TakesTheLargerOfCurrentAndPreviousEpoch() public {
        address referrer = _referrerAt(0);
        _activate(referrer, 0, 15, UUSD);

        vm.warp(GENESIS + 30 days);
        _activate(referrer, 15, 10, UUSD);
        assertEq(registry.activeCount(referrer, 1), 10);
        assertEq(registry.referrerTier(referrer), 2, "epoch 1: max(10, 15) = 15 is tier 2");

        vm.warp(GENESIS + 60 days);
        assertEq(registry.referrerTier(referrer), 1, "epoch 2: max(0, 10) = 10 is tier 1");
    }

    /// @notice A tier 3 referrer with no activity keeps tier 3 for one epoch, then drops to tier 1.
    function test_Tier_DowngradesDirectlyToTier1AfterTwoQuietEpochs() public {
        address referrer = _referrerAt(0);
        _activate(referrer, 0, 50, UUSD);
        assertEq(registry.referrerTier(referrer), 3);

        vm.warp(GENESIS + 30 days);
        assertEq(registry.referrerTier(referrer), 3, "epoch 1: max(0, 50) keeps tier 3");

        vm.warp(GENESIS + 60 days);
        assertEq(registry.referrerTier(referrer), 1, "epoch 2: max(0, 0) is tier 1");
    }

    /// @notice The swap that makes a referee qualify is settled at the tier in force when it starts;
    ///         the new tier applies from the next swap on.
    function test_Tier_ActivityOfASwapAffectsOnlyLaterSwaps() public {
        address referrer = _referrerAt(0);
        _activate(referrer, 0, 14, UUSD);
        address fifteenth = _refereeAt(referrer, 14);
        _bindAndTrade(fifteenth, referrer);

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwap(fifteenth, UUSD, SWAP_FEE);

        assertEq(rebate, _share(SWAP_FEE, T1_REBATE_BPS), "the qualifying swap is still settled at tier 1");
        assertEq(discount, 0);
        assertEq(registry.referrerTier(referrer), 2, "tier 2 from now on");
        // Ledger order of that swap: rebate, activity, the tier change it caused.
        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 3);
        assertEq(topics[0], IMemeverseReferralRegistry.ReferralRebateAccrued.selector, "rebate first");
        assertEq(topics[1], IMemeverseReferralRegistry.RefereeActive.selector, "then activity");
        assertEq(topics[2], IMemeverseReferralRegistry.ReferrerTierChanged.selector, "then the new tier");

        address later = _refereeAt(referrer, 15);
        _bindAndTrade(later, referrer);
        (rebate, discount) = _referredSwap(later, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T2_REBATE_BPS), "the next swap is settled at tier 2");
        assertEq(discount, _share(SWAP_FEE, T2_DISCOUNT_BPS));
    }

    /// @notice The recorded tier starts unset, so the first settlement announces 0 -> 1; it then follows
    ///         the live tier and announces every change with the epoch it happened in.
    function test_LastTier_FollowsTheLiveTierAndAnnouncesEveryChange() public {
        address referrer = _referrerAt(0);
        address first = _refereeAt(referrer, 0);
        _bindAndTrade(first, referrer);

        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferrerTierChanged(referrer, 0, 1, 0);
        _referredSwap(first, UUSD, SWAP_FEE);

        vm.recordLogs();
        _referredSwap(first, UUSD, SWAP_FEE);
        assertEq(_recordedLogCount(), 1, "an unchanged tier is not re-announced");

        _activate(referrer, 1, 13, UUSD);
        address fifteenth = _refereeAt(referrer, 14);
        _bindAndTrade(fifteenth, referrer);
        vm.recordLogs();
        _referredSwap(fifteenth, UUSD, UUSD_THRESHOLD);
        _assertReferrerTierChangedLog(referrer, 1, 2, 0);

        // Two quiet epochs later the referrer is back at tier 1; the next settlement says so.
        vm.warp(GENESIS + 60 days);
        address late = _refereeAt(referrer, 15);
        _bindAndTrade(late, referrer);
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferrerTierChanged(referrer, 2, 1, 2);
        (uint256 rebate, uint256 discount) = _referredSwap(late, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T1_REBATE_BPS), "settled at tier 1 again");
        assertEq(discount, 0);
    }

    /// @notice Tiers are per chain: activity on one chain never lifts a referrer's tier on another.
    function test_Tier_IsPerChain() public {
        address referrer = _referrerAt(0);
        _activate(referrer, 0, 15, UUSD);
        assertEq(registry.referrerTier(referrer), 2, "tier 2 on this chain");

        IMemeverseReferralRegistry otherChain = _secondChain();
        address referee = _refereeAt(referrer, 100);
        assertTrue(otherChainRegistrar.bind(referee, referrer), "bound on the other chain");
        vm.prank(address(otherChainHook));
        otherChain.onFirstSwap(referee, address(0));

        assertEq(otherChain.referrerTier(referrer), 1, "tier 1 on the other chain");
        vm.prank(address(otherChainHook));
        (uint256 rebate, uint256 discount) = otherChain.onReferredSwap(referee, address(0), UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T1_REBATE_BPS), "the other chain settles at its own tier");
        assertEq(discount, 0, "no discount at tier 1");

        assertEq(registry.referrerTier(referrer), 2, "this chain is untouched");
        assertEq(registry.activeCount(referrer, 0), 15);
        assertEq(otherChain.activeCount(referrer, 0), 1, "one active referee on the other chain");
        assertEq(otherChain.referrerTier(referrer), 1, "still tier 1 there");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice One bound referee of `referrer` settles a `QUIET_FEE` UETH swap now.
    function _settledSwap(address referrer, uint256 index) internal returns (uint256 rebate, uint256 discount) {
        address referee = _refereeAt(referrer, index);
        _bindAndTrade(referee, referrer);
        (rebate, discount) = _referredSwap(referee, UETH, QUIET_FEE);
    }
}
