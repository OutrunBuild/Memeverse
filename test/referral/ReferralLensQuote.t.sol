// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {DynamicFeeMath} from "../../src/swap/libraries/DynamicFeeMath.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";

import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";
import {ReferralEndToEndFixture} from "./ReferralEndToEnd.t.sol";

/// @title ReferralLensQuoteTest
/// @notice The Lens referral quote against the swap it previews, on the real Registry, hook and PoolManager.
/// @dev Shares `ReferralEndToEndFixture`. A quote is taken right before the swap it previews and compared with
///      what that swap settled: rebate, discount, the trader's amounts and the treasury receipt. Expected
///      referral amounts come from the Registry's live terms, never from the Lens.
contract ReferralLensQuoteTest is ReferralEndToEndFixture {
    using StateLibrary for IPoolManager;

    /// @dev A trader that never swaps, so its quote carries no referral economics.
    address internal constant QUOTE_PROBE_TRADER = address(0xBEE);
    /// @dev Request sizes of the fuzz tests. The largest keeps every swap of the fixture pool well inside its
    ///      tick-bitmap word.
    uint256 internal constant FUZZ_MIN_AMOUNT = 0.001 ether;
    uint256 internal constant FUZZ_MAX_AMOUNT = 10 ether;
    /// @dev Fee rate the price-limit tests hold flat, so that a request's targets do not depend on its size.
    uint24 internal constant LIMITED_FEE_BPS = 1_000;
    /// @dev Ticks between the pool's price and the internal price limit of the price-limit tests: far enough for a
    ///      sizable request, and well inside the tick-bitmap word the price sits in, so the pool core runs one step.
    int24 internal constant LIMIT_DISTANCE_TICKS = 800;
    /// @dev The two referral windows, counted from the referee's first trade: the discount lasts the shorter one,
    ///      the rebate the longer.
    uint256 internal constant DISCOUNT_WINDOW = 365 days;
    uint256 internal constant REBATE_WINDOW = 730 days;

    /// @dev The quote of one half-an-ether exact-output request on the untouched fixture pool, with the fee on the
    ///      output and no referral economics, per direction: fee rate, trader input, gross protocol fee and LP fee.
    uint256 internal constant PINNED_FEE_BPS_ZERO_FOR_ONE = 104;
    uint256 internal constant PINNED_INPUT_ZERO_FOR_ONE = 6_568_004_835_936_813_518;
    uint256 internal constant PINNED_PROTOCOL_FEE_ZERO_FOR_ONE = 1_818_916_734_033_954;
    uint256 internal constant PINNED_LP_FEE_ZERO_FOR_ONE = 44_662_432_884_370_332;
    uint256 internal constant PINNED_FEE_BPS_ONE_FOR_ZERO = 100;
    uint256 internal constant PINNED_INPUT_ONE_FOR_ZERO = 39_062_949_743_388_905;
    uint256 internal constant PINNED_PROTOCOL_FEE_ONE_FOR_ZERO = 1_767_676_767_676_768;
    uint256 internal constant PINNED_LP_FEE_ONE_FOR_ZERO = 253_909_173_332_028;

    // -----------------------------------------------------------------
    // The states a referee can be in before its first swap
    // -----------------------------------------------------------------

    /// @notice Unbound, with a valid referrer on the first swap: the quote is that referrer's terms, and the
    ///         swap binds it and settles them.
    function test_FirstSwapState_UnboundWithAValidHint_QuotesThatReferrer() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _setDiscount(OTHER_REFERRER, OTHER_REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        Outcome memory outcome = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);

        // `REFERRER` rebates 300 bps of the fee and discounts 200; `OTHER_REFERRER` would rebate nothing.
        assertGt(outcome.rebate, 0, "the hinted referrer's terms: it rebates");
        assertGt(outcome.discount, 0, "the hinted referrer's terms: it discounts");
        _assertBound(chainA, address(trader), REFERRER, uint64(block.timestamp));
    }

    /// @notice Unbound, no referrer on the first swap: nothing is quoted, nothing is bound.
    function test_FirstSwapState_UnboundWithoutAHint_QuotesNothing() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _assertQuoteUses(chainA, trader, params, address(0), address(0));

        Outcome memory outcome = _checkedFirstSwap(chainA, trader, address(0), address(0), params);

        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));
        _assertNoBindingWrite(outcome, chainA);
    }

    /// @notice Unbound, the referee's own address as the referrer: the address is invalid, so nothing is quoted
    ///         and nothing is bound. It is not an error.
    function test_FirstSwapState_UnboundWithASelfHint_QuotesNothing() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _assertQuoteUses(chainA, trader, params, address(trader), address(0));

        Outcome memory outcome = _checkedFirstSwap(chainA, trader, address(trader), address(0), params);

        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));
        _assertNoBindingWrite(outcome, chainA);
    }

    /// @notice Bound locally by a registrar, still before its first trade: a quote without an address uses the
    ///         registrar's referrer, while a quote carrying another valid address uses that address for this
    ///         one swap. The binding itself never moves.
    function test_FirstSwapState_LocalBinding_HintWinsForThatSwap() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _setDiscount(OTHER_REFERRER, OTHER_REFERRER_DISCOUNT_BPS);
        ReferralRegistrarMock registrar = new ReferralRegistrarMock(chainA.registryProxy);
        chainA.registry.setRegistrar(address(registrar), true);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        assertTrue(registrar.bind(address(trader), OTHER_REFERRER), "precondition: bound by the registrar");

        // No address and the referee's own address fall back to the registrar's referrer; a valid address
        // attributes the previewed swap to itself, for that swap only.
        _assertQuoteUses(chainA, trader, params, address(0), OTHER_REFERRER);
        _assertQuoteUses(chainA, trader, params, address(trader), OTHER_REFERRER);
        _assertQuoteUses(chainA, trader, params, REFERRER, REFERRER);
        _assertQuoteUses(chainA, trader, params, THIRD_REFERRER, THIRD_REFERRER);

        // The first swap carries REFERRER: it settles with that address's terms and the binding stays.
        Outcome memory outcome = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);

        _assertBound(chainA, address(trader), OTHER_REFERRER, uint64(block.timestamp));
        _assertNoBindingWrite(outcome, chainA);
    }

    /// @notice Traded without ever being bound: a quote without an address previews an undiscounted swap,
    ///         while a quote carrying a valid address previews that address's terms for that one swap. The
    ///         hinted swap settles those terms and leaves the binding empty.
    function test_TradedUnboundReferee_QuotesTheHintedReferrerForThatSwapOnly() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, address(0), address(0), params);

        // No address, or the referee's own address: nothing.
        _assertQuoteUses(chainA, trader, params, address(0), address(0));
        _assertQuoteUses(chainA, trader, params, address(trader), address(0));
        // A valid address: its terms for this swap only.
        _assertQuoteUses(chainA, trader, params, REFERRER, REFERRER);
        _assertQuoteUses(chainA, trader, params, OTHER_REFERRER, OTHER_REFERRER);

        Outcome memory outcome = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);

        assertGt(outcome.rebate, 0, "the hinted referrer earns on this swap");
        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));
        _assertNoBindingWrite(outcome, chainA);
    }

    /// @notice A fee currency without an activity threshold earns nothing, even for a valid referrer: the quote
    ///         is the undiscounted swap. The binding itself does not depend on the currency.
    function test_FirstSwapState_CurrencyWithoutThreshold_QuotesNothingEvenWithAValidHint() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        chainA.registry.setActivityThreshold(address(token0), 0);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _assertQuoteUses(chainA, trader, params, REFERRER, address(0));

        _checkedFirstSwap(chainA, trader, REFERRER, address(0), params);

        _assertBound(chainA, address(trader), REFERRER, uint64(block.timestamp));
    }

    // -----------------------------------------------------------------
    // Quote equals execution
    // -----------------------------------------------------------------

    /// @notice A first swap quoted with the referrer it then carries settles exactly what was quoted: rebate,
    ///         discount, both trader amounts and the treasury receipt, in both directions, on all four paths.
    function test_FirstSwapWithTheMatchingHint_QuotesWhatTheSwapSettles() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);

            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            SwapParams memory params = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
            Outcome memory outcome = _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, params);
            assertGt(outcome.rebate, 0, "the rebate is quoted and settled");
            assertGt(outcome.discount, 0, "the discount is quoted and settled");
        }
    }

    /// @notice A traded-unbound referee: the address-free quote is exactly the address-free swap, while a
    ///         quote carrying an address promises that address's terms for that one swap. On one state the two
    ///         quotes are comparable, and the address-carrying one is never worse for the trader.
    function test_TradedUnboundReferee_AddressQuoteBeatsTheAddressFreeQuote() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, address(0), address(0), params);

        // The address-free quote is what the address-free swap settles.
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory withoutReferrer =
            lens.quoteSwap(chainA.hook, chainA.key, params, address(trader));
        Outcome memory quiet = _swapAndMeasure(chainA, trader, params, "", address(0));
        _assertUnreferredSettlement(chainA, params, quiet, plain);
        _assertQuoteIsPlain(withoutReferrer, plain);

        // On the state after that swap, both entries are quoted side by side: the address-free one is still
        // the plain swap, the address-carrying one adds that address's terms.
        plain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory plainOnThisState =
            lens.quoteSwap(chainA.hook, chainA.key, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory withReferrer = _quote(chainA, params, address(trader), REFERRER);
        _assertQuoteIsPlain(plainOnThisState, plain);
        assertEq(plainOnThisState.referralRebateAmount, 0, "no address: no rebate quoted");
        assertEq(plainOnThisState.referralDiscountAmount, 0, "no address: no discount quoted");
        assertGt(withReferrer.referralRebateAmount, 0, "the address earns a rebate");
        assertGt(withReferrer.referralDiscountAmount, 0, "the address earns a discount");
        assertGe(
            withReferrer.estimatedUserOutputAmount,
            plainOnThisState.estimatedUserOutputAmount,
            "the address-carrying swap is never worse for the trader"
        );
        assertLe(
            withReferrer.estimatedUserInputAmount,
            plainOnThisState.estimatedUserInputAmount,
            "the address-carrying swap never asks for more input"
        );

        // The swap carrying the address settles the address-carrying quote; the binding stays empty.
        Outcome memory outcome = _swapAndMeasure(chainA, trader, params, abi.encodePacked(uint8(1), REFERRER), REFERRER);
        _assertQuoteSettled(chainA, params, withReferrer, outcome, plain);
        assertGt(outcome.rebate, 0, "the hinted referrer earned on this swap");
        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));
        _assertNoBindingWrite(outcome, chainA);
    }

    /// @notice A later swap of a bound referee is quoted without any referrer and settles exactly what was
    ///         quoted: without an address the binding decides, and the quote and the swap agree.
    function test_LaterSwap_QuotedWithoutAReferrer_QuotesWhatTheSwapSettles() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory opening = _params(false, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, opening);

        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);

            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            SwapParams memory params = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
            PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
            IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), address(0));
            Outcome memory outcome = _swapAndMeasure(chainA, trader, params, "", REFERRER);

            _assertSettlementAtLiveTerms(chainA, outcome, plain, REFERRER, params);
            _assertQuoteSettled(chainA, params, quote, outcome, plain);
            _assertNoBindingWrite(outcome, chainA);
        }
    }

    /// @notice A later swap of a bound referee that carries another valid address is quoted with that address
    ///         and settles exactly what was quoted: the address's terms for that one swap, the binding intact.
    function test_LaterSwap_QuotedWithAReferrer_QuotesWhatTheSwapSettles() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _setDiscount(OTHER_REFERRER, OTHER_REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));

        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);

            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            SwapParams memory params = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
            PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
            IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), OTHER_REFERRER);
            Outcome memory outcome =
                _swapAndMeasure(chainA, trader, params, abi.encodePacked(uint8(1), OTHER_REFERRER), OTHER_REFERRER);

            _assertSettlementAtLiveTerms(chainA, outcome, plain, OTHER_REFERRER, params);
            _assertQuoteSettled(chainA, params, quote, outcome, plain);
            _assertNoBindingWrite(outcome, chainA);
            assertEq(chainA.registry.referrerOf(address(trader)), REFERRER, "the binding did not move");
        }
    }

    /// @notice The router's quote entry carries no referrer. For a first swap that binds one it is the
    ///         conservative view: no rebate or discount is promised, the trader is promised no more output and
    ///         made to expect no less input, and the swap settles like the quote taken with the referrer.
    function test_RouterQuote_IsConservativeForAFirstSwapThatBindsAReferrer() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);

            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            AtomicSessionAccount trader = _newTrader();
            SwapParams memory params = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
            PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
            IMemeverseUniswapHook.SwapQuote memory viaRouter = router.quoteSwap(chainA.key, params, address(trader));
            IMemeverseUniswapHook.SwapQuote memory withReferrer = _quote(chainA, params, address(trader), REFERRER);

            assertEq(viaRouter.referralRebateAmount, 0, "the router quote promises no rebate");
            assertEq(viaRouter.referralDiscountAmount, 0, "the router quote promises no discount");
            _assertQuoteIsPlain(viaRouter, plain);
            assertGt(withReferrer.referralDiscountAmount, 0, "the swap does get a discount");
            assertLe(
                withReferrer.estimatedUserInputAmount, viaRouter.estimatedUserInputAmount, "never more input to pay"
            );
            assertGe(withReferrer.estimatedUserOutputAmount, viaRouter.estimatedUserOutputAmount, "never less output");
            assertLe(
                withReferrer.estimatedProtocolFeeAmount,
                viaRouter.estimatedProtocolFeeAmount,
                "never a higher protocol fee"
            );
            assertEq(withReferrer.estimatedLpFeeAmount, viaRouter.estimatedLpFeeAmount, "the LP fee is the same");

            Outcome memory outcome =
                _swapAndMeasure(chainA, trader, params, abi.encodePacked(uint8(1), REFERRER), REFERRER);
            _assertQuoteSettled(chainA, params, withReferrer, outcome, plain);
            assertNotEq(
                exactIn ? outcome.traderOutputReceived : outcome.traderInputPaid,
                exactIn ? viaRouter.estimatedUserOutputAmount : viaRouter.estimatedUserInputAmount,
                "the swap did better for the trader than the router quote"
            );
        }
    }

    /// @notice All four paths, both directions: a later swap of a bound referee is quoted right before it and
    ///         settles exactly the quote, over a fuzzed request size, fee rate and age of the binding. The ages run
    ///         across both referral windows: inside them the swap carries the rebate and the discount, past the
    ///         discount window only the rebate, and past both nothing, and the quote follows the swap through each.
    function testFuzz_EveryPath_TheQuoteOfABoundRefereeIsWhatTheSwapSettles(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed
    ) public {
        uint256 amount = bound(amountSeed, FUZZ_MIN_AMOUNT, FUZZ_MAX_AMOUNT);
        _setFlatFee(bound(feeSeed, DynamicFeeMath.FEE_BASE_BPS, 3_000));
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);

        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));
        uint64 firstTradeAt = chainA.registry.bindingOf(address(trader)).firstTradeAt;
        vm.warp(firstTradeAt + bound(timeSeed, 0, REBATE_WINDOW));
        uint256 age = block.timestamp - firstTradeAt;

        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);
            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            Outcome memory outcome = _assertAgedLaterSwapSettlesItsQuote(
                chainA, trader, REFERRER, _params(zeroForOne, exactIn, amount), age
            );
            assertEq(outcome.discount > 0, age < DISCOUNT_WINDOW, "the discount lands inside its window only");
            assertEq(outcome.rebate > 0, age < REBATE_WINDOW, "the rebate accrues inside its window only");
        }
    }

    /// @notice All four paths, both directions: a first swap quoted with the referrer it carries binds it and settles
    ///         exactly the quote, rebate and discount included, over a fuzzed request size, fee rate and time of day
    ///         in the life of the chain: the windows of a first swap are always open, whatever the clock says.
    function testFuzz_EveryPath_TheQuoteOfAFirstSwapThatBindsAReferrerIsWhatTheSwapSettles(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed
    ) public {
        uint256 amount = bound(amountSeed, FUZZ_MIN_AMOUNT, FUZZ_MAX_AMOUNT);
        _setFlatFee(bound(feeSeed, DynamicFeeMath.FEE_BASE_BPS, 3_000));
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        vm.warp(block.timestamp + bound(timeSeed, 0, 730 days));

        for (uint8 shape = 0; shape < 8; shape++) {
            (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);
            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            SwapParams memory params = _params(zeroForOne, exactIn, amount);
            Outcome memory outcome = _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, params);
            assertGt(outcome.rebate, 0, "the rebate is quoted and settled");
            assertGt(outcome.discount, 0, "the discount is quoted and settled");
        }
    }

    /// @notice Around the two referral deadlines, on all four paths and in both directions: the last second of the
    ///         discount window still lands the discount, the first second after it leaves the discount share with
    ///         the treasury while the rebate continues, the last second of the rebate window still rebates, and the
    ///         first second after it earns nothing. The quote follows the swap through each of them, wei for wei.
    function test_AtTheReferralDeadlines_EveryPathQuotesWhatTheSwapSettles() public {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));
        uint64 firstTradeAt = chainA.registry.bindingOf(address(trader)).firstTradeAt;

        uint256[4] memory ages =
            [uint256(DISCOUNT_WINDOW - 1), DISCOUNT_WINDOW, uint256(REBATE_WINDOW - 1), REBATE_WINDOW];
        for (uint256 deadline = 0; deadline < ages.length; deadline++) {
            vm.warp(firstTradeAt + ages[deadline]);
            for (uint8 shape = 0; shape < 8; shape++) {
                (bool zeroForOne, bool exactIn, bool feeOnInput) = _shape(shape);
                _configureFeeSide(chainA, zeroForOne, feeOnInput);
                SwapParams memory params = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
                Outcome memory outcome =
                    _assertAgedLaterSwapSettlesItsQuote(chainA, trader, REFERRER, params, ages[deadline]);
                if (deadline == 3) _assertNoReferralEvents(outcome, chainA);
                assertEq(
                    outcome.discount > 0, ages[deadline] < DISCOUNT_WINDOW, "the discount lands inside its window only"
                );
                assertEq(
                    outcome.rebate > 0, ages[deadline] < REBATE_WINDOW, "the rebate accrues inside its window only"
                );
            }
        }
    }

    /// @notice Without referral economics the quote is the undiscounted swap, field by field, on both entries.
    function test_WithoutReferralEconomics_QuotesTheUndiscountedSwap() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        // A first swap without a valid referrer, and one whose only address is the referee itself.
        _assertQuoteUses(chainA, _newTrader(), params, address(0), address(0));
        AtomicSessionAccount selfHinted = _newTrader();
        _assertQuoteUses(chainA, selfHinted, params, address(selfHinted), address(0));

        // A fee currency without an activity threshold, for a referee that is bound.
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        chainA.registry.setActivityThreshold(address(token0), 0);
        _assertQuoteUses(chainA, trader, params, REFERRER, address(0));
        chainA.registry.setActivityThreshold(address(token0), ACTIVITY_THRESHOLD);

        // After both referral windows lapsed.
        uint64 firstTradeAt = chainA.registry.bindingOf(address(trader)).firstTradeAt;
        vm.warp(firstTradeAt + 730 days);
        _assertQuoteUses(chainA, trader, params, REFERRER, address(0));

        // Both entries agree on it.
        _assertQuotesEqual(
            lens.quoteSwap(chainA.hook, chainA.key, params, address(trader)),
            _quote(chainA, params, address(trader), REFERRER)
        );
    }

    /// @notice A quote for a zero amount is a fee preview only: no amounts and no referral fields, on both
    ///         entries, and the Registry is not asked.
    function test_ZeroAmountQuote_PreviewsTheFeeAndNothingElse() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = SwapParams({zeroForOne: true, amountSpecified: 0, sqrtPriceLimitX96: 0});

        vm.expectCall(
            chainA.registryProxy, abi.encodeWithSelector(IMemeverseReferralRegistry.previewFirstSwap.selector), 0
        );
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), REFERRER);

        assertGt(quote.feeBps, 0, "the fee is previewed");
        assertTrue(quote.protocolFeeOnInput, "the fee side is previewed");
        assertEq(quote.estimatedUserInputAmount, 0, "no input");
        assertEq(quote.estimatedUserOutputAmount, 0, "no output");
        assertEq(quote.estimatedLpFeeAmount, 0, "no LP fee");
        assertEq(quote.estimatedProtocolFeeAmount, 0, "no protocol fee");
        assertEq(quote.referralRebateAmount, 0, "no rebate");
        assertEq(quote.referralDiscountAmount, 0, "no discount");
        _assertQuotesEqual(quote, lens.quoteSwap(chainA.hook, chainA.key, params, address(trader)));
    }

    // -----------------------------------------------------------------
    // Which preview the quote asks for
    // -----------------------------------------------------------------

    /// @notice The quote is routed by the Registry's trade clock alone. A referee that has not traded is
    ///         previewed as a first swap; one that has traded is previewed as a referred swap, whether or not
    ///         it is bound. Both previews receive the address the quote carries. The zero trader is not
    ///         previewed at all.
    function test_RoutesThePreviewByTheRegistryTradeClock() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        // Not traded yet: the first-swap preview with the referrer, and never the referred-swap preview.
        AtomicSessionAccount trader = _newTrader();
        uint256 firstFee = _plainSwap(chainA, params, address(trader)).grossProtocolFee;
        vm.expectCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewFirstSwap, (address(trader), REFERRER, address(token0), firstFee)
            )
        );
        _quote(chainA, params, address(trader), REFERRER);
        vm.expectCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewReferral, (address(trader), REFERRER, address(token0), firstFee)
            ),
            0
        );
        _quote(chainA, params, address(trader), REFERRER);

        // Traded and bound: the referred-swap preview, on the entry without a referrer as well.
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        uint256 laterFee = _plainSwap(chainA, params, address(trader)).grossProtocolFee;
        vm.expectCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewReferral, (address(trader), address(0), address(token0), laterFee)
            )
        );
        lens.quoteSwap(chainA.hook, chainA.key, params, address(trader));

        // Traded without being bound: still the referred-swap preview, carrying the quote's address. A first
        // trade has already happened, so the first-swap preview is never asked for again.
        AtomicSessionAccount quiet = _newTrader();
        _checkedFirstSwap(chainA, quiet, address(0), address(0), params);
        uint256 quietFee = _plainSwap(chainA, params, address(quiet)).grossProtocolFee;
        vm.expectCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewReferral, (address(quiet), REFERRER, address(token0), quietFee)
            )
        );
        _quote(chainA, params, address(quiet), REFERRER);
        vm.expectCall(
            chainA.registryProxy, abi.encodeWithSelector(IMemeverseReferralRegistry.previewFirstSwap.selector), 0
        );
        _quote(chainA, params, address(quiet), REFERRER);

        // The zero trader, which no account session can have as principal: nothing is previewed either. The
        // expectation names the whole call: a counted expectation cannot be armed twice in one test.
        PlainSwap memory zeroPlain = _plainSwap(chainA, params, address(0));
        vm.expectCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewFirstSwap,
                (address(0), REFERRER, address(token0), zeroPlain.grossProtocolFee)
            ),
            0
        );
        _assertQuoteIsPlain(_quote(chainA, params, address(0), REFERRER), zeroPlain);
    }

    /// @notice A Registry not bound to the hook yet (no setHook) makes execution revert NotHook, so the
    ///         quote fails closed with the same error instead of previewing referral amounts.
    function test_RegistryHookUnbound_QuoteRevertsNotHook() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        vm.mockCall(chainA.registryProxy, abi.encodeCall(IMemeverseReferralRegistry.hook, ()), abi.encode(address(0)));

        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        _quote(chainA, params, address(trader), REFERRER);
    }

    /// @notice A Registry bound to another hook makes execution revert NotHook, so quoteSwap fails closed
    ///         with the same error too.
    function test_RegistryBoundToAnotherHook_QuoteRevertsNotHook() public {
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        vm.mockCall(
            chainA.registryProxy, abi.encodeCall(IMemeverseReferralRegistry.hook, ()), abi.encode(address(0xBEEF))
        );

        vm.expectRevert(IMemeverseReferralRegistry.NotHook.selector);
        lens.quoteSwap(chainA.hook, chainA.key, params, address(trader));
    }

    /// @notice The binding check belongs to the preview path only: zero-amount and zero-trader quotes
    ///         still preview their fee without consulting the Registry hook binding.
    function test_RegistryHookUnbound_ZeroAmountAndZeroTraderDoNotRevert() public {
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory zeroAmount = SwapParams({zeroForOne: true, amountSpecified: 0, sqrtPriceLimitX96: 0});
        vm.mockCall(chainA.registryProxy, abi.encodeCall(IMemeverseReferralRegistry.hook, ()), abi.encode(address(0)));

        IMemeverseUniswapHook.SwapQuote memory zeroAmountQuote = _quote(chainA, zeroAmount, address(trader), REFERRER);
        assertEq(zeroAmountQuote.referralRebateAmount, 0, "zero amount: no rebate");
        assertEq(zeroAmountQuote.referralDiscountAmount, 0, "zero amount: no discount");

        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        IMemeverseUniswapHook.SwapQuote memory zeroTraderQuote = _quote(chainA, params, address(0), REFERRER);
        assertEq(zeroTraderQuote.referralRebateAmount, 0, "zero trader: no rebate");
        assertEq(zeroTraderQuote.referralDiscountAmount, 0, "zero trader: no discount");
    }

    /// @notice The zero-Registry early return is also outside the binding check: a hook whose
    ///         referralRegistry() is zero still quotes, with zero referral economics.
    function test_RegistryZeroAddress_QuoteReturnsZeroReferralEconomicsWithoutReverting() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        vm.mockCall(
            address(chainA.hook), abi.encodeCall(IMemeverseUniswapHook.referralRegistry, ()), abi.encode(address(0))
        );

        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), REFERRER);
        assertEq(quote.referralRebateAmount, 0, "zero registry: no rebate");
        assertEq(quote.referralDiscountAmount, 0, "zero registry: no discount");
        assertGt(quote.estimatedUserOutputAmount, 0, "zero registry: quote still prices the swap");
    }

    // -----------------------------------------------------------------
    // Conservation guard
    // -----------------------------------------------------------------

    /// @notice A Registry preview that answers more than the gross protocol fee is refused by the quote on both
    ///         entries, with the hook's own conservation error, before the discount reaches the settlement math.
    function test_RevertWhen_ThePreviewAnswersMoreThanTheGrossProtocolFee() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        uint256 grossProtocolFee = _plainSwap(chainA, params, address(trader)).grossProtocolFee;
        assertGt(grossProtocolFee, 1, "precondition: a fee that can be exceeded");
        bytes memory preview = abi.encodeCall(
            IMemeverseReferralRegistry.previewReferral, (address(trader), address(0), address(token0), grossProtocolFee)
        );

        // A discount above the fee on its own. The settlement math rejects this one too; the guard fires first.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), uint256(0), grossProtocolFee + 1, true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // A rebate above the fee on its own.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), grossProtocolFee + 1, uint256(0), true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // Neither above the fee, their sum above it: only the guard can see this one.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), grossProtocolFee - 1, uint256(2), true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // Their sum exactly equal to the fee passes: the treasury gets none of the protocol fee.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), grossProtocolFee - 1, uint256(1), true));
        IMemeverseUniswapHook.SwapQuote memory quote = lens.quoteSwap(chainA.hook, chainA.key, params, address(trader));
        vm.clearMockedCalls();
        assertEq(quote.referralRebateAmount, grossProtocolFee - 1, "the rebated part");
        assertEq(quote.referralDiscountAmount, 1, "the discounted part");
        assertEq(
            quote.estimatedProtocolFeeAmount,
            grossProtocolFee - 1,
            "the protocol fee is quoted net of the discount only"
        );
        assertEq(quote.estimatedProtocolFeeAmount - quote.referralRebateAmount, 0, "the treasury gets none");

        // A first swap is guarded the same way, before any discount reaches the math.
        AtomicSessionAccount fresh = _newTrader();
        uint256 firstFee = _plainSwap(chainA, params, address(fresh)).grossProtocolFee;
        vm.mockCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewFirstSwap, (address(fresh), REFERRER, address(token0), firstFee)
            ),
            abi.encode(uint8(1), uint256(0), firstFee + 1, true)
        );
        vm.expectRevert(IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector);
        _quote(chainA, params, address(fresh), REFERRER);
        vm.clearMockedCalls();
    }

    /// @notice An exact-output swap with the fee on the output carries a discount, so an oversized preview answer
    ///         matters on it like on any other: the conservation guard refuses it on both entries, with the hook's
    ///         own error and before the discount reaches the settlement math.
    function test_RevertWhen_ExactOutWithFeeOnOutput_ThePreviewAnswersMoreThanTheGrossProtocolFee() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(chainA, true, false);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        uint256 grossProtocolFee = _plainSwap(chainA, params, address(trader)).grossProtocolFee;
        assertGt(grossProtocolFee, 1, "precondition: a fee that can be exceeded");
        bytes memory preview = abi.encodeCall(
            IMemeverseReferralRegistry.previewReferral, (address(trader), address(0), address(token1), grossProtocolFee)
        );

        // A discount above the fee on its own. The settlement math rejects this one too; the guard fires first.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), uint256(0), grossProtocolFee + 1, true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // A rebate above the fee on its own.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), grossProtocolFee + 1, uint256(0), true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // Neither above the fee, their sum above it: only the guard can see this one.
        vm.mockCall(chainA.registryProxy, preview, abi.encode(uint8(1), grossProtocolFee - 1, uint256(2), true));
        _assertBothEntriesRefuse(chainA, params, address(trader));
        vm.clearMockedCalls();

        // A first swap is guarded the same way, before any discount reaches the math.
        AtomicSessionAccount fresh = _newTrader();
        uint256 firstFee = _plainSwap(chainA, params, address(fresh)).grossProtocolFee;
        vm.mockCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewFirstSwap, (address(fresh), REFERRER, address(token1), firstFee)
            ),
            abi.encode(uint8(1), uint256(0), firstFee + 1, true)
        );
        vm.expectRevert(IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector);
        _quote(chainA, params, address(fresh), REFERRER);
        vm.clearMockedCalls();
    }

    // -----------------------------------------------------------------
    // A misconfiguration the deployment rules out
    // -----------------------------------------------------------------

    /// @notice The Registry has a threshold for a currency the hook did not register. The quote previews
    ///         amounts for it, because the Registry preview only looks at thresholds, while the swap fails
    ///         closed: the hook refuses referral amounts in a currency it does not take fees in.
    function test_UnderTheExcludedMisconfiguration_QuotePreviewsWhatTheSwapRefuses() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _registerNoLeg(chainA);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), REFERRER);
        assertGt(quote.referralRebateAmount, 0, "the quote previews a rebate");
        assertGt(quote.referralDiscountAmount, 0, "the quote previews a discount");

        (bytes4 reason, bytes4 callback, bytes32 argument) =
            _swapRevertReason(chainA, trader, params, abi.encodePacked(uint8(1), REFERRER));
        assertEq(callback, IHooks.beforeSwap.selector, "the swap fails where its fee is known");
        assertEq(
            reason,
            IMemeverseUniswapHook.ReferralCurrencyNotSupported.selector,
            "the hook fails closed on the unregistered currency"
        );
        assertEq(
            address(uint160(uint256(argument))),
            Currency.unwrap(_feeCurrency(chainA, true)),
            "the refused currency is the one the quote previewed"
        );
    }

    // -----------------------------------------------------------------
    // Exact-out with the fee on the output
    // -----------------------------------------------------------------

    /// @notice With no discount due, the shape quotes and settles like any other: the rebate only.
    function test_ExactOutWithFeeOnOutputAndNoDiscountDue_QuotesWhatTheSwapSettles() public {
        _configureFeeSide(chainA, true, false);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);
        // `THIRD_REFERRER` keeps the default setting: at tier 1 its whole carve-out is the rebate.
        Outcome memory outcome = _checkedFirstSwap(chainA, trader, THIRD_REFERRER, THIRD_REFERRER, params);

        assertGt(outcome.rebate, 0, "the rebate is quoted and settled");
        assertEq(outcome.discount, 0, "no discount is due on this shape");
    }

    /// @notice With a discount due, the quote is what the swap settles: for a first swap that binds the referrer,
    ///         quoted with the referrer it carries, and for a later swap of the referee that carries another
    ///         address, quoted with that address, on both entries where the address matches.
    function test_ExactOutWithFeeOnOutputAndADiscountDue_QuotesWhatTheSwapSettles() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _setDiscount(OTHER_REFERRER, OTHER_REFERRER_DISCOUNT_BPS);
        _configureFeeSide(chainA, true, false);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);

        // A first swap that binds the referrer.
        Outcome memory first = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        assertGt(first.rebate, 0, "the rebate is quoted and settled");
        assertGt(first.discount, 0, "the discount is quoted and settled");

        // A later swap of the referee carrying another address: the quote with that address is the one that
        // must match it. The address-free entries describe the same request without an address, which is the
        // bound referrer's settlement, not this swap's.
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        (uint8 boundTier, uint256 boundRebate, uint256 boundDiscount) =
            _expectedSplit(chainA, REFERRER, plain.grossProtocolFee);
        IMemeverseUniswapHook.SwapQuote memory viaRouter = router.quoteSwap(chainA.key, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory withoutHint = _quote(chainA, params, address(trader), address(0));
        IMemeverseUniswapHook.SwapQuote memory withHint = _quote(chainA, params, address(trader), OTHER_REFERRER);
        Outcome memory outcome =
            _swapAndMeasure(chainA, trader, params, abi.encodePacked(uint8(1), OTHER_REFERRER), OTHER_REFERRER);

        _assertSettlementAtLiveTerms(chainA, outcome, plain, OTHER_REFERRER, params);
        _assertQuoteSettled(chainA, params, withHint, outcome, plain);
        assertEq(viaRouter.referralRebateAmount, boundRebate, "the address-free quote uses the binding");
        assertEq(viaRouter.referralDiscountAmount, boundDiscount, "the address-free quote uses the binding");
        assertEq(withoutHint.referralRebateAmount, boundRebate, "the address-free quote uses the binding");
        assertEq(withoutHint.referralDiscountAmount, boundDiscount, "the address-free quote uses the binding");
        assertGt(uint256(boundTier), 0, "the bound referrer has a tier");
        _assertNoBindingWrite(outcome, chainA);
        assertEq(chainA.registry.referrerOf(address(trader)), REFERRER, "the binding did not move");
    }

    /// @notice With no discount due, the quote of the shape is the undiscounted swap down to the literal amounts,
    ///         on both entries and in both directions: the router entry for a trader without a referrer, and the
    ///         entry with a referrer whose whole carve-out is a rebate. The amounts are those of one half-an-ether
    ///         request on the untouched fixture pool with the fee on the output, read before the shape could quote
    ///         a discount at all, so any change to how it quotes without one shows up here.
    function test_ExactOutWithFeeOnOutputAndNoDiscountDue_TheQuoteIsPinnedToTheUndiscountedAmounts() public {
        for (uint256 direction = 0; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            _configureFeeSide(chainA, zeroForOne, false);
            AtomicSessionAccount trader = _newTrader();
            SwapParams memory params = _params(zeroForOne, false, EXACT_OUT_AMOUNT);
            (uint256 feeBps, uint256 input, uint256 protocolFee, uint256 lpFee) = _pinnedQuote(zeroForOne);

            IMemeverseUniswapHook.SwapQuote memory viaRouter = router.quoteSwap(chainA.key, params, address(trader));
            assertEq(viaRouter.feeBps, feeBps, "fee rate");
            assertEq(viaRouter.estimatedUserInputAmount, input, "undiscounted input");
            assertEq(viaRouter.estimatedUserOutputAmount, EXACT_OUT_AMOUNT, "the requested output");
            assertEq(viaRouter.estimatedProtocolFeeAmount, protocolFee, "the gross protocol fee");
            assertEq(viaRouter.estimatedLpFeeAmount, lpFee, "LP fee");
            assertEq(viaRouter.referralRebateAmount, 0, "no rebate without a referrer");
            assertEq(viaRouter.referralDiscountAmount, 0, "no discount without a referrer");

            // A referrer whose whole carve-out is a rebate: the same swap amounts, and the rebate on top.
            IMemeverseUniswapHook.SwapQuote memory withHint = _quote(chainA, params, address(trader), THIRD_REFERRER);
            assertEq(withHint.feeBps, feeBps, "fee rate, with a referrer");
            assertEq(withHint.estimatedUserInputAmount, input, "undiscounted input, with a referrer");
            assertEq(withHint.estimatedUserOutputAmount, EXACT_OUT_AMOUNT, "the requested output, with a referrer");
            assertEq(withHint.estimatedProtocolFeeAmount, protocolFee, "the gross protocol fee: nothing is discounted");
            assertEq(withHint.estimatedLpFeeAmount, lpFee, "LP fee, with a referrer");
            assertEq(withHint.referralDiscountAmount, 0, "no discount is due");
            assertGt(withHint.referralRebateAmount, 0, "the rebate is quoted");
        }
    }

    /// @notice With a discount due, over any request size and in both directions, the quote is what the swap settles:
    ///         the trader's input and output, the LP fee, the treasury receipt, the rebate and the discount. As a
    ///         first swap that binds the referrer, quoted with the referrer it carries, and as a later swap of the
    ///         bound referee, quoted on both entries.
    function testFuzz_ExactOutWithFeeOnOutputAndADiscountDue_QuotesWhatTheSwapSettles(
        uint256 amountSeed,
        bool zeroForOne
    ) public {
        uint256 amount = bound(amountSeed, FUZZ_MIN_AMOUNT, FUZZ_MAX_AMOUNT);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(chainA, zeroForOne, false);
        SwapParams memory params = _params(zeroForOne, false, amount);

        // A first swap that binds the referrer.
        Outcome memory first = _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, params);
        assertGt(first.discount, 0, "the discount is quoted and settled");
        assertGt(first.rebate, 0, "the rebate is quoted and settled");

        // A later swap of a bound referee: both entries.
        _configureFeeSide(chainA, zeroForOne, true);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(zeroForOne, true, SWAP_AMOUNT));
        _configureFeeSide(chainA, zeroForOne, false);

        _assertLaterSwapSettlesItsQuote(chainA, trader, REFERRER, params);
    }

    /// @notice What the discounted quote saves and the LP fee it quotes are taken off the curve, independently of
    ///         the settlement math: the saving is the core input of the undiscounted output target minus the core
    ///         input of that target less the discount, and the LP fee is the standard input-side fee on the first of
    ///         the two, the fee the same request pays without a discount. Both directions.
    function test_ExactOutWithFeeOnOutput_TheQuotedSavingAndLpFeeAreTakenOffTheCurve() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(chainA, true, true);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));

        for (uint256 direction = 0; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            _configureFeeSide(chainA, zeroForOne, false);
            SwapParams memory params = _params(zeroForOne, false, EXACT_OUT_AMOUNT);
            // The same trader on both sides, so both see one fee rate: the undiscounted swap as the hook's fee
            // bridge quotes it, and the discounted one through the Lens.
            PlainSwap memory undiscounted = _plainSwap(chainA, params, address(trader));
            IMemeverseUniswapHook.SwapQuote memory discounted = _quote(chainA, params, address(trader), address(0));
            assertGt(discounted.referralDiscountAmount, 0, "a discounted swap");

            uint256 undiscountedTarget = EXACT_OUT_AMOUNT + undiscounted.grossProtocolFee;
            uint256 discountedTarget = undiscountedTarget - discounted.referralDiscountAmount;
            uint256 undiscountedCoreInput = _coreInputForExactOut(
                undiscounted.liquidity, undiscounted.preSqrtPriceX96, zeroForOne, undiscountedTarget
            );
            uint256 discountedCoreInput = _coreInputForExactOut(
                undiscounted.liquidity, undiscounted.preSqrtPriceX96, zeroForOne, discountedTarget
            );
            uint256 lpFeeBps = OrdinarySwapMath.deriveFeeSplit(undiscounted.feeBps).lpFeeBps;

            assertEq(discounted.feeBps, undiscounted.feeBps, "the same fee rate");
            assertEq(
                discounted.estimatedLpFeeAmount,
                _inputLpFee(undiscountedCoreInput, lpFeeBps),
                "the LP fee is the standard fee on the undiscounted core input"
            );
            assertEq(discounted.estimatedLpFeeAmount, undiscounted.lpFee, "the undiscounted LP fee");
            assertEq(
                discounted.estimatedUserInputAmount,
                discountedCoreInput + discounted.estimatedLpFeeAmount,
                "the input is the reduced core input plus that fee"
            );
            assertEq(
                undiscounted.userInput - discounted.estimatedUserInputAmount,
                undiscountedCoreInput - discountedCoreInput,
                "input saved = core input of the undiscounted target - core input of the discounted target"
            );
            assertEq(discounted.estimatedUserOutputAmount, EXACT_OUT_AMOUNT, "the requested output");
            assertGt(undiscountedCoreInput, discountedCoreInput, "the discount really asks the pool for less");
        }
    }

    /// @notice A discount equal to the whole gross protocol fee is out of reach for an honest Registry, so the
    ///         Registry's answers are stubbed here. The quote then charges no protocol fee, still promises the
    ///         requested output, and is what the swap settles: the hook reserves nothing on the output, so the pool
    ///         is asked for the requested output alone, and the LP fee is untouched.
    function test_ExactOutWithFeeOnOutput_DiscountEqualToTheGrossProtocolFee_QuotesNoProtocolFeeAndTheRequestedOutput()
        public
    {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(chainA, true, true);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));

        _configureFeeSide(chainA, true, false);
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        assertGt(plain.grossProtocolFee, 0, "precondition: a protocol fee to give away");
        vm.mockCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.previewReferral,
                (address(trader), address(0), address(token1), plain.grossProtocolFee)
            ),
            abi.encode(uint8(1), uint256(0), plain.grossProtocolFee, true)
        );
        vm.mockCall(
            chainA.registryProxy,
            abi.encodeCall(
                IMemeverseReferralRegistry.onReferredSwap,
                (address(trader), address(0), address(token1), plain.grossProtocolFee)
            ),
            abi.encode(uint256(0), plain.grossProtocolFee)
        );

        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), address(0));
        assertEq(quote.estimatedProtocolFeeAmount, 0, "no protocol fee is left to bear");
        assertEq(quote.estimatedUserOutputAmount, EXACT_OUT_AMOUNT, "still the requested output");
        assertEq(quote.referralDiscountAmount, plain.grossProtocolFee, "the discount is the whole gross protocol fee");
        assertEq(quote.referralRebateAmount, 0, "no rebate");
        assertEq(quote.estimatedLpFeeAmount, plain.lpFee, "the LP fee is untouched");

        Outcome memory outcome = _swapAndMeasure(chainA, trader, params, "", REFERRER);

        assertEq(outcome.traderOutputReceived, EXACT_OUT_AMOUNT, "the trader receives its request");
        assertEq(outcome.traderInputPaid, quote.estimatedUserInputAmount, "quote input = paid input");
        assertEq(outcome.lpFeeCollected, plain.lpFee, "the LP fee is the undiscounted one");
        assertEq(outcome.treasuryDelta, 0, "the treasury receives nothing of the protocol fee");
        assertEq(outcome.custodyDelta, 0, "no rebate custody");
        // The pool is asked for the requested output alone: no reservation is carved out of it.
        assertEq(
            outcome.poolInputReceived,
            _coreInputForExactOut(plain.liquidity, plain.preSqrtPriceX96, true, EXACT_OUT_AMOUNT),
            "the core fills the requested output alone"
        );
    }

    // -----------------------------------------------------------------
    // A trader price limit
    // -----------------------------------------------------------------

    /// @notice At the capacity of an internal price limit the shape is gated on its undiscounted output target, the
    ///         way the hook gates it before the core swap, and the quote and the hook agree on every request around
    ///         the boundary. The largest request that fits exactly fills the limit and settles its discount like any
    ///         other. One wei more does not fit although the smaller target the discount asks the pool for would:
    ///         the quote refuses it and the swap reverts, with the same error raised before the core swap. One wei
    ///         inside, the swap is quoted and settles wei for wei under the same limit. Both directions.
    function test_ExactOutWithFeeOnOutput_AtTheCapacityOfAPriceLimit_TheQuoteAndTheHookRefuseAlike() public {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        for (uint256 direction = 0; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            uint256 atStart = vm.snapshotState();
            AtomicSessionAccount trader = _boundReferee(zeroForOne);

            _configureFeeSide(chainA, zeroForOne, false);
            uint160 limitX96 = _limitTicksAway(zeroForOne ? -LIMIT_DISTANCE_TICKS : LIMIT_DISTANCE_TICKS);
            (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState(chainA);
            OrdinarySwapMath.CapacityResult memory capacity =
                OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
            uint256 boundary = _largestRequestThatFits(chainA, zeroForOne, false, limitX96, capacity.outputCapacity);

            uint256 atTheBoundary = vm.snapshotState();
            _assertPathTwoIsRefusedOnePastTheLimit(trader, zeroForOne, boundary, limitX96, capacity.outputCapacity);
            _assertPathTwoSettlesItsDiscountOnTheLimit(trader, zeroForOne, boundary, limitX96, capacity.outputCapacity);
            // The swap on the limit moved the price onto it; the next request starts from where it was computed.
            vm.revertToState(atTheBoundary);
            _assertPathTwoIsQuotedOneInsideTheLimit(trader, zeroForOne, boundary, limitX96);

            vm.revertToState(atStart);
        }
    }

    /// @notice An exact-in swap with the fee on the input swaps the discount inside its core input, so near the
    ///         capacity of an internal price limit the larger target can stop fitting. At the largest request that
    ///         fits without a discount there is no room left for it: the undiscounted quote still answers, the
    ///         discounted one refuses the request and the discounted swap reverts with the same error, raised before
    ///         the core swap. Halfway down there is room, and the discounted request is quoted and settles wei for
    ///         wei under the same limit. Both directions.
    function test_ExactInWithFeeOnInput_WhenTheDiscountPushesTheCoreInputPastThePriceLimit_TheQuoteAndTheHookRefuseAlike()
        public
    {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        for (uint256 direction = 0; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            uint256 atStart = vm.snapshotState();
            AtomicSessionAccount trader = _boundReferee(zeroForOne);

            _configureFeeSide(chainA, zeroForOne, true);
            uint160 limitX96 = _limitTicksAway(zeroForOne ? -LIMIT_DISTANCE_TICKS : LIMIT_DISTANCE_TICKS);
            (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState(chainA);
            OrdinarySwapMath.CapacityResult memory capacity =
                OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
            uint256 boundary = _largestRequestThatFits(chainA, zeroForOne, true, limitX96, capacity.inputCapacity);
            SwapParams memory atBoundary = _limited(zeroForOne, true, boundary, limitX96);

            // The request fits without a discount, and the discount is larger than the room it leaves.
            assertTrue(_isQuoted(chainA, atBoundary), "precondition: the boundary request fits undiscounted");
            PlainSwap memory plain = _plainSwap(chainA, atBoundary, address(trader));
            (,, uint256 discount) = _expectedSplit(chainA, REFERRER, plain.grossProtocolFee);
            assertGt(discount, capacity.inputCapacity - plain.coreInput, "precondition: the discount exceeds the room");
            assertGt(discount, 1, "precondition: a discount of more than one wei");

            vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
            _quote(chainA, atBoundary, address(trader), address(0));
            (bytes4 reason, bytes4 callback,) = _swapRevertReason(chainA, trader, atBoundary, "");
            assertEq(callback, IHooks.beforeSwap.selector, "the swap is refused before the core swap");
            assertEq(reason, OrdinarySwapMath.FinalTargetNotExecutable.selector, "refused by the capacity gate");

            // Halfway down there is room for the discount: quoted and settled wei for wei under the same limit.
            SwapParams memory insideLimit = _limited(zeroForOne, true, boundary / 2, limitX96);
            assertGt(
                _quote(chainA, insideLimit, address(trader), address(0)).referralDiscountAmount,
                0,
                "a discounted quote under the limit"
            );
            _assertLaterSwapSettlesItsQuote(chainA, trader, REFERRER, insideLimit);

            vm.revertToState(atStart);
        }
    }

    /// @notice An exact-output request with the fee on the input that exactly fills an internal price limit moves the
    ///         pool onto the limit, and both the Router quote without referral economics and the discounted quote match
    ///         the settled swap wei for wei.
    /// @dev Pinned state: the fee held flat, a referee bound by a one-ether swap, and the limit 800 ticks below the
    ///      price that swap leaves.
    function test_ExactOutWithFeeOnInput_ExactlyFillingAPriceLimit_QuoteMatchesSettledInput() public {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _boundReferee(true);
        _configureFeeSide(chainA, true, true);
        uint160 limitX96 = _limitTicksAway(-LIMIT_DISTANCE_TICKS);
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState(chainA);
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, true, limitX96);
        uint256 boundary = _largestRequestThatFits(chainA, true, false, limitX96, capacity.outputCapacity);
        assertEq(boundary, 3_918_403_239_214_727_046, "pinned request");
        SwapParams memory params = _limited(true, false, boundary, limitX96);
        uint256 atState = vm.snapshotState();

        // Without referral economics: the Router's quote and the swap match wei for wei.
        AtomicSessionAccount stranger = _newTrader();
        IMemeverseUniswapHook.SwapQuote memory plainQuote = router.quoteSwap(chainA.key, params, address(stranger));
        Outcome memory plainSwap = _swapAndMeasure(chainA, stranger, params, "", address(0));
        (uint160 postSqrtPriceX96,,,) = manager.getSlot0(chainA.poolId);
        assertEq(postSqrtPriceX96, limitX96, "precondition: the request exactly fills the price limit");
        assertEq(plainQuote.referralDiscountAmount, 0, "no discount on this quote");
        assertEq(plainSwap.traderInputPaid, plainQuote.estimatedUserInputAmount, "quoted input matches paid input");
        assertEq(plainQuote.estimatedUserOutputAmount, plainSwap.traderOutputReceived, "the output is as quoted");
        assertEq(plainQuote.estimatedLpFeeAmount, plainSwap.lpFeeCollected, "the LP fee is as quoted");
        assertEq(plainQuote.estimatedProtocolFeeAmount, plainSwap.treasuryDelta, "the protocol fee is as quoted");
        uint256 quotedCoreInput = plainQuote.estimatedUserInputAmount - plainQuote.estimatedLpFeeAmount
            - plainQuote.estimatedProtocolFeeAmount;
        assertEq(plainSwap.poolInputReceived, quotedCoreInput, "core input matches quoted core input");

        // With a discount, from the same pool state: every settled amount matches the quote wei for wei.
        vm.revertToState(atState);
        IMemeverseUniswapHook.SwapQuote memory discountedQuote = router.quoteSwap(chainA.key, params, address(trader));
        Outcome memory discountedSwap = _swapAndMeasure(chainA, trader, params, "", REFERRER);
        assertGt(discountedQuote.referralDiscountAmount, 0, "a discounted swap");
        assertEq(
            discountedSwap.traderInputPaid,
            discountedQuote.estimatedUserInputAmount,
            "discounted quoted input matches paid input"
        );
        assertEq(
            discountedQuote.estimatedUserOutputAmount, discountedSwap.traderOutputReceived, "the output is as quoted"
        );
        assertEq(discountedQuote.estimatedLpFeeAmount, discountedSwap.lpFeeCollected, "the LP fee is as quoted");
        assertEq(discountedQuote.referralRebateAmount, discountedSwap.rebate, "the rebate is as quoted");
        assertEq(discountedQuote.referralDiscountAmount, discountedSwap.discount, "the discount is as quoted");
        assertEq(
            discountedSwap.treasuryDelta,
            discountedQuote.estimatedProtocolFeeAmount - discountedQuote.referralRebateAmount,
            "treasury receipt = estimated protocol fee - rebate"
        );
    }

    /// @notice When an exact-output swap with the fee on the output has an undiscounted target that exactly fills an
    ///         internal price limit, the discounted swap and the undiscounted swap collect the exact same LP fee and
    ///         both match their quotes wei for wei. Tested in both swap directions.
    function test_ExactOutWithFeeOnOutput_ExactlyFillingAPriceLimit_DiscountedAndUndiscountedLpFeesMatch() public {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        for (uint256 direction = 0; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            uint256 atStart = vm.snapshotState();
            AtomicSessionAccount trader = _boundReferee(zeroForOne);
            AtomicSessionAccount stranger = _newTrader();

            _configureFeeSide(chainA, zeroForOne, false);
            uint160 limitX96 = _limitTicksAway(zeroForOne ? -LIMIT_DISTANCE_TICKS : LIMIT_DISTANCE_TICKS);
            (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState(chainA);
            OrdinarySwapMath.CapacityResult memory capacity =
                OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
            uint256 boundary = _largestRequestThatFits(chainA, zeroForOne, false, limitX96, capacity.outputCapacity);
            SwapParams memory onLimit = _limited(zeroForOne, false, boundary, limitX96);
            uint256 undiscountedTarget =
                OrdinarySwapMath.deriveSettlementPlan(onLimit.amountSpecified, false, _flatFeeSplit()).coreOutputTarget;
            assertEq(
                undiscountedTarget,
                capacity.outputCapacity,
                "precondition: undiscounted target exactly fills limit capacity"
            );

            uint256 atBoundary = vm.snapshotState();
            IMemeverseUniswapHook.SwapQuote memory plainQuote = _quote(chainA, onLimit, address(stranger), address(0));
            Outcome memory plainSwap = _swapAndMeasure(chainA, stranger, onLimit, "", address(0));
            (uint160 postSqrtPriceX96,,,) = manager.getSlot0(chainA.poolId);
            assertEq(postSqrtPriceX96, limitX96, "precondition: undiscounted swap lands on the price limit");

            vm.revertToState(atBoundary);
            IMemeverseUniswapHook.SwapQuote memory discountedQuote =
                _quote(chainA, onLimit, address(trader), address(0));
            Outcome memory discountedSwap = _swapAndMeasure(chainA, trader, onLimit, "", REFERRER);

            assertEq(plainQuote.referralDiscountAmount, 0, "no discount on undiscounted quote");
            assertGt(discountedQuote.referralDiscountAmount, 0, "discount applied on discounted quote");
            assertEq(
                plainQuote.estimatedUserInputAmount,
                plainSwap.traderInputPaid,
                "undiscounted quoted input matches paid input"
            );
            assertEq(
                plainQuote.estimatedLpFeeAmount,
                plainSwap.lpFeeCollected,
                "undiscounted quoted LP fee matches collected LP fee"
            );
            assertEq(
                discountedQuote.estimatedUserInputAmount,
                discountedSwap.traderInputPaid,
                "discounted quoted input matches paid input"
            );
            assertEq(
                discountedQuote.estimatedLpFeeAmount,
                discountedSwap.lpFeeCollected,
                "discounted quoted LP fee matches collected LP fee"
            );
            assertEq(
                discountedSwap.lpFeeCollected,
                plainSwap.lpFeeCollected,
                "discounted and undiscounted LP fees match at exact internal price limit"
            );

            vm.revertToState(atStart);
        }
    }

    /// @notice Across a tick-bitmap word edge, a request whose undiscounted target equals the one-step capacity (one
    ///         wei above the two-step core capacity up to the price limit) is rejected alike by the Router quote, the
    ///         discounted Lens quote, and `beforeSwap` for both undiscounted and discounted swaps. One wei less fits
    ///         the two-step capacity and settles wei for wei with its quotes, preserving LP fee parity.
    /// @dev Pinned state: the word-edge pool after a one-tenth-of-an-ether swap up, which leaves it at tick 17,
    ///      right above the edge at tick 0; the fee held flat; the price limit 300 ticks below. The referee is bound
    ///      on the chain's other pool, so the word-edge pool stays where it is until the discounted swap.
    function test_WordEdge_AtTheOneStepCapacity_LensAndBeforeSwapRejectAlike() public {
        _setFlatFee(LIMITED_FEE_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        ChainContext memory pool = wordEdgePool;
        _configureFeeSide(pool, true, false);
        SwapParams memory up = SwapParams({
            zeroForOne: false, amountSpecified: -int256(0.1 ether), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
        });
        _swapAndMeasure(pool, _newTrader(), up, "", address(0));
        (uint160 preSqrtPriceX96, int24 startTick,,) = manager.getSlot0(pool.poolId);
        uint128 liquidity = manager.getLiquidity(pool.poolId);
        assertEq(startTick, 17, "pinned state: just above the word edge at tick 0");

        AtomicSessionAccount trader = _newTrader();
        _bindByFirstSwap(chainA, trader, REFERRER);

        uint160 limitX96 = TickMath.getSqrtPriceAtTick(-300);
        uint256 request = 1_519_635_235_375_589_530;
        SwapParams memory params = _limited(true, false, request, limitX96);

        // One step prices one wei more output up to the limit than the two steps the core takes at tick 0.
        uint160 edgeX96 = TickMath.getSqrtPriceAtTick(0);
        uint256 oneStepCapacity = SqrtPriceMath.getAmount1Delta(limitX96, preSqrtPriceX96, liquidity, false);
        uint256 twoStepCapacity = SqrtPriceMath.getAmount1Delta(edgeX96, preSqrtPriceX96, liquidity, false)
            + SqrtPriceMath.getAmount1Delta(limitX96, edgeX96, liquidity, false);
        assertEq(oneStepCapacity, 1_578_732_161_195_751_346, "pinned one-step capacity");
        assertEq(twoStepCapacity, oneStepCapacity - 1, "the core falls one wei short of the one-step capacity");

        uint256 grossProtocolFee = OrdinarySwapMath.deriveSettlementPlan(params.amountSpecified, false, _flatFeeSplit())
            .coreOutputTarget - request;
        assertEq(
            request + grossProtocolFee, oneStepCapacity, "the undiscounted target exactly fills the one-step capacity"
        );
        assertEq(_coreStepCount(pool, params, int256(request + grossProtocolFee)), 2, "the core steps at tick 0");

        // At the one-step capacity (one wei above two-step core capacity), both quotes and beforeSwap reject alike.
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        router.quoteSwap(pool.key, params, address(QUOTE_PROBE_TRADER));

        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        _quote(pool, params, address(trader), address(0));

        (bytes4 plainReason, bytes4 plainCallback,) = _swapRevertReason(pool, _newTrader(), params, "");
        assertEq(plainCallback, IHooks.beforeSwap.selector, "undiscounted swap refused before the core swap");
        assertEq(
            plainReason,
            OrdinarySwapMath.FinalTargetNotExecutable.selector,
            "undiscounted swap refused by the capacity gate"
        );

        (bytes4 discountedReason, bytes4 discountedCallback,) = _swapRevertReason(pool, trader, params, "");
        assertEq(discountedCallback, IHooks.beforeSwap.selector, "discounted swap refused before the core swap");
        assertEq(
            discountedReason,
            OrdinarySwapMath.FinalTargetNotExecutable.selector,
            "discounted swap refused by the capacity gate"
        );

        // One wei smaller fits the two-step capacity: both undiscounted and discounted settle wei for wei with quotes.
        SwapParams memory smaller = _limited(true, false, request - 1, limitX96);
        uint256 atSmaller = vm.snapshotState();

        AtomicSessionAccount stranger = _newTrader();
        IMemeverseUniswapHook.SwapQuote memory smallerPlainQuote =
            router.quoteSwap(pool.key, smaller, address(stranger));
        Outcome memory smallerPlainSwap = _swapAndMeasure(pool, stranger, smaller, "", address(0));
        assertEq(smallerPlainQuote.referralDiscountAmount, 0, "no discount on undiscounted quote");
        assertEq(smallerPlainQuote.estimatedUserOutputAmount, request - 1, "undiscounted quoted output");
        assertEq(smallerPlainSwap.traderOutputReceived, request - 1, "undiscounted received output");
        assertEq(
            smallerPlainQuote.estimatedUserInputAmount,
            smallerPlainSwap.traderInputPaid,
            "undiscounted quoted input matches paid input"
        );
        assertEq(
            smallerPlainQuote.estimatedLpFeeAmount,
            smallerPlainSwap.lpFeeCollected,
            "undiscounted quoted LP fee matches collected LP fee"
        );
        assertEq(
            smallerPlainQuote.estimatedProtocolFeeAmount,
            smallerPlainSwap.treasuryDelta,
            "undiscounted quoted protocol fee matches treasury receipt"
        );

        vm.revertToState(atSmaller);
        IMemeverseUniswapHook.SwapQuote memory smallerDiscountedQuote =
            _quote(pool, smaller, address(trader), address(0));
        Outcome memory smallerDiscountedSwap = _swapAndMeasure(pool, trader, smaller, "", REFERRER);
        assertGt(smallerDiscountedQuote.referralDiscountAmount, 0, "a discount is due");
        assertEq(smallerDiscountedQuote.estimatedUserOutputAmount, request - 1, "discounted quoted output");
        assertEq(smallerDiscountedSwap.traderOutputReceived, request - 1, "discounted received output");
        assertEq(
            smallerDiscountedQuote.estimatedUserInputAmount,
            smallerDiscountedSwap.traderInputPaid,
            "discounted quoted input matches paid input"
        );
        assertEq(
            smallerDiscountedQuote.estimatedLpFeeAmount,
            smallerDiscountedSwap.lpFeeCollected,
            "discounted quoted LP fee matches collected LP fee"
        );
        assertEq(
            smallerDiscountedSwap.lpFeeCollected,
            smallerPlainSwap.lpFeeCollected,
            "discounted and undiscounted LP fees match at two-step capacity"
        );
        assertEq(smallerDiscountedQuote.referralRebateAmount, smallerDiscountedSwap.rebate, "the rebate is as quoted");
        assertEq(
            smallerDiscountedQuote.referralDiscountAmount, smallerDiscountedSwap.discount, "the discount is as quoted"
        );
        assertEq(
            smallerDiscountedSwap.treasuryDelta,
            smallerDiscountedQuote.estimatedProtocolFeeAmount - smallerDiscountedQuote.referralRebateAmount,
            "treasury receipt = estimated protocol fee - rebate"
        );
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Quotes `trader`'s later swap on both entries right before it, runs it with another referrer in its
    ///         hook data, and checks the settled swap against the live terms of `referrer` and both quotes against
    ///         that swap, wei for wei.
    function _assertLaterSwapSettlesItsQuote(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        address referrer,
        SwapParams memory params
    ) internal returns (Outcome memory outcome) {
        outcome = _assertAgedLaterSwapSettlesItsQuote(chain, trader, referrer, params, 0);
    }

    /// @notice Same for a referee whose first trade lies `age` seconds back, so that either referral window may
    ///         have lapsed: inside both the swap carries the live terms, past the discount window only the rebate
    ///         and the discount share stays with the treasury, past both nothing at all. The swap carries no
    ///         referrer address, so the quote without an address is the one that must match it.
    function _assertAgedLaterSwapSettlesItsQuote(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        address referrer,
        SwapParams memory params,
        uint256 age
    ) internal returns (Outcome memory outcome) {
        PlainSwap memory plain = _plainSwap(chain, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory viaRouter = router.quoteSwap(chain.key, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory withoutHint = _quote(chain, params, address(trader), address(0));
        outcome = _swapAndMeasure(chain, trader, params, "", referrer);

        (uint8 tier, uint256 rebate, uint256 discount) = _expectedSplit(chain, referrer, plain.grossProtocolFee);
        if (age >= REBATE_WINDOW) {
            // Both windows over: nothing is previewed and nothing settles.
            rebate = 0;
            discount = 0;
        } else if (age >= DISCOUNT_WINDOW) {
            discount = 0;
        }
        if (rebate + discount == 0) {
            _assertUnreferredSettlement(chain, params, outcome, plain);
            _assertQuoteIsPlain(viaRouter, plain);
            _assertQuoteIsPlain(withoutHint, plain);
        } else {
            _assertSettlement(chain, outcome, plain, tier, rebate, discount, params);
            _assertQuoteSettled(chain, params, viaRouter, outcome, plain);
            _assertQuoteSettled(chain, params, withoutHint, outcome, plain);
        }
        _assertNoBindingWrite(outcome, chain);
    }

    /// @notice Entry the price-limit tests call from a `try`: the quote of a swap by a trader that never traded, so
    ///         without referral economics. It reverts where the hook refuses the request before the core swap.
    function quoteWithoutReferral(ChainContext calldata chain, SwapParams calldata params)
        external
        returns (IMemeverseUniswapHook.SwapQuote memory quote)
    {
        quote = _quote(chain, params, QUOTE_PROBE_TRADER, address(0));
    }

    /// @dev The quote of a request without referral economics, and whether it answered at all.
    function _quoteOrNothing(ChainContext memory chain, SwapParams memory params)
        internal
        returns (IMemeverseUniswapHook.SwapQuote memory quote, bool quoted)
    {
        try this.quoteWithoutReferral(chain, params) returns (IMemeverseUniswapHook.SwapQuote memory answered) {
            return (answered, true);
        } catch {
            return (quote, false);
        }
    }

    function _isQuoted(ChainContext memory chain, SwapParams memory params) internal returns (bool) {
        (, bool quoted) = _quoteOrNothing(chain, params);
        return quoted;
    }

    /// @notice The largest request of the given shape that is still quoted under the price limit: the hook's
    ///         pre-swap capacity check only tightens as the request grows, so a binary search lands on the boundary.
    /// @dev `around` is the capacity up to the limit in the request's own unit, which brackets the boundary.
    function _largestRequestThatFits(
        ChainContext memory chain,
        bool zeroForOne,
        bool exactIn,
        uint160 limitX96,
        uint256 around
    ) internal returns (uint256 amount) {
        uint256 low = around / 2;
        uint256 high = around * 2;
        assertTrue(
            _isQuoted(chain, _limited(zeroForOne, exactIn, low, limitX96)), "precondition: half the capacity fits"
        );
        assertFalse(
            _isQuoted(chain, _limited(zeroForOne, exactIn, high, limitX96)), "precondition: twice the capacity does not"
        );
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            if (_isQuoted(chain, _limited(zeroForOne, exactIn, mid, limitX96))) {
                low = mid;
            } else {
                high = mid;
            }
        }
        amount = low;
    }

    /// @dev One wei past the boundary, for the shape with the fee on the output: the undiscounted output target does
    ///      not fit up to the limit, while the target the discount asks the pool for would. Only the gate on the
    ///      undiscounted number can be refusing it, and both the quote and the hook do.
    function _assertPathTwoIsRefusedOnePastTheLimit(
        AtomicSessionAccount trader,
        bool zeroForOne,
        uint256 boundary,
        uint160 limitX96,
        uint256 outputCapacity
    ) internal {
        SwapParams memory past = _limited(zeroForOne, false, boundary + 1, limitX96);
        assertFalse(_isQuoted(chainA, past), "the undiscounted request is not quoted");

        uint256 pastTarget =
            OrdinarySwapMath.deriveSettlementPlan(past.amountSpecified, false, _flatFeeSplit()).coreOutputTarget;
        (,, uint256 pastDiscount) = _expectedSplit(chainA, REFERRER, pastTarget - (boundary + 1));
        assertGt(pastTarget, outputCapacity, "precondition: the undiscounted target is past the limit's capacity");
        assertLe(pastTarget - pastDiscount, outputCapacity, "precondition: the discounted target would still fit");

        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        _quote(chainA, past, address(trader), address(0));
        (bytes4 reason, bytes4 callback,) = _swapRevertReason(chainA, trader, past, "");
        assertEq(callback, IHooks.beforeSwap.selector, "the swap is refused before the core swap");
        assertEq(reason, OrdinarySwapMath.FinalTargetNotExecutable.selector, "refused by the capacity gate");
    }

    /// @dev On the boundary the undiscounted target exactly fills the limit, and the discount asks the pool for
    ///      less than that. The reduced target is strictly inside the limit, so the core swap is priced from the
    ///      output amount on both sides, and the quote is what the swap settles.
    function _assertPathTwoSettlesItsDiscountOnTheLimit(
        AtomicSessionAccount trader,
        bool zeroForOne,
        uint256 boundary,
        uint160 limitX96,
        uint256 outputCapacity
    ) internal {
        SwapParams memory onLimit = _limited(zeroForOne, false, boundary, limitX96);
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, onLimit, address(trader), address(0));
        assertEq(quote.feeBps, LIMITED_FEE_BPS, "precondition: the flat fee rate");
        assertGt(quote.referralDiscountAmount, 1, "precondition: a discount of more than one wei");
        assertEq(quote.estimatedUserOutputAmount, boundary, "the requested output");
        uint256 grossProtocolFee = OrdinarySwapMath.deriveSettlementPlan(
                onLimit.amountSpecified, false, _flatFeeSplit()
            )
            .coreOutputTarget - boundary;
        assertEq(
            boundary + grossProtocolFee,
            outputCapacity,
            "precondition: the undiscounted target exactly fills the limit's capacity"
        );
        assertEq(
            quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount,
            grossProtocolFee,
            "estimated protocol fee + discount = P"
        );

        Outcome memory outcome = _swapAndMeasure(chainA, trader, onLimit, "", REFERRER);

        assertEq(outcome.traderOutputReceived, boundary, "the trader receives its request");
        assertEq(outcome.traderInputPaid, quote.estimatedUserInputAmount, "quote input = paid input");
        assertEq(outcome.lpFeeCollected, quote.estimatedLpFeeAmount, "quote LP fee = collected LP fee");
        assertEq(outcome.rebate, quote.referralRebateAmount, "quote rebate = accrued rebate");
        assertEq(outcome.discount, quote.referralDiscountAmount, "quote discount = applied discount");
        assertEq(
            outcome.treasuryDelta,
            quote.estimatedProtocolFeeAmount - quote.referralRebateAmount,
            "treasury receipt = estimated protocol fee - rebate"
        );
    }

    /// @dev One wei inside the limit nothing is exactly filled, so the full comparison applies, wei for wei.
    function _assertPathTwoIsQuotedOneInsideTheLimit(
        AtomicSessionAccount trader,
        bool zeroForOne,
        uint256 boundary,
        uint160 limitX96
    ) internal {
        _assertLaterSwapSettlesItsQuote(chainA, trader, REFERRER, _limited(zeroForOne, false, boundary - 1, limitX96));
    }

    /// @notice Binds a fresh trader to `REFERRER` with a one-ether exact-in swap in the given direction, charged with
    ///         the protocol fee on the input.
    function _boundReferee(bool zeroForOne) internal returns (AtomicSessionAccount trader) {
        _configureFeeSide(chainA, zeroForOne, true);
        trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(zeroForOne, true, SWAP_AMOUNT));
    }

    /// @notice Holds the fee of every pool of the hook flat at `feeBps`: the launch-fee floor and its minimum are set
    ///         to it with a one-second decay, so a request's targets do not depend on the pool's history.
    function _setFlatFee(uint256 feeBps) internal {
        chainA.hook
            .setDefaultLaunchFeeConfig(
                IDynamicFeeFacet.LaunchFeeConfig({
                    startFeeBps: uint24(feeBps), minFeeBps: uint24(feeBps), decayDurationSeconds: 1
                })
            );
    }

    function _flatFeeSplit() private pure returns (OrdinarySwapMath.FeeSplit memory) {
        return OrdinarySwapMath.deriveFeeSplit(LIMITED_FEE_BPS);
    }

    function _limited(bool zeroForOne, bool exactIn, uint256 amount, uint160 limitX96)
        private
        pure
        returns (SwapParams memory params)
    {
        params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: limitX96
        });
    }

    /// @notice A price limit `distance` ticks away from the fixture pool's current tick.
    function _limitTicksAway(int24 distance) internal view returns (uint160 limitX96) {
        (, int24 tick,,) = manager.getSlot0(chainA.poolId);
        limitX96 = TickMath.getSqrtPriceAtTick(tick + distance);
    }

    /// @dev Input-side LP fee by its standard formula, written out here: the fee-inclusive input of `coreInput`
    ///      minus `coreInput` itself, rounded up.
    function _inputLpFee(uint256 coreInput, uint256 lpFeeBps) private pure returns (uint256) {
        return FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - lpFeeBps) - coreInput;
    }

    function _pinnedQuote(bool zeroForOne)
        private
        pure
        returns (uint256 feeBps, uint256 input, uint256 protocolFee, uint256 lpFee)
    {
        return zeroForOne
            ? (
                PINNED_FEE_BPS_ZERO_FOR_ONE,
                PINNED_INPUT_ZERO_FOR_ONE,
                PINNED_PROTOCOL_FEE_ZERO_FOR_ONE,
                PINNED_LP_FEE_ZERO_FOR_ONE
            )
            : (
                PINNED_FEE_BPS_ONE_FOR_ZERO,
                PINNED_INPUT_ONE_FOR_ZERO,
                PINNED_PROTOCOL_FEE_ONE_FOR_ZERO,
                PINNED_LP_FEE_ONE_FOR_ZERO
            );
    }

    /// @dev Request shape `shape`, 0 to 7: direction first, then exact-in for the lower half, then the fee side.
    function _shape(uint8 shape) private pure returns (bool zeroForOne, bool exactIn, bool feeOnInput) {
        zeroForOne = shape % 2 == 0;
        exactIn = shape < 4;
        feeOnInput = shape % 4 < 2;
    }

    /// @notice Quotes `trader`'s swap with `hint` and checks the referral amounts: nothing at all for the zero
    ///         referrer, otherwise the live terms of `expectedReferrer`.
    function _assertQuoteUses(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        SwapParams memory params,
        address hint,
        address expectedReferrer
    ) internal {
        PlainSwap memory plain = _plainSwap(chain, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chain, params, address(trader), hint);
        if (expectedReferrer == address(0)) {
            _assertQuoteIsPlain(quote, plain);
            return;
        }
        (uint8 tier, uint256 rebate, uint256 discount) = _expectedSplit(chain, expectedReferrer, plain.grossProtocolFee);
        assertEq(quote.referralRebateAmount, rebate, "quoted rebate");
        assertEq(quote.referralDiscountAmount, discount, "quoted discount");
        assertEq(
            quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount,
            plain.grossProtocolFee,
            "estimated protocol fee + discount = P"
        );
        assertGt(uint256(tier), 0, "the referrer has a tier");
    }

    /// @dev Both quote entries must revert with the hook's conservation error for this swap.
    function _assertBothEntriesRefuse(ChainContext memory chain, SwapParams memory params, address trader) internal {
        vm.expectRevert(IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector);
        lens.quoteSwap(chain.hook, chain.key, params, trader);
        vm.expectRevert(IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector);
        _quote(chain, params, trader, address(0));
    }
}
