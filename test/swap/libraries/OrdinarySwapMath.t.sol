// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {FeeMath} from "../../../src/swap/libraries/FeeMath.sol";
import {LiquidityQuote} from "../../../src/swap/libraries/LiquidityQuote.sol";
import {MemeversePoolKeyLib} from "../../../src/swap/libraries/MemeversePoolKeyLib.sol";
import {OrdinarySwapMath} from "../../../src/swap/libraries/OrdinarySwapMath.sol";

/// @notice Focused tests for ordinary dynamic-swap fee algebra, capacity, and quote curves.
contract OrdinarySwapMathTest is Test {
    using TickBitmap for mapping(int16 => uint256);

    uint128 internal constant ACTIVE_LIQUIDITY = 1e18;
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    mapping(int16 => uint256) internal syntheticFullRangeBitmap;

    /// @dev Both states of one exact-output request whose fee is on the output, plus the curve amounts of
    ///      each, computed with v4's own swap step.
    struct ExactOutCase {
        int256 amountSpecified;
        bool zeroForOne;
        uint256 requestedNetOutput;
        uint256 grossProtocolFee;
        uint256 discountedTarget;
        uint256 undiscountedCoreInput;
        uint256 discountedCoreInput;
        uint256 undiscountedLpFee;
        OrdinarySwapMath.FeeSplit feeSplit;
        OrdinarySwapMath.SettlementPlan plain;
        OrdinarySwapMath.SettlementPlan discounted;
        OrdinarySwapMath.CurveResult plainCurve;
        OrdinarySwapMath.CurveResult discountedCurve;
        OrdinarySwapMath.FinalSettlement plainSettlement;
        OrdinarySwapMath.FinalSettlement discountedSettlement;
    }

    /// @dev Both states of one request on any of the four fee paths, with its final settlements.
    struct PathCase {
        /// @dev 0 = exact-in / fee on input, 1 = exact-in / fee on output, 2 = exact-out / fee on input,
        ///      3 = exact-out / fee on output.
        uint8 path;
        int256 amountSpecified;
        bool exactIn;
        bool feeOnInput;
        uint256 amount;
        uint256 rebate;
        uint256 grossProtocolFee;
        OrdinarySwapMath.FeeSplit feeSplit;
        OrdinarySwapMath.SettlementPlan plain;
        OrdinarySwapMath.SettlementPlan discounted;
        OrdinarySwapMath.CurveResult plainCurve;
        OrdinarySwapMath.CurveResult discountedCurve;
        OrdinarySwapMath.FinalSettlement plainSettlement;
        OrdinarySwapMath.FinalSettlement discountedSettlement;
    }

    function testDeriveFeeSplitUsesSharedProtocolShareAndRejectsFeesAboveOneHundredPercent() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        assertEq(split.totalFeeBps, 215, "total fee");
        assertEq(
            split.protocolFeeBps, FullMath.mulDiv(215, FeeMath.PROTOCOL_FEE_SHARE_BPS, FeeMath.BPS_BASE), "protocol"
        );
        assertEq(split.lpFeeBps, split.totalFeeBps - split.protocolFeeBps, "lp remainder");

        vm.expectRevert(OrdinarySwapMath.InvalidFeeBps.selector);
        this.exposedDeriveFeeSplit(FeeMath.BPS_BASE + 1);
    }

    function testExactInputInputFeeUsesFloorCoreTargetAndSplitsRoundedFeeWithLpRemainder() external pure {
        uint256 requestedGrossInput = 10_003;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(requestedGrossInput), true, split);
        uint256 expectedCoreInput =
            FullMath.mulDiv(requestedGrossInput, FeeMath.BPS_BASE - split.totalFeeBps, FeeMath.BPS_BASE);
        uint256 totalInputFee = requestedGrossInput - expectedCoreInput;
        uint256 expectedProtocolFee = FullMath.mulDiv(totalInputFee, split.protocolFeeBps, split.totalFeeBps);

        assertEq(plan.coreInputTarget, expectedCoreInput, "core input floor");
        assertEq(plan.coreOutputTarget, 0, "no output target");
        assertEq(plan.knownProtocolInputFee, expectedProtocolFee, "protocol share floor");
        assertEq(plan.knownLpInputFee, totalInputFee - expectedProtocolFee, "lp receives remainder");

        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            -int256(requestedGrossInput),
            true,
            split,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: expectedCoreInput, coreGrossOutput: 8_765, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(settlement.userInput, requestedGrossInput, "user gross input");
        assertEq(settlement.userNetOutput, 8_765, "core output is user output");
        assertEq(settlement.protocolFee, expectedProtocolFee, "protocol input fee");
        assertEq(settlement.lpFee, totalInputFee - expectedProtocolFee, "lp input fee");
    }

    function testExactInputOutputFeeUsesLpSurvivalAndOutputRemainder() external pure {
        uint256 requestedGrossInput = 10_003;
        uint256 coreGrossOutput = 8_765;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(requestedGrossInput), false, split);
        uint256 expectedCoreInput =
            FullMath.mulDiv(requestedGrossInput, FeeMath.BPS_BASE - split.lpFeeBps, FeeMath.BPS_BASE);
        uint256 expectedUserOutput =
            FullMath.mulDiv(coreGrossOutput, FeeMath.BPS_BASE - split.totalFeeBps, FeeMath.BPS_BASE - split.lpFeeBps);

        assertEq(plan.coreInputTarget, expectedCoreInput, "core input after lp fee");
        assertEq(plan.knownLpInputFee, requestedGrossInput - expectedCoreInput, "known lp input fee");
        assertEq(plan.knownProtocolInputFee, 0, "protocol fee is output currency");

        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            -int256(requestedGrossInput),
            false,
            split,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: expectedCoreInput, coreGrossOutput: coreGrossOutput, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(settlement.userInput, requestedGrossInput, "user gross input");
        assertEq(settlement.userNetOutput, expectedUserOutput, "net output floor");
        assertEq(settlement.lpFee, requestedGrossInput - expectedCoreInput, "lp input fee");
        assertEq(settlement.protocolFee, coreGrossOutput - expectedUserOutput, "protocol receives output remainder");
    }

    function testExactOutputInputFeeGrossesUpInputAndGivesOverfillToUser() external pure {
        uint256 requestedNetOutput = 7_777;
        uint256 coreInput = 8_765;
        uint256 outputOverfill = 11;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(int256(requestedNetOutput), true, split);
        uint256 expectedUserInput =
            FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - split.totalFeeBps);
        uint256 totalInputFee = expectedUserInput - coreInput;
        uint256 expectedProtocolFee = FullMath.mulDiv(totalInputFee, split.protocolFeeBps, split.totalFeeBps);

        assertEq(plan.coreOutputTarget, requestedNetOutput, "net output is core target");
        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            int256(requestedNetOutput),
            true,
            split,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: coreInput,
                coreGrossOutput: requestedNetOutput + outputOverfill,
                postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(settlement.userInput, expectedUserInput, "grossed-up user input");
        assertEq(settlement.userNetOutput, requestedNetOutput + outputOverfill, "overfill belongs to user");
        assertEq(settlement.protocolFee, expectedProtocolFee, "protocol share floor");
        assertEq(settlement.lpFee, totalInputFee - expectedProtocolFee, "lp remainder");
    }

    function testExactOutputOutputFeeGrossesUpTargetAndDoesNotChargeOverfill() external pure {
        uint256 requestedNetOutput = 7_777;
        uint256 coreInput = 8_765;
        uint256 outputOverfill = 11;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(int256(requestedNetOutput), false, split);
        uint256 expectedGrossOutput = FullMath.mulDivRoundingUp(
            requestedNetOutput, FeeMath.BPS_BASE - split.lpFeeBps, FeeMath.BPS_BASE - split.totalFeeBps
        );
        uint256 expectedUserInput =
            FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - split.lpFeeBps);
        uint256 fixedProtocolFee = expectedGrossOutput - requestedNetOutput;

        assertEq(plan.coreOutputTarget, expectedGrossOutput, "gross output target ceil");
        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            int256(requestedNetOutput),
            false,
            split,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: coreInput,
                coreGrossOutput: expectedGrossOutput + outputOverfill,
                postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(settlement.userInput, expectedUserInput, "input grossed up for lp fee");
        assertEq(settlement.userNetOutput, requestedNetOutput + outputOverfill, "overfill belongs to user");
        assertEq(settlement.lpFee, expectedUserInput - coreInput, "lp input fee");
        assertEq(settlement.protocolFee, fixedProtocolFee, "protocol fee fixed before overfill");
    }

    function testZeroFeeIsIdentityForEverySettlementPath() external pure {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(0);
        for (uint256 requestKind; requestKind < 2; ++requestKind) {
            for (uint256 feeSide; feeSide < 2; ++feeSide) {
                bool exactInput = requestKind == 0;
                bool protocolFeeOnInput = feeSide == 0;
                int256 amountSpecified = exactInput ? -int256(101) : int256(101);
                OrdinarySwapMath.SettlementPlan memory plan =
                    OrdinarySwapMath.deriveSettlementPlan(amountSpecified, protocolFeeOnInput, split);
                OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.CurveResult({
                    coreInput: exactInput ? 101 : 99,
                    coreGrossOutput: exactInput ? 99 : 101,
                    postSqrtPriceX96: SQRT_PRICE_1_1 - 1
                });
                OrdinarySwapMath.FinalSettlement memory settlement =
                    OrdinarySwapMath.deriveFinalSettlement(amountSpecified, protocolFeeOnInput, split, plan, curve);

                assertEq(settlement.userInput, curve.coreInput, "identity input");
                assertEq(settlement.userNetOutput, curve.coreGrossOutput, "identity output");
                assertEq(settlement.lpFee, 0, "zero lp fee");
                assertEq(settlement.protocolFee, 0, "zero protocol fee");
            }
        }
    }

    function testOneWeiAndOneHundredPercentBoundaries() external {
        OrdinarySwapMath.FeeSplit memory zeroFee = OrdinarySwapMath.deriveFeeSplit(0);
        OrdinarySwapMath.SettlementPlan memory oneWeiPlan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(1), true, zeroFee);
        assertEq(oneWeiPlan.coreInputTarget, 1, "one wei core input allowed");

        OrdinarySwapMath.FeeSplit memory dustFee = OrdinarySwapMath.deriveFeeSplit(3);
        OrdinarySwapMath.SettlementPlan memory grossedDust =
            OrdinarySwapMath.deriveSettlementPlan(int256(1), false, dustFee);
        assertEq(grossedDust.coreOutputTarget, 2, "sub-wei output fee rounds gross target up");

        OrdinarySwapMath.FeeSplit memory fullFee = OrdinarySwapMath.deriveFeeSplit(FeeMath.BPS_BASE);
        vm.expectRevert(OrdinarySwapMath.ZeroCoreInput.selector);
        this.exposedDeriveSettlementPlan(-int256(1), true, fullFee);

        OrdinarySwapMath.SettlementPlan memory outputFeePlan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(10_000), false, fullFee);
        OrdinarySwapMath.FinalSettlement memory outputFeeSettlement = OrdinarySwapMath.deriveFinalSettlement(
            -int256(10_000),
            false,
            fullFee,
            outputFeePlan,
            OrdinarySwapMath.CurveResult({
                coreInput: outputFeePlan.coreInputTarget, coreGrossOutput: 1_000, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(outputFeeSettlement.userNetOutput, 0, "full fee output rounds to zero");
        assertEq(outputFeeSettlement.protocolFee, 1_000, "entire output is protocol fee");

        vm.expectRevert(OrdinarySwapMath.ExactOutputAtFullFee.selector);
        this.exposedDeriveSettlementPlan(int256(1), true, fullFee);
        vm.expectRevert(OrdinarySwapMath.ExactOutputAtFullFee.selector);
        this.exposedDeriveSettlementPlan(int256(1), false, fullFee);
    }

    function testExactOutputTargetMustFitPositiveInt256() external {
        OrdinarySwapMath.FeeSplit memory almostFullFee = OrdinarySwapMath.deriveFeeSplit(FeeMath.BPS_BASE - 1);

        vm.expectRevert(OrdinarySwapMath.AmountNotRepresentable.selector);
        this.exposedDeriveSettlementPlan(type(int256).max, false, almostFullFee);
    }

    function testRawPriceLimitValidationRejectsZeroGlobalEndpointsWrongDirectionAndCurrentPrice() external {
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(true, 0, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(true, TickMath.MIN_SQRT_PRICE, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(true, SQRT_PRICE_1_1 + 1, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(true, SQRT_PRICE_1_1, SQRT_PRICE_1_1);

        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(false, 0, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(false, TickMath.MAX_SQRT_PRICE, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(false, SQRT_PRICE_1_1 - 1, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidRawSqrtPriceLimit.selector);
        this.exposedValidateRawSqrtPriceLimit(false, SQRT_PRICE_1_1, SQRT_PRICE_1_1);
    }

    function testCapacityMatchesV4DeltasForInternalLimitsInBothDirections() external pure {
        uint160 lowerInternalLimit = TickMath.getSqrtPriceAtTick(-200);
        uint160 upperInternalLimit = TickMath.getSqrtPriceAtTick(200);

        OrdinarySwapMath.CapacityResult memory zeroForOneCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, lowerInternalLimit);
        assertEq(
            zeroForOneCapacity.inputCapacity,
            SqrtPriceMath.getAmount0Delta(lowerInternalLimit, SQRT_PRICE_1_1, ACTIVE_LIQUIDITY, true),
            "zeroForOne input round up"
        );
        assertEq(
            zeroForOneCapacity.outputCapacity,
            SqrtPriceMath.getAmount1Delta(lowerInternalLimit, SQRT_PRICE_1_1, ACTIVE_LIQUIDITY, false),
            "zeroForOne output round down"
        );
        assertEq(zeroForOneCapacity.effectiveSqrtPriceStopX96, lowerInternalLimit, "lower internal stop");
        assertFalse(zeroForOneCapacity.stopsAtFullRangeEndpoint, "lower stop is internal");

        OrdinarySwapMath.CapacityResult memory oneForZeroCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, false, upperInternalLimit);
        assertEq(
            oneForZeroCapacity.inputCapacity,
            SqrtPriceMath.getAmount1Delta(SQRT_PRICE_1_1, upperInternalLimit, ACTIVE_LIQUIDITY, true),
            "oneForZero input round up"
        );
        assertEq(
            oneForZeroCapacity.outputCapacity,
            SqrtPriceMath.getAmount0Delta(SQRT_PRICE_1_1, upperInternalLimit, ACTIVE_LIQUIDITY, false),
            "oneForZero output round down"
        );
        assertEq(oneForZeroCapacity.effectiveSqrtPriceStopX96, upperInternalLimit, "upper internal stop");
        assertFalse(oneForZeroCapacity.stopsAtFullRangeEndpoint, "upper stop is internal");
    }

    function testCapacityClipsOutwardLimitsToSharedFullRangeEndpoints() external pure {
        uint160 lowerEndpoint = _lowerEndpoint();
        uint160 upperEndpoint = _upperEndpoint();

        OrdinarySwapMath.CapacityResult memory zeroForOneCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, lowerEndpoint - 1);
        assertEq(zeroForOneCapacity.effectiveSqrtPriceStopX96, lowerEndpoint, "clip to lower endpoint");
        assertTrue(zeroForOneCapacity.stopsAtFullRangeEndpoint, "lower endpoint marker");

        OrdinarySwapMath.CapacityResult memory oneForZeroCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, false, upperEndpoint + 1);
        assertEq(oneForZeroCapacity.effectiveSqrtPriceStopX96, upperEndpoint, "clip to upper endpoint");
        assertTrue(oneForZeroCapacity.stopsAtFullRangeEndpoint, "upper endpoint marker");
    }

    function testCapacityAllowsLowerEndpointPrePriceOnlyForAnInwardMove() external pure {
        uint160 lowerEndpoint = _lowerEndpoint();
        uint160 inwardLimit = TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK + 200);

        OrdinarySwapMath.CapacityResult memory inwardCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, lowerEndpoint, false, inwardLimit);
        assertGt(inwardCapacity.inputCapacity, 0, "inward input capacity");
        assertGt(inwardCapacity.outputCapacity, 0, "inward output capacity");

        OrdinarySwapMath.CapacityResult memory outwardCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, lowerEndpoint, true, lowerEndpoint - 1);
        assertEq(outwardCapacity.inputCapacity, 0, "no outward input capacity");
        assertEq(outwardCapacity.outputCapacity, 0, "no outward output capacity");
        assertTrue(outwardCapacity.stopsAtFullRangeEndpoint, "outward stop is endpoint");
    }

    function testCapacityRejectsZeroLiquidityAndPrePricesOutsideTheActiveFullRange() external {
        uint160 lowerEndpoint = _lowerEndpoint();
        uint160 upperEndpoint = _upperEndpoint();

        vm.expectRevert(OrdinarySwapMath.InvalidActiveLiquidity.selector);
        this.exposedCalculateCapacity(0, SQRT_PRICE_1_1, true, lowerEndpoint);
        vm.expectRevert(OrdinarySwapMath.InvalidPreSqrtPrice.selector);
        this.exposedCalculateCapacity(ACTIVE_LIQUIDITY, lowerEndpoint - 1, false, SQRT_PRICE_1_1);
        vm.expectRevert(OrdinarySwapMath.InvalidPreSqrtPrice.selector);
        this.exposedCalculateCapacity(ACTIVE_LIQUIDITY, upperEndpoint, true, SQRT_PRICE_1_1);
    }

    function testInternalCapacityEqualityIsExecutableButFullRangeEqualityReverts() external {
        uint160 internalStop = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.CapacityResult memory internalCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalStop);
        OrdinarySwapMath.PriceStop memory internalPriceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalStop);
        OrdinarySwapMath.SettlementPlan memory exactInputAtInternal = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: internalCapacity.inputCapacity,
            coreOutputTarget: 0,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY,
            SQRT_PRICE_1_1,
            TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1),
            true,
            -int256(internalCapacity.inputCapacity),
            exactInputAtInternal,
            internalPriceStop
        );

        OrdinarySwapMath.CapacityResult memory endpointCapacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, _lowerEndpoint());
        OrdinarySwapMath.PriceStop memory endpointPriceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, _lowerEndpoint());
        OrdinarySwapMath.SettlementPlan memory exactInputAtEndpoint = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: endpointCapacity.inputCapacity,
            coreOutputTarget: 0,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY,
            SQRT_PRICE_1_1,
            TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1),
            true,
            -int256(endpointCapacity.inputCapacity),
            exactInputAtEndpoint,
            endpointPriceStop
        );

        // At ACTIVE_LIQUIDITY = 1e18 the words adjacent to lowerEndpoint have zero exact-out capacity
        // (floor(L * deltaSqrtP / Q96) == 0), so endpointCapacity.outputCapacity settles before reaching
        // lowerEndpoint, while +1 wei exhausts the full-range position and reverts.
        OrdinarySwapMath.SettlementPlan memory exactOutputPastEndpoint = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: 0,
            coreOutputTarget: endpointCapacity.outputCapacity + 1,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY,
            SQRT_PRICE_1_1,
            TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1),
            true,
            int256(endpointCapacity.outputCapacity + 1),
            exactOutputPastEndpoint,
            endpointPriceStop
        );

        // With enough liquidity that the final word ending at lowerEndpoint has non-zero output capacity,
        // exact equality with endpointCapacity.outputCapacity lands on lowerEndpoint and reverts.
        uint128 deepLiquidity = 1e24;
        OrdinarySwapMath.CapacityResult memory deepEndpointCapacity =
            OrdinarySwapMath.calculateCapacity(deepLiquidity, SQRT_PRICE_1_1, true, _lowerEndpoint());
        OrdinarySwapMath.PriceStop memory deepEndpointPriceStop =
            OrdinarySwapMath.resolvePriceStop(deepLiquidity, SQRT_PRICE_1_1, true, _lowerEndpoint());
        OrdinarySwapMath.SettlementPlan memory exactOutputAtDeepEndpoint = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: 0,
            coreOutputTarget: deepEndpointCapacity.outputCapacity,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            deepLiquidity,
            SQRT_PRICE_1_1,
            TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1),
            true,
            int256(deepEndpointCapacity.outputCapacity),
            exactOutputAtDeepEndpoint,
            deepEndpointPriceStop
        );
    }

    function testOriginalExactInputCurveSaturatesAtFullRangeEndpointInBothDirections() external pure {
        for (uint256 direction; direction < 2; ++direction) {
            bool zeroForOne = direction == 0;
            uint160 endpoint = zeroForOne ? _lowerEndpoint() : _upperEndpoint();
            uint256 endpointInputCapacity = zeroForOne
                ? SqrtPriceMath.getAmount0Delta(endpoint, SQRT_PRICE_1_1, ACTIVE_LIQUIDITY, true)
                : SqrtPriceMath.getAmount1Delta(SQRT_PRICE_1_1, endpoint, ACTIVE_LIQUIDITY, true);
            OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.calculateOriginalRequestCurve(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, -int256(endpointInputCapacity + 1)
            );

            assertEq(curve.coreInput, endpointInputCapacity, "input saturates at endpoint capacity");
            assertEq(curve.postSqrtPriceX96, endpoint, "post price saturates at endpoint");
        }
    }

    function testOriginalExactOutputCurveAllowsEndpointEqualityButRejectsExcessCapacity() external {
        for (uint256 direction; direction < 2; ++direction) {
            bool zeroForOne = direction == 0;
            uint160 endpoint = zeroForOne ? _lowerEndpoint() : _upperEndpoint();
            uint256 endpointOutputCapacity = zeroForOne
                ? SqrtPriceMath.getAmount1Delta(endpoint, SQRT_PRICE_1_1, ACTIVE_LIQUIDITY, false)
                : SqrtPriceMath.getAmount0Delta(SQRT_PRICE_1_1, endpoint, ACTIVE_LIQUIDITY, false);
            OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.calculateOriginalRequestCurve(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, int256(endpointOutputCapacity)
            );
            assertEq(curve.coreGrossOutput, endpointOutputCapacity, "endpoint output capacity");
            assertEq(curve.postSqrtPriceX96, endpoint, "selection curve may reach endpoint");

            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateOriginalRequestCurve(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, int256(endpointOutputCapacity + 1)
            );
        }
    }

    function testFinalQuoteMatchesExactSwapStepForInternalLimit() external pure {
        int256 amountSpecified = -int256(1e12);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(0);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(amountSpecified, true, split);
        uint160 rawLimit = TickMath.getSqrtPriceAtTick(-400);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, rawLimit);
        (uint160 expectedPost, uint256 expectedInput, uint256 expectedOutput,) =
            SwapMath.computeSwapStep(SQRT_PRICE_1_1, rawLimit, ACTIVE_LIQUIDITY, amountSpecified, 0);

        OrdinarySwapMath.CurveResult memory finalCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, true, plan, priceStop
        );
        assertEq(finalCurve.coreInput, expectedInput, "exact swap step input");
        assertEq(finalCurve.coreGrossOutput, expectedOutput, "exact swap step output");
        assertEq(finalCurve.postSqrtPriceX96, expectedPost, "exact swap step post price");
    }

    function testFinalQuoteUsesV4SwapStepForTransformedTargetAndInternalEquality() external pure {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        int256 amountSpecified = -int256(1e12);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(amountSpecified, true, split);
        uint160 rawLimit = TickMath.getSqrtPriceAtTick(-400);
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, rawLimit);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, rawLimit);
        (uint160 expectedPost, uint256 expectedInput, uint256 expectedOutput,) =
            SwapMath.computeSwapStep(SQRT_PRICE_1_1, rawLimit, ACTIVE_LIQUIDITY, -int256(plan.coreInputTarget), 0);

        OrdinarySwapMath.CurveResult memory finalCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, true, plan, priceStop
        );
        assertEq(finalCurve.coreInput, expectedInput, "swap step input");
        assertEq(finalCurve.coreGrossOutput, expectedOutput, "swap step output");
        assertEq(finalCurve.postSqrtPriceX96, expectedPost, "swap step post price");

        OrdinarySwapMath.SettlementPlan memory equalityPlan = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: capacity.inputCapacity,
            coreOutputTarget: 0,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        OrdinarySwapMath.CurveResult memory equalityCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, -int256(capacity.inputCapacity), true, equalityPlan, priceStop
        );
        assertEq(equalityCurve.coreInput, capacity.inputCapacity, "internal equality input");
        assertEq(equalityCurve.postSqrtPriceX96, rawLimit, "internal equality reaches limit");
    }

    function testFinalQuoteRejectsExactOutputThatRoundsToFullRangeEndpoint() external {
        uint128 maxLiquidity = Pool.tickSpacingToMaxLiquidityPerTick(MemeversePoolKeyLib.DEFAULT_TICK_SPACING);
        uint160 lowerEndpoint = _lowerEndpoint();
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(maxLiquidity, SQRT_PRICE_1_1, true, lowerEndpoint);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(maxLiquidity, SQRT_PRICE_1_1, true, lowerEndpoint);
        uint256 coreOutputTarget = capacity.outputCapacity - 1;
        OrdinarySwapMath.FeeSplit memory zeroFee = OrdinarySwapMath.deriveFeeSplit(0);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(int256(coreOutputTarget), true, zeroFee);

        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedCalculateFinalQuoteCurve(
            maxLiquidity, SQRT_PRICE_1_1, true, int256(coreOutputTarget), true, plan, priceStop
        );
    }

    function testFinalQuoteAllowsExactOutputEqualityAtInternalUserLimit() external pure {
        uint160 internalLimit = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit);
        int256 amountSpecified = int256(capacity.outputCapacity - 1);
        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: 0,
            coreOutputTarget: capacity.outputCapacity,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });

        OrdinarySwapMath.CurveResult memory finalCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, true, plan, priceStop
        );
        assertEq(finalCurve.coreGrossOutput, capacity.outputCapacity, "internal output capacity equality");
        assertEq(finalCurve.postSqrtPriceX96, internalLimit, "internal equality reaches user limit");
    }

    function testFinalSettlementRejectsExactInputMismatchAndExactOutputShortfall() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        OrdinarySwapMath.SettlementPlan memory exactInputPlan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(1_000), true, split);
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotMet.selector);
        this.exposedDeriveFinalSettlement(
            -int256(1_000),
            true,
            split,
            exactInputPlan,
            OrdinarySwapMath.CurveResult({
                coreInput: exactInputPlan.coreInputTarget - 1, coreGrossOutput: 1, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );

        OrdinarySwapMath.SettlementPlan memory exactOutputPlan =
            OrdinarySwapMath.deriveSettlementPlan(int256(1_000), false, split);
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotMet.selector);
        this.exposedDeriveFinalSettlement(
            int256(1_000),
            false,
            split,
            exactOutputPlan,
            OrdinarySwapMath.CurveResult({
                coreInput: 1,
                coreGrossOutput: exactOutputPlan.coreOutputTarget - 1,
                postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
    }

    // -----------------------------------------------------------------
    // Referral discount
    // -----------------------------------------------------------------

    /// @dev A zero discount is the no-referral plan and settlement on every path: the three-argument plan and
    ///      the zero-discount one agree field by field.
    function testZeroDiscountReproducesThePlanAndSettlementOfEveryPath() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        for (uint8 path = 0; path < 4; path++) {
            bool exactIn = path < 2;
            bool feeOnInput = path % 2 == 0;
            int256 amountSpecified = exactIn ? -int256(10_003) : int256(7_777);
            OrdinarySwapMath.SettlementPlan memory plain =
                OrdinarySwapMath.deriveSettlementPlan(amountSpecified, feeOnInput, split);
            OrdinarySwapMath.SettlementPlan memory zero =
                OrdinarySwapMath.deriveSettlementPlan(amountSpecified, feeOnInput, split, 0);
            assertEq(zero.coreInputTarget, plain.coreInputTarget, "core input target");
            assertEq(zero.coreOutputTarget, plain.coreOutputTarget, "core output target");
            assertEq(zero.knownLpInputFee, plain.knownLpInputFee, "lp input fee");
            assertEq(zero.knownProtocolInputFee, plain.knownProtocolInputFee, "protocol input fee");
            assertEq(zero.discount, 0, "discount");
            assertEq(
                OrdinarySwapMath.poolExecutionTarget(amountSpecified, feeOnInput, zero),
                OrdinarySwapMath.poolExecutionTarget(amountSpecified, feeOnInput, plain),
                "pool execution target"
            );

            OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.CurveResult({
                coreInput: plain.coreInputTarget == 0 ? 8_765 : plain.coreInputTarget,
                coreGrossOutput: plain.coreOutputTarget == 0 ? 8_765 : plain.coreOutputTarget + 11,
                postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            });
            OrdinarySwapMath.FinalSettlement memory plainSettlement =
                OrdinarySwapMath.deriveFinalSettlement(amountSpecified, feeOnInput, split, plain, curve);
            OrdinarySwapMath.FinalSettlement memory zeroSettlement =
                OrdinarySwapMath.deriveFinalSettlement(amountSpecified, feeOnInput, split, zero, curve);
            assertEq(zeroSettlement.userInput, plainSettlement.userInput, "user input");
            assertEq(zeroSettlement.userNetOutput, plainSettlement.userNetOutput, "user net output");
            assertEq(zeroSettlement.lpFee, plainSettlement.lpFee, "lp fee");
            assertEq(zeroSettlement.protocolFee, plainSettlement.protocolFee, "protocol fee");
            assertEq(zeroSettlement.discount, 0, "settlement discount");
        }
    }

    /// @dev Exact-in / fee-on-input: the discount stays inside the trader's input and is swapped by the core,
    ///      so only the core input target grows. The trader's gross input and both fee amounts are unchanged.
    function testExactInputInputFeeDiscountStaysInsideTheCoreInputAndKeepsTheLpFee() external {
        uint256 requestedGrossInput = 10_003;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(-int256(requestedGrossInput), true, split);
        uint256 discount = plain.knownProtocolInputFee - 1;
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(requestedGrossInput), true, split, discount);

        assertEq(plan.coreInputTarget, plain.coreInputTarget + discount, "discount is swapped by the core");
        assertEq(plan.knownLpInputFee, plain.knownLpInputFee, "LP fee still on the undiscounted plan");
        assertEq(plan.knownProtocolInputFee, plain.knownProtocolInputFee, "gross protocol fee unchanged");
        assertEq(plan.discount, discount, "discount carried");
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(-int256(requestedGrossInput), true, plan),
            plan.coreInputTarget,
            "pool executes the discounted core input"
        );

        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            -int256(requestedGrossInput),
            true,
            split,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: plan.coreInputTarget, coreGrossOutput: 8_765, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
            })
        );
        assertEq(settlement.userInput, requestedGrossInput, "trader's gross input unchanged");
        assertEq(settlement.userNetOutput, 8_765, "output is the core output of the larger core input");
        assertEq(settlement.lpFee, plain.knownLpInputFee, "LP fee unchanged");
        assertEq(settlement.protocolFee, plain.knownProtocolInputFee, "P stays gross");
        assertEq(settlement.discount, discount, "discount landed");
    }

    /// @dev Exact-out / fee-on-output: the plan keeps the undiscounted core target and only carries the
    ///      discount; the pool is asked for that target minus the discount. The trader still nets its requested
    ///      output (overfill included), pays the reduced core input plus the undiscounted LP fee, and the gross
    ///      protocol fee is unchanged.
    function testExactOutputOutputFeeDiscountKeepsThePlanTargetAndShrinksThePoolTarget() external {
        uint256 requestedNetOutput = 7_777;
        uint256 undiscountedCoreInput = 8_765;
        uint256 overfill = 11;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(int256(requestedNetOutput), false, split);
        uint256 protocolFee = plain.coreOutputTarget - requestedNetOutput;
        uint256 discount = protocolFee - 1;
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(int256(requestedNetOutput), false, split, discount);
        uint256 discountedCoreInput = undiscountedCoreInput - 3;
        uint256 undiscountedLpFee = OrdinarySwapMath.inputLpFee(undiscountedCoreInput, split.lpFeeBps);
        OrdinarySwapMath.CurveResult memory plainCurve = OrdinarySwapMath.CurveResult({
            coreInput: undiscountedCoreInput,
            coreGrossOutput: plain.coreOutputTarget + overfill,
            postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.CurveResult({
            coreInput: discountedCoreInput,
            coreGrossOutput: plain.coreOutputTarget - discount + overfill,
            postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });

        assertEq(plan.coreOutputTarget, plain.coreOutputTarget, "plan keeps the undiscounted target");
        assertEq(plan.discount, discount, "discount carried");
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(requestedNetOutput), false, plan),
            plain.coreOutputTarget - discount,
            "pool executes the undiscounted target minus the discount"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(requestedNetOutput), false, plain),
            plain.coreOutputTarget,
            "without a discount the pool executes the plan target"
        );

        plan.knownLpInputFee = undiscountedLpFee;
        OrdinarySwapMath.FinalSettlement memory plainSettlement =
            OrdinarySwapMath.deriveFinalSettlement(int256(requestedNetOutput), false, split, plain, plainCurve);
        OrdinarySwapMath.FinalSettlement memory settlement =
            OrdinarySwapMath.deriveFinalSettlement(int256(requestedNetOutput), false, split, plan, curve);

        assertEq(settlement.userNetOutput, plainSettlement.userNetOutput, "requested output and overfill unchanged");
        assertEq(
            settlement.userInput, discountedCoreInput + undiscountedLpFee, "reduced core input + undiscounted LP fee"
        );
        assertEq(settlement.lpFee, plainSettlement.lpFee, "LP fee unchanged");
        assertEq(settlement.protocolFee, protocolFee, "P stays gross");
        assertEq(settlement.discount, discount, "discount landed");
    }

    /// @dev Exact-in / fee-on-output: P is only known after the core swap, so the discount is carried on the
    ///      undiscounted plan and lands on the trader's net output.
    function testExactInputOutputFeeDiscountGrowsTheNetOutput() external {
        uint256 requestedGrossInput = 10_003;
        uint256 coreGrossOutput = 8_765;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(requestedGrossInput), false, split, 0);
        OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.CurveResult({
            coreInput: plan.coreInputTarget, coreGrossOutput: coreGrossOutput, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory plainSettlement =
            OrdinarySwapMath.deriveFinalSettlement(-int256(requestedGrossInput), false, split, plan, curve);
        uint256 discount = plainSettlement.protocolFee - 1;
        plan.discount = discount;

        OrdinarySwapMath.FinalSettlement memory settlement =
            OrdinarySwapMath.deriveFinalSettlement(-int256(requestedGrossInput), false, split, plan, curve);

        assertEq(settlement.userNetOutput, plainSettlement.userNetOutput + discount, "net output plus discount");
        assertEq(settlement.userInput, requestedGrossInput, "user input unchanged");
        assertEq(settlement.lpFee, plainSettlement.lpFee, "LP fee unchanged");
        assertEq(settlement.protocolFee, plainSettlement.protocolFee, "P stays gross");
        assertEq(settlement.discount, discount, "discount landed");
    }

    /// @dev Exact-out / fee-on-input: the discount shrinks the trader's input; output (with its overfill) and
    ///      both fee amounts are unchanged.
    function testExactOutputInputFeeDiscountShrinksTheUserInput() external {
        uint256 requestedNetOutput = 7_777;
        uint256 coreInput = 8_765;
        uint256 overfill = 11;
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(int256(requestedNetOutput), true, split);
        OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.CurveResult({
            coreInput: coreInput, coreGrossOutput: requestedNetOutput + overfill, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory plainSettlement =
            OrdinarySwapMath.deriveFinalSettlement(int256(requestedNetOutput), true, split, plan, curve);
        uint256 discount = plainSettlement.protocolFee - 1;
        plan.discount = discount;

        OrdinarySwapMath.FinalSettlement memory settlement =
            OrdinarySwapMath.deriveFinalSettlement(int256(requestedNetOutput), true, split, plan, curve);

        assertEq(settlement.userInput, plainSettlement.userInput - discount, "user input minus discount");
        assertEq(settlement.userNetOutput, plainSettlement.userNetOutput, "output unchanged");
        assertEq(settlement.lpFee, plainSettlement.lpFee, "LP fee unchanged");
        assertEq(settlement.protocolFee, plainSettlement.protocolFee, "P stays gross");
        assertEq(settlement.discount, discount, "discount landed");
    }

    /// @dev A discount equal to P is the limit on every path; one wei more reverts where P is first known: in
    ///      the plan on the two paths that fix P before the core swap, in the final settlement on the others.
    function testDiscountMayEqualTheProtocolFeeButNotExceedIt() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        OrdinarySwapMath.SettlementPlan memory plan1 =
            OrdinarySwapMath.deriveSettlementPlan(-int256(10_003), true, split);
        uint256 p1 = plan1.knownProtocolInputFee;
        OrdinarySwapMath.deriveSettlementPlan(-int256(10_003), true, split, p1);
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedDeriveSettlementPlanWithDiscount(-int256(10_003), true, split, p1 + 1);

        OrdinarySwapMath.SettlementPlan memory plan2 =
            OrdinarySwapMath.deriveSettlementPlan(int256(7_777), false, split);
        uint256 p2 = plan2.coreOutputTarget - 7_777;
        OrdinarySwapMath.deriveSettlementPlan(int256(7_777), false, split, p2);
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedDeriveSettlementPlanWithDiscount(int256(7_777), false, split, p2 + 1);

        OrdinarySwapMath.SettlementPlan memory plan3 =
            OrdinarySwapMath.deriveSettlementPlan(-int256(10_003), false, split);
        OrdinarySwapMath.CurveResult memory curve3 = OrdinarySwapMath.CurveResult({
            coreInput: plan3.coreInputTarget, coreGrossOutput: 8_765, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        uint256 p3 = OrdinarySwapMath.deriveFinalSettlement(-int256(10_003), false, split, plan3, curve3).protocolFee;
        plan3.discount = p3;
        OrdinarySwapMath.deriveFinalSettlement(-int256(10_003), false, split, plan3, curve3);
        plan3.discount = p3 + 1;
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedDeriveFinalSettlement(-int256(10_003), false, split, plan3, curve3);

        OrdinarySwapMath.SettlementPlan memory plan4 = OrdinarySwapMath.deriveSettlementPlan(int256(7_777), true, split);
        OrdinarySwapMath.CurveResult memory curve4 = OrdinarySwapMath.CurveResult({
            coreInput: 8_765, coreGrossOutput: 7_777, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        uint256 p4 = OrdinarySwapMath.deriveFinalSettlement(int256(7_777), true, split, plan4, curve4).protocolFee;
        plan4.discount = p4;
        OrdinarySwapMath.deriveFinalSettlement(int256(7_777), true, split, plan4, curve4);
        plan4.discount = p4 + 1;
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedDeriveFinalSettlement(int256(7_777), true, split, plan4, curve4);
    }

    /// @dev The capacity check sees the discounted core input target: a discount that lands the target exactly
    ///      on an internal capacity stays executable, one wei more reverts although the undiscounted request
    ///      is executable.
    function testDiscountedCoreInputEqualityAtAnInternalCapacityIsExecutableButOneWeiAboveReverts() external {
        uint160 internalStop = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalStop);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalStop);
        int24 preTick = TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        // Smallest gross input whose undiscounted core input target sits one wei below the capacity.
        uint256 target = capacity.inputCapacity - 1;
        uint256 grossInput = FullMath.mulDiv(target, FeeMath.BPS_BASE, FeeMath.BPS_BASE - split.totalFeeBps);
        while (OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split).coreInputTarget < target) {
            grossInput++;
        }
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split);
        assertEq(plain.coreInputTarget, target, "one wei of headroom");
        assertGt(plain.knownProtocolInputFee, 1, "protocol fee covers the discounts below");
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, -int256(grossInput), plain, priceStop
        );

        OrdinarySwapMath.SettlementPlan memory atCapacity =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split, 1);
        assertEq(atCapacity.coreInputTarget, capacity.inputCapacity, "discount lands the target on the capacity");
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, -int256(grossInput), atCapacity, priceStop
        );

        OrdinarySwapMath.SettlementPlan memory pastCapacity =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split, 2);
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, -int256(grossInput), pastCapacity, priceStop
        );
    }

    /// @dev The quote curve swaps the discounted core input target, so a quote lands the discount exactly like
    ///      execution does.
    function testFinalQuoteCurveSwapsTheDiscountedCoreInputTarget() external {
        uint160 internalStop = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalStop);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        uint256 grossInput = 5e15;
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split, 7);

        OrdinarySwapMath.CurveResult memory plainCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, -int256(grossInput), true, plain, priceStop
        );
        OrdinarySwapMath.CurveResult memory curve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, -int256(grossInput), true, plan, priceStop
        );

        assertEq(curve.coreInput, plain.coreInputTarget + 7, "core input target grew by the discount");
        assertGt(curve.coreGrossOutput, plainCurve.coreGrossOutput, "the discount is swapped for the trader");
        assertEq(plainCurve.coreInput, plain.coreInputTarget, "undiscounted quote unchanged");
    }

    /// @dev The discounted core input target never exceeds the trader's gross input: LP fee + protocol fee =
    ///      gross input - undiscounted target, and the discount is at most the protocol fee. So on exact-in a
    ///      discount can never carry a request across an int128 limit its gross input stays below.
    function testDiscountedCoreInputTargetNeverExceedsTheGrossInput() external {
        uint256 grossInput = uint256(uint128(type(int128).max));
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split);
        uint256 protocolFee = plain.knownProtocolInputFee;
        assertGt(protocolFee, 1, "protocol fee covers every discount below");

        uint256[5] memory discounts = [uint256(0), 1, protocolFee / 2, protocolFee - 1, protocolFee];
        for (uint256 i = 0; i < discounts.length; i++) {
            uint256 discount = discounts[i];
            OrdinarySwapMath.SettlementPlan memory plan =
                OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split, discount);
            assertEq(plan.coreInputTarget, plain.coreInputTarget + discount, "discount added to the core target");
            assertLe(plan.coreInputTarget, grossInput, "discounted target within the gross input");
            // Wei-exact use of the gross input: core swap, LP fee, and the protocol fee kept after the discount.
            assertEq(
                plan.coreInputTarget + plan.knownLpInputFee + plan.knownProtocolInputFee - discount,
                grossInput,
                "gross input fully accounted for"
            );
        }
    }

    /// @dev The bound above is not tied to one fee rate or a handful of discounts: it holds for every gross
    ///      input, every fee rate, and every discount the plan accepts (at most the gross protocol fee).
    function testFuzz_DiscountedCoreInputTargetNeverExceedsTheGrossInput(
        uint256 grossInputSeed,
        uint256 feeBpsSeed,
        uint256 discountSeed
    ) external {
        // At least 10,000 wei in: with a fee of up to 9,999 bps the core input target still rounds to a
        // non-zero amount. The upper bound is the int128 limit the hook gates on.
        uint256 grossInput = bound(grossInputSeed, FeeMath.BPS_BASE, uint256(uint128(type(int128).max)));
        uint256 totalFeeBps = bound(feeBpsSeed, 0, FeeMath.BPS_BASE - 1);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(totalFeeBps);
        OrdinarySwapMath.SettlementPlan memory plain =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split);
        uint256 discount = bound(discountSeed, 0, plain.knownProtocolInputFee);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(-int256(grossInput), true, split, discount);

        assertEq(plan.coreInputTarget, plain.coreInputTarget + discount, "discount added to the core target");
        assertLe(plan.coreInputTarget, grossInput, "discounted target within the gross input");
        assertEq(
            plan.coreInputTarget + plan.knownLpInputFee + plan.knownProtocolInputFee - discount,
            grossInput,
            "gross input fully accounted for"
        );
    }

    // -----------------------------------------------------------------
    // Referral discount: the pool execution target and the input-side LP fee
    // -----------------------------------------------------------------

    /// @dev The pool execution target is the discounted core input on exact-in, the undiscounted core output
    ///      minus the discount on exact-out with the fee on the output, and the plan target everywhere else.
    function testPoolExecutionTargetFollowsThePath() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory exactInFeeOnInput =
            OrdinarySwapMath.deriveSettlementPlan(-int256(10_003), true, split, 5);
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(-int256(10_003), true, exactInFeeOnInput),
            exactInFeeOnInput.coreInputTarget,
            "exact-in: the core input target already carries the discount"
        );
        assertGt(exactInFeeOnInput.coreInputTarget, 0, "precondition: a non-zero target");

        OrdinarySwapMath.SettlementPlan memory exactInFeeOnOutput =
            OrdinarySwapMath.deriveSettlementPlan(-int256(10_003), false, split, 5);
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(-int256(10_003), false, exactInFeeOnOutput),
            exactInFeeOnOutput.coreInputTarget,
            "exact-in with the fee on the output: the core input target, unchanged by the discount"
        );

        OrdinarySwapMath.SettlementPlan memory exactOutFeeOnInput =
            OrdinarySwapMath.deriveSettlementPlan(int256(7_777), true, split, 5);
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(7_777), true, exactOutFeeOnInput),
            7_777,
            "exact-out with the fee on the input: the requested output, unchanged by the discount"
        );

        OrdinarySwapMath.SettlementPlan memory exactOutFeeOnOutput =
            OrdinarySwapMath.deriveSettlementPlan(int256(7_777), false, split, 5);
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(7_777), false, exactOutFeeOnOutput),
            exactOutFeeOnOutput.coreOutputTarget - 5,
            "exact-out with the fee on the output: the undiscounted target minus the discount"
        );
        OrdinarySwapMath.SettlementPlan memory undiscountedExactOut = _plainPlan(7_777, false, split);
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(7_777), false, undiscountedExactOut),
            undiscountedExactOut.coreOutputTarget,
            "no discount: the plan target"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(7_777), false, exactOutFeeOnOutput),
            undiscountedExactOut.coreOutputTarget - 5,
            "with a discount: the undiscounted plan target minus the discount"
        );
    }

    function _plainPlan(uint256 amount, bool feeOnInput, OrdinarySwapMath.FeeSplit memory split)
        internal
        pure
        returns (OrdinarySwapMath.SettlementPlan memory)
    {
        return OrdinarySwapMath.deriveSettlementPlan(int256(amount), feeOnInput, split);
    }

    /// @dev The input-side LP fee is the fee-inclusive input minus the core input, rounded up; it never
    ///      rounds below one wei while the fee rate and the core input are non-zero.
    function testInputLpFeeIsTheGrossUpRemainderRoundedUp() external {
        assertEq(OrdinarySwapMath.inputLpFee(0, 140), 0, "no core input, no fee");
        assertEq(OrdinarySwapMath.inputLpFee(8_765, 0), 0, "no fee rate, no fee");

        for (uint256 i = 0; i < 50; i++) {
            uint256 coreInput = bound(uint256(keccak256(abi.encode(i))), 1, 1e30);
            uint256 lpFeeBps = 1 + bound(uint256(keccak256(abi.encode(i, i))), 0, FeeMath.BPS_BASE - 2);
            uint256 grossUp = FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - lpFeeBps);
            assertEq(OrdinarySwapMath.inputLpFee(coreInput, lpFeeBps), grossUp - coreInput, "standard formula");
            assertGe(OrdinarySwapMath.inputLpFee(coreInput, lpFeeBps), 1, "at least one wei");
        }
    }

    // -----------------------------------------------------------------
    // Referral discount: exact-out with the fee on the output
    // -----------------------------------------------------------------

    /// @dev Over the v4 curve, for any requested output, fee rate, discount and direction: the LP fee and the
    ///      gross protocol fee equal the ones of the same request without a discount, the trader receives its
    ///      requested output, pays the reduced core input plus the undiscounted LP fee, and saves exactly the
    ///      core input that separates the two output targets.
    ///      The request is kept small enough that its grossed-up target fits what the position holds of the
    ///      output token at any fee rate: a larger one is not executable at all, discount or not.
    function testFuzz_ExactOutputOutputFeeDiscountKeepsTheLpFeeAndSavesTheCorePriceOfTheDiscount(
        uint256 requestSeed,
        uint256 feeSeed,
        uint256 discountSeed,
        uint256 directionSeed
    ) external {
        bool zeroForOne = directionSeed % 2 == 0;
        uint256 requestedNetOutput = bound(requestSeed, 1, 1e12);
        uint256 totalFeeBps = bound(feeSeed, 1, FeeMath.BPS_BASE - 1);
        uint256 grossProtocolFee = _plainPlan(requestedNetOutput, false, OrdinarySwapMath.deriveFeeSplit(totalFeeBps))
            .coreOutputTarget - requestedNetOutput;
        uint256 discount = bound(discountSeed, 0, grossProtocolFee);

        _assertExactOutFeeOnOutputDiscount(
            _exactOutFeeOnOutputCase(requestedNetOutput, totalFeeBps, discount, zeroForOne)
        );
    }

    /// @dev The boundary discount, the whole gross protocol fee: the pool is asked for the requested output
    ///      only, the hook reserves nothing on the output leg, and the treasury and the custody receive
    ///      nothing. The trader still pays the undiscounted LP fee on top of the core input.
    function testExactOutputOutputFeeDiscountEqualToTheProtocolFeeHandsThePoolTheRequestedOutputOnly() external {
        for (uint256 direction; direction < 2; ++direction) {
            bool zeroForOne = direction == 0;
            uint256 requestedNetOutput = 7_777;
            uint256 totalFeeBps = 215;
            uint256 grossProtocolFee = _plainPlan(
                    requestedNetOutput, false, OrdinarySwapMath.deriveFeeSplit(totalFeeBps)
                )
                .coreOutputTarget - requestedNetOutput;

            ExactOutCase memory c =
                _exactOutFeeOnOutputCase(requestedNetOutput, totalFeeBps, grossProtocolFee, zeroForOne);
            _assertExactOutFeeOnOutputDiscount(c);

            assertEq(c.discountedTarget, requestedNetOutput, "pool target is the requested output");
            assertEq(c.discountedCurve.coreGrossOutput, requestedNetOutput, "pool output is the requested output");
            assertEq(c.undiscountedLpFee, c.discountedSettlement.lpFee, "LP fee still the undiscounted one");
            assertEq(c.discountedSettlement.userInput, c.discountedCoreInput + c.undiscountedLpFee, "input");
            assertEq(c.discountedSettlement.protocolFee - c.discountedSettlement.discount, 0, "hook collects nothing");
        }
    }

    /// @dev A zero discount on this path is the undiscounted settlement, field by field, and equals the
    ///      formulas that priced it before the discount existed.
    function testExactOutputOutputFeeZeroDiscountReproducesTheUndiscountedSettlement() external {
        for (uint256 direction; direction < 2; ++direction) {
            bool zeroForOne = direction == 0;
            uint256 totalFeeBps = 215;
            uint256 requestedNetOutput = 7_777;
            ExactOutCase memory c = _exactOutFeeOnOutputCase(requestedNetOutput, totalFeeBps, 0, zeroForOne);
            _assertExactOutFeeOnOutputDiscount(c);

            // Independent re-derivation of the undiscounted settlement.
            uint256 expectedUserInput = FullMath.mulDivRoundingUp(
                c.undiscountedCoreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - c.feeSplit.lpFeeBps
            );
            assertEq(c.plainSettlement.userInput, expectedUserInput, "input grossed up on the lp-survival ratio");
            assertEq(c.plainSettlement.lpFee, expectedUserInput - c.undiscountedCoreInput, "whole input fee funds LP");
            assertEq(
                c.plainSettlement.protocolFee,
                c.plain.coreOutputTarget - requestedNetOutput,
                "protocol fee fixed at plan time"
            );
            assertEq(
                c.plainSettlement.userNetOutput,
                c.plainCurve.coreGrossOutput - c.plainSettlement.protocolFee,
                "net output is the core output minus the protocol fee"
            );
            assertEq(c.discountedSettlement.userInput, c.plainSettlement.userInput, "user input");
            assertEq(c.discountedSettlement.userNetOutput, c.plainSettlement.userNetOutput, "user net output");
            assertEq(c.discountedSettlement.lpFee, c.plainSettlement.lpFee, "lp fee");
            assertEq(c.discountedSettlement.protocolFee, c.plainSettlement.protocolFee, "protocol fee");
            assertEq(c.discountedSettlement.discount, 0, "no discount");
        }
    }

    /// @dev The settlement of a discounted exact-out / fee-on-output swap needs the undiscounted LP fee in the
    ///      plan. Zero there means it was not supplied, and the settlement fails closed instead of pricing the
    ///      fee off the smaller core input the pool moved.
    function testExactOutputOutputFeeDiscountWithoutTheUndiscountedLpFeeRevertsFinalTargetNotMet() external {
        uint256 totalFeeBps = 215;
        uint256 requestedNetOutput = 7_777;
        uint256 grossProtocolFee = _plainPlan(requestedNetOutput, false, OrdinarySwapMath.deriveFeeSplit(totalFeeBps))
            .coreOutputTarget - requestedNetOutput;
        ExactOutCase memory c = _exactOutFeeOnOutputCase(requestedNetOutput, totalFeeBps, grossProtocolFee / 2, true);

        // Without the fee: the reduced core swap is not a basis for the LP fee.
        c.discounted.knownLpInputFee = 0;
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotMet.selector);
        this.exposedDeriveFinalSettlement(c.amountSpecified, false, c.feeSplit, c.discounted, c.discountedCurve);

        // Output below the pool execution target is a partial fill, not a discount.
        c.discounted.knownLpInputFee = c.undiscountedLpFee;
        c.discountedCurve.coreGrossOutput = c.discountedTarget - 1;
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotMet.selector);
        this.exposedDeriveFinalSettlement(c.amountSpecified, false, c.feeSplit, c.discounted, c.discountedCurve);

        // A discount above the gross protocol fee is refused by the settlement too.
        c.discountedCurve.coreGrossOutput = c.discountedTarget;
        c.discounted.discount = c.grossProtocolFee + 1;
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedDeriveFinalSettlement(c.amountSpecified, false, c.feeSplit, c.discounted, c.discountedCurve);
    }

    /// @dev Output beyond the reduced target is the trader's and is never charged again.
    function testExactOutputOutputFeeDiscountGivesOverfillToTheTrader() external {
        uint256 totalFeeBps = 215;
        uint256 requestedNetOutput = 7_777;
        uint256 grossProtocolFee = _plainPlan(requestedNetOutput, false, OrdinarySwapMath.deriveFeeSplit(totalFeeBps))
            .coreOutputTarget - requestedNetOutput;
        ExactOutCase memory c = _exactOutFeeOnOutputCase(requestedNetOutput, totalFeeBps, grossProtocolFee / 2, true);
        c.discountedCurve.coreGrossOutput = c.discountedTarget + 11;

        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            c.amountSpecified, false, c.feeSplit, c.discounted, c.discountedCurve
        );

        assertEq(settlement.userNetOutput, requestedNetOutput + 11, "requested output plus overfill");
        assertEq(settlement.protocolFee, c.grossProtocolFee, "protocol fee unchanged by overfill");
        assertEq(settlement.userInput, c.discountedCoreInput + c.undiscountedLpFee, "input unchanged by overfill");
        assertEq(settlement.lpFee, c.undiscountedLpFee, "LP fee unchanged by overfill");
    }

    /// @dev The shared quote curve derives an exact-out / fee-on-output swap's execution target through
    ///      `poolExecutionTarget`: it replays the reduced target, not the plan's undiscounted `coreOutputTarget`,
    ///      and the resulting curve settles the requested net output against the undiscounted LP fee. The
    ///      boundary discount leaves the requested output as the pool target, while the exact-out / fee-on-input
    ///      curve keeps the requested output and lands the discount on the trader's input.
    function testFinalQuoteCurveReplaysTheDiscountedExactOutExecutionTarget() external {
        uint160 internalLimit = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        uint256 requestedNetOutput = 7_777;
        int256 amountSpecified = int256(requestedNetOutput);
        uint256 undiscountedTarget = FullMath.mulDivRoundingUp(
            requestedNetOutput, FeeMath.BPS_BASE - split.lpFeeBps, FeeMath.BPS_BASE - split.totalFeeBps
        );
        uint256 grossProtocolFee = undiscountedTarget - requestedNetOutput;
        uint256 discount = grossProtocolFee / 2;
        assertGt(discount, 0, "precondition: a non-zero discount");
        uint256 expectedExecutionTarget = undiscountedTarget - discount;
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(amountSpecified, false, split, discount);
        assertLt(
            expectedExecutionTarget, plan.coreOutputTarget, "precondition: reduced target below undiscounted target"
        );

        OrdinarySwapMath.CurveResult memory finalCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, false, plan, priceStop
        );
        assertEq(finalCurve.coreGrossOutput, expectedExecutionTarget, "curve fills the reduced execution target");
        assertLt(finalCurve.coreGrossOutput, plan.coreOutputTarget, "reduced output below the undiscounted target");

        OrdinarySwapMath.seedUndiscountedExactOutLpFee(
            plan, ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit, split.lpFeeBps
        );
        OrdinarySwapMath.FinalSettlement memory settlement =
            OrdinarySwapMath.deriveFinalSettlement(amountSpecified, false, split, plan, finalCurve);
        assertEq(settlement.userNetOutput, requestedNetOutput, "requested net output is met");
        assertEq(
            settlement.userInput,
            finalCurve.coreInput + plan.knownLpInputFee,
            "reduced core input plus undiscounted LP fee"
        );

        // Boundary: the discount equals the whole gross protocol fee, so the pool fills the requested output.
        OrdinarySwapMath.SettlementPlan memory boundaryPlan =
            OrdinarySwapMath.deriveSettlementPlan(amountSpecified, false, split, grossProtocolFee);
        OrdinarySwapMath.CurveResult memory boundaryCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, false, boundaryPlan, priceStop
        );
        assertEq(boundaryCurve.coreGrossOutput, requestedNetOutput, "boundary fills the requested net output");
        OrdinarySwapMath.seedUndiscountedExactOutLpFee(
            boundaryPlan, ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit, split.lpFeeBps
        );
        OrdinarySwapMath.FinalSettlement memory boundarySettlement =
            OrdinarySwapMath.deriveFinalSettlement(amountSpecified, false, split, boundaryPlan, boundaryCurve);
        assertEq(boundarySettlement.userNetOutput, requestedNetOutput, "boundary meets the requested net output");
        assertEq(boundarySettlement.lpFee, boundaryPlan.knownLpInputFee, "boundary keeps the undiscounted LP fee");
        assertEq(
            boundarySettlement.userInput,
            boundaryCurve.coreInput + boundaryPlan.knownLpInputFee,
            "boundary input plus undiscounted LP fee"
        );

        // Exact-out with the fee on the input: the pool target ignores the discount and it lands on input.
        uint256 inputFeeDiscount = 1;
        OrdinarySwapMath.SettlementPlan memory inputFeePlan =
            OrdinarySwapMath.deriveSettlementPlan(amountSpecified, true, split, inputFeeDiscount);
        OrdinarySwapMath.CurveResult memory inputFeeCurve = OrdinarySwapMath.calculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, amountSpecified, true, inputFeePlan, priceStop
        );
        assertEq(inputFeeCurve.coreGrossOutput, requestedNetOutput, "input-fee curve fills the requested output");
        assertGt(
            inputFeeCurve.coreGrossOutput,
            requestedNetOutput - inputFeeDiscount,
            "input-fee curve does not subtract the discount from output"
        );
        OrdinarySwapMath.FinalSettlement memory inputFeeSettlement =
            OrdinarySwapMath.deriveFinalSettlement(amountSpecified, true, split, inputFeePlan, inputFeeCurve);
        assertEq(inputFeeSettlement.userNetOutput, requestedNetOutput, "input-fee requested net output is met");
        assertEq(inputFeeSettlement.discount, inputFeeDiscount, "input-fee discount is recorded");
        assertEq(
            inputFeeSettlement.userInput + inputFeeDiscount,
            inputFeeCurve.coreInput + OrdinarySwapMath.inputLpFee(inputFeeCurve.coreInput, split.totalFeeBps),
            "input-fee discount comes off the trader's input"
        );
    }

    /// @dev The undiscounted core input replays word-by-word up to the clamped `rawLimitX96`, matching v4's
    ///      exact-out step at internal price limits and rejecting full-range endpoint exhaustion.
    function testUndiscountedExactOutCoreInputRespectsClampedPriceLimitAndRejectsEndpointExhaustion() external {
        for (uint256 direction; direction < 2; ++direction) {
            bool zeroForOne = direction == 0;
            uint160 rawFullLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            uint160 internalLimit = TickMath.getSqrtPriceAtTick(zeroForOne ? int24(-200) : int24(200));
            for (uint256 i = 1; i <= 3; i++) {
                uint256 coreOutputTarget = i * 1e15;
                (, uint256 expectedCoreInput,,) = SwapMath.computeSwapStep(
                    SQRT_PRICE_1_1, internalLimit, ACTIVE_LIQUIDITY, int256(coreOutputTarget), 0
                );
                assertEq(
                    OrdinarySwapMath.calculateUndiscountedExactOutCoreInput(
                        ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, rawFullLimit, coreOutputTarget
                    ),
                    expectedCoreInput,
                    "v4 step inside one word"
                );
            }

            // At an internal price limit, exact output capacity prices off the limit itself, and +1 wei reverts.
            OrdinarySwapMath.CapacityResult memory internalCapacity =
                OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, internalLimit);
            (, uint256 limitCoreInput,,) = SwapMath.computeSwapStep(
                SQRT_PRICE_1_1, internalLimit, ACTIVE_LIQUIDITY, int256(internalCapacity.outputCapacity), 0
            );
            assertEq(
                OrdinarySwapMath.calculateUndiscountedExactOutCoreInput(
                    ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, internalLimit, internalCapacity.outputCapacity
                ),
                limitCoreInput,
                "exact internal limit capacity prices off the limit"
            );
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateUndiscountedExactOutCoreInput(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, internalLimit, internalCapacity.outputCapacity + 1
            );

            // Exceeding full-range capacity is always rejected; when the final word has non-zero output
            // capacity (deepLiquidity = 1e24), exact equality with endpoint capacity lands on the endpoint
            // and is rejected too.
            OrdinarySwapMath.CapacityResult memory endpointCapacity =
                OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, rawFullLimit);
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateUndiscountedExactOutCoreInput(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, rawFullLimit, endpointCapacity.outputCapacity + 1
            );

            uint128 deepLiquidity = 1e24;
            OrdinarySwapMath.CapacityResult memory deepEndpointCapacity =
                OrdinarySwapMath.calculateCapacity(deepLiquidity, SQRT_PRICE_1_1, zeroForOne, rawFullLimit);
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateUndiscountedExactOutCoreInput(
                deepLiquidity, SQRT_PRICE_1_1, zeroForOne, rawFullLimit, deepEndpointCapacity.outputCapacity
            );
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateUndiscountedExactOutCoreInput(
                deepLiquidity, SQRT_PRICE_1_1, zeroForOne, rawFullLimit, deepEndpointCapacity.outputCapacity + 1
            );
        }

        vm.expectRevert(OrdinarySwapMath.AmountNotRepresentable.selector);
        this.exposedCalculateUndiscountedExactOutCoreInput(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, TickMath.MIN_SQRT_PRICE + 1, uint256(type(int256).max) + 1
        );
    }

    /// @dev The capacity gate of a discounted exact-out plan runs on the undiscounted target: a target that
    ///      does not fit before a trader price limit is refused although the reduced target the pool would
    ///      move fits, exactly like the same request without a discount.
    function testDiscountedExactOutPlanIsGatedOnItsUndiscountedTarget() external {
        uint160 internalLimit = TickMath.getSqrtPriceAtTick(-200);
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, internalLimit);
        int24 preTick = TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1);
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        // The largest request whose undiscounted target fits before the limit, and the first one that does not.
        uint256 fitting = FullMath.mulDiv(
            capacity.outputCapacity, FeeMath.BPS_BASE - split.totalFeeBps, FeeMath.BPS_BASE - split.lpFeeBps
        );
        uint256 tooLarge = fitting + 1;
        assertLe(_plainPlan(fitting, false, split).coreOutputTarget, capacity.outputCapacity, "fits undiscounted");
        assertGt(_plainPlan(tooLarge, false, split).coreOutputTarget, capacity.outputCapacity, "too large undiscounted");

        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY,
            SQRT_PRICE_1_1,
            preTick,
            true,
            int256(fitting),
            _plainPlan(fitting, false, split),
            priceStop
        );
        OrdinarySwapMath.SettlementPlan memory fittingDiscounted =
            OrdinarySwapMath.deriveSettlementPlan(int256(fitting), false, split, 1);
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, int256(fitting), fittingDiscounted, priceStop
        );

        OrdinarySwapMath.SettlementPlan memory tooLargePlain = _plainPlan(tooLarge, false, split);
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, int256(tooLarge), tooLargePlain, priceStop
        );
        uint256 grossProtocolFee = tooLargePlain.coreOutputTarget - tooLarge;
        OrdinarySwapMath.SettlementPlan memory tooLargeDiscounted =
            OrdinarySwapMath.deriveSettlementPlan(int256(tooLarge), false, split, grossProtocolFee);
        assertLt(
            OrdinarySwapMath.poolExecutionTarget(int256(tooLarge), false, tooLargeDiscounted),
            capacity.outputCapacity,
            "the reduced target would fit on its own"
        );
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, preTick, true, int256(tooLarge), tooLargeDiscounted, priceStop
        );
        // The quote curve of a discounted plan is gated the same way.
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedCalculateFinalQuoteCurve(
            ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, true, int256(tooLarge), false, tooLargeDiscounted, priceStop
        );
    }

    /// @dev The endpoint price check of the capacity gate also ignores the discount: an undiscounted target
    ///      whose exact-output step rounds the price onto the full-range endpoint is refused with a discount
    ///      too, although the reduced target the pool would move ends well inside.
    function testDiscountedExactOutPlanIsGatedOnTheEndpointPriceCheck() external {
        uint128 maxLiquidity = Pool.tickSpacingToMaxLiquidityPerTick(MemeversePoolKeyLib.DEFAULT_TICK_SPACING);
        uint160 lowerEndpoint = _lowerEndpoint();
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(maxLiquidity, SQRT_PRICE_1_1, true, lowerEndpoint);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(maxLiquidity, SQRT_PRICE_1_1, true, lowerEndpoint);
        int24 preTick = TickMath.getTickAtSqrtPrice(SQRT_PRICE_1_1);
        uint256 coreOutputTarget = capacity.outputCapacity - 1;

        OrdinarySwapMath.SettlementPlan memory discounted = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: 0,
            coreOutputTarget: coreOutputTarget,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 1
        });
        assertLt(
            OrdinarySwapMath.poolExecutionTarget(int256(coreOutputTarget - 1), false, discounted),
            capacity.outputCapacity,
            "precondition: the reduced target sits strictly inside the capacity"
        );
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        this.exposedRevertIfFinalTargetIsNotExecutable(
            maxLiquidity, SQRT_PRICE_1_1, preTick, true, int256(coreOutputTarget - 1), discounted, priceStop
        );
    }

    // -----------------------------------------------------------------
    // Referral discount: all four paths
    // -----------------------------------------------------------------

    /// @dev All four paths, over the v4 curve, for any request, fee rate and split: the LP fee and the gross
    ///      protocol fee never depend on the discount; treasury + rebate + discount = P; an exact-in trader
    ///      pays the same input and receives no less, an exact-out trader receives the same output and pays no
    ///      more; paths 3 and 4 move by exactly the discount; paths 1 and 2 move by what the curve says.
    ///      The request is kept small enough that the grossed-up target of an exact-output request fits what
    ///      the position holds of the output token at any fee rate.
    function testFuzz_DiscountLandsOnTheFourPaths(
        uint256 pathSeed,
        uint256 requestSeed,
        uint256 feeSeed,
        uint256 rebateSeed,
        uint256 discountSeed,
        uint256 directionSeed
    ) external {
        uint8 path = uint8(bound(pathSeed, 0, 3));
        uint256 amount = bound(requestSeed, 1e6, 1e14);
        uint256 totalFeeBps = bound(feeSeed, 1, FeeMath.BPS_BASE - 1);
        bool zeroForOne = directionSeed % 2 == 0;

        // The undiscounted settlement fixes P, which bounds both parts of the split. At the lowest fee rates
        // the protocol share rounds to zero, and a zero P leaves nothing to split.
        PathCase memory probe = _pathCase(path, amount, totalFeeBps, 0, 0, zeroForOne);
        uint256 grossProtocolFee = probe.plainSettlement.protocolFee;
        uint256 discount = bound(discountSeed, 0, grossProtocolFee);
        uint256 rebate = bound(rebateSeed, 0, grossProtocolFee - discount);

        _assertDiscountOnPath(_pathCase(path, amount, totalFeeBps, rebate, discount, zeroForOne));
    }

    /// @dev The whole protocol fee discounted, with nothing left for the rebate or the treasury, on all four
    ///      paths.
    function testDiscountEqualToTheWholeProtocolFeeLeavesNothingForTreasuryOrRebate() external {
        for (uint8 path = 0; path < 4; path++) {
            for (uint256 direction; direction < 2; ++direction) {
                bool zeroForOne = direction == 0;
                uint256 amount = path < 2 ? 10_003 : 7_777;
                PathCase memory probe = _pathCase(path, amount, 215, 0, 0, zeroForOne);
                uint256 grossProtocolFee = probe.plainSettlement.protocolFee;
                assertGt(grossProtocolFee, 0, "the request raises a protocol fee on every path");

                PathCase memory c = _pathCase(path, amount, 215, 0, grossProtocolFee, zeroForOne);
                _assertDiscountOnPath(c);

                assertEq(c.discounted.discount, grossProtocolFee, "the whole protocol fee is discounted");
                assertEq(
                    c.discountedSettlement.protocolFee - c.discountedSettlement.discount, 0, "hook collects nothing"
                );
            }
        }
    }

    /// @dev Builds both states of one request: the settlement without a discount, and the plan, the curve and
    ///      the settlement with `discount`, derived the way the hook derives them. Every curve amount comes
    ///      from v4's own swap step.
    function _pathCase(
        uint8 path,
        uint256 amount,
        uint256 totalFeeBps,
        uint256 rebate,
        uint256 discount,
        bool zeroForOne
    ) internal view returns (PathCase memory c) {
        c.path = path;
        c.exactIn = path < 2;
        c.feeOnInput = path % 2 == 0;
        c.amount = amount;
        c.rebate = rebate;
        c.amountSpecified = c.exactIn ? -int256(amount) : int256(amount);
        c.feeSplit = OrdinarySwapMath.deriveFeeSplit(totalFeeBps);
        c.plain = OrdinarySwapMath.deriveSettlementPlan(c.amountSpecified, c.feeOnInput, c.feeSplit);
        uint160 endpoint = zeroForOne ? _lowerEndpoint() : _upperEndpoint();
        c.plainCurve = _curveFor(
            endpoint, c.exactIn, OrdinarySwapMath.poolExecutionTarget(c.amountSpecified, c.feeOnInput, c.plain)
        );
        c.plainSettlement =
            OrdinarySwapMath.deriveFinalSettlement(c.amountSpecified, c.feeOnInput, c.feeSplit, c.plain, c.plainCurve);
        c.grossProtocolFee = c.plainSettlement.protocolFee;

        // The discounted plan, exactly as the hook derives it per path.
        c.discounted = OrdinarySwapMath.deriveSettlementPlan(c.amountSpecified, c.feeOnInput, c.feeSplit, discount);
        c.discountedCurve = c.plainCurve;
        if (c.exactIn && c.feeOnInput) {
            // Path 1: the plan carries the discount inside the core input target.
            c.discountedCurve = _curveFor(endpoint, true, c.discounted.coreInputTarget);
        } else if (!c.exactIn && !c.feeOnInput) {
            // Path 2: the pool moves the reduced target; the LP fee is read off the undiscounted one.
            uint160 rawLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            uint256 undiscountedCoreInput = OrdinarySwapMath.calculateUndiscountedExactOutCoreInput(
                ACTIVE_LIQUIDITY, SQRT_PRICE_1_1, zeroForOne, rawLimit, c.plain.coreOutputTarget
            );
            c.discounted.knownLpInputFee = OrdinarySwapMath.inputLpFee(undiscountedCoreInput, c.feeSplit.lpFeeBps);
            assertEq(undiscountedCoreInput, c.plainCurve.coreInput, "undiscounted core input is the one really swapped");
            c.discountedCurve = _curveFor(
                endpoint, false, OrdinarySwapMath.poolExecutionTarget(c.amountSpecified, false, c.discounted)
            );
        } else {
            // Paths 3 and 4: the core swap is the undiscounted one; the discount only lands afterwards.
            c.discounted.discount = discount;
        }
        c.discountedSettlement = OrdinarySwapMath.deriveFinalSettlement(
            c.amountSpecified, c.feeOnInput, c.feeSplit, c.discounted, c.discountedCurve
        );
    }

    /// @dev One fee-free v4 swap step: an exact-in step for a core input, an exact-out step for a core output.
    function _curveFor(uint160 endpoint, bool exactIn, uint256 target)
        internal
        view
        returns (OrdinarySwapMath.CurveResult memory curve)
    {
        int256 amountRemaining = exactIn ? -int256(target) : int256(target);
        (curve.postSqrtPriceX96, curve.coreInput, curve.coreGrossOutput,) =
            SwapMath.computeSwapStep(SQRT_PRICE_1_1, endpoint, ACTIVE_LIQUIDITY, amountRemaining, 0);
    }

    /// @dev Asserts, for one request on one path, how the discount lands relative to the undiscounted run.
    function _assertDiscountOnPath(PathCase memory c) internal pure {
        OrdinarySwapMath.FinalSettlement memory plain = c.plainSettlement;
        OrdinarySwapMath.FinalSettlement memory discounted = c.discountedSettlement;

        // The discount never moves the LP share or the gross protocol fee.
        assertEq(discounted.lpFee, plain.lpFee, "LP fee identical to the undiscounted run");
        assertEq(discounted.protocolFee, plain.protocolFee, "gross protocol fee identical");
        assertEq(discounted.protocolFee, c.grossProtocolFee, "P is the undiscounted protocol fee");
        assertEq(discounted.discount, c.discounted.discount, "settlement carries the plan's discount");

        // Conservation in the fee currency: treasury + rebate + discount = P, treasury never negative.
        assertLe(c.rebate + discounted.discount, c.grossProtocolFee, "rebate + discount <= P");
        uint256 treasury = discounted.protocolFee - c.rebate - discounted.discount;
        assertEq(treasury + c.rebate + discounted.discount, c.grossProtocolFee, "treasury + rebate + discount = P");

        // The trader: the requested side is unchanged, the other side is never worse.
        if (c.exactIn) {
            assertEq(discounted.userInput, plain.userInput, "exact-in pays the same gross input");
            assertEq(discounted.userInput, c.amount, "exact-in pays its request");
            assertGe(discounted.userNetOutput, plain.userNetOutput, "exact-in receives no less");
        } else {
            assertEq(discounted.userNetOutput, plain.userNetOutput, "exact-out receives the same output");
            assertEq(discounted.userNetOutput, c.amount, "exact-out receives its request");
            assertLe(discounted.userInput, plain.userInput, "exact-out pays no more");
        }

        if (c.path == 0) {
            // Path 1: core input = undiscounted target + discount; the extra output is the curve's.
            assertEq(c.discountedCurve.coreInput, c.plainCurve.coreInput + discounted.discount, "path 1 core input");
            assertEq(c.plainCurve.coreInput, c.plain.coreInputTarget, "path 1 undiscounted core input is the target");
            assertEq(
                discounted.userNetOutput - plain.userNetOutput,
                c.discountedCurve.coreGrossOutput - c.plainCurve.coreGrossOutput,
                "path 1 extra output is the output of the extra core input"
            );
        } else if (c.path == 1) {
            // Path 3: the core swap is identical, the output grows by exactly the discount.
            assertEq(c.discountedCurve.coreInput, c.plainCurve.coreInput, "path 3 core input identical");
            assertEq(discounted.userNetOutput, plain.userNetOutput + discounted.discount, "path 3 output + discount");
        } else if (c.path == 2) {
            // Path 4: the core swap is identical, the input shrinks by exactly the discount.
            assertEq(c.discountedCurve.coreInput, c.plainCurve.coreInput, "path 4 core input identical");
            assertEq(discounted.userInput, plain.userInput - discounted.discount, "path 4 input - discount");
        } else {
            // Path 2: core output = undiscounted target - discount; the trader pays the actual core input
            // plus the undiscounted LP fee, so the saving is the core price of the discounted output.
            assertEq(
                c.discountedCurve.coreGrossOutput,
                c.plainCurve.coreGrossOutput - discounted.discount,
                "path 2 core output = undiscounted target - discount"
            );
            assertEq(
                discounted.userInput - c.discountedCurve.coreInput,
                plain.lpFee,
                "path 2 input = core input + undiscounted LP fee"
            );
            assertEq(
                plain.userInput - discounted.userInput,
                c.plainCurve.coreInput - c.discountedCurve.coreInput,
                "path 2 saving = core input of the undiscounted target - core input of the reduced target"
            );
        }
    }

    /// @dev Builds both states of one exact-output request whose fee is on the output, with every amount read
    ///      off v4's own swap step from the same pre-swap price.
    function _exactOutFeeOnOutputCase(
        uint256 requestedNetOutput,
        uint256 totalFeeBps,
        uint256 discount,
        bool zeroForOne
    ) internal view returns (ExactOutCase memory c) {
        c.requestedNetOutput = requestedNetOutput;
        c.amountSpecified = int256(requestedNetOutput);
        c.zeroForOne = zeroForOne;
        c.feeSplit = OrdinarySwapMath.deriveFeeSplit(totalFeeBps);
        c.plain = OrdinarySwapMath.deriveSettlementPlan(c.amountSpecified, false, c.feeSplit);
        c.grossProtocolFee = c.plain.coreOutputTarget - requestedNetOutput;
        c.discounted = OrdinarySwapMath.deriveSettlementPlan(c.amountSpecified, false, c.feeSplit, discount);
        c.discountedTarget = c.plain.coreOutputTarget - discount;

        uint160 endpoint = zeroForOne ? _lowerEndpoint() : _upperEndpoint();
        c.plainCurve = _curveFor(endpoint, false, c.plain.coreOutputTarget);
        c.discountedCurve = _curveFor(endpoint, false, c.discountedTarget);
        c.undiscountedCoreInput = c.plainCurve.coreInput;
        c.discountedCoreInput = c.discountedCurve.coreInput;
        c.undiscountedLpFee = FullMath.mulDivRoundingUp(
            c.undiscountedCoreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - c.feeSplit.lpFeeBps
        ) - c.undiscountedCoreInput;
        assertEq(c.plainCurve.coreGrossOutput, c.plain.coreOutputTarget, "undiscounted target fully delivered");
        assertEq(c.discountedCurve.coreGrossOutput, c.discountedTarget, "reduced target fully delivered");

        c.discounted.knownLpInputFee = c.undiscountedLpFee;
        c.plainSettlement =
            OrdinarySwapMath.deriveFinalSettlement(c.amountSpecified, false, c.feeSplit, c.plain, c.plainCurve);
        c.discountedSettlement = OrdinarySwapMath.deriveFinalSettlement(
            c.amountSpecified, false, c.feeSplit, c.discounted, c.discountedCurve
        );
    }

    /// @dev Asserts how the discount lands on an exact-output request whose fee is on the output.
    function _assertExactOutFeeOnOutputDiscount(ExactOutCase memory c) internal pure {
        // The plan keeps the undiscounted target; the pool executes that target minus the discount.
        assertEq(c.discounted.coreOutputTarget, c.plain.coreOutputTarget, "plan keeps the undiscounted target");
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(c.amountSpecified, false, c.discounted),
            c.discountedTarget,
            "pool target = undiscounted target - discount"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(c.amountSpecified, false, c.plain),
            c.plain.coreOutputTarget,
            "no discount: pool target = plan target"
        );
        assertEq(
            OrdinarySwapMath.calculateUndiscountedExactOutCoreInput(
                ACTIVE_LIQUIDITY,
                SQRT_PRICE_1_1,
                c.zeroForOne,
                c.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                c.plain.coreOutputTarget
            ),
            c.undiscountedCoreInput,
            "undiscounted core input read off the curve"
        );

        // The LP fee and the gross protocol fee do not depend on the discount.
        assertEq(c.discountedSettlement.lpFee, c.plainSettlement.lpFee, "LP fee identical to the undiscounted run");
        assertEq(c.discountedSettlement.protocolFee, c.plainSettlement.protocolFee, "P stays gross");
        assertEq(c.discountedSettlement.protocolFee, c.grossProtocolFee, "P = undiscounted target - requested output");
        assertEq(
            c.discountedSettlement.userInput - c.discountedCurve.coreInput,
            c.plainSettlement.lpFee,
            "trader pays the actual core input plus the undiscounted LP fee"
        );

        // The trader: requested output unchanged, input never higher, saving = core price of the discount.
        assertEq(c.discountedSettlement.userNetOutput, c.plainSettlement.userNetOutput, "net output unchanged");
        assertEq(c.discountedSettlement.userNetOutput, c.requestedNetOutput, "requested net output delivered");
        assertLe(c.discountedSettlement.userInput, c.plainSettlement.userInput, "input not higher with a discount");
        assertEq(
            c.plainSettlement.userInput - c.discountedSettlement.userInput,
            c.undiscountedCoreInput - c.discountedCoreInput,
            "saving = core input of the undiscounted target - core input of the reduced target"
        );

        // Conservation with a rebate share of what is left: treasury + rebate + discount = P.
        uint256 rebate = FullMath.mulDiv(
            c.grossProtocolFee - c.discountedSettlement.discount, 1_000, FeeMath.PROTOCOL_FEE_SHARE_BPS
        );
        uint256 treasury = c.discountedSettlement.protocolFee - rebate - c.discountedSettlement.discount;
        assertEq(
            treasury + rebate + c.discountedSettlement.discount, c.grossProtocolFee, "treasury + rebate + discount = P"
        );
    }

    function exposedDeriveFeeSplit(uint256 totalFeeBps) external pure returns (OrdinarySwapMath.FeeSplit memory) {
        return OrdinarySwapMath.deriveFeeSplit(totalFeeBps);
    }

    function exposedDeriveSettlementPlan(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        OrdinarySwapMath.FeeSplit memory feeSplit
    ) external pure returns (OrdinarySwapMath.SettlementPlan memory) {
        return OrdinarySwapMath.deriveSettlementPlan(amountSpecified, protocolFeeOnInput, feeSplit);
    }

    function exposedDeriveSettlementPlanWithDiscount(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        OrdinarySwapMath.FeeSplit memory feeSplit,
        uint256 discount
    ) external pure returns (OrdinarySwapMath.SettlementPlan memory) {
        return OrdinarySwapMath.deriveSettlementPlan(amountSpecified, protocolFeeOnInput, feeSplit, discount);
    }

    function exposedPoolExecutionTarget(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        OrdinarySwapMath.SettlementPlan memory settlementPlan
    ) external pure returns (uint256) {
        return OrdinarySwapMath.poolExecutionTarget(amountSpecified, protocolFeeOnInput, settlementPlan);
    }

    function exposedInputLpFee(uint256 coreInput, uint256 lpFeeBps) external pure returns (uint256) {
        return OrdinarySwapMath.inputLpFee(coreInput, lpFeeBps);
    }

    function exposedValidateRawSqrtPriceLimit(bool zeroForOne, uint160 rawLimitX96, uint160 preSqrtPriceX96)
        external
        pure
    {
        OrdinarySwapMath.validateRawSqrtPriceLimit(zeroForOne, rawLimitX96, preSqrtPriceX96);
    }

    function exposedCalculateOriginalRequestCurve(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        int256 amountSpecified
    ) external pure returns (OrdinarySwapMath.CurveResult memory) {
        return OrdinarySwapMath.calculateOriginalRequestCurve(
            activeLiquidity, preSqrtPriceX96, zeroForOne, amountSpecified
        );
    }

    // -----------------------------------------------------------------
    // Multi-word tick-bitmap stepping and boundary invariants
    // -----------------------------------------------------------------

    function testFullRangeEndpointConstantsMatchTickMath() external pure {
        assertEq(
            LiquidityQuote.MIN_SQRT_PRICE_X96,
            TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK),
            "lower full-range endpoint constant"
        );
        assertEq(
            LiquidityQuote.MAX_SQRT_PRICE_X96,
            TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK),
            "upper full-range endpoint constant"
        );
    }

    function testFuzz_MultiWordSteppingMatchesV4TickBitmapReference(
        uint256 liquiditySeed,
        int256 startTickSeed,
        uint256 wordSpanSeed,
        uint256 targetFracSeed,
        bool zeroForOne,
        bool exactIn
    ) external {
        // Initialize synthetic full-range bitmap with only the two full-range endpoints set.
        if (syntheticFullRangeBitmap[-18] == 0) {
            syntheticFullRangeBitmap.flipTick(
                MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK, MemeversePoolKeyLib.DEFAULT_TICK_SPACING
            );
            syntheticFullRangeBitmap.flipTick(
                MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK, MemeversePoolKeyLib.DEFAULT_TICK_SPACING
            );
        }

        // Cover both tiny liquidity (where single-step outputs can round to zero) and deep pools.
        uint128 liquidity = uint128(
            liquiditySeed % 4 == 0 ? bound(liquiditySeed >> 2, 1, 10_000) : bound(liquiditySeed >> 2, 1e15, 1e24)
        );
        // Pick a start tick inside [-300_000, 300_000] and a limit spanning 2 to 5 tick-bitmap words.
        int24 startTick = int24(bound(startTickSeed, -300_000, 300_000));
        int24 spanTicks = int24(int256(bound(wordSpanSeed, 110_000, 280_000)));
        uint160 preSqrtPriceX96 = TickMath.getSqrtPriceAtTick(startTick);
        int24 limitTick = zeroForOne ? startTick - spanTicks : startTick + spanTicks;
        uint160 limitX96 = TickMath.getSqrtPriceAtTick(limitTick);

        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
        uint256 cap = exactIn ? capacity.inputCapacity : capacity.outputCapacity;
        if (cap == 0) return;
        uint256 target = bound(targetFracSeed, 1, cap);

        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: exactIn ? target : 0,
            coreOutputTarget: exactIn ? 0 : target,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        int256 amountSpecified = exactIn ? -int256(target) : int256(target);
        OrdinarySwapMath.CurveResult memory actual = OrdinarySwapMath.calculateFinalQuoteCurve(
            liquidity, preSqrtPriceX96, zeroForOne, amountSpecified, true, plan, priceStop
        );

        // Independent v4 TickBitmap reference loop.
        OrdinarySwapMath.CurveResult memory expected = _referenceV4Swap(
            liquidity, preSqrtPriceX96, startTick, zeroForOne, exactIn, target, priceStop.effectiveSqrtPriceStopX96
        );
        assertEq(actual.coreInput, expected.coreInput, "multi-word core input matches v4 TickBitmap reference");
        assertEq(
            actual.coreGrossOutput, expected.coreGrossOutput, "multi-word core output matches v4 TickBitmap reference"
        );
        assertEq(
            actual.postSqrtPriceX96, expected.postSqrtPriceX96, "multi-word post price matches v4 TickBitmap reference"
        );
    }

    /// @dev Exercises endpoint words -18 (`FULL_RANGE_LOWER_TICK`) and +17 (`FULL_RANGE_UPPER_TICK`),
    ///      intra-tick `preSqrtPriceX96` values, starting on `FULL_RANGE_LOWER_TICK` moving upward, and
    ///      `rawLimitX96` outside `[MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96]` as well as internal limits,
    ///      checking `revertIfFinalTargetIsNotExecutable` and `calculateFinalQuoteCurve` against
    ///      `_referenceV4Swap` across `cap - 1`, `cap`, and `cap + 1`.
    function testFuzz_EndpointWordSteppingMatchesV4TickBitmapReference(
        uint256 modeSeed,
        uint256 liquiditySeed,
        uint256 tickOffsetSeed,
        uint256 intraTickSeed,
        bool clampToEndpoint,
        bool exactIn
    ) external {
        if (syntheticFullRangeBitmap[-18] == 0) {
            syntheticFullRangeBitmap.flipTick(
                MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK, MemeversePoolKeyLib.DEFAULT_TICK_SPACING
            );
            syntheticFullRangeBitmap.flipTick(
                MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK, MemeversePoolKeyLib.DEFAULT_TICK_SPACING
            );
        }

        uint128 liquidity = uint128(
            liquiditySeed % 4 == 0 ? bound(liquiditySeed >> 2, 1, 10_000) : bound(liquiditySeed >> 2, 1e18, 1e24)
        );

        // Mode 0: word -18/-17 moving down toward FULL_RANGE_LOWER_TICK (-887_200).
        // Mode 1: starting on FULL_RANGE_LOWER_TICK moving up across word -18 into -17/-16.
        // Mode 2: word +16/+17 moving up toward FULL_RANGE_UPPER_TICK (+887_200).
        // Mode 3: word +17 moving down across +16/+15.
        uint256 mode = modeSeed % 4;
        bool zeroForOne = (mode == 0 || mode == 3);
        int24 startTick;
        uint160 preSqrtPriceX96;
        if (mode == 0) {
            startTick = int24(
                int256(
                    bound(
                        tickOffsetSeed,
                        uint256(int256(MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK + 1) + 900_000),
                        uint256(int256(-810_000) + 900_000)
                    )
                ) - 900_000
            );
            preSqrtPriceX96 = _intraTickSqrtPrice(startTick, intraTickSeed);
        } else if (mode == 1) {
            startTick = MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK;
            preSqrtPriceX96 = LiquidityQuote.MIN_SQRT_PRICE_X96;
        } else if (mode == 2) {
            startTick = int24(
                int256(bound(tickOffsetSeed, 810_000, uint256(int256(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK - 1))))
            );
            preSqrtPriceX96 = _intraTickSqrtPrice(startTick, intraTickSeed);
        } else {
            startTick = int24(
                int256(bound(tickOffsetSeed, 870_400, uint256(int256(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK - 1))))
            );
            preSqrtPriceX96 = _intraTickSqrtPrice(startTick, intraTickSeed);
        }

        uint160 rawLimitX96;
        if (clampToEndpoint) {
            rawLimitX96 = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        } else if (mode == 0) {
            int24 lowerLimitTick = startTick
                - int24(
                    int256(
                        bound(
                            intraTickSeed >> 8,
                            1,
                            uint256(int256(startTick - MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK))
                        )
                    )
                );
            rawLimitX96 = TickMath.getSqrtPriceAtTick(lowerLimitTick);
            if (rawLimitX96 >= preSqrtPriceX96) rawLimitX96 = preSqrtPriceX96 - 1;
        } else if (mode == 1) {
            int24 upperLimitTick = startTick + int24(int256(bound(intraTickSeed >> 8, 1_000, 120_000)));
            rawLimitX96 = TickMath.getSqrtPriceAtTick(upperLimitTick);
        } else if (mode == 2) {
            int24 upperLimitTick = startTick
                + int24(
                    int256(
                        bound(
                            intraTickSeed >> 8,
                            1,
                            uint256(int256(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK - startTick))
                        )
                    )
                );
            rawLimitX96 = TickMath.getSqrtPriceAtTick(upperLimitTick);
            if (rawLimitX96 <= preSqrtPriceX96) rawLimitX96 = preSqrtPriceX96 + 1;
        } else {
            int24 lowerLimitTick = startTick - int24(int256(bound(intraTickSeed >> 8, 1_000, 120_000)));
            rawLimitX96 = TickMath.getSqrtPriceAtTick(lowerLimitTick);
        }

        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, rawLimitX96);
        OrdinarySwapMath.PriceStop memory priceStop =
            OrdinarySwapMath.resolvePriceStop(liquidity, preSqrtPriceX96, zeroForOne, rawLimitX96);
        uint256 cap = exactIn ? capacity.inputCapacity : capacity.outputCapacity;
        if (cap >= uint256(type(int256).max)) return;

        uint256[3] memory probes = [cap > 1 ? cap - 1 : 1, cap, cap + 1];
        for (uint256 i; i < probes.length; ++i) {
            uint256 target = probes[i];
            if (target == 0) continue;
            _assertEndpointProbeMatchesReference(
                liquidity, preSqrtPriceX96, startTick, zeroForOne, exactIn, target, priceStop
            );
        }
    }

    function _intraTickSqrtPrice(int24 tick, uint256 seed) private pure returns (uint160) {
        uint160 lo = TickMath.getSqrtPriceAtTick(tick);
        uint160 hi = TickMath.getSqrtPriceAtTick(tick + 1) - 1;
        if (lo == hi || seed % 3 == 0) return lo;
        return uint160(bound(seed, lo, hi));
    }

    function _assertEndpointProbeMatchesReference(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        int24 preTick,
        bool zeroForOne,
        bool exactIn,
        uint256 target,
        OrdinarySwapMath.PriceStop memory priceStop
    ) private {
        OrdinarySwapMath.CurveResult memory expected = _referenceV4Swap(
            liquidity, preSqrtPriceX96, preTick, zeroForOne, exactIn, target, priceStop.effectiveSqrtPriceStopX96
        );
        bool referenceExecutable = (exactIn ? expected.coreInput == target : expected.coreGrossOutput == target)
            && !(priceStop.stopsAtFullRangeEndpoint && expected.postSqrtPriceX96 == priceStop.effectiveSqrtPriceStopX96);

        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: exactIn ? target : 0,
            coreOutputTarget: exactIn ? 0 : target,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: 0
        });
        int256 amountSpecified = exactIn ? -int256(target) : int256(target);

        if (referenceExecutable) {
            OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
                liquidity, preSqrtPriceX96, preTick, zeroForOne, amountSpecified, plan, priceStop
            );
            OrdinarySwapMath.CurveResult memory actual = OrdinarySwapMath.calculateFinalQuoteCurve(
                liquidity, preSqrtPriceX96, zeroForOne, amountSpecified, true, plan, priceStop
            );
            assertEq(actual.coreInput, expected.coreInput, "endpoint probe core input");
            assertEq(actual.coreGrossOutput, expected.coreGrossOutput, "endpoint probe core output");
            assertEq(actual.postSqrtPriceX96, expected.postSqrtPriceX96, "endpoint probe post price");
        } else {
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedRevertIfFinalTargetIsNotExecutable(
                liquidity, preSqrtPriceX96, preTick, zeroForOne, amountSpecified, plan, priceStop
            );
            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            this.exposedCalculateFinalQuoteCurve(
                liquidity, preSqrtPriceX96, zeroForOne, amountSpecified, true, plan, priceStop
            );
        }
    }

    function testExactWordBoundaryStartProducesIdenticalResultsForAdjacentTicks() external {
        int24[5] memory wordBoundaries = [int24(-102_400), int24(-51_200), int24(0), int24(51_200), int24(102_400)];
        for (uint256 i; i < wordBoundaries.length; ++i) {
            int24 boundaryTick = wordBoundaries[i];
            uint160 preSqrtPriceX96 = TickMath.getSqrtPriceAtTick(boundaryTick);
            for (uint256 dir; dir < 2; ++dir) {
                bool zeroForOne = dir == 0;
                uint160 limitX96 =
                    TickMath.getSqrtPriceAtTick(zeroForOne ? boundaryTick - 60_000 : boundaryTick + 60_000);
                OrdinarySwapMath.CapacityResult memory capacity =
                    OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, preSqrtPriceX96, zeroForOne, limitX96);
                OrdinarySwapMath.PriceStop memory priceStop =
                    OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, preSqrtPriceX96, zeroForOne, limitX96);
                for (uint256 kind; kind < 2; ++kind) {
                    bool exactIn = kind == 0;
                    uint256 cap = exactIn ? capacity.inputCapacity : capacity.outputCapacity;
                    OrdinarySwapMath.SettlementPlan memory fitting = OrdinarySwapMath.SettlementPlan({
                        coreInputTarget: exactIn ? cap : 0,
                        coreOutputTarget: exactIn ? 0 : cap,
                        knownLpInputFee: 0,
                        knownProtocolInputFee: 0,
                        discount: 0
                    });
                    int256 fittingSpecified = exactIn ? -int256(cap) : int256(cap);
                    // Both boundaryTick and boundaryTick - 1 accept the exact multi-word capacity.
                    OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
                        ACTIVE_LIQUIDITY,
                        preSqrtPriceX96,
                        boundaryTick,
                        zeroForOne,
                        fittingSpecified,
                        fitting,
                        priceStop
                    );
                    OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
                        ACTIVE_LIQUIDITY,
                        preSqrtPriceX96,
                        boundaryTick - 1,
                        zeroForOne,
                        fittingSpecified,
                        fitting,
                        priceStop
                    );

                    // Both boundaryTick and boundaryTick - 1 reject capacity + 1.
                    OrdinarySwapMath.SettlementPlan memory exceeding = OrdinarySwapMath.SettlementPlan({
                        coreInputTarget: exactIn ? cap + 1 : 0,
                        coreOutputTarget: exactIn ? 0 : cap + 1,
                        knownLpInputFee: 0,
                        knownProtocolInputFee: 0,
                        discount: 0
                    });
                    int256 exceedingSpecified = exactIn ? -int256(cap + 1) : int256(cap + 1);
                    vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
                    this.exposedRevertIfFinalTargetIsNotExecutable(
                        ACTIVE_LIQUIDITY,
                        preSqrtPriceX96,
                        boundaryTick,
                        zeroForOne,
                        exceedingSpecified,
                        exceeding,
                        priceStop
                    );
                    vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
                    this.exposedRevertIfFinalTargetIsNotExecutable(
                        ACTIVE_LIQUIDITY,
                        preSqrtPriceX96,
                        boundaryTick - 1,
                        zeroForOne,
                        exceedingSpecified,
                        exceeding,
                        priceStop
                    );
                }
            }
        }
    }

    function testMultiWordCalculateCapacityMatchesRevertBoundary() external {
        int24 startTick = 17;
        uint160 preSqrtPriceX96 = TickMath.getSqrtPriceAtTick(startTick);
        for (uint256 dir; dir < 2; ++dir) {
            bool zeroForOne = dir == 0;
            uint160 limitX96 = TickMath.getSqrtPriceAtTick(zeroForOne ? int24(-120_000) : int24(120_000));
            OrdinarySwapMath.CapacityResult memory capacity =
                OrdinarySwapMath.calculateCapacity(ACTIVE_LIQUIDITY, preSqrtPriceX96, zeroForOne, limitX96);
            OrdinarySwapMath.PriceStop memory priceStop =
                OrdinarySwapMath.resolvePriceStop(ACTIVE_LIQUIDITY, preSqrtPriceX96, zeroForOne, limitX96);

            for (uint256 kind; kind < 2; ++kind) {
                bool exactIn = kind == 0;
                uint256 cap = exactIn ? capacity.inputCapacity : capacity.outputCapacity;
                OrdinarySwapMath.SettlementPlan memory atCap = OrdinarySwapMath.SettlementPlan({
                    coreInputTarget: exactIn ? cap : 0,
                    coreOutputTarget: exactIn ? 0 : cap,
                    knownLpInputFee: 0,
                    knownProtocolInputFee: 0,
                    discount: 0
                });
                OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
                    ACTIVE_LIQUIDITY,
                    preSqrtPriceX96,
                    startTick,
                    zeroForOne,
                    exactIn ? -int256(cap) : int256(cap),
                    atCap,
                    priceStop
                );

                OrdinarySwapMath.SettlementPlan memory overCap = OrdinarySwapMath.SettlementPlan({
                    coreInputTarget: exactIn ? cap + 1 : 0,
                    coreOutputTarget: exactIn ? 0 : cap + 1,
                    knownLpInputFee: 0,
                    knownProtocolInputFee: 0,
                    discount: 0
                });
                vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
                this.exposedRevertIfFinalTargetIsNotExecutable(
                    ACTIVE_LIQUIDITY,
                    preSqrtPriceX96,
                    startTick,
                    zeroForOne,
                    exactIn ? -int256(cap + 1) : int256(cap + 1),
                    overCap,
                    priceStop
                );
            }
        }
    }

    function _referenceV4Swap(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        int24 preTick,
        bool zeroForOne,
        bool exactIn,
        uint256 targetAmount,
        uint160 stopX96
    ) private view returns (OrdinarySwapMath.CurveResult memory expected) {
        uint160 sqrtPriceX96 = preSqrtPriceX96;
        int24 tick = preTick;
        int256 amountRemaining = exactIn ? -int256(targetAmount) : int256(targetAmount);

        while (amountRemaining != 0 && sqrtPriceX96 != stopX96) {
            (int24 tickNext,) = syntheticFullRangeBitmap.nextInitializedTickWithinOneWord(
                tick, MemeversePoolKeyLib.DEFAULT_TICK_SPACING, zeroForOne
            );
            if (tickNext < TickMath.MIN_TICK) tickNext = TickMath.MIN_TICK;
            if (tickNext > TickMath.MAX_TICK) tickNext = TickMath.MAX_TICK;
            uint160 sqrtPriceNextX96 = TickMath.getSqrtPriceAtTick(tickNext);
            uint160 stepTargetX96 = SwapMath.getSqrtPriceTarget(zeroForOne, sqrtPriceNextX96, stopX96);
            uint160 startPrice = sqrtPriceX96;
            uint256 stepIn;
            uint256 stepOut;
            (sqrtPriceX96, stepIn, stepOut,) =
                SwapMath.computeSwapStep(sqrtPriceX96, stepTargetX96, liquidity, amountRemaining, 0);
            expected.coreInput += stepIn;
            expected.coreGrossOutput += stepOut;
            if (exactIn) {
                amountRemaining += int256(stepIn);
            } else {
                amountRemaining -= int256(stepOut);
            }
            if (sqrtPriceX96 == sqrtPriceNextX96) {
                tick = zeroForOne ? tickNext - 1 : tickNext;
            } else if (sqrtPriceX96 != startPrice) {
                tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
            }
        }
        expected.postSqrtPriceX96 = sqrtPriceX96;
    }

    function exposedCalculateUndiscountedExactOutCoreInput(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint160 rawLimitX96,
        uint256 undiscountedCoreOutputTarget
    ) external pure returns (uint256) {
        return OrdinarySwapMath.calculateUndiscountedExactOutCoreInput(
            activeLiquidity, preSqrtPriceX96, zeroForOne, rawLimitX96, undiscountedCoreOutputTarget
        );
    }

    function exposedCalculateCapacity(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint160 rawLimitX96
    ) external pure returns (OrdinarySwapMath.CapacityResult memory) {
        return OrdinarySwapMath.calculateCapacity(activeLiquidity, preSqrtPriceX96, zeroForOne, rawLimitX96);
    }

    function exposedRevertIfFinalTargetIsNotExecutable(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        int24 preTick,
        bool zeroForOne,
        int256 amountSpecified,
        OrdinarySwapMath.SettlementPlan memory settlementPlan,
        OrdinarySwapMath.PriceStop memory priceStop
    ) external pure {
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            activeLiquidity, preSqrtPriceX96, preTick, zeroForOne, amountSpecified, settlementPlan, priceStop
        );
    }

    function exposedCalculateFinalQuoteCurve(
        uint128 activeLiquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        OrdinarySwapMath.SettlementPlan memory settlementPlan,
        OrdinarySwapMath.PriceStop memory priceStop
    ) external pure returns (OrdinarySwapMath.CurveResult memory) {
        return OrdinarySwapMath.calculateFinalQuoteCurve(
            activeLiquidity, preSqrtPriceX96, zeroForOne, amountSpecified, protocolFeeOnInput, settlementPlan, priceStop
        );
    }

    function exposedDeriveFinalSettlement(
        int256 amountSpecified,
        bool protocolFeeOnInput,
        OrdinarySwapMath.FeeSplit memory feeSplit,
        OrdinarySwapMath.SettlementPlan memory settlementPlan,
        OrdinarySwapMath.CurveResult memory finalCurve
    ) external pure returns (OrdinarySwapMath.FinalSettlement memory) {
        return OrdinarySwapMath.deriveFinalSettlement(
            amountSpecified, protocolFeeOnInput, feeSplit, settlementPlan, finalCurve
        );
    }

    function _lowerEndpoint() internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK);
    }

    function _upperEndpoint() internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK);
    }
}

/// @notice Focused tests for the shared referral-discount landing transform.
contract OrdinarySwapMathApplyDiscountTest is Test {
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    /// @dev The plan overload of `applyDiscount` is the discount landing the four-argument plan derivation
    ///      uses: applying it to a fresh undiscounted plan matches the four-argument result field by field on
    ///      every path, both without a discount and with one. The explicit spec identities are the independent
    ///      oracle: only the exact-input fee-on-input path moves the core input target, the core output target
    ///      and the known fees stay unchanged, the discount is recorded, and the pool execution target carries
    ///      the discount. The two paths whose plan fixes the protocol fee use it as the discount; the other two
    ///      carry a small unvalidated discount.
    function testApplyDiscountOnPlanMatchesTheDiscountedDerivationOnEveryPath() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        for (uint8 path = 0; path < 4; path++) {
            bool exactIn = path < 2;
            bool feeOnInput = path % 2 == 0;
            uint256 amount = exactIn ? 10_003 : 7_777;
            int256 amountSpecified = exactIn ? -int256(amount) : int256(amount);
            OrdinarySwapMath.SettlementPlan memory plain =
                OrdinarySwapMath.deriveSettlementPlan(amountSpecified, feeOnInput, split);
            uint256 discountBound = 7;
            if (exactIn && feeOnInput) {
                discountBound = plain.knownProtocolInputFee;
            } else if (!exactIn && !feeOnInput) {
                discountBound = plain.coreOutputTarget - amount;
            }
            assertGt(discountBound, 0, "precondition: a non-zero discount");
            uint256[2] memory discounts = [uint256(0), discountBound];
            for (uint256 i = 0; i < discounts.length; i++) {
                uint256 discount = discounts[i];
                // Derive a fresh base per iteration: memory structs are passed by reference, so calling
                // applyDiscount on `plain` would mutate the undiscounted oracle.
                OrdinarySwapMath.SettlementPlan memory base =
                    OrdinarySwapMath.deriveSettlementPlan(amountSpecified, feeOnInput, split);
                OrdinarySwapMath.SettlementPlan memory applied =
                    OrdinarySwapMath.applyDiscount(base, amountSpecified, feeOnInput, discount);
                assertEq(
                    applied.coreInputTarget,
                    exactIn && feeOnInput ? plain.coreInputTarget + discount : plain.coreInputTarget,
                    "spec: core input target"
                );
                assertEq(applied.coreOutputTarget, plain.coreOutputTarget, "spec: core output target");
                assertEq(applied.knownLpInputFee, plain.knownLpInputFee, "spec: lp input fee");
                assertEq(applied.knownProtocolInputFee, plain.knownProtocolInputFee, "spec: protocol input fee");
                assertEq(applied.discount, discount, "spec: discount recorded");
                uint256 expectedPoolTarget = exactIn
                    ? applied.coreInputTarget
                    : (feeOnInput ? applied.coreOutputTarget : plain.coreOutputTarget - discount);
                assertEq(
                    OrdinarySwapMath.poolExecutionTarget(amountSpecified, feeOnInput, applied),
                    expectedPoolTarget,
                    "spec: pool execution target"
                );
                OrdinarySwapMath.SettlementPlan memory derived =
                    OrdinarySwapMath.deriveSettlementPlan(amountSpecified, feeOnInput, split, discount);
                assertEq(applied.coreInputTarget, derived.coreInputTarget, "core input target");
                assertEq(applied.coreOutputTarget, derived.coreOutputTarget, "core output target");
                assertEq(applied.knownLpInputFee, derived.knownLpInputFee, "lp input fee");
                assertEq(applied.knownProtocolInputFee, derived.knownProtocolInputFee, "protocol input fee");
                assertEq(applied.discount, derived.discount, "discount");
                assertEq(
                    OrdinarySwapMath.poolExecutionTarget(amountSpecified, feeOnInput, applied),
                    OrdinarySwapMath.poolExecutionTarget(amountSpecified, feeOnInput, derived),
                    "pool execution target"
                );
            }
        }
    }

    /// @dev A zero-amount request returns the plan unchanged and does not record the discount, through either
    ///      the plan overload or the discounted derivation.
    function testApplyDiscountLeavesAZeroAmountPlanUnchanged() external pure {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);
        OrdinarySwapMath.SettlementPlan memory plain = OrdinarySwapMath.deriveSettlementPlan(0, true, split);
        OrdinarySwapMath.SettlementPlan memory applied = OrdinarySwapMath.applyDiscount(plain, 0, true, 1);
        assertEq(applied.coreInputTarget, 0, "core input target");
        assertEq(applied.coreOutputTarget, 0, "core output target");
        assertEq(applied.knownLpInputFee, 0, "lp input fee");
        assertEq(applied.knownProtocolInputFee, 0, "protocol input fee");
        assertEq(applied.discount, 0, "discount stays unrecorded");
        OrdinarySwapMath.SettlementPlan memory derived = OrdinarySwapMath.deriveSettlementPlan(0, true, split, 1);
        assertEq(derived.discount, 0, "derived discount stays zero");
    }

    /// @dev On the two paths whose core swap ignores the discount, the settlement overload of `applyDiscount`
    ///      equals re-running the full derivation with a discounted plan and lands the discount on the trader's
    ///      side without touching the LP or gross protocol fee.
    function testApplyDiscountOnFinalSettlementMatchesTheDiscountedDerivationOnAfterSwapPaths() external pure {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        int256 exactInputAmount = -int256(10_003);
        OrdinarySwapMath.SettlementPlan memory exactInputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactInputAmount, false, split);
        OrdinarySwapMath.CurveResult memory exactInputCurve = OrdinarySwapMath.CurveResult({
            coreInput: exactInputPlan.coreInputTarget, coreGrossOutput: 8_765, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory exactInputPlain =
            OrdinarySwapMath.deriveFinalSettlement(exactInputAmount, false, split, exactInputPlan, exactInputCurve);

        int256 exactOutputAmount = int256(7_777);
        OrdinarySwapMath.SettlementPlan memory exactOutputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactOutputAmount, true, split);
        OrdinarySwapMath.CurveResult memory exactOutputCurve = OrdinarySwapMath.CurveResult({
            coreInput: 8_765, coreGrossOutput: 7_777 + 11, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory exactOutputPlain =
            OrdinarySwapMath.deriveFinalSettlement(exactOutputAmount, true, split, exactOutputPlan, exactOutputCurve);

        uint256[3] memory exactInputDiscounts = [uint256(0), 1, exactInputPlain.protocolFee];
        for (uint256 i = 0; i < exactInputDiscounts.length; i++) {
            uint256 discount = exactInputDiscounts[i];
            OrdinarySwapMath.FinalSettlement memory base = OrdinarySwapMath.FinalSettlement({
                userInput: exactInputPlain.userInput,
                userNetOutput: exactInputPlain.userNetOutput,
                lpFee: exactInputPlain.lpFee,
                protocolFee: exactInputPlain.protocolFee,
                discount: 0
            });
            OrdinarySwapMath.FinalSettlement memory applied =
                OrdinarySwapMath.applyDiscount(base, exactInputAmount, false, discount);
            OrdinarySwapMath.FinalSettlement memory derived = OrdinarySwapMath.deriveFinalSettlement(
                exactInputAmount,
                false,
                split,
                OrdinarySwapMath.deriveSettlementPlan(exactInputAmount, false, split, discount),
                exactInputCurve
            );
            assertEq(applied.userInput, derived.userInput, "path 3 user input");
            assertEq(applied.userNetOutput, derived.userNetOutput, "path 3 user net output");
            assertEq(applied.lpFee, derived.lpFee, "path 3 lp fee");
            assertEq(applied.protocolFee, derived.protocolFee, "path 3 protocol fee");
            assertEq(applied.discount, derived.discount, "path 3 discount");
            assertEq(applied.discount, discount, "path 3 discount recorded");
            assertEq(applied.userInput, exactInputPlain.userInput, "path 3 user input unchanged by the discount");
            assertEq(
                applied.userNetOutput,
                exactInputPlain.userNetOutput + discount,
                "path 3 user net output grows by the discount"
            );
            assertEq(applied.lpFee, exactInputPlain.lpFee, "path 3 lp fee unchanged");
            assertEq(applied.protocolFee, exactInputPlain.protocolFee, "path 3 protocol fee stays gross");
        }

        uint256[3] memory exactOutputDiscounts = [uint256(0), 1, exactOutputPlain.protocolFee];
        for (uint256 i = 0; i < exactOutputDiscounts.length; i++) {
            uint256 discount = exactOutputDiscounts[i];
            OrdinarySwapMath.FinalSettlement memory base = OrdinarySwapMath.FinalSettlement({
                userInput: exactOutputPlain.userInput,
                userNetOutput: exactOutputPlain.userNetOutput,
                lpFee: exactOutputPlain.lpFee,
                protocolFee: exactOutputPlain.protocolFee,
                discount: 0
            });
            OrdinarySwapMath.FinalSettlement memory applied =
                OrdinarySwapMath.applyDiscount(base, exactOutputAmount, true, discount);
            OrdinarySwapMath.FinalSettlement memory derived = OrdinarySwapMath.deriveFinalSettlement(
                exactOutputAmount,
                true,
                split,
                OrdinarySwapMath.deriveSettlementPlan(exactOutputAmount, true, split, discount),
                exactOutputCurve
            );
            assertEq(applied.userInput, derived.userInput, "path 4 user input");
            assertEq(applied.userNetOutput, derived.userNetOutput, "path 4 user net output");
            assertEq(applied.lpFee, derived.lpFee, "path 4 lp fee");
            assertEq(applied.protocolFee, derived.protocolFee, "path 4 protocol fee");
            assertEq(applied.discount, derived.discount, "path 4 discount");
            assertEq(applied.discount, discount, "path 4 discount recorded");
            assertEq(
                applied.userInput, exactOutputPlain.userInput - discount, "path 4 user input shrinks by the discount"
            );
            assertEq(applied.userNetOutput, exactOutputPlain.userNetOutput, "path 4 user net output unchanged");
            assertEq(applied.lpFee, exactOutputPlain.lpFee, "path 4 lp fee unchanged");
            assertEq(applied.protocolFee, exactOutputPlain.protocolFee, "path 4 protocol fee stays gross");
        }
    }

    /// @dev One wei above P is rejected by the overload of `applyDiscount` that first knows the protocol fee:
    ///      the plan overload on the two paths whose plan fixes P, the settlement overload on the other two.
    function testApplyDiscountRevertsWhenDiscountExceedsTheProtocolFee() external {
        OrdinarySwapMath.FeeSplit memory split = OrdinarySwapMath.deriveFeeSplit(215);

        int256 exactInputAmount = -int256(10_003);
        OrdinarySwapMath.SettlementPlan memory exactInputFeeOnInputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactInputAmount, true, split);
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedApplyDiscountOnSettlementPlan(
            exactInputFeeOnInputPlan, exactInputAmount, true, exactInputFeeOnInputPlan.knownProtocolInputFee + 1
        );

        int256 exactOutputAmount = int256(7_777);
        OrdinarySwapMath.SettlementPlan memory exactOutputFeeOnOutputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactOutputAmount, false, split);
        uint256 protocolFeeOnOutput = exactOutputFeeOnOutputPlan.coreOutputTarget - uint256(exactOutputAmount);
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedApplyDiscountOnSettlementPlan(
            exactOutputFeeOnOutputPlan, exactOutputAmount, false, protocolFeeOnOutput + 1
        );

        OrdinarySwapMath.SettlementPlan memory exactInputFeeOnOutputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactInputAmount, false, split);
        OrdinarySwapMath.CurveResult memory exactInputCurve = OrdinarySwapMath.CurveResult({
            coreInput: exactInputFeeOnOutputPlan.coreInputTarget,
            coreGrossOutput: 8_765,
            postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory exactInputPlain = OrdinarySwapMath.deriveFinalSettlement(
            exactInputAmount, false, split, exactInputFeeOnOutputPlan, exactInputCurve
        );
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedApplyDiscountOnFinalSettlement(
            exactInputPlain, exactInputAmount, false, exactInputPlain.protocolFee + 1
        );

        OrdinarySwapMath.SettlementPlan memory exactOutputFeeOnInputPlan =
            OrdinarySwapMath.deriveSettlementPlan(exactOutputAmount, true, split);
        OrdinarySwapMath.CurveResult memory exactOutputCurve = OrdinarySwapMath.CurveResult({
            coreInput: 8_765, coreGrossOutput: 7_777 + 11, postSqrtPriceX96: SQRT_PRICE_1_1 - 1
        });
        OrdinarySwapMath.FinalSettlement memory exactOutputPlain = OrdinarySwapMath.deriveFinalSettlement(
            exactOutputAmount, true, split, exactOutputFeeOnInputPlan, exactOutputCurve
        );
        vm.expectRevert(OrdinarySwapMath.DiscountExceedsProtocolFee.selector);
        this.exposedApplyDiscountOnFinalSettlement(
            exactOutputPlain, exactOutputAmount, true, exactOutputPlain.protocolFee + 1
        );
    }

    function exposedApplyDiscountOnSettlementPlan(
        OrdinarySwapMath.SettlementPlan memory settlementPlan,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        uint256 discount
    ) external pure returns (OrdinarySwapMath.SettlementPlan memory) {
        return OrdinarySwapMath.applyDiscount(settlementPlan, amountSpecified, protocolFeeOnInput, discount);
    }

    function exposedApplyDiscountOnFinalSettlement(
        OrdinarySwapMath.FinalSettlement memory finalSettlement,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        uint256 discount
    ) external pure returns (OrdinarySwapMath.FinalSettlement memory) {
        return OrdinarySwapMath.applyDiscount(finalSettlement, amountSpecified, protocolFeeOnInput, discount);
    }
}
