// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {FeeMath} from "./FeeMath.sol";
import {LiquidityQuote} from "./LiquidityQuote.sol";
import {MemeversePoolKeyLib} from "./MemeversePoolKeyLib.sol";

/// @title OrdinarySwapMath
/// @notice Pure fee, capacity, and quote math for ordinary dynamic swaps.
/// @dev The library has no storage or external calls. Amounts sent to v4 use its native zero-fee swap math;
///      Memeverse LP and protocol fees are derived separately from the original user request.
///      The referral discount is an amount of the gross protocol fee. It rides `SettlementPlan.discount`
///      into `FinalSettlement.discount` and only ever lowers what the hook collects for the protocol: the LP
///      share and the gross protocol fee never depend on it. Execution and quotes share these functions, so
///      both land it alike.
library OrdinarySwapMath {
    struct FeeSplit {
        uint256 totalFeeBps;
        uint256 lpFeeBps;
        uint256 protocolFeeBps;
    }

    struct SettlementPlan {
        uint256 coreInputTarget;
        uint256 coreOutputTarget;
        uint256 knownLpInputFee;
        uint256 knownProtocolInputFee;
        /// @notice Referral discount the trader keeps, taken out of the gross protocol fee (an amount in the
        ///         fee currency). Zero without referral economics.
        /// @dev The core targets are the undiscounted ones, with a single exception: the exact-in /
        ///      fee-on-input plan adds the discount to `coreInputTarget`, because that swap really moves the
        ///      larger input. An exact-out / fee-on-output plan keeps `coreOutputTarget` and only carries the
        ///      discount: the swap is executed for `poolExecutionTarget`, and the caller supplies the
        ///      undiscounted LP fee through `knownLpInputFee` (see `deriveFinalSettlement`). The other two
        ///      plans only carry it, because they learn the gross protocol fee after the core swap.
        uint256 discount;
    }

    struct CurveResult {
        uint256 coreInput;
        uint256 coreGrossOutput;
        uint160 postSqrtPriceX96;
    }

    struct PriceStop {
        uint160 effectiveSqrtPriceStopX96;
        bool stopsAtFullRangeEndpoint;
    }

    struct CapacityResult {
        uint256 inputCapacity;
        uint256 outputCapacity;
        uint160 effectiveSqrtPriceStopX96;
        bool stopsAtFullRangeEndpoint;
    }

    struct FinalSettlement {
        uint256 userInput;
        uint256 userNetOutput;
        uint256 lpFee;
        /// @notice Gross protocol fee, before the referral rebate and discount are carved out of it.
        uint256 protocolFee;
        /// @notice Part of `protocolFee` the trader keeps. It is never transferred to the hook.
        uint256 discount;
    }

    error InvalidFeeBps();
    error ZeroCoreInput();
    error ExactOutputAtFullFee();
    error InvalidRawSqrtPriceLimit();
    error InvalidActiveLiquidity();
    error InvalidPreSqrtPrice();
    error FinalTargetNotExecutable();
    error AmountNotRepresentable();
    error FinalTargetNotMet();
    error DiscountExceedsProtocolFee();

    uint256 private constant MAX_INT256 = (uint256(1) << 255) - 1;

    function deriveFeeSplit(uint256 totalFeeBps) internal pure returns (FeeSplit memory feeSplit) {
        if (totalFeeBps > FeeMath.BPS_BASE) revert InvalidFeeBps();
        (uint256 lpFeeBps, uint256 protocolFeeBps) = FeeMath.splitFeeBps(totalFeeBps);
        feeSplit = FeeSplit({totalFeeBps: totalFeeBps, lpFeeBps: lpFeeBps, protocolFeeBps: protocolFeeBps});
    }

    /// @notice Derives the settlement plan for a request without a referral discount.
    /// @dev Settlement conservativeness by path (rounding invariant: the fee leg is never under-funded):
    ///      - exact-input (amountSpecified < 0): the user's gross input is known, so the fee is charged on input.
    ///        `coreInputTarget` rounds DOWN (`mulDiv`) so the core swap never moves more than the post-fee residual;
    ///        the surplus (gross - coreInputTarget) always covers the input fee.
    ///      - exact-output, fee-on-input (amountSpecified > 0, protocolFeeOnInput=true): the protocol fee is taken
    ///        on the input side later, so v4 is asked for the user's net output verbatim — `coreOutputTarget` is
    ///        passed through unchanged.
    ///      - exact-output, fee-on-output (amountSpecified > 0, protocolFeeOnInput=false): the fee is charged on
    ///        output, so v4 must over-deliver to leave room for the fee; `coreOutputTarget` rounds UP
    ///        (`mulDivRoundingUp`) on the lp-survival ratio so the requested net output is always achievable.
    ///      Full-fee exact-output (`totalFeeBps == BPS_BASE`, survival ratio 0) is unreachable and reverts early.
    function deriveSettlementPlan(int256 amountSpecified, bool protocolFeeOnInput, FeeSplit memory feeSplit)
        internal
        pure
        returns (SettlementPlan memory settlementPlan)
    {
        if (feeSplit.totalFeeBps > FeeMath.BPS_BASE) revert InvalidFeeBps();
        if (amountSpecified == 0) return settlementPlan;

        if (amountSpecified < 0) {
            uint256 requestedGrossInput = _absoluteExactInput(amountSpecified);
            uint256 inputFeeBps = protocolFeeOnInput ? feeSplit.totalFeeBps : feeSplit.lpFeeBps;
            settlementPlan.coreInputTarget =
                FullMath.mulDiv(requestedGrossInput, FeeMath.BPS_BASE - inputFeeBps, FeeMath.BPS_BASE);
            if (settlementPlan.coreInputTarget == 0) revert ZeroCoreInput();

            uint256 inputFee = requestedGrossInput - settlementPlan.coreInputTarget;
            if (protocolFeeOnInput) {
                (settlementPlan.knownLpInputFee, settlementPlan.knownProtocolInputFee) =
                    _splitRoundedInputFee(inputFee, feeSplit);
            } else {
                settlementPlan.knownLpInputFee = inputFee;
            }
            return settlementPlan;
        }

        if (feeSplit.totalFeeBps == FeeMath.BPS_BASE) revert ExactOutputAtFullFee();
        uint256 requestedNetOutput = uint256(amountSpecified);
        if (protocolFeeOnInput) {
            settlementPlan.coreOutputTarget = requestedNetOutput;
            return settlementPlan;
        }

        uint256 lpSurvivalBps = FeeMath.BPS_BASE - feeSplit.lpFeeBps;
        uint256 totalSurvivalBps = FeeMath.BPS_BASE - feeSplit.totalFeeBps;
        uint256 largestRepresentableRequest =
            FullMath.mulDiv(uint256(type(int256).max), totalSurvivalBps, lpSurvivalBps);
        if (requestedNetOutput > largestRepresentableRequest) revert AmountNotRepresentable();
        settlementPlan.coreOutputTarget = FullMath.mulDivRoundingUp(requestedNetOutput, lpSurvivalBps, totalSurvivalBps);
    }

    /// @notice Lands a referral discount on a settlement plan derived without one.
    /// @dev `discount` is an amount of the gross protocol fee P, in the fee currency (never basis points).
    ///      The path decides whether P is already known:
    ///      - exact-in, fee-on-input (amountSpecified < 0 && protocolFeeOnInput): the discount stays inside the
    ///        trader's input and is swapped by the core, so `coreInputTarget` grows by it. Reverts
    ///        `DiscountExceedsProtocolFee` above `knownProtocolInputFee`.
    ///      - exact-out, fee-on-output (amountSpecified > 0 && !protocolFeeOnInput): `coreOutputTarget` stays
    ///        the undiscounted target and the discount is only carried. The swap is executed for
    ///        `poolExecutionTarget`, the undiscounted target minus the discount, so the hook reserves only
    ///        `P − discount` on the output leg. Reverts `DiscountExceedsProtocolFee` above
    ///        `coreOutputTarget - amountSpecified`.
    ///      - the other two paths learn P after the core swap: the discount is carried unchanged and
    ///        `applyDiscount(FinalSettlement, ...)` validates and lands it.
    ///      A zero request returns the plan unchanged and does not record the discount.
    function applyDiscount(
        SettlementPlan memory settlementPlan,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        uint256 discount
    ) internal pure returns (SettlementPlan memory) {
        if (amountSpecified == 0) return settlementPlan;

        if (amountSpecified < 0) {
            if (protocolFeeOnInput) {
                if (discount > settlementPlan.knownProtocolInputFee) revert DiscountExceedsProtocolFee();
                settlementPlan.coreInputTarget += discount;
            }
            settlementPlan.discount = discount;
            return settlementPlan;
        }

        uint256 requestedNetOutput = uint256(amountSpecified);
        if (!protocolFeeOnInput) {
            if (discount > settlementPlan.coreOutputTarget - requestedNetOutput) {
                revert DiscountExceedsProtocolFee();
            }
        }
        settlementPlan.discount = discount;
        return settlementPlan;
    }

    /// @notice Derives the settlement plan and lands a referral discount on it.
    /// @dev The undiscounted base plan comes from the three-argument overload; the discount landing is
    ///      delegated to `applyDiscount(SettlementPlan, ...)`, which owns the path-specific discount rules
    ///      (`discount` is an amount of the gross protocol fee P, in the fee currency; the LP share never
    ///      depends on it):
    ///      - exact-in, fee-on-input: the discount stays inside the trader's input and is swapped by the core,
    ///        so `coreInputTarget` grows by it while `knownLpInputFee` / `knownProtocolInputFee` keep the
    ///        undiscounted amounts. Reverts `DiscountExceedsProtocolFee` when it exceeds `knownProtocolInputFee`.
    ///      - exact-out, fee-on-output: `coreOutputTarget` stays the undiscounted target and the discount is
    ///        only carried. The swap is executed for `poolExecutionTarget`, the undiscounted target minus the
    ///        discount, so the hook reserves only `P − discount` on the output leg. Reverts
    ///        `DiscountExceedsProtocolFee` above P.
    ///      - the other two plans only learn P after the core swap: the discount is carried unchanged and
    ///        `applyDiscount(FinalSettlement, ...)` validates and lands it.
    function deriveSettlementPlan(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        FeeSplit memory feeSplit,
        uint256 discount
    ) internal pure returns (SettlementPlan memory settlementPlan) {
        settlementPlan = applyDiscount(
            deriveSettlementPlan(amountSpecified, protocolFeeOnInput, feeSplit),
            amountSpecified,
            protocolFeeOnInput,
            discount
        );
    }

    /// @notice Target the pool core is asked to move for a settlement plan: the amount the swap must fill.
    /// @dev `coreOutputTarget` is always the undiscounted one, so an exact-output swap with the fee on the
    ///      output hands the pool that target minus the discount: the trader still receives its requested
    ///      output and the hook reserves only `P − discount` on the output leg. Every other swap is executed
    ///      for its target as it is (an exact-input plan already carries the discount inside `coreInputTarget`).
    ///      Every place that hands a target to the pool, stores one for the settlement, or compares one with
    ///      the filled amounts must read it here, never `coreOutputTarget` directly.
    function poolExecutionTarget(int256 amountSpecified, bool protocolFeeOnInput, SettlementPlan memory settlementPlan)
        internal
        pure
        returns (uint256 target)
    {
        if (amountSpecified > 0 && !protocolFeeOnInput) {
            return settlementPlan.coreOutputTarget - settlementPlan.discount;
        }
        return amountSpecified < 0 ? settlementPlan.coreInputTarget : settlementPlan.coreOutputTarget;
    }

    function validateRawSqrtPriceLimit(bool zeroForOne, uint160 rawLimitX96, uint160 preSqrtPriceX96) internal pure {
        bool valid = zeroForOne
            ? rawLimitX96 > TickMath.MIN_SQRT_PRICE && rawLimitX96 < preSqrtPriceX96
            : rawLimitX96 > preSqrtPriceX96 && rawLimitX96 < TickMath.MAX_SQRT_PRICE;
        if (!valid) revert InvalidRawSqrtPriceLimit();
    }

    /// @notice Validates liquidity, pre-swap price, and raw price limit, clamping the limit into the
    ///         full-range position's endpoints `[MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96]`.
    function resolvePriceStop(uint128 activeLiquidity, uint160 preSqrtPriceX96, bool zeroForOne, uint160 rawLimitX96)
        internal
        pure
        returns (PriceStop memory priceStop)
    {
        if (activeLiquidity == 0) revert InvalidActiveLiquidity();

        if (preSqrtPriceX96 < LiquidityQuote.MIN_SQRT_PRICE_X96 || preSqrtPriceX96 >= LiquidityQuote.MAX_SQRT_PRICE_X96)
        {
            revert InvalidPreSqrtPrice();
        }
        validateRawSqrtPriceLimit(zeroForOne, rawLimitX96, preSqrtPriceX96);

        if (zeroForOne) {
            priceStop.effectiveSqrtPriceStopX96 =
                rawLimitX96 > LiquidityQuote.MIN_SQRT_PRICE_X96 ? rawLimitX96 : LiquidityQuote.MIN_SQRT_PRICE_X96;
            priceStop.stopsAtFullRangeEndpoint =
                priceStop.effectiveSqrtPriceStopX96 == LiquidityQuote.MIN_SQRT_PRICE_X96;
            return priceStop;
        }

        priceStop.effectiveSqrtPriceStopX96 =
            rawLimitX96 < LiquidityQuote.MAX_SQRT_PRICE_X96 ? rawLimitX96 : LiquidityQuote.MAX_SQRT_PRICE_X96;
        priceStop.stopsAtFullRangeEndpoint = priceStop.effectiveSqrtPriceStopX96 == LiquidityQuote.MAX_SQRT_PRICE_X96;
    }

    /// @notice Limit-independent single-step price-impact estimator shared by `DynamicFeeFacet.prepareSwapFee`
    ///         and `DynamicFeeFacet.quote` solely to select the dynamic fee rate.
    /// @dev Intentionally runs a single step toward the full-range endpoint without consulting a trader price
    ///      limit so dynamic-fee selection never depends on `sqrtPriceLimitX96` and stays identical between
    ///      execution and preview. Final settlement and quote curves never reuse this result.
    function calculateOriginalRequestCurve(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        int256 amountSpecified
    ) internal pure returns (CurveResult memory curveResult) {
        if (amountSpecified == 0) {
            curveResult.postSqrtPriceX96 = preSqrtPriceX96;
            return curveResult;
        }

        uint160 endpoint = zeroForOne ? LiquidityQuote.MIN_SQRT_PRICE_X96 : LiquidityQuote.MAX_SQRT_PRICE_X96;
        (curveResult.postSqrtPriceX96, curveResult.coreInput, curveResult.coreGrossOutput,) =
            SwapMath.computeSwapStep(preSqrtPriceX96, endpoint, activeLiquidity, amountSpecified, 0);
        if (amountSpecified > 0 && curveResult.coreGrossOutput != uint256(amountSpecified)) {
            revert FinalTargetNotExecutable();
        }
    }

    /// @notice Core input an exact-output swap needs to deliver `undiscountedCoreOutputTarget`, replayed
    ///         word-by-word across the full-range tick bitmap up to the caller's clamped price limit.
    /// @dev This is the exact core input of the same exact-output request without a referral discount. A swap
    ///      whose fee is on the output and that carries a discount moves a smaller target, yet its LP fee has
    ///      to equal the undiscounted one, so that fee is derived from this input (`inputLpFee`) and never
    ///      from the reduced core input the pool actually moved.
    ///      Replaying against the clamped `rawLimitX96` with the same per-word tick-bitmap stepping as v4 core
    ///      matches the undiscounted swap wei for wei across word edges and when the undiscounted target
    ///      exactly fills an internal price limit (where `SwapMath.computeSwapStep` prices off the limit).
    ///      Reverts `FinalTargetNotExecutable` unless the target is fully deliverable without exhausting a
    ///      full-range endpoint.
    function calculateUndiscountedExactOutCoreInput(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint160 rawLimitX96,
        uint256 undiscountedCoreOutputTarget
    ) internal pure returns (uint256 coreInput) {
        if (undiscountedCoreOutputTarget > MAX_INT256) {
            revert AmountNotRepresentable();
        }
        if (undiscountedCoreOutputTarget == 0) return 0;
        PriceStop memory priceStop = resolvePriceStop(activeLiquidity, preSqrtPriceX96, zeroForOne, rawLimitX96);
        coreInput =
        _simulateExecutableFullRangeSwap(
            activeLiquidity,
            preSqrtPriceX96,
            TickMath.getTickAtSqrtPrice(preSqrtPriceX96),
            zeroForOne,
            false,
            undiscountedCoreOutputTarget,
            priceStop
        )
        .coreInput;
    }

    /// @notice Seeds `SettlementPlan.knownLpInputFee` with the undiscounted LP fee of an exact-output swap
    ///         whose protocol fee is on the output and that carries a referral discount, and returns the
    ///         undiscounted core input that fee is priced on.
    /// @dev Execution (`SwapFacet`) derives this fee through the helper by running two steps on the
    ///      undiscounted core output target: replay the target into its core input
    ///      (`calculateUndiscountedExactOutCoreInput`, stepping word-by-word up to the clamped `rawLimitX96`)
    ///      and price the input-side LP fee on that input (`inputLpFee`). Quotes (`MemeverseUniswapHookLens`)
    ///      reuse `finalSettlement.lpFee` from the cross-checked undiscounted quote, which runs the identical
    ///      multi-word curve and `inputLpFee` formula. The plan is updated through its memory reference; the
    ///      returned core input lets execution also bound the undiscounted user input.
    function seedUndiscountedExactOutLpFee(
        SettlementPlan memory self,
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint160 rawLimitX96,
        uint256 lpFeeBps
    ) internal pure returns (uint256 undiscountedCoreInput) {
        undiscountedCoreInput = calculateUndiscountedExactOutCoreInput(
            activeLiquidity, preSqrtPriceX96, zeroForOne, rawLimitX96, self.coreOutputTarget
        );
        self.knownLpInputFee = inputLpFee(undiscountedCoreInput, lpFeeBps);
    }

    /// @notice Computes the exact multi-word core input and output capacity up to the clamped price limit.
    /// @dev Sums `SqrtPriceMath` deltas word-by-word across the full-range tick bitmap, matching the total
    ///      input/output that v4 `Pool.swap` can consume/deliver up to `effectiveSqrtPriceStopX96`.
    ///      Performs explicit full-range multi-word summation for external and test capacity queries; it is not
    ///      used on the swap hot path, which pairs `resolvePriceStop` with target-bounded
    ///      `revertIfFinalTargetIsNotExecutable`.
    function calculateCapacity(uint128 activeLiquidity, uint160 preSqrtPriceX96, bool zeroForOne, uint160 rawLimitX96)
        internal
        pure
        returns (CapacityResult memory capacityResult)
    {
        PriceStop memory priceStop = resolvePriceStop(activeLiquidity, preSqrtPriceX96, zeroForOne, rawLimitX96);
        capacityResult.effectiveSqrtPriceStopX96 = priceStop.effectiveSqrtPriceStopX96;
        capacityResult.stopsAtFullRangeEndpoint = priceStop.stopsAtFullRangeEndpoint;

        uint160 sqrtPriceX96 = preSqrtPriceX96;
        uint160 stopX96 = priceStop.effectiveSqrtPriceStopX96;
        int24 tick = TickMath.getTickAtSqrtPrice(preSqrtPriceX96);

        while (sqrtPriceX96 != stopX96) {
            (uint160 stepTargetX96, uint160 sqrtPriceNextX96, int24 nextTick) =
                _nextWordStep(sqrtPriceX96, tick, stopX96, zeroForOne);
            if (zeroForOne) {
                capacityResult.inputCapacity += SqrtPriceMath.getAmount0Delta(
                    stepTargetX96, sqrtPriceX96, activeLiquidity, true
                );
                capacityResult.outputCapacity += SqrtPriceMath.getAmount1Delta(
                    stepTargetX96, sqrtPriceX96, activeLiquidity, false
                );
            } else {
                capacityResult.inputCapacity += SqrtPriceMath.getAmount1Delta(
                    sqrtPriceX96, stepTargetX96, activeLiquidity, true
                );
                capacityResult.outputCapacity += SqrtPriceMath.getAmount0Delta(
                    sqrtPriceX96, stepTargetX96, activeLiquidity, false
                );
            }

            if (stepTargetX96 == stopX96) break;
            sqrtPriceX96 = sqrtPriceNextX96;
            tick = nextTick;
        }
    }

    /// @notice Reverts `FinalTargetNotExecutable` unless the gated core target is completely fillable across
    ///         the full-range tick bitmap before `priceStop` without exhausting a full-range endpoint.
    /// @dev Steps word-by-word computing only the specified-side delta (`SqrtPriceMath.getAmount0/1Delta`) on
    ///      each word until `remaining` fits, avoiding `SwapMath.computeSwapStep` and `getNextSqrtPriceFrom*`
    ///      on the common interior-word path. For exact-output swaps when `priceStop.stopsAtFullRangeEndpoint`
    ///      is true and the final word step reaches `stopX96`, also checks whether `getNextSqrtPriceFromOutput`
    ///      rounds the post-swap price onto `stopX96` (which would exhaust full-range liquidity); exact-input
    ///      rounds capacity up and `getNextSqrtPriceFromInput` rounds conservatively away from `stopX96`, so
    ///      `remaining < stepCapacity` cannot reach `stopX96` on exact-input.
    ///      An exact-output plan is gated on its undiscounted `coreOutputTarget`: the swap the pool executes
    ///      is never larger than that target, so a referral discount can neither rescue a rejected request nor
    ///      break an executable one.
    ///      `preTick` must come from the same pool snapshot's `slot0.tick` after `resolvePriceStop` validation,
    ///      or from `TickMath.getTickAtSqrtPrice(preSqrtPriceX96)`.
    function revertIfFinalTargetIsNotExecutable(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        int24 preTick,
        bool zeroForOne,
        int256 amountSpecified,
        SettlementPlan memory settlementPlan,
        PriceStop memory priceStop
    ) internal pure {
        if (amountSpecified == 0) return;
        bool exactIn = amountSpecified < 0;
        uint256 remaining = exactIn ? settlementPlan.coreInputTarget : settlementPlan.coreOutputTarget;
        if (remaining == 0) return;

        uint160 sqrtPriceX96 = preSqrtPriceX96;
        int24 tick = preTick;
        uint160 stopX96 = priceStop.effectiveSqrtPriceStopX96;

        while (sqrtPriceX96 != stopX96) {
            (uint160 stepTargetX96, uint160 sqrtPriceNextX96, int24 nextTick) =
                _nextWordStep(sqrtPriceX96, tick, stopX96, zeroForOne);
            uint256 stepCapacity =
                _stepSpecifiedCapacity(activeLiquidity, sqrtPriceX96, stepTargetX96, zeroForOne, exactIn);

            if (remaining < stepCapacity) {
                if (!exactIn && priceStop.stopsAtFullRangeEndpoint && stepTargetX96 == stopX96) {
                    if (
                        SqrtPriceMath.getNextSqrtPriceFromOutput(sqrtPriceX96, activeLiquidity, remaining, zeroForOne)
                            == stopX96
                    ) break;
                }
                return;
            }
            if (remaining == stepCapacity) {
                if (priceStop.stopsAtFullRangeEndpoint && stepTargetX96 == stopX96) break;
                return;
            }

            if (stepTargetX96 == stopX96) break;
            unchecked {
                remaining -= stepCapacity;
            }
            sqrtPriceX96 = sqrtPriceNextX96;
            tick = nextTick;
        }

        revert FinalTargetNotExecutable();
    }

    /// @notice Reverts when a quote's core or user amounts exceed the widest value a PoolManager delta can carry.
    /// @dev PoolManager and hook callback deltas are int128, so every quoted amount must fit in int128.
    function revertIfAmountsAreNotRepresentable(CurveResult memory finalCurve, FinalSettlement memory finalSettlement)
        internal
        pure
    {
        uint256 largestDelta = type(uint128).max >> 1;
        if (
            finalCurve.coreInput > largestDelta || finalCurve.coreGrossOutput > largestDelta
                || finalSettlement.userInput > largestDelta || finalSettlement.userNetOutput > largestDelta
        ) revert AmountNotRepresentable();
    }

    /// @notice Replays the executable final quote curve word-by-word against `priceStop`.
    /// @dev When `poolExecutionTarget` equals the gated target (all undiscounted swaps, exact-in swaps, and
    ///      exact-out fee-on-input swaps), `_simulateExecutableFullRangeSwap` enforces the identical
    ///      executability gate in a single pass. For discounted exact-out fee-on-output swaps where the pool
    ///      executes a smaller target than the gated undiscounted `coreOutputTarget`, the undiscounted target
    ///      is gated first via `revertIfFinalTargetIsNotExecutable` before simulating the reduced target.
    function calculateFinalQuoteCurve(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        SettlementPlan memory settlementPlan,
        PriceStop memory priceStop
    ) internal pure returns (CurveResult memory finalCurve) {
        if (amountSpecified == 0) {
            finalCurve.postSqrtPriceX96 = preSqrtPriceX96;
            return finalCurve;
        }

        int24 preTick = TickMath.getTickAtSqrtPrice(preSqrtPriceX96);
        uint256 gatedTarget = amountSpecified < 0 ? settlementPlan.coreInputTarget : settlementPlan.coreOutputTarget;
        uint256 finalTarget = poolExecutionTarget(amountSpecified, protocolFeeOnInput, settlementPlan);
        if (finalTarget != gatedTarget) {
            revertIfFinalTargetIsNotExecutable(
                activeLiquidity, preSqrtPriceX96, preTick, zeroForOne, amountSpecified, settlementPlan, priceStop
            );
        }
        return _simulateExecutableFullRangeSwap(
            activeLiquidity, preSqrtPriceX96, preTick, zeroForOne, amountSpecified < 0, finalTarget, priceStop
        );
    }

    /// @notice Derives the final per-party settlement for the core swap the plan targeted: what the user pays in,
    ///         what the user nets out, and the LP/protocol fees, one branch per fee path.
    /// @dev Final settlement by path, holding the same conservativeness invariant as the settlement plan (the fee
    ///      leg is never under-funded):
    ///      - exact-input, fee-on-input (amountSpecified < 0, protocolFeeOnInput=true): both fee legs were fixed
    ///        on the input side at plan time, so `lpFee`/`protocolFee` replay the plan's rounded split (protocol
    ///        share rounds DOWN, remainder to LP) and `userNetOutput` is the core gross output verbatim.
    ///      - exact-input, fee-on-output (amountSpecified < 0, protocolFeeOnInput=false): the LP fee was taken on
    ///        the input side, so only the protocol fee is deducted from the output: `userNetOutput` rounds DOWN on
    ///        the total/lp survival ratio — the output-side effective rate is the grossed-up
    ///        `protocolFeeBps / (BPS_BASE - lpFeeBps)`, not the bare bps — and `protocolFee` is the kept remainder.
    ///      - exact-output, fee-on-input (amountSpecified > 0, protocolFeeOnInput=true): `userInput` is
    ///        reverse-derived from the actual core input by the total-fee survival ratio, rounding UP so the fee
    ///        leg is never under-funded; that grossed-up input fee is split as on the exact-input path, and
    ///        `userNetOutput` is the core gross output verbatim, overfill included.
    ///      - exact-output, fee-on-output (amountSpecified > 0, protocolFeeOnInput=false): without a discount
    ///        `userInput` is reverse-derived the same way but on the lp-survival ratio, because the whole input
    ///        fee funds LP, and `protocolFee` stays fixed at plan time as `coreOutputTarget - requestedNetOutput`.
    ///        With a discount the pool filled the reduced `poolExecutionTarget`, so its core input is smaller
    ///        than the one the LP fee is defined on: `lpFee` is then the undiscounted fee the caller derived
    ///        from the undiscounted target and put in `settlementPlan.knownLpInputFee` (zero means it was not
    ///        supplied and reverts `FinalTargetNotMet`), `userInput` is the actual core input plus that fee,
    ///        and `userNetOutput` is the core gross output minus `protocolFee − discount`, overfill included.
    ///      `appliedInputFeeBps` selects the same fee leg the plan charged on the input side, so the gross-up
    ///      exactly inverts the plan's survival ratio; `largestCoreInput` is the largest core input whose
    ///      rounded-up gross-up still fits `uint256.max`, above which the reverse derivation is not representable.
    ///      `finalCurve` must describe the swap the pool executed for this plan, i.e. the one that fills
    ///      `poolExecutionTarget`; a shortfall against that target reverts `FinalTargetNotMet`.
    ///
    ///      Referral discount: every fee amount above is the undiscounted one. The plan's `discount` is then landed
    ///      on the trader's side (`applyDiscount`), `protocolFee` stays the gross fee, and `lpFee` never changes.
    function deriveFinalSettlement(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        FeeSplit memory feeSplit,
        SettlementPlan memory settlementPlan,
        CurveResult memory finalCurve
    ) internal pure returns (FinalSettlement memory finalSettlement) {
        if (feeSplit.totalFeeBps > FeeMath.BPS_BASE) revert InvalidFeeBps();
        if (amountSpecified == 0) return finalSettlement;

        if (amountSpecified < 0) {
            if (finalCurve.coreInput != settlementPlan.coreInputTarget) revert FinalTargetNotMet();
            finalSettlement.userInput = _absoluteExactInput(amountSpecified);
            finalSettlement.lpFee = settlementPlan.knownLpInputFee;
            if (protocolFeeOnInput) {
                finalSettlement.userNetOutput = finalCurve.coreGrossOutput;
                finalSettlement.protocolFee = settlementPlan.knownProtocolInputFee;
            } else {
                finalSettlement.userNetOutput = FullMath.mulDiv(
                    finalCurve.coreGrossOutput,
                    FeeMath.BPS_BASE - feeSplit.totalFeeBps,
                    FeeMath.BPS_BASE - feeSplit.lpFeeBps
                );
                finalSettlement.protocolFee = finalCurve.coreGrossOutput - finalSettlement.userNetOutput;
            }
        } else {
            if (finalCurve.coreGrossOutput < poolExecutionTarget(amountSpecified, protocolFeeOnInput, settlementPlan)) {
                revert FinalTargetNotMet();
            }
            uint256 requestedNetOutput = uint256(amountSpecified);

            if (!protocolFeeOnInput && settlementPlan.discount != 0) {
                // Exact-output, fee on the output, with a discount: the LP fee comes from the caller, because
                // the smaller core input the pool moved is not what that fee is defined on.
                uint256 grossProtocolFee = settlementPlan.coreOutputTarget - requestedNetOutput;
                if (settlementPlan.discount > grossProtocolFee) revert DiscountExceedsProtocolFee();
                uint256 undiscountedLpFee = settlementPlan.knownLpInputFee;
                if (undiscountedLpFee == 0) revert FinalTargetNotMet();
                finalSettlement.lpFee = undiscountedLpFee;
                finalSettlement.userInput = finalCurve.coreInput + undiscountedLpFee;
                finalSettlement.protocolFee = grossProtocolFee;
                // The hook keeps only `P − discount`; any output beyond the reduced target is the trader's.
                finalSettlement.userNetOutput =
                    finalCurve.coreGrossOutput - (grossProtocolFee - settlementPlan.discount);
            } else {
                uint256 appliedInputFeeBps = protocolFeeOnInput ? feeSplit.totalFeeBps : feeSplit.lpFeeBps;
                uint256 inputSurvivalBps = FeeMath.BPS_BASE - appliedInputFeeBps;
                uint256 largestCoreInput = FullMath.mulDiv(type(uint256).max, inputSurvivalBps, FeeMath.BPS_BASE);
                if (finalCurve.coreInput > largestCoreInput) revert AmountNotRepresentable();
                uint256 totalInputFee = inputLpFee(finalCurve.coreInput, appliedInputFeeBps);
                finalSettlement.userInput = finalCurve.coreInput + totalInputFee;

                if (protocolFeeOnInput) {
                    finalSettlement.userNetOutput = finalCurve.coreGrossOutput;
                    (finalSettlement.lpFee, finalSettlement.protocolFee) =
                        _splitRoundedInputFee(totalInputFee, feeSplit);
                } else {
                    finalSettlement.lpFee = totalInputFee;
                    finalSettlement.protocolFee = settlementPlan.coreOutputTarget - requestedNetOutput;
                    // Exact-output overfill is never charged again; it is added to the user's requested net output.
                    finalSettlement.userNetOutput = finalCurve.coreGrossOutput - finalSettlement.protocolFee;
                }
            }
        }

        return applyDiscount(finalSettlement, amountSpecified, protocolFeeOnInput, settlementPlan.discount);
    }

    /// @notice LP fee charged on the input side of a core swap: the fee-inclusive input of `coreInput` minus
    ///         `coreInput` itself, i.e. the gross-up fee on top of a core input.
    /// @dev Standard input-side gross-up formula, used by the paths that derive an input-side fee from a core
    ///      input: the exact-output reverse settlement and the undiscounted exact-output LP fee. Exact-input
    ///      paths fix their input fee from the gross input at plan time instead. The same request always yields
    ///      the same LP fee and a referral discount can never change it. Rounds up: the fee leg is never
    ///      under-funded. `lpFeeBps` must be below `FeeMath.BPS_BASE`.
    function inputLpFee(uint256 coreInput, uint256 lpFeeBps) internal pure returns (uint256 lpFee) {
        lpFee = FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - lpFeeBps) - coreInput;
    }

    /// @notice Lands a referral discount on the trader's side of a final settlement.
    /// @dev `discount` is an amount of the gross protocol fee P, in the fee currency (never basis points).
    ///      Reverts `DiscountExceedsProtocolFee` above `protocolFee`. `protocolFee` stays the gross fee and
    ///      `lpFee` is untouched; the treasury share is `protocolFee − rebate − discount`.
    ///      - exact-in, fee on output: the hook keeps `P − discount`, so the trader's net output grows by the
    ///        discount;
    ///      - exact-out, fee on input: the trader's input shrinks by the discount;
    ///      - exact-out, fee on output: nothing to adjust. The trader's output was never reduced (the smaller
    ///        hook reservation lowered the target the pool was asked for) and the settlement already priced
    ///        the smaller core swap;
    ///      - exact-in, fee on input: nothing to adjust — the discount already rides the core input the curve
    ///        was swapped for.
    function applyDiscount(
        FinalSettlement memory finalSettlement,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        uint256 discount
    ) internal pure returns (FinalSettlement memory) {
        if (discount > finalSettlement.protocolFee) revert DiscountExceedsProtocolFee();
        finalSettlement.discount = discount;
        if (!protocolFeeOnInput) {
            if (amountSpecified < 0) finalSettlement.userNetOutput += discount;
        } else if (amountSpecified > 0) {
            finalSettlement.userInput -= discount;
        }
        return finalSettlement;
    }

    function _splitRoundedInputFee(uint256 totalInputFee, FeeSplit memory feeSplit)
        private
        pure
        returns (uint256 lpFee, uint256 protocolFee)
    {
        if (feeSplit.totalFeeBps == 0) return (0, 0);
        protocolFee = FullMath.mulDiv(totalInputFee, feeSplit.protocolFeeBps, feeSplit.totalFeeBps);
        lpFee = totalInputFee - protocolFee;
    }

    function _absoluteExactInput(int256 amountSpecified) internal pure returns (uint256 absoluteAmount) {
        unchecked {
            // Exact-input uses the negative int256 range, whose minimum magnitude is one larger than int256.max.
            absoluteAmount = uint256(-amountSpecified);
        }
    }

    /// @dev Mirrors `TickBitmap.nextInitializedTickWithinOneWord` for Memeverse pools, relying on the
    ///      hook-enforced invariant that every pool holds a single full-range position
    ///      `[FULL_RANGE_LOWER_TICK, FULL_RANGE_UPPER_TICK]` at `DEFAULT_TICK_SPACING` with only those two
    ///      endpoint ticks initialized in the pool's tick bitmap.
    function _nextFullRangeTick(int24 tick, bool zeroForOne) private pure returns (int24 tickNext) {
        int24 compressed = TickBitmap.compress(tick, MemeversePoolKeyLib.DEFAULT_TICK_SPACING);
        uint8 bitPos;
        if (zeroForOne) {
            (, bitPos) = TickBitmap.position(compressed);
            tickNext = (compressed - int24(uint24(bitPos))) * MemeversePoolKeyLib.DEFAULT_TICK_SPACING;
            if (tickNext < MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK) {
                tickNext = MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK;
            }
            return tickNext;
        }
        unchecked {
            ++compressed;
        }
        (, bitPos) = TickBitmap.position(compressed);
        tickNext = (compressed + int24(uint24(type(uint8).max - bitPos))) * MemeversePoolKeyLib.DEFAULT_TICK_SPACING;
        if (tickNext > MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK) {
            tickNext = MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK;
        }
    }

    /// @dev Resolves the next non-zero-width word step toward `stopX96`, skipping zero-width boundary steps
    ///      when `sqrtPriceX96` already sits on a word-edge tick.
    function _nextWordStep(uint160 sqrtPriceX96, int24 tick, uint160 stopX96, bool zeroForOne)
        private
        pure
        returns (uint160 stepTargetX96, uint160 sqrtPriceNextX96, int24 nextTick)
    {
        while (true) {
            int24 tickNext = _nextFullRangeTick(tick, zeroForOne);
            sqrtPriceNextX96 = TickMath.getSqrtPriceAtTick(tickNext);
            unchecked {
                nextTick = zeroForOne ? tickNext - 1 : tickNext;
            }
            if (sqrtPriceX96 != sqrtPriceNextX96) {
                stepTargetX96 = SwapMath.getSqrtPriceTarget(zeroForOne, sqrtPriceNextX96, stopX96);
                return (stepTargetX96, sqrtPriceNextX96, nextTick);
            }
            tick = nextTick;
        }
    }

    function _stepSpecifiedCapacity(
        uint128 activeLiquidity,
        uint160 sqrtPriceX96,
        uint160 stepTargetX96,
        bool zeroForOne,
        bool exactIn
    ) private pure returns (uint256) {
        if (exactIn) {
            return zeroForOne
                ? SqrtPriceMath.getAmount0Delta(stepTargetX96, sqrtPriceX96, activeLiquidity, true)
                : SqrtPriceMath.getAmount1Delta(sqrtPriceX96, stepTargetX96, activeLiquidity, true);
        }
        return zeroForOne
            ? SqrtPriceMath.getAmount1Delta(stepTargetX96, sqrtPriceX96, activeLiquidity, false)
            : SqrtPriceMath.getAmount0Delta(sqrtPriceX96, stepTargetX96, activeLiquidity, false);
    }

    /// @dev Replays Uniswap v4 `Pool.swap` at zero core fee across the full-range tick bitmap up to
    ///      `priceStop`. Reverts `AmountNotRepresentable` if `targetAmount` exceeds the signed `int256` range,
    ///      and reverts `FinalTargetNotExecutable` if `targetAmount` cannot be completely filled or if the
    ///      post-swap price reaches a full-range endpoint.
    function _simulateExecutableFullRangeSwap(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        int24 preTick,
        bool zeroForOne,
        bool exactIn,
        uint256 targetAmount,
        PriceStop memory priceStop
    ) private pure returns (CurveResult memory curve) {
        if (targetAmount == 0) {
            curve.postSqrtPriceX96 = preSqrtPriceX96;
            return curve;
        }
        uint256 largestExactInput = uint256(1) << 255;
        if (exactIn ? targetAmount > largestExactInput : targetAmount > MAX_INT256) {
            revert AmountNotRepresentable();
        }

        uint160 sqrtPriceX96 = preSqrtPriceX96;
        int24 tick = preTick;
        uint160 stopX96 = priceStop.effectiveSqrtPriceStopX96;
        uint256 remaining = targetAmount;

        while (sqrtPriceX96 != stopX96) {
            (uint160 stepTargetX96,, int24 nextTick) = _nextWordStep(sqrtPriceX96, tick, stopX96, zeroForOne);
            int256 stepRemaining;
            if (exactIn) {
                // `remaining` is bounded above by `largestExactInput` and decreases monotonically across steps.
                // forge-lint: disable-next-line(unsafe-typecast)
                stepRemaining = remaining == largestExactInput ? type(int256).min : -int256(remaining);
            } else {
                // `remaining` is bounded above by `MAX_INT256` and decreases monotonically across steps.
                // forge-lint: disable-next-line(unsafe-typecast)
                stepRemaining = int256(remaining);
            }

            uint256 stepIn;
            uint256 stepOut;
            (sqrtPriceX96, stepIn, stepOut,) =
                SwapMath.computeSwapStep(sqrtPriceX96, stepTargetX96, activeLiquidity, stepRemaining, 0);

            curve.coreInput += stepIn;
            curve.coreGrossOutput += stepOut;
            unchecked {
                remaining -= exactIn ? stepIn : stepOut;
            }

            if (remaining == 0 || sqrtPriceX96 == stopX96) break;
            tick = nextTick;
        }

        if (remaining != 0 || (priceStop.stopsAtFullRangeEndpoint && sqrtPriceX96 == stopX96)) {
            revert FinalTargetNotExecutable();
        }
        curve.postSqrtPriceX96 = sqrtPriceX96;
    }
}
