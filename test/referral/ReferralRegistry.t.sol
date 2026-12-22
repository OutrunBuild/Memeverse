// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {OutrunOwnable} from "../../src/common/access/OutrunOwnable.sol";
import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../src/referral/MemeverseReferralRegistryUpgradeable.sol";

import {ReferralHookMock} from "../mocks/referral/ReferralHookMock.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";
import {ReferralRegistryTestBase} from "./ReferralRegistryTestBase.sol";

/// @title ReferralRegistryFixture
/// @notice Shared deployment of the referral Registry for the Registry test suites.
/// @dev Deploys the production Registry the way the deployment order does: implementation, UUPS proxy
///      with `initialize(owner)`, then the owner's configuration (registrar whitelist, hook, activity
///      thresholds). The hook is `ReferralHookMock` and the registrar is `ReferralRegistrarMock`. The
///      clock is pinned so `setHook` stamps a known `epochStart`.
abstract contract ReferralRegistryFixture is ReferralRegistryTestBase {
    address internal constant OWNER = address(0xA11CE);
    /// @dev An account with no role at all.
    address internal constant STRANGER = address(0xBADBAD);

    address internal constant REFERRER = address(0xCAFE0001);
    address internal constant OTHER_REFERRER = address(0xCAFE0002);
    address internal constant REFEREE = address(0xBEEF0001);
    address internal constant OTHER_REFEREE = address(0xBEEF0002);

    /// @dev Eligible currencies and their activity thresholds.
    address internal constant UUSD = address(0x1001);
    address internal constant UETH = address(0x1002);
    address internal constant UBNB = address(0x1003);
    uint256 internal constant UUSD_THRESHOLD = 35e6;
    uint256 internal constant UETH_THRESHOLD = 0.02 ether;
    uint256 internal constant UBNB_THRESHOLD = 0.05 ether;

    /// @dev A currency with no threshold, such as a PT or POL: ineligible by construction.
    address internal constant PT = address(0x2001);

    /// @dev Timestamp the suite starts at; `setHook` stamps it as `epochStart`.
    uint64 internal constant GENESIS = 1_700_000_000;

    address internal registryProxy;

    /// @dev Hook and registrar of the second Registry that `_secondChain` deploys.
    ReferralHookMock internal otherChainHook;
    ReferralRegistrarMock internal otherChainRegistrar;

    /// @notice Deploys and configures one Registry behind its proxy.
    function setUp() public virtual {
        vm.warp(GENESIS);
        registryProxy = _deployRegistry();
        registry = IMemeverseReferralRegistry(registryProxy);
        hook = new ReferralHookMock();
        hook.setReferralRegistry(registryProxy);
        // The Registry accepts a non-zero threshold only for a currency the bound hook supports.
        hook.setProtocolFeeCurrency(Currency.wrap(UUSD), true);
        hook.setProtocolFeeCurrency(Currency.wrap(UETH), true);
        hook.setProtocolFeeCurrency(Currency.wrap(UBNB), true);
        registrar = new ReferralRegistrarMock(registryProxy);

        vm.startPrank(OWNER);
        registry.setRegistrar(address(registrar), true);
        registry.setHook(address(hook));
        registry.setActivityThreshold(UUSD, UUSD_THRESHOLD);
        registry.setActivityThreshold(UETH, UETH_THRESHOLD);
        registry.setActivityThreshold(UBNB, UBNB_THRESHOLD);
        vm.stopPrank();
    }

    /// @notice Whether a topic list contains a selector.
    function _hasTopic(bytes32[] memory topics, bytes32 topic) internal pure returns (bool) {
        for (uint256 i = 0; i < topics.length; i++) {
            if (topics[i] == topic) {
                return true;
            }
        }
        return false;
    }

    /// @notice A second Registry, with nothing configured.
    function _freshRegistry() internal returns (address proxy, IMemeverseReferralRegistry fresh) {
        proxy = _deployRegistry();
        fresh = IMemeverseReferralRegistry(proxy);
    }

    /// @notice Deploys the production implementation behind a UUPS proxy initialized with `OWNER`.
    /// @return proxy The Registry proxy address.
    function _deployRegistry() internal returns (address proxy) {
        MemeverseReferralRegistryUpgradeable implementation = new MemeverseReferralRegistryUpgradeable();
        proxy = address(
            new ERC1967Proxy(address(implementation), abi.encodeCall(MemeverseReferralRegistryCore.initialize, (OWNER)))
        );
    }

    /// @notice Binds through the whitelisted registrar mock.
    function _bind(address referee, address referrer) internal returns (bool bound) {
        bound = registrar.bind(referee, referrer);
    }

    /// @notice Runs the hook side of a first public swap.
    function _firstSwap(address referee, address referrerHint)
        internal
        returns (address referrer, uint64 firstTradeAt)
    {
        vm.prank(address(hook));
        (referrer, firstTradeAt) = registry.onFirstSwap(referee, referrerHint);
    }

    /// @notice Runs the hook side of one referred swap without a referrer address and mirrors the rebate
    ///         into the hook custody.
    function _referredSwap(address referee, address currency, uint256 protocolFee)
        internal
        returns (uint256 rebate, uint256 discount)
    {
        return _referredSwapWithHint(referee, address(0), currency, protocolFee);
    }

    /// @notice Runs the hook side of one referred swap carrying `referrerHint`, the address the swap's hook
    ///         data would hold, and mirrors the rebate into the hook custody.
    function _referredSwapWithHint(address referee, address referrerHint, address currency, uint256 protocolFee)
        internal
        returns (uint256 rebate, uint256 discount)
    {
        vm.prank(address(hook));
        (rebate, discount) = registry.onReferredSwap(referee, referrerHint, currency, protocolFee);
        // Settlement step of the real hook: the rebate is taken into custody as it is accrued.
        hook.recordRebate(currency, rebate);
    }

    /// @notice Binds `referrer` to `referee` through the registrar, then starts the trade clock.
    /// @return firstTradeAt Timestamp of the first trade.
    function _bindAndTrade(address referee, address referrer) internal returns (uint64 firstTradeAt) {
        assertTrue(_bind(referee, referrer), "registrar binding must succeed on an empty slot");
        (, firstTradeAt) = _firstSwap(referee, address(0));
    }

    /// @notice Counts the logs recorded since the last `vm.recordLogs()`.
    /// @dev Reading the recorded logs consumes them: read once per recording window.
    function _recordedLogCount() internal view returns (uint256 count) {
        Vm.Log[] memory entries = vm.getRecordedLogs();
        count = entries.length;
    }

    /// @notice One share of a protocol fee: `bps` out of the 3500 bps protocol share, rounded down.
    function _share(uint256 protocolFee, uint256 bps) internal pure returns (uint256) {
        return protocolFee * bps / 3_500;
    }

    /// @notice A distinct referrer address per index.
    function _referrerAt(uint256 index) internal pure returns (address) {
        return address(uint160(0xC0DE0000 + index));
    }

    /// @notice A deterministic referee address of a referrer: never zero, distinct per index, and
    ///         distinct per referrer.
    function _refereeAt(address referrer, uint256 index) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode(referrer, index))) | 1));
    }

    /// @notice Makes `count` referees of `referrer` qualify in `currency` at the current time, each with
    ///         one swap of exactly that currency's activity threshold.
    function _activate(address referrer, uint256 firstIndex, uint256 count, address currency) internal {
        uint256 fee = registry.activityThreshold(currency);
        for (uint256 i = firstIndex; i < firstIndex + count; i++) {
            address referee = _refereeAt(referrer, i);
            _bindAndTrade(referee, referrer);
            _referredSwap(referee, currency, fee);
        }
    }

    /// @notice First topics of the logs recorded since the last `vm.recordLogs()`.
    /// @dev Reading the recorded logs consumes them: read once per recording window.
    function _topic0s() internal view returns (bytes32[] memory topic0) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        topic0 = new bytes32[](logs.length);
        for (uint256 i = 0; i < logs.length; i++) {
            topic0[i] = logs[i].topics.length > 0 ? logs[i].topics[0] : bytes32(0);
        }
    }

    /// @notice The first log recorded since the last `vm.recordLogs()` that carries `topic0`.
    /// @dev Reverts when no recorded log carries the topic, so an event that was not emitted cannot pass
    ///      as an empty log. Reading the recorded logs consumes them: read once per recording window.
    function _findLog(bytes32 topic0) internal view returns (Vm.Log memory found) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                return logs[i];
            }
        }
        revert("no recorded log carries this topic");
    }

    /// @notice Asserts that the recorded logs hold a `RefereeActive` event of the Registry with these fields.
    function _assertRefereeActiveLog(address referee, address referrer, uint64 epoch) internal view {
        Vm.Log memory log = _findLog(IMemeverseReferralRegistry.RefereeActive.selector);
        assertEq(log.emitter, registryProxy, "RefereeActive emitter");
        assertEq(log.topics.length, 3, "RefereeActive topic count");
        assertEq(log.topics[1], bytes32(uint256(uint160(referee))), "RefereeActive referee");
        assertEq(log.topics[2], bytes32(uint256(uint160(referrer))), "RefereeActive referrer");
        assertEq(log.data, abi.encode(epoch), "RefereeActive epoch");
    }

    /// @notice Asserts that the recorded logs hold a `RefereeDiscountApplied` event of the Registry with
    ///         these fields.
    function _assertRefereeDiscountAppliedLog(
        address referee,
        address referrer,
        address currency,
        uint256 amount,
        uint8 tier
    ) internal view {
        Vm.Log memory log = _findLog(IMemeverseReferralRegistry.RefereeDiscountApplied.selector);
        assertEq(log.emitter, registryProxy, "RefereeDiscountApplied emitter");
        assertEq(log.topics.length, 4, "RefereeDiscountApplied topic count");
        assertEq(log.topics[1], bytes32(uint256(uint160(referee))), "RefereeDiscountApplied referee");
        assertEq(log.topics[2], bytes32(uint256(uint160(referrer))), "RefereeDiscountApplied referrer");
        assertEq(log.topics[3], bytes32(uint256(uint160(currency))), "RefereeDiscountApplied currency");
        assertEq(log.data, abi.encode(amount, tier), "RefereeDiscountApplied amount and tier");
    }

    /// @notice Asserts that the recorded logs hold a `ReferrerTierChanged` event of the Registry with these
    ///         fields.
    function _assertReferrerTierChangedLog(address referrer, uint8 oldTier, uint8 newTier, uint64 epoch) internal view {
        Vm.Log memory log = _findLog(IMemeverseReferralRegistry.ReferrerTierChanged.selector);
        assertEq(log.emitter, registryProxy, "ReferrerTierChanged emitter");
        assertEq(log.topics.length, 2, "ReferrerTierChanged topic count");
        assertEq(log.topics[1], bytes32(uint256(uint160(referrer))), "ReferrerTierChanged referrer");
        assertEq(log.data, abi.encode(oldTier, newTier, epoch), "ReferrerTierChanged tiers and epoch");
    }

    /// @notice A second Registry, with its own hook, registrar and UUSD threshold.
    /// @return otherChain The second Registry; its hook and registrar are kept in `otherChainHook` and
    ///         `otherChainRegistrar`.
    function _secondChain() internal returns (IMemeverseReferralRegistry otherChain) {
        address proxy = _deployRegistry();
        otherChain = IMemeverseReferralRegistry(proxy);
        otherChainHook = new ReferralHookMock();
        otherChainHook.setReferralRegistry(proxy);
        otherChainHook.setProtocolFeeCurrency(Currency.wrap(UUSD), true);
        otherChainRegistrar = new ReferralRegistrarMock(proxy);

        vm.startPrank(OWNER);
        otherChain.setRegistrar(address(otherChainRegistrar), true);
        otherChain.setHook(address(otherChainHook));
        otherChain.setActivityThreshold(UUSD, UUSD_THRESHOLD);
        vm.stopPrank();
    }

    /// @notice Asserts a binding record field by field.
    function _assertBinding(address referee, address referrer, uint64 boundAt, uint64 firstTradeAt) internal view {
        IMemeverseReferralRegistry.Binding memory binding = registry.bindingOf(referee);
        assertEq(binding.referrer, referrer, "binding referrer");
        assertEq(binding.boundAt, boundAt, "binding timestamp");
        assertEq(binding.firstTradeAt, firstTradeAt, "first trade timestamp");
        assertEq(registry.referrerOf(referee), referrer, "referrerOf");
        assertEq(registry.hasTraded(referee), firstTradeAt != 0, "hasTraded");
    }

    /// @notice Sets up a tiered referrer with `activeReferees` active referees, its discount setting and a
    ///         referee bound to it that has traded once.
    function _tiered(uint256 refIndex, uint8 tier, uint16 settingBps)
        internal
        returns (address referrer, address referee)
    {
        referrer = _referrerAt(100 + refIndex);
        uint256 activeReferees = tier == 3 ? 50 : tier == 2 ? 15 : 0;
        _activate(referrer, 0, activeReferees, UUSD);
        vm.prank(referrer);
        registry.setReferrerDiscountBps(settingBps);
        referee = _refereeAt(referrer, 200);
        _bindAndTrade(referee, referrer);
    }
}

/// @title ReferralRegistryTest
/// @notice Deployment and initialization, the binding state machine and its two write paths, the
///         registrar whitelist, address validation, and the permission matrix of the Registry.
contract ReferralRegistryTest is ReferralRegistryFixture {
    // -----------------------------------------------------------------
    // Deployment and initialization
    // -----------------------------------------------------------------

    /// @notice The proxy initializer refuses a zero owner with the Registry's named error.
    function test_Initialize_RevertIf_ZeroOwner() public {
        MemeverseReferralRegistryUpgradeable implementation = new MemeverseReferralRegistryUpgradeable();
        vm.expectRevert(IMemeverseReferralRegistry.ZeroAddress.selector);
        new ERC1967Proxy(
            address(implementation), abi.encodeCall(MemeverseReferralRegistryCore.initialize, (address(0)))
        );
    }

    /// @notice `initialize` writes the owner the Registry answers with.
    function test_Initialize_SetsOwner() public view {
        assertEq(IMemeverseReferralRegistry(registryProxy).owner(), OWNER, "owner");
    }

    /// @notice The proxy cannot be initialized a second time.
    function test_Initialize_CannotRunTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        MemeverseReferralRegistryCore(registryProxy).initialize(STRANGER);
    }

    /// @notice The bare implementation is locked: its initializer is disabled in the constructor.
    function test_Implementation_InitializersDisabled() public {
        MemeverseReferralRegistryUpgradeable implementation = new MemeverseReferralRegistryUpgradeable();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(STRANGER);
    }

    /// @notice Ownership cannot be renounced: the Registry has no `renounceOwnership` entry point at all,
    ///         so a low-level call of that selector reverts and the owner is unchanged.
    function test_RenounceOwnership_Disabled() public {
        vm.prank(OWNER);
        (bool success, bytes memory returnData) = registryProxy.call(abi.encodeWithSignature("renounceOwnership()"));
        assertFalse(success, "the Registry has no renounceOwnership entry point");
        assertEq(returnData.length, 0, "the call fails without a revert reason");
        assertEq(IMemeverseReferralRegistry(registryProxy).owner(), OWNER, "owner unchanged");
    }

    /// @notice `transferOwnership` is owner-only, refuses the zero address with the base's named error and
    ///         announces every change with `OwnershipTransferred`. Ownership can never be renounced.
    function test_TransferOwnership_OwnerOnlyAndAnnounced() public {
        address newOwner = address(0xA11CE2);

        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, STRANGER));
        OutrunOwnable(registryProxy).transferOwnership(newOwner);

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableInvalidOwner.selector, address(0)));
        OutrunOwnable(registryProxy).transferOwnership(address(0));

        vm.expectEmit(true, true, false, false, registryProxy);
        emit OutrunOwnable.OwnershipTransferred(OWNER, newOwner);
        vm.prank(OWNER);
        OutrunOwnable(registryProxy).transferOwnership(newOwner);
        assertEq(OutrunOwnable(registryProxy).owner(), newOwner, "owner moved");

        // The former owner lost every owner-only entry point.
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, OWNER));
        registry.setActivityThreshold(PT, 1);
    }

    /// @notice `setHook` stamps the epoch clock and announces both the hook and the clock start.
    function test_SetHook_EventsAndEpochStart() public {
        (address freshProxy, IMemeverseReferralRegistry fresh) = _freshRegistry();
        ReferralHookMock otherHook = new ReferralHookMock();
        otherHook.setReferralRegistry(freshProxy);
        vm.warp(GENESIS + 1 days);

        vm.expectEmit(freshProxy);
        emit IMemeverseReferralRegistry.HookUpdated(address(otherHook));
        vm.expectEmit(freshProxy);
        emit IMemeverseReferralRegistry.EpochStarted(uint64(block.timestamp));
        vm.prank(OWNER);
        fresh.setHook(address(otherHook));

        assertEq(fresh.hook(), address(otherHook), "hook");
        assertEq(fresh.epochStart(), uint64(block.timestamp), "epoch clock starts at setHook");
    }

    /// @notice A zero hook is rejected with the named error.
    function test_SetHook_RevertIf_ZeroAddress() public {
        (, IMemeverseReferralRegistry fresh) = _freshRegistry();
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.ZeroAddress.selector);
        fresh.setHook(address(0));
    }

    /// @notice The hook must point back at this Registry; a hook bound elsewhere is a deployment mistake.
    function test_SetHook_RevertIf_HookPointsAtAnotherRegistry() public {
        (, IMemeverseReferralRegistry fresh) = _freshRegistry();
        ReferralHookMock foreignHook = new ReferralHookMock();
        foreignHook.setReferralRegistry(address(0xDEAD));

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.HookMismatch.selector);
        fresh.setHook(address(foreignHook));
        assertEq(fresh.hook(), address(0), "hook stays unset after the rejected call");
    }

    /// @notice `setHook` is one-shot: a second call reverts even with the same hook.
    function test_SetHook_RevertIf_AlreadySet() public {
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.HookAlreadySet.selector);
        registry.setHook(address(hook));

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.HookAlreadySet.selector);
        registry.setHook(address(0xCAFE99));
        assertEq(registry.hook(), address(hook), "hook unchanged");
    }

    /// @notice The hook pointer is checked against the proxy that calls `setHook`: a hook bound to a
    ///         different Registry proxy is rejected.
    function test_SetHook_RevertIf_HookPointsAtAnotherProxy() public {
        // The fixture hook points at the fixture proxy, so it cannot serve a second Registry.
        (address otherProxy, IMemeverseReferralRegistry other) = _freshRegistry();
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.HookMismatch.selector);
        other.setHook(address(hook));
        assertNotEq(otherProxy, registryProxy);
    }

    /// @notice A zero currency is rejected for a threshold, including a zero amount.
    function test_SetActivityThreshold_RevertIf_ZeroCurrency() public {
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidThreshold.selector);
        registry.setActivityThreshold(address(0), 1);

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidThreshold.selector);
        registry.setActivityThreshold(address(0), 0);
    }

    /// @notice A non-zero threshold requires a bound hook; zero is accepted without one.
    function test_SetActivityThreshold_RevertIf_HookNotBound() public {
        (, IMemeverseReferralRegistry fresh) = _freshRegistry();

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseReferralRegistry.HookNotBound.selector);
        fresh.setActivityThreshold(UUSD, 1);

        vm.prank(OWNER);
        fresh.setActivityThreshold(UUSD, 0);
        assertEq(fresh.activityThreshold(UUSD), 0, "zero threshold accepted without a hook");
    }

    /// @notice A non-zero threshold requires the bound hook to support the currency, and the error names
    ///         both the hook and the currency.
    function test_SetActivityThreshold_RevertIf_CurrencyUnsupportedByHook() public {
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseReferralRegistry.ActivityThresholdCurrencyUnsupported.selector, address(hook), PT
            )
        );
        registry.setActivityThreshold(PT, 1);
        assertEq(registry.activityThreshold(PT), 0, "threshold untouched by the rejected call");
    }

    /// @notice A non-zero threshold succeeds when the bound hook supports the currency.
    function test_SetActivityThreshold_AllowedWhenHookSupportsCurrency() public {
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ActivityThresholdUpdated(UUSD, UUSD_THRESHOLD, UUSD_THRESHOLD + 1);
        vm.prank(OWNER);
        registry.setActivityThreshold(UUSD, UUSD_THRESHOLD + 1);
        assertEq(registry.activityThreshold(UUSD), UUSD_THRESHOLD + 1, "threshold written");
    }

    /// @notice Zero is always accepted: it works for a currency the hook does not support and clears an
    ///         existing threshold of a supported currency.
    function test_SetActivityThreshold_ZeroAlwaysAllowed() public {
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseReferralRegistry.ActivityThresholdCurrencyUnsupported.selector, address(hook), PT
            )
        );
        registry.setActivityThreshold(PT, 1);

        vm.prank(OWNER);
        registry.setActivityThreshold(PT, 0);
        assertEq(registry.activityThreshold(PT), 0, "zero accepted for an unsupported currency");

        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ActivityThresholdUpdated(UUSD, UUSD_THRESHOLD, 0);
        vm.prank(OWNER);
        registry.setActivityThreshold(UUSD, 0);
        assertEq(registry.activityThreshold(UUSD), 0, "zero clears a supported currency");
    }

    /// @notice Threshold updates announce old and new values, and zero disables a currency.
    function test_SetActivityThreshold_EventsAndZeroDisables() public {
        hook.setProtocolFeeCurrency(Currency.wrap(PT), true);
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ActivityThresholdUpdated(PT, 0, 1_000);
        vm.prank(OWNER);
        registry.setActivityThreshold(PT, 1_000);
        assertEq(registry.activityThreshold(PT), 1_000);

        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ActivityThresholdUpdated(PT, 1_000, 0);
        vm.prank(OWNER);
        registry.setActivityThreshold(PT, 0);
        assertEq(registry.activityThreshold(PT), 0, "zero disables");
    }

    // -----------------------------------------------------------------
    // Binding state machine
    // -----------------------------------------------------------------

    /// @notice UNBOUND -> LOCAL through a registrar. The trade clock does not start.
    function test_State_UnboundTo_Local_ByRegistrar() public {
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferralBound(REFEREE, REFERRER, GENESIS);

        assertTrue(_bind(REFEREE, REFERRER), "empty slot binds");

        _assertBinding(REFEREE, REFERRER, GENESIS, 0);
    }

    /// @notice UNBOUND -> LOCAL through a first swap carrying a valid referrer hint. Binding and clock
    ///         start are the same event.
    function test_State_UnboundTo_Local_ByFirstSwapWithHint() public {
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferralBound(REFEREE, REFERRER, GENESIS);
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.RefereeFirstTrade(REFEREE, REFERRER, GENESIS);

        (address referrer, uint64 firstTradeAt) = _firstSwap(REFEREE, REFERRER);

        assertEq(referrer, REFERRER, "returned referrer");
        assertEq(firstTradeAt, GENESIS, "returned clock");
        _assertBinding(REFEREE, REFERRER, GENESIS, GENESIS);
    }

    /// @notice UNBOUND -> TRADED_UNBOUND: a first swap without a usable hint only starts the clock.
    function test_State_UnboundTo_TradedUnbound_ByFirstSwapWithoutHint() public {
        for (uint256 i = 0; i < 2; i++) {
            // A zero hint and a hint equal to the referee are both "no referrer".
            address referee = _refereeAt(REFEREE, i);
            address uselessHint = i == 0 ? address(0) : referee;

            vm.expectEmit(registryProxy);
            emit IMemeverseReferralRegistry.RefereeFirstTrade(referee, address(0), GENESIS);
            (address referrer, uint64 firstTradeAt) = _firstSwap(referee, uselessHint);

            assertEq(referrer, address(0), "no referrer");
            assertEq(firstTradeAt, GENESIS, "clock started");
            _assertBinding(referee, address(0), 0, GENESIS);
        }
    }

    /// @notice TRADED_UNBOUND is closed to registrars for good, whatever referrer they bring.
    function test_State_TradedUnbound_RejectsRegistrarPermanently() public {
        (, uint64 firstTradeAt) = _firstSwap(REFEREE, address(0));
        vm.recordLogs();

        assertFalse(_bind(REFEREE, REFERRER), "registrar cannot bind after the first trade");

        assertEq(_recordedLogCount(), 0, "no event");
        _assertBinding(REFEREE, address(0), 0, firstTradeAt);
    }

    /// @notice TRADED_UNBOUND ignores a referrer hint for good: a repeated first-swap call (the hook
    ///         never makes one, it is defensive) answers with the existing state and writes nothing.
    function test_State_TradedUnbound_IgnoresFirstSwapHintPermanently() public {
        (, uint64 firstTradeAt) = _firstSwap(REFEREE, address(0));
        vm.warp(GENESIS + 30 days);
        vm.recordLogs();

        (address referrer, uint64 clock) = _firstSwap(REFEREE, REFERRER);

        assertEq(referrer, address(0), "hint ignored");
        assertEq(clock, firstTradeAt, "clock not moved");
        assertEq(_recordedLogCount(), 0, "no event");
    }

    /// @notice LOCAL is final for registrars: neither the same nor another referrer rebinds it.
    function test_State_Local_RejectsRegistrarRebind() public {
        assertTrue(_bind(REFEREE, REFERRER));
        vm.recordLogs();

        assertFalse(_bind(REFEREE, REFERRER), "same referrer");
        assertFalse(_bind(REFEREE, OTHER_REFERRER), "other referrer");

        assertEq(_recordedLogCount(), 0, "no event");
        _assertBinding(REFEREE, REFERRER, GENESIS, 0);
    }

    /// @notice LOCAL keeps its binding when the first swap carries another address: the address is the
    ///         referrer of that one swap, which the first-trade event names, and no binding event is emitted.
    function test_State_Local_KeepsTheBindingButTheHintAttributesTheFirstSwap() public {
        assertTrue(_bind(REFEREE, REFERRER));
        vm.recordLogs();

        (address referrer,) = _firstSwap(REFEREE, OTHER_REFERRER);

        assertEq(referrer, REFERRER, "the returned referrer is the binding the hook mirrors");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "only the first-trade event");
        assertEq(logs[0].topics[0], IMemeverseReferralRegistry.RefereeFirstTrade.selector, "the first-trade event");
        assertEq(logs[0].topics[2], bytes32(uint256(uint160(OTHER_REFERRER))), "the first-trade event names the hint");
        _assertBinding(REFEREE, REFERRER, GENESIS, GENESIS);
    }

    /// @notice LOCAL survives the end of both windows: expiry stops the economics, not the binding.
    function test_State_Local_SurvivesExpiry() public {
        uint64 firstTradeAt = _bindAndTrade(REFEREE, REFERRER);

        vm.warp(firstTradeAt + 730 days);

        // `boundAt` is the registrar binding time, which happens to equal the first trade here.
        _assertBinding(REFEREE, REFERRER, GENESIS, firstTradeAt);
    }

    /// @notice The hook asks once per referee; a repeated call is idempotent and never moves the clock.
    function test_FirstSwap_IsIdempotentAfterFirstTrade() public {
        (address referrer, uint64 firstTradeAt) = _firstSwap(REFEREE, REFERRER);
        vm.warp(firstTradeAt + 90 days);
        vm.recordLogs();

        (address again, uint64 clock) = _firstSwap(REFEREE, OTHER_REFERRER);

        assertEq(again, referrer, "existing referrer");
        assertEq(clock, firstTradeAt, "clock not moved");
        assertEq(_recordedLogCount(), 0, "no event");
        _assertBinding(REFEREE, REFERRER, firstTradeAt, firstTradeAt);
    }

    /// @notice Both windows run from the first trade, not from the time of an earlier registrar binding.
    function test_FirstSwap_ClockStartsAtFirstTradeNotAtBinding() public {
        assertTrue(_bind(REFEREE, REFERRER));
        vm.warp(GENESIS + 100 days);

        (, uint64 firstTradeAt) = _firstSwap(REFEREE, address(0));

        assertEq(firstTradeAt, GENESIS + 100 days, "clock starts at the first trade");
        assertEq(registry.bindingOf(REFEREE).boundAt, GENESIS, "binding keeps its own timestamp");
        assertEq(registry.referrerExpiresAt(REFEREE), firstTradeAt + 730 days);
        assertEq(registry.discountExpiresAt(REFEREE), firstTradeAt + 365 days);
    }

    /// @notice No path replaces an existing binding: a registrar, a first swap and a repeated first swap all
    ///         leave `referrer` and `boundAt` as they were.
    function test_Binding_IsNeverReplaced() public {
        assertTrue(_bind(REFEREE, REFERRER));
        uint64 boundAt = registry.bindingOf(REFEREE).boundAt;

        assertFalse(_bind(REFEREE, OTHER_REFERRER), "registrar");
        _firstSwap(REFEREE, OTHER_REFERRER);
        _firstSwap(REFEREE, address(0));
        _referredSwapWithHint(REFEREE, OTHER_REFERRER, UUSD, 1_000);

        IMemeverseReferralRegistry.Binding memory binding = registry.bindingOf(REFEREE);
        assertEq(binding.referrer, REFERRER, "referrer never moves");
        assertEq(binding.boundAt, boundAt, "boundAt never moves");
    }

    // -----------------------------------------------------------------
    // Initialization and the deleted cross-chain surface
    // -----------------------------------------------------------------

    /// @notice `initialize` writes the owner and nothing else: no hook, no thresholds, no registrars.
    function test_Initialize_WritesOnlyTheOwner() public {
        (address freshProxy, IMemeverseReferralRegistry fresh) = _freshRegistry();

        assertEq(fresh.owner(), OWNER, "owner");
        assertEq(fresh.hook(), address(0), "no hook");
        assertEq(fresh.epochStart(), 0, "no epoch clock");
        assertEq(fresh.activityThreshold(UUSD), 0, "no threshold");
        assertFalse(fresh.isRegistrar(address(registrar)), "no registrar");
        assertFalse(fresh.hasTraded(REFEREE), "no trade clock");
        assertNotEq(freshProxy, address(0));
    }

    /// @notice The Registry's external surface has no cross-chain sync entry points and no LayerZero
    ///         configuration: those selectors revert with no data and change nothing.
    function test_ExternalSurface_HasNoCrossChainSyncEntryPoints() public {
        bytes4[7] memory selectors = [
            bytes4(keccak256("requestSync(address,uint32)")),
            bytes4(keccak256("quoteSync(address,uint32)")),
            bytes4(keccak256("peers(uint32)")),
            bytes4(keccak256("setPeer(uint32,bytes32)")),
            bytes4(keccak256("endpoint()")),
            bytes4(keccak256("setDelegate(address)")),
            bytes4(keccak256("delegate()"))
        ];
        for (uint256 i = 0; i < selectors.length; i++) {
            (bool success, bytes memory returnData) = registryProxy.call(abi.encodeWithSelector(selectors[i]));
            assertFalse(success, "the selector must not exist on the Registry");
            assertEq(returnData.length, 0, "no revert reason");
        }
        assertEq(registry.hook(), address(hook), "hook untouched");
        _assertBinding(REFEREE, address(0), 0, 0);
    }

    // -----------------------------------------------------------------
    // Registrar whitelist and address validation
    // -----------------------------------------------------------------

    /// @notice Only whitelisted registrars may bind; everyone else gets `NotRegistrar`.
    function test_RevertIf_BindReferral_CallerIsNotRegistrar() public {
        address[3] memory callers = [STRANGER, address(hook), OWNER];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(IMemeverseReferralRegistry.NotRegistrar.selector);
            registry.bindReferral(REFEREE, REFERRER);
        }
        _assertBinding(REFEREE, address(0), 0, 0);
    }

    /// @notice Removing a registrar takes effect immediately; re-adding restores it.
    function test_Registrar_RemovedFromWhitelist_RevertsNotRegistrar() public {
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.RegistrarUpdated(address(registrar), false);
        vm.prank(OWNER);
        registry.setRegistrar(address(registrar), false);
        assertFalse(registry.isRegistrar(address(registrar)));

        vm.expectRevert(IMemeverseReferralRegistry.NotRegistrar.selector);
        registrar.bind(REFEREE, REFERRER);

        vm.prank(OWNER);
        registry.setRegistrar(address(registrar), true);
        assertTrue(_bind(REFEREE, REFERRER), "re-added registrar binds again");
    }

    /// @notice A zero referee, a zero referrer and a self-referral are rejected with named errors.
    function test_RevertIf_BindReferral_AddressIsInvalid() public {
        vm.expectRevert(IMemeverseReferralRegistry.ZeroAddress.selector);
        registrar.bind(address(0), REFERRER);

        vm.expectRevert(IMemeverseReferralRegistry.ZeroAddress.selector);
        registrar.bind(REFEREE, address(0));

        vm.expectRevert(IMemeverseReferralRegistry.SelfReferral.selector);
        registrar.bind(REFEREE, REFEREE);

        _assertBinding(REFEREE, address(0), 0, 0);
    }

    /// @notice The caller is checked before the addresses: a stranger gets `NotRegistrar` even for a
    ///         self-referral.
    function test_BindReferral_ChecksCallerBeforeAddresses() public {
        vm.prank(STRANGER);
        vm.expectRevert(IMemeverseReferralRegistry.NotRegistrar.selector);
        registry.bindReferral(REFEREE, REFEREE);
    }

    // -----------------------------------------------------------------
    // Permission matrix
    // -----------------------------------------------------------------

    /// @notice Every account other than the bound hook is `NotHook` for the swap accounting.
    function test_RevertIf_SwapAccounting_CallerIsNotHook() public {
        address[3] memory callers = [STRANGER, address(registrar), OWNER];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
            registry.onFirstSwap(REFEREE, REFERRER);

            vm.prank(callers[i]);
            vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
            registry.onReferredSwap(REFEREE, address(0), UUSD, 100);
        }
        _assertBinding(REFEREE, address(0), 0, 0);
    }

    /// @notice Until `setHook`, nobody can account a swap: the first public swap fails closed.
    function test_RevertIf_HookNotBound_SwapAccountingFailsClosed() public {
        (, IMemeverseReferralRegistry fresh) = _freshRegistry();
        ReferralHookMock anyHook = new ReferralHookMock();

        vm.prank(address(anyHook));
        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        fresh.onFirstSwap(REFEREE, REFERRER);

        vm.prank(address(anyHook));
        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        fresh.onReferredSwap(REFEREE, address(0), UUSD, 100);

        assertFalse(fresh.hasTraded(REFEREE), "no trade clock was started");
    }

    /// @notice Every owner setter rejects a non-owner with the OZ error, and writes nothing.
    function test_RevertIf_OwnerSetter_CalledByNonOwner() public {
        address[3] memory callers = [STRANGER, address(registrar), address(hook)];
        for (uint256 i = 0; i < callers.length; i++) {
            address caller = callers[i];

            vm.prank(caller);
            vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, caller));
            registry.setRegistrar(caller, true);

            vm.prank(caller);
            vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, caller));
            registry.setHook(caller);

            vm.prank(caller);
            vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, caller));
            registry.setActivityThreshold(PT, 1);

            // The whitelist is exactly what it was: the registrar mock has been listed since `setUp`.
            assertEq(registry.isRegistrar(caller), caller == address(registrar), "registrar whitelist untouched");
        }
        assertEq(registry.hook(), address(hook), "hook untouched");
        assertEq(registry.activityThreshold(PT), 0, "threshold untouched");
    }

    /// @notice A referrer only sets its own discount, and a setting above 1500 bps is rejected.
    function test_SetReferrerDiscountBps_OnlyChangesCallerAndRejectsAboveMax() public {
        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferrerSplitUpdated(REFERRER, 0, 900);
        vm.prank(REFERRER);
        registry.setReferrerDiscountBps(900);

        assertEq(registry.referralSettings(REFERRER), 900, "caller's setting");
        assertEq(registry.referralSettings(OTHER_REFERRER), 0, "nobody else's setting");

        vm.expectEmit(registryProxy);
        emit IMemeverseReferralRegistry.ReferrerSplitUpdated(REFERRER, 900, 1_500);
        vm.prank(REFERRER);
        registry.setReferrerDiscountBps(1_500);
        assertEq(registry.referralSettings(REFERRER), 1_500, "the cap itself is allowed");

        vm.prank(REFERRER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidDiscount.selector);
        registry.setReferrerDiscountBps(1_501);
        assertEq(registry.referralSettings(REFERRER), 1_500, "setting untouched by the rejected call");
    }

    /// @notice A registrar writes relationships only: it cannot start a trade clock or touch the ledger.
    function test_Registrar_CannotWriteTradeClockOrLedger() public {
        assertTrue(_bind(REFEREE, REFERRER));

        vm.prank(address(registrar));
        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        registry.onFirstSwap(REFEREE, REFERRER);

        vm.prank(address(registrar));
        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        registry.onReferredSwap(REFEREE, address(0), UUSD, 1_000_000);

        _assertBinding(REFEREE, REFERRER, GENESIS, 0);
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "no rebate");
    }

    /// @notice The hook cannot rebind a local binding and cannot bind after the referee traded.
    function test_Hook_CannotOverrideLocalBindingOrBindAfterTrade() public {
        assertTrue(_bind(REFEREE, REFERRER));
        _firstSwap(REFEREE, OTHER_REFERRER);
        (, uint64 tradedAt) = _firstSwap(OTHER_REFEREE, address(0));
        _firstSwap(OTHER_REFEREE, OTHER_REFERRER);

        _assertBinding(REFEREE, REFERRER, GENESIS, GENESIS);
        _assertBinding(OTHER_REFEREE, address(0), 0, tradedAt);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Fresh state: nothing bound, nothing traded, tiers at 1, and no expiry before any first trade.
    function test_Views_Defaults() public view {
        _assertBinding(REFEREE, address(0), 0, 0);
        assertEq(registry.referrerTier(REFERRER), 1, "an empty referrer is tier 1");
        assertEq(registry.activeCount(REFERRER, 0), 0, "no active referee");
        assertEq(registry.referralSettings(REFERRER), 0, "default discount setting");
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "no pending rebate");
        assertEq(registry.hook(), address(hook), "hook");
        assertEq(registry.epochStart(), GENESIS, "epoch clock");
        assertTrue(registry.isRegistrar(address(registrar)), "registrar whitelisted");
        assertFalse(registry.isRegistrar(STRANGER), "stranger not whitelisted");
        // Both windows run from the first trade, so a referee that never traded has no expiry at all.
        assertEq(registry.referrerExpiresAt(REFEREE), 0, "no rebate expiry before the first trade");
        assertEq(registry.discountExpiresAt(REFEREE), 0, "no discount expiry before the first trade");
    }

    /// @notice The two expiry views answer zero until the referee's first trade, whatever its binding,
    ///         and the first-trade timestamp plus the window from then on. Later swaps move neither.
    function test_ExpiryViews_ZeroBeforeTheFirstTrade_DatedFromItAfterwards() public {
        // UNBOUND, then a LOCAL binding that has not traded yet: no clock, no expiry.
        assertEq(registry.referrerExpiresAt(REFEREE), 0, "unbound: no rebate expiry");
        assertEq(registry.discountExpiresAt(REFEREE), 0, "unbound: no discount expiry");
        assertTrue(_bind(REFEREE, REFERRER));
        assertEq(registry.referrerExpiresAt(REFEREE), 0, "locally bound, never traded: no rebate expiry");
        assertEq(registry.discountExpiresAt(REFEREE), 0, "locally bound, never traded: no discount expiry");

        // The first trades start the clocks a hundred days after the bindings.
        vm.warp(GENESIS + 100 days);
        (, uint64 firstTradeAt) = _firstSwap(REFEREE, address(0));
        assertEq(registry.referrerExpiresAt(REFEREE), firstTradeAt + 730 days, "rebate expiry");
        assertEq(registry.discountExpiresAt(REFEREE), firstTradeAt + 365 days, "discount expiry");

        // A referee that traded without a referrer has a clock too, although nobody earns from it.
        address tradedUnbound = address(0xBEEF0005);
        (, uint64 unboundFirstTradeAt) = _firstSwap(tradedUnbound, address(0));
        assertEq(registry.referrerExpiresAt(tradedUnbound), unboundFirstTradeAt + 730 days, "traded unbound");
        assertEq(registry.discountExpiresAt(tradedUnbound), unboundFirstTradeAt + 365 days, "traded unbound");

        // Later swaps restart nothing.
        vm.warp(firstTradeAt + 400 days);
        _referredSwap(REFEREE, UUSD, 1);
        assertEq(registry.referrerExpiresAt(REFEREE), firstTradeAt + 730 days, "the rebate expiry never moves");
        assertEq(registry.discountExpiresAt(REFEREE), firstTradeAt + 365 days, "the discount expiry never moves");
    }

    /// @notice Views reflect thresholds, bindings, the clock and the ledger as they change.
    function test_Views_ReflectState() public {
        assertEq(registry.activityThreshold(UUSD), 35e6, "UUSD threshold");
        assertEq(registry.activityThreshold(UETH), 0.02 ether, "UETH threshold");
        assertEq(registry.activityThreshold(UBNB), 0.05 ether, "UBNB threshold");
        assertEq(registry.activityThreshold(PT), 0, "no threshold for PT");

        uint64 firstTradeAt = _bindAndTrade(REFEREE, REFERRER);
        _referredSwap(REFEREE, UUSD, 70e6);

        assertEq(registry.hasTraded(REFEREE), true, "traded");
        assertEq(registry.referrerOf(REFEREE), REFERRER, "referrer");
        assertEq(registry.referrerExpiresAt(REFEREE), firstTradeAt + 730 days, "rebate expiry");
        assertEq(registry.discountExpiresAt(REFEREE), firstTradeAt + 365 days, "discount expiry");
        assertEq(registry.activeCount(REFERRER, 0), 1, "the referee qualified in epoch 0");
        assertEq(registry.pendingRebate(REFERRER, UUSD), 10e6, "one 500/3500 share of 70 UUSD");
    }
}
