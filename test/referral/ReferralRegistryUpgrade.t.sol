// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IERC1967} from "@openzeppelin/contracts/interfaces/IERC1967.sol";

import {OutrunOwnable} from "../../src/common/access/OutrunOwnable.sol";
import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../src/referral/MemeverseReferralRegistryUpgradeable.sol";

import {
    MemeverseReferralRegistryUpgradeableV2,
    MemeverseReferralRegistryUpgradeableV2LongDiscount,
    MemeverseReferralRegistryUpgradeableWithoutNamespace
} from "../mocks/upgrade/MemeverseReferralRegistryUpgradeableV2.sol";
import {ReferralRegistryFixture} from "./ReferralRegistry.t.sol";

/// @title ReferralRegistryUpgradeTest
/// @notice Storage layout of the Registry, the owner-only upgrade and its code guard, storage
///         preservation across an upgrade, and the semantics of lengthening the referral windows.
contract ReferralRegistryUpgradeTest is ReferralRegistryFixture {
    /// @dev New windows installed by the upgrade targets.
    uint64 internal constant LONG_REBATE_WINDOW = 1000 days;
    uint64 internal constant LONG_DISCOUNT_WINDOW = 500 days;

    /// @dev Default tier 1 and tier 2 rates, in bps of the total swap fee.
    uint256 internal constant T1_REBATE_BPS = 500;
    uint256 internal constant T2_REBATE_BPS = 750;
    uint256 internal constant T2_DISCOUNT_BPS = 250;

    /// @dev A protocol fee whose shares are all exact.
    uint256 internal constant SWAP_FEE = 70e6;

    /// @notice Referees that cover every binding state.
    address internal boundOnly;
    address internal boundThenTraded;
    address internal tradedUnbound;

    // -----------------------------------------------------------------
    // Storage layout
    // -----------------------------------------------------------------

    /// @notice Every field lives in the ERC-7201 namespace, in the documented order, with the documented
    ///         packing: bindings take two slots (address + boundAt, then firstTradeAt), referrer settings
    ///         pack discountBps and lastTier into one slot, a fee record takes two slots (epoch, then
    ///         amount), and the hook pointer and the epoch start share the last slot.
    function test_StorageLayout_FollowsTheNamespaceAndOrder() public {
        _populateEveryField();
        bytes32 base = _baseSlot();

        // +0 binding[referee]: two slots per referee.
        bytes32 boundThenTradedSlot = keccak256(abi.encode(boundThenTraded, base));
        IMemeverseReferralRegistry.Binding memory binding = registry.bindingOf(boundThenTraded);
        assertEq(binding.boundAt, GENESIS, "bound a day before trading");
        assertEq(binding.firstTradeAt, GENESIS + 1 days);
        assertEq(
            vm.load(registryProxy, boundThenTradedSlot),
            bytes32(uint256(uint160(binding.referrer))) | (bytes32(uint256(binding.boundAt)) << 160),
            "word 0: referrer (20 bytes), boundAt (8 bytes)"
        );
        assertEq(
            vm.load(registryProxy, bytes32(uint256(boundThenTradedSlot) + 1)),
            bytes32(uint256(binding.firstTradeAt)),
            "word 1: firstTradeAt"
        );
        assertEq(vm.load(registryProxy, bytes32(uint256(boundThenTradedSlot) + 2)), bytes32(0), "two slots, no more");

        // +1 referrerSettings (discountBps low 16 bits, lastTier next 8 bits).
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(REFERRER, uint256(base) + 1))),
            bytes32(uint256(900) | (uint256(1) << 16)),
            "referrerSettings (discountBps + lastTier) at +1"
        );

        // +2 activeCount[referrer][epoch].
        bytes32 activeCountBase = keccak256(abi.encode(REFERRER, uint256(base) + 2));
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(uint64(0), activeCountBase))),
            bytes32(uint256(2)),
            "activeCount at +2"
        );

        // +3 epochFee[referee][currency]: epoch, then amount.
        bytes32 epochFeeBase = keccak256(abi.encode(_refereeAt(REFERRER, 0), uint256(base) + 3));
        bytes32 epochFeeSlot = keccak256(abi.encode(UUSD, epochFeeBase));
        assertEq(vm.load(registryProxy, epochFeeSlot), bytes32(uint256(0)), "epochFee epoch at +3");
        assertEq(vm.load(registryProxy, bytes32(uint256(epochFeeSlot) + 1)), bytes32(UUSD_THRESHOLD), "epochFee amount");

        // +4 lastActiveEpoch (epoch + 1), +5 pendingRebate[referrer][currency].
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(_refereeAt(REFERRER, 0), uint256(base) + 4))),
            bytes32(uint256(1)),
            "lastActiveEpoch at +4 stores epoch + 1"
        );
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(UUSD, keccak256(abi.encode(REFERRER, uint256(base) + 5))))),
            bytes32(_share(UUSD_THRESHOLD, T1_REBATE_BPS) * 2),
            "pendingRebate at +5"
        );

        // +6 activityThreshold, +7 isRegistrar, +8 hook packed with epochStart.
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(UUSD, uint256(base) + 6))),
            bytes32(UUSD_THRESHOLD),
            "activityThreshold at +6"
        );
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(address(registrar), uint256(base) + 7))),
            bytes32(uint256(1)),
            "isRegistrar at +7"
        );
        assertEq(
            vm.load(registryProxy, bytes32(uint256(base) + 8)),
            bytes32(uint256(uint160(address(hook)))) | (bytes32(uint256(GENESIS)) << 160),
            "hook in bytes 0-19 and epochStart in bytes 20-27 of the last slot"
        );
        assertEq(vm.load(registryProxy, bytes32(uint256(base) + 9)), bytes32(0), "nothing beyond the layout");
    }

    /// @notice Every leaf of the core must repeat the Registry's namespace clause, because the core
    ///         cannot pass it down. A leaf without the clause compiles, passes the upgrade gate, and
    ///         reads and writes another location: behind the same proxy it sees none of the namespaced
    ///         state, and what it writes never shows up for a leaf that carries the clause.
    function test_StorageLayout_LeafWithoutTheNamespaceClause_ReadsAndWritesOtherSlots() public {
        _populateEveryField();
        bytes32 base = _baseSlot();
        bytes32 stateBefore = _stateDigest();
        bytes32 namespacedSlot = keccak256(abi.encode(address(registrar), uint256(base) + 7));
        bytes32 bareSlot = keccak256(abi.encode(address(registrar), uint256(7)));
        assertEq(vm.load(registryProxy, namespacedSlot), bytes32(uint256(1)), "the whitelist lives in the namespace");
        assertEq(vm.load(registryProxy, bareSlot), bytes32(0), "nothing at the slot a leaf without the clause reads");

        // Swap in a leaf of the same core that carries no clause. The upgrade gate lets it through.
        address withoutClause = address(new MemeverseReferralRegistryUpgradeableWithoutNamespace());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(withoutClause, "");
        assertEq(_upgradeVersion(), 4, "the leaf without the clause is live");

        // Same proxy, same storage: it finds none of the Registry's state.
        assertEq(registry.hook(), address(0), "the hook is read from bare slot 8, not from the namespace");
        assertEq(registry.epochStart(), 0);
        assertFalse(registry.isRegistrar(address(registrar)), "the namespaced whitelist is invisible");
        assertEq(registry.referrerOf(boundThenTraded), address(0), "the namespaced bindings are invisible");
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "the namespaced ledger is invisible");

        // What it writes lands at the bare slots and leaves the namespace alone.
        vm.prank(OWNER);
        registry.setRegistrar(STRANGER, true);
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(STRANGER, uint256(7)))),
            bytes32(uint256(1)),
            "written to the bare slot"
        );
        assertEq(
            vm.load(registryProxy, keccak256(abi.encode(STRANGER, uint256(base) + 7))),
            bytes32(0),
            "the namespace is untouched"
        );

        // Back on a leaf that carries the clause: everything is as it was, and the entry written without
        // the clause is gone.
        address deployed = address(new MemeverseReferralRegistryUpgradeable());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(deployed, "");
        assertEq(_upgradeVersion(), 1, "a leaf with the clause is live again");
        assertEq(_stateDigest(), stateBefore, "every getter answers as before the detour");
        assertFalse(registry.isRegistrar(STRANGER), "the entry written without the clause is not in the namespace");
    }

    /// @notice A leaf that carries the clause keeps the Registry's state where it was. Through the new
    ///         leaf every getter answers as before the upgrade, and what is written through it lands at
    ///         the namespaced slot, not at the slot a leaf without the clause would use, so the production
    ///         leaf finds it again. The rebate-window target is covered by the preservation test below;
    ///         this is the discount-window target.
    function test_StorageLayout_LeafWithTheNamespaceClause_ReadsAndWritesTheNamespacedSlots() public {
        _populateEveryField();
        bytes32 base = _baseSlot();
        bytes32 stateBefore = _stateDigest();
        // Where a leaf with the clause stores the whitelist entry of STRANGER, and where a leaf without
        // the clause would store it.
        bytes32 namespacedSlot = keccak256(abi.encode(STRANGER, uint256(base) + 7));
        bytes32 bareSlot = keccak256(abi.encode(STRANGER, uint256(7)));
        assertEq(vm.load(registryProxy, namespacedSlot), bytes32(0), "STRANGER is not a registrar yet");
        assertEq(vm.load(registryProxy, bareSlot), bytes32(0), "nothing at the bare slot");

        address target = address(new MemeverseReferralRegistryUpgradeableV2LongDiscount());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(target, "");

        assertEq(_upgradeVersion(), 3, "the discount-window target is live");
        // Reading: through the new leaf, every getter answers as before the upgrade.
        assertEq(_stateDigest(), stateBefore, "every getter answers as before");

        // Writing: through the new leaf, a whitelist entry lands at the namespaced slot.
        vm.prank(OWNER);
        registry.setRegistrar(STRANGER, true);
        assertTrue(registry.isRegistrar(STRANGER), "read back through the new leaf");
        assertEq(vm.load(registryProxy, namespacedSlot), bytes32(uint256(1)), "written to the namespaced slot");
        assertEq(vm.load(registryProxy, bareSlot), bytes32(0), "the bare slot is left alone");

        // Back on the production leaf: the entry is still there, and taking it away restores the state
        // the test started from.
        address deployed = address(new MemeverseReferralRegistryUpgradeable());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(deployed, "");
        assertEq(_upgradeVersion(), 1, "the production leaf is live again");
        assertTrue(registry.isRegistrar(STRANGER), "the entry written through the new leaf is found");
        vm.prank(OWNER);
        registry.setRegistrar(STRANGER, false);
        assertEq(vm.load(registryProxy, namespacedSlot), bytes32(0), "removed through the production leaf, same slot");
        assertEq(_stateDigest(), stateBefore, "every getter answers as before the detour");
    }

    // -----------------------------------------------------------------
    // Upgrade gate
    // -----------------------------------------------------------------

    /// @notice The upgrade is owner-only.
    function test_RevertIf_Upgrade_CalledByNonOwner() public {
        MemeverseReferralRegistryUpgradeableV2 v2 = _rebateWindowTarget();
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, STRANGER));
        UUPSUpgradeable(registryProxy).upgradeToAndCall(address(v2), "");

        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(address(v2), "");
        assertEq(_upgradeVersion(), 2, "the owner's upgrade went through");
    }

    /// @notice A target without code fails closed during the UUPS upgrade.
    /// @dev OpenZeppelin's `proxiableUUID()` probe on a codeless address succeeds with empty returndata; the
    ///      return-data ABI decode failure is outside try/catch and reverts without data.
    function test_RevertIf_UpgradeTarget_HasNoCode() public {
        address codeless = makeAddr("codeless-upgrade-target");

        vm.prank(OWNER);
        vm.expectRevert(bytes(""));
        UUPSUpgradeable(registryProxy).upgradeToAndCall(codeless, "");
    }

    // -----------------------------------------------------------------
    // Storage preservation
    // -----------------------------------------------------------------

    /// @notice An owner upgrade with empty data keeps every relationship, ledger entry and setting, all
    ///         readable through the production getters afterwards, and leaves the owner alone. The word at
    ///         the namespace base slot is byte-identical.
    function test_Upgrade_PreservesEveryField() public {
        _populateEveryField();
        bytes32 base = _baseSlot();
        bytes32 baseWordBefore = vm.load(registryProxy, base);
        bytes32[4] memory rawBefore = _rawLedgerWords(base);
        bytes32 stateBefore = _stateDigest();

        address target = address(_rebateWindowTarget());
        vm.expectEmit(registryProxy);
        emit IERC1967.Upgraded(target);
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(target, "");

        assertEq(_upgradeVersion(), 2, "the new implementation is live");
        assertEq(vm.load(registryProxy, base), baseWordBefore, "base slot word identical before and after");
        bytes32[4] memory rawAfter = _rawLedgerWords(base);
        for (uint256 i = 0; i < rawAfter.length; i++) {
            assertEq(rawAfter[i], rawBefore[i], "fields without a getter are byte-identical");
        }
        assertEq(_stateDigest(), stateBefore, "every getter answers as before");
        assertEq(IMemeverseReferralRegistry(registryProxy).owner(), OWNER, "owner unchanged");
        assertEq(registry.isRegistrar(address(registrar)), true, "registrar whitelist unchanged");
        assertEq(registry.hook(), address(hook), "hook unchanged");
        assertEq(registry.epochStart(), GENESIS, "epoch clock unchanged");
        // Nothing is re-initialized by the upgrade: the initializer stays locked.
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        MemeverseReferralRegistryCore(registryProxy).initialize(STRANGER);
    }

    // -----------------------------------------------------------------
    // Window extension
    // -----------------------------------------------------------------

    /// @notice Lengthening the rebate window extends every relationship that is still valid.
    function test_Upgrade_StillValidRelationshipsAreExtended() public {
        address referee = _refereeAt(REFERRER, 1);
        uint64 firstTradeAt = _bindAndTrade(referee, REFERRER);
        vm.warp(firstTradeAt + 100 days);
        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + 730 days, "before the upgrade");

        _upgradeToRebateWindowTarget();

        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + LONG_REBATE_WINDOW, "rebate window extended");
        assertEq(registry.discountExpiresAt(referee), firstTradeAt + 365 days, "discount window not lengthened");
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T1_REBATE_BPS), "rebate as before");
        assertEq(discount, 0);
    }

    /// @notice A relationship whose rebate lapsed recovers when its first trade plus the new window is
    ///         still in the future; the rebate resumes, the discount does not (its window did not move).
    function test_Upgrade_ExpiredRebateRecovers_WhenTheNewWindowStillCoversNow() public {
        address referee = _refereeAt(REFERRER, 1);
        uint64 firstTradeAt = _bindAndTrade(referee, REFERRER);
        uint256 accruedBeforeExpiry = registry.pendingRebate(REFERRER, UUSD);

        vm.warp(firstTradeAt + 800 days);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "expired before the upgrade");
        assertEq(discount, 0);
        uint256 pendingBefore = registry.pendingRebate(REFERRER, UUSD);
        assertEq(pendingBefore, accruedBeforeExpiry, "nothing accrued while expired");

        _upgradeToRebateWindowTarget();

        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + LONG_REBATE_WINDOW, "beyond today");
        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T1_REBATE_BPS), "rebate restored");
        assertEq(discount, 0, "the discount window was not lengthened");
        assertEq(registry.pendingRebate(REFERRER, UUSD), pendingBefore + rebate, "only the new swap is credited");
    }

    /// @notice A relationship older than the new window stays expired.
    function test_Upgrade_ExpiredRelationship_StaysExpiredWhenTheNewWindowDoesNotReachNow() public {
        address referee = _refereeAt(REFERRER, 1);
        uint64 firstTradeAt = _bindAndTrade(referee, REFERRER);
        vm.warp(firstTradeAt + LONG_REBATE_WINDOW);

        _upgradeToRebateWindowTarget();

        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + LONG_REBATE_WINDOW, "equals now: lapsed");
        vm.recordLogs();
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0);
        assertEq(discount, 0);
        assertEq(_recordedLogCount(), 0, "nothing happens");
    }

    /// @notice The gap before the upgrade backfills nothing: no pending, no activity, no tier. Time
    ///         keeps running, so the relationship resumes in the current epoch, not where it left off.
    function test_Upgrade_TheGapBackfillsNothing() public {
        address referee = _refereeAt(REFERRER, 1);
        uint64 firstTradeAt = _bindAndTrade(referee, REFERRER);
        // Active in epoch 0, which lifted the referrer to tier 2 before the lapse.
        _activate(REFERRER, 10, 15, UUSD);
        assertEq(registry.referrerTier(REFERRER), 2);
        uint256 pendingBefore = registry.pendingRebate(REFERRER, UUSD);
        vm.warp(firstTradeAt + 730 days);
        (uint256 rebate,) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0);
        assertEq(registry.pendingRebate(REFERRER, UUSD), pendingBefore, "ledger frozen while expired");

        _upgradeToRebateWindowTarget();

        vm.recordLogs();
        (uint256 rebateNow, uint256 discountNow) = _referredSwap(referee, UUSD, SWAP_FEE);
        bytes32[] memory topics = _topic0s();

        // Only the swap that just happened is accounted.
        assertEq(registry.pendingRebate(REFERRER, UUSD), pendingBefore + rebateNow);
        assertGt(rebateNow, 0);
        assertEq(discountNow, 0);
        assertEq(topics.length, 3, "the tier of this swap, its rebate and its own activity, nothing else");
        assertEq(topics[0], IMemeverseReferralRegistry.ReferrerTierChanged.selector, "tier 2 -> 1 at day 730");
        assertEq(topics[1], IMemeverseReferralRegistry.ReferralRebateAccrued.selector, "rebate for this swap");
        assertEq(topics[2], IMemeverseReferralRegistry.RefereeActive.selector, "this swap's own activity");
        // Epoch 0's activity never carries over 24 epochs: the tier is 1 again, by the live rule.
        assertEq(registry.referrerTier(REFERRER), 1);
        for (uint64 epoch = 1; epoch < 24; epoch++) {
            assertEq(registry.activeCount(REFERRER, epoch), 0, "no activity was invented for the gap");
        }
        assertEq(registry.activeCount(REFERRER, 24), 1, "epoch 24 holds this swap's activity only");
        assertEq(registry.activeCount(REFERRER, 0), 15, "epoch 0 is untouched");
    }

    /// @notice Each window moves on its own: lengthening only the discount window brings a lapsed
    ///         discount back and leaves the rebate window where it was.
    function test_Upgrade_DiscountWindowCanBeLengthenedOnItsOwn() public {
        (address referrer, address referee) = _tiered(2, 2, 0);
        uint64 firstTradeAt = registry.bindingOf(referee).firstTradeAt;

        vm.warp(firstTradeAt + 400 days);
        // Fresh referees keep the referrer at tier 2 in the current epoch, so the discount is observable.
        _activate(referrer, 30, 15, UUSD);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, _share(SWAP_FEE, T2_REBATE_BPS), "rebate still running");
        assertEq(discount, 0, "discount lapsed after 365 days");

        // The prank targets the upgrade itself: it is spent by the next call, a deployment included.
        address target = address(new MemeverseReferralRegistryUpgradeableV2LongDiscount());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(target, "");

        assertEq(registry.discountExpiresAt(referee), firstTradeAt + LONG_DISCOUNT_WINDOW, "discount extended");
        assertEq(registry.referrerExpiresAt(referee), firstTradeAt + 730 days, "rebate window unchanged");
        vm.recordLogs();
        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        _assertRefereeDiscountAppliedLog(referee, referrer, UUSD, _share(SWAP_FEE, T2_DISCOUNT_BPS), 2);
        assertEq(discount, _share(SWAP_FEE, T2_DISCOUNT_BPS), "discount restored");
        assertEq(rebate, _share(SWAP_FEE, T2_REBATE_BPS));

        vm.warp(firstTradeAt + 800 days);
        (rebate, discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "the rebate window was not lengthened");
        assertEq(discount, 0, "and the longer discount window has lapsed too");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice ERC-7201 base slot of the Registry namespace.
    function _baseSlot() internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256("outrun.storage.MemeverseReferralRegistry")) - 1))
            & ~bytes32(uint256(0xff));
    }

    /// @notice Puts every field of the layout into a non-default state.
    function _populateEveryField() internal {
        boundOnly = _refereeAt(REFERRER, 10);
        boundThenTraded = _refereeAt(REFERRER, 11);
        tradedUnbound = _refereeAt(REFERRER, 12);

        assertTrue(_bind(boundOnly, REFERRER), "bound, never traded");
        assertTrue(_bind(boundThenTraded, REFERRER));
        vm.warp(GENESIS + 1 days);
        _firstSwap(boundThenTraded, address(0));
        _firstSwap(tradedUnbound, address(0));

        // Two referees qualify in epoch 0 with a fee of exactly the threshold, at the default setting,
        // so the pending ledger is non-zero. The stored setting changes afterwards: it only clamps later
        // swaps.
        _activate(REFERRER, 0, 2, UUSD);
        vm.prank(REFERRER);
        registry.setReferrerDiscountBps(900);
    }

    /// @notice Raw words of the fields that have no getter: the packed referrer settings word
    ///         (discountBps + lastTier), lastActiveEpoch and both words of one fee record.
    function _rawLedgerWords(bytes32 base) internal view returns (bytes32[4] memory words) {
        words[0] = vm.load(registryProxy, keccak256(abi.encode(REFERRER, uint256(base) + 1)));
        words[1] = vm.load(registryProxy, keccak256(abi.encode(_refereeAt(REFERRER, 0), uint256(base) + 4)));
        bytes32 epochFeeSlot =
            keccak256(abi.encode(UUSD, keccak256(abi.encode(_refereeAt(REFERRER, 0), uint256(base) + 3))));
        words[2] = vm.load(registryProxy, epochFeeSlot);
        words[3] = vm.load(registryProxy, bytes32(uint256(epochFeeSlot) + 1));
    }

    /// @notice Digest of everything the production getters expose about the populated state.
    /// @dev Excludes the two expiry views, which depend on the windows and are asserted separately.
    function _stateDigest() internal view returns (bytes32) {
        // All fields are ABI-static, so concatenating the groups preserves the original byte sequence.
        bytes memory accounts = abi.encode(
            registry.bindingOf(boundOnly),
            registry.bindingOf(boundThenTraded),
            registry.bindingOf(tradedUnbound),
            registry.referralSettings(REFERRER),
            registry.referralSettings(OTHER_REFERRER),
            registry.referrerTier(REFERRER),
            registry.activeCount(REFERRER, 0),
            registry.activeCount(REFERRER, 1),
            registry.pendingRebate(REFERRER, UUSD),
            registry.pendingRebate(OTHER_REFERRER, UUSD)
        );
        bytes memory config = abi.encode(
            registry.activityThreshold(UUSD),
            registry.activityThreshold(UETH),
            registry.activityThreshold(UBNB),
            registry.activityThreshold(PT),
            registry.isRegistrar(address(registrar)),
            registry.isRegistrar(STRANGER),
            registry.hook(),
            registry.epochStart()
        );
        return keccak256(bytes.concat(accounts, config));
    }

    /// @notice Version marker of the live implementation (1 for the deployed leaf, which has none).
    function _upgradeVersion() internal view returns (uint256) {
        (bool ok, bytes memory data) = registryProxy.staticcall(abi.encodeWithSignature("upgradeVersion()"));
        return ok ? abi.decode(data, (uint256)) : 1;
    }

    /// @notice Deploys the rebate-window extension target.
    function _rebateWindowTarget() internal returns (MemeverseReferralRegistryUpgradeableV2 v2) {
        v2 = new MemeverseReferralRegistryUpgradeableV2();
    }

    /// @notice Owner-upgrades the fixture Registry to the rebate-window extension target with no data.
    function _upgradeToRebateWindowTarget() internal {
        address target = address(_rebateWindowTarget());
        vm.prank(OWNER);
        UUPSUpgradeable(registryProxy).upgradeToAndCall(target, "");
    }
}
