// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DynamicFeeFacet} from "../../src/swap/DynamicFeeFacet.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";
import {DynamicFeeFacetMinRouter} from "../mocks/swap/DynamicFeeFacetMinRouter.sol";

/// @title DynamicFeeFacetTest
/// @notice Drives `DynamicFeeFacet` external entries through the `DynamicFeeFacetMinRouter` mini-Router to
///         assert the dynamic-fee facet's storage post-conditions.
/// @dev The facet is delegatecall-only (its `onlyViaRouter` guard rejects direct CALLs), so a Router-style
///      host that re-declares the shared ERC-7201 namespace is the only way to exercise the storage-writing
///      paths (`updateAfterSwap`, `prepareSwapFee`) without deploying the full diamond stack. The guard
///      uses an immutable `__self`, so under delegatecall it passes with no storage seeding. The mini-Router
///      is the trusted dispatcher and exposes read helpers for the shared `(poolId)` and `(trader, poolId)`
///      state. Pure algorithm assertions live in `FeeMath.t.sol` and `DynamicFeeMath.t.sol`; this file covers
///      the facet's storage transitions only.
contract DynamicFeeFacetTest is Test {
    PoolId internal constant POOL_ID = PoolId.wrap(bytes32(uint256(0x1234)));
    address internal constant TRADER_A = address(0xCAFE);
    address internal constant TRADER_B = address(0xBEEF);

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 internal constant SQRT_PRICE_UP = 80024378775772204256025656563;

    DynamicFeeFacetMinRouter internal minRouter;

    function setUp() external {
        // The facet's fee logic never calls back into PoolManager, so a stub address satisfies the
        // non-zero constructor check. The facet is injected so sad-path suites can swap a reverting mock.
        minRouter = new DynamicFeeFacetMinRouter(new DynamicFeeFacet(IPoolManager(makeAddr("manager"))));
        vm.warp(1);
    }

    // -----------------------------------------------------------------
    // Quote / prepare paths must not write realized state
    // -----------------------------------------------------------------

    /// @notice `prepareSwapFee` only refreshes the volatility anchor in storage; it must not write the
    ///         realized swap fields (`weightedVolume0`, `weightedPriceVolume0`, `ewVWAPX18`,
    ///         `shortImpactPpm`, `shortLastTs`) or the trader batch accumulator (`batchAccumPpm`,
    ///         `batchStartTs`). Strong regression guard: a zero→zero assertion would pass even if
    ///         the facet silently wrote zeros, so every field is seeded non-zero and asserted preserved.
    /// @dev The volatility anchor is intentionally seeded stale (`SQRT_PRICE_UP`, != `params.preSqrtPriceX96`)
    ///      and `volLastMoveTs` is aged past `VOL_FILTER_PERIOD_SEC` so `_refreshVolatilityAnchorAndCarry`
    ///      actually runs — proving the non-mutation invariant holds even when the refresh side-effect fires.
    function testPrepareSwapFeeDoesNotWriteRealizedState() external {
        vm.warp(1_000);

        // Seed non-zero realized state. The stale anchor + aged volLastMoveTs force the refresh branch.
        minRouter.seedDynamicFeeState(
            POOL_ID,
            IDynamicFeeFacet.DynamicFeeState({
                weightedVolume0: 1e18,
                weightedPriceVolume0: 1e18,
                ewVWAPX18: 1e18,
                volAnchorSqrtPriceX96: SQRT_PRICE_UP, // stale, != params.preSqrtPriceX96
                volLastMoveTs: uint40(block.timestamp - 100), // aged past VOL_FILTER_PERIOD_SEC (10s) → refresh fires
                volDeviationAccumulator: 1000,
                volCarryAccumulator: 1000,
                shortImpactPpm: 5000,
                shortLastTs: uint40(block.timestamp - 100),
                volLastRefreshTs: 0
            })
        );
        minRouter.seedAddressBatchState(
            TRADER_A,
            POOL_ID,
            IDynamicFeeFacet.AddressBatchState({batchAccumPpm: 1000, batchStartTs: uint64(block.timestamp)})
        );

        // launchTimestamp=0 (default seed) zeroes the launch-fee surcharge so the fee floor does not
        // interfere with the non-mutation assertions (the quote path is what we are guarding, not its
        // precise bps output).
        minRouter.prepareSwapFee(_prepareParams(TRADER_A));

        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        IDynamicFeeFacet.AddressBatchState memory batch = minRouter.readAddressBatchState(TRADER_A, POOL_ID);

        // Realized swap fields MUST be preserved (catches silent writes that a zero→zero guard would miss).
        assertEq(state.weightedVolume0, 1e18, "ewvwap volume preserved");
        assertEq(state.weightedPriceVolume0, 1e18, "ewvwap price-volume preserved");
        assertEq(state.ewVWAPX18, 1e18, "ewvwap preserved");
        assertEq(state.shortImpactPpm, 5000, "short impact preserved");
        assertEq(state.shortLastTs, block.timestamp - 100, "short last ts preserved");
        // Per-trader batch MUST be preserved.
        assertEq(batch.batchAccumPpm, 1000, "batch accum preserved");
        assertEq(batch.batchStartTs, block.timestamp, "batch start ts preserved");
        // Expected side-effect: the volatility anchor was refreshed to `params.preSqrtPriceX96`
        // (SQRT_PRICE_1_1), proving prepareSwapFee ran the refresh path rather than silently skipping it.
        assertEq(state.volAnchorSqrtPriceX96, SQRT_PRICE_1_1, "vol anchor refreshed to preSqrtPriceX96");
    }

    /// @notice The view `quote` forwarder must converge with `prepareSwapFee` on the selected fee for
    ///         identical input — the view memory-refresh path mirrors the storage-refresh path.
    /// @dev Refresh-active seed (mirrors `testPrepareSwapFeeDoesNotWriteRealizedState`): a stale
    ///      `volAnchorSqrtPriceX96` plus `volLastMoveTs` aged past `VOL_FILTER_PERIOD_SEC` force the
    ///      volatility refresh to fire on BOTH paths. Non-zero realized state (EWVWAP / short-impact /
    ///      batch accumulator) makes every derived fee component non-trivial, so a memory-vs-storage
    ///      refresh divergence surfaces in the selected fee rather than hiding behind zeros.
    ///      `quote` is a view, so calling it first leaves storage untouched; `prepareSwapFee` then reads
    ///      the identical pre-refresh state. Hot-path `prepareSwapFee` returns only `feeBps`; final amounts
    ///      and the full dynamic breakdown stay on `quote`.
    ///      Launch-fee floor dominance above the dynamic floor is covered separately in
    ///      `DynamicFeeMath.t.sol::testSelectDynamicFeeLaunchFeeFloorsAboveDynamic`.
    function testQuoteReturnsPreparedSwapFee() external {
        vm.warp(1_000);
        _seedRefreshActiveState();

        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareParams(TRADER_A);

        // `quote` (view, memory volatility refresh) and `prepareSwapFee` (storage refresh) select once from
        // the same original request curve, so the fee must match bit-for-bit.
        IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);
        uint256 preparedFeeBps = minRouter.prepareSwapFee(params);

        _assertQuotePrepareConvergence(quoted, preparedFeeBps, "");
        assertGt(quoted.estimatedInputAmount, 0, "final user input");
        assertGt(quoted.estimatedOutputAmount, 0, "final user output");
        assertGt(quoted.estimatedGrossOutputAmount, 0, "final core gross output");
    }

    /// @notice Exact-output quote and prepare select the same fee while quote returns final settlement amounts.
    function testQuoteExactOutputReturnsFinalSettlementAndMatchesPreparedFee() external {
        vm.warp(1_000);
        _seedRefreshActiveState();

        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareExactOutputParams(TRADER_A);

        IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);
        uint256 preparedFeeBps = minRouter.prepareSwapFee(params);

        _assertQuotePrepareConvergence(quoted, preparedFeeBps, " exact-output");
        assertGt(quoted.estimatedInputAmount, 0, "final user input");
        assertGe(quoted.estimatedOutputAmount, uint256(params.amountSpecified), "requested net output met");
        assertGe(quoted.estimatedGrossOutputAmount, quoted.estimatedOutputAmount, "gross output covers net output");
    }

    /// @notice `quote` (view, memory refresh) and `prepareSwapFee` (storage refresh) must select the same fee
    ///         ON THE REFRESH BOUNDARY — when elapsed >= VOL_FILTER_PERIOD_SEC
    ///         and a non-zero deviation forces the decay mulDiv to run. `testQuoteReturnsPreparedSwapFee`
    ///         seeds elapsed=100 (>= VOL_DECAY_PERIOD_SEC=60), so its refresh takes the reset-to-zero
    ///         sub-branch and would NOT catch divergence in the decay-mulDiv ternary — the exact
    ///         drift hazard this test locks down.
    /// @dev `quote` is a view, so calling it first leaves storage untouched; `prepareSwapFee` then reads the
    ///      same pre-refresh state. `volLastMoveTs = block.timestamp - 50` lands elapsed in [10, 60): the
    ///      refresh fires (>= VOL_FILTER_PERIOD_SEC) AND the decay mulDiv runs (< VOL_DECAY_PERIOD_SEC, not
    ///      the reset-to-zero branch) — the highest-value coverage for the quote/prepare mirror invariant.
    ///      The catching power comes from `volDeviationAccumulator = 1000`: refresh decays it to 500, a skipped
    ///      refresh leaves 1000, so `volatilityPartBps` (and therefore `feeBps`) diverges between the two paths.
    ///      `volCarryAccumulator` is not read by fee selection, so its seeded value is irrelevant here.
    function testQuoteMatchesPrepareSwapFeeOnRefreshBoundary() external {
        vm.warp(1_000);

        // Stale anchor + aged volLastMoveTs (elapsed=50 in [VOL_FILTER_PERIOD_SEC=10, VOL_DECAY_PERIOD_SEC=60))
        // forces BOTH the refresh and the decay mulDiv. Non-zero deviation makes the decay output non-trivial.
        minRouter.seedDynamicFeeState(
            POOL_ID,
            IDynamicFeeFacet.DynamicFeeState({
                weightedVolume0: 0,
                weightedPriceVolume0: 0,
                ewVWAPX18: 0,
                volAnchorSqrtPriceX96: SQRT_PRICE_UP, // stale, != params.preSqrtPriceX96 (SQRT_PRICE_1_1)
                volLastMoveTs: uint40(block.timestamp - 50), // elapsed=50 -> refresh + decay branch
                volDeviationAccumulator: 1000, // refresh decays to 500; drift surfaces in volatilityPartBps
                volCarryAccumulator: 0, // not read by fee selection; irrelevant to the assertion
                shortImpactPpm: 0,
                shortLastTs: 0,
                volLastRefreshTs: 0
            })
        );

        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareParams(TRADER_A);

        // `quote` is a view: it runs the memory refresh but does not persist, so `prepareSwapFee` next reads
        // the identical pre-refresh state. If the two refresh implementations agree, the quotes must match.
        IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);
        uint256 preparedFeeBps = minRouter.prepareSwapFee(params);

        _assertQuotePrepareConvergence(quoted, preparedFeeBps, " on refresh boundary");
    }

    /// @notice Fee selection ignores protocol-fee leg and valid price-limit choices that both fully fill.
    function testQuoteFeeSelectionIgnoresFeeLegAndSufficientPriceLimit() external {
        IDynamicFeeFacet.PrepareSwapFeeParams memory first = _prepareParams(TRADER_A);
        first.sqrtPriceLimitX96 = SQRT_PRICE_1_1 - SQRT_PRICE_1_1 / 100;

        IDynamicFeeFacet.PrepareSwapFeeParams memory second = first;
        second.protocolFeeOnInput = false;
        second.sqrtPriceLimitX96 = TickMath.MIN_SQRT_PRICE + 1;

        IDynamicFeeFacet.PreparedSwapFee memory firstQuote = minRouter.quote(first);
        IDynamicFeeFacet.PreparedSwapFee memory secondQuote = minRouter.quote(second);

        assertEq(firstQuote.feeBps, secondQuote.feeBps, "fee independent of fee leg and sufficient limit");
        assertEq(firstQuote.pifPpm, secondQuote.pifPpm, "pif uses the same original request curve");
    }

    /// @notice Every ordinary path is independent of the raw limit while capacity remains sufficient.
    function testQuoteSufficientPriceLimitsKeepCoreAndFinalAmountsIdentical() external {
        for (uint256 directionIndex; directionIndex < 2; ++directionIndex) {
            for (uint256 requestKindIndex; requestKindIndex < 2; ++requestKindIndex) {
                for (uint256 feeLegIndex; feeLegIndex < 2; ++feeLegIndex) {
                    _assertSufficientPriceLimitsAreEquivalent(
                        directionIndex == 0, requestKindIndex == 0, feeLegIndex == 0
                    );
                }
            }
        }
    }

    /// @notice Zero-amount quote keeps compatibility even when its raw price limit is zero.
    function testQuoteZeroAmountAllowsZeroRawPriceLimit() external {
        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareParams(TRADER_A);
        params.amountSpecified = 0;
        params.sqrtPriceLimitX96 = 0;

        IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);

        assertEq(quoted.feeBps, 100, "base fee");
        assertEq(quoted.estimatedInputAmount, 0, "zero user input");
        assertEq(quoted.estimatedOutputAmount, 0, "zero user output");
        assertEq(quoted.estimatedGrossOutputAmount, 0, "zero core output");
    }

    /// @notice The quote return remains exactly 11 static words in the frozen field order.
    function testQuoteRawReturndataRemainsElevenWordsInFrozenOrder() external {
        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareParams(TRADER_A);
        IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);
        bytes memory raw = minRouter.rawQuote(params);

        assertEq(raw.length, 352, "11 words");
        assertEq(_word(raw, 0), quoted.feeBps, "word 1 feeBps");
        assertEq(_word(raw, 1), quoted.pifPpm, "word 2 pifPpm");
        assertEq(_word(raw, 2), quoted.adverseImpactPartBps, "word 3 adverse part");
        assertEq(_word(raw, 3), quoted.volatilityPartBps, "word 4 volatility part");
        assertEq(_word(raw, 4), quoted.shortImpactPartBps, "word 5 short part");
        assertEq(_word(raw, 5), quoted.estimatedInputAmount, "word 6 final user input");
        assertEq(_word(raw, 6), quoted.estimatedOutputAmount, "word 7 final user output");
        assertEq(_word(raw, 7), quoted.estimatedGrossOutputAmount, "word 8 core gross output");
        assertEq(_word(raw, 8), quoted.spotBeforeX18, "word 9 spot before");
        assertEq(_word(raw, 9), quoted.spotAfterX18, "word 10 spot after");
        assertEq(_word(raw, 10), quoted.isAdverse ? 1 : 0, "word 11 adverse flag");
    }

    // -----------------------------------------------------------------
    // updateAfterSwap writes realized state
    // -----------------------------------------------------------------

    /// @notice `updateAfterSwap` must persist realized swap state for the trading pool: weighted volume /
    ///         EWVWAP, volatility accumulator, short impact, and the per-trader batch PIF. Other traders
    ///         must remain untouched.
    function testUpdateAfterSwapWritesRealizedState() external {
        // Seed the volatility anchor so the post-swap deviation can accrue (otherwise the first swap just
        // sets volAnchor = postSqrtPriceX96 and accumulates nothing).
        IDynamicFeeFacet.DynamicFeeState memory initialState;
        initialState.volAnchorSqrtPriceX96 = SQRT_PRICE_1_1;
        minRouter.seedDynamicFeeState(POOL_ID, initialState);

        minRouter.updateAfterSwap(
            IDynamicFeeFacet.UpdateAfterSwapParams({
                poolId: POOL_ID,
                delta: toBalanceDelta(int128(-10 ether), int128(9 ether)),
                trader: TRADER_A,
                preSqrtPriceX96: SQRT_PRICE_1_1,
                postSqrtPriceX96: SQRT_PRICE_UP
            })
        );

        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        IDynamicFeeFacet.AddressBatchState memory batch = minRouter.readAddressBatchState(TRADER_A, POOL_ID);
        IDynamicFeeFacet.AddressBatchState memory otherBatch = minRouter.readAddressBatchState(TRADER_B, POOL_ID);

        assertGt(state.weightedVolume0, 0, "ewvwap volume");
        assertGt(state.ewVWAPX18, 0, "ewvwap");
        assertGt(state.shortImpactPpm, 0, "short impact");
        assertGt(state.volDeviationAccumulator, 0, "volatility accumulator");
        assertGt(batch.batchAccumPpm, 0, "trader batch pif");
        assertEq(otherBatch.batchAccumPpm, 0, "other trader untouched");
    }

    /// @notice `updateAfterSwap` early-returns on `preSqrtPriceX96 == 0` (`DynamicFeeFacet :100`), so every
    ///         realized field stays at its zero default. Regression guard against silent state writes when
    ///         the pre-swap price snapshot is missing.
    function testUpdateAfterSwapZeroPreSqrtPriceWritesNoState() external {
        minRouter.updateAfterSwap(
            IDynamicFeeFacet.UpdateAfterSwapParams({
                poolId: POOL_ID,
                delta: toBalanceDelta(int128(-10 ether), int128(9 ether)),
                trader: TRADER_A,
                preSqrtPriceX96: 0,
                postSqrtPriceX96: SQRT_PRICE_UP
            })
        );

        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        IDynamicFeeFacet.AddressBatchState memory batch = minRouter.readAddressBatchState(TRADER_A, POOL_ID);

        assertEq(state.weightedVolume0, 0, "volume stays zero");
        assertEq(state.weightedPriceVolume0, 0, "price volume stays zero");
        assertEq(state.ewVWAPX18, 0, "ewvwap stays zero");
        assertEq(state.volAnchorSqrtPriceX96, 0, "anchor stays zero");
        assertEq(state.volDeviationAccumulator, 0, "deviation stays zero");
        assertEq(state.shortImpactPpm, 0, "short impact stays zero");
        assertEq(state.shortLastTs, 0, "short last ts stays zero");
        assertEq(batch.batchAccumPpm, 0, "batch accum stays zero");
        assertEq(batch.batchStartTs, 0, "batch start ts stays zero");
    }

    /// @notice Zero-price-volume dust swaps on low-price pools must not dilute `weightedVolume0` or
    ///         collapse `ewVWAPX18` toward zero.
    function test_UpdateAfterSwapDustZeroPriceVolumeDoesNotCollapseEwVwap() external {
        // P = 1e-6 (spotX18 = 1e12): sqrt(1e-6) * 2^96 rounded up by 1 so floor spotX18 is exactly 1e12.
        uint160 lowSqrtPriceX96 = 79228162514264337593543951;
        assertEq(FeeMath.spotX18FromSqrtPrice(lowSqrtPriceX96), 1e12, "exact spotX18");

        minRouter.seedDynamicFeeState(
            POOL_ID,
            IDynamicFeeFacet.DynamicFeeState({
                weightedVolume0: 1000 ether,
                weightedPriceVolume0: 1000e12,
                ewVWAPX18: 1e12,
                volAnchorSqrtPriceX96: lowSqrtPriceX96,
                volLastMoveTs: uint40(block.timestamp),
                volDeviationAccumulator: 0,
                volCarryAccumulator: 0,
                shortImpactPpm: 0,
                shortLastTs: 0,
                volLastRefreshTs: 0
            })
        );

        // amount0 = -500_000 at spotX18 = 1e12 gives priceVolume = floor(500_000 * 1e12 / 1e18) == 0.
        IDynamicFeeFacet.UpdateAfterSwapParams memory dustParams = IDynamicFeeFacet.UpdateAfterSwapParams({
            poolId: POOL_ID,
            delta: toBalanceDelta(int128(-500_000), int128(0)),
            trader: TRADER_A,
            preSqrtPriceX96: lowSqrtPriceX96 / 2,
            postSqrtPriceX96: lowSqrtPriceX96
        });

        assertGt(FeeMath.priceMovePpmCapped(dustParams.preSqrtPriceX96, lowSqrtPriceX96), 0);
        for (uint256 i = 0; i < 48; ++i) {
            minRouter.updateAfterSwap(dustParams);
        }

        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        assertGt(state.shortImpactPpm, 0, "dust still records impact");
        assertEq(state.weightedPriceVolume0, 1000e12);
        assertEq(state.ewVWAPX18, 1e12, "ewVWAPX18 preserved across zero-price-volume dust swaps");
        assertEq(state.weightedVolume0, 1000 ether, "weightedVolume0 preserved across zero-price-volume dust swaps");
    }

    /// @notice Zero PIF and zero price-volume independently skip seeding and history updates.
    function test_EwVwapSkipGuardsBeforeSeedingAndFusion() external {
        IDynamicFeeFacet.UpdateAfterSwapParams memory params;
        params.poolId = POOL_ID;
        params.trader = TRADER_A;
        params.delta = toBalanceDelta(-1 ether, 0);
        params.preSqrtPriceX96 = SQRT_PRICE_1_1;
        params.postSqrtPriceX96 = SQRT_PRICE_1_1 + 1;
        assertEq(FeeMath.priceMovePpmCapped(params.preSqrtPriceX96, params.postSqrtPriceX96), 0);
        minRouter.updateAfterSwap(params);
        _assertEwVwap(0, 0, 0);
        params.preSqrtPriceX96 = SQRT_PRICE_1_1 / 4;
        params.postSqrtPriceX96 = SQRT_PRICE_1_1 / 2;
        params.delta = toBalanceDelta(-3, 0);
        minRouter.updateAfterSwap(params);
        _assertEwVwap(0, 0, 0);
        // A single extra token0 unit crosses the price-volume floor. Seed at full weight.
        params.delta = toBalanceDelta(-4, 0);
        minRouter.updateAfterSwap(params);
        _assertEwVwap(4, 1, 0.25 ether);
        params.preSqrtPriceX96 = params.postSqrtPriceX96;
        params.delta = toBalanceDelta(-1 ether, 0);
        minRouter.updateAfterSwap(params);
        _assertEwVwap(4, 1, 0.25 ether);
    }

    /// @notice New samples keep half weight while history decay grows linearly up to 1% price impact.
    function test_EwVwapHistoryDecayAcrossPifThreshold() external {
        _assertHistoryDecay(1_000_000_500, 1, 999_950);
        _assertHistoryDecay(1_002_496_883, 5_000, 750_000);
        _assertHistoryDecay(1_004_987_065, 9_999, 500_050);
        _assertHistoryDecay(1_004_987_563, 10_000, 500_000);
        _assertHistoryDecay(1_004_988_060, 10_001, 500_000);
    }

    /// @notice Initializing an anchor inside the filter period leaves both clocks unset.
    function test_InitialAnchorDoesNotRecordRefresh() external {
        vm.warp(9);
        minRouter.prepareSwapFee(_prepareParams(TRADER_A));
        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        assertEq(state.volAnchorSqrtPriceX96, SQRT_PRICE_1_1);
        assertEq(state.volLastRefreshTs, 0);
        assertEq(state.volLastMoveTs, 0);
    }

    /// @notice The first prepare at the filter boundary initializes the anchor and records a refresh.
    function test_InitialAnchorRecordsRefreshAtFilterBoundary() external {
        vm.warp(10);
        minRouter.prepareSwapFee(_prepareParams(TRADER_A));
        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        assertEq(state.volAnchorSqrtPriceX96, SQRT_PRICE_1_1);
        assertEq(state.volLastRefreshTs, 10);
        assertEq(state.volLastMoveTs, 0);
    }

    /// @notice A refresh at 59 seconds cannot delay expiry or force another reset inside the next window.
    function test_VolatilityExpiryOverridesRecentRefreshAndMatchesQuote() external {
        IDynamicFeeFacet.DynamicFeeState memory state;
        state.volLastMoveTs = 100;
        state.volAnchorSqrtPriceX96 = SQRT_PRICE_UP;
        state.volDeviationAccumulator = 1_500_000;
        minRouter.seedDynamicFeeState(POOL_ID, state);
        IDynamicFeeFacet.PrepareSwapFeeParams memory params = _prepareParams(TRADER_A);
        for (uint40 ts = 159; ts <= 169; ++ts) {
            vm.warp(ts);
            IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(params);
            assertEq(quoted.volatilityPartBps, ts == 159 ? 35 : 0);
            assertEq(minRouter.prepareSwapFee(params), quoted.feeBps);
            state = minRouter.readDynamicFeeState(POOL_ID);
            assertEq(state.volLastMoveTs, 100);
            assertEq(state.volLastRefreshTs, ts == 159 ? 159 : 160);
            assertEq(state.volAnchorSqrtPriceX96, SQRT_PRICE_1_1);
            assertEq(state.volDeviationAccumulator, ts == 159 ? 750_000 : 0);
            assertEq(state.volCarryAccumulator, state.volDeviationAccumulator);
        }
    }

    /// @notice Repeated zero-move swaps at the filter-period boundary in the same timestamp must decay the
    ///         volatility deviation accumulator at most once rather than halving it on every swap.
    function test_VolatilityRefreshRepeatedZeroMoveSwapsAtFilterBoundaryDoNotWipeAccumulator() external {
        minRouter.seedDynamicFeeState(
            POOL_ID,
            IDynamicFeeFacet.DynamicFeeState({
                weightedVolume0: 0,
                weightedPriceVolume0: 0,
                ewVWAPX18: 0,
                volAnchorSqrtPriceX96: SQRT_PRICE_1_1,
                volLastMoveTs: 100,
                volDeviationAccumulator: 1_500_000,
                volCarryAccumulator: 0,
                shortImpactPpm: 0,
                shortLastTs: 0,
                volLastRefreshTs: 0
            })
        );

        // Exactly VOL_FILTER_PERIOD_SEC (10s) after volLastMoveTs.
        vm.warp(110);

        IDynamicFeeFacet.PrepareSwapFeeParams memory prepareParams = _prepareParams(TRADER_A);
        IDynamicFeeFacet.UpdateAfterSwapParams memory afterParams = IDynamicFeeFacet.UpdateAfterSwapParams({
            poolId: POOL_ID,
            delta: toBalanceDelta(int128(-2), int128(0)),
            trader: TRADER_A,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            postSqrtPriceX96: SQRT_PRICE_1_1
        });

        for (uint256 i = 0; i < 20; ++i) {
            IDynamicFeeFacet.PreparedSwapFee memory quoted = minRouter.quote(prepareParams);
            assertEq(quoted.volatilityPartBps, 35);
            assertEq(minRouter.prepareSwapFee(prepareParams), quoted.feeBps);
            minRouter.updateAfterSwap(afterParams);
        }

        assertEq(minRouter.readDynamicFeeState(POOL_ID).volLastRefreshTs, 110);
        assertEq(minRouter.readDynamicFeeState(POOL_ID).volLastMoveTs, 100);
        assertEq(
            minRouter.readDynamicFeeState(POOL_ID).volDeviationAccumulator,
            750_000,
            "volatility accumulator decayed once at filter boundary"
        );
    }

    // -----------------------------------------------------------------
    // Address-batch accumulation window
    // -----------------------------------------------------------------

    /// @notice Within `ADDRESS_BATCH_WINDOW_SEC` (3s) consecutive `updateAfterSwap` calls from the same
    ///         trader must accumulate the per-trader `batchAccumPpm` instead of resetting it.
    function testBatchAccumulationIncreasesFeeWithinWindow() external {
        IDynamicFeeFacet.UpdateAfterSwapParams memory params = IDynamicFeeFacet.UpdateAfterSwapParams({
            poolId: POOL_ID,
            delta: toBalanceDelta(int128(-10 ether), int128(9 ether)),
            trader: TRADER_A,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            postSqrtPriceX96: SQRT_PRICE_UP
        });

        minRouter.updateAfterSwap(params);
        uint192 firstBatchPpm = minRouter.readAddressBatchState(TRADER_A, POOL_ID).batchAccumPpm;
        assertGt(firstBatchPpm, 0, "first batch accum seeded");

        // Warp within ADDRESS_BATCH_WINDOW_SEC (3s) — second swap must add to the existing batch.
        vm.warp(block.timestamp + 1);
        minRouter.updateAfterSwap(params);
        uint192 secondBatchPpm = minRouter.readAddressBatchState(TRADER_A, POOL_ID).batchAccumPpm;
        assertGt(secondBatchPpm, firstBatchPpm, "batch accumulates within window");
    }

    // -----------------------------------------------------------------
    // Same-block short-impact preservation
    // -----------------------------------------------------------------

    /// @notice Two swaps in the same block (`block.timestamp == shortLastTs`) must NOT decay the existing
    ///         short impact: `decayLinearPpm` short-circuits to the unchanged accumulator, so the second
    ///         swap adds its full PIF on top. Warping past the same block re-enables decay.
    function testSameBlockSwapPreservesFullShortImpact() external {
        vm.warp(1000);

        IDynamicFeeFacet.UpdateAfterSwapParams memory params = IDynamicFeeFacet.UpdateAfterSwapParams({
            poolId: POOL_ID,
            delta: toBalanceDelta(int128(-10 ether), int128(9 ether)),
            trader: TRADER_A,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            postSqrtPriceX96: SQRT_PRICE_UP
        });

        minRouter.updateAfterSwap(params);
        uint24 firstShort = minRouter.readDynamicFeeState(POOL_ID).shortImpactPpm;
        assertGt(firstShort, 0, "first short impact seeded");

        // Same block (no warp): decay must not fire, so the second swap adds the full PIF again.
        minRouter.updateAfterSwap(params);
        uint24 sameBlockShort = minRouter.readDynamicFeeState(POOL_ID).shortImpactPpm;
        assertEq(sameBlockShort, firstShort * 2, "same-block short impact not decayed");

        // Warp 1s: decay fires between swaps, so the third swap adds less than a full PIF.
        vm.warp(block.timestamp + 1);
        minRouter.updateAfterSwap(params);
        uint24 decayedShort = minRouter.readDynamicFeeState(POOL_ID).shortImpactPpm;
        assertLt(decayedShort, sameBlockShort + firstShort, "post-warp short impact decayed before adding");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _assertEwVwap(uint256 volume, uint256 priceVolume, uint256 price) internal view {
        IDynamicFeeFacet.DynamicFeeState memory state = minRouter.readDynamicFeeState(POOL_ID);
        assertEq(state.weightedVolume0, volume);
        assertEq(state.weightedPriceVolume0, priceVolume);
        assertEq(state.ewVWAPX18, price);
    }

    function _assertHistoryDecay(uint160 sqrtRatioX9, uint256 pif, uint256 retainPpm) internal {
        IDynamicFeeFacet.DynamicFeeState memory state;
        state.weightedVolume0 = 1_000_001;
        state.weightedPriceVolume0 = 2_000_001;
        state.ewVWAPX18 = state.weightedPriceVolume0 * 1e18 / state.weightedVolume0;
        minRouter.seedDynamicFeeState(POOL_ID, state);
        uint160 post = SQRT_PRICE_1_1 * sqrtRatioX9 / 1e9;
        assertEq(FeeMath.priceMovePpmCapped(SQRT_PRICE_1_1, post), pif);
        minRouter.updateAfterSwap(
            IDynamicFeeFacet.UpdateAfterSwapParams({
                poolId: POOL_ID,
                delta: toBalanceDelta(1_000_001, -1 ether),
                trader: TRADER_A,
                preSqrtPriceX96: SQRT_PRICE_1_1,
                postSqrtPriceX96: post
            })
        );
        uint256 sample = 1_000_001 * FeeMath.spotX18FromSqrtPrice(post) / 1e18;
        uint256 volume = retainPpm + 500_000;
        uint256 priceVolume = 2 * retainPpm + sample / 2;
        _assertEwVwap(volume, priceVolume, priceVolume * 1e18 / volume);
    }

    function _assertSufficientPriceLimitsAreEquivalent(bool zeroForOne, bool exactInput, bool protocolFeeOnInput)
        internal
    {
        int256 amountSpecified = exactInput ? -int256(1 ether) : int256(1 ether);
        uint160 closerLimit = zeroForOne ? SQRT_PRICE_1_1 - SQRT_PRICE_1_1 / 100 : SQRT_PRICE_1_1 + SQRT_PRICE_1_1 / 100;
        uint160 fullRangeLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        IDynamicFeeFacet.PrepareSwapFeeParams memory closerLimitParams =
            _prepareScenario(zeroForOne, amountSpecified, protocolFeeOnInput, closerLimit);
        IDynamicFeeFacet.PrepareSwapFeeParams memory fullRangeLimitParams =
            _prepareScenario(zeroForOne, amountSpecified, protocolFeeOnInput, fullRangeLimit);
        IDynamicFeeFacet.PreparedSwapFee memory closerLimitQuote = minRouter.quote(closerLimitParams);
        IDynamicFeeFacet.PreparedSwapFee memory fullRangeLimitQuote = minRouter.quote(fullRangeLimitParams);

        OrdinarySwapMath.CurveResult memory closerLimitCurve =
            _calculateFinalCurve(closerLimitParams, closerLimitQuote.feeBps);
        OrdinarySwapMath.CurveResult memory fullRangeLimitCurve =
            _calculateFinalCurve(fullRangeLimitParams, fullRangeLimitQuote.feeBps);

        assertEq(closerLimitQuote.feeBps, fullRangeLimitQuote.feeBps, "same selected fee");
        assertEq(closerLimitCurve.coreInput, fullRangeLimitCurve.coreInput, "same core input");
        assertEq(closerLimitCurve.coreGrossOutput, fullRangeLimitCurve.coreGrossOutput, "same core gross output");
        assertEq(
            closerLimitQuote.estimatedInputAmount, fullRangeLimitQuote.estimatedInputAmount, "same final user input"
        );
        assertEq(
            closerLimitQuote.estimatedOutputAmount, fullRangeLimitQuote.estimatedOutputAmount, "same final user output"
        );

        uint160 insufficientLimit = zeroForOne ? SQRT_PRICE_1_1 - 1 : SQRT_PRICE_1_1 + 1;
        IDynamicFeeFacet.PrepareSwapFeeParams memory insufficientLimitParams =
            _prepareScenario(zeroForOne, amountSpecified, protocolFeeOnInput, insufficientLimit);
        vm.expectRevert(OrdinarySwapMath.FinalTargetNotExecutable.selector);
        minRouter.quote(insufficientLimitParams);
    }

    function _prepareScenario(
        bool zeroForOne,
        int256 amountSpecified,
        bool protocolFeeOnInput,
        uint160 sqrtPriceLimitX96
    ) internal pure returns (IDynamicFeeFacet.PrepareSwapFeeParams memory params) {
        params = _prepareParams(TRADER_A);
        params.zeroForOne = zeroForOne;
        params.amountSpecified = amountSpecified;
        params.protocolFeeOnInput = protocolFeeOnInput;
        params.sqrtPriceLimitX96 = sqrtPriceLimitX96;
    }

    function _calculateFinalCurve(IDynamicFeeFacet.PrepareSwapFeeParams memory params, uint256 feeBps)
        internal
        pure
        returns (OrdinarySwapMath.CurveResult memory)
    {
        OrdinarySwapMath.PriceStop memory priceStop = OrdinarySwapMath.resolvePriceStop(
            params.liquidity, params.preSqrtPriceX96, params.zeroForOne, params.sqrtPriceLimitX96
        );
        OrdinarySwapMath.SettlementPlan memory settlementPlan = OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, params.protocolFeeOnInput, OrdinarySwapMath.deriveFeeSplit(feeBps)
        );
        return OrdinarySwapMath.calculateFinalQuoteCurve(
            params.liquidity,
            params.preSqrtPriceX96,
            params.zeroForOne,
            params.amountSpecified,
            params.protocolFeeOnInput,
            settlementPlan,
            priceStop
        );
    }

    function _prepareParams(address trader)
        internal
        pure
        returns (IDynamicFeeFacet.PrepareSwapFeeParams memory params)
    {
        params = IDynamicFeeFacet.PrepareSwapFeeParams({
            poolId: POOL_ID,
            zeroForOne: true,
            amountSpecified: -1 ether,
            trader: trader,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            liquidity: 1_000_000 ether,
            protocolFeeOnInput: true,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });
    }

    function _launchFeeConfig() internal pure returns (IDynamicFeeFacet.LaunchFeeConfig memory config) {
        config = IDynamicFeeFacet.LaunchFeeConfig({startFeeBps: 5000, minFeeBps: 100, decayDurationSeconds: 900});
    }

    /// @dev Refresh-active seed mirroring `testPrepareSwapFeeDoesNotWriteRealizedState`. Stale anchor
    ///      (`SQRT_PRICE_UP` != `SQRT_PRICE_1_1`) + `volLastMoveTs` aged past `VOL_FILTER_PERIOD_SEC` (10s)
    ///      force `_refreshVolatilityAnchorAndCarry` to fire on both `quote` (memory) and `prepareSwapFee`
    ///      (storage) paths. Non-zero EWVWAP / short-impact / batch accumulator make every fee component
    ///      non-trivial so a refresh divergence surfaces in the asserted fee word. Launch fee
    ///      config is seeded into shared storage because the facet self-reads it (not params).
    function _seedRefreshActiveState() internal {
        minRouter.seedDynamicFeeState(
            POOL_ID,
            IDynamicFeeFacet.DynamicFeeState({
                weightedVolume0: 1e18,
                weightedPriceVolume0: 1e18,
                ewVWAPX18: 1e18,
                volAnchorSqrtPriceX96: SQRT_PRICE_UP, // stale, != params.preSqrtPriceX96
                volLastMoveTs: uint40(block.timestamp - 100), // elapsed=100 >= 10 → refresh fires
                volDeviationAccumulator: 1000,
                volCarryAccumulator: 1000,
                shortImpactPpm: 5000,
                shortLastTs: uint40(block.timestamp - 100),
                volLastRefreshTs: 0
            })
        );
        minRouter.seedAddressBatchState(
            TRADER_A,
            POOL_ID,
            IDynamicFeeFacet.AddressBatchState({batchAccumPpm: 1000, batchStartTs: uint64(block.timestamp)})
        );
        // Default launchTimestamp remains 0 (pre-launch → minFeeBps floor only).
        minRouter.seedDefaultLaunchFeeConfig(_launchFeeConfig());
    }

    /// @dev Exact-output variant of `_prepareParams`: `amountSpecified > 0` requests a fixed user output, and
    ///      `protocolFeeOnInput = false` makes shared settlement math gross up the core output target.
    function _prepareExactOutputParams(address trader)
        internal
        pure
        returns (IDynamicFeeFacet.PrepareSwapFeeParams memory params)
    {
        params = IDynamicFeeFacet.PrepareSwapFeeParams({
            poolId: POOL_ID,
            zeroForOne: true,
            amountSpecified: 1 ether,
            trader: trader,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            liquidity: 1_000_000 ether,
            protocolFeeOnInput: false,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });
    }

    /// @dev Asserts fee equality between the view `quote` and one-word hot-path `prepareSwapFee`.
    ///      `suffix` tags every assertion message so the caller's scenario is identifiable on failure.
    ///      Both paths use the same refreshed state and original request curve, so they select the same fee word.
    function _assertQuotePrepareConvergence(
        IDynamicFeeFacet.PreparedSwapFee memory quoted,
        uint256 preparedFeeBps,
        string memory suffix
    ) internal pure {
        assertEq(quoted.feeBps, preparedFeeBps, string.concat("quote==prepare feeBps", suffix));
    }

    function _word(bytes memory data, uint256 index) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 0x20), mul(index, 0x20)))
        }
    }
}
