// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {DynamicFeeFacet} from "../../src/swap/DynamicFeeFacet.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {DynamicFeeFacetMinRouter} from "../mocks/swap/DynamicFeeFacetMinRouter.sol";

/// @title DynamicFeeStaticModeTest
/// @notice Locks the static base-fee mode for pools flagged `poolDynamicFeeDisabled == true`:
///         `prepareSwapFee` / `quote` return `max(launchFeeBps(t), FEE_BASE_BPS)` while every dynamic
///         component stays zero, and `updateAfterSwap` writes nothing, so dynamic state never moves.
/// @dev Mirrors the `DynamicFeeFacetMinRouter` harness pattern of `DynamicFeeFacet.t.sol`. The dynamic-path
///      behavior (anchor refresh, realized-state writes, quote/prepare convergence) stays covered there;
///      this file asserts only that the static gate short-circuits before any of those effects.
contract DynamicFeeStaticModeTest is Test {
    PoolId internal constant POOL_ID = PoolId.wrap(bytes32(uint256(0x7777)));
    address internal constant TRADER = address(0xCAFE);

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 internal constant SQRT_PRICE_UP = 80024378775772204256025656563;

    DynamicFeeFacetMinRouter internal minRouter;

    function setUp() external {
        minRouter = new DynamicFeeFacetMinRouter(new DynamicFeeFacet(IPoolManager(makeAddr("manager"))));
        vm.warp(1_000);
        // startFeeBps=900, minFeeBps=100, decay=3600s: at t0 the launch fee equals startFeeBps exactly
        // (normalizedLaunchDecayWad(0, D) == 1e18), so the fee asserts below can be exact.
        minRouter.seedDefaultLaunchFeeConfig(
            IDynamicFeeFacet.LaunchFeeConfig({startFeeBps: 900, minFeeBps: 100, decayDurationSeconds: 3600})
        );
        minRouter.seedPoolLaunchTimestamp(POOL_ID, uint40(block.timestamp));
        minRouter.seedPoolDynamicFeeDisabled(POOL_ID, true);
    }

    /// @notice t0 (inside the launch window): fee == startFeeBps (normalized decay(0) == 1e18 → launch
    ///         fee == start), and no adverse-curve component lifts it for a large exact-input request.
    function testPrepareSwapFeeStaticPoolReturnsLaunchFloorAtLaunch() external {
        uint256 fee = minRouter.prepareSwapFee(_adverseParams(TRADER));
        assertEq(fee, 900, "launch window fee equals startFeeBps for static pool");
    }

    /// @notice Outside the decay window the fee is constantly FEE_BASE_BPS; seeded adverse state never lifts it.
    function testPrepareSwapFeeStaticPoolPostDecayReturnsBaseFee() external {
        vm.warp(block.timestamp + 3601);
        uint256 fee = minRouter.prepareSwapFee(_adverseParams(TRADER));
        assertEq(fee, 100, "post-decay static fee equals FEE_BASE_BPS");
    }

    /// @notice The static gate must fire BEFORE the anchor refresh: a seeded stale anchor keeps its original
    ///         value (the dynamic path would refresh it to `params.preSqrtPriceX96`).
    function testPrepareSwapFeeStaticPoolSkipsAllStateWrites() external {
        minRouter.seedDynamicFeeState(POOL_ID, _seededState());
        minRouter.seedAddressBatchState(
            TRADER,
            POOL_ID,
            IDynamicFeeFacet.AddressBatchState({batchAccumPpm: 1000, batchStartTs: uint64(block.timestamp)})
        );
        minRouter.prepareSwapFee(_adverseParams(TRADER));
        IDynamicFeeFacet.DynamicFeeState memory s = minRouter.readDynamicFeeState(POOL_ID);
        assertEq(s.volAnchorSqrtPriceX96, SQRT_PRICE_UP, "anchor must NOT refresh for static pool");
        assertEq(s.volLastRefreshTs, 800, "refresh timestamp preserved");
        assertEq(s.weightedVolume0, 1e18, "volume preserved");
        assertEq(s.shortImpactPpm, 5000, "short impact preserved");
        assertEq(minRouter.readAddressBatchState(TRADER, POOL_ID).batchAccumPpm, 1000, "batch preserved");
    }

    /// @notice Preview == execution: `quote.feeBps` equals `prepareSwapFee`, the three dynamic components
    ///         stay zero, and the amount geometry still runs on the static fee word.
    /// @dev Seeds realized state with a fresh volatility timestamp plus `volDeviationAccumulator = 1000`,
    ///      which makes the zero-component asserts gate-discriminating: an ungated dynamic path would
    ///      skip the anchor refresh (fresh ts is inside the 10s filter period, so the seeded accumulator
    ///      is not reset) and surface a non-zero volatility part (~1 bps). Zeros here therefore prove
    ///      the static gate fired instead of merely locking values.
    function testQuoteStaticPoolMatchesPrepare() external {
        minRouter.seedDynamicFeeState(POOL_ID, _freshQuoteSeedState());
        IDynamicFeeFacet.PreparedSwapFee memory q = minRouter.quote(_adverseParams(TRADER));
        assertEq(q.feeBps, minRouter.prepareSwapFee(_adverseParams(TRADER)), "quote/prepare converge");
        assertEq(q.adverseImpactPartBps, 0, "adverse part zero");
        assertEq(q.volatilityPartBps, 0, "vol part zero");
        assertEq(q.shortImpactPartBps, 0, "short part zero");
        assertGt(q.estimatedGrossOutputAmount, 0, "amount geometry still runs");
    }

    /// @notice `updateAfterSwap` writes nothing for a static pool: every seeded realized field and the
    ///         per-trader batch state are preserved bit-for-bit.
    function testUpdateAfterSwapStaticPoolWritesNothing() external {
        minRouter.seedDynamicFeeState(POOL_ID, _seededState());
        minRouter.seedAddressBatchState(
            TRADER,
            POOL_ID,
            IDynamicFeeFacet.AddressBatchState({batchAccumPpm: 1000, batchStartTs: uint64(block.timestamp)})
        );
        minRouter.updateAfterSwap(_afterSwapParams(TRADER, SQRT_PRICE_1_1, SQRT_PRICE_UP, toBalanceDelta(-1e18, 2e18)));
        IDynamicFeeFacet.DynamicFeeState memory s = minRouter.readDynamicFeeState(POOL_ID);
        assertEq(s.shortImpactPpm, 5000, "short preserved");
        assertEq(s.shortLastTs, block.timestamp - 100, "short ts preserved");
        assertEq(s.volLastRefreshTs, 800, "refresh timestamp preserved");
        assertEq(s.weightedVolume0, 1e18, "volume preserved");
        IDynamicFeeFacet.AddressBatchState memory b = minRouter.readAddressBatchState(TRADER, POOL_ID);
        assertEq(b.batchAccumPpm, 1000, "batch accum preserved");
        assertEq(b.batchStartTs, uint64(block.timestamp), "batch ts preserved");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev Same shape as `DynamicFeeFacet.t.sol::_prepareParams`: exact-input 1 ether, deep price limit,
    ///      non-zero liquidity, and a pre→post price move that would register as adverse on the dynamic path.
    function _adverseParams(address trader)
        internal
        pure
        returns (IDynamicFeeFacet.PrepareSwapFeeParams memory params)
    {
        params = IDynamicFeeFacet.PrepareSwapFeeParams({
            poolId: POOL_ID,
            zeroForOne: true,
            amountSpecified: -1e18,
            trader: trader,
            preSqrtPriceX96: SQRT_PRICE_1_1,
            liquidity: 1_000_000 ether,
            protocolFeeOnInput: true,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });
    }

    /// @dev Quote-specific seed: identical to `_seededState` except `volLastMoveTs` is fresh (inside the
    ///      10s volatility filter period), so an ungated quote path skips the anchor refresh and the
    ///      seeded `volDeviationAccumulator = 1000` survives into fee selection as a non-zero volatility
    ///      part. The shared `_seededState` timestamp is intentionally stale (past the 60s decay window)
    ///      for the state-preservation tests, but a stale seed would be refreshed to a zero accumulator
    ///      before selection and destroy the discrimination.
    function _freshQuoteSeedState() internal view returns (IDynamicFeeFacet.DynamicFeeState memory state) {
        state = _seededState();
        state.volLastMoveTs = uint40(block.timestamp);
    }

    /// @dev Non-zero realized state with a stale anchor (`SQRT_PRICE_UP` != `params.preSqrtPriceX96`) and
    ///      `volLastMoveTs` aged past `VOL_FILTER_PERIOD_SEC`, so the dynamic path would refresh the anchor
    ///      and the assertions prove the static gate skipped it.
    function _seededState() internal view returns (IDynamicFeeFacet.DynamicFeeState memory state) {
        state = IDynamicFeeFacet.DynamicFeeState({
            weightedVolume0: 1e18,
            weightedPriceVolume0: 1e18,
            ewVWAPX18: 1e18,
            volAnchorSqrtPriceX96: SQRT_PRICE_UP,
            volLastMoveTs: uint40(block.timestamp - 100),
            volDeviationAccumulator: 1000,
            volCarryAccumulator: 1000,
            shortImpactPpm: 5000,
            shortLastTs: uint40(block.timestamp - 100),
            volLastRefreshTs: 800
        });
    }

    /// @dev Builds the realized-swap update for a completed static-pool swap.
    function _afterSwapParams(address trader, uint160 preSqrtPriceX96, uint160 postSqrtPriceX96, BalanceDelta delta)
        internal
        pure
        returns (IDynamicFeeFacet.UpdateAfterSwapParams memory params)
    {
        params = IDynamicFeeFacet.UpdateAfterSwapParams({
            poolId: POOL_ID,
            delta: delta,
            trader: trader,
            preSqrtPriceX96: preSqrtPriceX96,
            postSqrtPriceX96: postSqrtPriceX96
        });
    }
}
