// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {FeeMath} from "./FeeMath.sol";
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

        uint160 endpoint = zeroForOne ? _fullRangeLowerSqrtPriceX96() : _fullRangeUpperSqrtPriceX96();
        (curveResult.postSqrtPriceX96, curveResult.coreInput, curveResult.coreGrossOutput,) =
            SwapMath.computeSwapStep(preSqrtPriceX96, endpoint, activeLiquidity, amountSpecified, 0);
        if (amountSpecified > 0 && curveResult.coreGrossOutput != uint256(amountSpecified)) {
            revert FinalTargetNotExecutable();
        }
    }

    /// @notice Core input an exact-output swap needs to deliver `undiscountedCoreOutputTarget`, read off the
    ///         v4 curve from the pre-swap price by replaying one curve step.
    /// @dev This is the core input of the same exact-output request without a referral discount. A swap whose
    ///      fee is on the output and that carries a discount moves a smaller target, yet its LP fee has to
    ///      equal the undiscounted one, so that fee is derived from this input (`inputLpFee`) and never from
    ///      the core input the pool actually moved.
    ///      The step targets the pool's full-range endpoint on purpose. A trader price limit must not be the
    ///      target: it only bounds where the price may stop, while the input of a fully filled target does not
    ///      depend on it.
    ///      Known limit, shared with the quote curve functions of this library: the replay is a single step.
    ///      The pool core steps once per tick-bitmap word (256 x tickSpacing ticks) and rounds the price at
    ///      the end of every step, so when the price path of the target crosses a word edge the core runs two
    ///      or more steps and its input for that target differs from this one by rounding dust. The LP fee
    ///      derived here inherits that difference, so it can be a few wei off the fee the core's own input
    ///      would give. Away from a word edge both agree exactly.
    ///      Reverts `FinalTargetNotExecutable` unless the step returns exactly the target: an output the
    ///      position cannot deliver would otherwise be read as the input of the capped output and understate
    ///      the LP fee.
    function calculateUndiscountedExactOutCoreInput(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint256 undiscountedCoreOutputTarget
    ) internal pure returns (uint256 coreInput) {
        uint256 finalTarget = undiscountedCoreOutputTarget;
        if (finalTarget > uint256(type(int256).max)) revert AmountNotRepresentable();
        if (finalTarget == 0) return 0;
        int256 amountRemaining;
        amountRemaining = int256(finalTarget);
        coreInput =
        calculateOriginalRequestCurve(activeLiquidity, preSqrtPriceX96, zeroForOne, amountRemaining).coreInput;
    }

    /// @notice Seeds `SettlementPlan.knownLpInputFee` with the undiscounted LP fee of an exact-output swap
    ///         whose protocol fee is on the output and that carries a referral discount, and returns the
    ///         undiscounted core input that fee is priced on.
    /// @dev Execution and quote both derive this fee through the helper so both run the same two steps on
    ///      the undiscounted core output target: replay the target into its core input
    ///      (`calculateUndiscountedExactOutCoreInput`) and price the input-side LP fee on that input
    ///      (`inputLpFee`). The plan is updated through its memory reference; the returned core input lets
    ///      execution also bound the undiscounted user input.
    function seedUndiscountedExactOutLpFee(
        SettlementPlan memory self,
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint256 lpFeeBps
    ) internal pure returns (uint256 undiscountedCoreInput) {
        undiscountedCoreInput = calculateUndiscountedExactOutCoreInput(
            activeLiquidity, preSqrtPriceX96, zeroForOne, self.coreOutputTarget
        );
        self.knownLpInputFee = inputLpFee(undiscountedCoreInput, lpFeeBps);
    }

    function calculateCapacity(uint128 activeLiquidity, uint160 preSqrtPriceX96, bool zeroForOne, uint160 rawLimitX96)
        internal
        pure
        returns (CapacityResult memory capacityResult)
    {
        if (activeLiquidity == 0) revert InvalidActiveLiquidity();

        uint160 lowerEndpoint = _fullRangeLowerSqrtPriceX96();
        uint160 upperEndpoint = _fullRangeUpperSqrtPriceX96();
        if (preSqrtPriceX96 < lowerEndpoint || preSqrtPriceX96 >= upperEndpoint) revert InvalidPreSqrtPrice();
        validateRawSqrtPriceLimit(zeroForOne, rawLimitX96, preSqrtPriceX96);

        if (zeroForOne) {
            capacityResult.effectiveSqrtPriceStopX96 = rawLimitX96 > lowerEndpoint ? rawLimitX96 : lowerEndpoint;
            capacityResult.stopsAtFullRangeEndpoint = capacityResult.effectiveSqrtPriceStopX96 == lowerEndpoint;
            capacityResult.inputCapacity = SqrtPriceMath.getAmount0Delta(
                capacityResult.effectiveSqrtPriceStopX96, preSqrtPriceX96, activeLiquidity, true
            );
            capacityResult.outputCapacity = SqrtPriceMath.getAmount1Delta(
                capacityResult.effectiveSqrtPriceStopX96, preSqrtPriceX96, activeLiquidity, false
            );
            return capacityResult;
        }

        capacityResult.effectiveSqrtPriceStopX96 = rawLimitX96 < upperEndpoint ? rawLimitX96 : upperEndpoint;
        capacityResult.stopsAtFullRangeEndpoint = capacityResult.effectiveSqrtPriceStopX96 == upperEndpoint;
        capacityResult.inputCapacity = SqrtPriceMath.getAmount1Delta(
            preSqrtPriceX96, capacityResult.effectiveSqrtPriceStopX96, activeLiquidity, true
        );
        capacityResult.outputCapacity = SqrtPriceMath.getAmount0Delta(
            preSqrtPriceX96, capacityResult.effectiveSqrtPriceStopX96, activeLiquidity, false
        );
    }

    /// @dev Replays the fee-free final step against the direction-specific capacity stop before v4 narrows its delta.
    ///      An exact-output plan is gated on its undiscounted `coreOutputTarget`. The swap the pool executes for
    ///      such a plan is never larger than that target, so this gate alone decides executability: a referral
    ///      discount can neither rescue a rejected request nor break an executable one.
    function revertIfFinalTargetIsNotExecutable(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        int256 amountSpecified,
        SettlementPlan memory settlementPlan,
        CapacityResult memory capacityResult
    ) internal pure {
        if (amountSpecified == 0) return;
        uint256 finalTarget = amountSpecified < 0 ? settlementPlan.coreInputTarget : settlementPlan.coreOutputTarget;
        uint256 capacity = amountSpecified < 0 ? capacityResult.inputCapacity : capacityResult.outputCapacity;
        if (finalTarget > capacity || (capacityResult.stopsAtFullRangeEndpoint && finalTarget == capacity)) {
            revert FinalTargetNotExecutable();
        }
        if (!capacityResult.stopsAtFullRangeEndpoint) return;

        int256 amountRemaining = amountSpecified < 0 ? -int256(finalTarget) : int256(finalTarget);
        (uint160 postSqrtPriceX96,,,) = SwapMath.computeSwapStep(
            preSqrtPriceX96, capacityResult.effectiveSqrtPriceStopX96, activeLiquidity, amountRemaining, 0
        );
        // v4's exact-output price step rounds in the overshoot direction, so with output capacity rounded
        // down, the post-swap price can land exactly on the endpoint even though target < capacity held
        // above; landing there means the full-range position is exhausted by rounding dust. The capacity
        // gate above already established capacityResult.stopsAtFullRangeEndpoint == true on this path, so
        // only this price check remains.
        if (postSqrtPriceX96 == capacityResult.effectiveSqrtPriceStopX96) {
            revert FinalTargetNotExecutable();
        }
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

    function calculateFinalQuoteCurve(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        SettlementPlan memory settlementPlan,
        CurveResult memory originalCurve,
        CapacityResult memory capacityResult
    ) internal pure returns (CurveResult memory finalCurve) {
        if (amountSpecified == 0) {
            finalCurve.postSqrtPriceX96 = preSqrtPriceX96;
            return finalCurve;
        }
        revertIfFinalTargetIsNotExecutable(
            activeLiquidity, preSqrtPriceX96, amountSpecified, settlementPlan, capacityResult
        );

        uint256 originalTarget = amountSpecified < 0 ? _absoluteExactInput(amountSpecified) : uint256(amountSpecified);
        uint256 finalTarget = poolExecutionTarget(amountSpecified, protocolFeeOnInput, settlementPlan);
        bool originalEndsStrictlyInside = zeroForOne
            ? originalCurve.postSqrtPriceX96 > capacityResult.effectiveSqrtPriceStopX96
            : originalCurve.postSqrtPriceX96 < capacityResult.effectiveSqrtPriceStopX96;
        if (finalTarget == originalTarget && originalEndsStrictlyInside) return originalCurve;

        int256 amountRemaining;
        if (amountSpecified < 0) {
            uint256 largestExactInput = uint256(1) << 255;
            if (finalTarget > largestExactInput) revert AmountNotRepresentable();
            amountRemaining = finalTarget == largestExactInput ? type(int256).min : -int256(finalTarget);
        } else {
            if (finalTarget > uint256(type(int256).max)) revert AmountNotRepresentable();
            amountRemaining = int256(finalTarget);
        }

        (finalCurve.postSqrtPriceX96, finalCurve.coreInput, finalCurve.coreGrossOutput,) = SwapMath.computeSwapStep(
            preSqrtPriceX96, capacityResult.effectiveSqrtPriceStopX96, activeLiquidity, amountRemaining, 0
        );
        if (amountSpecified < 0 ? finalCurve.coreInput != finalTarget : finalCurve.coreGrossOutput != finalTarget) {
            revert FinalTargetNotExecutable();
        }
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

    function _fullRangeLowerSqrtPriceX96() private pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK);
    }

    function _fullRangeUpperSqrtPriceX96() private pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK);
    }
}
