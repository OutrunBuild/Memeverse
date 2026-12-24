// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {DynamicFeeMath} from "../../src/swap/libraries/DynamicFeeMath.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";

import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {ReferralRegistryMock} from "../mocks/referral/ReferralRegistryMock.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";
import {ReferralSwapTestBase} from "./ReferralSwapTestBase.sol";

/// @title ReferralSwapSettlementTest
/// @notice Referral rebate and discount in the four swap settlement paths of the hook, on the real v4
///         PoolManager.
/// @dev The swap request is always currency0 -> currency1 unless a test says otherwise. The fee leg is
///      selected by registering exactly one pool leg as a protocol-fee currency
///      (`protocolFeeOnInput = inputRegistered || !outputRegistered`), which yields the four paths:
///      exact-in / exact-out crossed with fee-on-input / fee-on-output. The principal is this contract,
///      swapping inside its own account session. The no-referral baseline is a second, never-bound
///      principal (`unboundTrader`) that runs the same request from the same state.
contract ReferralSwapSettlementTest is ReferralSwapTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @dev Start tick of the fixture pool. Ticks 0 and ±51,200 are edges of the pool's tick-bitmap words
    ///      (256 entries x 200 tick spacing); the pool core runs one curve step per word and rounds the
    ///      price at the end of each. The pool starts well inside word -1, below its upper edge, so the
    ///      zero-for-one swaps of this suite stay in one step. Every wei-for-wei comparison is guarded by
    ///      `_assertSingleWordPath`.
    int24 internal constant MID_WORD_TICK = -5_000;

    bytes32 internal constant PROTOCOL_FEE_COLLECTED_TOPIC =
        keccak256("ProtocolFeeCollected(bytes32,address,address,uint256)");
    bytes32 internal constant LP_FEE_COLLECTED_TOPIC = keccak256("LPFeeCollected(bytes32,address,uint256,uint256)");

    /// @dev Hook-side conservation guards exercised by the revert tests.
    enum Guard {
        Amount,
        Currency
    }

    /// @notice Fund flow and hook events of one measured swap.
    struct Outcome {
        /// @notice Address of the leg the protocol fee was charged in.
        address feeCurrency;
        /// @notice Fee-currency tokens that reached the treasury.
        uint256 treasuryDelta;
        /// @notice Rebate custody of the fee currency after the swap.
        uint256 custodyAfter;
        /// @notice Change of the hook's fee-currency balance across the swap.
        uint256 hookFeeBalanceDelta;
        /// @notice Change of the hook's input-currency balance across the swap: the LP fee it takes.
        uint256 hookInputBalanceDelta;
        /// @notice Input tokens the trader paid.
        uint256 traderInputPaid;
        /// @notice Output tokens the trader received.
        uint256 traderOutputReceived;
        /// @notice Input tokens the pool received: the core swap's input.
        uint256 coreInput;
        /// @notice Output tokens the pool paid out: the core swap's gross output, before any fee take.
        uint256 grossOutput;
        /// @notice Pool price before and after the swap.
        uint160 preSqrtPriceX96;
        uint160 postSqrtPriceX96;
        /// @notice Pool ticks before and after the swap, as the pool core reads them.
        int24 preTick;
        int24 postTick;
        /// @notice Swap direction: currency0 for currency1 when true.
        bool zeroForOne;
        /// @notice `ProtocolFeeCollected.amount`, and how many times it was logged.
        uint256 protocolFeeCollected;
        uint256 protocolFeeCollectedCount;
        /// @notice `LPFeeCollected.amount` and its `feePerShare`, and how many times it was logged.
        uint256 lpFeeCollected;
        uint256 lpFeePerShare;
        uint256 lpFeeCollectedCount;
        /// @notice Registry call counts after the swap.
        uint256 referredCalls;
        uint256 firstSwapCalls;
    }

    /// @notice Hook, treasury, trader, and pool state read right before and right after a swap that must
    ///         revert and leave everything untouched.
    /// @dev The readings travel in one memory value. Kept as separate locals across the swap they exceeded the
    ///      compiler's stack limit in the guards that assert the rollback.
    struct StateSnapshot {
        /// @notice Rebate custody of each pool currency.
        uint256 custody0;
        uint256 custody1;
        /// @notice Pool tokens held by the treasury.
        uint256 treasuryToken0;
        uint256 treasuryToken1;
        /// @notice Pool tokens held by this principal.
        uint256 traderToken0;
        uint256 traderToken1;
        /// @notice Pool price.
        uint160 priceX96;
        /// @notice Per-share LP fee growth of each pool currency.
        uint256 fee0PerShare;
        uint256 fee1PerShare;
        /// @notice Referral cache of this principal.
        address cacheReferrer;
        uint64 cacheFirstTradeAt;
        bool cacheResolved;
        /// @notice `onReferredSwap` calls the Registry has received.
        uint256 referredCalls;
    }

    /// @notice Wide-pool state read before the path-4 boundary refusals, to prove the failed swaps roll back.
    struct Path4RollbackState {
        uint160 priceX96;
        uint256 traderInput;
        uint256 traderOutput;
        uint256 treasuryInput;
        uint256 custody0;
        uint256 custody1;
        uint256 referredCalls;
    }

    /// @dev A never-bound principal: its swaps are never reported and it always pays the whole fee.
    AtomicSessionAccount internal unboundTrader;
    /// @dev Tokens of the wide pool of the int128 boundary test.
    MockERC20 internal widePair0;
    MockERC20 internal widePair1;
    /// @dev A second pool of two fresh tokens, so its fee currency is neither of the first pool's.
    PoolKey internal nestedKey;
    MockERC20 internal nestedInputToken;
    /// @dev Pays for and receives the nested swap on the second pool, so the outer trader's balances are
    ///      left untouched.
    address internal constant NESTED_PAYER = address(0xB0B);
    /// @dev Refusal data of the swap-context probes run right before and right after the nested swap (empty =
    ///      the outer session could be closed, so no swap context was pending).
    bytes internal nestedProbeBefore;
    bytes internal nestedProbeAfter;

    function setUp() public {
        manager = deployRealPoolManager();
        address tokenA = address(new MockERC20("TokenA", "TKA", 18));
        address tokenB = address(new MockERC20("TokenB", "TKB", 18));

        address hookProxy = deployHookAtFlagAddress(manager, address(this), treasury);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        registry = referralRegistryOf(hookProxy);
        registry.setHook(hookProxy);
        integrator = new RealV4SwapIntegrator(manager);
        lens = new MemeverseUniswapHookLens(manager);

        key = _poolKey(tokenA, tokenB);
        token0 = MockERC20(Currency.unwrap(key.currency0));
        token1 = MockERC20(Currency.unwrap(key.currency1));
        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        token0.approve(address(integrator), type(uint256).max);
        token1.approve(address(integrator), type(uint256).max);
        unboundTrader = _newFundedAccount();

        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, _midWordPrice(), false);
        manager.initialize(key, _midWordPrice());
        poolId = key.toId();
        // The Registry records the pool price when the hook calls it: a witness for which callback asked.
        registry.observePool(manager, poolId);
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
    // First swap and reporting rule
    // -----------------------------------------------------------------

    /// @notice A first swap carrying a valid hint binds in beforeSwap and is reported in the same
    ///         settlement: the first swap itself earns the rebate.
    function test_FirstSwapWithValidHintBindsAndEarnsRebateInTheSameSettlement() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, 0);
        SwapParams memory params = _params(true, 1 ether);
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebate(grossProtocolFee);

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
        assertEq(outcome.referredCalls, 1, "onReferredSwap called once");
        ReferralRegistryMock.FirstSwapCall memory firstSwap = registry.firstSwapCall(0);
        assertEq(firstSwap.referrerHint, REFERRER, "hint decoded from hookData");
        assertEq(firstSwap.referrer, REFERRER, "bound on the first swap");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.referrerHint, REFERRER, "the same address reaches the settlement");
        assertEq(reported.currency, address(token0), "reported in the fee currency");
        assertEq(reported.protocolFee, grossProtocolFee, "reported P is the quoted gross protocol fee");
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, 0, "Registry discount");
        assertEq(reported.sequence, firstSwap.sequence + 1, "onFirstSwap precedes onReferredSwap");

        assertEq(outcome.treasuryDelta, grossProtocolFee - expectedRebate, "treasury takes P - rebate");
        assertEq(outcome.custodyAfter, expectedRebate, "rebate taken into custody");
        assertEq(outcome.protocolFeeCollected, grossProtocolFee - expectedRebate, "event amount is the receipt");
        assertEq(outcome.protocolFeeCollectedCount, 1, "ProtocolFeeCollected logged once");
        assertGe(outcome.hookFeeBalanceDelta, outcome.custodyAfter, "custody backed by tokens held");
        assertEq(outcome.hookFeeBalanceDelta - outcome.lpFeeCollected, expectedRebate, "hook takes LP fee and rebate");

        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache bound");
        assertEq(uint256(firstTradeAt), block.timestamp, "trade clock started");
        assertTrue(resolved, "cache resolved");
    }

    /// @notice A first swap without a hint starts the trade clock but leaves the principal unbound: the
    ///         Registry is never asked for a split and the whole fee reaches the treasury.
    function test_FirstSwapWithoutHintStartsTheClockButIsNeverReported() public {
        _configureFeeLeg(true);
        SwapParams memory params = _params(true, 1 ether);
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        assertGt(grossProtocolFee, 0, "swap raises a protocol fee");

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
        assertEq(registry.firstSwapCall(0).referrerHint, address(0), "no hint");
        assertEq(registry.firstSwapCall(0).referrer, address(0), "nothing bound");
        assertEq(outcome.referredCalls, 0, "unbound principal is not reported");
        assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
        assertEq(outcome.custodyAfter, 0, "no custody");
        assertEq(outcome.protocolFeeCollected, grossProtocolFee, "event amount is P");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no custody in currency0");
        assertEq(hook.rebateCustodyOf(key.currency1), 0, "no custody in currency1");

        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, address(0), "cache unbound");
        assertEq(uint256(firstTradeAt), block.timestamp, "trade clock started");
        assertTrue(resolved, "cache resolved");
    }

    /// @notice A principal the Registry already bound keeps that referrer while the swap's own address
    ///         attributes the first swap: the binding is untouched, the swap's rebate goes to the address it
    ///         carried, and nothing accrues to the bound referrer.
    /// @dev The binding a registrar wrote before the first trade is the fallback for swaps without a valid
    ///      address; it is never replaced, and the first swap's address is temporary attribution.
    function test_RegistrarBoundPrincipalKeepsTheBindingAndAttributesTheFirstSwapToTheHint() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        registry.bindReferral(address(this), REFERRER);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(true, 1 ether);
        (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));

        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap asked exactly once");
        ReferralRegistryMock.FirstSwapCall memory firstSwap = registry.firstSwapCall(0);
        assertEq(firstSwap.referrerHint, OTHER_REFERRER, "the swap's address reached the Registry");
        assertEq(firstSwap.referrer, REFERRER, "the existing binding is answered, not replaced");
        assertEq(uint256(firstSwap.firstTradeAt), block.timestamp, "trade clock stamped");
        assertTrue(registry.hasTraded(address(this)), "trade clock started");
        assertEq(registry.referrerOf(address(this)), REFERRER, "the address did not overwrite the binding");
        uint64 tradeClock = uint64(block.timestamp);

        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache mirrors the binding");
        assertEq(uint256(firstTradeAt), tradeClock, "cache trade clock stamped");
        assertTrue(resolved, "cache resolved");

        // The swap is reported with its own address: that address takes this swap's rebate, and the bound
        // referrer's ledger does not move.
        assertEq(outcome.referredCalls, 1, "the first swap is reported");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(reported.rebate, quotedRebate, "Registry rebate");
        assertEq(reported.discount, quotedDiscount, "Registry discount");
        assertEq(registry.pendingRebate(OTHER_REFERRER, address(token0)), quotedRebate, "rebate to the hint");
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "the bound referrer earns nothing here");
        assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
        assertEq(outcome.custodyAfter, quotedRebate, "rebate taken into custody");

        // The next swap without an address settles under the binding, like every bound swap.
        _leaveTheAddressBatchWindow();
        (uint256 laterProtocolFee,,) = _quotedPAndSplit(params);
        Outcome memory later = _swapAndMeasure(params, "");
        assertEq(later.referredCalls, 2, "an address-less swap of a bound principal is reported");
        assertEq(registry.lastReferredSwapCall().referrerHint, address(0), "no address forwarded");
        uint256 laterRebate = _expectedRebate(laterProtocolFee);
        assertEq(
            registry.pendingRebate(REFERRER, address(token0)), laterRebate, "the bound referrer now earns the rebate"
        );
        assertEq(registry.referrerOf(address(this)), REFERRER, "binding still untouched");
        _assertCache(address(this), REFERRER, tradeClock, true);
    }

    /// @notice A principal that traded without a hint stays unbound, so only a later swap carrying a valid
    ///         address of its own is reported: that address attributes that one swap, and the binding stays
    ///         empty.
    /// @dev The first swap starts the trade clock and resolves the cache as unbound. The address of a later
    ///      swap is temporary attribution: it never reaches the cache or the Registry binding, so the following
    ///      address-less swap is not reported at all.
    function test_LaterSwapsOfATradedUnboundPrincipalAreReportedOnlyWithAValidAddress() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, 0);
        SwapParams memory params = _params(true, 1 ether);
        uint256 firstProtocolFee = _quoteProtocolFee(params);

        // The first swap has no hint: the trade clock starts, nothing binds, nothing is reported.
        Outcome memory first = _swapAndMeasure(params, "");
        assertEq(first.firstSwapCalls, 1, "onFirstSwap asked by the first swap");
        assertEq(first.referredCalls, 0, "an unbound, address-less swap is not reported");
        assertEq(first.treasuryDelta, firstProtocolFee, "whole P to the treasury");
        assertEq(first.custodyAfter, 0, "no custody");
        _assertCache(address(this), address(0), uint64(block.timestamp), true);

        // The second swap carries a valid address: this one swap is attributed to it.
        uint256 secondProtocolFee = _quoteProtocolFee(params);
        Outcome memory second = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));
        assertEq(second.firstSwapCalls, 1, "onFirstSwap is not repeated");
        assertEq(second.referredCalls, 1, "the address-carrying swap is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
        assertEq(reported.protocolFee, secondProtocolFee, "Registry is given P");
        uint256 secondRebate = _expectedRebate(secondProtocolFee);
        assertEq(second.treasuryDelta, secondProtocolFee - secondRebate, "treasury = P - rebate");
        assertEq(second.custodyAfter, secondRebate, "the rebate is taken into custody");
        // Temporary attribution leaves the cache and the Registry binding empty.
        _assertCache(address(this), address(0), uint64(block.timestamp), true);
        assertEq(registry.referrerOf(address(this)), address(0), "Registry binding stays empty");

        // Without an address the next swap has no referrer again and pays the whole fee.
        uint256 thirdProtocolFee = _quoteProtocolFee(params);
        Outcome memory third = _swapAndMeasure(params, "");
        assertEq(third.referredCalls, 1, "an address-less swap of an unbound principal is not reported");
        assertEq(third.treasuryDelta, thirdProtocolFee, "whole P to the treasury");
        assertEq(third.custodyAfter, secondRebate, "no new custody");
    }

    // -----------------------------------------------------------------
    // Swap referrer: the swap's own address, otherwise the binding
    // -----------------------------------------------------------------

    /// @notice Resolved swaps that settle in afterSwap revert atomically on malformed referral data.
    function test_HookData_ResolvedAfterSwapRejectsMalformedDataAndRollsBack() public {
        bytes memory expectedRevert = abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.afterSwap.selector,
            abi.encodeWithSelector(IMemeverseUniswapHook.InvalidHookData.selector),
            abi.encodePacked(Hooks.HookCallFailed.selector)
        );
        for (uint256 i; i < 2; ++i) {
            uint256 snapshot = vm.snapshotState();
            bool exactIn = i == 0;
            _configureFeeLeg(!exactIn);
            _bindViaFirstSwap();
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            StateSnapshot memory before = _readStateSnapshot();
            assertTrue(before.cacheResolved);
            vm.expectRevert(expectedRevert);
            this.swapAndBubble(params, abi.encode(OTHER_REFERRER));
            _assertStateUnchanged(before, _readStateSnapshot());
            vm.expectRevert(expectedRevert);
            this.swapAndBubble(params, hex"01");
            _assertStateUnchanged(before, _readStateSnapshot());
            assertEq(registry.firstSwapCallCount(), 1);
            vm.revertToState(snapshot);
        }
    }

    /// @notice A resolved principal's swap accepts a version-1 hook-data envelope that carries trailing
    ///         extension bytes, in both referral settlement phases: the extra bytes are ignored and the
    ///         carried address still attributes that one swap.
    /// @dev One exact-input swap per phase on the same bound principal. The fee leg picks the phase: with the
    ///      fee on the input, `beforeSwap` is the callback that first knows the protocol fee; with the fee on
    ///      the output it is `afterSwap`. Each iteration starts from the same snapshot of the bound fixture,
    ///      so both phases see identical state.
    function test_HookData_ResolvedSwapAcceptsTrailingBytesInBothSettlementPhases() public {
        registry.setRegistrySurfacesMirrored(true);
        // Version 1, a 20-byte address, then four bytes of extension data past the decoded envelope.
        bytes memory payload = abi.encodePacked(uint8(1), OTHER_REFERRER, hex"deadbeef");
        assertEq(payload.length, 25, "version-1 envelope plus four trailing bytes");

        for (uint256 i; i < 2; ++i) {
            uint256 snapshot = vm.snapshotState();
            bool feeOnInput = i == 0;
            _configureFeeLeg(feeOnInput);
            _bindViaFirstSwap();
            uint64 tradeClock = uint64(registry.firstSwapCall(0).firstTradeAt);
            registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
            _leaveTheAddressBatchWindow();
            // The one registered leg is where the protocol fee lands: the input leg, or the output leg.
            address feeCurrency = Currency.unwrap(feeOnInput ? key.currency0 : key.currency1);
            uint256 hintPendingBefore = registry.pendingRebate(OTHER_REFERRER, feeCurrency);
            uint256 boundPendingBefore = registry.pendingRebate(REFERRER, feeCurrency);

            SwapParams memory params = _params(true, 1 ether);
            (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);

            Outcome memory outcome = _swapAndMeasure(params, payload);

            assertEq(outcome.referredCalls, 2, "the binding swap plus this one, no further call");
            assertEq(
                registry.lastReferredSwapCall().referrerHint,
                OTHER_REFERRER,
                "the address decodes from the envelope, the trailing bytes are ignored"
            );
            assertEq(
                registry.pendingRebate(OTHER_REFERRER, feeCurrency),
                hintPendingBefore + quotedRebate,
                "the rebate accrues to the swap's address"
            );
            assertEq(
                registry.pendingRebate(REFERRER, feeCurrency),
                boundPendingBefore,
                "the bound referrer's ledger is untouched"
            );
            assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
            assertEq(registry.referrerOf(address(this)), REFERRER, "binding still names the bound referrer");
            _assertCache(address(this), REFERRER, tradeClock, true);

            vm.revertToState(snapshot);
        }
    }

    /// @notice A bound principal whose swap carries no address, a zero address, its own address, or hook data
    ///         with an unknown version is reported once with no address; the Registry then settles under the
    ///         binding, and no form reverts.
    function test_BoundPrincipalWithoutAValidAddressSettlesUnderItsBinding() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        // The clock the Registry answered on the binding swap; the warp below must not change the expectation.
        uint64 tradeClock = uint64(registry.firstSwapCall(0).firstTradeAt);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();

        bytes[4] memory hookDataOptions = [
            bytes(""),
            abi.encodePacked(uint8(1), address(0)),
            abi.encodePacked(uint8(1), address(this)),
            hex"112233445566778899aabbccddeeff"
        ];
        for (uint256 i = 0; i < hookDataOptions.length; i++) {
            SwapParams memory params = _params(true, 1 ether);
            (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);
            uint256 pendingBefore = registry.pendingRebate(REFERRER, address(token0));

            Outcome memory outcome = _swapAndMeasure(params, hookDataOptions[i]);

            assertEq(outcome.referredCalls, 2 + i, "every form is reported exactly once");
            ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
            assertEq(reported.referee, address(this), "reported for the principal");
            assertEq(reported.referrerHint, address(0), "an invalid address is forwarded as none");
            assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
            assertEq(reported.rebate, quotedRebate, "Registry rebate");
            assertEq(reported.discount, quotedDiscount, "Registry discount");
            assertEq(
                registry.pendingRebate(REFERRER, address(token0)),
                pendingBefore + quotedRebate,
                "the bound referrer earns the rebate"
            );
            assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury = P - split");
            assertEq(outcome.custodyAfter, registry.pendingRebate(REFERRER, address(token0)), "custody matches ledger");
        }
        _assertCache(address(this), REFERRER, tradeClock, true);
        assertEq(registry.referrerOf(address(this)), REFERRER, "binding untouched");
    }

    /// @notice A bound principal whose swap carries a different valid address is attributed to that address
    ///         for this swap alone: the rebate goes to the address, the bound referrer's ledger does not move,
    ///         and neither the binding nor the cache changes.
    function test_BoundPrincipalCarryingAnotherValidAddressAttributesOnlyThatSwap() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();
        IMemeverseReferralRegistry.Binding memory bindingBefore = registry.bindingOf(address(this));
        uint256 boundPendingBefore = registry.pendingRebate(REFERRER, address(token0));
        uint256 hintPendingBefore = registry.pendingRebate(OTHER_REFERRER, address(token0));

        SwapParams memory params = _params(true, 1 ether);
        (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));

        assertEq(outcome.referredCalls, 2, "the swap is reported once");
        assertEq(registry.lastReferredSwapCall().referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
        assertEq(
            registry.pendingRebate(OTHER_REFERRER, address(token0)),
            hintPendingBefore + quotedRebate,
            "the rebate accrues to the swap's address"
        );
        assertEq(
            registry.pendingRebate(REFERRER, address(token0)),
            boundPendingBefore,
            "the bound referrer's ledger is untouched"
        );
        assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
        assertEq(outcome.custodyAfter, quotedRebate, "rebate taken into custody");

        // The binding and the cache keep the bound referrer, field by field.
        IMemeverseReferralRegistry.Binding memory bindingAfter = registry.bindingOf(address(this));
        assertEq(bindingAfter.referrer, bindingBefore.referrer, "binding referrer unchanged");
        assertEq(bindingAfter.boundAt, bindingBefore.boundAt, "binding timestamp unchanged");
        assertEq(bindingAfter.firstTradeAt, bindingBefore.firstTradeAt, "trade clock unchanged");
        _assertCache(address(this), REFERRER, bindingBefore.firstTradeAt, true);
    }

    /// @notice The Registry events of a swap name the swap's own referrer, not the binding: a bound principal
    ///         carrying another address accrues the rebate event and the discount event under that address.
    function test_RegistryEventsNameTheReferrerOfThisSwap() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();

        SwapParams memory params = _params(true, 1 ether);
        (, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);

        vm.recordLogs();
        _swap(params, abi.encodePacked(uint8(1), OTHER_REFERRER));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 refereeTopic = bytes32(uint256(uint160(address(this))));
        bytes32 referrerTopic = bytes32(uint256(uint160(OTHER_REFERRER)));
        uint256 rebateEvents;
        uint256 discountEvents;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(registry) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IMemeverseReferralRegistry.ReferralRebateAccrued.selector) {
                assertEq(logs[i].topics[1], refereeTopic, "rebate event names the referee");
                assertEq(logs[i].topics[2], referrerTopic, "rebate event names the swap's referrer");
                assertEq(logs[i].topics[3], bytes32(uint256(uint160(address(token0)))), "rebate currency");
                assertEq(abi.decode(logs[i].data, (uint256)), quotedRebate, "rebate amount");
                rebateEvents++;
            } else if (logs[i].topics[0] == IMemeverseReferralRegistry.RefereeDiscountApplied.selector) {
                assertEq(logs[i].topics[1], refereeTopic, "discount event names the referee");
                assertEq(logs[i].topics[2], referrerTopic, "discount event names the swap's referrer");
                assertEq(logs[i].topics[3], bytes32(uint256(uint160(address(token0)))), "discount currency");
                (uint256 discountAmount,) = abi.decode(logs[i].data, (uint256, uint8));
                assertEq(discountAmount, quotedDiscount, "discount amount");
                discountEvents++;
            }
        }
        assertEq(rebateEvents, 1, "one rebate event");
        assertEq(discountEvents, 1, "one discount event");
    }

    /// @notice `onReferredSwap` never writes the binding: after a series of swaps carrying a zero address, the
    ///         principal's own address, another valid address, and no address at all, the binding is identical
    ///         field by field.
    function test_OnReferredSwapNeverWritesTheBinding() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();
        IMemeverseReferralRegistry.Binding memory before = registry.bindingOf(address(this));

        bytes[4] memory hookDataOptions = [
            bytes(""),
            abi.encodePacked(uint8(1), address(0)),
            abi.encodePacked(uint8(1), OTHER_REFERRER),
            abi.encodePacked(uint8(1), address(this))
        ];
        for (uint256 i = 0; i < hookDataOptions.length; i++) {
            _swap(_params(true, 1 ether), hookDataOptions[i]);
            IMemeverseReferralRegistry.Binding memory current = registry.bindingOf(address(this));
            assertEq(current.referrer, before.referrer, "binding referrer unchanged");
            assertEq(current.boundAt, before.boundAt, "binding timestamp unchanged");
            assertEq(current.firstTradeAt, before.firstTradeAt, "trade clock unchanged");
        }
        assertEq(registry.referredSwapCallCount(), 5, "every swap was reported");
    }

    // -----------------------------------------------------------------
    // Cache: written by the first swap only, read by every settlement
    // -----------------------------------------------------------------

    /// @notice A resolved but unbound cache is never asked while the swap carries no valid address; the whole
    ///         fee reaches the treasury and the cache keeps its three fields.
    function test_UnboundCacheIsNotAskedForInvalidAddresses() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(true, 1 ether);

        Outcome memory first = _swapAndMeasure(params, "");
        assertEq(first.firstSwapCalls, 1, "onFirstSwap asked by the first swap");
        assertEq(first.referredCalls, 0, "the unbound first swap is not reported");
        uint64 firstTradeAt = uint64(block.timestamp);
        _assertCache(address(this), address(0), firstTradeAt, true);

        bytes[4] memory hookDataOptions = [
            bytes(""),
            abi.encodePacked(uint8(1), address(0)),
            abi.encodePacked(uint8(1), address(this)),
            hex"112233445566778899aabbccddeeff"
        ];
        for (uint256 i = 0; i < hookDataOptions.length; i++) {
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            Outcome memory outcome = _swapAndMeasure(params, hookDataOptions[i]);
            assertEq(outcome.referredCalls, 0, "an invalid address leaves the swap unreported");
            assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
            assertEq(outcome.custodyAfter, 0, "no custody");
            _assertCache(address(this), address(0), firstTradeAt, true);
        }
        assertEq(registry.referrerOf(address(this)), address(0), "binding stays empty");
    }

    /// @notice A resolved but unbound cache is asked exactly once when the swap carries a valid address, with
    ///         that address; afterwards the cache still holds no referrer and the same clock.
    function test_UnboundCacheIsAskedOnceForAValidAddressAndStaysUnbound() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(true, 1 ether);

        Outcome memory first = _swapAndMeasure(params, "");
        assertEq(first.referredCalls, 0, "the unbound first swap is not reported");
        uint64 firstTradeAt = uint64(block.timestamp);
        uint256 hintPendingBefore = registry.pendingRebate(OTHER_REFERRER, address(token0));

        // Quoted as the same address-carrying swap: a traded-unbound principal's address-less quote previews
        // nothing, so the referral amounts come from the quote that names the address.
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(hook, key, params, address(this), OTHER_REFERRER);
        uint256 grossProtocolFee = quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount;
        uint256 quotedRebate = quote.referralRebateAmount;
        uint256 quotedDiscount = quote.referralDiscountAmount;
        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));
        assertEq(outcome.referredCalls, 1, "the address-carrying swap is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(
            registry.pendingRebate(OTHER_REFERRER, address(token0)),
            hintPendingBefore + quotedRebate,
            "the rebate accrues to the swap's address"
        );
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "nothing accrues to an unused binding");
        assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
        assertEq(outcome.custodyAfter, quotedRebate, "rebate taken into custody");

        // The cache keeps its three fields; the Registry binding stays empty.
        _assertCache(address(this), address(0), firstTradeAt, true);
        assertEq(registry.referrerOf(address(this)), address(0), "binding stays empty");
    }

    /// @notice The referral cache is written by the first swap only: a bound principal's later swaps carrying
    ///         no address, a zero address, another valid address, or its own address leave it unchanged.
    function test_CacheIsWrittenByTheFirstSwapOnly() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);

        Outcome memory first = _swapAndMeasure(_params(true, 1 ether), abi.encodePacked(uint8(1), REFERRER));
        assertEq(first.firstSwapCalls, 1, "onFirstSwap asked by the first swap");
        uint64 firstTradeAt = uint64(block.timestamp);
        _assertCache(address(this), REFERRER, firstTradeAt, true);
        _leaveTheAddressBatchWindow();

        bytes[4] memory hookDataOptions = [
            bytes(""),
            abi.encodePacked(uint8(1), address(0)),
            abi.encodePacked(uint8(1), OTHER_REFERRER),
            abi.encodePacked(uint8(1), address(this))
        ];
        for (uint256 i = 0; i < hookDataOptions.length; i++) {
            Outcome memory outcome = _swapAndMeasure(_params(true, 1 ether), hookDataOptions[i]);
            assertEq(outcome.firstSwapCalls, 1, "onFirstSwap is never repeated");
            assertEq(outcome.referredCalls, 2 + i, "the bound cache is reported on every swap");
            _assertCache(address(this), REFERRER, firstTradeAt, true);
        }
    }

    /// @notice A bound principal whose swap carries its own address as the hint settles normally under its
    ///         binding: the principal's address counts as no address, so nothing reverts and the swap is
    ///         reported with no address.
    function test_HintNamingTheBoundPrincipalSettlesUnderItsBinding() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        // The clock the Registry answered on the binding swap; the warp below must not change the expectation.
        uint64 tradeClock = uint64(registry.firstSwapCall(0).firstTradeAt);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();

        SwapParams memory params = _params(true, 1 ether);
        (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);
        uint256 pendingBefore = registry.pendingRebate(REFERRER, address(token0));

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), address(this)));

        assertEq(outcome.referredCalls, 2, "the swap is reported once");
        assertEq(registry.lastReferredSwapCall().referrerHint, address(0), "own address is forwarded as none");
        assertEq(
            registry.pendingRebate(REFERRER, address(token0)),
            pendingBefore + quotedRebate,
            "the bound referrer earns the rebate"
        );
        assertEq(outcome.traderInputPaid, 1 ether, "the requested input was paid in full");
        assertGt(outcome.traderOutputReceived, 0, "the swap delivered its output");
        assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
        _assertCache(address(this), REFERRER, tradeClock, true);
    }

    /// @notice Every path forwards the swap's own address to `onReferredSwap`: the two paths that settle in
    ///         beforeSwap and the two that settle in afterSwap alike.
    /// @dev A bound principal carries a different valid address, so the address is the referrer of that one
    ///      swap. The Registry mock records the argument it received; the pool price it records tells which
    ///      callback asked (before the core swap moved the price, or after).
    function test_EveryPathForwardsTheSwapAddressToOnReferredSwap() public {
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, 0);
        _leaveTheAddressBatchWindow();

        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _configureFeeLeg(feeOnInput);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            (uint160 preSqrtPriceX96,,,) = manager.getSlot0(poolId);
            uint256 callsBefore = registry.referredSwapCallCount();

            _swap(params, abi.encodePacked(uint8(1), OTHER_REFERRER));

            (uint160 postSqrtPriceX96,,,) = manager.getSlot0(poolId);
            assertEq(registry.referredSwapCallCount(), callsBefore + 1, "reported exactly once");
            ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
            assertEq(reported.referee, address(this), "reported for the principal");
            assertEq(reported.referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
            assertEq(
                uint256(reported.sqrtPriceX96),
                uint256(exactIn == feeOnInput ? preSqrtPriceX96 : postSqrtPriceX96),
                "asked in the callback that first knows P"
            );

            vm.revertToState(snapshot);
        }
    }

    /// @notice On every path a swap that carries another valid address settles wei-identically to the same
    ///         swap without an address, under the same effective terms: the address only chooses who is
    ///         credited, never how much is carved out of the protocol fee.
    /// @dev Two runs from one snapshot of a bound principal, with the Registry answering the same split for
    ///      both. The address-carrying run's rebate is credited to the address, so only the ledger owner
    ///      differs; treasury, custody, LP fee, and the trader's amounts are compared field by field.
    function test_FourPaths_SettlingWithAnotherAddressMatchesNoAddressUnderTheSameTerms() public {
        _configureFeeLeg(true);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();

        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            _configureFeeLeg(feeOnInput);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            uint256 expectedRebate = _expectedRebate(grossProtocolFee);
            uint256 expectedDiscount = _expectedDiscount(grossProtocolFee);
            uint256 snapshot = vm.snapshotState();

            Outcome memory plain = _swapAndMeasure(params, "");
            vm.revertToState(snapshot);

            Outcome memory hinted = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));

            // Each run pays the treasury exactly P - rebate - discount under the same answered terms.
            assertEq(plain.treasuryDelta, grossProtocolFee - expectedRebate - expectedDiscount, "no address: treasury");
            assertEq(
                hinted.treasuryDelta, grossProtocolFee - expectedRebate - expectedDiscount, "with address: treasury"
            );
            assertEq(hinted.treasuryDelta, plain.treasuryDelta, "treasury identical");
            assertEq(hinted.custodyAfter, plain.custodyAfter, "custody identical");
            assertEq(hinted.protocolFeeCollected, plain.protocolFeeCollected, "event amount identical");
            assertEq(hinted.lpFeeCollected, plain.lpFeeCollected, "LP fee identical");
            assertEq(hinted.lpFeePerShare, plain.lpFeePerShare, "LP fee growth identical");
            assertEq(hinted.traderInputPaid, plain.traderInputPaid, "trader input identical");
            assertEq(hinted.traderOutputReceived, plain.traderOutputReceived, "trader output identical");
            assertEq(hinted.coreInput, plain.coreInput, "core input identical");
            assertEq(hinted.grossOutput, plain.grossOutput, "pool output identical");
            assertEq(hinted.postSqrtPriceX96, plain.postSqrtPriceX96, "pool ends at the same price");

            vm.revertToState(snapshot);
        }
    }

    /// @notice A bound principal whose swap carries the bound referrer's own address is reported with that
    ///         address and accrues to the same referrer: the address and the binding name one referrer.
    function test_BoundPrincipalCarryingItsOwnReferrerAddressIsAttributedToIt() public {
        _configureFeeLeg(true);
        registry.setRegistrySurfacesMirrored(true);
        _bindViaFirstSwap();
        // The clock the Registry answered on the binding swap; the warp below must not change the expectation.
        uint64 tradeClock = uint64(registry.firstSwapCall(0).firstTradeAt);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        _leaveTheAddressBatchWindow();
        uint256 pendingBefore = registry.pendingRebate(REFERRER, address(token0));

        SwapParams memory params = _params(true, 1 ether);
        (uint256 grossProtocolFee, uint256 quotedRebate, uint256 quotedDiscount) = _quotedPAndSplit(params);

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

        assertEq(outcome.referredCalls, 2, "the swap is reported once");
        assertEq(registry.lastReferredSwapCall().referrerHint, REFERRER, "the bound address is forwarded");
        assertEq(
            registry.pendingRebate(REFERRER, address(token0)),
            pendingBefore + quotedRebate,
            "the rebate accrues to the bound referrer"
        );
        assertEq(outcome.treasuryDelta, grossProtocolFee - quotedRebate - quotedDiscount, "treasury share");
        _assertCache(address(this), REFERRER, tradeClock, true);
    }

    /// @notice The largest give-away the tiers allow (rebate plus discount at the 1500 nominal bps carve cap)
    ///         settles on every path: the split is exactly the cap of P (1500/3500 of P) and the treasury
    ///         keeps at least P x 2000/3500.
    /// @dev The Registry answers 1000 bps rebate and 500 bps discount, nominal rates of the total swap fee
    ///      applied to P as P * bps / 3,500 (the tier 3 maximum). Each component rounds down, so the carved
    ///      amount never exceeds the cap and the rounding dust stays with the treasury.
    function test_SplitAtTheTierCarveCapKeepsTheTreasuryAtLeastTwentyPercent() public {
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();

        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            _configureFeeLeg(feeOnInput);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            assertGt(grossProtocolFee, 0, "path raises a protocol fee");
            uint256 snapshot = vm.snapshotState();

            registry.setSplitBps(1_000, 500);
            Outcome memory outcome = _swapAndMeasure(params, "");

            ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
            uint256 carveCap = FullMath.mulDiv(grossProtocolFee, 1_500, FeeMath.PROTOCOL_FEE_SHARE_BPS);
            assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
            assertLe(reported.rebate + reported.discount, carveCap, "rebate + discount <= 1500/3500 of P");
            assertEq(
                outcome.treasuryDelta,
                grossProtocolFee - reported.rebate - reported.discount,
                "treasury = P - rebate - discount"
            );
            assertGe(
                outcome.treasuryDelta,
                FullMath.mulDiv(grossProtocolFee, 2_000, FeeMath.PROTOCOL_FEE_SHARE_BPS),
                "treasury keeps at least 2000/3500 of P"
            );
            assertEq(outcome.custodyAfter, reported.rebate, "custody holds the rebate");
            assertEq(outcome.lpFeeCollectedCount, 1, "LPFeeCollected logged once");

            vm.revertToState(snapshot);
        }
    }

    // -----------------------------------------------------------------
    // Abnormal `onFirstSwap` answers
    // -----------------------------------------------------------------

    /// @notice A Registry answer without a trade clock is not a resolution. On every path the swap settles
    ///         like an unbound one (whole P to the treasury, no `onReferredSwap`), although the Registry
    ///         would answer a split, and the cache stays unresolved.
    function test_FirstSwapAnswerWithoutTradeClockIsNotCachedAndPaysTheWholeFee() public {
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        registry.forceFirstSwapAnswer(REFERRER, 0);

        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _configureFeeLeg(feeOnInput);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            assertGt(grossProtocolFee, 0, "path raises a protocol fee");

            Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

            assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
            assertEq(outcome.referredCalls, 0, "not reported, so no rebate or discount can arise");
            assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
            assertEq(outcome.custodyAfter, 0, "no custody");
            assertEq(outcome.protocolFeeCollected, grossProtocolFee, "event amount is P");
            _assertCache(address(this), address(0), 0, false);

            vm.revertToState(snapshot);
        }
    }

    /// @notice An unresolved cache is never reported, whether the swap carries a valid address or none: the
    ///         exception holds for the whole class, not just for a hint that was already forwarded.
    function test_UnresolvedCacheIsNeverReportedWhateverTheAddress() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        registry.forceFirstSwapAnswer(REFERRER, 0);
        SwapParams memory params = _params(true, 1 ether);

        bytes[2] memory hookDataOptions = [abi.encodePacked(uint8(1), REFERRER), bytes("")];
        for (uint256 i = 0; i < hookDataOptions.length; i++) {
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            Outcome memory outcome = _swapAndMeasure(params, hookDataOptions[i]);
            assertEq(outcome.firstSwapCalls, i + 1, "each swap asks again while the cache is unresolved");
            assertEq(outcome.referredCalls, 0, "an unresolved cache is never reported");
            assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
            assertEq(outcome.custodyAfter, 0, "no custody");
            _assertCache(address(this), address(0), 0, false);
        }
    }

    /// @notice A Registry answer without a trade clock leaves the cache unresolved, so the next swap asks
    ///         again; the first answer that carries a clock is cached and that swap binds and reports.
    function test_SwapAfterAnAnswerWithoutTradeClockAsksAgainAndCachesTheNextClock() public {
        _assertAnswerWithoutClockLeavesTheNextSwapAsking(REFERRER);
    }

    /// @notice An answer that names the principal as its own referrer and carries no trade clock is treated
    ///         as the missing clock alone: nothing is cached and the next swap asks again.
    function test_SwapAfterAnAnswerNamingThePrincipalWithoutTradeClockAsksAgain() public {
        _assertAnswerWithoutClockLeavesTheNextSwapAsking(address(this));
    }

    /// @notice A Registry answer that names the principal as its own referrer is cached as unbound, trade
    ///         clock included. Address-less swaps of that principal are never reported; a later swap that
    ///         carries a valid address of its own is reported once for that address and still leaves the
    ///         binding empty.
    function test_FirstSwapAnswerNamingThePrincipalIsCachedAsUnbound() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        registry.forceFirstSwapAnswer(address(this), uint64(block.timestamp));
        SwapParams memory params = _params(true, 1 ether);
        uint256 grossProtocolFee = _quoteProtocolFee(params);

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(registry.firstSwapCall(0).referrer, address(this), "the Registry answered the principal itself");
        _assertCache(address(this), address(0), uint64(block.timestamp), true);
        assertEq(outcome.referredCalls, 0, "a self-referral answer binds nothing and reports nothing");
        assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
        assertEq(outcome.custodyAfter, 0, "no custody");

        // An address-less later swap: the resolved-but-unbound cache is not asked.
        uint256 laterProtocolFee = _quoteProtocolFee(params);
        Outcome memory later = _swapAndMeasure(params, "");
        assertEq(later.firstSwapCalls, 1, "the resolved cache is not asked again");
        assertEq(later.referredCalls, 0, "no address, no referrer: not reported");
        assertEq(later.treasuryDelta, laterProtocolFee, "whole P to the treasury");
        assertEq(later.custodyAfter, 0, "no custody");

        // A swap carrying a valid address is reported for that address; the principal's own address would
        // count as no address and be dropped.
        uint256 hintedProtocolFee = _quoteProtocolFee(params);
        Outcome memory hinted = _swapAndMeasure(params, abi.encodePacked(uint8(1), OTHER_REFERRER));
        assertEq(hinted.referredCalls, 1, "the address-carrying swap is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.referrerHint, OTHER_REFERRER, "the swap's own address is forwarded");
        assertEq(reported.protocolFee, hintedProtocolFee, "Registry is given P");
        uint256 hintedRebate = _expectedRebate(hintedProtocolFee);
        uint256 hintedDiscount = _expectedDiscount(hintedProtocolFee);
        assertEq(hinted.treasuryDelta, hintedProtocolFee - hintedRebate - hintedDiscount, "treasury share");
        assertEq(hinted.custodyAfter, hintedRebate, "rebate into custody");
        _assertCache(address(this), address(0), uint64(block.timestamp), true);
        assertEq(registry.referrerOf(address(this)), address(0), "binding stays empty");

        // The principal's own address is no address: the swap falls back to the empty binding and is not
        // reported.
        uint256 selfHintedProtocolFee = _quoteProtocolFee(params);
        Outcome memory selfHinted = _swapAndMeasure(params, abi.encodePacked(uint8(1), address(this)));
        assertEq(selfHinted.referredCalls, 1, "a hint naming the principal does not report");
        assertEq(selfHinted.treasuryDelta, selfHintedProtocolFee, "whole P to the treasury");
        assertEq(selfHinted.custodyAfter, hintedRebate, "no new custody");
    }

    /// @notice A bound principal is reported even when the gross protocol fee rounds to zero.
    function test_ZeroProtocolFeeIsStillReportedForABoundPrincipal() public {
        _configureFeeLeg(true);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, 0);
        // Ten wei in: both the LP fee and the protocol fee round down to zero.
        SwapParams memory params = _params(true, 10);
        assertEq(_quoteProtocolFee(params), 0, "precondition: the swap raises no protocol fee");

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(outcome.referredCalls, 2, "zero-fee swap is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.currency, address(token0), "reported in the fee currency");
        assertEq(reported.protocolFee, 0, "reported P is zero");
        assertEq(reported.rebate, 0, "no rebate on a zero fee");
        assertEq(outcome.treasuryDelta, 0, "treasury receives nothing");
        assertEq(outcome.custodyAfter, 0, "no custody");
        assertEq(outcome.protocolFeeCollectedCount, 0, "no ProtocolFeeCollected for a zero fee");
        assertEq(outcome.traderInputPaid, 10, "swap still settles");
    }

    /// @notice A pool whose fee leg is not a registered protocol-fee currency (the PT/POL shape) is still
    ///         reported for a bound principal; the Registry answers zero there, so the treasury takes the
    ///         whole fee and no custody appears.
    function test_IneligiblePoolIsStillReportedButTakesNoRebate() public {
        _bindViaFirstSwap();
        SwapParams memory params = _params(true, 1 ether);
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        assertGt(grossProtocolFee, 0, "swap raises a protocol fee");

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(outcome.referredCalls, 2, "ineligible pool is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.currency, address(token0), "reported in the pool's input currency");
        assertEq(reported.protocolFee, grossProtocolFee, "reported P");
        assertEq(reported.rebate, 0, "Registry returns no rebate for an ineligible currency");
        assertEq(outcome.treasuryDelta, grossProtocolFee, "whole P to the treasury");
        assertEq(outcome.custodyAfter, 0, "no custody");
        assertEq(outcome.protocolFeeCollected, grossProtocolFee, "event amount is P");
    }

    // -----------------------------------------------------------------
    // Registry call timing: exactly one call per swap, in the callback that first knows P
    // -----------------------------------------------------------------

    function test_OnReferredSwapIsAskedInBeforeSwap_ExactInFeeOnInput() public {
        _assertAskedOnceIn(true, true, true);
    }

    function test_OnReferredSwapIsAskedInBeforeSwap_ExactOutFeeOnOutput() public {
        _assertAskedOnceIn(false, false, true);
    }

    function test_OnReferredSwapIsAskedInAfterSwap_ExactInFeeOnOutput() public {
        _assertAskedOnceIn(true, false, false);
    }

    function test_OnReferredSwapIsAskedInAfterSwap_ExactOutFeeOnInput() public {
        _assertAskedOnceIn(false, true, false);
    }

    // -----------------------------------------------------------------
    // Settlement per path
    // -----------------------------------------------------------------

    function test_Settlement_ExactInFeeOnInput() public {
        _assertSettlementPerPath(true, true);
    }

    function test_Settlement_ExactOutFeeOnOutput() public {
        _assertSettlementPerPath(false, false);
    }

    function test_Settlement_ExactInFeeOnOutput() public {
        _assertSettlementPerPath(true, false);
    }

    function test_Settlement_ExactOutFeeOnInput() public {
        _assertSettlementPerPath(false, true);
    }

    /// @notice A rebate equal to the whole protocol fee is accepted on every path: the treasury receives
    ///         nothing, no zero-amount take happens, and the event reports zero.
    function test_RebateEqualToWholeProtocolFeeLeavesNothingForTreasury() public {
        _bindViaFirstSwap();

        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _configureFeeLeg(feeOnInput);
            registry.setSplitBps(FeeMath.PROTOCOL_FEE_SHARE_BPS, 0);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            assertGt(grossProtocolFee, 0, "path raises a protocol fee");

            Outcome memory outcome = _swapAndMeasure(params, "");

            assertEq(registry.lastReferredSwapCall().rebate, grossProtocolFee, "rebate equals P");
            assertEq(outcome.treasuryDelta, 0, "treasury receives nothing");
            assertEq(outcome.protocolFeeCollected, 0, "event reports a zero receipt");
            assertEq(outcome.protocolFeeCollectedCount, 1, "ProtocolFeeCollected still logged");
            assertEq(outcome.custodyAfter, grossProtocolFee, "whole P in custody");
            // Fee-on-input paths take the LP fee and the rebate in one currency; the others take only the rebate.
            uint256 expectedHookTake = grossProtocolFee + (feeOnInput ? outcome.lpFeeCollected : 0);
            assertEq(outcome.hookFeeBalanceDelta, expectedHookTake, "hook takes the LP fee and the whole P");
            assertGe(outcome.hookFeeBalanceDelta, outcome.custodyAfter, "custody backed by tokens held");

            vm.revertToState(snapshot);
        }
    }

    /// @notice In the reverse direction the fee follows the registered input leg, and custody grows in that
    ///         leg only.
    function test_ReverseDirectionKeepsFeeAndCustodyOnTheRegisteredInputLeg() public {
        hook.setProtocolFeeCurrency(key.currency1, true);
        hook.setProtocolFeeCurrency(key.currency0, false);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, 0);

        SwapParams memory params = SwapParams({
            zeroForOne: false,
            amountSpecified: int256(_pathAmount(false)),
            sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
        });
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebate(grossProtocolFee);

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(outcome.feeCurrency, address(token1), "fee on the registered input leg");
        assertEq(registry.lastReferredSwapCall().currency, address(token1), "reported in token1");
        assertEq(registry.lastReferredSwapCall().rebate, expectedRebate, "Registry rebate");
        assertEq(outcome.treasuryDelta, grossProtocolFee - expectedRebate, "token1 to the treasury");
        assertEq(hook.rebateCustodyOf(key.currency1), expectedRebate, "token1 custody");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no token0 custody");
        assertEq(outcome.traderOutputReceived, _pathAmount(false), "requested output delivered");
    }

    // -----------------------------------------------------------------
    // Referral discount: where it lands on each path
    // -----------------------------------------------------------------

    /// @notice Path 1: the discount stays inside the trader's input and is swapped by the core.
    function test_Discount_ExactInFeeOnInput() public {
        _assertDiscountPerPath(true, true);
    }

    /// @notice Path 2: the discount lowers what the hook reserves on the output leg, so the pool is asked for
    ///         less output and the trader pays less input while receiving the requested output.
    function test_Discount_ExactOutFeeOnOutput() public {
        _assertDiscountPerPath(false, false);
    }

    /// @notice Path 3: the trader's net output grows by the discount.
    function test_Discount_ExactInFeeOnOutput() public {
        _assertDiscountPerPath(true, false);
    }

    /// @notice Path 4: the trader's input shrinks by the discount.
    function test_Discount_ExactOutFeeOnInput() public {
        _assertDiscountPerPath(false, true);
    }

    /// @notice The first swap of a principal settles with rebate and discount like every later swap.
    function test_FirstSwapWithValidHintEarnsRebateAndDiscountInTheSameSettlement() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(true, 1 ether);
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
        uint256 expectedRebate = _expectedRebate(quote.estimatedProtocolFeeAmount);
        uint256 expectedDiscount = _expectedDiscount(quote.estimatedProtocolFeeAmount);
        uint256 undiscountedCoreInput =
            OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, true, OrdinarySwapMath.deriveFeeSplit(quote.feeBps)
        )
        .coreInputTarget;

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
        assertEq(outcome.referredCalls, 1, "onReferredSwap called once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, expectedDiscount, "Registry discount");
        assertEq(outcome.coreInput, undiscountedCoreInput + expectedDiscount, "discount stays in the core input");
        assertEq(outcome.treasuryDelta, quote.estimatedProtocolFeeAmount - expectedRebate - expectedDiscount);
        assertEq(outcome.custodyAfter, expectedRebate, "custody holds the rebate only");
        (address referrer,, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache bound");
        assertTrue(resolved, "cache resolved");
    }

    // -----------------------------------------------------------------
    // Exact-output / fee-on-output: the discount lands on the input side
    // -----------------------------------------------------------------

    /// @notice Path 2 on a principal's first swap: the hint binds in beforeSwap, the same settlement takes the
    ///         discount, and the cache keeps the binding.
    function test_FirstSwapWithValidHintTakesADiscountOnExactOutFeeOnOutput() public {
        _configureFeeLeg(false);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(false, _pathAmount(false));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
        uint256 expectedRebate = _expectedRebate(quote.estimatedProtocolFeeAmount);
        uint256 expectedDiscount = _expectedDiscount(quote.estimatedProtocolFeeAmount);
        assertGt(expectedDiscount, 0, "the Registry answers a discount");

        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

        _assertSingleWordPath(outcome, "path 2 / first swap");
        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
        assertEq(outcome.referredCalls, 1, "onReferredSwap called once in the same settlement");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.sequence, registry.firstSwapCall(0).sequence + 1, "onFirstSwap precedes onReferredSwap");
        assertEq(reported.protocolFee, quote.estimatedProtocolFeeAmount, "Registry is given the quoted gross fee");
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, expectedDiscount, "Registry discount");
        assertEq(outcome.treasuryDelta, quote.estimatedProtocolFeeAmount - expectedRebate - expectedDiscount);
        assertEq(outcome.custodyAfter, expectedRebate, "custody holds the rebate only");
        _assertPath2Landing(outcome, _pathAmount(false), quote.feeBps, expectedDiscount);

        (address referrer,, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, REFERRER, "cache bound by the first swap");
        assertTrue(resolved, "cache resolved by the first swap");
    }

    /// @notice Path 2 with the whole protocol fee discounted: the hook reserves nothing on the output leg, so
    ///         the pool is asked for the requested output only and none of it is taken. The trader still pays
    ///         the undiscounted LP fee on top of a core input that is now smaller.
    function test_Path2DiscountEqualToWholeProtocolFeeReservesNothingOnTheOutputLeg() public {
        _configureFeeLeg(false);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);

        SwapParams memory params = _params(false, _pathAmount(false));
        uint256 feeBps = _quote(params).feeBps;
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        assertGt(grossProtocolFee, 0, "the swap raises a protocol fee");

        Outcome memory outcome = _swapAndMeasure(params, "");

        _assertSingleWordPath(outcome, "path 2 / discount = P");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(reported.discount, grossProtocolFee, "the discount is the whole P");
        assertEq(reported.rebate, 0, "no rebate");

        // Nothing is reserved: the pool delivers the requested output and the trader receives all of it.
        assertEq(outcome.grossOutput, _pathAmount(false), "pool output equals the request");
        assertEq(outcome.traderOutputReceived, _pathAmount(false), "requested output delivered");
        assertEq(outcome.treasuryDelta, 0, "treasury receives nothing");
        assertEq(outcome.custodyAfter, 0, "no custody");
        assertEq(outcome.hookFeeBalanceDelta, 0, "the hook takes nothing in the fee currency");
        assertEq(outcome.protocolFeeCollected, 0, "event reports a zero receipt");
        assertEq(outcome.protocolFeeCollectedCount, 1, "ProtocolFeeCollected still logged");

        // The LP fee is still the undiscounted one: the trader pays less only because the core swap shrank.
        _assertPath2Landing(outcome, _pathAmount(false), feeBps, grossProtocolFee);
    }

    /// @notice The smallest exact-output request of this path still raises a protocol fee: the output target
    ///         is rounded up for the fee, so one wei out reserves one more wei for the protocol. A gross
    ///         protocol fee of zero cannot arise here: the pool fee never drops below its base rate, the
    ///         protocol share of that rate is non-zero, and the target is therefore always above the request.
    function test_Path2SmallestRequestRaisesOneWeiOfProtocolFeeAndSettles() public {
        _configureFeeLeg(false);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        SwapParams memory params = _params(false, 1);
        uint256 feeBps = _quote(params).feeBps;
        assertGt(
            OrdinarySwapMath.deriveFeeSplit(feeBps).protocolFeeBps,
            0,
            "precondition: the pool fee carries a protocol share"
        );
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        assertEq(grossProtocolFee, 1, "precondition: one wei out raises one wei of protocol fee");

        Outcome memory outcome = _swapAndMeasure(params, "");

        _assertSingleWordPath(outcome, "path 2 / smallest request");
        assertEq(outcome.referredCalls, 2, "the swap is reported once");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.currency, address(token1), "reported in the fee currency");
        assertEq(reported.protocolFee, 1, "the Registry is given the one wei");
        assertEq(reported.rebate, 0, "no rebate on one wei");
        assertEq(reported.discount, 0, "no discount on one wei");
        assertEq(outcome.traderOutputReceived, 1, "requested output delivered");
        assertEq(outcome.grossOutput, 2, "pool output: the request plus the wei reserved for the protocol");
        assertEq(outcome.treasuryDelta, 1, "the wei reaches the treasury");
        assertEq(outcome.custodyAfter, 0, "no custody");
        assertEq(outcome.protocolFeeCollected, 1, "event reports the wei");
        assertEq(outcome.protocolFeeCollectedCount, 1, "ProtocolFeeCollected logged once");
        assertEq(outcome.hookInputBalanceDelta, outcome.lpFeeCollected, "hook holds the LP fee");
        assertEq(outcome.traderInputPaid, outcome.coreInput + outcome.lpFeeCollected, "input = core input + LP fee");
    }

    /// @notice The first swap of a principal takes the discount on every path: `onFirstSwap` binds in
    ///         beforeSwap, the same settlement calls `onReferredSwap`, and the trader's amounts follow the
    ///         landing rule of the path.
    function test_FirstSwapWithValidHintTakesTheDiscountOnEveryPath() public {
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _configureFeeLeg(feeOnInput);
            registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
            uint256 expectedRebate = _expectedRebate(quote.estimatedProtocolFeeAmount);
            uint256 expectedDiscount = _expectedDiscount(quote.estimatedProtocolFeeAmount);
            assertGt(expectedDiscount, 0, "the Registry answers a discount");

            Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

            _assertSingleWordPath(outcome, "first swap with a discount");
            assertEq(outcome.firstSwapCalls, 1, "onFirstSwap called once");
            assertEq(outcome.referredCalls, 1, "onReferredSwap called once in the same settlement");
            ReferralRegistryMock.FirstSwapCall memory firstSwap = registry.firstSwapCall(0);
            ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
            assertEq(firstSwap.referrer, REFERRER, "bound on the first swap");
            assertEq(reported.sequence, firstSwap.sequence + 1, "onFirstSwap precedes onReferredSwap");
            assertEq(reported.protocolFee, quote.estimatedProtocolFeeAmount, "Registry is given the quoted gross fee");
            assertEq(reported.rebate, expectedRebate, "Registry rebate");
            assertEq(reported.discount, expectedDiscount, "Registry discount");
            assertEq(
                outcome.treasuryDelta,
                quote.estimatedProtocolFeeAmount - expectedRebate - expectedDiscount,
                "treasury = P - rebate - discount"
            );
            assertEq(outcome.custodyAfter, expectedRebate, "custody holds the rebate only");
            (address referrer,, bool resolved) = hook.referralCacheOf(address(this));
            assertEq(referrer, REFERRER, "cache bound by the first swap");
            assertTrue(resolved, "cache resolved by the first swap");

            if (exactIn && feeOnInput) {
                // Path 1: the discount stays in the core input; the gross input is unchanged.
                assertEq(outcome.traderInputPaid, _pathAmount(true), "path 1: gross input unchanged");
                assertEq(
                    outcome.coreInput,
                    FullMath.mulDiv(
                        _pathAmount(true),
                        FeeMath.BPS_BASE - OrdinarySwapMath.deriveFeeSplit(quote.feeBps).totalFeeBps,
                        FeeMath.BPS_BASE
                    ) + expectedDiscount,
                    "path 1: core input = undiscounted target + discount"
                );
            } else if (!exactIn && !feeOnInput) {
                _assertPath2Landing(outcome, _pathAmount(false), quote.feeBps, expectedDiscount);
            } else if (exactIn) {
                // Path 3: the core swap is the quoted one; the discount is added to the output.
                assertEq(outcome.traderInputPaid, _pathAmount(true), "path 3: input unchanged");
                assertEq(
                    outcome.traderOutputReceived,
                    quote.estimatedUserOutputAmount + expectedDiscount,
                    "path 3: quoted output + discount"
                );
            } else {
                // Path 4: the core swap is the quoted one; the discount is taken off the input.
                assertEq(
                    outcome.traderInputPaid,
                    quote.estimatedUserInputAmount - expectedDiscount,
                    "path 4: quoted input - discount"
                );
                assertEq(outcome.traderOutputReceived, _pathAmount(false), "path 4: requested output delivered");
            }

            vm.revertToState(snapshot);
        }
    }

    /// @notice The discount window has closed while the rebate window is still open: the Registry answers a
    ///         rebate and no discount, and every path settles exactly like the no-referral run apart from the
    ///         rebate.
    function test_ExpiredDiscountWithAnOpenRebateWindowSettlesLikeTheNoReferralRun() public {
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _configureFeeLeg(feeOnInput);
            _bindViaFirstSwap();
            // 365 days after the first trade: out of the discount window, inside the 730-day rebate window.
            vm.warp(block.timestamp + 365 days);
            registry.setSplitBps(REBATE_BPS, 0);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            _assertSameFeeForBothPrincipals(params);
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            uint256 expectedRebate = _expectedRebate(grossProtocolFee);
            assertGt(expectedRebate, 0, "the rebate window is still open");

            uint256 run = vm.snapshotState();
            Outcome memory unbound = _swapAndMeasureAs(address(unboundTrader), params, "");
            vm.revertToState(run);
            Outcome memory referred = _swapAndMeasure(params, "");

            _assertSingleWordPath(unbound, "expired discount / no referral");
            _assertSingleWordPath(referred, "expired discount / referred");
            ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
            assertEq(reported.rebate, expectedRebate, "Registry rebate");
            assertEq(reported.discount, 0, "no discount outside its window");
            // Trader amounts, core swap, and LP fee are those of the no-referral run.
            assertEq(referred.traderInputPaid, unbound.traderInputPaid, "trader input identical");
            assertEq(referred.traderOutputReceived, unbound.traderOutputReceived, "trader output identical");
            assertEq(referred.coreInput, unbound.coreInput, "core input identical");
            assertEq(referred.grossOutput, unbound.grossOutput, "pool output identical");
            assertEq(referred.postSqrtPriceX96, unbound.postSqrtPriceX96, "pool ends at the same price");
            assertEq(referred.lpFeeCollected, unbound.lpFeeCollected, "LP fee identical");
            assertEq(referred.lpFeePerShare, unbound.lpFeePerShare, "LP fee growth identical");
            // Only the treasury share differs: it is short by the rebate.
            assertEq(unbound.treasuryDelta, grossProtocolFee, "no referral: whole P to the treasury");
            assertEq(referred.treasuryDelta, grossProtocolFee - expectedRebate, "treasury = P - rebate");
            assertEq(referred.custodyAfter, expectedRebate, "rebate taken into custody");

            vm.revertToState(snapshot);
        }
    }

    /// @notice Path 2 at the int128 boundary: representability is decided on the input the same request pays
    ///         without a discount, by the settlement gate of afterSwap. The largest request inside the limit
    ///         settles with and without a discount, each at its own input; one wei more is refused both ways,
    ///         although its discounted input would fit. The read-only quote refuses that request as well.
    function test_Path2Int128BoundaryIsDecidedOnTheUndiscountedInput() public {
        PoolKey memory wideKey = _addWidePool();
        PoolId widePoolId = wideKey.toId();
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolStateOf(widePoolId);
        uint256 largestDelta = uint256(uint128(type(int128).max));

        // Smallest request whose undiscounted input crosses the limit, and the largest one below it. The fee
        // is quoted per request, because the dynamic fee grows with the price move.
        uint256 fitting = 1;
        // The search runs up to a request for 95% of what the pool holds of currency1, an input far above the
        // limit whether the hook can quote that request or not.
        uint256 outputCapacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, true, TickMath.MIN_SQRT_PRICE + 1)
        .outputCapacity;
        uint256 tooLarge = outputCapacity * 95 / 100;
        assertTrue(_undiscountedInputOf(widePoolId, liquidity, preSqrtPriceX96, tooLarge) > largestDelta, "upper bound");
        while (tooLarge - fitting > 1) {
            uint256 mid = (fitting + tooLarge) / 2;
            if (_undiscountedInputOf(widePoolId, liquidity, preSqrtPriceX96, mid) > largestDelta) {
                tooLarge = mid;
            } else {
                fitting = mid;
            }
        }

        // The fee of the largest fitting request; the hook cannot quote the request one wei above it, so
        // that one is priced at the same fee.
        OrdinarySwapMath.FeeSplit memory feeSplit =
            OrdinarySwapMath.deriveFeeSplit(this.quoteWidePoolFeeBps(widePoolId, _params(false, fitting)));
        uint256 fittingCoreInput =
            _coreInputForExactOut(liquidity, preSqrtPriceX96, true, _path2Target(fitting, feeSplit));
        uint256 fittingLpFee = _inputLpFee(fittingCoreInput, feeSplit.lpFeeBps);
        assertEq(
            fittingCoreInput + fittingLpFee,
            _undiscountedInputOf(widePoolId, liquidity, preSqrtPriceX96, fitting),
            "input of the largest fitting request, by one computation"
        );
        assertLe(fittingCoreInput + fittingLpFee, largestDelta, "the largest fitting request is within the limit");
        assertGt(
            _undiscountedInputOf(widePoolId, liquidity, preSqrtPriceX96, tooLarge),
            largestDelta,
            "the request one wei more is above the limit"
        );

        _assertLargestFittingRequestSettlesBothWays(
            wideKey, liquidity, preSqrtPriceX96, fitting, fittingCoreInput, fittingLpFee
        );
        _assertRequestOneWeiMoreIsRefusedBothWays(wideKey, liquidity, preSqrtPriceX96, tooLarge, feeSplit);
    }

    /// @notice Exact-out / fee-on-input at the int128 boundary: representability is decided on the input the
    ///         same request pays without a discount, by the settlement gate of afterSwap. The largest request
    ///         inside the limit settles with and without a discount, each at its own input; one wei more is
    ///         refused both ways, although its discounted input would fit. The read-only quote refuses it too.
    function test_Path4Int128BoundaryIsDecidedOnTheUndiscountedInput() public {
        PoolKey memory wideKey = _addWidePool();
        // Charge the protocol fee on the input leg of the zero-for-one swap: the core swap is then the
        // requested output itself and the discount lands on the trader's input only.
        hook.setProtocolFeeCurrency(wideKey.currency0, true);
        hook.setProtocolFeeCurrency(wideKey.currency1, false);
        // A flat 9999 bps fee fixes the split at 3499 / 6500 bps and makes the pre-discount input 10000 times
        // the core input, so the int128 limit falls inside the pool's output range.
        _setFlatLaunchFee(9_999);
        // The Lens previews the configured split from the Registry read-only surface.
        registry.setRegistrySurfacesMirrored(true);
        PoolId widePoolId = wideKey.toId();
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolStateOf(widePoolId);
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(9_999);
        assertEq(feeSplit.lpFeeBps, 6_500, "LP share of the fee");
        assertEq(feeSplit.protocolFeeBps, 3_499, "protocol share of the fee");

        uint256 fitting = _searchPath4Int128Boundary(liquidity, preSqrtPriceX96, feeSplit);
        uint256 tooLarge = fitting + 1;
        uint256 fittingCoreInput = _coreInputForExactOut(liquidity, preSqrtPriceX96, true, fitting);
        assertEq(
            _undiscountedPath4Input(liquidity, preSqrtPriceX96, fitting, feeSplit),
            fittingCoreInput * 10_000,
            "the pre-discount input is 10000 times the core input"
        );

        _assertPath4LargestFittingSettlesBothWays(wideKey, liquidity, preSqrtPriceX96, fitting, feeSplit);
        _assertPath4RequestOneWeiMoreIsRefusedBothWays(wideKey, liquidity, preSqrtPriceX96, tooLarge, feeSplit);
    }

    /// @dev A second pool at a price of 1e-8 with liquidity of 1e34, most of what a tick of this range can
    ///      hold: buying about two thirds of its currency1 for currency0 costs an input around the int128
    ///      limit, while the output stays far inside it. The protocol fee is charged on the output leg only.
    function _addWidePool() internal returns (PoolKey memory wideKey) {
        widePair0 = new MockERC20("WideA", "WIA", 18);
        widePair1 = new MockERC20("WideB", "WIB", 18);
        wideKey = _poolKey(address(widePair0), address(widePair1));
        widePair0.mint(address(this), 1e39);
        widePair1.mint(address(this), 1e39);
        // The hook takes the LP fee on the input leg before the trader has paid, so the PoolManager has to
        // hold it, like on the input-fee path.
        widePair0.mint(address(manager), 1e39);
        widePair0.approve(address(hook), type(uint256).max);
        widePair1.approve(address(hook), type(uint256).max);
        widePair0.approve(address(integrator), type(uint256).max);
        widePair1.approve(address(integrator), type(uint256).max);
        hook.setProtocolFeeCurrency(wideKey.currency0, false);
        hook.setProtocolFeeCurrency(wideKey.currency1, true);
        _setFlatLaunchFee(3_000);
        uint160 widePrice = uint160(uint256(1 << 96) / 10_000);
        hook.authorizePoolInitialization(wideKey, widePrice, false);
        manager.initialize(wideKey, widePrice);
        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: wideKey.currency0,
                currency1: wideKey.currency1,
                amount0Desired: 1e38,
                amount1Desired: 1e30,
                to: address(this)
            })
        );
        _bindViaFirstSwap();
    }

    /// @dev The largest request inside the int128 limit of the wide pool settles without a discount at the
    ///      undiscounted input, and with the whole protocol fee discounted at its reduced core input plus the
    ///      undiscounted LP fee.
    function _assertLargestFittingRequestSettlesBothWays(
        PoolKey memory wideKey,
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 fitting,
        uint256 fittingCoreInput,
        uint256 fittingLpFee
    ) internal {
        SwapParams memory params = _params(false, fitting);
        uint256 snapshot = vm.snapshotState();
        uint256 traderPair0 = widePair0.balanceOf(address(this));

        registry.setSplitBps(0, 0);
        _swapOn(wideKey, params, "");
        assertEq(
            traderPair0 - widePair0.balanceOf(address(this)),
            fittingCoreInput + fittingLpFee,
            "without a discount: core input + LP fee, both undiscounted"
        );

        vm.revertToState(snapshot);
        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        _swapOn(wideKey, params, "");
        // With the whole protocol fee discounted the pool is asked for the request itself.
        uint256 discountedCoreInput = _coreInputForExactOut(liquidity, preSqrtPriceX96, true, fitting);
        assertLt(discountedCoreInput, fittingCoreInput, "the discounted swap moves less input");
        assertEq(
            traderPair0 - widePair0.balanceOf(address(this)),
            discountedCoreInput + fittingLpFee,
            "with a discount: reduced core input + undiscounted LP fee"
        );
        vm.revertToState(snapshot);
    }

    /// @dev The request one wei above the limit of the wide pool is refused by the settlement gate of
    ///      afterSwap, which checks the undiscounted input: with and without a discount alike, although the
    ///      discounted input would fit. Nothing of either attempt survives.
    function _assertRequestOneWeiMoreIsRefusedBothWays(
        PoolKey memory wideKey,
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 tooLarge,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal {
        PoolId widePoolId = wideKey.toId();
        uint256 largestDelta = uint256(uint128(type(int128).max));
        uint256 tooLargeCoreInput =
            _coreInputForExactOut(liquidity, preSqrtPriceX96, true, _path2Target(tooLarge, feeSplit));
        uint256 tooLargeLpFee = _inputLpFee(tooLargeCoreInput, feeSplit.lpFeeBps);
        assertGt(
            tooLargeCoreInput + tooLargeLpFee,
            largestDelta,
            "the undiscounted input of the request one wei more is above the limit"
        );
        uint256 discountedCoreInput = _coreInputForExactOut(liquidity, preSqrtPriceX96, true, tooLarge);
        assertLe(
            discountedCoreInput + tooLargeLpFee,
            largestDelta,
            "precondition: the discounted input of that request fits int128"
        );

        SwapParams memory params = _params(false, tooLarge);
        registry.setSplitBps(0, 0);
        (bytes memory plainReason, bytes4 plainCallback) = _captureSwapRevertOn(wideKey, params, "");
        assertEq(
            plainReason,
            abi.encodeWithSelector(OrdinarySwapMath.AmountNotRepresentable.selector),
            "without a discount: input above the limit"
        );
        assertEq(plainCallback, IHooks.afterSwap.selector, "raised in afterSwap");

        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        (bytes memory discountedReason, bytes4 discountedCallback) = _captureSwapRevertOn(wideKey, params, "");
        assertEq(
            discountedReason,
            abi.encodeWithSelector(OrdinarySwapMath.AmountNotRepresentable.selector),
            "with a discount: the undiscounted input is gated"
        );
        assertEq(discountedCallback, IHooks.afterSwap.selector, "raised in afterSwap");

        (uint160 priceAfter,,,) = manager.getSlot0(widePoolId);
        assertEq(uint256(priceAfter), uint256(preSqrtPriceX96), "second pool state rolled back");
        assertEq(widePair1.balanceOf(treasury), 0, "nothing reached the treasury");
        assertEq(hook.rebateCustodyOf(wideKey.currency0), 0, "no currency0 custody on the second pool");
        assertEq(hook.rebateCustodyOf(wideKey.currency1), 0, "no currency1 custody on the second pool");
        assertEq(registry.referredSwapCallCount(), 1, "Registry accounting of the failed swaps rolled back");
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "no session left open");
    }

    /// @dev Largest requested net output whose pre-discount input fits int128, by binary search. The fee is a
    ///      flat 9999 bps on this pool, so every request is priced at the same split.
    function _searchPath4Int128Boundary(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal view returns (uint256 fitting) {
        uint256 largestDelta = uint256(uint128(type(int128).max));
        fitting = 1;
        // The search runs up to a request for 95% of what the pool holds of currency1, an input far above the
        // limit whether the hook can quote that request or not.
        uint256 outputCapacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, true, TickMath.MIN_SQRT_PRICE + 1)
        .outputCapacity;
        uint256 tooLarge = outputCapacity * 95 / 100;
        assertGt(_undiscountedPath4Input(liquidity, preSqrtPriceX96, tooLarge, feeSplit), largestDelta, "upper bound");
        while (tooLarge - fitting > 1) {
            uint256 mid = (fitting + tooLarge) / 2;
            if (_undiscountedPath4Input(liquidity, preSqrtPriceX96, mid, feeSplit) > largestDelta) {
                tooLarge = mid;
            } else {
                fitting = mid;
            }
        }
        assertLe(
            _undiscountedPath4Input(liquidity, preSqrtPriceX96, fitting, feeSplit),
            largestDelta,
            "the largest fitting request is within the limit"
        );
        assertGt(
            _undiscountedPath4Input(liquidity, preSqrtPriceX96, fitting + 1, feeSplit),
            largestDelta,
            "the request one wei more is above the limit"
        );
    }

    /// @dev The largest fitting request settles without a discount at the undiscounted input and with a
    ///      discount at that input less the discount. The quotes match the settlements, the core swap is the
    ///      same, and the price path stays inside one tick-bitmap word short of the limit.
    function _assertPath4LargestFittingSettlesBothWays(
        PoolKey memory wideKey,
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 fitting,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal {
        uint256 undiscountedInput = _undiscountedPath4Input(liquidity, preSqrtPriceX96, fitting, feeSplit);
        uint256 grossProtocolFee =
            _path4GrossProtocolFee(_coreInputForExactOut(liquidity, preSqrtPriceX96, true, fitting), feeSplit);
        uint256 expectedDiscount = FullMath.mulDiv(grossProtocolFee, 1_000, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        assertGt(expectedDiscount, 0, "discount is non-trivial");
        assertLt(expectedDiscount, grossProtocolFee, "discount is below the gross protocol fee");

        _assertPath4SettlesWithoutDiscount(wideKey, fitting, undiscountedInput, grossProtocolFee);
        _assertPath4SettlesWithDiscount(
            wideKey, undiscountedInput - expectedDiscount, fitting, grossProtocolFee, expectedDiscount
        );
    }

    /// @dev The largest fitting request without a discount: the trader pays the undiscounted input and the
    ///      quote reports no discount.
    function _assertPath4SettlesWithoutDiscount(
        PoolKey memory wideKey,
        uint256 fitting,
        uint256 undiscountedInput,
        uint256 grossProtocolFee
    ) internal {
        SwapParams memory params = _params(false, fitting);
        uint256 snapshot = vm.snapshotState();
        registry.setSplitBps(0, 0);
        _assertPath4Quote(wideKey, params, undiscountedInput, fitting, grossProtocolFee, 0);
        _assertPath4Swap(wideKey, params, undiscountedInput, fitting);
        vm.revertToState(snapshot);
    }

    /// @dev The largest fitting request with the discount: the trader pays the undiscounted input less the
    ///      discount, the quotes match, and the Registry was asked once with the gross protocol fee.
    function _assertPath4SettlesWithDiscount(
        PoolKey memory wideKey,
        uint256 discountedInput,
        uint256 fitting,
        uint256 grossProtocolFee,
        uint256 expectedDiscount
    ) internal {
        SwapParams memory params = _params(false, fitting);
        uint256 snapshot = vm.snapshotState();
        registry.setSplitBps(500, 1_000);
        _assertPath4Quote(
            wideKey, params, discountedInput, fitting, grossProtocolFee - expectedDiscount, expectedDiscount
        );
        _assertPath4HintedQuote(wideKey, params, discountedInput, expectedDiscount);
        uint256 referredCallsBefore = registry.referredSwapCallCount();
        _assertPath4Swap(wideKey, params, discountedInput, fitting);
        assertEq(registry.referredSwapCallCount(), referredCallsBefore + 1, "one settlement report");
        _assertPath4Reported(wideKey, grossProtocolFee, expectedDiscount);
        vm.revertToState(snapshot);
    }

    /// @dev The Lens quote matches the expected settlement of the fitting request.
    function _assertPath4Quote(
        PoolKey memory wideKey,
        SwapParams memory params,
        uint256 expectedInput,
        uint256 expectedOutput,
        uint256 expectedProtocolFee,
        uint256 expectedDiscount
    ) internal view {
        IMemeverseUniswapHook.SwapQuote memory quote = lens.quoteSwap(hook, wideKey, params, address(this));
        assertEq(quote.feeBps, 9_999, "quoted total fee");
        assertEq(quote.estimatedUserInputAmount, expectedInput, "quoted input");
        assertEq(quote.estimatedUserOutputAmount, expectedOutput, "quoted output");
        assertEq(quote.estimatedProtocolFeeAmount, expectedProtocolFee, "quoted trader-borne protocol fee");
        assertEq(quote.referralDiscountAmount, expectedDiscount, "quoted discount");
    }

    /// @dev The same quote with the bound referrer as a hint matches the discounted settlement.
    function _assertPath4HintedQuote(
        PoolKey memory wideKey,
        SwapParams memory params,
        uint256 expectedInput,
        uint256 expectedDiscount
    ) internal view {
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(hook, wideKey, params, address(this), REFERRER);
        assertEq(quote.estimatedUserInputAmount, expectedInput, "bound referrer hint quotes the same input");
        assertEq(quote.referralDiscountAmount, expectedDiscount, "bound referrer hint quotes the same discount");
    }

    /// @dev One settled fitting swap spends the expected input, delivers the requested output, and keeps the
    ///      price path inside one tick-bitmap word short of the price limit.
    function _assertPath4Swap(
        PoolKey memory wideKey,
        SwapParams memory params,
        uint256 expectedInputPaid,
        uint256 expectedOutput
    ) internal {
        PoolId widePoolId = wideKey.toId();
        (uint160 preSqrtPriceX96, int24 preTick,,) = manager.getSlot0(widePoolId);
        uint256 inputBefore = _balanceOfCurrency(wideKey.currency0, address(this));
        uint256 outputBefore = _balanceOfCurrency(wideKey.currency1, address(this));
        _swapOn(wideKey, params, "");
        assertEq(
            inputBefore - _balanceOfCurrency(wideKey.currency0, address(this)),
            expectedInputPaid,
            "trader paid the expected input"
        );
        assertEq(
            _balanceOfCurrency(wideKey.currency1, address(this)) - outputBefore,
            expectedOutput,
            "requested output delivered"
        );
        _assertPath4PricePath(widePoolId, preSqrtPriceX96, preTick);
    }

    /// @dev The Registry reported the fitting swap in the input fee currency with the expected split.
    function _assertPath4Reported(PoolKey memory wideKey, uint256 grossProtocolFee, uint256 expectedDiscount)
        internal
        view
    {
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.currency, Currency.unwrap(wideKey.currency0), "reported in the input fee currency");
        assertEq(reported.protocolFee, grossProtocolFee, "reported gross protocol fee");
        assertEq(
            reported.rebate, FullMath.mulDiv(grossProtocolFee, 500, FeeMath.PROTOCOL_FEE_SHARE_BPS), "reported rebate"
        );
        assertEq(reported.discount, expectedDiscount, "reported discount");
    }

    /// @dev The request one wei above the limit is refused by the settlement gate of afterSwap, which checks
    ///      the undiscounted input: with and without a discount alike, although the discounted input would
    ///      fit. The read-only quote refuses it the same way in both the discounted and undiscounted split
    ///      states, and nothing of either attempt survives.
    function _assertPath4RequestOneWeiMoreIsRefusedBothWays(
        PoolKey memory wideKey,
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 tooLarge,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal {
        _assertPath4OneWeiMorePrecondition(liquidity, preSqrtPriceX96, tooLarge, feeSplit);
        PoolId widePoolId = wideKey.toId();
        SwapParams memory params = _params(false, tooLarge);
        Path4RollbackState memory before = Path4RollbackState({
            priceX96: preSqrtPriceX96,
            traderInput: _balanceOfCurrency(wideKey.currency0, address(this)),
            traderOutput: _balanceOfCurrency(wideKey.currency1, address(this)),
            treasuryInput: _balanceOfCurrency(wideKey.currency0, treasury),
            custody0: hook.rebateCustodyOf(wideKey.currency0),
            custody1: hook.rebateCustodyOf(wideKey.currency1),
            referredCalls: registry.referredSwapCallCount()
        });
        uint256 snapshot = vm.snapshotState();

        _assertPath4SwapRefused(wideKey, params, 500, 1_000, "with a discount");
        _assertPath4QuotesRefused(wideKey, params);
        _assertPath4SwapRefused(wideKey, params, 0, 0, "without a discount");
        _assertPath4QuotesRefused(wideKey, params);

        (uint160 priceAfter,,,) = manager.getSlot0(widePoolId);
        assertEq(uint256(priceAfter), uint256(before.priceX96), "wide pool state rolled back");
        assertEq(_balanceOfCurrency(wideKey.currency0, address(this)), before.traderInput, "trader input rolled back");
        assertEq(_balanceOfCurrency(wideKey.currency1, address(this)), before.traderOutput, "trader output rolled back");
        assertEq(_balanceOfCurrency(wideKey.currency0, treasury), before.treasuryInput, "nothing reached the treasury");
        assertEq(hook.rebateCustodyOf(wideKey.currency0), before.custody0, "no currency0 custody");
        assertEq(hook.rebateCustodyOf(wideKey.currency1), before.custody1, "no currency1 custody");
        assertEq(
            registry.referredSwapCallCount(),
            before.referredCalls,
            "Registry accounting of the failed swaps rolled back"
        );
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "no session left open");
        vm.revertToState(snapshot);
    }

    /// @dev Precondition of the request one wei above the limit: its undiscounted input is above int128 while
    ///      the discounted input of the configured split still fits.
    function _assertPath4OneWeiMorePrecondition(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 tooLarge,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal view {
        uint256 largestDelta = uint256(uint128(type(int128).max));
        uint256 tooLargeUndiscountedInput = _undiscountedPath4Input(liquidity, preSqrtPriceX96, tooLarge, feeSplit);
        assertGt(
            tooLargeUndiscountedInput,
            largestDelta,
            "the undiscounted input of the request one wei more is above the limit"
        );
        uint256 tooLargeDiscount = FullMath.mulDiv(
            _path4GrossProtocolFee(_coreInputForExactOut(liquidity, preSqrtPriceX96, true, tooLarge), feeSplit),
            1_000,
            FeeMath.PROTOCOL_FEE_SHARE_BPS
        );
        assertLe(
            tooLargeUndiscountedInput - tooLargeDiscount,
            largestDelta,
            "precondition: the discounted input of that request fits int128"
        );
    }

    /// @dev One failed swap attempt is raised by the settlement gate of afterSwap with `AmountNotRepresentable`.
    function _assertPath4SwapRefused(
        PoolKey memory wideKey,
        SwapParams memory params,
        uint256 rebateBps,
        uint256 discountBps,
        string memory context
    ) internal {
        registry.setSplitBps(rebateBps, discountBps);
        (bytes memory reason, bytes4 callback) = _captureSwapRevertOn(wideKey, params, "");
        assertEq(
            reason,
            abi.encodeWithSelector(OrdinarySwapMath.AmountNotRepresentable.selector),
            string(abi.encodePacked(context, ": the undiscounted input is gated"))
        );
        assertEq(callback, IHooks.afterSwap.selector, "raised in afterSwap");
    }

    /// @dev The read-only Lens quote refuses the request the same way the swap does.
    function _assertPath4QuotesRefused(PoolKey memory wideKey, SwapParams memory params) internal {
        vm.expectRevert(OrdinarySwapMath.AmountNotRepresentable.selector);
        lens.quoteSwap(hook, wideKey, params, address(this));
        vm.expectRevert(OrdinarySwapMath.AmountNotRepresentable.selector);
        lens.quoteSwapWithReferrer(hook, wideKey, params, address(this), REFERRER);
    }

    /// @dev The swap's price path stayed inside one tick-bitmap word and short of the trader's price limit.
    function _assertPath4PricePath(PoolId widePoolId, uint160 preSqrtPriceX96, int24 preTick) internal view {
        (uint160 postSqrtPriceX96, int24 postTick,,) = manager.getSlot0(widePoolId);
        assertLt(uint256(postSqrtPriceX96), uint256(preSqrtPriceX96), "price moved down");
        assertGt(uint256(postSqrtPriceX96), uint256(TickMath.MIN_SQRT_PRICE + 1), "price limit was not filled");
        _assertSingleWordPathTicks(preTick, postTick, "path 4");
    }

    /// @dev Pre-discount user input of an exact-output request with the fee on the input: the curve input for
    ///      the requested net output plus the total input fee.
    function _undiscountedPath4Input(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 requestedNetOutput,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal view returns (uint256) {
        uint256 coreInput = _coreInputForExactOut(liquidity, preSqrtPriceX96, true, requestedNetOutput);
        return coreInput + _inputLpFee(coreInput, feeSplit.totalFeeBps);
    }

    /// @dev Gross protocol fee of an exact-output request with the fee on the input, split off the total
    ///      input fee the way the settlement math splits it.
    function _path4GrossProtocolFee(uint256 coreInput, OrdinarySwapMath.FeeSplit memory feeSplit)
        internal
        pure
        returns (uint256)
    {
        uint256 totalInputFee = _inputLpFee(coreInput, feeSplit.totalFeeBps);
        return FullMath.mulDiv(totalInputFee, feeSplit.protocolFeeBps, feeSplit.totalFeeBps);
    }

    /// @dev Balance of one pool currency held by `account`.
    function _balanceOfCurrency(Currency currency, address account) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(currency)).balanceOf(account);
    }

    /// @notice Gas of an exact-output / fee-on-output swap in four shapes: no referral economics, a rebate
    ///         only, a rebate plus a discount, and a swap carrying a valid address with no economics. The
    ///         last one is the address-carrying twin of the first, so the two isolate what carrying the
    ///         address costs. `gasleft()` brackets the public swap of this contract, every shape runs from one
    ///         pool state, and the numbers are reported rather than asserted against a threshold.
    /// @dev Two rounds are run. The second one starts with every account and storage slot the swaps touch
    ///      already warm. The rebate-only swap does the same treasury transfer and custody take as the
    ///      discounted one, so its difference to the discounted swap is what the discount itself costs.
    function test_Gas_DiscountedExactOutFeeOnOutputAgainstTheSameSwapWithoutADiscount() public {
        _configureFeeLeg(false);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();

        // [round][shape]: 0 = no referral, 1 = rebate only, 2 = rebate and discount, 3 = valid address, no split.
        uint256[4][2] memory gasUsed;
        uint256 snapshot = vm.snapshotState();
        for (uint256 round; round < 2; round++) {
            for (uint256 shape; shape < 4; shape++) {
                vm.revertToState(snapshot);
                registry.setSplitBps(shape == 0 || shape == 3 ? 0 : REBATE_BPS, shape == 2 ? DISCOUNT_BPS : 0);
                bytes memory hookData = shape == 3 ? abi.encodePacked(uint8(1), OTHER_REFERRER) : bytes("");
                uint256 gasBefore = gasleft();
                _swap(_params(false, _pathAmount(false)), hookData);
                gasUsed[round][shape] = gasBefore - gasleft();
            }
        }

        emit log_named_uint("GAS exact-out / fee on output, no referral (warm run)", gasUsed[1][0]);
        emit log_named_uint("GAS exact-out / fee on output, rebate only (warm run)", gasUsed[1][1]);
        emit log_named_uint("GAS exact-out / fee on output, rebate and discount (warm run)", gasUsed[1][2]);
        emit log_named_uint("GAS exact-out / fee on output, valid address no split (warm run)", gasUsed[1][3]);
        emit log_named_uint("GAS first run, no referral", gasUsed[0][0]);
        emit log_named_uint("GAS first run, rebate only", gasUsed[0][1]);
        emit log_named_uint("GAS first run, rebate and discount", gasUsed[0][2]);
        emit log_named_uint("GAS first run, valid address no split", gasUsed[0][3]);
        emit log_named_int(
            "GAS discounted minus rebate only (warm runs)", int256(gasUsed[1][2]) - int256(gasUsed[1][1])
        );
        emit log_named_int(
            "GAS discounted minus no referral (warm runs)", int256(gasUsed[1][2]) - int256(gasUsed[1][0])
        );
        emit log_named_int(
            "GAS carrying an address minus no address, same split (warm runs)",
            int256(gasUsed[1][3]) - int256(gasUsed[1][0])
        );
        assertGt(gasUsed[1][0], 0, "the swap without referral economics costs gas");
        assertGt(gasUsed[1][1], 0, "the swap with a rebate only costs gas");
        assertGt(gasUsed[1][2], 0, "the discounted swap costs gas");
        assertGt(gasUsed[1][3], 0, "the address-carrying swap costs gas");
    }

    /// @notice A discount equal to the whole protocol fee is accepted on every path: the trader keeps all of
    ///         P, the hook collects nothing for the protocol fee, and no zero-amount transfer happens.
    function test_DiscountEqualToWholeProtocolFeeLeavesNothingToCollect() public {
        // Every iteration starts from the unbound state: the helper binds the principal itself.
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _bindViaFirstSwap();
            _configureFeeLeg(feeOnInput);
            registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
            SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
            uint256 grossProtocolFee = _quoteProtocolFee(params);
            assertGt(grossProtocolFee, 0, "path raises a protocol fee");

            Outcome memory outcome = _swapAndMeasure(params, "");

            assertEq(registry.lastReferredSwapCall().discount, grossProtocolFee, "discount equals P");
            assertEq(outcome.treasuryDelta, 0, "treasury receives nothing");
            assertEq(outcome.custodyAfter, 0, "no custody");
            assertEq(outcome.protocolFeeCollected, 0, "event reports a zero receipt");
            assertEq(outcome.protocolFeeCollectedCount, 1, "ProtocolFeeCollected still logged");
            // The hook's fee-currency take is the LP fee alone (input-currency paths), or nothing.
            uint256 expectedHookTake = feeOnInput ? outcome.lpFeeCollected : 0;
            assertEq(outcome.hookFeeBalanceDelta, expectedHookTake, "nothing of P is collected");

            vm.revertToState(snapshot);
        }
    }

    /// @notice Path 1 capacity boundary: the capacity check sees the discounted core input target. The largest
    ///         request that executes without a discount reverts with one, and nothing moves.
    function test_RevertWhen_Path1DiscountPushesTheCoreInputPastCapacity() public {
        _configureFeeLeg(true);
        _bindViaFirstSwap();

        // An internal price limit gives a small, exact input capacity.
        uint160 limitX96 = TickMath.getSqrtPriceAtTick(MID_WORD_TICK - 200);
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        uint256 capacity = OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, true, limitX96).inputCapacity;

        uint256 amount = _largestExecutableExactIn(limitX96, capacity);
        (uint256 grossProtocolFee, uint256 undiscountedCoreInput) = this.path1PlanExecutable(amount, limitX96);
        uint256 discount = _expectedDiscount(grossProtocolFee);
        assertGt(discount, 0, "discount is non-trivial");
        assertLe(undiscountedCoreInput, capacity, "undiscounted target within the capacity");
        assertGt(undiscountedCoreInput + discount, capacity, "discounted target beyond the capacity");
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -int256(amount), sqrtPriceLimitX96: limitX96});

        uint256 snapshot = vm.snapshotState();

        // Without a discount the request executes.
        registry.setSplitBps(0, 0);
        Outcome memory plain = _swapAndMeasure(params, "");
        assertEq(plain.coreInput, undiscountedCoreInput, "core input is the undiscounted target");

        vm.revertToState(snapshot);

        // With the discount the same request is rejected by the capacity check.
        registry.setSplitBps(0, DISCOUNT_BPS);
        uint256 treasuryBefore = token0.balanceOf(treasury);
        uint256 traderBefore = token0.balanceOf(address(this));
        (bytes memory innerReason, bytes4 callbackSelector) = _captureSwapRevert(params, "");
        assertEq(
            bytes4(innerReason),
            OrdinarySwapMath.FinalTargetNotExecutable.selector,
            "capacity check rejects the discounted target"
        );
        assertEq(callbackSelector, IHooks.beforeSwap.selector, "raised in beforeSwap");
        (uint160 priceAfter,,,) = manager.getSlot0(poolId);
        assertEq(uint256(priceAfter), uint256(preSqrtPriceX96), "pool state rolled back");
        assertEq(token0.balanceOf(treasury), treasuryBefore, "treasury token0 rolled back");
        assertEq(token0.balanceOf(address(this)), traderBefore, "trader token0 rolled back");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no custody");
        assertEq(registry.referredSwapCallCount(), 1, "Registry accounting of the failed swap rolled back");
    }

    /// @notice Path 1 at the int128 boundary. A discount can never carry a representable request across it:
    ///         the discounted core input target stays within the trader's gross input (LP fee + protocol fee =
    ///         gross input - undiscounted target, and the discount is at most the protocol fee), and the gross
    ///         input is what the gate bounds first. So the largest representable request executes with a
    ///         discount, and one wei more reverts `AmountNotRepresentable` without leaving state behind.
    function test_Path1Int128BoundaryLargestInputExecutesWithDiscountAndOneWeiMoreReverts() public {
        uint256 largestInput = uint256(uint128(type(int128).max));
        token0.mint(address(this), largestInput + 1);
        // Path 1 takes both input-side fees in beforeSwap, before the payer has settled its input, so the
        // PoolManager must already hold them. The pool's own reserves are tiny next to the fee on this input.
        token0.mint(address(manager), largestInput);
        _configureFeeLeg(true);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(0, DISCOUNT_BPS);

        SwapParams memory params = _params(true, largestInput);
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
        uint256 expectedDiscount = _expectedDiscount(quote.estimatedProtocolFeeAmount);
        assertGt(expectedDiscount, 0, "discount is non-trivial");
        uint256 undiscountedCoreInput =
            OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, true, OrdinarySwapMath.deriveFeeSplit(quote.feeBps)
        )
        .coreInputTarget;
        assertLt(undiscountedCoreInput, largestInput, "the fee leaves room below the boundary");
        assertLe(undiscountedCoreInput + expectedDiscount, largestInput, "discounted target stays representable");

        uint256 snapshot = vm.snapshotState();

        Outcome memory outcome = _swapAndMeasure(params, "");

        assertEq(
            outcome.coreInput, undiscountedCoreInput + expectedDiscount, "core input = undiscounted target + discount"
        );
        assertEq(outcome.traderInputPaid, largestInput, "trader pays the gross input");
        assertEq(
            outcome.treasuryDelta, quote.estimatedProtocolFeeAmount - expectedDiscount, "treasury takes P - discount"
        );
        assertEq(outcome.custodyAfter, 0, "no rebate, so no custody");
        assertEq(outcome.hookFeeBalanceDelta, outcome.lpFeeCollected, "hook takes the LP fee only");

        vm.revertToState(snapshot);

        // One wei more: rejected in beforeSwap before anything moves, with and without a discount.
        SwapParams memory tooLarge = _params(true, largestInput + 1);
        uint256 treasuryBefore = token0.balanceOf(treasury);
        uint256 traderBefore = token0.balanceOf(address(this));
        uint256 hookBefore = token0.balanceOf(address(hook));
        (uint160 priceBefore,,,) = manager.getSlot0(poolId);

        (bytes memory withDiscount, bytes4 callbackWithDiscount) = _captureSwapRevert(tooLarge, "");
        assertEq(bytes4(withDiscount), OrdinarySwapMath.AmountNotRepresentable.selector, "gate with a discount");
        assertEq(callbackWithDiscount, IHooks.beforeSwap.selector, "raised in beforeSwap");

        registry.setSplitBps(0, 0);
        (bytes memory withoutDiscount,) = _captureSwapRevert(tooLarge, "");
        assertEq(bytes4(withoutDiscount), OrdinarySwapMath.AmountNotRepresentable.selector, "gate without a discount");

        (uint160 priceAfter,,,) = manager.getSlot0(poolId);
        assertEq(uint256(priceAfter), uint256(priceBefore), "pool state rolled back");
        assertEq(token0.balanceOf(treasury), treasuryBefore, "treasury rolled back");
        assertEq(token0.balanceOf(address(this)), traderBefore, "trader rolled back");
        assertEq(token0.balanceOf(address(hook)), hookBefore, "hook balance rolled back");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no custody");
        assertEq(registry.referredSwapCallCount(), 1, "Registry accounting of the failed swaps rolled back");
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "no session left open");
    }

    // -----------------------------------------------------------------
    // Paths that share none of the referral economics
    // -----------------------------------------------------------------

    /// @notice Preorder settlement takes no rebate and no discount: it carries no referrer, is never reported,
    ///         and pays the full fixed protocol fee — even for a bound referee while the Registry would answer
    ///         a public swap with a rebate and a discount.
    function test_PreorderSettlementTakesNoRebateAndNoDiscount() public {
        _configureFeeLeg(true);
        // A bound principal: the only way to become one is a first swap carrying a referrer.
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        uint256 firstSwapCallsBefore = registry.firstSwapCallCount();
        uint256 referredSwapCallsBefore = registry.referredSwapCallCount();
        uint256 custody0Before = hook.rebateCustodyOf(key.currency0);
        uint256 custody1Before = hook.rebateCustodyOf(key.currency1);

        // Fixed preorder settlement fee of 100 bps, split 65/35 like every other fee.
        (uint256 lpFeeBps, uint256 protocolFeeBps) = FeeMath.splitFeeBps(100);
        uint256 grossInput = 1 ether;
        uint256 expectedLpFee = FeeMath.feeOnAmount(grossInput, lpFeeBps);
        uint256 expectedProtocolFee = FeeMath.feeOnAmount(grossInput, protocolFeeBps);

        uint256 treasuryBefore = token0.balanceOf(treasury);
        uint256 poolInputBefore = token0.balanceOf(address(manager));
        uint256 payerBefore = token0.balanceOf(address(this));

        vm.recordLogs();
        hook.executePreorderSettlement(
            IMemeverseUniswapHook.PreorderSettlementParams({
                key: key, params: _params(true, grossInput), recipient: address(this)
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            token0.balanceOf(treasury) - treasuryBefore, expectedProtocolFee, "full preorder protocol fee to treasury"
        );
        assertEq(
            token0.balanceOf(address(manager)) - poolInputBefore,
            grossInput - expectedLpFee - expectedProtocolFee,
            "settled input carries no discount"
        );
        assertEq(payerBefore - token0.balanceOf(address(this)), grossInput, "payer funds the gross input");
        (bytes memory protocolFeeData, uint256 protocolFeeCount) = _loggedHookEvent(logs, PROTOCOL_FEE_COLLECTED_TOPIC);
        assertEq(protocolFeeCount, 1, "ProtocolFeeCollected logged once");
        assertEq(abi.decode(protocolFeeData, (uint256)), expectedProtocolFee, "event reports the full fee");
        (bytes memory lpFeeData, uint256 lpFeeCount) = _loggedHookEvent(logs, LP_FEE_COLLECTED_TOPIC);
        assertEq(lpFeeCount, 1, "LPFeeCollected logged once");
        (uint256 lpFeeCollected,) = abi.decode(lpFeeData, (uint256, uint256));
        assertEq(lpFeeCollected, expectedLpFee, "LP fee on the fixed schedule");
        assertEq(registry.firstSwapCallCount(), firstSwapCallsBefore, "settlement never binds");
        assertEq(registry.referredSwapCallCount(), referredSwapCallsBefore, "settlement is never reported");
        assertEq(hook.rebateCustodyOf(key.currency0), custody0Before, "no currency0 custody");
        assertEq(hook.rebateCustodyOf(key.currency1), custody1Before, "no currency1 custody");
    }

    // -----------------------------------------------------------------
    // Conservation guards: the whole swap rolls back
    // -----------------------------------------------------------------

    /// @notice A rebate above the gross protocol fee reverts the swap on every path.
    function test_RebateAboveProtocolFeeRevertsTheWholeSwap() public {
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();
            _assertGuardRevertsWholeSwap(exactIn, feeOnInput, Guard.Amount, FeeMath.PROTOCOL_FEE_SHARE_BPS, 1);
            vm.revertToState(snapshot);
        }
    }

    /// @notice A rebate plus discount above the gross protocol fee reverts the swap on every path, although
    ///         each part alone would fit.
    function test_RevertWhen_RebatePlusDiscountExceedsTheProtocolFee() public {
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();
            _assertGuardRevertsWholeSwap(exactIn, feeOnInput, Guard.Amount, 2_000, 1_501);
            vm.revertToState(snapshot);
        }
    }

    /// @notice A non-zero rebate in a currency that is not registered as a protocol-fee currency reverts the
    ///         swap, together with the Registry accounting.
    /// @dev Only the input side can be unregistered: an unregistered output leg moves the fee to the input.
    function test_RebateOnUnregisteredCurrencyRevertsTheWholeSwap() public {
        for (uint8 i = 0; i < 2; i++) {
            bool exactIn = i == 0;
            uint256 snapshot = vm.snapshotState();
            _assertGuardRevertsWholeSwap(exactIn, true, Guard.Currency, REBATE_BPS, 0);
            vm.revertToState(snapshot);
        }
    }

    /// @notice A non-zero discount in a currency that is not registered as a protocol-fee currency reverts the
    ///         swap exactly like a rebate does.
    function test_RevertWhen_DiscountAnswersInAnUnregisteredCurrency() public {
        for (uint8 i = 0; i < 2; i++) {
            bool exactIn = i == 0;
            uint256 snapshot = vm.snapshotState();
            _assertGuardRevertsWholeSwap(exactIn, true, Guard.Currency, 0, DISCOUNT_BPS);
            vm.revertToState(snapshot);
        }
    }

    /// @notice A guard hit on a principal's first swap rolls the swap back as a whole: neither the binding,
    ///         nor the trade clock, nor the hook cache survives it.
    function test_FailedFirstSwapRollsBackBindingTradeClockAndCache() public {
        // No leg is registered, so a rebate answered by the Registry is rejected by the hook.
        registry.setSplitBps(REBATE_BPS, 0);

        (bytes memory innerReason, bytes4 callbackSelector) =
            _captureSwapRevert(_params(true, 1 ether), abi.encodePacked(uint8(1), REFERRER));

        assertEq(
            innerReason,
            abi.encodeWithSelector(IMemeverseUniswapHook.ReferralCurrencyNotSupported.selector, address(token0)),
            "guard error"
        );
        assertEq(callbackSelector, IHooks.beforeSwap.selector, "raised in beforeSwap");
        assertEq(registry.firstSwapCallCount(), 0, "onFirstSwap of the failed swap rolled back");
        assertEq(registry.referredSwapCallCount(), 0, "onReferredSwap of the failed swap rolled back");
        assertFalse(registry.hasTraded(address(this)), "trade clock not started");
        assertEq(registry.referrerOf(address(this)), address(0), "binding rolled back");
        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, address(0), "cache referrer rolled back");
        assertEq(uint256(firstTradeAt), 0, "cache trade clock rolled back");
        assertFalse(resolved, "cache stays unresolved");
        assertEq(token0.balanceOf(treasury), 0, "nothing reached the treasury");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no custody");
    }

    // -----------------------------------------------------------------
    // Rebate payout solvency
    // -----------------------------------------------------------------

    /// @notice Rebate custody built by real swaps stays payable to the referrer and never draws on the LP fees
    ///         the hook holds in the same currency.
    function test_RebateCustodyFromRealSwapsIsPaidOutWithoutTouchingLpFees() public {
        _configureFeeLeg(true);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(REBATE_BPS, 0);

        // Two fee-on-input paths, so the LP fee and the rebate custody are both held in currency0.
        uint256 hookBalanceBefore = token0.balanceOf(address(hook));
        uint256 lpFeesHeld;
        uint256 custody;
        SwapParams[3] memory requests =
            [_params(true, 1 ether), _params(false, _pathAmount(false)), _params(true, 2 ether)];
        for (uint256 i = 0; i < requests.length; i++) {
            uint256 custodyBefore = hook.rebateCustodyOf(key.currency0);
            Outcome memory outcome = _swapAndMeasure(requests[i], "");

            lpFeesHeld += outcome.lpFeeCollected;
            custody = hook.rebateCustodyOf(key.currency0);
            assertGt(custody, custodyBefore, "each swap grows the custody");
            // Solvency after every swap: the hook holds its LP fees plus exactly the custody.
            assertEq(
                token0.balanceOf(address(hook)),
                hookBalanceBefore + lpFeesHeld + custody,
                "hook holds LP fees and custody"
            );
            assertGe(token0.balanceOf(address(hook)) - lpFeesHeld, custody, "custody backed by tokens held");
        }
        assertGt(custody, 1, "custody can be split over two payouts");

        (, uint256 feePerShareBefore,) = hook.poolInfo(poolId);
        address referrer = makeAddr("referrer");
        uint256 firstPayout = custody / 2;
        uint256 remaining = custody - firstPayout;

        vm.prank(address(registry));
        hook.payRebate(key.currency0, referrer, firstPayout);

        assertEq(token0.balanceOf(referrer), firstPayout, "referrer received the payout");
        assertEq(hook.rebateCustodyOf(key.currency0), remaining, "custody decremented by the payout");
        assertEq(
            token0.balanceOf(address(hook)), hookBalanceBefore + lpFeesHeld + remaining, "only the payout left the hook"
        );
        assertGe(
            token0.balanceOf(address(hook)) - hookBalanceBefore - lpFeesHeld,
            hook.rebateCustodyOf(key.currency0),
            "remaining custody still backed by tokens held"
        );

        // One wei above the remaining custody: rejected, and nothing moves.
        vm.prank(address(registry));
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseUniswapHook.InsufficientRebateCustody.selector, key.currency0, remaining, remaining + 1
            )
        );
        hook.payRebate(key.currency0, referrer, remaining + 1);
        assertEq(hook.rebateCustodyOf(key.currency0), remaining, "rejected payout changed no custody");
        assertEq(token0.balanceOf(referrer), firstPayout, "rejected payout moved nothing");
        assertEq(token0.balanceOf(address(hook)), hookBalanceBefore + lpFeesHeld + remaining, "hook balance unchanged");

        // The rest is paid out: the hook is left with exactly its LP fees.
        vm.prank(address(registry));
        hook.payRebate(key.currency0, referrer, remaining);
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "custody fully paid out");
        assertEq(token0.balanceOf(referrer), custody, "referrer received the whole custody");
        assertEq(token0.balanceOf(address(hook)), hookBalanceBefore + lpFeesHeld, "hook keeps exactly its LP fees");
        (, uint256 feePerShareAfter,) = hook.poolInfo(poolId);
        assertEq(feePerShareAfter, feePerShareBefore, "the payouts leave the LP accounting untouched");
    }

    // -----------------------------------------------------------------
    // Registry re-entry into the pool
    // -----------------------------------------------------------------

    /// @notice A nested swap on the pool being swapped, attempted from inside `onFirstSwap`, hits the per-pool
    ///         lifecycle lock and fails the outer swap as a whole: nothing is bound, stamped, cached, or moved.
    function test_RevertWhen_RegistryReentersTheSwappedPoolFromOnFirstSwap() public {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, 0);
        registry.armFirstSwapReentry(address(this), abi.encodeWithSelector(this.nestedSwapOnSwappedPool.selector));
        SwapParams memory params = _params(true, 1 ether);

        (bytes memory innerReason, bytes4 callbackSelector) =
            _captureSwapRevert(params, abi.encodePacked(uint8(1), REFERRER));

        assertEq(
            _innermostReason(innerReason),
            abi.encodeWithSelector(IMemeverseUniswapHook.SwapLifecycleReentrant.selector),
            "the nested swap was rejected by the lifecycle lock"
        );
        assertEq(callbackSelector, IHooks.beforeSwap.selector, "outer failure surfaced in beforeSwap");
        // The mock disarms itself before it re-enters, but that write rolled back with the swap: the hook is
        // armed again, so it is disarmed by hand before the next swap.
        assertEq(registry.firstSwapReentryTarget(), address(this), "the arm rolled back with the failed swap");
        registry.armFirstSwapReentry(address(0), bytes(""));
        // Nothing of the first swap survives.
        assertEq(registry.firstSwapCallCount(), 0, "onFirstSwap of the failed swap rolled back");
        assertEq(registry.referredSwapCallCount(), 0, "onReferredSwap was never reached");
        assertFalse(registry.hasTraded(address(this)), "trade clock not started");
        assertEq(registry.referrerOf(address(this)), address(0), "binding rolled back");
        (address referrer, uint64 firstTradeAt, bool resolved) = hook.referralCacheOf(address(this));
        assertEq(referrer, address(0), "cache referrer rolled back");
        assertEq(uint256(firstTradeAt), 0, "cache trade clock rolled back");
        assertFalse(resolved, "cache stays unresolved");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no currency0 custody");
        assertEq(hook.rebateCustodyOf(key.currency1), 0, "no currency1 custody");
        assertEq(token0.balanceOf(treasury), 0, "nothing reached the treasury in currency0");
        assertEq(token1.balanceOf(treasury), 0, "nothing reached the treasury in currency1");
        (uint160 priceAfter,,,) = manager.getSlot0(poolId);
        assertEq(uint256(priceAfter), uint256(_midWordPrice()), "pool state rolled back");
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "no session left open");

        // The next swap binds normally: neither the lock nor the context of the failed swap survived.
        Outcome memory outcome = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));
        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap asked once by the next swap");
        assertEq(outcome.referredCalls, 1, "the next swap is reported");
        assertGt(outcome.custodyAfter, 0, "the next swap settles a rebate");
    }

    /// @notice Re-entering the swapped pool from inside `onReferredSwap` is rejected the same way on every
    ///         path: the outer swap rolls back together with its custody credit, and neither the cache nor the
    ///         swap context of the failed swap survives.
    function test_RevertWhen_RegistryReentersTheSwappedPoolFromOnReferredSwap() public {
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _assertReferredSwapReentryReverts(exactIn, feeOnInput);

            vm.revertToState(snapshot);
        }
    }

    /// @notice Re-entering a DIFFERENT pool from inside `onReferredSwap` is allowed: the nested swap consumes
    ///         its own swap context and settles, and the outer swap settles exactly as it does without the
    ///         re-entry.
    function test_RegistryReentryIntoAnotherPoolSettlesBothSwaps() public {
        _addSecondPool();
        for (uint8 i = 0; i < 4; i++) {
            (bool exactIn, bool feeOnInput) = _path(i);
            uint256 snapshot = vm.snapshotState();

            _assertReentryIntoOtherPoolLeavesTheOuterSettlementUnchanged(exactIn, feeOnInput);

            vm.revertToState(snapshot);
        }
    }

    // -----------------------------------------------------------------
    // Fuzz: referral economics over amounts, fee rates, and splits
    // -----------------------------------------------------------------

    function testFuzz_ReferralSplitIsConserved_ExactInFeeOnInput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertReferralSplitIsConserved(true, true, amountSeed, feeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_ReferralSplitIsConserved_ExactOutFeeOnOutput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertReferralSplitIsConserved(false, false, amountSeed, feeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_ReferralSplitIsConserved_ExactInFeeOnOutput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertReferralSplitIsConserved(true, false, amountSeed, feeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_ReferralSplitIsConserved_ExactOutFeeOnInput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertReferralSplitIsConserved(false, true, amountSeed, feeSeed, rebateSeed, discountSeed);
    }

    // -----------------------------------------------------------------
    // Path assertions
    // -----------------------------------------------------------------

    /// @dev Binds the principal through a real first swap, then checks where the next swap of the path is
    ///      reported. The Registry records the pool price on every call: beforeSwap runs before the core
    ///      swap moves the price, afterSwap after it.
    function _assertAskedOnceIn(bool exactIn, bool feeOnInput, bool inBeforeSwap) internal {
        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        registry.setSplitBps(REBATE_BPS, 0);

        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
        uint256 quotedProtocolFee = _quoteProtocolFee(params);
        (uint160 preSqrtPriceX96,,,) = manager.getSlot0(poolId);

        Outcome memory outcome = _swapAndMeasure(params, "");

        (uint160 postSqrtPriceX96,,,) = manager.getSlot0(poolId);
        assertNotEq(uint256(preSqrtPriceX96), uint256(postSqrtPriceX96), "swap moved the price");
        assertEq(outcome.firstSwapCalls, 1, "onFirstSwap is not repeated");
        assertEq(outcome.referredCalls, 2, "onReferredSwap exactly once per swap");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, address(this), "reported for the principal");
        assertEq(reported.currency, outcome.feeCurrency, "reported in the fee currency");
        assertEq(reported.protocolFee, quotedProtocolFee, "reported P is the quoted gross protocol fee");
        if (inBeforeSwap) {
            assertEq(uint256(reported.sqrtPriceX96), uint256(preSqrtPriceX96), "asked before the price moved");
        } else {
            assertEq(uint256(reported.sqrtPriceX96), uint256(postSqrtPriceX96), "asked after the price moved");
        }
    }

    /// @dev Compares the same request from one state for two principals: one never bound (whole fee to the
    ///      treasury, never reported) and one bound with a Registry rebate. Checks the wei-level fund flow of
    ///      the rebate-only settlement.
    function _assertSettlementPerPath(bool exactIn, bool feeOnInput) internal {
        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();

        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
        _assertSameFeeForBothPrincipals(params);
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebate(grossProtocolFee);
        assertGt(expectedRebate, 0, "rebate must be non-trivial");
        assertLt(expectedRebate, grossProtocolFee, "treasury share must stay positive");

        uint256 snapshot = vm.snapshotState();

        Outcome memory unbound = _swapAndMeasureAs(address(unboundTrader), params, "");

        vm.revertToState(snapshot);

        registry.setSplitBps(REBATE_BPS, 0);
        Outcome memory referred = _swapAndMeasure(params, "");

        _assertSingleWordPath(unbound, "settlement / no referral");
        _assertSingleWordPath(referred, "settlement / referred");

        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();

        // The never-bound principal: not reported, whole fee to the treasury, no custody.
        assertEq(unbound.referredCalls, 1, "an unbound principal is never reported");
        assertEq(unbound.treasuryDelta, grossProtocolFee, "an unbound principal pays the whole P to the treasury");
        assertEq(unbound.custodyAfter, 0, "an unbound principal raises no custody");

        // Registry accounting of the bound principal.
        assertEq(referred.firstSwapCalls, 1, "onFirstSwap is not repeated");
        assertEq(referred.referredCalls, 2, "onReferredSwap exactly once per swap");
        assertEq(reported.currency, referred.feeCurrency, "reported in the fee currency");
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, 0, "Registry discount");

        // Wei-level fund flow of the rebate-only settlement.
        assertEq(referred.treasuryDelta, grossProtocolFee - expectedRebate, "treasury takes P - rebate");
        assertEq(referred.custodyAfter, expectedRebate, "rebate taken into custody");
        assertEq(referred.protocolFeeCollected, grossProtocolFee - expectedRebate, "event amount is the receipt");
        assertEq(referred.protocolFeeCollectedCount, 1, "ProtocolFeeCollected logged once");
        assertEq(referred.lpFeeCollected, unbound.lpFeeCollected, "LP fee identical to the no-referral run");
        assertEq(referred.lpFeePerShare, unbound.lpFeePerShare, "LP fee growth identical to the no-referral run");
        assertEq(
            unbound.hookInputBalanceDelta, unbound.lpFeeCollected, "without a rebate the hook holds only the LP fee"
        );
        // The hook's input-currency take is the LP fee plus, when the fee is on input, the rebate. When the fee
        // is on output, only the rebate reaches its fee-currency balance.
        assertEq(
            referred.hookInputBalanceDelta,
            referred.lpFeeCollected + (feeOnInput ? expectedRebate : 0),
            "hook's input-currency take is the LP fee plus, on input, the rebate"
        );
        assertEq(
            referred.hookFeeBalanceDelta - (feeOnInput ? referred.lpFeeCollected : 0),
            expectedRebate,
            "hook fee-currency balance minus LP fee == rebate"
        );

        // Without a discount the trader's amounts equal those of the never-bound principal.
        assertEq(referred.traderInputPaid, unbound.traderInputPaid, "trader input identical");
        assertEq(referred.traderOutputReceived, unbound.traderOutputReceived, "trader output identical");
        assertEq(referred.coreInput, unbound.coreInput, "core input identical");
        assertEq(referred.postSqrtPriceX96, unbound.postSqrtPriceX96, "pool ends at the same price");
        if (!exactIn) {
            assertEq(referred.traderOutputReceived, _pathAmount(false), "exact-out delivers the requested output");
        }
    }

    /// @dev Compares the same request from one state for two principals: one never bound (no referral
    ///      economics) and one bound with a Registry rebate plus discount. Checks where the discount lands.
    function _assertDiscountPerPath(bool exactIn, bool feeOnInput) internal {
        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();

        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
        _assertSameFeeForBothPrincipals(params);
        uint256 feeBps = _quote(params).feeBps;
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebate(grossProtocolFee);
        uint256 expectedDiscount = _expectedDiscount(grossProtocolFee);
        assertGt(expectedDiscount, 0, "discount must be non-trivial");
        assertGt(grossProtocolFee - expectedRebate - expectedDiscount, 0, "treasury share must stay positive");

        uint256 snapshot = vm.snapshotState();

        Outcome memory unbound = _swapAndMeasureAs(address(unboundTrader), params, "");

        vm.revertToState(snapshot);

        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        Outcome memory discounted = _swapAndMeasure(params, "");

        _assertSingleWordPath(unbound, "discount / no referral");
        _assertSingleWordPath(discounted, "discount / referred");

        // The Registry is given the undiscounted P and its answer is applied as returned.
        assertEq(discounted.referredCalls, 2, "onReferredSwap exactly once per swap");
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, expectedDiscount, "Registry discount");

        // Two states of the same request. Treasury = P - rebate - discount; custody = rebate; the discount
        // is never collected. The never-bound principal pays the whole P to the treasury.
        assertEq(unbound.referredCalls, 1, "an unbound principal is never reported");
        assertEq(unbound.treasuryDelta, grossProtocolFee, "an unbound principal pays the whole P to the treasury");
        assertEq(unbound.custodyAfter, 0, "an unbound principal raises no custody");
        assertEq(discounted.treasuryDelta, grossProtocolFee - expectedRebate - expectedDiscount, "treasury share");
        assertEq(discounted.custodyAfter, expectedRebate, "custody holds the rebate only");
        assertEq(discounted.protocolFeeCollected, grossProtocolFee - expectedRebate - expectedDiscount);
        assertEq(discounted.protocolFeeCollectedCount, 1, "ProtocolFeeCollected logged once");
        assertEq(
            discounted.hookFeeBalanceDelta,
            unbound.hookFeeBalanceDelta + expectedRebate,
            "hook's fee-currency take grows by exactly the rebate"
        );
        assertEq(
            discounted.treasuryDelta + discounted.custodyAfter + expectedDiscount,
            grossProtocolFee,
            "treasury + rebate + discount = P"
        );

        // The LP share is wei-identical to the no-referral run.
        assertGt(unbound.lpFeeCollected, 0, "path raises an LP fee");
        assertEq(discounted.lpFeeCollectedCount, 1, "LPFeeCollected logged once");
        assertEq(discounted.lpFeeCollected, unbound.lpFeeCollected, "LP fee identical");
        assertEq(discounted.lpFeePerShare, unbound.lpFeePerShare, "LP fee growth identical");
        assertEq(
            unbound.hookInputBalanceDelta, unbound.lpFeeCollected, "without a rebate the hook holds only the LP fee"
        );
        // The hook's input-currency take is the LP fee plus, when the fee is on input, the rebate.
        assertEq(
            discounted.hookInputBalanceDelta,
            discounted.lpFeeCollected + (feeOnInput ? expectedRebate : 0),
            "hook's input-currency take is the LP fee plus, on input, the rebate"
        );

        if (exactIn && feeOnInput) {
            // Path 1: gross input unchanged, the discount is swapped inside the core input.
            assertEq(discounted.traderInputPaid, unbound.traderInputPaid, "gross input unchanged");
            assertEq(
                discounted.coreInput,
                unbound.coreInput + expectedDiscount,
                "core input = undiscounted target + discount"
            );
            assertGt(
                discounted.traderOutputReceived,
                unbound.traderOutputReceived,
                "the trader receives the output of the discounted input"
            );
            assertLt(
                discounted.traderOutputReceived - unbound.traderOutputReceived,
                expectedDiscount,
                "one unit of input buys less than one unit of output"
            );
            // Wei-exact use of the trader's input: core swap, LP fee, treasury, custody.
            assertEq(
                discounted.traderInputPaid,
                discounted.coreInput + discounted.lpFeeCollected + discounted.treasuryDelta + discounted.custodyAfter,
                "nothing of the input is left unaccounted"
            );
            return;
        }

        if (!exactIn && !feeOnInput) {
            // Path 2: the hook keeps `P − discount` on the output leg, so the pool is asked for less output
            // and the trader pays less input. Requested output and LP fee are the undiscounted ones.
            _assertPath2DiscountAgainstCurve(unbound, discounted, _pathAmount(false), feeBps, expectedDiscount);
            return;
        }

        // Paths 3 and 4: the core swap is identical to the no-referral run's.
        assertEq(discounted.coreInput, unbound.coreInput, "core input identical");
        assertEq(discounted.postSqrtPriceX96, unbound.postSqrtPriceX96, "pool ends at the same price");
        if (exactIn) {
            // Path 3: the trader's output is the no-referral output plus the discount.
            assertEq(discounted.traderInputPaid, unbound.traderInputPaid, "input identical");
            assertEq(
                discounted.traderOutputReceived, unbound.traderOutputReceived + expectedDiscount, "output + discount"
            );
        } else {
            // Path 4: the trader's input is the no-referral input minus the discount.
            assertEq(discounted.traderInputPaid, unbound.traderInputPaid - expectedDiscount, "input - discount");
            assertEq(discounted.traderOutputReceived, unbound.traderOutputReceived, "output identical");
        }
    }

    /// @dev Arms the Registry to re-enter the swapped pool from inside `onReferredSwap` and checks that the
    ///      outer swap fails as a whole, keeping the custody, treasury, and cache built by an earlier swap.
    function _assertReferredSwapReentryReverts(bool exactIn, bool feeOnInput) internal {
        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(REBATE_BPS, 0);
        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));

        // A settled referred swap first, so the rollback has real custody, treasury, and cache state to keep.
        Outcome memory settled = _swapAndMeasure(params, "");
        assertGt(settled.custodyAfter, 0, "custody exists before the re-entry");
        StateSnapshot memory before = _readStateSnapshot();

        registry.armReferredSwapReentry(address(this), abi.encodeWithSelector(this.nestedSwapOnSwappedPool.selector));
        (bytes memory innerReason, bytes4 callbackSelector) = _captureSwapRevert(params, "");

        assertEq(
            _innermostReason(innerReason),
            abi.encodeWithSelector(IMemeverseUniswapHook.SwapLifecycleReentrant.selector),
            "the nested swap was rejected by the lifecycle lock"
        );
        assertEq(
            callbackSelector,
            exactIn == feeOnInput ? IHooks.beforeSwap.selector : IHooks.afterSwap.selector,
            "outer failure surfaced in the callback that asks the Registry"
        );
        // Custody, treasury, cache, Registry accounting, pool state, and trader balances all rolled back.
        _assertStateUnchanged(before, _readStateSnapshot());
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "no session left open");

        // The mock's disarm rolled back with the failed swap: the hook is armed again, so it is disarmed by
        // hand. The swap context of the failed swap is gone: the next swap opens a session, settles, closes it.
        assertEq(registry.referredSwapReentryTarget(), address(this), "the arm rolled back with the failed swap");
        registry.armReferredSwapReentry(address(0), bytes(""));
        Outcome memory next = _swapAndMeasure(params, "");
        assertEq(next.referredCalls, before.referredCalls + 1, "the next swap is reported");
        assertGt(next.custodyAfter, settled.custodyAfter, "custody keeps growing after the failed swap");
    }

    /// @dev Arms the Registry to re-enter a different pool from inside `onReferredSwap` and checks that the
    ///      outer swap settles exactly as it does without the re-entry.
    function _assertReentryIntoOtherPoolLeavesTheOuterSettlementUnchanged(bool exactIn, bool feeOnInput) internal {
        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();
        registry.setSplitBps(REBATE_BPS, 0);
        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));

        uint256 snapshot = vm.snapshotState();

        Outcome memory plain = _swapAndMeasure(params, "");

        vm.revertToState(snapshot);

        // Probed on every path: the nested swap must leave the swap-context stack at the depth it found.
        registry.armReferredSwapReentry(
            address(this), abi.encodeWithSelector(this.nestedSwapOnOtherPoolAndProbeContextDepth.selector)
        );
        uint256 payerInputBefore = nestedInputToken.balanceOf(NESTED_PAYER);
        MockERC20 nestedOutputToken = MockERC20(Currency.unwrap(nestedKey.currency1));
        uint256 payerOutputBefore = nestedOutputToken.balanceOf(NESTED_PAYER);
        PoolId nestedPoolId = nestedKey.toId();
        (uint160 nestedPriceBefore,,,) = manager.getSlot0(nestedPoolId);

        Outcome memory reentered = _swapAndMeasure(params, "");

        // The outer settlement is exactly the one without the re-entry.
        assertEq(reentered.treasuryDelta, plain.treasuryDelta, "treasury identical");
        assertEq(reentered.custodyAfter, plain.custodyAfter, "custody identical");
        assertEq(reentered.traderInputPaid, plain.traderInputPaid, "trader input identical");
        assertEq(reentered.traderOutputReceived, plain.traderOutputReceived, "trader output identical");
        assertEq(reentered.coreInput, plain.coreInput, "core input identical");
        assertEq(reentered.postSqrtPriceX96, plain.postSqrtPriceX96, "pool ends at the same price");
        assertEq(reentered.protocolFeeCollected, plain.protocolFeeCollected, "protocol fee receipt identical");
        assertEq(reentered.lpFeeCollected, plain.lpFeeCollected, "LP fee identical");
        assertEq(reentered.referredCalls, plain.referredCalls + 1, "the nested swap is reported too");

        // The nested swap settled on its own: it moved its pool and was paid by the nested payer.
        (uint160 nestedPriceAfter,,,) = manager.getSlot0(nestedPoolId);
        assertNotEq(uint256(nestedPriceAfter), uint256(nestedPriceBefore), "the nested pool moved");
        assertLt(nestedInputToken.balanceOf(NESTED_PAYER), payerInputBefore, "the nested payer paid the input");
        assertGt(nestedOutputToken.balanceOf(NESTED_PAYER), payerOutputBefore, "the nested payer received the output");
        assertGt(hook.rebateCustodyOf(nestedKey.currency0), 0, "the nested swap credited its own custody");
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "the session closed after the outer swap");
        // The nested swap consumed the context it pushed: right after it the stack is refused, or closable,
        // exactly as right before it.
        assertEq(nestedProbeAfter, nestedProbeBefore, "nested swap consumed its own swap context");
    }

    /// @dev Runs the same request from one state for a never-bound principal and for a bound one with the
    ///      fuzzed Registry split, over a fuzzed amount and a fuzzed flat launch fee.
    function _assertReferralSplitIsConserved(
        bool exactIn,
        bool feeOnInput,
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) internal {
        uint256 amount = bound(amountSeed, 0.001 ether, exactIn ? 20 ether : 10 ether);
        uint256 flatFeeBps = bound(feeSeed, DynamicFeeMath.FEE_BASE_BPS, 3_000);
        uint256 rebateBps = bound(rebateSeed, 0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        uint256 discountBps = bound(discountSeed, 0, FeeMath.PROTOCOL_FEE_SHARE_BPS - rebateBps);
        _setFlatLaunchFee(flatFeeBps);

        _configureFeeLeg(feeOnInput);
        _bindViaFirstSwap();
        _leaveTheAddressBatchWindow();

        SwapParams memory params = _params(exactIn, amount);
        _assertSameFeeForBothPrincipals(params);
        uint256 feeBps = _quote(params).feeBps;
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebateFor(grossProtocolFee, rebateBps);
        uint256 expectedDiscount = _expectedDiscountFor(grossProtocolFee, discountBps);

        uint256 snapshot = vm.snapshotState();

        Outcome memory unbound = _swapAndMeasureAs(address(unboundTrader), params, "");

        vm.revertToState(snapshot);

        registry.setSplitBps(rebateBps, discountBps);
        Outcome memory referred = _swapAndMeasure(params, "");

        _assertSingleWordPath(unbound, "fuzz / no referral");
        _assertSingleWordPath(referred, "fuzz / referred");

        // Conservation of the gross protocol fee.
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.protocolFee, grossProtocolFee, "Registry is given P");
        assertEq(reported.rebate, expectedRebate, "Registry rebate");
        assertEq(reported.discount, expectedDiscount, "Registry discount");
        assertLe(reported.rebate + reported.discount, reported.protocolFee, "rebate + discount <= P");
        assertEq(
            referred.treasuryDelta,
            reported.protocolFee - reported.rebate - reported.discount,
            "treasury = P - rebate - discount"
        );
        assertEq(referred.custodyAfter, reported.rebate, "custody holds the rebate");
        assertEq(
            referred.treasuryDelta + referred.custodyAfter + reported.discount,
            reported.protocolFee,
            "treasury + rebate + discount = P"
        );

        // The LP share is wei-identical to the same request at discount 0.
        assertEq(referred.lpFeeCollected, unbound.lpFeeCollected, "LP fee identical at any fee rate");
        assertEq(referred.lpFeePerShare, unbound.lpFeePerShare, "LP fee growth identical at any fee rate");
        assertEq(unbound.hookInputBalanceDelta, unbound.lpFeeCollected, "hook holds exactly the LP fee at discount 0");
        assertEq(
            referred.hookInputBalanceDelta,
            referred.lpFeeCollected + (feeOnInput ? reported.rebate : 0),
            "hook's input-currency take is the LP fee plus, on input, the rebate"
        );

        // Where the discount lands on the path.
        if (exactIn && feeOnInput) {
            assertEq(referred.traderInputPaid, unbound.traderInputPaid, "path 1: gross input unchanged");
            assertEq(referred.coreInput, unbound.coreInput + reported.discount, "path 1: core input + discount");
            return;
        }
        if (!exactIn && !feeOnInput) {
            // Path 2: requested output and LP fee are the undiscounted ones; the trader pays less input.
            _assertPath2DiscountAgainstCurve(unbound, referred, amount, feeBps, reported.discount);
            assertLe(referred.traderInputPaid, unbound.traderInputPaid, "path 2: input not higher");
            return;
        }
        assertEq(referred.coreInput, unbound.coreInput, "core input identical");
        if (exactIn) {
            assertEq(referred.traderInputPaid, unbound.traderInputPaid, "path 3: input unchanged");
            assertEq(
                referred.traderOutputReceived,
                unbound.traderOutputReceived + reported.discount,
                "path 3: output + discount"
            );
        } else {
            assertEq(referred.traderInputPaid, unbound.traderInputPaid - reported.discount, "path 4: input - discount");
            assertEq(referred.traderOutputReceived, unbound.traderOutputReceived, "path 4: output unchanged");
        }
    }

    /// @dev Path 2 against the v4 curve. The undiscounted run shows the target and the core input the same
    ///      request has without a discount; the discounted run has to deliver the requested output, move the
    ///      reduced target, and charge the LP fee of the undiscounted core input. Every curve amount is
    ///      recomputed here with v4's own swap step.
    function _assertPath2DiscountAgainstCurve(
        Outcome memory unbound,
        Outcome memory discounted,
        uint256 requestedNetOutput,
        uint256 feeBps,
        uint256 expectedDiscount
    ) internal view {
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeBps);
        // The undiscounted core output target, by the formula that grosses the request up for the fee.
        uint256 undiscountedTarget = FullMath.mulDivRoundingUp(
            requestedNetOutput, FeeMath.BPS_BASE - feeSplit.lpFeeBps, FeeMath.BPS_BASE - feeSplit.totalFeeBps
        );
        (uint128 liquidity,) = _poolState();
        uint256 undiscountedCoreInput =
            _coreInputForExactOut(liquidity, discounted.preSqrtPriceX96, discounted.zeroForOne, undiscountedTarget);
        uint256 undiscountedLpFee = _inputLpFee(undiscountedCoreInput, feeSplit.lpFeeBps);

        // Without a discount the pool moves the undiscounted target and the LP fee is its gross-up remainder.
        assertEq(unbound.grossOutput, undiscountedTarget, "no referral: pool output is the undiscounted target");
        assertEq(unbound.coreInput, undiscountedCoreInput, "no referral: core input off the curve");
        assertEq(unbound.lpFeeCollected, undiscountedLpFee, "no referral: LP fee on the undiscounted core input");

        // With the discount the hook reserves `P − discount`, so the pool is asked for less output.
        assertEq(
            discounted.grossOutput,
            undiscountedTarget - expectedDiscount,
            "pool output = undiscounted target - discount"
        );
        assertEq(
            discounted.coreInput,
            _coreInputForExactOut(liquidity, discounted.preSqrtPriceX96, discounted.zeroForOne, discounted.grossOutput),
            "discounted core input off the curve"
        );
        assertEq(discounted.traderOutputReceived, requestedNetOutput, "requested output delivered");
        assertEq(discounted.traderOutputReceived, unbound.traderOutputReceived, "output identical to no referral");
        assertEq(discounted.lpFeeCollected, undiscountedLpFee, "LP fee identical to no referral");
        assertEq(
            discounted.traderInputPaid,
            discounted.coreInput + undiscountedLpFee,
            "actual core input + undiscounted LP fee"
        );
        assertEq(
            unbound.traderInputPaid - discounted.traderInputPaid,
            unbound.coreInput - discounted.coreInput,
            "input saved is the core input of the discounted output"
        );
    }

    /// @dev Forces the Registry's first answer to `(answeredReferrer, 0)`: the swap is neither cached nor
    ///      reported. The Registry then answers with a trade clock again, and the next swap asks once more and
    ///      is settled as a bound first swap.
    function _assertAnswerWithoutClockLeavesTheNextSwapAsking(address answeredReferrer) internal {
        _configureFeeLeg(true);
        registry.setSplitBps(REBATE_BPS, 0);
        registry.forceFirstSwapAnswer(answeredReferrer, 0);

        Outcome memory unanswered = _swapAndMeasure(_params(true, 1 ether), abi.encodePacked(uint8(1), REFERRER));

        assertEq(unanswered.firstSwapCalls, 1, "the first swap asks the Registry");
        assertEq(registry.firstSwapCall(0).referrer, answeredReferrer, "the Registry answered the forced referrer");
        assertEq(registry.firstSwapCall(0).firstTradeAt, 0, "the Registry answered without a trade clock");
        assertEq(unanswered.referredCalls, 0, "the swap is not reported");
        assertEq(unanswered.custodyAfter, 0, "no custody");
        _assertCache(address(this), address(0), 0, false);

        registry.answerFirstSwapAsModeled();
        uint64 tradedAt = uint64(block.timestamp);
        SwapParams memory params = _params(true, 1 ether);
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        uint256 expectedRebate = _expectedRebate(grossProtocolFee);

        Outcome memory answered = _swapAndMeasure(params, abi.encodePacked(uint8(1), REFERRER));

        assertEq(answered.firstSwapCalls, 2, "the next swap asks again");
        assertEq(registry.firstSwapCall(1).referrerHint, REFERRER, "the hint is still read while unresolved");
        assertEq(registry.firstSwapCall(1).firstTradeAt, tradedAt, "the Registry now answers with a trade clock");
        _assertCache(address(this), REFERRER, tradedAt, true);
        assertEq(answered.referredCalls, 1, "the swap that resolved the cache is reported");
        assertEq(answered.treasuryDelta, grossProtocolFee - expectedRebate, "treasury takes P - rebate");
        assertEq(answered.custodyAfter, expectedRebate, "rebate taken into custody");
    }

    /// @dev Arms the Registry with a split and checks that the swap reverts with the hook's guard error, raised
    ///      in the callback that asks the Registry, and that nothing moved.
    function _assertGuardRevertsWholeSwap(
        bool exactIn,
        bool feeOnInput,
        Guard guard,
        uint256 rebateBps,
        uint256 discountBps
    ) internal {
        if (guard == Guard.Currency) {
            // Both legs unregistered: the fee lands on the input leg, which is not a protocol-fee currency.
        } else {
            _configureFeeLeg(feeOnInput);
        }
        _bindViaFirstSwap();

        SwapParams memory params = _params(exactIn, _pathAmount(exactIn));
        uint256 grossProtocolFee = _quoteProtocolFee(params);
        assertGt(grossProtocolFee, 0, "swap raises a protocol fee");

        registry.setSplitBps(rebateBps, discountBps);
        // Each part of the split stays within P on its own; only the configuration under test is invalid.
        assertLe(_expectedRebateFor(grossProtocolFee, rebateBps), grossProtocolFee, "rebate alone fits");
        assertLe(_expectedDiscountFor(grossProtocolFee, discountBps), grossProtocolFee, "discount alone fits");
        bytes memory expectedReason = guard == Guard.Amount
            ? abi.encodeWithSelector(IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector)
            : abi.encodeWithSelector(IMemeverseUniswapHook.ReferralCurrencyNotSupported.selector, address(token0));

        StateSnapshot memory before = _readStateSnapshot();

        (bytes memory innerReason, bytes4 callbackSelector) = _captureSwapRevert(params, "");
        bool inBeforeSwap = exactIn == feeOnInput;

        assertEq(innerReason, expectedReason, "hook-side guard error");
        assertEq(
            callbackSelector,
            inBeforeSwap ? IHooks.beforeSwap.selector : IHooks.afterSwap.selector,
            "guard raised in the callback that asks the Registry"
        );

        // Whole-swap rollback: treasury, custody, Registry accounting, pool state, and trader balances.
        _assertStateUnchanged(before, _readStateSnapshot());
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "no currency0 custody");
        assertEq(hook.rebateCustodyOf(key.currency1), 0, "no currency1 custody");
        assertEq(registry.referredSwapCallCount(), 1, "Registry accounting of the failed swap rolled back");
        assertEq(registry.firstSwapCallCount(), 1, "onFirstSwap is not repeated");
    }

    /// @dev Reads the state a reverted swap must leave untouched: custody, treasury and trader balances, pool
    ///      price, LP fee growth, the referral cache, and the Registry's call count.
    function _readStateSnapshot() internal view returns (StateSnapshot memory snapshot) {
        snapshot.custody0 = hook.rebateCustodyOf(key.currency0);
        snapshot.custody1 = hook.rebateCustodyOf(key.currency1);
        snapshot.treasuryToken0 = token0.balanceOf(treasury);
        snapshot.treasuryToken1 = token1.balanceOf(treasury);
        snapshot.traderToken0 = token0.balanceOf(address(this));
        snapshot.traderToken1 = token1.balanceOf(address(this));
        (snapshot.priceX96,,,) = manager.getSlot0(poolId);
        (, snapshot.fee0PerShare, snapshot.fee1PerShare) = hook.poolInfo(poolId);
        (snapshot.cacheReferrer, snapshot.cacheFirstTradeAt, snapshot.cacheResolved) =
            hook.referralCacheOf(address(this));
        snapshot.referredCalls = registry.referredSwapCallCount();
    }

    /// @dev Asserts field by field that the state read after a reverted swap equals the one read before it.
    function _assertStateUnchanged(StateSnapshot memory expected, StateSnapshot memory actual) internal pure {
        assertEq(actual.custody0, expected.custody0, "currency0 custody rolled back");
        assertEq(actual.custody1, expected.custody1, "currency1 custody rolled back");
        assertEq(actual.treasuryToken0, expected.treasuryToken0, "treasury token0 rolled back");
        assertEq(actual.treasuryToken1, expected.treasuryToken1, "treasury token1 rolled back");
        assertEq(actual.traderToken0, expected.traderToken0, "trader token0 rolled back");
        assertEq(actual.traderToken1, expected.traderToken1, "trader token1 rolled back");
        assertEq(uint256(actual.priceX96), uint256(expected.priceX96), "pool state rolled back");
        assertEq(actual.fee0PerShare, expected.fee0PerShare, "token0 LP fee growth rolled back");
        assertEq(actual.fee1PerShare, expected.fee1PerShare, "token1 LP fee growth rolled back");
        assertEq(actual.cacheReferrer, expected.cacheReferrer, "cache referrer unchanged");
        assertEq(uint256(actual.cacheFirstTradeAt), uint256(expected.cacheFirstTradeAt), "cache trade clock unchanged");
        assertEq(actual.cacheResolved, expected.cacheResolved, "cache resolution unchanged");
        assertEq(actual.referredCalls, expected.referredCalls, "Registry accounting of the failed swap rolled back");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _params(bool exactIn, uint256 amount) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: true,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });
    }

    function _pathAmount(bool exactIn) internal pure returns (uint256) {
        return exactIn ? 1 ether : 0.5 ether;
    }

    /// @dev Runs one public swap inside this contract's own account session, so it is both payer and
    ///      recipient and the hook attributes the swap to this principal.
    function _swap(SwapParams memory params, bytes memory hookData) internal {
        _swapAs(address(this), params, hookData);
    }

    /// @dev Moves time past the address-batch window of the dynamic fee. The bound principal's binding swap
    ///      would otherwise raise its next swap's fee through the trader-level batch accumulator, while a
    ///      never-bound principal has no batch: both must be quoted the same fee to be comparable.
    function _leaveTheAddressBatchWindow() internal {
        vm.warp(block.timestamp + DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1);
    }

    /// @dev Precondition of every two-principal comparison: the request costs the same fee for both.
    function _assertSameFeeForBothPrincipals(SwapParams memory params) internal {
        assertEq(_quoteAs(address(unboundTrader), params).feeBps, _quote(params).feeBps, "same fee for both principals");
    }

    // -----------------------------------------------------------------
    // Nested swaps run from inside the hook's Registry calls
    // -----------------------------------------------------------------

    /// @notice Nested swap on the pool that is being swapped: the per-pool lifecycle lock must reject it.
    function nestedSwapOnSwappedPool() external {
        manager.swap(key, _params(true, 0.1 ether), "");
    }

    /// @notice Nested swap on the second pool, bracketed by a probe of the swap-context stack depth.
    /// @dev The hook reports that depth only when it refuses to open or close a session. `endAccountSession`
    ///      refuses with `AccountSessionHasPendingContext(depth)` while any context is pending and otherwise
    ///      closes the session. Each probe therefore closes the outer session only to reopen it at once for
    ///      the same principal, which leaves the outer swap undisturbed. The two probes are compared by the
    ///      test: equal answers mean the nested swap consumed the context it pushed.
    function nestedSwapOnOtherPoolAndProbeContextDepth() external {
        nestedProbeBefore = _probeContextDepth();
        _nestedSwapOnOtherPool();
        nestedProbeAfter = _probeContextDepth();
    }

    /// @dev Refusal data of `endAccountSession`; empty when it closed the session, which is then reopened at
    ///      once for the same principal. The reopen runs outside the `try`, so it cannot be mistaken for a
    ///      refusal: a failing reopen reverts the whole probe.
    function _probeContextDepth() private returns (bytes memory refusal) {
        bool closed = false;
        try hook.endAccountSession() {
            closed = true;
        } catch (bytes memory reason) {
            refusal = reason;
        }
        if (closed) hook.beginAccountSession();
    }

    /// @dev One exact-input swap of the second pool's first currency for its second, inside the outer swap's
    ///      unlock. `NESTED_PAYER` settles it, so the outer trader's balances are untouched.
    function _nestedSwapOnOtherPool() private {
        vm.prank(NESTED_PAYER);
        BalanceDelta delta = manager.swap(nestedKey, _params(true, 0.1 ether), "");
        // Settle the input leg, then take the output, like any unlock callback would.
        vm.prank(NESTED_PAYER);
        manager.sync(nestedKey.currency0);
        vm.prank(NESTED_PAYER);
        nestedInputToken.transfer(address(manager), uint256(int256(-delta.amount0())));
        vm.prank(NESTED_PAYER);
        manager.settle();
        uint256 amountOut = uint256(int256(delta.amount1()));
        if (amountOut > 0) {
            vm.prank(NESTED_PAYER);
            manager.take(nestedKey.currency1, NESTED_PAYER, amountOut);
        }
    }

    /// @dev A second pool of two fresh tokens. Its fee lands on its own input, so its custody and treasury
    ///      flows are in neither currency of the first pool.
    function _addSecondPool() internal {
        MockERC20 tokenC = new MockERC20("TokenC", "TKC", 18);
        MockERC20 tokenD = new MockERC20("TokenD", "TKD", 18);
        tokenC.mint(address(this), 100 ether);
        tokenD.mint(address(this), 100 ether);
        tokenC.approve(address(hook), type(uint256).max);
        tokenD.approve(address(hook), type(uint256).max);
        nestedKey = _poolKey(address(tokenC), address(tokenD));
        // The nested swap always takes currency0 as its input, whichever token that is.
        nestedInputToken = MockERC20(Currency.unwrap(nestedKey.currency0));
        nestedInputToken.mint(NESTED_PAYER, 1_000_000 ether);
        // The nested swap is reported too (the session principal is bound), so its fee currency must be a
        // registered protocol-fee currency or the hook rejects the Registry's rebate.
        hook.setProtocolFeeCurrency(nestedKey.currency0, true);
        hook.authorizePoolInitialization(nestedKey, _midWordPrice(), false);
        manager.initialize(nestedKey, _midWordPrice());
        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: nestedKey.currency0,
                currency1: nestedKey.currency1,
                amount0Desired: 100 ether,
                amount1Desired: 100 ether,
                to: address(this)
            })
        );
    }

    /// @dev Binds this principal through a real first swap. The Registry answers without rebate there, so
    ///      no custody exists when the helper returns.
    function _bindViaFirstSwap() internal {
        _swap(_params(true, 1 ether), abi.encodePacked(uint8(1), REFERRER));
        assertEq(registry.firstSwapCallCount(), 1, "bound by the first swap");
        assertEq(registry.referredSwapCallCount(), 1, "first swap reported");
        assertEq(hook.rebateCustodyOf(key.currency0), 0, "binding swap takes no currency0 custody");
        assertEq(hook.rebateCustodyOf(key.currency1), 0, "binding swap takes no currency1 custody");
    }

    /// @dev The gross protocol fee P of a request, and the split the Registry mock will answer for it, as the
    ///      read-only Lens quote reports them. With the mock's surfaces mirrored the quote applies the
    ///      configured split: `estimatedProtocolFeeAmount` is the trader-borne protocol fee `P - discount`, so
    ///      P is it plus the quoted discount. Without mirrored surfaces the quote carries no split and its
    ///      `estimatedProtocolFeeAmount` is P itself.
    function _quotedPAndSplit(SwapParams memory params)
        internal
        view
        returns (uint256 grossProtocolFee, uint256 rebate, uint256 discount)
    {
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
        rebate = quote.referralRebateAmount;
        discount = quote.referralDiscountAmount;
        grossProtocolFee = quote.estimatedProtocolFeeAmount + discount;
    }

    /// @dev Gross protocol fee P of the request, as the read-only Lens quotes it for this principal. Only for
    ///      a fixture whose Registry surfaces are not mirrored: a mirrored Registry makes the quote apply the
    ///      split and report the trader-borne protocol fee, so use `_quotedPAndSplit` there.
    function _quoteProtocolFee(SwapParams memory params) internal view returns (uint256) {
        return _quote(params).estimatedProtocolFeeAmount;
    }

    /// @dev The read-only Lens quote for this principal. Without a mirrored Registry the Lens previews nothing,
    ///      so its `estimatedProtocolFeeAmount` is the undiscounted gross protocol fee P.
    function _quote(SwapParams memory params) internal view returns (IMemeverseUniswapHook.SwapQuote memory) {
        return _quoteAs(address(this), params);
    }

    /// @dev The same quote for another trader: the dynamic fee depends on the trader's own swap history.
    function _quoteAs(address trader, SwapParams memory params)
        internal
        view
        returns (IMemeverseUniswapHook.SwapQuote memory)
    {
        return lens.quoteSwap(hook, key, params, trader);
    }

    function _poolStateOf(PoolId id) internal view returns (uint128 liquidity, uint160 sqrtPriceX96) {
        liquidity = manager.getLiquidity(id);
        (sqrtPriceX96,,,) = manager.getSlot0(id);
    }

    /// @notice The fee rate the hook quotes a request on another pool of this hook, where the protocol fee is
    ///         on the output leg.
    function quoteWidePoolFeeBps(PoolId id, SwapParams calldata params) external returns (uint256) {
        (uint128 liquidity, uint160 sqrtPriceX96) = _poolStateOf(id);
        return hook.quoteSwapFeeWithContext(id, params, address(this), sqrtPriceX96, liquidity, false).feeBps;
    }

    /// @dev Input the same exact-output request pays without a discount on another pool, at the fee the hook
    ///      quotes that very request: the curve input of its grossed-up target plus the LP fee on it. A request
    ///      the read-only quote refuses counts as unbounded: its settlement is not representable, or its
    ///      grossed-up target no longer fits the pool.
    function _undiscountedInputOf(PoolId id, uint128 liquidity, uint160 preSqrtPriceX96, uint256 requestedNetOutput)
        internal
        returns (uint256)
    {
        try this.quoteWidePoolFeeBps(id, _params(false, requestedNetOutput)) returns (uint256 feeBps) {
            if (feeBps == 0) return type(uint256).max;
            OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeBps);
            return _undiscountedPath2Input(liquidity, preSqrtPriceX96, requestedNetOutput, feeSplit);
        } catch {
            return type(uint256).max;
        }
    }

    /// @dev The same read-only Lens quote on another pool of this hook.
    /// @dev Start price of a fixture pool.
    function _midWordPrice() internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(MID_WORD_TICK);
    }

    /// @dev Loud guard in front of every wei-for-wei comparison. The pool core runs one curve step per
    ///      tick-bitmap word and rounds the price at the end of each, so a replay of one curve step equals the
    ///      core only while the price path stays inside one word, away from its edges. Fails with the pre and
    ///      post position when the measured swap does not.
    function _assertSingleWordPath(Outcome memory outcome, string memory what) internal view {
        _assertSingleWordPathTicks(outcome.preTick, outcome.postTick, what);
    }

    /// @dev Core output target of an exact-output request whose fee is on the output: the request grossed up
    ///      so that the fee fits on top of it.
    function _path2Target(uint256 requestedNetOutput, OrdinarySwapMath.FeeSplit memory feeSplit)
        internal
        pure
        returns (uint256)
    {
        return FullMath.mulDivRoundingUp(
            requestedNetOutput, FeeMath.BPS_BASE - feeSplit.lpFeeBps, FeeMath.BPS_BASE - feeSplit.totalFeeBps
        );
    }

    /// @dev Input the same request pays without a discount: the curve input of its grossed-up target plus
    ///      the LP fee on that input.
    function _undiscountedPath2Input(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        uint256 requestedNetOutput,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) internal view returns (uint256) {
        uint256 coreInput = _coreInputForExactOut(
            liquidity, preSqrtPriceX96, true, _path2Target(requestedNetOutput, feeSplit)
        );
        return coreInput + _inputLpFee(coreInput, feeSplit.lpFeeBps);
    }

    /// @dev One settled path-2 swap against the v4 curve: the pool moved the reduced target, the trader
    ///      received the request, and pays the reduced core input plus the LP fee of the undiscounted one.
    function _assertPath2Landing(Outcome memory outcome, uint256 requestedNetOutput, uint256 feeBps, uint256 discount)
        internal
        view
    {
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeBps);
        uint256 undiscountedTarget = _path2Target(requestedNetOutput, feeSplit);
        (uint128 liquidity,) = _poolState();
        uint256 undiscountedCoreInput =
            _coreInputForExactOut(liquidity, outcome.preSqrtPriceX96, outcome.zeroForOne, undiscountedTarget);
        uint256 undiscountedLpFee = _inputLpFee(undiscountedCoreInput, feeSplit.lpFeeBps);

        assertEq(outcome.grossOutput, undiscountedTarget - discount, "pool output = undiscounted target - discount");
        assertEq(outcome.traderOutputReceived, requestedNetOutput, "requested output delivered");
        assertEq(
            outcome.coreInput,
            _coreInputForExactOut(liquidity, outcome.preSqrtPriceX96, outcome.zeroForOne, outcome.grossOutput),
            "core input is the one of the reduced target"
        );
        assertEq(outcome.lpFeeCollected, undiscountedLpFee, "LP fee is the undiscounted one");
        assertEq(outcome.hookInputBalanceDelta, undiscountedLpFee, "the hook takes only that LP fee on the input leg");
        assertEq(
            outcome.traderInputPaid,
            outcome.coreInput + undiscountedLpFee,
            "input = actual core input + undiscounted LP fee"
        );
        assertLt(outcome.coreInput, undiscountedCoreInput, "the core swap is smaller than the undiscounted one");
    }

    function _expectedRebate(uint256 grossProtocolFee) internal pure returns (uint256) {
        return _expectedRebateFor(grossProtocolFee, REBATE_BPS);
    }

    function _expectedRebateFor(uint256 grossProtocolFee, uint256 rebateBps) internal pure returns (uint256) {
        return FullMath.mulDiv(grossProtocolFee, rebateBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
    }

    function _expectedDiscount(uint256 grossProtocolFee) internal pure returns (uint256) {
        return _expectedDiscountFor(grossProtocolFee, DISCOUNT_BPS);
    }

    function _expectedDiscountFor(uint256 grossProtocolFee, uint256 discountBps) internal pure returns (uint256) {
        return FullMath.mulDiv(grossProtocolFee, discountBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
    }

    /// @notice Reverts unless the undiscounted exact-in request is executable up to `limitX96`; otherwise
    ///         returns its gross protocol fee and core input target.
    /// @dev Quotes the request, derives its plan, and runs the hook's capacity check with the same shared
    ///      math the hook uses.
    function path1PlanExecutable(uint256 amount, uint160 limitX96)
        external
        view
        returns (uint256 grossProtocolFee, uint256 coreInputTarget)
    {
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -int256(amount), sqrtPriceLimitX96: limitX96});
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(params);
        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, true, OrdinarySwapMath.deriveFeeSplit(quote.feeBps)
        );
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            liquidity,
            preSqrtPriceX96,
            TickMath.getTickAtSqrtPrice(preSqrtPriceX96),
            true,
            params.amountSpecified,
            plan,
            OrdinarySwapMath.resolvePriceStop(liquidity, preSqrtPriceX96, true, limitX96)
        );
        return (quote.estimatedProtocolFeeAmount, plan.coreInputTarget);
    }

    function _path1PlanExecutable(uint256 amount, uint160 limitX96) internal returns (bool) {
        try this.path1PlanExecutable(amount, limitX96) returns (uint256 grossProtocolFee, uint256 coreInputTarget) {
            return grossProtocolFee > 0 && coreInputTarget > 0;
        } catch {
            return false;
        }
    }

    /// @dev Largest exact-in amount whose undiscounted request is executable up to `limitX96`. The capacity
    ///      check is monotone in the amount, so a binary search lands on the boundary.
    function _largestExecutableExactIn(uint160 limitX96, uint256 capacity) internal returns (uint256 amount) {
        uint256 low = capacity / 2;
        uint256 high = capacity * 2;
        assertTrue(_path1PlanExecutable(low, limitX96), "lower bound is executable");
        assertFalse(_path1PlanExecutable(high, limitX96), "upper bound is not executable");
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            if (_path1PlanExecutable(mid, limitX96)) {
                low = mid;
            } else {
                high = mid;
            }
        }
        return low;
    }

    /// @notice Entry used to capture a swap revert without aborting the test.
    function swapAndBubble(SwapParams calldata params, bytes calldata hookData) external {
        _swap(params, hookData);
    }

    /// @dev Runs one swap in an external self-call and unpacks the v4 wrapper around a hook-callback revert.
    function _captureSwapRevert(SwapParams memory params, bytes memory hookData)
        internal
        returns (bytes memory innerReason, bytes4 callbackSelector)
    {
        bool reverted;
        try this.swapAndBubble(params, hookData) {
            reverted = false;
        } catch (bytes memory wrapped) {
            reverted = true;
            assertEq(bytes4(wrapped), CustomRevert.WrappedError.selector, "hook-callback revert is wrapped");
            bytes memory body = new bytes(wrapped.length - 4);
            for (uint256 i = 0; i < body.length; i++) {
                body[i] = wrapped[i + 4];
            }
            (address target, bytes4 callback, bytes memory reason,) = abi.decode(body, (address, bytes4, bytes, bytes));
            assertEq(target, address(hook), "revert raised by the hook");
            innerReason = reason;
            callbackSelector = callback;
        }
        assertTrue(reverted, "swap must revert");
    }

    /// @notice Entry used to capture a swap revert on another pool of this hook without aborting the test.
    function swapAndBubbleOn(PoolKey calldata poolKey_, SwapParams calldata params, bytes calldata hookData) external {
        _swapOn(poolKey_, params, hookData);
    }

    function _swapOn(PoolKey memory poolKey_, SwapParams memory params, bytes memory hookData) internal {
        hook.beginAccountSession();
        integrator.swap(poolKey_, params, address(this), hookData);
        hook.endAccountSession();
    }

    /// @dev Same as `_captureSwapRevert`, for a swap on another pool of this hook.
    function _captureSwapRevertOn(PoolKey memory poolKey_, SwapParams memory params, bytes memory hookData)
        internal
        returns (bytes memory innerReason, bytes4 callbackSelector)
    {
        bool reverted;
        try this.swapAndBubbleOn(poolKey_, params, hookData) {
            reverted = false;
        } catch (bytes memory wrapped) {
            reverted = true;
            (innerReason, callbackSelector) = _unwrapHookRevert(wrapped);
        }
        assertTrue(reverted, "swap must revert");
    }

    /// @dev Unpacks the v4 wrapper around a hook-callback revert.
    /// @notice Token balances that yield the fund flow of one swap.
    /// @dev Read into one memory value before and after the swap: kept as separate locals they exceeded the
    ///      compiler's stack limit.
    struct Balances {
        /// @notice Fee-currency tokens held by the treasury and by the hook.
        uint256 treasuryFee;
        uint256 hookFee;
        /// @notice Input-currency tokens held by the hook.
        uint256 hookInput;
        /// @notice Pool currencies held by the trader before the swap, or what is left of them after.
        uint256 traderInput;
        uint256 traderOutput;
        /// @notice Pool currencies held by the PoolManager.
        uint256 poolInput;
        uint256 poolOutput;
    }

    /// @dev Swaps once as this contract and records the fund flow, the hook events, and the Registry call
    ///      counts.
    function _swapAndMeasure(SwapParams memory params, bytes memory hookData)
        internal
        returns (Outcome memory outcome)
    {
        return _swapAndMeasureAs(address(this), params, hookData);
    }

    function _readBalances(address principal, MockERC20 tokenIn, MockERC20 tokenOut, MockERC20 feeToken)
        internal
        view
        returns (Balances memory b)
    {
        b.treasuryFee = feeToken.balanceOf(treasury);
        b.hookFee = feeToken.balanceOf(address(hook));
        b.hookInput = tokenIn.balanceOf(address(hook));
        b.traderInput = tokenIn.balanceOf(principal);
        b.traderOutput = tokenOut.balanceOf(principal);
        b.poolInput = tokenIn.balanceOf(address(manager));
        b.poolOutput = tokenOut.balanceOf(address(manager));
    }

    /// @dev Swaps once as `principal` and records its fund flow, the hook events of this pool, and the
    ///      Registry call counts.
    function _swapAndMeasureAs(address principal, SwapParams memory params, bytes memory hookData)
        internal
        returns (Outcome memory outcome)
    {
        MockERC20 tokenIn = params.zeroForOne ? token0 : token1;
        MockERC20 tokenOut = params.zeroForOne ? token1 : token0;
        bool feeOnInput = hook.supportedProtocolFeeCurrencies(Currency.unwrap(_inputCurrency(params.zeroForOne)))
            || !hook.supportedProtocolFeeCurrencies(Currency.unwrap(_outputCurrency(params.zeroForOne)));
        Currency feeCurrency = feeOnInput ? _inputCurrency(params.zeroForOne) : _outputCurrency(params.zeroForOne);
        MockERC20 feeToken = MockERC20(Currency.unwrap(feeCurrency));

        // The PoolManager balances of both pool currencies yield the core input and the pool's gross output.
        Balances memory preBalances = _readBalances(principal, tokenIn, tokenOut, feeToken);
        (uint160 preSqrtPriceX96, int24 preTick,,) = manager.getSlot0(poolId);

        vm.recordLogs();
        _swapAs(principal, params, hookData);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Balances memory postBalances = _readBalances(principal, tokenIn, tokenOut, feeToken);

        outcome.feeCurrency = Currency.unwrap(feeCurrency);
        outcome.treasuryDelta = postBalances.treasuryFee - preBalances.treasuryFee;
        outcome.custodyAfter = hook.rebateCustodyOf(feeCurrency);
        assertTrue(postBalances.hookFee >= preBalances.hookFee, "hook fee balance never drops");
        outcome.hookFeeBalanceDelta = postBalances.hookFee - preBalances.hookFee;
        outcome.hookInputBalanceDelta = postBalances.hookInput - preBalances.hookInput;
        outcome.traderInputPaid = preBalances.traderInput - postBalances.traderInput;
        outcome.traderOutputReceived = postBalances.traderOutput - preBalances.traderOutput;
        outcome.coreInput = postBalances.poolInput - preBalances.poolInput;
        outcome.grossOutput = preBalances.poolOutput - postBalances.poolOutput;
        outcome.preSqrtPriceX96 = preSqrtPriceX96;
        outcome.preTick = preTick;
        outcome.zeroForOne = params.zeroForOne;
        (outcome.postSqrtPriceX96, outcome.postTick,,) = manager.getSlot0(poolId);
        (bytes memory protocolFeeData, uint256 protocolFeeCount) = _loggedHookEvent(logs, PROTOCOL_FEE_COLLECTED_TOPIC);
        (bytes memory lpFeeData, uint256 lpFeeCount) = _loggedHookEvent(logs, LP_FEE_COLLECTED_TOPIC);
        if (protocolFeeCount != 0) outcome.protocolFeeCollected = abi.decode(protocolFeeData, (uint256));
        outcome.protocolFeeCollectedCount = protocolFeeCount;
        if (lpFeeCount != 0) {
            (outcome.lpFeeCollected, outcome.lpFeePerShare) = abi.decode(lpFeeData, (uint256, uint256));
        }
        outcome.lpFeeCollectedCount = lpFeeCount;
        outcome.referredCalls = registry.referredSwapCallCount();
        outcome.firstSwapCalls = registry.firstSwapCallCount();
    }

    function _inputCurrency(bool zeroForOne) internal view returns (Currency) {
        return zeroForOne ? key.currency0 : key.currency1;
    }

    function _outputCurrency(bool zeroForOne) internal view returns (Currency) {
        return zeroForOne ? key.currency1 : key.currency0;
    }

    /// @dev Strips every v4 wrapper around a hook-callback revert. v4 wraps the hook's revert once; a swap
    ///      that re-enters through the Registry wraps that wrapper a second time.
    function _innermostReason(bytes memory reason) internal pure returns (bytes memory innermost) {
        innermost = reason;
        while (bytes4(innermost) == CustomRevert.WrappedError.selector) {
            bytes memory body = new bytes(innermost.length - 4);
            for (uint256 i = 0; i < body.length; i++) {
                body[i] = innermost[i + 4];
            }
            (,, innermost,) = abi.decode(body, (address, bytes4, bytes, bytes));
        }
    }

    /// @dev Data of the hook event carrying `topic` for this pool, and how many times the hook logged it.
    ///      Events of a swap nested on another pool are left out.
    function _loggedHookEvent(Vm.Log[] memory logs, bytes32 topic)
        internal
        view
        returns (bytes memory data, uint256 count)
    {
        bytes32 thisPool = bytes32(PoolId.unwrap(poolId));
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook) && logs[i].topics.length > 1 && logs[i].topics[0] == topic
                    && logs[i].topics[1] == thisPool
            ) {
                data = logs[i].data;
                count++;
            }
        }
    }
}
