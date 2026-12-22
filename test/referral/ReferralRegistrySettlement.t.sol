// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Vm} from "forge-std/Vm.sol";

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {ReferralMath} from "../../src/referral/libraries/ReferralMath.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";

import {ReferralRegistryFixture} from "./ReferralRegistry.t.sol";

/// @title ReferralRegistrySettlementTest
/// @notice Settlement of a referred swap: the discount clamp per tier, the default splits, the rebate
///         floor, the two independent windows, the pending ledger and its events, rounding, and the
///         equality of the previews with the settlement.
contract ReferralRegistrySettlementTest is ReferralRegistryFixture {
    /// @dev Default rebate and discount rates of each tier, in bps of the total swap fee.
    uint256 internal constant T1_REBATE_BPS = 500;
    uint256 internal constant T2_REBATE_BPS = 750;
    uint256 internal constant T2_DISCOUNT_BPS = 250;
    uint256 internal constant T3_REBATE_BPS = 1_000;
    uint256 internal constant T3_DISCOUNT_BPS = 500;

    /// @dev A protocol fee whose shares are all exact.
    uint256 internal constant SWAP_FEE = 70e6;

    // -----------------------------------------------------------------
    // Discount clamp
    // -----------------------------------------------------------------

    /// @notice A setting below the tier's floor takes the floor, so the default setting of 0 means
    ///         "floor discount": 0% at tier 1, 2.5% at tier 2, 5% at tier 3.
    function test_Clamp_SettingBelowFloor_TakesTheFloor() public {
        (address referrer, address t1Default) = _tiered(1, 1, 0);
        _assertSplit(t1Default, T1_REBATE_BPS, 0, "tier 1 default");
        (, address t2Default) = _tiered(2, 2, 0);
        _assertSplit(t2Default, T2_REBATE_BPS, T2_DISCOUNT_BPS, "tier 2 default");
        (, address t3Default) = _tiered(3, 3, 0);
        _assertSplit(t3Default, T3_REBATE_BPS, T3_DISCOUNT_BPS, "tier 3 default");
        (, address t3Low) = _tiered(4, 3, 100);
        _assertSplit(t3Low, T3_REBATE_BPS, T3_DISCOUNT_BPS, "100 bps is under the tier 3 floor");
        assertEq(registry.referralSettings(referrer), 0, "the setting itself is stored as given");
    }

    /// @notice A setting above `carve - minimum rebate` is capped, so the rebate never drops under the
    ///         tier's minimum: 0 at tier 1, 2.5% at tier 2, 5% at tier 3.
    function test_Clamp_SettingAboveRange_IsCapped() public {
        (, address t1Max) = _tiered(1, 1, 1_500);
        _assertSplit(t1Max, 0, 500, "tier 1 can give the whole carve away");
        (, address t2Max) = _tiered(2, 2, 1_500);
        _assertSplit(t2Max, 250, 750, "tier 2 rebate floor 2.5%");
        (, address t3Max) = _tiered(3, 3, 1_500);
        _assertSplit(t3Max, 500, 1_000, "tier 3 rebate floor 5%");
        // One basis point past the tier 2 ceiling of 750 is capped back to it.
        (, address t2Over) = _tiered(4, 2, 751);
        _assertSplit(t2Over, 250, 750, "751 bps is over the tier 2 ceiling");
    }

    /// @notice A setting inside the tier's range is used as it is, and the rebate is what remains.
    function test_Clamp_SettingInsideRange_IsUsedAsIs() public {
        (, address t1Inside) = _tiered(1, 1, 300);
        _assertSplit(t1Inside, 200, 300, "tier 1: 300 discount, 200 rebate");
        (, address t2Inside) = _tiered(2, 2, 400);
        _assertSplit(t2Inside, 600, 400, "tier 2: 400 discount, 600 rebate");
        (, address t3Inside) = _tiered(3, 3, 700);
        _assertSplit(t3Inside, 800, 700, "tier 3: 700 discount, 800 rebate");
        // The range edges themselves are honored.
        (, address t2Floor) = _tiered(4, 2, 250);
        _assertSplit(t2Floor, 750, 250, "tier 2 floor edge");
        (, address t2Ceiling) = _tiered(5, 2, 750);
        _assertSplit(t2Ceiling, 250, 750, "tier 2 ceiling edge");
    }

    /// @notice The stored setting never changes with the tier; only its clamped result does.
    function test_Clamp_FollowsTierChangesWithoutTouchingTheSetting() public {
        (address referrer, address referee) = _tiered(1, 1, 1_500);
        _assertSplit(referee, 0, 500, "tier 1: the whole carve goes to the discount");

        _activate(referrer, 0, 15, UUSD);
        _assertSplit(referee, 250, 750, "tier 2: capped at the tier ceiling");

        _activate(referrer, 15, 35, UUSD);
        _assertSplit(referee, 500, 1_000, "tier 3: capped at the tier ceiling");

        vm.warp(GENESIS + 60 days);
        _assertSplit(referee, 0, 500, "back to tier 1");

        assertEq(registry.referralSettings(referrer), 1_500, "the setting is a stored wish, never rewritten");
    }

    /// @notice Tier 1 can reach a zero rebate, but that never blocks activity or the tier upgrade.
    function test_RebateFloor_Tier1MayEarnNothingAndStillUpgradeItsTier() public {
        (address referrer, address referee) = _tiered(1, 1, 1_500);

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, UUSD_THRESHOLD);

        assertEq(rebate, 0, "the whole carve goes to the referee");
        assertEq(discount, _share(UUSD_THRESHOLD, 500));
        assertEq(registry.activeCount(referrer, 0), 1, "a zero rebate still counts the activity");
        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 3);
        assertEq(topics[0], IMemeverseReferralRegistry.ReferrerTierChanged.selector, "first settlement of the referrer");
        assertEq(topics[1], IMemeverseReferralRegistry.RefereeActive.selector);
        assertEq(topics[2], IMemeverseReferralRegistry.RefereeDiscountApplied.selector);
        assertEq(registry.pendingRebate(referrer, UUSD), 0, "nothing accrued");

        // Fifteen referees at a zero rebate still make it tier 2, where the rebate floor kicks in.
        _activate(referrer, 0, 14, UUSD);
        address fifteenth = _refereeAt(referrer, 14);
        _bindAndTrade(fifteenth, referrer);
        _referredSwap(fifteenth, UUSD, UUSD_THRESHOLD);
        assertEq(registry.referrerTier(referrer), 2);
        address later = _refereeAt(referrer, 20);
        _bindAndTrade(later, referrer);
        (rebate,) = _referredSwap(later, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, 250), "tier 2 pays its 2.5% rebate floor despite the maximal setting");
    }

    // -----------------------------------------------------------------
    // Example and conservation
    // -----------------------------------------------------------------

    /// @notice Total fee 100 at tier 3 with the default split: LP 65, rebate 10, discount 5, treasury 20,
    ///         trader pays 95.
    function test_Split_TotalFeeHundredAtTier3() public {
        (, address referee) = _tiered(1, 3, 0);
        uint256 totalFee = 100 ether;
        // The protocol share is 35% of the total fee; here it is exact.
        uint256 protocolFee = 35 ether;

        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, protocolFee);

        assertEq(rebate, 10 ether, "rebate 10");
        assertEq(discount, 5 ether, "discount 5");
        assertEq(protocolFee - rebate - discount, 20 ether, "treasury 20");
        assertEq(rebate + discount + (protocolFee - rebate - discount), protocolFee, "conservation");
        assertEq(totalFee - discount, 95 ether, "trader pays 95");
        assertEq(totalFee - protocolFee, 65 ether, "LP share is untouched by the referral split");
    }

    /// @notice Amounts round down and the dust stays with the protocol share: rebate plus discount never
    ///         exceeds the protocol fee.
    function test_Rounding_RoundsDownAndNeverExceedsTheProtocolFee() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);
        uint256[6] memory fees = [uint256(1), 3, 6, 7, 3_499, 3_500];
        uint256 expectedPending = 0;
        for (uint256 i = 0; i < fees.length; i++) {
            uint256 protocolFee = fees[i];
            (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, protocolFee);
            assertEq(rebate, protocolFee * 1_000 / 3_500, "rebate rounds down");
            assertEq(discount, protocolFee * 500 / 3_500, "discount rounds down");
            assertTrue(rebate + discount <= protocolFee, "never more than the protocol fee");
            expectedPending += protocolFee * 1_000 / 3_500;
        }
        // Every swap is rounded on its own, so the ledger holds the sum of the rounded rebates.
        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore + expectedPending);
    }

    // -----------------------------------------------------------------
    // Windows
    // -----------------------------------------------------------------

    /// @notice The discount stops after 365 days and its share stays with the protocol; the rebate keeps
    ///         accruing.
    function test_Windows_DiscountStopsAfter365Days_RebateContinues() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;

        vm.warp(firstTradeAt + 365 days - 1);
        // The tier is computed live, so fresh referees keep this referrer at tier 3 in the current epoch.
        _activate(referrer, 100, 50, UUSD);
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(discount, _share(SWAP_FEE, T3_DISCOUNT_BPS), "last second of the discount window");
        assertEq(rebate, _share(SWAP_FEE, T3_REBATE_BPS));

        vm.warp(firstTradeAt + 365 days);
        vm.recordLogs();
        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);

        assertEq(discount, 0, "discount lapsed");
        assertEq(rebate, _share(SWAP_FEE, T3_REBATE_BPS), "rebate unaffected");
        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore + 2 * _share(SWAP_FEE, T3_REBATE_BPS));
        assertFalse(
            _hasTopic(_topic0s(), IMemeverseReferralRegistry.RefereeDiscountApplied.selector),
            "no discount event once the discount lapsed"
        );
        assertEq(registry.discountExpiresAt(referee), firstTradeAt + 365 days);
    }

    /// @notice The rebate stops after 730 days; what was already credited stays claimable.
    function test_Windows_RebateStopsAfter730Days() public {
        (address referrer, address referee) = _tiered(1, 2, 0);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;

        vm.warp(firstTradeAt + 730 days - 1);
        // The tier is computed live, so fresh referees keep this referrer at tier 2 in the current epoch.
        _activate(referrer, 100, 15, UUSD);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T2_REBATE_BPS), "last second of the rebate window");
        assertEq(discount, 0, "the discount lapsed long before");
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);

        vm.warp(firstTradeAt + 730 days);
        vm.recordLogs();
        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);

        assertEq(rebate, 0);
        assertEq(discount, 0);
        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore, "nothing new accrues");
        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + 730 days);
        assertEq(_recordedLogCount(), 0, "no event at all once both windows lapsed");
    }

    /// @notice A referee that never traded has no windows to settle, although it is bound.
    function test_Windows_NothingBeforeTheFirstTrade() public {
        address referrer = _referrerAt(1);
        address referee = _refereeAt(referrer, 0);
        assertTrue(_bind(referee, referrer));

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);

        assertEq(rebate, 0);
        assertEq(discount, 0);
        assertEq(registry.pendingRebate(referrer, UUSD), 0);
        assertEq(_recordedLogCount(), 0, "no event");
    }

    // -----------------------------------------------------------------
    // The referrer of one swap
    // -----------------------------------------------------------------

    /// @notice The settlement table: the referrer of a swap is the address it carries when valid, otherwise
    ///         the binding, and a referee that never traded settles nothing. `previewReferral` is checked
    ///         against each row, so the preview and the settlement follow the same rule.
    function test_Attribution_EveryStateOfTheReferee() public {
        (address boundReferrer, address boundReferee) = _tiered(1, 1, 0);
        address unboundReferee = _refereeAt(boundReferrer, 900);

        // Never traded, bound or not: nothing settles, whatever the address.
        IMemeverseReferralRegistry.Binding memory bindingBefore = registry.bindingOf(unboundReferee);
        Preview memory zero = _previewReferralWithHint(unboundReferee, REFERRER, UUSD, SWAP_FEE);
        _assertZeroPreview(zero);
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(unboundReferee, REFERRER, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "a referee that never traded settles nothing");
        assertEq(discount, 0);
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "nothing accrued");
        // Writing a binding here would still return zeros, so the stored binding must be unchanged too.
        IMemeverseReferralRegistry.Binding memory bindingAfter = registry.bindingOf(unboundReferee);
        assertEq(bindingAfter.referrer, bindingBefore.referrer, "untraded: referrer");
        assertEq(bindingAfter.boundAt, bindingBefore.boundAt, "untraded: boundAt");
        assertEq(bindingAfter.firstTradeAt, bindingBefore.firstTradeAt, "untraded: firstTradeAt");

        // Bound, no address: the binding.
        uint256 boundPending = registry.pendingRebate(boundReferrer, UUSD);
        Preview memory preview = _previewReferral(boundReferee, UUSD, SWAP_FEE);
        (rebate, discount) = _referredSwap(boundReferee, UUSD, SWAP_FEE);
        assertGt(rebate, 0, "the binding earns");
        assertEq(registry.pendingRebate(boundReferrer, UUSD), boundPending + rebate, "credited to the binding");
        assertEq(preview.rebate, rebate, "preview: bound, no address");
        assertEq(preview.discount, discount, "preview: bound, no address");

        // Bound, the same address: still the binding, nothing moves.
        boundPending = registry.pendingRebate(boundReferrer, UUSD);
        preview = _previewReferralWithHint(boundReferee, boundReferrer, UUSD, SWAP_FEE);
        (rebate, discount) = _referredSwapWithHint(boundReferee, boundReferrer, UUSD, SWAP_FEE);
        assertEq(registry.pendingRebate(boundReferrer, UUSD), boundPending + rebate, "the bound address earns");
        assertEq(preview.rebate, rebate, "preview: bound, its own address");
        assertEq(preview.discount, discount, "preview: bound, its own address");

        // Bound, another valid address: that address earns, the binding's pending does not move.
        address other = _referrerAt(77);
        boundPending = registry.pendingRebate(boundReferrer, UUSD);
        uint256 otherPending = registry.pendingRebate(other, UUSD);
        preview = _previewReferralWithHint(boundReferee, other, UUSD, SWAP_FEE);
        (rebate, discount) = _referredSwapWithHint(boundReferee, other, UUSD, SWAP_FEE);
        assertGt(rebate, 0, "the address earns for this swap");
        assertEq(registry.pendingRebate(other, UUSD), otherPending + rebate, "credited to the address");
        assertEq(registry.pendingRebate(boundReferrer, UUSD), boundPending, "the binding's ledger is untouched");
        assertEq(registry.referrerOf(boundReferee), boundReferrer, "the binding is untouched");
        assertEq(preview.rebate, rebate, "preview: another address");
        assertEq(preview.discount, discount, "preview: another address");
    }

    /// @notice A traded referee that never bound earns from an address it carries, for that swap only: the
    ///         binding stays empty, no binding event is emitted and the next address-free swap earns nothing.
    function test_Attribution_TradedUnboundRefereeIsCreditedToTheAddressForThatSwapOnly() public {
        // A discount setting on the address makes both amounts observable on the swap it attributes.
        vm.prank(REFERRER);
        registry.setReferrerDiscountBps(300);
        address referee = _refereeAt(REFERRER, 901);
        _firstSwap(referee, address(0));
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "precondition: nothing accrued");

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, REFERRER, UUSD, SWAP_FEE);
        bytes32[] memory topics = _topic0s();
        uint256 accrued = registry.pendingRebate(REFERRER, UUSD);

        assertGt(rebate, 0, "the address earns on this swap");
        assertGt(discount, 0, "the address's terms apply to this swap");
        assertEq(accrued, rebate, "credited to the address");
        _assertBinding(referee, address(0), 0, GENESIS);
        assertFalse(
            _hasTopic(topics, IMemeverseReferralRegistry.ReferralBound.selector), "a swap never writes a binding"
        );

        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "no address, no referrer, nothing");
        assertEq(discount, 0);
        assertEq(registry.pendingRebate(REFERRER, UUSD), accrued, "no second accrual");
    }

    /// @notice An address-carrying swap follows the same zero cases as any other: an ineligible currency, an
    ///         expired relationship and a zero protocol fee all settle nothing and write nothing.
    function test_Attribution_ZeroCasesWithAnAddress() public {
        (address bound, address referee) = _tiered(10, 1, 0);
        address hinted = _referrerAt(701);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;
        uint256 pendingBefore = registry.pendingRebate(hinted, UUSD);

        // Ineligible currency: no rebate, no discount, no activity, whatever the address.
        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, hinted, PT, SWAP_FEE);
        assertEq(rebate, 0, "ineligible currency: no rebate");
        assertEq(discount, 0, "ineligible currency: no discount");
        assertEq(registry.pendingRebate(hinted, PT), 0, "ineligible currency: no ledger entry");
        assertEq(_recordedLogCount(), 0, "ineligible currency: no event");

        // Both windows lapsed: nothing, and no event at all.
        vm.warp(firstTradeAt + 730 days);
        vm.recordLogs();
        (rebate, discount) = _referredSwapWithHint(referee, hinted, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "expired: no rebate");
        assertEq(discount, 0, "expired: no discount");
        assertEq(registry.pendingRebate(hinted, UUSD), pendingBefore, "expired: no ledger write");
        assertEq(_recordedLogCount(), 0, "expired: no event");

        // A zero protocol fee: settled, no amounts, no ledger write.
        vm.warp(firstTradeAt + 1 days);
        (rebate, discount) = _referredSwapWithHint(referee, hinted, UUSD, 0);
        assertEq(rebate, 0);
        assertEq(discount, 0);
        assertEq(registry.pendingRebate(hinted, UUSD), pendingBefore, "zero fee: no ledger write");
        assertEq(bound, registry.referrerOf(referee), "the binding never moved");
    }

    /// @notice The third-party-frontend flow with the number example: a tier 3 binding earns 1,000 on an
    ///         address-free swap, a tier 1 address earns 500 on the swap that carries it, and each referrer
    ///         can claim exactly what its own swap accrued.
    function test_ThirdPartyFrontend_HintEarnsItsSwapAndTheBindingTheNext() public {
        (address t3, address referee) = _tiered(9, 3, 0);
        address t1 = _referrerAt(700);
        uint256 protocolFee = 3_500;
        // The tier 3 activation left its own rebates in the binding's ledger; only the deltas matter here.
        uint256 t3Pending = registry.pendingRebate(t3, UUSD);

        // The third-party frontend's address earns 500 and discounts nothing; the binding earns nothing here.
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, t1, UUSD, protocolFee);
        assertEq(rebate, 500, "the tier 1 address rebates 500");
        assertEq(discount, 0, "the tier 1 address discounts nothing");
        assertEq(registry.pendingRebate(t1, UUSD), 500, "credited to the third-party address");
        assertEq(registry.pendingRebate(t3, UUSD), t3Pending, "the binding earned nothing on that swap");
        assertEq(registry.referrerOf(referee), t3, "the binding is unchanged");

        // The next swap without an address: the binding earns 1,000 and discounts 500.
        (rebate, discount) = _referredSwap(referee, UUSD, protocolFee);
        assertEq(rebate, 1_000, "the tier 3 binding rebates 1,000");
        assertEq(discount, 500, "the tier 3 binding discounts 500");
        assertEq(registry.pendingRebate(t3, UUSD), t3Pending + 1_000, "credited to the binding");

        // Each referrer claims its own ledger.
        vm.prank(t1);
        assertEq(registry.claimRebate(UUSD, STRANGER), 500, "the third-party address claims its 500");
        vm.prank(t3);
        assertEq(registry.claimRebate(UUSD, STRANGER), t3Pending + 1_000, "the binding claims its own ledger");
        assertEq(registry.pendingRebate(t1, UUSD), 0, "the third-party ledger is empty");
        assertEq(registry.pendingRebate(t3, UUSD), 0, "the binding ledger is empty");
    }

    /// @notice A zero address, the referee itself and a short address all mean "no address": the swap falls
    ///         back to the binding and never reverts.
    function test_Attribution_InvalidAddressesFallBackToTheBinding() public {
        (address referrer, address referee) = _tiered(3, 1, 0);
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);
        uint256 expected = _share(SWAP_FEE, T1_REBATE_BPS);

        (uint256 rebate,) = _referredSwapWithHint(referee, address(0), UUSD, SWAP_FEE);
        assertEq(rebate, expected, "the zero address falls back");
        (rebate,) = _referredSwapWithHint(referee, referee, UUSD, SWAP_FEE);
        assertEq(rebate, expected, "the referee's own address falls back");
        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore + 2 * expected, "both accrued to the binding");
    }

    /// @notice The number example: a bound tier 3 referee carrying a tier 1 address settles that swap at the
    ///         address's terms (rebate 500, discount 0 for P = 3,500) and the next address-free swap at the
    ///         binding's terms (rebate 1,000, discount 500).
    function test_Attribution_NumberExample_TierThreeBindingAgainstATierOneAddress() public {
        (address t3, address referee) = _tiered(4, 3, 0);
        address t1 = _referrerAt(600);
        uint256 protocolFee = 3_500;
        // The tier 3 activation left its own rebates in the binding's ledger; only the deltas matter here.
        uint256 t3Pending = registry.pendingRebate(t3, UUSD);

        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, t1, UUSD, protocolFee);
        assertEq(rebate, 500, "the tier 1 address rebates 500");
        assertEq(discount, 0, "the tier 1 address discounts nothing");
        assertEq(registry.pendingRebate(t1, UUSD), 500, "credited to the tier 1 address");
        assertEq(registry.pendingRebate(t3, UUSD), t3Pending, "the binding earned nothing on this swap");

        (rebate, discount) = _referredSwap(referee, UUSD, protocolFee);
        assertEq(rebate, 1_000, "the tier 3 binding rebates 1,000");
        assertEq(discount, 500, "the tier 3 binding discounts 500");
        assertEq(registry.pendingRebate(t3, UUSD), t3Pending + 1_000, "credited to the binding");
    }

    /// @notice Activity is counted for the referrer of the swap that crossed the threshold, once per referee
    ///         and epoch; a later address-free swap of the same epoch credits the binding but counts nothing.
    function test_Attribution_ActivityFollowsTheReferrerOfTheQualifyingSwap() public {
        (address bound, address referee) = _tiered(5, 1, 0);
        address qualifying = _referrerAt(601);
        // The address must have a discount setting for its swap to carry a discount event too.
        vm.prank(qualifying);
        registry.setReferrerDiscountBps(300);

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, qualifying, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(referee, qualifying, 0);
        assertGt(rebate, 0, "the qualifying swap pays the address a rebate");
        assertGt(discount, 0, "the qualifying swap discounts at the address's terms");
        assertEq(registry.activeCount(bound, 0), 0, "the binding gets no activity");

        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        assertFalse(
            _hasTopic(_topic0s(), IMemeverseReferralRegistry.RefereeActive.selector), "no second activity event"
        );
        assertEq(registry.activeCount(bound, 0), 0, "the binding is still not counted for this referee");
        assertEq(registry.activeCount(qualifying, 0), 1, "no second count either");

        // A new epoch counts the referee again, for the referrer of that epoch's qualifying swap.
        vm.warp(GENESIS + 30 days);
        vm.recordLogs();
        _referredSwap(referee, UUSD, UUSD_THRESHOLD);
        _assertRefereeActiveLog(referee, bound, 1);
        assertEq(registry.activeCount(bound, 1), 1, "counted for the binding in the new epoch");
    }

    /// @notice The rebate and discount events name the referrer of the swap, not the binding.
    function test_Attribution_EventsNameTheReferrerOfTheSwap() public {
        (address bound, address referee) = _tiered(6, 1, 0);
        address hinted = _referrerAt(602);
        // A setting inside the tier 1 range, so this swap carries both a rebate and a discount event.
        vm.prank(hinted);
        registry.setReferrerDiscountBps(300);

        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, hinted, UUSD, SWAP_FEE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(discount, 0, "precondition: a discount is due");
        Vm.Log memory accrued;
        Vm.Log memory applied;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IMemeverseReferralRegistry.ReferralRebateAccrued.selector) accrued = logs[i];
            if (logs[i].topics[0] == IMemeverseReferralRegistry.RefereeDiscountApplied.selector) applied = logs[i];
        }
        assertEq(accrued.topics[2], bytes32(uint256(uint160(hinted))), "the rebate names the address");
        assertEq(applied.topics[2], bytes32(uint256(uint160(hinted))), "the discount names the address");
        // `hinted` is a fresh address with no active referees, so its live tier is 1; the shared split math
        // turns its 300 bps setting into the rebate rate that the settlement must pay.
        (uint16 rebateBps,) = ReferralMath.splitBps(registry.referrerTier(hinted), 300);
        assertEq(rebate, _share(SWAP_FEE, rebateBps), "the rebate follows the address's tier");
        assertEq(registry.pendingRebate(bound, UUSD), 0, "the binding earned nothing");
    }

    /// @notice A swap never writes a binding: every field of the referee's binding is identical before and
    ///         after a settlement carrying an address, bound or not.
    function test_Attribution_SettlementNeverWritesABinding() public {
        (address bound, address referee) = _tiered(7, 2, 300);
        IMemeverseReferralRegistry.Binding memory before_ = registry.bindingOf(referee);
        _referredSwapWithHint(referee, _referrerAt(603), UUSD, SWAP_FEE);
        IMemeverseReferralRegistry.Binding memory after_ = registry.bindingOf(referee);
        assertEq(after_.referrer, before_.referrer, "referrer");
        assertEq(after_.boundAt, before_.boundAt, "boundAt");
        assertEq(after_.firstTradeAt, before_.firstTradeAt, "firstTradeAt");
        assertEq(bound, after_.referrer, "still the registrar's referrer");

        address unbound = _refereeAt(bound, 902);
        _firstSwap(unbound, address(0));
        before_ = registry.bindingOf(unbound);
        _referredSwapWithHint(unbound, _referrerAt(604), UUSD, SWAP_FEE);
        after_ = registry.bindingOf(unbound);
        assertEq(after_.referrer, before_.referrer, "unbound: referrer");
        assertEq(after_.boundAt, before_.boundAt, "unbound: boundAt");
        assertEq(after_.firstTradeAt, before_.firstTradeAt, "unbound: firstTradeAt");
    }

    /// @notice For every tier and every setting, a swap's rebate plus discount never exceeds 1500/3500 of
    ///         the gross protocol fee `P` (the tier carve of 1,500 nominal bps of the swap fee).
    function testFuzz_RebatePlusDiscountNeverExceedsTheProtocolFee(uint8 tierSeed, uint16 settingSeed, uint96 feeSeed)
        public
    {
        uint8 tier = uint8(bound(tierSeed, 1, 3));
        uint16 setting = uint16(bound(settingSeed, 0, 1_500));
        uint256 protocolFee = bound(feeSeed, 0, 1e30);

        (address referrer, address referee) = _tiered(8, tier, setting);
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);
        // The preview is taken on the state the swap is then settled in, so it must match to the wei.
        Preview memory preview = _previewReferral(referee, UUSD, protocolFee);
        uint256 snapshot = vm.snapshotState();
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, protocolFee);
        assertLe(rebate + discount, protocolFee, "rebate + discount <= P");
        // Amounts are computed on P as P * bps / 3,500 rounded down, so the carve cap is 1,500/3,500 of P
        // and the treasury keeps at least 2,000/3,500 of P.
        assertLe(
            rebate + discount,
            FullMath.mulDiv(protocolFee, 1_500, FeeMath.PROTOCOL_FEE_SHARE_BPS),
            "rebate + discount <= 1500/3500 of P"
        );
        assertLe(rebate, protocolFee, "rebate <= P");
        assertLe(discount, protocolFee, "discount <= P");
        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore + rebate, "the ledger holds the rebate");

        assertEq(preview.rebate, rebate, "preview rebate == settled rebate");
        assertEq(preview.discount, discount, "preview discount == settled discount");
        vm.revertToState(snapshot);
    }

    // -----------------------------------------------------------------
    // Zero fee, ledger and events
    // -----------------------------------------------------------------

    /// @notice A zero protocol fee is still settled: no amounts and no amount events, but the tier is
    ///         announced like on any other swap.
    function test_ZeroProtocolFee_SettlesWithoutAmounts() public {
        address referrer = _referrerAt(1);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);
        vm.recordLogs();

        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, 0);

        assertEq(rebate, 0);
        assertEq(discount, 0);
        assertEq(registry.activeCount(referrer, 0), 0, "a zero fee is no activity");
        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 1, "only the tier announcement");
        assertEq(topics[0], IMemeverseReferralRegistry.ReferrerTierChanged.selector);
    }

    /// @notice Pending rebates add up per referrer and per currency, and stay separate per currency.
    function test_PendingRebate_AccumulatesPerReferrerAndCurrency() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        address second = _refereeAt(referrer, 201);
        _bindAndTrade(second, referrer);
        uint256 pendingBefore = registry.pendingRebate(referrer, UUSD);

        _referredSwap(referee, UUSD, SWAP_FEE);
        _referredSwap(referee, UUSD, SWAP_FEE);
        _referredSwap(second, UUSD, SWAP_FEE);
        _referredSwap(referee, UETH, 7 ether);

        assertEq(registry.pendingRebate(referrer, UUSD), pendingBefore + 3 * _share(SWAP_FEE, T3_REBATE_BPS));
        assertEq(registry.pendingRebate(referrer, UETH), _share(7 ether, T3_REBATE_BPS), "a ledger per currency");
        assertEq(registry.pendingRebate(referrer, UBNB), 0);
        assertEq(registry.pendingRebate(OTHER_REFERRER, UUSD), 0, "a ledger per referrer");
        assertEq(hook.rebateCustody(UUSD), registry.pendingRebate(referrer, UUSD), "custody backs the ledger");
    }

    /// @notice The accrual event carries the referee, the referrer, the currency and the amount, and is
    ///         emitted only for a non-zero rebate.
    function test_Event_ReferralRebateAccrued() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferralRebateAccrued(referee, referrer, UUSD, _share(SWAP_FEE, T3_REBATE_BPS));
        _referredSwap(referee, UUSD, SWAP_FEE);

        // A tier 1 referrer giving the whole carve away earns nothing: no accrual event.
        (address generous, address other) = _tiered(2, 1, 500);
        vm.recordLogs();
        _referredSwap(other, UUSD, SWAP_FEE);
        // No accrual event in between: the tier, the activity, then the discount.
        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 3);
        assertEq(topics[0], IMemeverseReferralRegistry.ReferrerTierChanged.selector, "first settlement of the referrer");
        assertEq(topics[1], IMemeverseReferralRegistry.RefereeActive.selector);
        assertEq(topics[2], IMemeverseReferralRegistry.RefereeDiscountApplied.selector);
        assertEq(registry.pendingRebate(generous, UUSD), 0);
    }

    /// @notice The discount event carries the tier the swap was settled at.
    function test_Event_RefereeDiscountApplied_CarriesTheTier() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;

        vm.recordLogs();
        _referredSwap(referee, UUSD, SWAP_FEE);
        _assertRefereeDiscountAppliedLog(referee, referrer, UUSD, _share(SWAP_FEE, T3_DISCOUNT_BPS), 3);

        vm.warp(firstTradeAt + 366 days);
        vm.recordLogs();
        (uint256 rebateAfter, uint256 discountAfter) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(discountAfter, 0, "no discount once it lapsed");
        assertGt(rebateAfter, 0, "the rebate continues");
        assertFalse(
            _hasTopic(_topic0s(), IMemeverseReferralRegistry.RefereeDiscountApplied.selector),
            "no discount event once the discount lapsed"
        );
    }

    /// @notice Within one swap the events follow the ledger order: the tier in force, the rebate, the
    ///         activity, the tier the activity causes, the discount.
    function test_Events_FollowTheLedgerOrderWithinOneSwap() public {
        address referrer = _referrerAt(1);
        _activate(referrer, 0, 14, UUSD);
        address fifteenth = _refereeAt(referrer, 14);
        _bindAndTrade(fifteenth, referrer);
        vm.prank(referrer);
        registry.setReferrerDiscountBps(0);
        vm.recordLogs();

        _referredSwap(fifteenth, UUSD, SWAP_FEE);

        bytes32[] memory topics = _topic0s();
        assertEq(topics.length, 3);
        assertEq(topics[0], IMemeverseReferralRegistry.ReferralRebateAccrued.selector);
        assertEq(topics[1], IMemeverseReferralRegistry.RefereeActive.selector);
        assertEq(topics[2], IMemeverseReferralRegistry.ReferrerTierChanged.selector);
    }

    /// @notice A new discount setting only affects later swaps; what was accrued stays as it was.
    function test_Setting_OnlyAffectsLaterSwaps() public {
        (address referrer, address referee) = _tiered(1, 3, 0);
        (, uint256 discountBefore) = _referredSwap(referee, UUSD, SWAP_FEE);

        vm.prank(referrer);
        registry.setReferrerDiscountBps(1_000);

        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(discountBefore, _share(SWAP_FEE, 500));
        assertEq(discount, _share(SWAP_FEE, 1_000), "later swap: more discount");
        assertEq(rebate, _share(SWAP_FEE, 500), "later swap: less rebate");
    }

    // -----------------------------------------------------------------
    // Previews
    // -----------------------------------------------------------------

    /// @notice `previewReferral` returns the tier, rebate and discount the settlement then produces, in
    ///         every state a traded referee can be in.
    function test_PreviewReferral_MatchesTheSettlement() public {
        (address t3, address r3) = _tiered(1, 3, 700);
        (, address r2) = _tiered(2, 2, 1_500);
        address unbound = address(0xBEEF0009);
        (, uint64 unboundFirstTradeAt) = _firstSwap(unbound, address(0));

        // Tier 3 with a setting inside the range, tier 2 with a capped setting, the zero protocol fee.
        _assertPreviewMatchesSettlement(r3, UUSD, SWAP_FEE);
        _assertPreviewMatchesSettlement(r2, UETH, 9 ether);
        _assertPreviewMatchesSettlement(r3, UUSD, 0);

        // After the discount lapsed and after both windows lapsed.
        uint64 t3FirstTradeAt = registry.bindingOf(r3).firstTradeAt;
        vm.warp(t3FirstTradeAt + 400 days);
        _assertPreviewMatchesSettlement(r3, UUSD, SWAP_FEE);
        vm.warp(t3FirstTradeAt + 800 days);
        _assertPreviewMatchesSettlement(r3, UUSD, SWAP_FEE);

        // Traded but unbound, and an ineligible currency: all zeros.
        Preview memory preview = _previewReferral(unbound, UUSD, SWAP_FEE);
        _assertZeroPreview(preview);
        preview = _previewReferral(r3, PT, SWAP_FEE);
        _assertZeroPreview(preview);

        // A referee that never traded: all zeros.
        address referrer = t3;
        address neverTraded = _refereeAt(referrer, 300);
        assertTrue(_bind(neverTraded, referrer));
        _assertZeroPreview(_previewReferral(neverTraded, UUSD, SWAP_FEE));
        assertEq(unboundFirstTradeAt, GENESIS);
    }

    /// @notice `previewFirstSwap` returns what the first swap then settles, for every state a referee can
    ///         be in before its first trade.
    function test_PreviewFirstSwap_MatchesTheFirstSwapSettlement() public {
        // UNBOUND with a valid hint: bound to the hint and settled at the hint's tier and setting.
        (address t3,) = _tiered(1, 3, 700);
        address unbound = _refereeAt(t3, 400);
        _assertFirstSwapPreviewMatches(unbound, t3, UUSD, SWAP_FEE);

        // UNBOUND with no hint, or with a hint equal to the referee: nothing at all.
        _assertZeroPreview(_previewFirstSwap(_refereeAt(t3, 401), address(0), UUSD, SWAP_FEE));
        _assertZeroPreview(_previewFirstSwap(_refereeAt(t3, 402), _refereeAt(t3, 402), UUSD, SWAP_FEE));

        // LOCAL without a hint settles with the registrar's referrer.
        (address t1,) = _tiered(2, 1, 300);
        address local = _refereeAt(t1, 400);
        assertTrue(_bind(local, t1));
        _assertFirstSwapPreviewMatches(local, address(0), UUSD, SWAP_FEE);

        // LOCAL with a valid hint: the hint attributes that one swap, so the preview and the settlement
        // follow it while the registrar's binding stays in place.
        address hinted = _refereeAt(t1, 403);
        assertTrue(_bind(hinted, t1));
        _assertFirstSwapPreviewMatches(hinted, t3, UUSD, SWAP_FEE);
        assertEq(registry.referrerOf(hinted), t1, "the registrar's binding is not replaced");

        // TRADED_UNBOUND with a valid hint: nothing, the referee is closed for good.
        address traded = _refereeAt(t3, 406);
        _firstSwap(traded, address(0));
        _assertZeroPreview(_previewFirstSwap(traded, t3, UUSD, SWAP_FEE));

        // An ineligible currency: all zeros and not eligible.
        _assertZeroPreview(_previewFirstSwap(_refereeAt(t3, 407), t3, PT, SWAP_FEE));
    }

    /// @notice The previews write nothing and announce nothing.
    function test_Previews_AreReadOnly() public {
        address referrer = _referrerAt(7);
        address referee = _refereeAt(referrer, 0);
        _bindAndTrade(referee, referrer);
        address fresh = _refereeAt(referrer, 500);
        assertTrue(_bind(fresh, referrer), "bound, never traded");
        IMemeverseReferralRegistry.Binding memory before = registry.bindingOf(fresh);
        vm.recordLogs();

        _previewReferral(referee, UUSD, SWAP_FEE);
        _previewFirstSwap(fresh, referrer, UUSD, SWAP_FEE);

        assertEq(_recordedLogCount(), 0, "no event");
        IMemeverseReferralRegistry.Binding memory afterPreview = registry.bindingOf(fresh);
        assertEq(afterPreview.referrer, before.referrer);
        assertEq(afterPreview.firstTradeAt, before.firstTradeAt);
        assertFalse(registry.hasTraded(fresh));
        assertEq(registry.pendingRebate(referrer, UUSD), 0, "nothing was accrued by a preview");

        // The preview did not consume the first tier announcement: the real swap still emits it.
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferrerTierChanged(referrer, 0, 1, 0);
        _referredSwap(referee, UUSD, SWAP_FEE);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Settles one `SWAP_FEE` swap of `referee` and checks both amounts.
    function _assertSplit(address referee, uint256 rebateBps, uint256 discountBps, string memory label) internal {
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, rebateBps), label);
        assertEq(discount, _share(SWAP_FEE, discountBps), label);
    }

    /// @notice A zero preview: no tier, no amounts, not eligible.
    function _assertZeroPreview(Preview memory preview) internal pure {
        assertEq(preview.tier, 0, "tier");
        assertEq(preview.rebate, 0, "rebate");
        assertEq(preview.discount, 0, "discount");
        assertFalse(preview.eligible, "eligible");
    }

    /// @notice The preview of a traded referee equals what `onReferredSwap` returns right after, tier
    ///         included. Eligible means: bound, eligible currency, traded, inside the rebate window.
    function _assertPreviewMatchesSettlement(address referee, address currency, uint256 protocolFee) internal {
        address referrer = registry.referrerOf(referee);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;
        bool expectEligible = referrer != address(0) && registry.activityThreshold(currency) > 0 && firstTradeAt != 0
            && block.timestamp < firstTradeAt + 730 days;
        uint8 liveTier = registry.referrerTier(referrer);

        Preview memory preview = _previewReferral(referee, currency, protocolFee);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, currency, protocolFee);

        assertEq(preview.rebate, rebate, "preview rebate == settled rebate");
        assertEq(preview.discount, discount, "preview discount == settled discount");
        assertEq(preview.eligible, expectEligible, "eligible");
        assertEq(preview.tier, expectEligible ? liveTier : 0, "preview tier == tier of the settlement");
    }

    /// @notice The first-swap preview equals what the real first swap plus its settlement produce.
    /// @dev The hook hands the same address to `onReferredSwap` that it handed to `onFirstSwap`, so the
    ///      settlement call carries the hint too; the tier is the live tier of the referrer of that swap.
    function _assertFirstSwapPreviewMatches(
        address referee,
        address referrerHint,
        address currency,
        uint256 protocolFee
    ) internal {
        Preview memory preview = _previewFirstSwap(referee, referrerHint, currency, protocolFee);
        assertFalse(registry.hasTraded(referee), "precondition: the referee has not traded");

        _firstSwap(referee, referrerHint);
        address referrer = _swapReferrer(referee, referrerHint);
        uint8 liveTier = registry.referrerTier(referrer);
        (uint256 rebate, uint256 discount) = _referredSwapWithHint(referee, referrerHint, currency, protocolFee);

        assertEq(preview.rebate, rebate, "preview rebate == settled rebate");
        assertEq(preview.discount, discount, "preview discount == settled discount");
        bool expectEligible = referrer != address(0) && registry.activityThreshold(currency) > 0;
        assertEq(preview.eligible, expectEligible, "eligible iff the swap has a referrer in an eligible currency");
        assertEq(preview.tier, expectEligible ? liveTier : 0, "preview tier == tier of the first settlement");
    }
}
