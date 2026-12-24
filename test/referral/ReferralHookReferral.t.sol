// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {OutrunOwnable} from "../../src/common/access/OutrunOwnable.sol";

import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {ReentrantMockERC20} from "../mocks/polend/POLSplitterMocks.sol";
import {ReferralRegistryMock} from "../mocks/referral/ReferralRegistryMock.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";
import {ReferralSwapTestBase} from "./ReferralSwapTestBase.sol";

/// @title ReferralHookReferralTest
/// @notice First-swap binding, rebate custody payout, initializer guard, and storage layout of the hook,
///         on the real v4 PoolManager.
/// @dev Every public swap runs as an account session of the principal under test, so the hook attributes it
///      exactly as in production. The Registry is `ReferralRegistryMock`, bound by the fixture at
///      `initialize` and pointed back at the hook through `setHook`, mirroring the deployment order.
contract ReferralHookReferralTest is ReferralSwapTestBase {
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    /// @dev Struct-field offsets of the referral fields appended to the hook storage tail.
    uint256 internal constant OFF_REFERRAL_CACHE = 18;
    uint256 internal constant OFF_REFERRAL_REGISTRY = 20;

    /// @dev Callback-capable token: one pool leg, and the payout currency of the `payRebate` guard tests.
    ReentrantMockERC20 internal callbackToken;

    function setUp() public {
        manager = deployRealPoolManager();
        token0 = new MockERC20("Token0", "TK0", 18);
        callbackToken = new ReentrantMockERC20("Token1", "TK1");

        address hookProxy = deployHookAtFlagAddress(manager, address(this), treasury);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        registry = referralRegistryOf(hookProxy);
        registry.setHook(hookProxy);
        integrator = new RealV4SwapIntegrator(manager);

        token0.mint(address(this), 1_000_000 ether);
        callbackToken.mint(address(this), 1_000_000 ether);
        token0.approve(address(hook), type(uint256).max);
        callbackToken.approve(address(hook), type(uint256).max);
        token0.approve(address(integrator), type(uint256).max);
        callbackToken.approve(address(integrator), type(uint256).max);

        key = _poolKey(address(token0), address(callbackToken));
        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, SQRT_PRICE_1_1, false);
        manager.initialize(key, SQRT_PRICE_1_1);
        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: key.currency0,
                currency1: key.currency1,
                amount0Desired: 100 ether,
                amount1Desired: 100 ether,
                to: address(this)
            })
        );
        vm.warp(block.timestamp + 900);
    }

    // -----------------------------------------------------------------
    // First-swap binding
    // -----------------------------------------------------------------

    /// @notice A principal's first public swap asks the Registry with the hint decoded from the v1
    ///         envelope and mirrors the answer into the cache.
    function test_FirstSwap_AsksRegistryWithDecodedHintAndWritesCache() public {
        (address referrerBefore, uint64 firstTradeAtBefore, bool resolvedBefore) = hook.referralCacheOf(address(this));
        assertEq(referrerBefore, address(0), "no referrer before the first swap");
        assertEq(uint256(firstTradeAtBefore), 0, "trade clock not started before the first swap");
        assertFalse(resolvedBefore, "cache unresolved before the first swap");

        // Hint followed by unrelated trailing bytes: only the 20 bytes after the version are the referrer.
        _swapAs(address(this), _oneEtherIn(), bytes.concat(abi.encodePacked(uint8(1), REFERRER), hex"deadbeef"));

        assertEq(registry.firstSwapCallCount(), 1, "Registry asked once");
        ReferralRegistryMock.FirstSwapCall memory call = registry.firstSwapCall(0);
        assertEq(call.referee, address(this), "referee is the session principal");
        assertEq(call.referrerHint, REFERRER, "hint decoded after the version byte");
        assertEq(call.referrer, REFERRER, "Registry bound the hint");
        assertEq(uint256(call.firstTradeAt), block.timestamp, "trade clock starts at the first swap");

        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache mirrors the Registry answer");
        assertEq(uint256(firstTradeAt), block.timestamp, "cache stores the trade clock start");
        assertTrue(resolved, "cache resolved");
        assertEq(registry.referrerOf(address(this)), REFERRER, "Registry holds the binding");
        assertTrue(registry.hasTraded(address(this)), "Registry recorded the first trade");
    }

    /// @notice After the first swap the hook reads the cache only: the Registry is never asked again, the
    ///         binding never changes, and a later referrer in hookData attributes that one swap.
    function test_LaterSwaps_DoNotAskRegistryAgainAndKeepTheBinding() public {
        _swapAs(address(this), _oneEtherIn(), abi.encodePacked(uint8(1), REFERRER));
        uint256 referredCallsAfterFirstSwap = registry.referredSwapCallCount();
        assertEq(referredCallsAfterFirstSwap, 1, "bound first swap is reported in the same settlement");

        _swapAs(address(this), _oneEtherIn(), abi.encodePacked(uint8(1), OTHER_REFERRER));

        assertEq(registry.firstSwapCallCount(), 1, "Registry asked about the first swap only");
        (address referrer, uint64 firstTradeAt,) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "the binding is unchanged");
        assertEq(uint256(firstTradeAt), block.timestamp, "trade clock never restarts");
        assertEq(registry.referredSwapCallCount(), referredCallsAfterFirstSwap + 1, "later swap reported once");
        ReferralRegistryMock.ReferredSwapCall memory later = registry.lastReferredSwapCall();
        assertEq(later.referee, address(this), "later swap reported for the principal");
        assertEq(later.referrerHint, OTHER_REFERRER, "the later swap carries its own address");
        assertEq(registry.referrerOf(address(this)), REFERRER, "Registry binding unchanged");
    }

    /// @notice Self and zero hints, empty data, and unknown versions bind nothing;
    ///         the trade clock still starts and the cache is marked resolved.
    /// @dev Invalid hints are not errors: such a principal stays unbound, and an address-less swap of that
    ///      principal is never reported.
    function test_InvalidHintDoesNotBind() public {
        AtomicSessionAccount selfReferrer = _newFundedAccount();
        AtomicSessionAccount shortData = _newFundedAccount();
        AtomicSessionAccount zeroHint = _newFundedAccount();
        AtomicSessionAccount emptyData = _newFundedAccount();

        _swapAs(address(selfReferrer), _oneEtherIn(), abi.encodePacked(uint8(1), address(selfReferrer)));
        _swapAs(address(shortData), _oneEtherIn(), hex"112233445566778899aabbccddeeff");
        _swapAs(address(zeroHint), _oneEtherIn(), abi.encodePacked(uint8(1), address(0)));
        _swapAs(address(emptyData), _oneEtherIn(), bytes(""));

        assertEq(registry.firstSwapCallCount(), 4, "each first swap asks the Registry");
        assertEq(registry.firstSwapCall(0).referrerHint, address(selfReferrer), "self hint forwarded as is");
        assertEq(registry.firstSwapCall(1).referrerHint, address(0), "unknown version decodes to zero");
        assertEq(registry.firstSwapCall(2).referrerHint, address(0), "packed zero address decodes to zero");
        assertEq(registry.firstSwapCall(3).referrerHint, address(0), "empty data decodes to zero");

        address[4] memory accounts = [address(selfReferrer), address(shortData), address(zeroHint), address(emptyData)];
        for (uint256 i = 0; i < accounts.length; i++) {
            (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(accounts[i]);
            assertEq(referrer, address(0), "invalid hint binds nothing");
            assertEq(uint256(firstTradeAt), block.timestamp, "trade clock starts regardless of the hint");
            assertTrue(resolved, "cache resolved after the first swap");
            assertEq(registry.referrerOf(accounts[i]), address(0), "Registry holds no binding");
            assertTrue(registry.hasTraded(accounts[i]), "Registry recorded the first trade");
        }
        assertEq(registry.referredSwapCallCount(), 0, "unbound principals are never reported");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no custody in currency0");
        assertEq(hook.rebateCustodyOf(key.currency1), 0, "no custody in currency1");
    }

    /// @notice Non-empty `hookData` with a zero leading byte (such as ABI-encoded `abi.encode(referrer)`)
    ///         or a truncated v1 payload must revert `InvalidHookData` instead of silently binding garbage.
    function test_HookData_ZeroLeadingByteAndTruncatedV1RevertInvalidHookData() public {
        AtomicSessionAccount account = _newFundedAccount();
        bytes memory expectedRevert = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeSwap.selector,
            abi.encodeWithSelector(IMemeverseUniswapHook.InvalidHookData.selector),
            abi.encodePacked(Hooks.HookCallFailed.selector)
        );

        bytes[6] memory malformed = [
            abi.encode(REFERRER),
            abi.encode(address(0)),
            bytes(hex"00"),
            bytes(hex"01"),
            bytes(hex"01deadbeef"),
            abi.encodePacked(uint8(1), bytes19(0))
        ];
        for (uint256 i; i < malformed.length; ++i) {
            vm.expectRevert(expectedRevert);
            _swapAs(address(account), _oneEtherIn(), malformed[i]);
        }
        (,, bool resolved) = hook.referralCacheOf(address(account));
        assertFalse(resolved, "invalid data leaves the cache unresolved");
        assertEq(registry.firstSwapCallCount(), 0, "trade clock never started");
        assertEq(registry.referredSwapCallCount(), 0, "no referral settled");
    }

    /// @notice Other hook payloads cannot bind a referrer even when a full address follows the tag.
    function test_HookData_UnknownVersionsSkipAttribution() public {
        bytes[3] memory payloads =
            [bytes("regular"), abi.encodePacked(uint8(2), REFERRER), abi.encodePacked(uint8(255), REFERRER)];
        for (uint256 i; i < payloads.length; ++i) {
            AtomicSessionAccount account = _newFundedAccount();
            _swapAs(address(account), _oneEtherIn(), payloads[i]);
            assertEq(registry.firstSwapCall(i).referrerHint, address(0));
            assertEq(registry.referrerOf(address(account)), address(0));
        }
        assertEq(registry.referredSwapCallCount(), 0);
    }

    // -----------------------------------------------------------------
    // payRebate
    // -----------------------------------------------------------------

    /// @notice `payRebate` is reserved to the Registry: any other caller reverts `NotRegistry`.
    function test_PayRebate_OnlyRegistryMayCall() public {
        _seedCustody(5 ether);
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        vm.expectRevert(IMemeverseUniswapHook.NotRegistry.selector);
        hook.payRebate(_payoutCurrency(), stranger, 1 ether);

        // The hook owner is not the Registry either.
        address hookOwner = hook.owner();
        vm.prank(hookOwner);
        vm.expectRevert(IMemeverseUniswapHook.NotRegistry.selector);
        hook.payRebate(_payoutCurrency(), hookOwner, 1 ether);

        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 5 ether, "custody untouched by rejected calls");
    }

    /// @notice The Registry pays custody to a recipient: tokens leave the hook and custody drops by the
    ///         amount paid.
    function test_PayRebate_PaysRecipientAndReleasesCustody() public {
        _seedCustody(5 ether);
        address recipient = makeAddr("rebateRecipient");

        vm.prank(address(registry));
        hook.payRebate(_payoutCurrency(), recipient, 2 ether);

        assertEq(callbackToken.balanceOf(recipient), 2 ether, "recipient paid");
        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 3 ether, "custody reduced by the payout");
        assertEq(callbackToken.balanceOf(address(hook)), 3 ether, "hook keeps the remaining custody");
    }

    /// @notice A payout above custody reverts with the named error and leaves custody untouched.
    function test_PayRebate_RevertsWhenCustodyIsShort() public {
        _seedCustody(5 ether);
        address recipient = makeAddr("rebateRecipient");

        vm.prank(address(registry));
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseUniswapHook.InsufficientRebateCustody.selector, _payoutCurrency(), 5 ether, 5 ether + 1
            )
        );
        hook.payRebate(_payoutCurrency(), recipient, 5 ether + 1);

        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 5 ether, "custody unchanged");
        assertEq(callbackToken.balanceOf(recipient), 0, "nothing paid");
    }

    /// @notice Custody is released before the token transfer: a callback fired inside the transfer already
    ///         observes the reduced custody.
    function test_PayRebate_ReleasesCustodyBeforeTransferring() public {
        _seedCustody(5 ether);
        address recipient = makeAddr("rebateRecipient");
        // Mode 2 only observes; it does not re-enter the hook.
        registry.armReentry(_payoutCurrency(), recipient, 1 ether);
        callbackToken.armReentry(address(registry), 2);

        vm.prank(address(registry));
        hook.payRebate(_payoutCurrency(), recipient, 2 ether);

        assertEq(registry.custodySeenDuringTransfer(), 3 ether, "custody decremented before the transfer");
        assertEq(callbackToken.balanceOf(recipient), 2 ether, "recipient paid");
    }

    /// @notice A nested `payRebate` from inside the payout transfer is blocked by `nonReentrant`; the outer
    ///         payout completes exactly once.
    /// @dev The nested call comes from the Registry itself, so it passes the caller check and is stopped by
    ///      the reentrancy guard alone.
    function test_PayRebate_ReentrancyIsBlocked() public {
        _seedCustody(5 ether);
        address recipient = makeAddr("rebateRecipient");
        registry.armReentry(_payoutCurrency(), recipient, 1 ether);
        callbackToken.armReentry(address(registry), 1);

        vm.prank(address(registry));
        hook.payRebate(_payoutCurrency(), recipient, 2 ether);

        assertEq(
            registry.nestedPayRebateRevert(),
            abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector),
            "nested payRebate hit the reentrancy guard"
        );
        assertEq(registry.custodySeenDuringTransfer(), 3 ether, "custody seen during the transfer");
        assertEq(callbackToken.balanceOf(recipient), 2 ether, "exactly one payout reached the recipient");
        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 3 ether, "custody reduced once");
    }

    /// @notice A failing payout transfer reverts the whole call: the custody release is rolled back with it.
    function test_PayRebate_TransferFailureRollsBackCustodyRelease() public {
        _seedCustody(5 ether);
        address recipient = makeAddr("rebateRecipient");
        // The callback target is the hook, which has no such function: the transfer callback reverts.
        callbackToken.armReentry(address(hook), 2);

        vm.prank(address(registry));
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseUniswapHook.UnsupportedSelector.selector, bytes4(keccak256("onTokenTransferReenter(uint8)"))
            )
        );
        hook.payRebate(_payoutCurrency(), recipient, 2 ether);

        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 5 ether, "custody release rolled back");
        assertEq(callbackToken.balanceOf(recipient), 0, "nothing paid");
    }

    // -----------------------------------------------------------------
    // Protocol-fee currency cross-check with the referral Registry
    // -----------------------------------------------------------------

    /// @notice Unregistering a currency the Registry still holds a non-zero activity threshold for reverts
    ///         with the threshold in the error, and the hook keeps the currency registered.
    function test_SetProtocolFeeCurrency_RevertIf_ActivityThresholdSet() public {
        Currency currency = Currency.wrap(address(token0));
        hook.setProtocolFeeCurrency(currency, true);
        registry.setActivityThreshold(address(token0), 123);

        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseUniswapHook.ActivityThresholdSet.selector, address(token0), 123)
        );
        hook.setProtocolFeeCurrency(currency, false);

        assertTrue(hook.supportedProtocolFeeCurrencies(address(token0)), "currency stays registered");
    }

    /// @notice Once the Registry threshold is cleared, unregistering the currency succeeds.
    function test_SetProtocolFeeCurrency_UnregisterAfterThresholdCleared() public {
        Currency currency = Currency.wrap(address(token0));
        hook.setProtocolFeeCurrency(currency, true);
        registry.setActivityThreshold(address(token0), 123);

        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseUniswapHook.ActivityThresholdSet.selector, address(token0), 123)
        );
        hook.setProtocolFeeCurrency(currency, false);

        registry.setActivityThreshold(address(token0), 0);
        hook.setProtocolFeeCurrency(currency, false);

        assertFalse(hook.supportedProtocolFeeCurrencies(address(token0)), "currency unregistered");
    }

    /// @notice Registering a currency is not blocked by a positive Registry threshold; only unregistering
    ///         is checked.
    function test_SetProtocolFeeCurrency_RegisterUnaffectedByActivityThreshold() public {
        Currency currency = Currency.wrap(address(token0));
        registry.setActivityThreshold(address(token0), 123);

        hook.setProtocolFeeCurrency(currency, true);

        assertTrue(hook.supportedProtocolFeeCurrencies(address(token0)), "currency registered");
    }

    /// @notice The zero/native currency is rejected for both registering and unregistering, before any
    ///         Registry threshold read.
    function test_SetProtocolFeeCurrency_RevertIf_ZeroCurrency() public {
        // The mock can hold a threshold for the zero address; the hook must still reject the native
        // currency before reading it.
        registry.setActivityThreshold(address(0), 123);

        vm.expectRevert(IMemeverseUniswapHook.NativeCurrencyUnsupported.selector);
        hook.setProtocolFeeCurrency(Currency.wrap(address(0)), true);

        vm.expectRevert(IMemeverseUniswapHook.NativeCurrencyUnsupported.selector);
        hook.setProtocolFeeCurrency(Currency.wrap(address(0)), false);
    }

    /// @notice A non-owner is rejected by `onlyOwner` before the Registry threshold check, including for
    ///         the zero currency.
    function test_SetProtocolFeeCurrency_RevertIf_NotOwner() public {
        address nonOwner = makeAddr("nonOwner");
        registry.setActivityThreshold(address(token0), 123);

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, nonOwner));
        hook.setProtocolFeeCurrency(Currency.wrap(address(token0)), false);

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, nonOwner));
        hook.setProtocolFeeCurrency(Currency.wrap(address(token0)), true);

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, nonOwner));
        hook.setProtocolFeeCurrency(Currency.wrap(address(0)), false);
    }

    // -----------------------------------------------------------------
    // initialize
    // -----------------------------------------------------------------

    /// @notice A zero Registry address is rejected at `initialize`.
    /// @dev The zero-check is the first check, so dummy non-zero facet addresses are enough to reach it.
    function test_Initialize_RevertsWhenReferralRegistryIsZero() public {
        MemeverseUniswapHookUpgradeable hookImpl = new MemeverseUniswapHookUpgradeable(IPoolManager(address(1)));
        bytes memory initData = abi.encodeCall(
            MemeverseUniswapHookUpgradeable.initialize,
            (address(this), address(this), address(1), address(1), address(1), address(1), address(1), address(0))
        );

        vm.expectRevert(IMemeverseUniswapHook.ZeroAddress.selector);
        new ERC1967Proxy(address(hookImpl), initData);
    }

    /// @notice `initialize` runs once per proxy. A second call reverts, also with a different Registry and
    ///         also after an implementation upgrade, and leaves every binding it would overwrite untouched.
    function test_Initialize_CannotRunTwice() public {
        // Referral state a second `initialize` must not disturb.
        _swapAs(address(this), _oneEtherIn(), abi.encodePacked(uint8(1), REFERRER));
        seedRebateCustodyForTest(address(hook), _payoutCurrency(), 3 ether);
        ReferralRegistryMock otherRegistry = new ReferralRegistryMock();

        // Every binding is read up front: the reverts below are expected, so nothing may be read in between.
        address owner_ = hook.owner();
        address treasury_ = hook.treasury();
        address lpTokenImplementation_ = hook.lpTokenImplementation();
        address swapFacet_ = hook.swapFacet();
        address dynamicFeeFacet_ = hook.dynamicFeeFacet();
        address settlementFacet_ = hook.settlementFacet();
        address launcher_ = hook.launcher();

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        hook.initialize(
            owner_,
            treasury_,
            lpTokenImplementation_,
            swapFacet_,
            dynamicFeeFacet_,
            settlementFacet_,
            launcher_,
            address(registry)
        );

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        hook.initialize(
            owner_,
            treasury_,
            lpTokenImplementation_,
            swapFacet_,
            dynamicFeeFacet_,
            settlementFacet_,
            launcher_,
            address(otherRegistry)
        );

        // An implementation upgrade does not reopen the initializer.
        MemeverseUniswapHookUpgradeable nextImplementation = new MemeverseUniswapHookUpgradeable(manager);
        hook.upgradeToAndCall(address(nextImplementation), "");
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        hook.initialize(
            owner_,
            treasury_,
            lpTokenImplementation_,
            swapFacet_,
            dynamicFeeFacet_,
            settlementFacet_,
            launcher_,
            address(otherRegistry)
        );

        assertEq(hook.referralRegistry(), address(registry), "registry pointer untouched");
        assertEq(hook.owner(), owner_, "owner untouched");
        assertEq(hook.treasury(), treasury_, "treasury untouched");
        assertEq(hook.lpTokenImplementation(), lpTokenImplementation_, "LP token implementation untouched");
        assertEq(hook.swapFacet(), swapFacet_, "swap facet untouched");
        assertEq(hook.dynamicFeeFacet(), dynamicFeeFacet_, "dynamic fee facet untouched");
        assertEq(hook.settlementFacet(), settlementFacet_, "settlement facet untouched");
        assertEq(hook.launcher(), launcher_, "launcher untouched");
        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 3 ether, "custody untouched");
        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache referrer untouched");
        assertEq(uint256(firstTradeAt), block.timestamp, "cache trade clock untouched");
        assertTrue(resolved, "cache resolution untouched");
    }

    /// @notice The implementation contract can never be initialized, not even once and whatever Registry it
    ///         is given: its constructor disables the initializer, so a direct `initialize` reverts before the
    ///         first write and every binding stays zero.
    function test_Initialize_OnTheImplementationRevertsAndWritesNothing() public {
        MemeverseUniswapHookUpgradeable hookImpl = new MemeverseUniswapHookUpgradeable(manager);
        ReferralRegistryMock otherRegistry = new ReferralRegistryMock();

        // Real bindings of the fixture, so only the initializer lock can refuse the call.
        address owner_ = hook.owner();
        address treasury_ = hook.treasury();
        address lpTokenImplementation_ = hook.lpTokenImplementation();
        address swapFacet_ = hook.swapFacet();
        address dynamicFeeFacet_ = hook.dynamicFeeFacet();
        address settlementFacet_ = hook.settlementFacet();
        address launcher_ = hook.launcher();

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        hookImpl.initialize(
            owner_,
            treasury_,
            lpTokenImplementation_,
            swapFacet_,
            dynamicFeeFacet_,
            settlementFacet_,
            launcher_,
            address(registry)
        );

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        hookImpl.initialize(
            owner_,
            treasury_,
            lpTokenImplementation_,
            swapFacet_,
            dynamicFeeFacet_,
            settlementFacet_,
            launcher_,
            address(otherRegistry)
        );

        assertEq(hookImpl.referralRegistry(), address(0), "no registry pointer on the implementation");
        assertEq(hookImpl.owner(), address(0), "no owner on the implementation");
        assertEq(hookImpl.treasury(), address(0), "no treasury on the implementation");
        assertEq(hookImpl.launcher(), address(0), "no launcher on the implementation");
        assertEq(hookImpl.lpTokenImplementation(), address(0), "no LP token implementation on the implementation");
        assertEq(hookImpl.swapFacet(), address(0), "no swap facet on the implementation");
        assertEq(hookImpl.dynamicFeeFacet(), address(0), "no dynamic fee facet on the implementation");
        assertEq(hookImpl.settlementFacet(), address(0), "no settlement facet on the implementation");
    }

    // -----------------------------------------------------------------
    // Storage layout and upgrade
    // -----------------------------------------------------------------

    /// @notice The three referral fields sit at the tail of the hook namespace (offsets 18-20) and the two
    ///         former rebate fields are gone.
    function test_ReferralFieldsOccupyTheTailOfTheHookNamespace() public {
        bytes32 base = HOOK_SLOT;

        // Offsets 14 and 15 held the former rebate fields; they are the facet pointers again.
        assertEq(vm.load(address(hook), bytes32(uint256(base) + 14)), bytes32(uint256(uint160(hook.swapFacet()))));
        assertEq(vm.load(address(hook), bytes32(uint256(base) + 15)), bytes32(uint256(uint160(hook.dynamicFeeFacet()))));
        assertEq(vm.load(address(hook), bytes32(uint256(base) + 16)), bytes32(uint256(uint160(hook.settlementFacet()))));

        // Mapping roots of the appended mappings are untouched by initialize.
        assertEq(uint256(vm.load(address(hook), bytes32(uint256(base) + OFF_REFERRAL_CACHE))), 0);
        assertEq(uint256(vm.load(address(hook), bytes32(uint256(base) + OFF_REBATE_CUSTODY))), 0);

        // Registry pointer, written once at initialize.
        assertEq(
            vm.load(address(hook), bytes32(uint256(base) + OFF_REFERRAL_REGISTRY)),
            bytes32(uint256(uint160(address(registry)))),
            "registry pointer at offset 20"
        );
        assertEq(hook.referralRegistry(), address(registry));

        // rebateCustody slot: the getter reads the slot this test writes.
        seedRebateCustodyForTest(address(hook), _payoutCurrency(), 7 ether);
        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 7 ether, "custody getter reads offset 19");
        assertEq(
            vm.load(
                address(hook),
                keccak256(abi.encode(Currency.unwrap(_payoutCurrency()), bytes32(uint256(base) + OFF_REBATE_CUSTODY)))
            ),
            bytes32(uint256(7 ether))
        );

        // referralCache slot after a real first swap: referrer | firstTradeAt | resolved packed in one slot.
        _swapAs(address(this), _oneEtherIn(), abi.encodePacked(uint8(1), REFERRER));
        bytes32 cacheSlot = keccak256(abi.encode(address(this), bytes32(uint256(base) + OFF_REFERRAL_CACHE)));
        assertEq(
            vm.load(address(hook), cacheSlot),
            bytes32(uint256(uint160(REFERRER)) | (uint256(uint64(block.timestamp)) << 160) | (uint256(1) << 224)),
            "cache entry packed at offset 18"
        );
    }

    /// @notice The former per-swap rebate API is no longer served, and the Registry pointer has no setter.
    function test_FormerRebateSelectorsAreGone() public {
        _expectUnsupportedSelector("referrerRebateBps()");
        _expectUnsupportedSelector("setReferrerRebateBps(uint256)");
        _expectUnsupportedSelector("pendingRebateOf(address,address)");
        _expectUnsupportedSelector("claimRebate(address,address)");
        _expectUnsupportedSelector("setReferralRegistry(address)");
    }

    /// @notice An implementation upgrade keeps the Registry pointer, the referral cache, and the rebate
    ///         custody.
    function test_UpgradeKeepsRegistryPointerCacheAndCustody() public {
        _swapAs(address(this), _oneEtherIn(), abi.encodePacked(uint8(1), REFERRER));
        seedRebateCustodyForTest(address(hook), _payoutCurrency(), 3 ether);

        MemeverseUniswapHookUpgradeable nextImplementation = new MemeverseUniswapHookUpgradeable(manager);
        hook.upgradeToAndCall(address(nextImplementation), "");

        assertEq(hook.referralRegistry(), address(registry), "registry pointer survives");
        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache referrer survives");
        assertEq(uint256(firstTradeAt), block.timestamp, "cache trade clock survives");
        assertTrue(resolved, "cache resolution survives");
        assertEq(hook.rebateCustodyOf(_payoutCurrency()), 3 ether, "custody survives");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev One-ether exact-input swap of the pool's first currency for the second.
    function _oneEtherIn() internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: true, amountSpecified: -int256(1 ether), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });
    }

    /// @dev Overrides the base funding for the callback-capable second pool leg.
    function _newFundedAccount() internal override returns (AtomicSessionAccount account) {
        account = new AtomicSessionAccount();
        token0.mint(address(account), 1_000_000 ether);
        callbackToken.mint(address(account), 1_000_000 ether);
        vm.startPrank(address(account));
        token0.approve(address(integrator), type(uint256).max);
        callbackToken.approve(address(integrator), type(uint256).max);
        vm.stopPrank();
    }

    function _payoutCurrency() internal view returns (Currency) {
        return Currency.wrap(address(callbackToken));
    }

    /// @dev Writes `amount` into the hook's custody counter and funds the hook with the matching balance.
    function _seedCustody(uint256 amount) internal {
        seedRebateCustodyForTest(address(hook), _payoutCurrency(), amount);
        callbackToken.mint(address(hook), amount);
    }

    /// @dev `vm.expectRevert` consumes the expected revert, so the low-level call reports success once the
    ///      hook answered with `UnsupportedSelector(selector)`.
    function _expectUnsupportedSelector(string memory signature) internal {
        bytes4 selector = bytes4(keccak256(bytes(signature)));
        vm.expectRevert(abi.encodeWithSelector(IMemeverseUniswapHook.UnsupportedSelector.selector, selector));
        (bool expectedRevertObserved,) = address(hook).call(abi.encodeWithSelector(selector));
        assertTrue(expectedRevertObserved, "hook rejected the selector");
    }
}
