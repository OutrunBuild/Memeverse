// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {FeeMath} from "./libraries/FeeMath.sol";
import {OrdinarySwapMath} from "./libraries/OrdinarySwapMath.sol";
import {SwapFeeMath} from "./libraries/SwapFeeMath.sol";
import {SwapGuardMath} from "./libraries/SwapGuardMath.sol";
import {UniswapLP} from "./tokens/UniswapLP.sol";
import {IDynamicFeeFacet} from "./interfaces/IDynamicFeeFacet.sol";
import {IMemeverseUniswapHook} from "./interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseUniswapHookLens} from "./interfaces/IMemeverseUniswapHookLens.sol";
import {IMemeverseReferralRegistry} from "../referral/interfaces/IMemeverseReferralRegistry.sol";

/// @title MemeverseUniswapHookLens
/// @notice Stateless read-only calculator for Memeverse hook quote and fee preview APIs.
/// @dev This contract assumes the queried hook and this lens are bound to the same PoolManager.
///      A quote also previews the referral economics of the swap by reading the hook's referral Registry.
///      The hook's fee bridge only knows the swap without its referral discount, so the discount is landed
///      here through the same settlement math the hook executes with. A quote is wei-identical to the swap
///      it previews only under two conditions: the price path of the swap stays inside one tick-bitmap word,
///      and the request does not exactly fill the trader's price limit. Outside them the two differ by a few
///      wei of rounding: a quote replays the curve in one step, while the pool core takes one step per word
///      edge it crosses and rounds the price at the end of each. At a word edge a wei short of the one-step
///      capacity a quote even calls a request executable whose swap reverts without a discount, so a caller
///      must send a slippage limit instead of the quoted amount.
contract MemeverseUniswapHookLens is IMemeverseUniswapHookLens {
    using StateLibrary for IPoolManager;

    IPoolManager public immutable poolManager;

    /// @param manager_ Uniswap v4 PoolManager that owns the pools being quoted.
    constructor(IPoolManager manager_) {
        if (address(manager_) == address(0)) revert IMemeverseUniswapHook.ZeroAddress();
        poolManager = manager_;
    }

    /// @inheritdoc IMemeverseUniswapHookLens
    function quoteSwap(IMemeverseUniswapHook hook, PoolKey calldata key, SwapParams calldata params, address trader)
        external
        view
        returns (IMemeverseUniswapHook.SwapQuote memory quote)
    {
        return _quoteSwap(hook, key, params, trader, address(0));
    }

    /// @inheritdoc IMemeverseUniswapHookLens
    function quoteSwapWithReferrer(
        IMemeverseUniswapHook hook,
        PoolKey calldata key,
        SwapParams calldata params,
        address trader,
        address referrerHint
    ) external view returns (IMemeverseUniswapHook.SwapQuote memory quote) {
        return _quoteSwap(hook, key, params, trader, referrerHint);
    }

    /// @dev Body of both quote entries. `referrerHint` is the referrer address the swap's hook data would
    ///      carry: it attributes the previewed swap the way execution attributes it, on a trader's first
    ///      swap on this chain and on every later one.
    function _quoteSwap(
        IMemeverseUniswapHook hook,
        PoolKey calldata key,
        SwapParams calldata params,
        address trader,
        address referrerHint
    ) internal view returns (IMemeverseUniswapHook.SwapQuote memory quote) {
        SwapGuardMath.revertIfNativeCurrencyUnsupported(key.currency0, key.currency1);
        if (address(key.hooks) != address(hook)) revert IMemeverseUniswapHook.HookAddressMismatch();
        PoolId poolId = key.toId();
        // Gate logic lives in SwapGuardMath so the quote path cannot drift from the execution path.
        // This gate also covers zero-amount quotes: unlike the hook bridge, whose amount-conditional
        // gates let a zero-amount preview through the protection window, a Lens quote mirrors execution
        // and stays fail-closed while the window is active.
        SwapGuardMath.revertIfPublicSwapBlocked(hook.publicSwapResumeTime(poolId));
        // Read liquidity once and reuse it for both the orphan-liquidity gate and the fee quote,
        // mirroring the execution path (SwapFacet reads getLiquidity once, threads it through).
        uint128 liquidity = poolManager.getLiquidity(poolId);
        _revertIfOrphanedLiquidity(hook, poolId, params.amountSpecified, liquidity);

        (uint160 preSqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        bool protocolFeeOnInput = _protocolFeeOnInput(hook, key, params.zeroForOne);

        // STATICCALL keeps the public quote read-only and its EIP-214 flag propagates through the hook's delegatecall.
        bytes memory feeQuoteData = Address.functionStaticCall(
            address(hook),
            abi.encodeCall(
                IMemeverseUniswapHook.quoteSwapFeeWithContext,
                (poolId, params, trader, preSqrtPriceX96, liquidity, protocolFeeOnInput)
            )
        );
        IDynamicFeeFacet.PreparedSwapFee memory feeQuote = abi.decode(feeQuoteData, (IDynamicFeeFacet.PreparedSwapFee));

        quote.feeBps = feeQuote.feeBps;
        quote.protocolFeeOnInput = protocolFeeOnInput;
        quote.estimatedUserInputAmount = feeQuote.estimatedInputAmount;
        quote.estimatedUserOutputAmount = feeQuote.estimatedOutputAmount;
        if (params.amountSpecified == 0) return quote;

        // Undiscounted leg: the bridge quotes the swap without its referral discount. Its amounts are
        // cross-checked against the shared settlement math, which also yields the gross protocol fee.
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeQuote.feeBps);
        OrdinarySwapMath.SettlementPlan memory settlementPlan =
            OrdinarySwapMath.deriveSettlementPlan(params.amountSpecified, protocolFeeOnInput, feeSplit);
        OrdinarySwapMath.CurveResult memory finalCurve;
        finalCurve.coreGrossOutput = feeQuote.estimatedGrossOutputAmount;
        if (params.amountSpecified < 0) {
            finalCurve.coreInput = settlementPlan.coreInputTarget;
        } else {
            uint256 appliedInputFeeBps = protocolFeeOnInput ? feeSplit.totalFeeBps : feeSplit.lpFeeBps;
            uint256 inputSurvivalBps = FeeMath.BPS_BASE - appliedInputFeeBps;
            finalCurve.coreInput = FullMath.mulDiv(feeQuote.estimatedInputAmount, inputSurvivalBps, FeeMath.BPS_BASE);
        }

        OrdinarySwapMath.FinalSettlement memory finalSettlement = OrdinarySwapMath.deriveFinalSettlement(
            params.amountSpecified, protocolFeeOnInput, feeSplit, settlementPlan, finalCurve
        );
        if (
            finalSettlement.userInput != feeQuote.estimatedInputAmount
                || finalSettlement.userNetOutput != feeQuote.estimatedOutputAmount
        ) revert OrdinarySwapMath.FinalTargetNotMet();

        // Referral leg. `protocolFee` is P, the gross protocol fee, because nothing was discounted above; it
        // is the same amount the hook reports to the Registry when it settles this swap.
        uint256 grossProtocolFee = finalSettlement.protocolFee;
        (uint256 rebate, uint256 discount) =
            _previewReferral(hook, key, params.zeroForOne, trader, referrerHint, protocolFeeOnInput, grossProtocolFee);
        // Same conservation guard the hook applies to the Registry's settlement answer, so a quote can never
        // show a negative treasury share.
        SwapGuardMath.revertIfReferralAmountsExceedProtocolFee(rebate, discount, grossProtocolFee);

        if (discount != 0) {
            // Every request shape settles the discount on the trader's side through the shared math, so the
            // discount is landed on the undiscounted plan already derived above. `lpFee` and the gross
            // `protocolFee` do not depend on the discount.
            settlementPlan =
                OrdinarySwapMath.applyDiscount(settlementPlan, params.amountSpecified, protocolFeeOnInput, discount);
            if (
                (params.amountSpecified < 0 && protocolFeeOnInput)
                    || (params.amountSpecified > 0 && !protocolFeeOnInput)
            ) {
                // Exact-in with the fee on the input: the discount stays inside the trader's input and is swapped
                // by the core, so the core input target grew and the bridge curve no longer describes the swap.
                // Exact-out with the fee on the output: the hook reserves only `P - discount` of the output, so
                // the pool is asked for the undiscounted target less the discount and moves a smaller core input.
                // The shared quote curve derives that execution target from the plan itself.
                finalCurve =
                    _discountedFinalQuoteCurve(liquidity, preSqrtPriceX96, params, protocolFeeOnInput, settlementPlan);
                if (params.amountSpecified > 0) {
                    // The LP fee is still the undiscounted one. It is defined on the core input of the undiscounted
                    // target, which the same request pays without a discount, never on the smaller input just quoted;
                    // the shared helper seeds it on the plan off that target.
                    OrdinarySwapMath.seedUndiscountedExactOutLpFee(
                        settlementPlan, liquidity, preSqrtPriceX96, params.zeroForOne, feeSplit.lpFeeBps
                    );
                }
                finalSettlement = OrdinarySwapMath.deriveFinalSettlement(
                    params.amountSpecified, protocolFeeOnInput, feeSplit, settlementPlan, finalCurve
                );
            } else {
                // Exact-in / fee-on-output and exact-out / fee-on-input keep the bridge curve, so the discount
                // lands directly on the already-derived final settlement.
                finalSettlement = OrdinarySwapMath.applyDiscount(
                    finalSettlement, params.amountSpecified, protocolFeeOnInput, discount
                );
            }
            // The discounted swap has its own core and trader amounts that the undiscounted bridge check does
            // not cover; a discounted amount that cannot fit a PoolManager int128 delta would make execution
            // revert, so the quote rejects it too.
            OrdinarySwapMath.revertIfAmountsAreNotRepresentable(finalCurve, finalSettlement);
            quote.estimatedUserInputAmount = finalSettlement.userInput;
            quote.estimatedUserOutputAmount = finalSettlement.userNetOutput;
        }
        quote.estimatedLpFeeAmount = finalSettlement.lpFee;
        quote.estimatedProtocolFeeAmount = finalSettlement.protocolFee - finalSettlement.discount;
        quote.referralRebateAmount = rebate;
        quote.referralDiscountAmount = finalSettlement.discount;
    }

    /// @inheritdoc IMemeverseUniswapHookLens
    function poolDynamicFeeState(IMemeverseUniswapHook hook, PoolId poolId)
        external
        view
        returns (
            uint256 weightedVolume0,
            uint256 weightedPriceVolume0,
            uint256 ewVWAPX18,
            uint160 volAnchorSqrtPriceX96,
            uint40 volLastMoveTs,
            uint24 volDeviationAccumulator,
            uint24 volCarryAccumulator,
            uint24 shortImpactPpm,
            uint40 shortLastTs
        )
    {
        // `dynamicFeeStateOf` reads the hook-owned per-pool state directly from the hook's ERC7201 storage.
        IDynamicFeeFacet.DynamicFeeState memory state = hook.dynamicFeeStateOf(poolId);
        return (
            state.weightedVolume0,
            state.weightedPriceVolume0,
            state.ewVWAPX18,
            state.volAnchorSqrtPriceX96,
            state.volLastMoveTs,
            state.volDeviationAccumulator,
            state.volCarryAccumulator,
            state.shortImpactPpm,
            state.shortLastTs
        );
    }

    /// @inheritdoc IMemeverseUniswapHookLens
    function claimableFees(IMemeverseUniswapHook hook, PoolKey calldata key, address owner)
        external
        view
        returns (uint256 fee0Amount, uint256 fee1Amount)
    {
        SwapGuardMath.revertIfNativeCurrencyUnsupported(key.currency0, key.currency1);
        PoolId poolId = key.toId();
        (address liquidityToken, uint256 fee0PerShare, uint256 fee1PerShare) = hook.poolInfo(poolId);
        if (liquidityToken == address(0) || owner == address(0)) return (0, 0);

        (uint256 fee0Offset, uint256 fee1Offset, uint256 pendingFee0, uint256 pendingFee1) =
            hook.userFeeState(poolId, owner);
        fee0Amount = pendingFee0;
        fee1Amount = pendingFee1;

        uint256 balance = UniswapLP(liquidityToken).balanceOf(owner);
        if (balance == 0) return (fee0Amount, fee1Amount);

        // Fee growth is Q128-scaled by the hook; round down to avoid over-previewing claimable fees.
        if (fee0PerShare > fee0Offset) {
            fee0Amount += FeeMath.claimableFee(balance, fee0PerShare, fee0Offset);
        }
        if (fee1PerShare > fee1Offset) {
            fee1Amount += FeeMath.claimableFee(balance, fee1PerShare, fee1Offset);
        }
    }

    /// @dev Mirrors `MemeverseSwapFeeBase._resolveSwapFeeContext`'s protocol-fee leg resolution
    ///      (`inputSupported || !outputSupported`).
    function _protocolFeeOnInput(IMemeverseUniswapHook hook, PoolKey calldata key, bool zeroForOne)
        internal
        view
        returns (bool)
    {
        (Currency currencyIn, Currency currencyOut) = SwapFeeMath.swapCurrencies(key, zeroForOne);
        // `||` short-circuits: skip the second hook view call when the input is a registered token.
        return hook.supportedProtocolFeeCurrencies(Currency.unwrap(currencyIn))
            || !hook.supportedProtocolFeeCurrencies(Currency.unwrap(currencyOut));
    }

    /// @dev Gate logic lives in SwapGuardMath. `liquidity` is read once by the caller (quoteSwap) and
    ///      reused for both this orphan-liquidity gate and the fee quote. The cached/liquidity branches
    ///      mirror the execution path (SwapFacet._activeLpSupplyForSwap); the `amountSpecified == 0`
    ///      early-return below is quote-path-only — a zero-amount quote is a legitimate no-op, unlike the
    ///      execution path where v4 guarantees amountSpecified is non-zero.
    function _revertIfOrphanedLiquidity(
        IMemeverseUniswapHook hook,
        PoolId poolId,
        int256 amountSpecified,
        uint128 liquidity
    ) internal view {
        if (amountSpecified == 0) return;
        if (hook.cachedLpTotalSupply(poolId) != 0) return;
        SwapGuardMath.revertIfOrphanedLiquidity(liquidity);
    }

    /// @dev Read-only referral preview of one swap, routed the way the hook settles it. The previewed fee
    ///      currency is the leg the protocol fee is charged on. The preview entry is chosen by the trade
    ///      clock alone: a trader that has not traded yet is previewed as a first swap, any other as a
    ///      referred swap. Both take the swap's referrer address, so the preview follows the referrer of
    ///      that one swap (the address when it is valid, otherwise the trader's binding) whatever the
    ///      trader's state. Nothing is previewed for the zero trader, which no account session can have as
    ///      principal, or for a hook that has no referral Registry.
    function _previewReferral(
        IMemeverseUniswapHook hook,
        PoolKey calldata key,
        bool zeroForOne,
        address trader,
        address referrerHint,
        bool protocolFeeOnInput,
        uint256 protocolFee
    ) internal view returns (uint256 rebate, uint256 discount) {
        if (trader == address(0)) return (0, 0);
        IMemeverseReferralRegistry registry = IMemeverseReferralRegistry(hook.referralRegistry());
        if (address(registry) == address(0)) return (0, 0);
        // Execution accounts only the hook this Registry is bound to (`onFirstSwap` /
        // `onReferredSwap` are onlyHook). An unbound Registry or one bound to another hook makes
        // the swap revert NotHook, so the quote fails closed with the same error instead of
        // previewing referral amounts.
        if (registry.hook() != address(hook)) revert IMemeverseReferralRegistry.NotHook();

        (Currency currencyIn, Currency currencyOut) = SwapFeeMath.swapCurrencies(key, zeroForOne);
        address feeCurrency = Currency.unwrap(protocolFeeOnInput ? currencyIn : currencyOut);
        if (!registry.hasTraded(trader)) {
            // Only the two amounts shape a quote; the tier and the eligibility flag are informational.
            // forge-lint: disable-next-line(unused-return)
            (, rebate, discount,) = registry.previewFirstSwap(trader, referrerHint, feeCurrency, protocolFee);
        } else {
            // forge-lint: disable-next-line(unused-return)
            (, rebate, discount,) = registry.previewReferral(trader, referrerHint, feeCurrency, protocolFee);
        }
    }

    /// @dev Final curve of a discounted swap as the shared quote math sees it, replayed from the original request
    ///      curve and against the direction-specific capacity stop.
    ///      `settlementPlan` is the discount-carrying plan: the shared quote curve derives the execution target
    ///      through `poolExecutionTarget`, which is the plan's core input target on an exact-in swap with the fee
    ///      on the input (it grew by the discount because the discount rides the trader's input), the undiscounted
    ///      core output target minus the discount on an exact-output swap with the fee on the output, and the
    ///      plan target on the other two paths. The executability gate uses the plan's stored core target:
    ///      `coreInputTarget` on exact-in (which already grew by the discount on exact-in / fee-on-input) and
    ///      `coreOutputTarget` on exact-out (the undiscounted target, not the reduced pool execution target).
    ///      The bridge curve describes neither.
    ///      The replay runs the same capacity and price-limit gate as execution on the target it is given: an
    ///      exact-in request that fits only without the discount reverts here too.
    function _discountedFinalQuoteCurve(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        SwapParams calldata params,
        bool protocolFeeOnInput,
        OrdinarySwapMath.SettlementPlan memory settlementPlan
    ) private pure returns (OrdinarySwapMath.CurveResult memory finalCurve) {
        OrdinarySwapMath.CurveResult memory originalCurve = OrdinarySwapMath.calculateOriginalRequestCurve(
            liquidity, preSqrtPriceX96, params.zeroForOne, params.amountSpecified
        );
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, params.zeroForOne, params.sqrtPriceLimitX96);
        return OrdinarySwapMath.calculateFinalQuoteCurve(
            liquidity,
            preSqrtPriceX96,
            params.zeroForOne,
            params.amountSpecified,
            protocolFeeOnInput,
            settlementPlan,
            originalCurve,
            capacity
        );
    }
}
