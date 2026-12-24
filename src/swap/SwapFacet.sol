// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";

import {ISwapFacet} from "./interfaces/ISwapFacet.sol";
import {IDynamicFeeFacet} from "./interfaces/IDynamicFeeFacet.sol";
import {IMemeverseUniswapHook} from "./interfaces/IMemeverseUniswapHook.sol";
import {MemeversePoolKeyLib} from "./libraries/MemeversePoolKeyLib.sol";
import {MemeverseTransientState} from "./libraries/MemeverseTransientState.sol";
import {FeeMath} from "./libraries/FeeMath.sol";
import {OrdinarySwapMath} from "./libraries/OrdinarySwapMath.sol";
import {SafeCast} from "./libraries/SafeCast.sol";
import {SwapFeeMath} from "./libraries/SwapFeeMath.sol";
import {SwapGuardMath} from "./libraries/SwapGuardMath.sol";
import {UniswapLP} from "./tokens/UniswapLP.sol";
import {MemeverseSwapFeeBase} from "./MemeverseSwapFeeBase.sol";
import {IMemeverseReferralRegistry} from "../referral/interfaces/IMemeverseReferralRegistry.sol";

/// @title SwapFacet
/// @notice Diamond facet holding the Memeverse v4 hook callback logic, swap-fee split glue, and
///         LP per-share fee accounting.
/// @dev This facet is the delegatecall target for the v4 hook callbacks (`beforeSwap` / `afterSwap` /
///      `beforeInitialize` / `beforeAddLiquidity`) plus the swap-side fee helpers. The Router
///      (`MemeverseUniswapHookUpgradeable`) dispatches each callback by `_forwardCalldata`-ing into the matching
///      `*Logic` function; the facet then executes in the Router's (hook proxy) storage context, so
///      `address(this) == hook` and all storage reads/writes land in the shared hook namespace.
///      `onlyViaRouter` reverts on a direct CALL: under a direct CALL `address(this)` is the facet's own
///      address, which equals the facet's immutable `__self`, so the guard trips (under delegatecall
///      `address(this)` is the hook proxy, ≠ `__self`).
///
///      Storage layout frozen — see `IMemeverseHookStorage` (authoritative source).
///
///      Settlement swaps are initiated by the hook itself, so Uniswap v4 skips their beforeSwap and afterSwap
///      callbacks. Public swaps and callback-token reentrant swaps have non-hook callers and run this facet's
///      normal fee path. Referral rebates are taken into hook custody (`rebateCustody`) while the
///      per-referrer ledger is kept by the referral Registry, which this facet reports every public swap to
///      (`onFirstSwap` until the cache holds the principal's trade clock, then `onReferredSwap` once per
///      swap that has a referrer). The referrer of a swap is the address its hook data carries when that
///      address is valid, otherwise the principal's bound referrer. The referral discount is never
///      collected: the hook takes only `P − discount` of the
///      gross protocol fee and the trader's side follows from the shared settlement math
///      (`OrdinarySwapMath.deriveSettlementPlan` / `deriveFinalSettlement`). On every path the trader's
///      requested side is unchanged and the LP fee is the one the same request pays without a discount.
///      Dynamic-fee quotes and realized-state updates delegate to `DynamicFeeFacet`; `address(this)` remains
///      the hook proxy and that state is keyed by `PoolId` and `trader` in the shared namespace.
// solhint-disable-next-line gas-small-strings
contract SwapFacet layout at erc7201("outrun.storage.MemeverseUniswapHook")
    is
    MemeverseSwapFeeBase,
    ISwapFacet,
    ImmutableState
{
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;

    // Reuse the existing transient fee word so afterSwap can recover the fee side without another storage lookup.
    uint256 internal constant SWAP_CONTEXT_PROTOCOL_FEE_ON_INPUT_FLAG = 1 << 255;
    /// @dev Version tag for the versioned `hookData` referral envelope (`uint8(1) || bytes20(referrer) [|| trailing]`).
    uint8 internal constant REFERRAL_HOOK_DATA_VERSION = 1;

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @param poolManager_ PoolManager shared with the hook (bound as immutable implementation bytecode state).
    ///      Trailing underscore resolves the clash with the inherited `ImmutableState.poolManager` immutable.
    constructor(IPoolManager poolManager_) ImmutableState(poolManager_) {
        if (address(poolManager_) == address(0)) revert ZeroAddress();
    }

    /// @notice Reverts when a currency pair includes native (zero-address) currency.
    modifier erc20Pair(Currency currency0, Currency currency1) {
        SwapGuardMath.revertIfNativeCurrencyUnsupported(currency0, currency1);
        _;
    }

    // -----------------------------------------------------------------
    // v4 hook callback logic entries
    // -----------------------------------------------------------------

    /// @inheritdoc ISwapFacet
    /// @dev Only swaps whose caller differs from the hook reach this callback (see the contract-level dev note
    ///      on v4 skipping hook self-call swap callbacks). It also drives the referral step for the two fee
    ///      paths whose protocol fee is fixed before the core swap (see `_settleReferralFee`).
    function beforeSwapLogic(address, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        override
        onlyViaRouter
        erc20Pair(key.currency0, key.currency1)
        returns (bytes4 selector, BeforeSwapDelta delta, uint24 lpFeeBps)
    {
        PoolId poolId = key.toId();
        // Execution identity comes ONLY from the hook-captured active session principal; there is no
        // transaction-origin, Router, or hookData fallback. A swap reaching this callback without an active session
        // is rejected before any fee work runs. `principal` is the dynamic-fee address-batch key for this
        // swap and is pushed into the matching swap context for the afterSwap principal check.
        address principal = MemeverseTransientState.activePrincipal();
        if (principal == address(0)) revert IMemeverseUniswapHook.AccountSessionNotActive();
        _revertIfPublicSwapBlocked(poolId);
        // Run the public-swap business gate before acquiring the per-pool lifecycle lock. The lock then
        // covers the complete beforeSwap → pool swap → afterSwap window, preventing callback tokens from
        // reentering this pool and advancing dynamicFeeState against the outer swap's fee snapshot.
        if (MemeverseTransientState.acquireSwapLifecycleLock(poolId)) {
            revert IMemeverseUniswapHook.SwapLifecycleReentrant();
        }
        // The fee currency selection decides which two paths settle referral in beforeSwap; resolve it
        // first so the first-swap resolver knows whether this callback will use its decoded hint.
        SwapFeeMath.SwapFeeContext memory ctx = _resolveSwapFeeContext(key, params.zeroForOne);
        bool feeKnownInBeforeSwap = params.amountSpecified < 0 ? ctx.protocolFeeOnInput : !ctx.protocolFeeOnInput;
        // Referral binding: the principal's first public swap asks the Registry to start its trade clock and
        // to bind the referrer address carried in hookData; once the cache holds that clock, every later swap
        // only reads it, and its own address is settled per swap below. Runs inside the lifecycle lock, so a
        // Registry that re-enters this pool's swap is rejected as reentrant. When this callback settles in
        // beforeSwap, the returned cache snapshot and decoded hint are reused below so neither the mapping
        // slot nor hookData is touched twice.
        (bool referralResolved, address cachedReferrer, address referrerHint) =
            _resolveFirstSwap(principal, hookData, feeKnownInBeforeSwap);
        uint128 liquidity = poolManager.getLiquidity(poolId);
        uint256 effectiveSupply = _activeLpSupplyForSwap(poolId, liquidity);
        (uint160 preSqrtPriceX96, int24 preTick,,) = poolManager.getSlot0(poolId);

        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(liquidity, preSqrtPriceX96, params.zeroForOne, params.sqrtPriceLimitX96);

        // Fee selection uses the original request curve exactly once. The fee leg and price limit are
        // carried for settlement/quote geometry but are not inputs to DynamicFeeMath.selectDynamicFee.
        uint256 dynamicFeeBps = _prepareSwapFee(
            IDynamicFeeFacet.PrepareSwapFeeParams({
                poolId: poolId,
                zeroForOne: params.zeroForOne,
                amountSpecified: params.amountSpecified,
                trader: principal,
                preSqrtPriceX96: preSqrtPriceX96,
                liquidity: liquidity,
                protocolFeeOnInput: ctx.protocolFeeOnInput,
                sqrtPriceLimitX96: params.sqrtPriceLimitX96
            })
        );
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(dynamicFeeBps);
        OrdinarySwapMath.SettlementPlan memory settlementPlan =
            OrdinarySwapMath.deriveSettlementPlan(params.amountSpecified, ctx.protocolFeeOnInput, feeSplit);

        // v4 splits every swap into a "specified" side (the leg the caller names: input for exact-in, output
        // for exact-out) and an "unspecified" side (the opposite leg). `BeforeSwapDelta` packs the hook's
        // adjustment of each side as (specified | unspecified); this hook adjusts only the specified side, and
        // the same positive value means opposite things on the two request paths:
        //   exact-in:  `gross input - core input target` > 0 SHRINKS the input the pool core swaps, withholding
        //              the input-side fee that `_collectKnownInputFees` takes in the branch below;
        //   exact-out: `core output target - requested net output` > 0 ENLARGES the output the pool core must
        //              deliver, reserving the output-side fee that afterSwap collects.
        // The credit is what keeps the hook's transient PoolManager delta at zero despite the fee takes: takes
        // debit the hook and this credit offsets them, so a flipped direction here would desynchronize the two
        // and fail unlock settlement (or leak fees). Zero total fee therefore returns ZERO_DELTA.
        uint256 specifiedDeltaAmount;
        if (params.amountSpecified < 0) {
            specifiedDeltaAmount =
                OrdinarySwapMath._absoluteExactInput(params.amountSpecified) - settlementPlan.coreInputTarget;
        } else {
            specifiedDeltaAmount = settlementPlan.coreOutputTarget - uint256(params.amountSpecified);
        }

        // Referral split: the Registry is asked exactly once per swap, in the callback that first knows the
        // gross protocol fee P. The undiscounted plan already fixes P on two paths, so both are asked here:
        //   exact-in, fee on input:   P = the protocol fee withheld from the input (knownProtocolInputFee);
        //   exact-out, fee on output: P = the output-side reservation just computed (specifiedDeltaAmount).
        // The other two paths only learn P after the core swap and ask in `afterSwapLogic`. Whatever is
        // fetched here rides the swap context, so afterSwap reads it instead of asking the Registry again.
        // Every call passes the swap's own referrer address: a swap with no referrer at all (the principal
        // is unbound in the cache and the address is missing or invalid) yields (0, 0) without a Registry
        // call.
        uint256 rebate = 0;
        uint256 discount = 0;
        if (feeKnownInBeforeSwap && referralResolved) {
            (rebate, discount) = _settleReferralFee(
                principal,
                cachedReferrer,
                referrerHint,
                params.amountSpecified < 0 ? ctx.currencyIn : ctx.currencyOut,
                params.amountSpecified < 0 ? settlementPlan.knownProtocolInputFee : specifiedDeltaAmount
            );
            if (discount != 0) {
                // Both paths fold the discount into the plan: an exact-in / fee-on-input swap moves it inside
                // the trader's input, an exact-out / fee-on-output swap moves a smaller output target.
                settlementPlan = OrdinarySwapMath.applyDiscount(
                    settlementPlan, params.amountSpecified, ctx.protocolFeeOnInput, discount
                );
            }
        }
        // Runs on the discounted core input target of an exact-in swap and on the undiscounted core output
        // target of an exact-out one, stepping word-by-word across the full-range tick bitmap exactly like the
        // v4 pool core. With a discount, an exact-in request close to the capacity limit reverts here although
        // the same request is executable without one. An exact-out request keeps, at this gate, the exact
        // executability it has without a discount: the pool is asked for a smaller target than the one gated
        // here only when the protocol fee is on the output, and because this gate mirrors the core's word-edge
        // stepping, any undiscounted target that does not fit is rejected here before the core swap runs.
        // The settled swap is still held to the undiscounted numbers: afterSwap checks the undiscounted user
        // input for representability and, for a discounted exact-out request with the fee on the output, replays
        // the undiscounted target with the same word-stepping math and price limit to price the LP fee.
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            liquidity, preSqrtPriceX96, preTick, params.zeroForOne, params.amountSpecified, settlementPlan, priceStop
        );

        // Representability is decided on the same two numbers, so a discount cannot move an exact-out request
        // across the limit either: the discounted core input target of an exact-in swap, the undiscounted core
        // output target of an exact-out one.
        uint256 gatedCoreTarget =
            params.amountSpecified < 0 ? settlementPlan.coreInputTarget : settlementPlan.coreOutputTarget;
        _revertIfBeforeSwapAmountsAreNotRepresentable(params.amountSpecified, gatedCoreTarget);

        // Discount landing on the hook's specified-side reservation. Exact-in / fee-on-input: the reservation
        // shrinks by the discount because the core input target grew by it (the trader's gross input is
        // unchanged). Exact-out / fee-on-output: the plan's reservation is the gross protocol fee, so the hook
        // keeps `P − discount` and the pool is asked for the requested output plus only that.
        specifiedDeltaAmount -= settlementPlan.discount;

        // The target the pool has to fill. afterSwap re-derives it and compares it with the filled amounts.
        uint256 coreTarget =
            OrdinarySwapMath.poolExecutionTarget(params.amountSpecified, ctx.protocolFeeOnInput, settlementPlan);

        MemeverseTransientState.pushSwapContextWithReferral(
            poolId,
            principal,
            _encodeSwapContextFee(dynamicFeeBps, ctx.protocolFeeOnInput),
            preSqrtPriceX96,
            coreTarget,
            rebate,
            discount
        );

        if (params.amountSpecified < 0) {
            _collectKnownInputFees(poolId, ctx, settlementPlan, effectiveSupply, rebate, discount);
        }
        // The third return value is the v4 lpFeeOverride candidate: both returns pass plain 0 with no override
        // flag set, so v4 keeps the pool's stored LP fee (zero for these dynamic-fee pools); every fee priced
        // in this callback rides the hook delta, never the v4 core swap fee.
        if (specifiedDeltaAmount == 0) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(specifiedDeltaAmount.toInt128(), int128(0)), 0);
    }

    /// @inheritdoc ISwapFacet
    /// @dev Every invocation consumes a context created by the matching `beforeSwapLogic` call; settlement
    ///      self-calls never reach this callback (see the contract-level dev note). `hookData` is read only
    ///      on the two paths whose protocol fee is known after the core swap: they settle the referral
    ///      split with the swap's referrer address, the same bytes `beforeSwapLogic` decodes. On the two
    ///      other paths the referral amounts decided in beforeSwap arrive through the swap context.
    function afterSwapLogic(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) external override onlyViaRouter returns (bytes4 selector, int128 unspecifiedDelta) {
        // Compute the poolId once here and reuse it inside `_afterSwapLifecycleLogic` to avoid the
        // duplicate `key.toId()` keccak that occurred when a `releaseSwapLifecycleLock` modifier and
        // the body each derived it independently (viaIR does not CSE across that boundary).
        PoolId poolId = key.toId();
        (selector, unspecifiedDelta) = _afterSwapLifecycleLogic(poolId, key, params, delta, hookData);
        // Single release point: reached on every normal return from the helper. If the helper reverts,
        // execution unwinds before this line, so the lock is not released here; transient storage auto-clears
        // at tx end so no stale lock persists (same semantics as the former modifier, which also released
        // only after a normal `_;` return).
        MemeverseTransientState.releaseSwapLifecycleLock(poolId);
    }

    /// @dev Body helper for the external `afterSwapLogic`. Accepts the already-derived `poolId` as the first
    ///      argument so the poolId keccak is computed exactly once per swap (by the external wrapper) rather
    ///      than once by a release modifier and again in the body. `hookData` is the swap's hook data as
    ///      forwarded by PoolManager: it is decoded only where the referral split is settled. The
    ///      lifecycle-lock release is intentionally NOT performed here: it lives in the external wrapper so
    ///      a single release covers all return paths.
    function _afterSwapLifecycleLogic(
        PoolId poolId,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal returns (bytes4 selector, int128 unspecifiedDelta) {
        // Execution identity is validated by `_loadAndValidateSwapContext`, which also consumes the matching
        // beforeSwap context and returns it for the fee/settlement math below.
        MemeverseTransientState.SwapContext memory context = _loadAndValidateSwapContext(poolId);

        uint256 encodedFeeBps = context.encodedFeeBps;
        uint256 feeBps = _decodeSwapContextFee(encodedFeeBps);
        bool protocolFeeOnInput = _swapContextProtocolFeeOnInput(encodedFeeBps);
        (uint160 postSqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeBps);
        // Re-derived with the discount beforeSwap decided, then reduced to the target that was handed to the
        // pool: an exact-in / fee-on-input swap rediscovers the core input target that grew by the discount,
        // an exact-out / fee-on-output swap the core output target that shrank by it. Zero on the two paths
        // that only ask the Registry further below.
        OrdinarySwapMath.SettlementPlan memory settlementPlan = OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, protocolFeeOnInput, feeSplit, context.discount
        );
        OrdinarySwapMath.CurveResult memory actualCurve =
            _validateCoreFill(params, delta, postSqrtPriceX96, context.coreTarget, protocolFeeOnInput, settlementPlan);

        // User input of an exact-output request before the referral discount, the number the final
        // representability gate bounds so a discount cannot move a request across the int128 limit. With the
        // fee on the output and a discount, the pool moved a smaller target than the undiscounted plan, so the
        // core input it moved cannot price the LP fee. That fee has to equal the one the same request pays
        // without a discount, which is defined on the curve input of the undiscounted target (the hook takes it
        // below and the trader pays it on top of the actual core input). With the fee on the input the core
        // swap is unchanged by the discount and the pre-discount user input is the actual core input plus the
        // undiscounted total input fee.
        uint256 undiscountedUserInput = 0;
        if (params.amountSpecified > 0 && !protocolFeeOnInput && context.discount != 0) {
            // Liquidity is read after the swap, and the pre-swap price comes from the swap context. They
            // describe the curve the swap started on: a pool of this hook holds a single full-range position
            // added by the hook itself, and the swap never reaches its ticks, so the active liquidity is the
            // same before and after the swap. The undiscounted input is replayed word-by-word up to the
            // caller's clamped price limit exactly like the v4 pool core, so the LP fee matches the
            // undiscounted swap wei for wei across word edges and at exact internal price limits.
            uint128 liquidity = poolManager.getLiquidity(poolId);
            uint256 undiscountedCoreInput = OrdinarySwapMath.seedUndiscountedExactOutLpFee(
                settlementPlan,
                liquidity,
                context.preSqrtPriceX96,
                params.zeroForOne,
                params.sqrtPriceLimitX96,
                feeSplit.lpFeeBps
            );
            undiscountedUserInput = undiscountedCoreInput + settlementPlan.knownLpInputFee;
        }
        OrdinarySwapMath.FinalSettlement memory finalSettlement = OrdinarySwapMath.deriveFinalSettlement(
            params.amountSpecified, protocolFeeOnInput, feeSplit, settlementPlan, actualCurve
        );
        if (params.amountSpecified > 0 && protocolFeeOnInput) {
            // Full-fee exact-out requests are rejected during plan derivation, before a swap context exists, so
            // the total fee is below 100% here. This exact-out fee-on-input path settles no discount in
            // beforeSwap, so the initial settlement's userInput is the pre-discount input (core input plus
            // undiscounted total input fee) the representability gate below bounds; only the discount landing
            // below shrinks it.
            undiscountedUserInput = finalSettlement.userInput;
        }
        (Currency currencyIn, Currency currencyOut) = SwapFeeMath.swapCurrencies(key, params.zeroForOne);
        uint256 rebate = context.rebate;
        uint256 discount = context.discount;
        // Output-side protocol fee on exact-in and input-side protocol fee on exact-out: P depends on the
        // realized core swap, so this is the first callback that knows it and the only place the Registry is
        // asked for these paths. The cache is read once: a resolved cache passes its bound referrer and the
        // swap-carried hookData address, while an unresolved cache yields zero referral amounts without a
        // Registry call. The settlement computed just above carries the undiscounted P; the answer's
        // discount is then landed by the shared math on the trader's side. The other two paths read both
        // amounts from the swap context and never query the Registry again.
        bool feeKnownInAfterSwap = params.amountSpecified < 0 ? !protocolFeeOnInput : protocolFeeOnInput;
        if (feeKnownInAfterSwap) {
            ReferralCache storage cache = _memeverseUniswapHookStorage.referralCache[context.principal];
            if (!cache.resolved) {
                rebate = 0;
                discount = 0;
            } else {
                (rebate, discount) = _settleReferralFee(
                    context.principal,
                    cache.referrer,
                    _decodeReferrer(hookData),
                    protocolFeeOnInput ? currencyIn : currencyOut,
                    finalSettlement.protocolFee
                );
            }
            if (discount != 0) {
                // Land the discount on the already-derived settlement without re-running the full derivation.
                finalSettlement = OrdinarySwapMath.applyDiscount(
                    finalSettlement, params.amountSpecified, protocolFeeOnInput, discount
                );
            }
        }
        // A positive unspecifiedDelta credits the hook this swap's fee share on the unspecified leg — the
        // output-side protocol fee for exact-in, the input-side fee for exact-out — matching the fee takes
        // this callback performs (directly below / via `_collectProtocolFee`). Together with the beforeSwap
        // specified credit (which reserves the exact-out output-side protocol fee), every take is offset by an
        // equal credit, so the hook's net delta vs the PoolManager settles back to zero at unlock settlement.
        // Both credits are net of the referral rebate and discount, exactly like the takes they fund.
        uint256 unspecifiedDeltaAmount = params.amountSpecified < 0
            ? actualCurve.coreGrossOutput - finalSettlement.userNetOutput
            : finalSettlement.userInput - actualCurve.coreInput;
        // Check before the cast: an out-of-range amount must revert with `AmountNotRepresentable`,
        // not a generic `SafeCastOverflow` (mirrors the check-then-cast order in `beforeSwapLogic`).
        _revertIfFinalUserAmountsAreNotRepresentable(finalSettlement, undiscountedUserInput);
        int128 callbackDelta = unspecifiedDeltaAmount.toInt128();

        // History advances only after actual core deltas pass the complete-fill and callback-bound checks.
        // The Registry call above precedes it on purpose: both belong to the same atomic swap, and the
        // per-pool lifecycle lock is held across that call, so a reentrant same-pool swap is rejected.
        _updateAfterSwap(
            IDynamicFeeFacet.UpdateAfterSwapParams({
                poolId: poolId,
                delta: delta,
                trader: context.principal,
                preSqrtPriceX96: context.preSqrtPriceX96,
                postSqrtPriceX96: actualCurve.postSqrtPriceX96
            })
        );

        uint256 protocolFee = finalSettlement.protocolFee;
        if (params.amountSpecified < 0) {
            if (!protocolFeeOnInput) {
                _collectProtocolFee(poolId, currencyOut, protocolFee, rebate, discount);
            }
            return (IHooks.afterSwap.selector, callbackDelta);
        }

        uint256 effectiveSupply = _memeverseUniswapHookStorage.cachedLpTotalSupply[poolId];
        if (finalSettlement.lpFee > 0) {
            _collectLpFee(poolId, currencyIn, params.zeroForOne, finalSettlement.lpFee, effectiveSupply);
        }
        _collectProtocolFee(poolId, protocolFeeOnInput ? currencyIn : currencyOut, protocolFee, rebate, discount);
        return (IHooks.afterSwap.selector, callbackDelta);
    }

    /// @dev Loads and validates the beforeSwap context for this afterSwap. Requires an active session whose
    ///      principal matches the consumed context's principal. A missing context (no matching beforeSwap,
    ///      wrong pool, or a zero-principal push) reverts ContextMissing; a principal mismatch (session
    ///      changed between beforeSwap and afterSwap — impossible inside one atomic account frame) reverts
    ///      PrincipalMismatch. Returns the validated context for the caller's fee/settlement math.
    function _loadAndValidateSwapContext(PoolId poolId)
        internal
        returns (MemeverseTransientState.SwapContext memory context)
    {
        address activePrincipal = MemeverseTransientState.activePrincipal();
        if (activePrincipal == address(0)) revert IMemeverseUniswapHook.AccountSessionNotActive();

        context = MemeverseTransientState.consumeCurrentSwapContext(poolId);
        if (context.principal == address(0)) revert IMemeverseUniswapHook.AccountSessionContextMissing();
        if (context.principal != activePrincipal) {
            revert IMemeverseUniswapHook.AccountSessionPrincipalMismatch(context.principal, activePrincipal);
        }
    }

    /// @inheritdoc ISwapFacet
    /// @dev Validates tick spacing, the dynamic-fee flag, the configured pool initializer as `sender`,
    ///      and the one-time price authorization; then clones the LP token implementation and records the
    ///      pool launch timestamp and immutable fee mode. Reads/writes the
    ///      shared hook storage (`poolInfo`, `poolLaunchTimestamp`, `poolInitializationAuth`,
    ///      `poolDynamicFeeDisabled`, `lpTokenImplementation`) via delegatecall.
    function beforeInitializeLogic(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        external
        override
        onlyViaRouter
        erc20Pair(key.currency0, key.currency1)
        returns (bytes4 selector)
    {
        // OrdinarySwapMath's pure tick-bitmap word-stepping relies on this fixed tick-spacing invariant.
        if (key.tickSpacing != MemeversePoolKeyLib.DEFAULT_TICK_SPACING) {
            revert IMemeverseUniswapHook.TickSpacingNotDefault();
        }
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert IMemeverseUniswapHook.FeeMustBeDynamic();

        PoolId poolId = key.toId();

        if (sender != _memeverseUniswapHookStorage.poolInitializer) {
            revert IMemeverseUniswapHook.UnauthorizedPoolInitializer();
        }

        PoolInitializationAuth memory auth = _memeverseUniswapHookStorage.poolInitializationAuth[poolId];
        if (!auth.active) revert IMemeverseUniswapHook.UnauthorizedPoolInitialization();
        if (auth.startPriceX96 != sqrtPriceX96) revert IMemeverseUniswapHook.InvalidInitialPrice();
        // Persist the pool's fee mode before consuming the one-time auth; `auth` is a memory copy, so the
        // flag remains readable after the storage delete below. No setter exists for this mapping entry,
        // which makes the fee mode immutable for the pool's whole lifetime.
        _memeverseUniswapHookStorage.poolDynamicFeeDisabled[poolId] = auth.baseFeeOnly;
        delete _memeverseUniswapHookStorage.poolInitializationAuth[poolId];

        address liquidityToken = Clones.clone(_memeverseUniswapHookStorage.lpTokenImplementation);
        // Initialize immediately so the clone cannot be claimed and LP mint/burn authority stays with this hook.
        UniswapLP(liquidityToken).initialize("Memeverse LP", "MLP", 18, poolId, address(this));

        _memeverseUniswapHookStorage.poolInfo[poolId].liquidityToken = liquidityToken;
        _memeverseUniswapHookStorage.poolLaunchTimestamp[poolId] = uint40(block.timestamp);

        emit IMemeverseUniswapHook.PoolInitialized(
            poolId, liquidityToken, key.currency0, key.currency1, auth.baseFeeOnly
        );

        return IHooks.beforeInitialize.selector;
    }

    /// @inheritdoc ISwapFacet
    /// @dev Restricts add-liquidity modifications to calls originating from the hook itself. The Router's
    ///      liquidity entries `unlock` into PoolManager, which calls the hook with `sender == address(this)`.
    function beforeAddLiquidityLogic(address sender, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        override
        onlyViaRouter
        returns (bytes4 selector)
    {
        // OrdinarySwapMath's pure tick-bitmap word-stepping relies on this single full-range position invariant.
        if (sender != address(this)) revert IMemeverseUniswapHook.SenderMustBeHook();
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @notice External wrapper exposing the per-share snapshot logic to the Router.
    /// @dev Reached by two Router paths: the external `updateUserSnapshot` entry (LP-token transfer hook)
    ///      via `_forwardCalldata` (selector swap), and the liquidity entries via `_facetDelegatecall`
    ///      (`_updateUserSnapshotViaFacet`). The body delegates to the `internal` helper below so the
    ///      accounting stays in one place; a direct CALL still trips `onlyViaRouter`.
    function updateUserSnapshotLogic(PoolId id, address user) external override onlyViaRouter {
        _updateUserSnapshot(id, user);
    }

    // -----------------------------------------------------------------
    // Internal state-changing helpers
    // -----------------------------------------------------------------

    /// @dev Exact-input fees known before the core swap keep the existing LP-fee merged-take optimization:
    ///      when both input-side fees are due and LP shares exist, the LP fee and the rebate custody are
    ///      pulled in a single take. `rebate` is the part of the protocol fee credited to the referrer and
    ///      `discount` the part the trader keeps (both 0 for a swap without a referrer); `_settleReferralFee`
    ///      guarantees their sum does not exceed the protocol fee. The plan's fees are the undiscounted ones,
    ///      and the discount was already left inside the core input.
    // reentrancy-no-eth: the poolManager.take in _collectKnownInputFees does not invoke a v4 hook callback (see _settleProtocolFee @dev); reachable only inside the per-pool acquireSwapLifecycleLock window (acquired in beforeSwapLogic), so a reentrant same-pool swap reverts SwapLifecycleReentrant. Effects (_accrueLpFee/_settleProtocolFee) precede the take (strict CEI).
    // reentrancy-events: same window — in the merged path `LPFeeCollected` is emitted by `_accrueLpFee` before the take, while `ProtocolFeeCollected` is emitted after it (it needs the `treasury_` return value). The take runs inside the per-pool acquireSwapLifecycleLock window, so the event-after-external-call ordering poses no reentrancy risk.
    // Two stacked next-line directives are NOT honored by slither (only the last one before the line
    // applies), so both detectors are suppressed in a single comma-separated directive below.
    // slither-disable-next-line reentrancy-no-eth,reentrancy-events
    function _collectKnownInputFees(
        PoolId poolId,
        SwapFeeMath.SwapFeeContext memory ctx,
        OrdinarySwapMath.SettlementPlan memory settlementPlan,
        uint256 effectiveSupply,
        uint256 rebate,
        uint256 discount
    ) internal {
        uint256 lpFee = settlementPlan.knownLpInputFee;
        uint256 protocolFee = settlementPlan.knownProtocolInputFee;
        if (lpFee > 0 && protocolFee > 0 && effectiveSupply != 0) {
            _accrueLpFee(poolId, ctx.currencyIn, ctx.inputIsCurrency0, lpFee, effectiveSupply);
            (uint256 toTreasury, address treasury_) = _settleProtocolFee(ctx.currencyIn, protocolFee, rebate, discount);
            // One take funds both the LP fee and the rebate custody: same currency, same recipient.
            poolManager.take(ctx.currencyIn, address(this), lpFee + rebate);
            _emitProtocolFeeCollected(poolId, ctx.currencyIn, treasury_, toTreasury);
            return;
        }

        if (lpFee > 0) _collectLpFee(poolId, ctx.currencyIn, ctx.inputIsCurrency0, lpFee, effectiveSupply);
        if (protocolFee > 0) _collectProtocolFee(poolId, ctx.currencyIn, protocolFee, rebate, discount);
    }

    /// @dev Resolves the referral cache of `principal` on the first public swap that is answered with a trade
    ///      clock. The hook asks the Registry (`onFirstSwap`), which starts the referral trade clock and binds
    ///      the hookData referrer address when the principal is not bound yet, then mirrors the Registry's
    ///      answer into the cache. Once the cache is resolved, later swaps read it only. This first swap is
    ///      the only one on which the address can bind: an address carried by any later swap attributes
    ///      that swap alone, at settlement, and never reaches the cache.
    ///      An abnormal answer never reverts the swap:
    ///      - a zero trade clock means the Registry recorded no first trade. Nothing is cached: the entry
    ///        keeps its default (referrer zero, unresolved), so this swap has no referral economics and the
    ///        next swap asks again. Every writer sets a referrer only together with `resolved`, which is what
    ///        makes "unresolved" equal to "unbound" here;
    ///      - a referrer equal to the principal is stored as unbound (zero referrer), so the principal's
    ///        swaps without a valid address of their own never call `onReferredSwap`.
    ///      Runs inside the per-pool swap-lifecycle lock: a Registry that re-enters this pool's swap during
    ///      `onFirstSwap` reverts `SwapLifecycleReentrant` before it can observe the not-yet-written cache,
    ///      and a swap that reverts later rolls the cache write back with it.
    ///      Returns `resolved` (whether the cache holds a trade clock), `cachedReferrer` (the cached
    ///      referrer, zero when unbound) and `referrerHint` (the decoded hookData address), letting a
    ///      beforeSwap settlement settle from the snapshot without re-reading the mapping slot or decoding
    ///      hookData again. An unresolved cache always decodes hookData once for `onFirstSwap` and returns
    ///      that same hint; an already-resolved cache decodes it only when `needReferrerHint` says this
    ///      callback settles in beforeSwap.
    function _resolveFirstSwap(address principal, bytes calldata hookData, bool needReferrerHint)
        internal
        returns (bool resolved, address cachedReferrer, address referrerHint)
    {
        ReferralCache storage cache = _memeverseUniswapHookStorage.referralCache[principal];
        if (cache.resolved) {
            if (needReferrerHint) referrerHint = _decodeReferrer(hookData);
            return (true, cache.referrer, referrerHint);
        }
        referrerHint = _decodeReferrer(hookData);
        IMemeverseReferralRegistry registry = IMemeverseReferralRegistry(_memeverseUniswapHookStorage.referralRegistry);
        // The cache write must follow the call: it mirrors the Registry's answer. The Registry is a
        // protocol-deployed contract and the swap-lifecycle lock is held across the call (see @dev).
        // forge-lint: disable-next-line(reentrancy-no-eth)
        (address referrer, uint64 firstTradeAt) = registry.onFirstSwap(principal, referrerHint);
        if (firstTradeAt == 0) return (false, address(0), referrerHint);
        cachedReferrer = referrer == principal ? address(0) : referrer;
        cache.referrer = cachedReferrer;
        cache.firstTradeAt = firstTradeAt;
        cache.resolved = true;
        resolved = true;
    }

    /// @dev Accounts the swap with the Registry and validates what it returns. Every swap settles at most
    ///      once, from the callback that first knows `protocolFee` (P, the pre-discount gross protocol fee):
    ///      beforeSwap when the plan already fixes it (input-side exact-in, output-side exact-out), afterSwap
    ///      otherwise. Callers pass the cache state they already read from `referralCache[principal]`:
    ///      `cachedReferrer` is the cache's referrer (zero when unbound) and `referrerHint` the swap-carried
    ///      address; an unresolved cache is skipped by the callers and yields zero referral amounts without
    ///      a Registry call.
    ///      The referrer of the swap is `referrerHint` when it is valid, otherwise `cachedReferrer`. A valid
    ///      address is non-zero and is not the principal; the Registry is asked only when the swap is left
    ///      with a referrer:
    ///      - a resolved but unbound cache is asked only when the swap carries a valid address, which
    ///        attributes this swap alone and never changes the cache;
    ///      - a bound cache is always asked, even when the swap carries no valid address, for P == 0, or on
    ///        a pool whose fee currency is not eligible: the Registry decides by its own activity threshold
    ///        and returns zero where no referral economics apply.
    ///      Fail-closed guards on the answer: rebate plus discount can never exceed P (the treasury share must
    ///      stay non-negative), and a non-zero amount is accepted only in a currency registered as a
    ///      protocol-fee currency. The discount is never transferred: the hook keeps `P − discount` and the
    ///      trader's side follows from the shared settlement math (see `OrdinarySwapMath.deriveSettlementPlan`).
    function _settleReferralFee(
        address principal,
        address cachedReferrer,
        address referrerHint,
        Currency feeCurrency,
        uint256 protocolFee
    ) internal returns (uint256 rebate, uint256 discount) {
        // The trader's own address is no address: the swap then falls back to the bound referrer, if any.
        if (referrerHint == principal) referrerHint = address(0);
        if (cachedReferrer == address(0) && referrerHint == address(0)) return (0, 0);
        IMemeverseReferralRegistry registry = IMemeverseReferralRegistry(_memeverseUniswapHookStorage.referralRegistry);
        // Registry accounting first, then the takes (see `_collectProtocolFee`): the rebate amount that funds
        // the custody credit comes from this answer, and a Registry re-entry cannot see a custody counter
        // that includes a rebate which is not accrued yet.
        // forge-lint: disable-next-line(reentrancy-no-eth)
        (rebate, discount) = registry.onReferredSwap(principal, referrerHint, Currency.unwrap(feeCurrency), protocolFee);
        // Conservation guard lives in SwapGuardMath so the quote path cannot drift from execution.
        SwapGuardMath.revertIfReferralAmountsExceedProtocolFee(rebate, discount, protocolFee);
        if ((rebate != 0 || discount != 0) && !_isProtocolFeeCurrencySupported(feeCurrency)) {
            revert IMemeverseUniswapHook.ReferralCurrencyNotSupported(Currency.unwrap(feeCurrency));
        }
    }

    /// @dev Treasury take + rebate custody credit, WITHOUT the rebate take and WITHOUT the
    ///      `ProtocolFeeCollected` emit. Each caller owns its rebate take — `_collectProtocolFee` takes the
    ///      rebate separately, the beforeSwap merged path folds it into the LP-fee take — and emits
    ///      `ProtocolFeeCollected` afterwards, so the event always follows the interactions that fund it.
    ///      `discount` is the part of the protocol fee the trader keeps: it is simply not taken, so only
    ///      `protocolFeeAmount − rebate − discount` reaches the treasury.
    ///      This helper is strict CEI: the custody credit (`rebateCustody += rebate`) precedes the treasury
    ///      take (`_takeToTreasury` → `PoolManager.take`). `PoolManager.take` does not invoke a v4 hook
    ///      callback, but it does execute the ERC20 currency's `transfer` code. Safety still relies on
    ///      standard ERC20 fee currencies, a passive treasury, and atomic rollback if any interaction reverts.
    ///      `rebate + discount <= protocolFeeAmount` is enforced by `_settleReferralFee`, so the subtractions
    ///      cannot underflow.
    function _settleProtocolFee(Currency feeCurrency, uint256 protocolFeeAmount, uint256 rebate, uint256 discount)
        internal
        returns (uint256 toTreasury, address treasury_)
    {
        toTreasury = protocolFeeAmount - rebate - discount;
        // Effect: credit the hook's rebate custody before any external interaction, so a reentrant call
        // during a take cannot observe a custody counter that excludes this swap's rebate.
        if (rebate > 0) {
            _memeverseUniswapHookStorage.rebateCustody[feeCurrency] += rebate;
        }
        // Interaction: treasury take. `_takeToTreasury` with amount 0 is a no-op take (the whole protocol
        // fee can belong to the referral rebate and discount).
        treasury_ = _takeToTreasury(feeCurrency, toTreasury);
    }

    /// @dev Collects a protocol fee together with its referral rebate and discount. `rebate` is the part of
    ///      `protocolFeeAmount` the Registry credited to the referrer: it stays on the hook proxy as rebate
    ///      custody (`poolManager.take(feeCurrency, address(this), rebate)` — under delegatecall
    ///      `address(this)` is the hook proxy). `discount` is the part the trader keeps and is never taken,
    ///      so only `protocolFeeAmount − rebate − discount` reaches the treasury.
    ///      The Registry accounting itself is the caller's job (`_settleReferralFee`), so the full order is
    ///      Registry accounting → treasury take → custody take → `ProtocolFeeCollected`. Each take is offset
    ///      by the hook's swap delta credit, so the hook's net PoolManager delta settles back to zero at
    ///      unlock settlement.
    function _collectProtocolFee(
        PoolId poolId,
        Currency feeCurrency,
        uint256 protocolFeeAmount,
        uint256 rebate,
        uint256 discount
    ) internal {
        if (protocolFeeAmount == 0) return;
        (uint256 toTreasury, address treasury_) = _settleProtocolFee(feeCurrency, protocolFeeAmount, rebate, discount);
        if (rebate > 0) {
            poolManager.take(feeCurrency, address(this), rebate);
        }
        _emitProtocolFeeCollected(poolId, feeCurrency, treasury_, toTreasury);
    }

    /// @dev Single emit point for the treasury's protocol-fee receipt, so the event payload (the amount the
    ///      treasury actually received) is defined in one place.
    function _emitProtocolFeeCollected(PoolId poolId, Currency feeCurrency, address treasury_, uint256 toTreasury)
        internal
    {
        emit IMemeverseUniswapHook.ProtocolFeeCollected(poolId, feeCurrency, treasury_, toTreasury);
    }

    function _collectLpFee(
        PoolId poolId,
        Currency feeCurrency,
        bool feeCurrencyIsCurrency0,
        uint256 lpFeeAmount,
        uint256 effectiveSupply
    ) internal {
        if (lpFeeAmount == 0) return;
        if (effectiveSupply == 0) return;

        // CEI: credit the per-share accumulator (effect + emit LPFeeCollected) before the token pull
        // (interaction). Matches the beforeSwap merge path above and SettlementFacet's settlement path.
        // Atomic rollback still bounds the take: if take reverts, the accrual storage write reverts with it.
        _accrueLpFee(poolId, feeCurrency, feeCurrencyIsCurrency0, lpFeeAmount, effectiveSupply);
        poolManager.take(feeCurrency, address(this), lpFeeAmount);
    }

    function _takeToTreasury(Currency feeCurrency, uint256 amount) internal returns (address treasury_) {
        treasury_ = _memeverseUniswapHookStorage.treasury;
        if (treasury_ == address(0)) revert IMemeverseUniswapHook.Unauthorized();
        // Skip the take for a zero amount: the entire protocol fee can belong to the referral rebate and
        // discount (toTreasury == 0 when rebate + discount == protocolFee). A zero-amount take would still call
        // transfer(to, 0), which reverts for non-compliant ERC20s that return false on zero-value transfers.
        if (amount > 0) {
            poolManager.take(feeCurrency, treasury_, amount);
        }
    }

    /// @notice Updates the user fee accounting snapshot for a pool.
    /// @dev Kept `internal` and wrapped by
    ///      `updateUserSnapshotLogic` so the Router can reach it across the contract boundary via
    ///      delegatecall. Reads/writes the shared hook storage `poolInfo` and `userFeeState`.
    /// @param id The hook-managed pool id.
    /// @param user The user whose fee snapshot is synchronized.
    function _updateUserSnapshot(PoolId id, address user) internal {
        PoolInfo storage pool = _memeverseUniswapHookStorage.poolInfo[id];
        UserFeeState storage state = _memeverseUniswapHookStorage.userFeeState[id][user];

        // Snapshot pool fee growth and the user's current offsets once into locals.
        // This function never writes pool.fee*PerShare, so all later uses share the
        // same local values (solc via_ir does not reliably CSE storage here). Caching
        // the offsets before the external balanceOf also enables a zero-growth
        // early-return: when fee growth has not advanced past the offset, mulDiv is 0,
        // the if(>0) guards skip, and the offset SSTOREs would be no-ops, so we skip
        // balanceOf + mulDiv + noop writes entirely (the common case on the Router
        // remove path, where the LP token's _update override already synced the offset).
        uint256 fee0PerShare = pool.fee0PerShare;
        uint256 fee1PerShare = pool.fee1PerShare;
        uint256 fee0Offset = state.fee0Offset;
        uint256 fee1Offset = state.fee1Offset;

        if (user == address(0)) {
            state.fee0Offset = fee0PerShare;
            state.fee1Offset = fee1PerShare;
            return;
        }

        // Zero-growth fast path: offsets already match current growth, so there is
        // nothing to crystallize and nothing to write. Returning here also skips the
        // external balanceOf call below.
        if (fee0PerShare == fee0Offset && fee1PerShare == fee1Offset) {
            return;
        }

        uint256 balance = UniswapLP(pool.liquidityToken).balanceOf(user);
        if (balance == 0) {
            // A zero-balance account should not retain stale offsets; advancing them prevents future mint recipients from inheriting old fees.
            state.fee0Offset = fee0PerShare;
            state.fee1Offset = fee1PerShare;
            return;
        }

        unchecked {
            // Crystallize accrued fees before any mint/burn changes the user's LP balance baseline.
            // Subtraction is safe: fee growth is monotonically non-decreasing, so fee*PerShare >= fee*Offset.
            uint256 fee0Claimable = FeeMath.claimableFee(balance, fee0PerShare, fee0Offset);
            uint256 fee1Claimable = FeeMath.claimableFee(balance, fee1PerShare, fee1Offset);

            if (fee0Claimable > 0) state.pendingFee0 += fee0Claimable;
            if (fee1Claimable > 0) state.pendingFee1 += fee1Claimable;
        }

        state.fee0Offset = fee0PerShare;
        state.fee1Offset = fee1PerShare;
    }

    // -----------------------------------------------------------------
    // Facet-to-facet internal delegatecall to DynamicFeeFacet
    // -----------------------------------------------------------------

    /// @dev `beforeSwapLogic` uses this wrapper to delegate through
    ///      `MemeverseSwapFeeBase._delegatecallDynamicFeeFacet`. The settlement path uses its fixed fee and
    ///      does not call this quote wrapper. The hot path decodes one `feeBps` word.
    function _prepareSwapFee(IDynamicFeeFacet.PrepareSwapFeeParams memory params) internal returns (uint256 feeBps) {
        bytes memory ret = _delegatecallDynamicFeeFacet(abi.encodeCall(IDynamicFeeFacet.prepareSwapFee, (params)));
        return abi.decode(ret, (uint256));
    }

    // -----------------------------------------------------------------
    // Internal view helpers
    // -----------------------------------------------------------------

    /// @dev Gate logic lives in SwapGuardMath so the execution path cannot drift from the quote path.
    function _revertIfPublicSwapBlocked(PoolId poolId) internal view {
        SwapGuardMath.revertIfPublicSwapBlocked(_memeverseUniswapHookStorage.publicSwapResumeTime[poolId]);
    }

    /// @dev Returns the cached LP total supply for per-share fee accounting. `beforeSwapLogic` reads
    ///      liquidity once for both this gate and the dynamic-fee quote. When the cache is zero:
    ///      - if the pool has liquidity → reverts NoActiveLiquidityShares (pool is active, cache is stale)
    ///      - if the pool is drained (liquidity == 0) → returns 0, preserving zero-liquidity quote semantics
    ///      Mirrors `SettlementFacet._activeLpSupplyForSettlement(PoolId)` shape; no `amountSpecified`
    ///      parameter because this runs only inside the v4 beforeSwap callback, which v4 guarantees is
    ///      non-zero (PoolManager.swap reverts SwapAmountCannotBeZero before dispatching beforeSwap).
    function _activeLpSupplyForSwap(PoolId poolId, uint128 liquidity) internal view returns (uint256 effectiveSupply) {
        effectiveSupply = _memeverseUniswapHookStorage.cachedLpTotalSupply[poolId];
        if (effectiveSupply != 0) return effectiveSupply;
        // Gate delegated to SwapGuardMath (single source of truth). Reuse the same liquidity snapshot passed
        // to the quote; liquidity==0 means a drained pool, otherwise the stale cache is rejected.
        SwapGuardMath.revertIfOrphanedLiquidity(liquidity);
        return 0;
    }

    // -----------------------------------------------------------------
    // Internal pure helpers
    // -----------------------------------------------------------------

    function _revertIfBeforeSwapAmountsAreNotRepresentable(int256 amountSpecified, uint256 coreTarget) internal pure {
        uint256 largestDelta = uint256(uint128(type(int128).max));
        if (coreTarget > largestDelta) revert OrdinarySwapMath.AmountNotRepresentable();
        if (amountSpecified < 0 && OrdinarySwapMath._absoluteExactInput(amountSpecified) > largestDelta) {
            revert OrdinarySwapMath.AmountNotRepresentable();
        }
    }

    /// @dev `undiscountedUserInput` is populated on every exact-output request with the fee on the input
    ///      (the actual core input plus the undiscounted total input fee, i.e. the pre-discount user input)
    ///      and on a discounted exact-output request with the fee on the output (the replay-based input of
    ///      the undiscounted target); it is zero on every other swap. Gating on it keeps representability
    ///      independent of the discount: the discounted amounts always fit once the undiscounted input does.
    function _revertIfFinalUserAmountsAreNotRepresentable(
        OrdinarySwapMath.FinalSettlement memory finalSettlement,
        uint256 undiscountedUserInput
    ) internal pure {
        uint256 largestDelta = uint256(uint128(type(int128).max));
        if (
            finalSettlement.userInput > largestDelta || finalSettlement.userNetOutput > largestDelta
                || undiscountedUserInput > largestDelta
        ) {
            revert OrdinarySwapMath.AmountNotRepresentable();
        }
    }

    function _encodeSwapContextFee(uint256 feeBps, bool protocolFeeOnInput) internal pure returns (uint256 encodedFee) {
        encodedFee = feeBps;
        if (protocolFeeOnInput) encodedFee |= SWAP_CONTEXT_PROTOCOL_FEE_ON_INPUT_FLAG;
    }

    function _decodeSwapContextFee(uint256 encodedFeeBps) internal pure returns (uint256 feeBps) {
        return encodedFeeBps & ~SWAP_CONTEXT_PROTOCOL_FEE_ON_INPUT_FLAG;
    }

    function _swapContextProtocolFeeOnInput(uint256 encodedFeeBps) internal pure returns (bool) {
        return encodedFeeBps & SWAP_CONTEXT_PROTOCOL_FEE_ON_INPUT_FLAG != 0;
    }

    /// @dev Decodes the versioned `hookData` referral envelope:
    ///      - empty (`length == 0`): no referrer (`address(0)`);
    ///      - leading byte `0x00`: reserved, reverts `InvalidHookData` (blocks left-padded `abi.encode(referrer)` mistakes);
    ///      - leading byte `REFERRAL_HOOK_DATA_VERSION` (`0x01`): requires at least 21 bytes (else reverts `InvalidHookData`)
    ///        and decodes `hookData[1:21]` as the referrer address (trailing bytes beyond byte 21 are ignored for extensibility);
    ///      - any other leading byte (`>= 0x02`): treated as an unknown/non-referral payload and returns `address(0)`.
    ///      Decoded on every public swap: while the principal's cache is unresolved it is the address the first swap may
    ///      bind (`_resolveFirstSwap`), and it is handed to every settlement (`_settleReferralFee`), where it attributes
    ///      that one swap when valid.
    function _decodeReferrer(bytes calldata hookData) internal pure returns (address referrer) {
        uint256 len = hookData.length;
        if (len == 0) return address(0);
        uint8 version = uint8(hookData[0]);
        if (version == 0) revert IMemeverseUniswapHook.InvalidHookData();
        if (version == REFERRAL_HOOK_DATA_VERSION) {
            if (len < 21) revert IMemeverseUniswapHook.InvalidHookData();
            return address(bytes20(hookData[1:21]));
        }
        return address(0);
    }

    /// @dev Check the beforeSwap target before interpreting the pool deltas as a fill.
    function _validateCoreFill(
        SwapParams calldata params,
        BalanceDelta delta,
        uint160 postSqrtPriceX96,
        uint256 expectedCoreTarget,
        bool protocolFeeOnInput,
        OrdinarySwapMath.SettlementPlan memory settlementPlan
    ) private pure returns (OrdinarySwapMath.CurveResult memory actualCurve) {
        uint256 coreTarget =
            OrdinarySwapMath.poolExecutionTarget(params.amountSpecified, protocolFeeOnInput, settlementPlan);
        if (expectedCoreTarget != coreTarget) revert OrdinarySwapMath.FinalTargetNotMet();

        actualCurve = OrdinarySwapMath.CurveResult({
            coreInput: SwapFeeMath.actualInputAmount(delta, params.zeroForOne),
            coreGrossOutput: SwapFeeMath.actualOutputAmount(delta, params.zeroForOne),
            postSqrtPriceX96: postSqrtPriceX96
        });
        if (params.amountSpecified < 0 && actualCurve.coreInput != coreTarget) {
            revert IMemeverseUniswapHook.ExactInputPartialFill();
        }
        if (params.amountSpecified > 0 && actualCurve.coreGrossOutput < coreTarget) {
            revert IMemeverseUniswapHook.ExactOutputPartialFill();
        }
    }
}
