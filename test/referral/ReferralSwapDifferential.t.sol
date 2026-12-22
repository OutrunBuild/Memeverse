// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {DynamicFeeMath} from "../../src/swap/libraries/DynamicFeeMath.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {MemeversePoolKeyLib} from "../../src/swap/libraries/MemeversePoolKeyLib.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";

import {ReferralRegistryMock} from "../mocks/referral/ReferralRegistryMock.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";
import {ReferralSwapTestBase} from "./ReferralSwapTestBase.sol";

/// @title ReferralSwapDifferentialFixture
/// @notice Real v4 PoolManager, real hook, and a stub Registry for the two-run comparison this suite is built
///         on: the same swap request runs twice from the same pool state, once without and once with a
///         referral relationship, and the two runs are compared wei for wei.
/// @dev The pool is a full-range position of the hook, so its liquidity is the same before and after a swap.
///      The pool core runs one curve step per tick-bitmap word and rounds the price at the end of each, so
///      every wei-for-wei comparison here is asserted on single-step pool states and guarded by
///      `_assertSingleWordPath`. The stub Registry has no clock: a test states what the Registry answers for
///      a binding of a given age, and the warp only has to carry the swap past that age.
abstract contract ReferralSwapDifferentialFixture is ReferralSwapTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @dev Length of the discount window and of the rebate window of a binding, in seconds.
    uint256 internal constant DISCOUNT_WINDOW = 365 days;
    uint256 internal constant REBATE_WINDOW = 730 days;
    /// @dev Ticks between the start price and the internal price limit of the capacity tests.
    int24 internal constant CAPACITY_LIMIT_DISTANCE_TICKS = 800;

    bytes32 internal constant PROTOCOL_FEE_COLLECTED_TOPIC =
        keccak256("ProtocolFeeCollected(bytes32,address,address,uint256)");
    bytes32 internal constant REBATE_ACCRUED_TOPIC =
        keccak256("ReferralRebateAccrued(address,address,address,uint256)");
    bytes32 internal constant DISCOUNT_APPLIED_TOPIC =
        keccak256("RefereeDiscountApplied(address,address,address,uint256,uint8)");

    /// @notice What one swap did: the fund flow of every party, the pool state around it, and its events.
    struct Outcome {
        bool reverted;
        /// @notice Innermost revert data of the swap, and the v4 callback that raised it.
        bytes revertReason;
        bytes4 callbackSelector;
        bool exactIn;
        /// @notice `protocolFeeOnInput`: the protocol fee lands on the input leg when true.
        bool feeOnInput;
        bool zeroForOne;
        address trader;
        address feeCurrency;
        uint160 preSqrtPriceX96;
        uint160 postSqrtPriceX96;
        int24 preTick;
        int24 postTick;
        /// @notice Input tokens the trader paid, and output tokens it received.
        uint256 traderInputPaid;
        uint256 traderOutputReceived;
        /// @notice Input tokens the pool received, and output tokens it paid out before any fee take.
        uint256 coreInput;
        uint256 grossOutput;
        /// @notice Fee-currency changes of the treasury, of the rebate custody, and of the hook's own balance.
        uint256 treasuryInDelta;
        uint256 treasuryOutDelta;
        uint256 custodyInDelta;
        uint256 custodyOutDelta;
        uint256 hookInDelta;
        uint256 hookOutDelta;
        /// @notice Growth of the LP holder's claimable input-currency fee.
        uint256 lpClaimableInDelta;
        /// @notice `ProtocolFeeCollected.amount` and how many times it was logged.
        uint256 protocolFeeCollected;
        uint256 protocolFeeCollectedCount;
        /// @notice Registry events of the swap and how many times each was logged.
        uint256 rebateAccrued;
        uint256 rebateAccruedCount;
        uint256 discountApplied;
        uint256 discountAppliedCount;
        /// @notice Registry referred-swap call count after the swap.
        uint256 referredCalls;
    }

    /// @notice Token balances read before and after a swap; their differences make an `Outcome`.
    struct Balances {
        uint256 traderIn;
        uint256 traderOut;
        uint256 poolIn;
        uint256 poolOut;
        uint256 treasuryIn;
        uint256 treasuryOut;
        uint256 hookIn;
        uint256 hookOut;
        uint256 custodyIn;
        uint256 custodyOut;
        uint256 lpClaimableIn;
    }

    /// @notice One two-run comparison.
    struct Scenario {
        /// @dev Path index: 0 = exact-in / fee on input, 1 = exact-in / fee on output,
        ///      2 = exact-out / fee on input, 3 = exact-out / fee on output.
        uint8 path;
        bool zeroForOne;
        /// @notice The referred run is the trader's first swap and binds on its hint when true; otherwise the
        ///         trader is bound by an earlier swap.
        bool firstSwapVariant;
        uint256 amount;
        /// @notice Flat floor of the dynamic fee.
        uint256 flatFeeBps;
        /// @notice Seconds between the binding moment and the compared swap.
        uint256 elapsed;
        /// @notice Shares of P the Registry answers, in bps of the protocol share of the fee.
        uint256 rebateBps;
        uint256 discountBps;
        /// @notice Signed tick distance from the start price of an internal price limit; zero for none.
        int24 limitDistanceTicks;
        /// @notice Price of that limit; written by the comparison.
        uint160 limitX96;
        /// @notice Replace `amount` by the largest request that still fills up to the price limit without a
        ///         discount.
        bool atCapacityBoundary;
        /// @notice Fee rate both runs were quoted; written by the comparison.
        uint256 feeBps;
    }

    // -----------------------------------------------------------------
    // Fixture
    // -----------------------------------------------------------------

    /// @dev Start tick of the fixture pool.
    function _startTick() internal virtual returns (int24);

    /// @dev Desired token0 and token1 amounts of the liquidity added to the fixture pool.
    function _liquidityAmounts() internal virtual returns (uint256 amount0Desired, uint256 amount1Desired);

    function setUp() public virtual {
        manager = deployRealPoolManager();
        address tokenA = address(new MockERC20("TokenA", "TKA", 18));
        address tokenB = address(new MockERC20("TokenB", "TKB", 18));

        address hookProxy = deployHookAtFlagAddress(manager, address(this), treasury);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        registry = referralRegistryOf(hookProxy);
        registry.setHook(hookProxy);
        // The stub previews and logs what it will answer, as the production Registry does, so that the
        // read-only quote of a referred swap can arrive at what the swap settles.
        registry.setRegistrySurfacesMirrored(true);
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

        uint160 startPriceX96 = TickMath.getSqrtPriceAtTick(_startTick());
        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, startPriceX96, false);
        manager.initialize(key, startPriceX96);
        poolId = key.toId();
        (uint256 amount0Desired, uint256 amount1Desired) = _liquidityAmounts();
        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: key.currency0,
                currency1: key.currency1,
                amount0Desired: amount0Desired,
                amount1Desired: amount1Desired,
                to: address(this)
            })
        );
        vm.warp(block.timestamp + 900);
    }

    function _params(bool exactIn, bool zeroForOne, uint256 amount, uint160 limitX96)
        internal
        pure
        returns (SwapParams memory)
    {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: limitX96 == 0
                ? (zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1)
                : limitX96
        });
    }

    // -----------------------------------------------------------------
    // Swaps and measurements
    // -----------------------------------------------------------------

    /// @notice Entry used to run one swap inside a call the test can catch.
    function swapAndBubble(address trader, SwapParams calldata params, bytes calldata hookData) external {
        _swapAs(trader, params, hookData);
    }

    function _readBalances(address trader, MockERC20 tokenIn, MockERC20 tokenOut)
        internal
        view
        returns (Balances memory b)
    {
        b.traderIn = tokenIn.balanceOf(trader);
        b.traderOut = tokenOut.balanceOf(trader);
        b.poolIn = tokenIn.balanceOf(address(manager));
        b.poolOut = tokenOut.balanceOf(address(manager));
        b.treasuryIn = tokenIn.balanceOf(treasury);
        b.treasuryOut = tokenOut.balanceOf(treasury);
        b.hookIn = tokenIn.balanceOf(address(hook));
        b.hookOut = tokenOut.balanceOf(address(hook));
        b.custodyIn = hook.rebateCustodyOf(Currency.wrap(address(tokenIn)));
        b.custodyOut = hook.rebateCustodyOf(Currency.wrap(address(tokenOut)));
        (uint256 fee0, uint256 fee1) = lens.claimableFees(hook, key, address(this));
        b.lpClaimableIn = address(tokenIn) == address(token0) ? fee0 : fee1;
    }

    /// @notice Reads the hook's and the Registry's referral events out of the logs of one swap.
    function _readEvents(Vm.Log[] memory logs, address trader, Outcome memory o) private view {
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (log.topics.length == 0) {
                continue;
            }
            if (log.emitter == address(hook) && log.topics[0] == PROTOCOL_FEE_COLLECTED_TOPIC) {
                assertEq(log.topics.length, 4, "ProtocolFeeCollected indexes pool, currency, and treasury");
                assertEq(log.topics[1], bytes32(PoolId.unwrap(poolId)), "ProtocolFeeCollected names this pool");
                o.protocolFeeCollected = abi.decode(log.data, (uint256));
                o.protocolFeeCollectedCount++;
            } else if (log.emitter == address(registry) && log.topics[0] == REBATE_ACCRUED_TOPIC) {
                assertEq(log.topics.length, 4, "ReferralRebateAccrued indexes referee, referrer, and currency");
                assertEq(log.topics[1], bytes32(uint256(uint160(trader))), "rebate accrued to the trader");
                assertEq(log.topics[2], bytes32(uint256(uint160(REFERRER))), "rebate accrued for the referrer");
                o.rebateAccrued = abi.decode(log.data, (uint256));
                o.rebateAccruedCount++;
            } else if (log.emitter == address(registry) && log.topics[0] == DISCOUNT_APPLIED_TOPIC) {
                assertEq(log.topics.length, 4, "RefereeDiscountApplied indexes referee, referrer, and currency");
                assertEq(log.topics[1], bytes32(uint256(uint160(trader))), "discount applied to the trader");
                assertEq(log.topics[2], bytes32(uint256(uint160(REFERRER))), "discount applied for the referrer");
                (o.discountApplied,) = abi.decode(log.data, (uint256, uint8));
                o.discountAppliedCount++;
            }
        }
    }

    /// @notice Runs one swap and records what it did. A swap that reverts is recorded as reverted, with the
    ///         innermost hook revert, instead of failing the test.
    function _run(address trader, SwapParams memory params, bytes memory hookData) internal returns (Outcome memory o) {
        MockERC20 tokenIn = params.zeroForOne ? token0 : token1;
        MockERC20 tokenOut = params.zeroForOne ? token1 : token0;
        o.zeroForOne = params.zeroForOne;
        o.exactIn = params.amountSpecified < 0;
        o.trader = trader;
        o.feeOnInput = hook.supportedProtocolFeeCurrencies(address(tokenIn))
            || !hook.supportedProtocolFeeCurrencies(address(tokenOut));
        o.feeCurrency = address(o.feeOnInput ? tokenIn : tokenOut);

        Balances memory preBalances = _readBalances(trader, tokenIn, tokenOut);
        (o.preSqrtPriceX96, o.preTick,,) = manager.getSlot0(poolId);

        vm.recordLogs();
        try this.swapAndBubble(trader, params, hookData) {
            o.reverted = false;
        } catch (bytes memory wrapped) {
            o.reverted = true;
            (o.revertReason, o.callbackSelector) = _unwrapHookRevert(wrapped);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        o.referredCalls = registry.referredSwapCallCount();
        _readEvents(logs, trader, o);
        if (o.reverted) {
            return o;
        }

        Balances memory postBalances = _readBalances(trader, tokenIn, tokenOut);
        o.traderInputPaid = preBalances.traderIn - postBalances.traderIn;
        o.traderOutputReceived = postBalances.traderOut - preBalances.traderOut;
        o.coreInput = postBalances.poolIn - preBalances.poolIn;
        o.grossOutput = preBalances.poolOut - postBalances.poolOut;
        o.treasuryInDelta = postBalances.treasuryIn - preBalances.treasuryIn;
        o.treasuryOutDelta = postBalances.treasuryOut - preBalances.treasuryOut;
        o.custodyInDelta = postBalances.custodyIn - preBalances.custodyIn;
        o.custodyOutDelta = postBalances.custodyOut - preBalances.custodyOut;
        o.hookInDelta = postBalances.hookIn - preBalances.hookIn;
        o.hookOutDelta = postBalances.hookOut - preBalances.hookOut;
        o.lpClaimableInDelta = postBalances.lpClaimableIn - preBalances.lpClaimableIn;
        (o.postSqrtPriceX96, o.postTick,,) = manager.getSlot0(poolId);
    }

    /// @dev Fee-currency tokens the swap moved to the treasury, and into the rebate custody.
    function _treasuryFee(Outcome memory o) internal pure returns (uint256) {
        return o.feeOnInput ? o.treasuryInDelta : o.treasuryOutDelta;
    }

    function _custodyFee(Outcome memory o) internal pure returns (uint256) {
        return o.feeOnInput ? o.custodyInDelta : o.custodyOutDelta;
    }

    /// @dev LP fee as the hook books it: the input-currency tokens it kept, minus the rebate custody among them.
    function _lpFeeHeld(Outcome memory o) internal pure returns (uint256) {
        return o.hookInDelta - o.custodyInDelta;
    }

    /// @dev The read-only Lens quote's fee rate for a trader: the dynamic fee depends on the trader's own
    ///      swap history.
    function _feeBpsOf(address trader, SwapParams memory params) internal view returns (uint256) {
        return lens.quoteSwap(hook, key, params, trader).feeBps;
    }

    // -----------------------------------------------------------------
    // Curve replays and the single-step guard
    // -----------------------------------------------------------------

    /// @dev Core output the pool pays for `coreInput`, replayed with v4's own swap step toward the full-range
    ///      endpoint.
    function _curveOutputForExactIn(uint128 liquidity, uint160 preSqrtPriceX96, bool zeroForOne, uint256 coreInput)
        internal
        view
        returns (uint256 coreGrossOutput)
    {
        uint160 endpoint = TickMath.getSqrtPriceAtTick(
            zeroForOne ? MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK : MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK
        );
        (,, coreGrossOutput,) = SwapMath.computeSwapStep(preSqrtPriceX96, endpoint, liquidity, -int256(coreInput), 0);
    }

    /// @notice Loud guard in front of every wei-for-wei comparison. The pool core runs one curve step per
    ///         tick-bitmap word and rounds the price at the end of each, so a replay of one curve step equals
    ///         the core only while the price path stays inside one word, away from its edges. Fails with the
    ///         pre and post position when the measured swap does not.
    function _assertSingleWordPath(Outcome memory o, string memory what) internal view {
        _assertSingleWordPathTicks(o.preTick, o.postTick, what);
    }

    // -----------------------------------------------------------------
    // The two-run comparison
    // -----------------------------------------------------------------

    /// @notice Runs the two swaps of a scenario from one pool state and compares them.
    /// @dev `vm.snapshotState` / `vm.revertToState`: the no-referral run leaves no trace, so the referred run starts
    ///      from the very state the other one did.
    function _differential(Scenario memory s) internal {
        // Every comparison starts and ends at the state it was called from, so that a series of them
        // cannot drift the price toward a word edge.
        uint256 outerSnapshot = vm.snapshotState();
        (bool exactIn, bool feeOnInput) = _path(s.path);
        _configureFeeLegForDirection(feeOnInput, s.zeroForOne);
        _setFlatLaunchFee(s.flatFeeBps);
        registry.setSplitBps(0, 0);

        address trader;
        address plainTrader;
        bytes memory hookData = "";
        if (s.firstSwapVariant) {
            // One fresh account: without a hint its swap leaves it unbound, with the hint the same first
            // swap binds and takes the discount.
            trader = address(_newFundedAccount());
            plainTrader = trader;
            hookData = abi.encodePacked(REFERRER);
        } else {
            // This contract is bound by an earlier swap; the never-bound twin is the no-referral run.
            trader = address(this);
            plainTrader = address(_newFundedAccount());
            _swapAs(
                trader, _params(exactIn, s.zeroForOne, exactIn ? 1 ether : 0.5 ether, 0), abi.encodePacked(REFERRER)
            );
        }
        vm.warp(block.timestamp + s.elapsed);

        SwapParams memory params = _params(exactIn, s.zeroForOne, s.amount, 0);
        if (s.limitDistanceTicks != 0) {
            (, int24 startTick,,) = manager.getSlot0(poolId);
            int24 limitTick = startTick + s.limitDistanceTicks;
            params.sqrtPriceLimitX96 = TickMath.getSqrtPriceAtTick(limitTick);
            s.limitX96 = params.sqrtPriceLimitX96;
        }
        if (s.atCapacityBoundary) {
            uint256 boundary = _largestExecutableAmount(s.path, s.zeroForOne, trader, params.sqrtPriceLimitX96);
            // An exact-in / fee-on-input swap really moves its core input target plus the discount, so the
            // request compared at the capacity is the one that keeps room for it.
            // A request that exactly fills the price limit makes the pool core take the price-based input,
            // which a one-step replay from the output amount can miss by rounding dust, and one wei less can
            // round to the same core input target. Such requests are left to the verdict test: exact-in is
            // compared at half the boundary, which also keeps room for a discount that rides the core input,
            // and exact-out at the largest request strictly inside the limit.
            s.amount = exactIn ? boundary / 2 : boundary - 1;
            params.amountSpecified = exactIn ? -int256(s.amount) : int256(s.amount);
        }
        s.feeBps = _feeBpsOf(trader, params);
        assertEq(_feeBpsOf(plainTrader, params), s.feeBps, "precondition: both runs are quoted the same fee");

        uint256 snapshot = vm.snapshotState();
        Outcome memory plain = _run(plainTrader, params, "");
        assertFalse(plain.reverted, "the no-referral run settles");
        vm.revertToState(snapshot);

        registry.setSplitBps(s.rebateBps, s.discountBps);
        // The read-only quote is taken from the state the referred run starts from, and is compared with
        // what that run settles on every path, a discounted exact-output swap with its fee on the output
        // included: the Lens quotes that shape too.
        IMemeverseUniswapHook.SwapQuote memory quote = s.firstSwapVariant
            ? lens.quoteSwapWithReferrer(hook, key, params, trader, REFERRER)
            : lens.quoteSwap(hook, key, params, trader);
        Outcome memory referred = _run(trader, params, hookData);

        _compare(plain, referred, s, quote);
        vm.revertToState(outerSnapshot);
    }

    function _label(Scenario memory s, string memory step) private pure returns (string memory) {
        return string(
            abi.encodePacked(
                "path ",
                vm.toString(uint256(s.path)),
                s.zeroForOne ? " zeroForOne " : " oneForZero ",
                s.firstSwapVariant ? "first swap" : "bound",
                ": ",
                step
            )
        );
    }

    /// @notice Compares the two runs of a scenario: referral accounting, the hook's delta accounting, the
    ///         trader's amounts against the curve, and the read-only quote.
    function _compare(
        Outcome memory plain,
        Outcome memory referred,
        Scenario memory s,
        IMemeverseUniswapHook.SwapQuote memory quote
    ) private view {
        assertFalse(referred.reverted, _label(s, "the referred run settles"));
        _assertSingleWordPath(plain, _label(s, "no referral"));
        _assertSingleWordPath(referred, _label(s, "referred"));
        assertEq(plain.preSqrtPriceX96, referred.preSqrtPriceX96, _label(s, "both runs start from one pool state"));
        if (s.limitDistanceTicks != 0) {
            assertTrue(
                plain.postSqrtPriceX96 != s.limitX96,
                _label(s, "no-referral run ended on its price limit: not a state for a wei-for-wei replay")
            );
            assertTrue(
                referred.postSqrtPriceX96 != s.limitX96,
                _label(s, "referred run ended on its price limit: not a state for a wei-for-wei replay")
            );
        }

        // P is what the swap of the no-referral run cost the trader in the fee currency: the whole protocol
        // fee reached the treasury there.
        uint256 grossProtocolFee = _treasuryFee(plain);
        uint256 rebate = FullMath.mulDiv(grossProtocolFee, s.rebateBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        uint256 discount = FullMath.mulDiv(grossProtocolFee, s.discountBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        // The hook keeps P without the discount, as the treasury's share plus the rebate custody it holds.
        uint256 protocolFeeKept = grossProtocolFee - discount;
        uint256 treasuryShare = grossProtocolFee - rebate - discount;

        // The Registry is asked for exactly P and its answer is what the swap settles.
        assertEq(
            referred.referredCalls,
            plain.referredCalls + 1,
            _label(s, "the referred run is reported once, the no-referral run is not")
        );
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        assertEq(reported.referee, referred.trader, _label(s, "reported for the trader"));
        assertEq(reported.currency, referred.feeCurrency, _label(s, "reported in the fee currency"));
        assertEq(reported.protocolFee, grossProtocolFee, _label(s, "the Registry is asked for P"));
        assertEq(reported.rebate, rebate, _label(s, "Registry rebate"));
        assertEq(reported.discount, discount, _label(s, "Registry discount"));

        // The LP fee is the same wei for wei, and reaches the LP holder.
        uint256 lpFee = _lpFeeHeld(plain);
        assertEq(_lpFeeHeld(referred), lpFee, _label(s, "LP fee: identical to the no-referral run"));
        assertEq(
            referred.lpClaimableInDelta,
            plain.lpClaimableInDelta,
            _label(s, "LP fee: the LP holder's claimable fee grows alike")
        );
        assertLe(plain.lpClaimableInDelta, lpFee, _label(s, "LP fee: claimable fee never exceeds the LP fee booked"));

        // Treasury + rebate custody + discount = P, and the events say the same.
        assertEq(
            _treasuryFee(referred) + _custodyFee(referred) + discount,
            grossProtocolFee,
            _label(s, "conservation: treasury + rebate custody + discount = P")
        );
        assertEq(_treasuryFee(referred), treasuryShare, _label(s, "conservation: treasury = P - rebate - discount"));
        assertEq(_custodyFee(referred), rebate, _label(s, "conservation: rebate custody grows by the rebate"));
        assertEq(
            referred.protocolFeeCollected,
            treasuryShare,
            _label(s, "events: ProtocolFeeCollected.amount = P - rebate - discount")
        );
        assertEq(
            referred.protocolFeeCollectedCount,
            grossProtocolFee > 0 ? 1 : 0,
            _label(s, "events: ProtocolFeeCollected logged once per non-zero protocol fee")
        );
        assertEq(plain.protocolFeeCollected, grossProtocolFee, _label(s, "no referral: whole P reaches the treasury"));
        assertEq(plain.protocolFeeCollectedCount, grossProtocolFee > 0 ? 1 : 0, _label(s, "no referral: event count"));
        assertEq(referred.rebateAccrued, rebate, _label(s, "events: ReferralRebateAccrued.amount"));
        assertEq(
            referred.rebateAccruedCount,
            rebate > 0 ? 1 : 0,
            _label(s, "events: ReferralRebateAccrued once per non-zero rebate")
        );
        assertEq(referred.discountApplied, discount, _label(s, "events: RefereeDiscountApplied.amount"));
        assertEq(
            referred.discountAppliedCount,
            discount > 0 ? 1 : 0,
            _label(s, "events: RefereeDiscountApplied once per non-zero discount")
        );
        assertEq(plain.rebateAccruedCount, 0, _label(s, "no referral: no rebate event"));
        assertEq(plain.discountAppliedCount, 0, _label(s, "no referral: no discount event"));

        // The hook's deltas per currency equal its takes.
        _assertHookDeltasMatchTakes(plain, lpFee, grossProtocolFee, _label(s, "no referral"));
        _assertHookDeltasMatchTakes(referred, lpFee, protocolFeeKept, _label(s, "referred"));

        _assertTraderAmountsAgainstCurve(plain, referred, s, rebate, discount);

        // The read-only quote of the referred swap is what the swap settles, on every path.
        (bool exactInQuote, bool feeOnInputQuote) = _path(s.path);
        assertEq(quote.estimatedUserInputAmount, referred.traderInputPaid, _label(s, "quote: input"));
        assertEq(quote.estimatedUserOutputAmount, referred.traderOutputReceived, _label(s, "quote: output"));
        assertEq(quote.estimatedLpFeeAmount, lpFee, _label(s, "quote: LP fee"));
        assertEq(
            quote.estimatedProtocolFeeAmount, protocolFeeKept, _label(s, "quote: protocol fee borne = P - discount")
        );
        assertEq(quote.referralRebateAmount, rebate, _label(s, "quote: rebate"));
        assertEq(quote.referralDiscountAmount, discount, _label(s, "quote: discount"));
        assertEq(quote.feeBps, s.feeBps, _label(s, "quote: fee rate"));
        assertEq(quote.protocolFeeOnInput, feeOnInputQuote, _label(s, "quote: fee leg"));
        assertEq(exactInQuote, referred.exactIn, _label(s, "quote: request kind"));
    }

    /// @notice The hook's swap deltas, read back from the fund flow, are exactly what it takes on each leg:
    ///         the input leg holds the LP fee and, on a fee-on-input path, the protocol fee kept; the output
    ///         leg holds the protocol fee kept on a fee-on-output path, and nothing otherwise.
    function _assertHookDeltasMatchTakes(Outcome memory o, uint256 lpFee, uint256 protocolFeeKept, string memory what)
        internal
        pure
    {
        uint256 inputLegTakes = o.hookInDelta + o.treasuryInDelta;
        uint256 outputLegTakes = o.hookOutDelta + o.treasuryOutDelta;
        assertEq(
            inputLegTakes,
            lpFee + (o.feeOnInput ? protocolFeeKept : 0),
            string(abi.encodePacked(what, ": input leg holds the LP fee and, on fee-on-input, the protocol fee kept"))
        );
        assertEq(
            outputLegTakes,
            o.feeOnInput ? 0 : protocolFeeKept,
            string(abi.encodePacked(what, ": output leg holds the protocol fee kept"))
        );
        // The hook's delta on the specified side is what the trader paid into that leg beyond the core swap;
        // on the unspecified side, what the pool paid out there beyond what the trader received.
        uint256 specified = o.exactIn ? o.traderInputPaid - o.coreInput : o.grossOutput - o.traderOutputReceived;
        uint256 unspecified = o.exactIn ? o.grossOutput - o.traderOutputReceived : o.traderInputPaid - o.coreInput;
        assertEq(
            specified,
            o.exactIn ? inputLegTakes : outputLegTakes,
            string(abi.encodePacked(what, ": specified-side delta equals the takes of that leg"))
        );
        assertEq(
            unspecified,
            o.exactIn ? outputLegTakes : inputLegTakes,
            string(abi.encodePacked(what, ": unspecified-side delta equals the takes of that leg"))
        );
    }

    /// @notice The trader's amounts of the referred run against the no-referral run and against the curve:
    ///         and what a zero discount leaves identical, per path.
    function _assertTraderAmountsAgainstCurve(
        Outcome memory plain,
        Outcome memory referred,
        Scenario memory s,
        uint256 rebate,
        uint256 discount
    ) private view {
        (bool exactIn, bool feeOnInput) = _path(s.path);
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(s.feeBps);
        (uint128 liquidity,) = _poolState();

        // The side the request fixes is unchanged, and the other side is never worse.
        if (exactIn) {
            assertEq(
                referred.traderInputPaid,
                plain.traderInputPaid,
                _label(s, "requested side: exact-in pays the same input")
            );
            assertGe(
                referred.traderOutputReceived,
                plain.traderOutputReceived,
                _label(s, "requested side: exact-in receives no less output")
            );
        } else {
            assertEq(
                referred.traderOutputReceived,
                plain.traderOutputReceived,
                _label(s, "requested side: exact-out receives the same output")
            );
            assertEq(
                referred.traderOutputReceived, s.amount, _label(s, "requested side: exact-out receives its request")
            );
            assertLe(
                referred.traderInputPaid,
                plain.traderInputPaid,
                _label(s, "requested side: exact-out pays no more input")
            );
        }

        // The difference is the discount, placed by the rule of the path.
        if (exactIn && feeOnInput) {
            uint256 undiscountedCoreInput =
                FullMath.mulDiv(s.amount, FeeMath.BPS_BASE - feeSplit.totalFeeBps, FeeMath.BPS_BASE);
            assertEq(
                plain.coreInput,
                undiscountedCoreInput,
                _label(s, "landing: no referral: core input is the post-fee input")
            );
            assertEq(
                referred.coreInput,
                plain.coreInput + discount,
                _label(s, "landing: exact-in / fee on input: the discount is swapped by the core")
            );
            assertEq(
                plain.traderOutputReceived,
                _curveOutputForExactIn(liquidity, plain.preSqrtPriceX96, s.zeroForOne, plain.coreInput),
                _label(s, "landing: no referral: output off the curve")
            );
            assertEq(
                referred.traderOutputReceived,
                _curveOutputForExactIn(liquidity, plain.preSqrtPriceX96, s.zeroForOne, referred.coreInput),
                _label(s, "landing: exact-in / fee on input: output off the curve of the larger input")
            );
        } else if (exactIn) {
            assertEq(
                referred.coreInput,
                plain.coreInput,
                _label(s, "landing: exact-in / fee on output: core input identical")
            );
            assertEq(
                referred.grossOutput,
                plain.grossOutput,
                _label(s, "landing: exact-in / fee on output: pool output identical")
            );
            assertEq(
                referred.postSqrtPriceX96,
                plain.postSqrtPriceX96,
                _label(s, "landing: exact-in / fee on output: pool ends at the same price")
            );
            assertEq(
                referred.traderOutputReceived,
                plain.traderOutputReceived + discount,
                _label(s, "landing: exact-in / fee on output: output exactly + discount")
            );
        } else if (feeOnInput) {
            assertEq(
                referred.coreInput,
                plain.coreInput,
                _label(s, "landing: exact-out / fee on input: core input identical")
            );
            assertEq(
                referred.grossOutput,
                plain.grossOutput,
                _label(s, "landing: exact-out / fee on input: pool output identical")
            );
            assertEq(
                referred.postSqrtPriceX96,
                plain.postSqrtPriceX96,
                _label(s, "landing: exact-out / fee on input: pool ends at the same price")
            );
            assertEq(
                referred.traderInputPaid,
                plain.traderInputPaid - discount,
                _label(s, "landing: exact-out / fee on input: input exactly - discount")
            );
        } else {
            // Exact-out / fee on output: the pool moves the undiscounted target less the discount, the trader
            // receives its request, and it pays the reduced core input plus the undiscounted LP fee.
            uint256 undiscountedTarget = FullMath.mulDivRoundingUp(
                s.amount, FeeMath.BPS_BASE - feeSplit.lpFeeBps, FeeMath.BPS_BASE - feeSplit.totalFeeBps
            );
            uint256 undiscountedCoreInput =
                _coreInputForExactOut(liquidity, plain.preSqrtPriceX96, s.zeroForOne, undiscountedTarget);
            uint256 undiscountedLpFee = _inputLpFee(undiscountedCoreInput, feeSplit.lpFeeBps);
            assertEq(
                plain.grossOutput,
                undiscountedTarget,
                _label(s, "landing: no referral: pool output is the undiscounted target")
            );
            assertEq(
                plain.coreInput, undiscountedCoreInput, _label(s, "landing: no referral: core input off the curve")
            );
            assertEq(
                _lpFeeHeld(plain),
                undiscountedLpFee,
                _label(s, "landing: no referral: LP fee on the undiscounted core input")
            );
            assertEq(
                referred.grossOutput,
                undiscountedTarget - discount,
                _label(s, "landing: exact-out / fee on output: pool output = undiscounted target - discount")
            );
            assertEq(
                referred.coreInput,
                _coreInputForExactOut(liquidity, plain.preSqrtPriceX96, s.zeroForOne, referred.grossOutput),
                _label(s, "landing: exact-out / fee on output: reduced core input off the curve")
            );
            assertEq(
                referred.traderInputPaid,
                referred.coreInput + undiscountedLpFee,
                _label(s, "landing: exact-out / fee on output: reduced core input + undiscounted LP fee")
            );
            assertEq(
                plain.traderInputPaid - referred.traderInputPaid,
                undiscountedCoreInput - referred.coreInput,
                _label(s, "landing: exact-out / fee on output: input saved = core price of the discounted output")
            );
        }

        // A zero discount is the no-referral swap itself; only the rebate leaves the treasury's share.
        if (discount == 0) {
            assertEq(referred.traderInputPaid, plain.traderInputPaid, _label(s, "zero discount: input identical"));
            assertEq(
                referred.traderOutputReceived, plain.traderOutputReceived, _label(s, "zero discount: output identical")
            );
            assertEq(referred.coreInput, plain.coreInput, _label(s, "zero discount: core input identical"));
            assertEq(referred.grossOutput, plain.grossOutput, _label(s, "zero discount: pool output identical"));
            assertEq(
                referred.postSqrtPriceX96,
                plain.postSqrtPriceX96,
                _label(s, "zero discount: pool ends at the same price")
            );
            assertEq(
                _treasuryFee(referred),
                _treasuryFee(plain) - rebate,
                _label(s, "zero discount: treasury is short by the rebate only")
            );
        }
    }

    // -----------------------------------------------------------------
    // Capacity boundary
    // -----------------------------------------------------------------

    /// @notice Whether a request without a discount is executable up to `limitX96`, decided by the read-only
    ///         fee quote and the shared math the hook runs before the swap.
    function undiscountedRequestExecutable(
        uint8 path,
        bool zeroForOne,
        uint256 amount,
        uint160 limitX96,
        address trader
    ) external view returns (bool) {
        (bool exactIn, bool feeOnInput) = _path(path);
        SwapParams memory params = _params(exactIn, zeroForOne, amount, limitX96);
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        // The read-only quote refuses a request whose target does not fit the same way.
        try this.planFitsWithQuote(params, feeOnInput, zeroForOne, limitX96, liquidity, preSqrtPriceX96, trader) {
            return true;
        } catch {
            return false;
        }
    }

    /// @notice Quotes the request and reverts unless its settlement plan fits the capacity up to the price
    ///         limit.
    function planFitsWithQuote(
        SwapParams calldata params,
        bool feeOnInput,
        bool zeroForOne,
        uint160 limitX96,
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        address trader
    ) external view {
        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.deriveSettlementPlan(
            params.amountSpecified, feeOnInput, OrdinarySwapMath.deriveFeeSplit(_feeBpsOf(trader, params))
        );
        OrdinarySwapMath.revertIfFinalTargetIsNotExecutable(
            liquidity,
            preSqrtPriceX96,
            params.amountSpecified,
            plan,
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96)
        );
    }

    /// @dev Largest request without a discount that fills up to `limitX96`. The capacity check is monotone in
    ///      the amount, so a binary search lands on the boundary.
    function _largestExecutableAmount(uint8 path, bool zeroForOne, address trader, uint160 limitX96)
        internal
        returns (uint256 amount)
    {
        (bool exactIn,) = _path(path);
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        OrdinarySwapMath.CapacityResult memory capacity =
            OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96);
        uint256 capacityAmount = exactIn ? capacity.inputCapacity : capacity.outputCapacity;
        uint256 low = capacityAmount / 2;
        uint256 high = capacityAmount * 2;
        assertTrue(
            this.undiscountedRequestExecutable(path, zeroForOne, low, limitX96, trader),
            "lower bound of the capacity search is executable"
        );
        assertFalse(
            this.undiscountedRequestExecutable(path, zeroForOne, high, limitX96, trader),
            "upper bound of the capacity search is not executable"
        );
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            if (this.undiscountedRequestExecutable(path, zeroForOne, mid, limitX96, trader)) {
                low = mid;
            } else {
                high = mid;
            }
        }
        return low;
    }

    /// @notice True when the swap reverted in `beforeSwap` because its target does not fit the capacity.
    function _revertedWithFinalTargetNotExecutable(Outcome memory o) private pure returns (bool) {
        return o.reverted && o.callbackSelector == IHooks.beforeSwap.selector
            && bytes4(o.revertReason) == OrdinarySwapMath.FinalTargetNotExecutable.selector;
    }

    /// @notice Runs the boundary request and one wei past it, with and without a discount, for one trader.
    /// @dev The same trader is bound once; the four swaps each start from the state right after the binding.
    function _assertExecutabilityAtTheCapacityBoundary(uint8 path, bool zeroForOne) internal {
        (bool exactIn, bool feeOnInput) = _path(path);
        _configureFeeLegForDirection(feeOnInput, zeroForOne);
        _setFlatLaunchFee(1_000);
        registry.setSplitBps(0, 0);
        _swapAs(
            address(this), _params(exactIn, zeroForOne, exactIn ? 1 ether : 0.5 ether, 0), abi.encodePacked(REFERRER)
        );
        vm.warp(block.timestamp + DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1);

        int24 distance = zeroForOne ? -CAPACITY_LIMIT_DISTANCE_TICKS : CAPACITY_LIMIT_DISTANCE_TICKS;
        // The limit lies four bitmap entries from the start price, inside the start word.
        (, int24 startTick,,) = manager.getSlot0(poolId);
        uint160 limitX96 = TickMath.getSqrtPriceAtTick(startTick + distance);
        uint256 boundary = _largestExecutableAmount(path, zeroForOne, address(this), limitX96);
        assertFalse(
            this.undiscountedRequestExecutable(path, zeroForOne, boundary + 1, limitX96, address(this)),
            "one wei past the boundary is not executable without a discount"
        );

        SwapParams memory atBoundary = _params(exactIn, zeroForOne, boundary, limitX96);
        SwapParams memory pastBoundary = _params(exactIn, zeroForOne, boundary + 1, limitX96);

        uint256 snapshot = vm.snapshotState();
        Outcome memory plainAtBoundary = _run(address(this), atBoundary, "");
        vm.revertToState(snapshot);
        Outcome memory plainPastBoundary = _run(address(this), pastBoundary, "");
        vm.revertToState(snapshot);
        registry.setSplitBps(REBATE_BPS, DISCOUNT_BPS);
        Outcome memory discountedAtBoundary = _run(address(this), atBoundary, "");
        vm.revertToState(snapshot);
        Outcome memory discountedPastBoundary = _run(address(this), pastBoundary, "");
        vm.revertToState(snapshot);

        assertFalse(plainAtBoundary.reverted, "the boundary request settles without a discount");
        assertTrue(
            _revertedWithFinalTargetNotExecutable(plainPastBoundary),
            "one wei past the boundary reverts without a discount"
        );
        assertTrue(
            _revertedWithFinalTargetNotExecutable(discountedPastBoundary),
            "one wei past the boundary reverts with a discount"
        );
        assertGt(plainAtBoundary.coreInput, 0, "the boundary request moved the pool");

        if (exactIn && feeOnInput) {
            // Exact-in / fee on input really swaps its core input target plus the discount: at the boundary the
            // discounted request settles only while the discount fits the room the target left.
            uint256 discount =
                FullMath.mulDiv(plainAtBoundary.treasuryInDelta, DISCOUNT_BPS, FeeMath.PROTOCOL_FEE_SHARE_BPS);
            (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
            uint256 room = OrdinarySwapMath.calculateCapacity(liquidity, preSqrtPriceX96, zeroForOne, limitX96)
                .inputCapacity - plainAtBoundary.coreInput;
            if (discount > room) {
                assertTrue(
                    _revertedWithFinalTargetNotExecutable(discountedAtBoundary),
                    "exact-in / fee on input: the discount pushes the core input past the limit"
                );
            } else {
                assertFalse(discountedAtBoundary.reverted, "exact-in / fee on input: the discount still fits");
            }
            return;
        }
        assertFalse(discountedAtBoundary.reverted, "the boundary request settles with a discount too");
        assertEq(
            discountedAtBoundary.discountApplied,
            FullMath.mulDiv(_treasuryFee(plainAtBoundary), DISCOUNT_BPS, FeeMath.PROTOCOL_FEE_SHARE_BPS),
            "the discounted boundary request really takes a discount"
        );
        assertGt(discountedAtBoundary.discountApplied, 0, "the discount at the boundary is not zero");
    }
}

/// @title ReferralSwapDifferentialTest
/// @notice Two-run comparison of a swap without and with a referral relationship on all four settlement paths
///         and in both directions: the referral split, the hook's delta accounting, the trader's amounts, the
///         read-only quote, and executability at a capacity boundary.
contract ReferralSwapDifferentialTest is ReferralSwapDifferentialFixture {
    using StateLibrary for IPoolManager;

    /// @dev Inside word -1, away from both of its edges (ticks 0 and -51,200).
    int24 internal constant MID_WORD_TICK = -25_600;

    function _startTick() internal pure override returns (int24) {
        return MID_WORD_TICK;
    }

    function _liquidityAmounts() internal pure override returns (uint256, uint256) {
        return (400 ether, 100 ether);
    }

    function _scenario(uint8 path, bool zeroForOne, bool firstSwapVariant) private pure returns (Scenario memory s) {
        s.path = path;
        s.zeroForOne = zeroForOne;
        s.firstSwapVariant = firstSwapVariant;
        s.amount = path < 2 ? 1 ether : 0.5 ether;
        s.flatFeeBps = 1_000;
        s.elapsed = DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1;
        s.rebateBps = REBATE_BPS;
        s.discountBps = DISCOUNT_BPS;
    }

    /// @notice Every path, both directions: a trader bound by an earlier swap is compared with a never-bound
    ///         twin.
    function test_TwoRuns_AllPathsBothDirections_BoundTrader() public {
        for (uint8 path; path < 4; path++) {
            for (uint256 direction; direction < 2; direction++) {
                _differential(_scenario(path, direction == 0, false));
            }
        }
    }

    /// @notice Every path, both directions: the first swap of a fresh trader binds on its hint and takes the
    ///         discount in the same settlement, compared with the same swap of the same account without a hint.
    function test_TwoRuns_AllPathsBothDirections_FirstSwapBindsAndTakesTheDiscount() public {
        for (uint8 path; path < 4; path++) {
            for (uint256 direction; direction < 2; direction++) {
                _differential(_scenario(path, direction == 0, true));
            }
        }
    }

    /// @notice A discount equal to the whole protocol fee leaves nothing for the treasury or the rebate
    ///         custody on any path, in both variants.
    function test_DiscountEqualToTheWholeProtocolFee_AllPathsBothVariants() public {
        for (uint8 path; path < 4; path++) {
            for (uint256 direction; direction < 2; direction++) {
                for (uint256 variant; variant < 2; variant++) {
                    Scenario memory s = _scenario(path, direction == 0, variant == 1);
                    s.rebateBps = 0;
                    s.discountBps = FeeMath.PROTOCOL_FEE_SHARE_BPS;
                    _differential(s);
                }
            }
        }
    }

    /// @notice At one year the discount window is over and the rebate window is still open; at two years the
    ///         rebate window is over too. The swap settles whatever the Registry answers at that age.
    function test_TimeWindows_DiscountEndsAfterOneYearAndRebateAfterTwoYears() public {
        uint256[4] memory ages = [DISCOUNT_WINDOW - 1, DISCOUNT_WINDOW, REBATE_WINDOW - 1, REBATE_WINDOW];
        for (uint8 path; path < 4; path++) {
            for (uint256 direction; direction < 2; direction++) {
                for (uint256 variant; variant < 2; variant++) {
                    for (uint256 window; window < 4; window++) {
                        Scenario memory s = _scenario(path, direction == 0, variant == 1);
                        s.elapsed = ages[window];
                        // What the Registry answers for a binding of that age: discount and rebate, rebate
                        // only once the discount window closed, nothing once the rebate window closed too.
                        s.rebateBps = window < 3 ? REBATE_BPS : 0;
                        s.discountBps = window == 0 ? DISCOUNT_BPS : 0;
                        _differential(s);
                    }
                }
            }
        }
    }

    function testFuzz_TwoRuns_ExactInFeeOnInput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertTwoRunsOnBothVariants(0, amountSeed, feeSeed, timeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_TwoRuns_ExactInFeeOnOutput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertTwoRunsOnBothVariants(1, amountSeed, feeSeed, timeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_TwoRuns_ExactOutFeeOnInput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertTwoRunsOnBothVariants(2, amountSeed, feeSeed, timeSeed, rebateSeed, discountSeed);
    }

    function testFuzz_TwoRuns_ExactOutFeeOnOutput(
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) public {
        _assertTwoRunsOnBothVariants(3, amountSeed, feeSeed, timeSeed, rebateSeed, discountSeed);
    }

    /// @dev One path over a fuzzed amount, fee rate, age of the binding (both windows included), and split,
    ///      in both directions and in both variants. The amounts stay far inside the pool, so the price path
    ///      never approaches a word edge.
    function _assertTwoRunsOnBothVariants(
        uint8 path,
        uint256 amountSeed,
        uint256 feeSeed,
        uint256 timeSeed,
        uint256 rebateSeed,
        uint256 discountSeed
    ) private {
        bool exactIn = path < 2;
        uint256 amount = bound(amountSeed, 0.001 ether, exactIn ? 20 ether : 10 ether);
        uint256 flatFeeBps = bound(feeSeed, DynamicFeeMath.FEE_BASE_BPS, 3_000);
        uint256 elapsed = bound(timeSeed, 0, DISCOUNT_WINDOW * 3 - 1) + DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1;
        uint256 rebateBps;
        uint256 discountBps;
        if (elapsed >= REBATE_WINDOW) {
            rebateBps = 0;
            discountBps = 0;
        } else if (elapsed >= DISCOUNT_WINDOW) {
            rebateBps = bound(rebateSeed, 0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
            discountBps = 0;
        } else {
            rebateBps = bound(rebateSeed, 0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
            discountBps = bound(discountSeed, 0, FeeMath.PROTOCOL_FEE_SHARE_BPS - rebateBps);
        }
        for (uint256 direction; direction < 2; direction++) {
            for (uint256 variant; variant < 2; variant++) {
                Scenario memory s = _scenario(path, direction == 0, variant == 1);
                s.amount = amount;
                s.flatFeeBps = flatFeeBps;
                s.elapsed = elapsed;
                s.rebateBps = rebateBps;
                s.discountBps = discountBps;
                _differential(s);
            }
        }
    }

    /// @notice Exact-in / fee on input: at the capacity of an internal price limit the undiscounted request
    ///         settles and one wei more reverts; with a discount the same request settles only while the
    ///         discount fits the room the target left, and one wei more still reverts.
    function test_ExecutabilityAtTheCapacityBoundary_ExactInFeeOnInput() public {
        _assertExecutabilityAtTheCapacityBoundaryAndFullComparison(0);
    }

    /// @notice Exact-in / fee on output: the discount lands on the output, so at the capacity of an internal
    ///         price limit the discounted request settles exactly where the undiscounted one does.
    function test_ExecutabilityAtTheCapacityBoundary_ExactInFeeOnOutput() public {
        _assertExecutabilityAtTheCapacityBoundaryAndFullComparison(1);
    }

    /// @notice Exact-out / fee on input: the discount lands on the trader's input, so at the capacity of an
    ///         internal price limit the discounted request settles exactly where the undiscounted one does.
    function test_ExecutabilityAtTheCapacityBoundary_ExactOutFeeOnInput() public {
        _assertExecutabilityAtTheCapacityBoundaryAndFullComparison(2);
    }

    /// @notice Exact-out / fee on output: the pool is asked for a smaller output when a discount is due, but
    ///         the request is gated on its undiscounted target: at the capacity of an internal price limit it
    ///         settles exactly where the undiscounted one does, and one wei past it reverts both ways.
    function test_ExecutabilityAtTheCapacityBoundary_ExactOutFeeOnOutput() public {
        _assertExecutabilityAtTheCapacityBoundaryAndFullComparison(3);
    }

    /// @notice An exact-output request whose undiscounted target equals the capacity of an internal price
    ///         limit that its price path reaches across a tick-bitmap word edge. The capacity is replayed in
    ///         one step, which is one wei more than the pool core delivers in its two steps, one up to the word
    ///         edge and one from it: the beforeSwap gate and the read-only quote call the request executable,
    ///         the core stops on the limit one wei short, and the swap fails closed after the core swap. With
    ///         a discount the pool is asked for less, and the same request settles.
    /// @dev Pinned known one-wei deviation of a single-step capacity replay. It predates the referral discount,
    ///      the undiscounted request fails the same way without any referral economics, and nothing is lost:
    ///      the revert undoes the whole swap. A request one wei smaller settles both ways.
    function test_PriceLimitReachedAcrossAWordEdge_CapacityIsOneWeiAboveTheCoreFill() public {
        _configureFeeLegForDirection(false, true);
        _setFlatLaunchFee(1_000);
        registry.setSplitBps(0, 0);
        _swapAs(address(this), _params(false, true, 0.5 ether, 0), abi.encodePacked(REFERRER));
        vm.warp(block.timestamp + DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1);

        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        (, int24 startTick,,) = manager.getSlot0(poolId);
        assertEq(startTick, -25_939, "precondition: the price sits inside word -1");
        // The limit lies 339 ticks beyond the word edge at tick -51,200.
        int24 limitTick = startTick - 25_600;
        uint160 limitX96 = TickMath.getSqrtPriceAtTick(limitTick);
        uint160 wordEdgeX96 = TickMath.getSqrtPriceAtTick(-51_200);

        // The largest request whose undiscounted target fits the one-step capacity up to the limit.
        uint256 request = _largestExecutableAmount(3, true, address(this), limitX96);
        SwapParams memory params = _params(false, true, request, limitX96);
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(_feeBpsOf(address(this), params));
        uint256 target = FullMath.mulDivRoundingUp(
            request, FeeMath.BPS_BASE - feeSplit.lpFeeBps, FeeMath.BPS_BASE - feeSplit.totalFeeBps
        );
        assertEq(request, 21_130_111_003_246_093_378, "pinned request");
        assertEq(target, 21_951_837_542_261_219_232, "pinned undiscounted target");
        assertEq(
            SqrtPriceMath.getAmount1Delta(preSqrtPriceX96, limitX96, liquidity, false),
            target,
            "the one-step capacity equals the undiscounted target"
        );
        assertTrue(
            this.undiscountedRequestExecutable(3, true, request, limitX96, address(this)),
            "the pre-fill gate calls the request executable"
        );
        assertEq(
            lens.quoteSwap(hook, key, params, address(this)).estimatedUserOutputAmount,
            request,
            "the read-only quote calls the request executable"
        );
        uint256 toTheWordEdge = SqrtPriceMath.getAmount1Delta(preSqrtPriceX96, wordEdgeX96, liquidity, false);
        uint256 fromTheWordEdge = SqrtPriceMath.getAmount1Delta(wordEdgeX96, limitX96, liquidity, false);
        assertEq(
            toTheWordEdge + fromTheWordEdge,
            target - 1,
            "the core's two steps deliver one wei less than the one-step capacity"
        );

        uint256 snapshot = vm.snapshotState();
        Outcome memory plain = _run(address(this), params, "");
        assertTrue(plain.reverted, "without a discount the request fails closed");
        assertEq(plain.callbackSelector, IHooks.afterSwap.selector, "raised after the core swap");
        assertEq(
            bytes4(plain.revertReason),
            IMemeverseUniswapHook.ExactOutputPartialFill.selector,
            "the core stopped one wei short of the target"
        );

        vm.revertToState(snapshot);
        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        Outcome memory referred = _run(address(this), params, "");
        assertFalse(referred.reverted, "with the discount the request settles");
        assertEq(referred.traderOutputReceived, request, "and delivers the request");
        vm.revertToState(snapshot);

        // One wei less settles both ways.
        SwapParams memory smaller = _params(false, true, request - 1, limitX96);
        Outcome memory plainSmaller = _run(address(this), smaller, "");
        assertFalse(plainSmaller.reverted, "without a discount: one wei less settles");
        assertEq(plainSmaller.traderOutputReceived, request - 1, "without a discount: it delivers its request");

        vm.revertToState(snapshot);
        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        Outcome memory referredSmaller = _run(address(this), smaller, "");
        assertFalse(referredSmaller.reverted, "with the discount: one wei less settles");
        assertEq(referredSmaller.traderOutputReceived, request - 1, "with the discount: it delivers its request");
        vm.revertToState(snapshot);
    }

    /// @dev The verdicts of the boundary request for one bound trader, then the full two-run comparison at the
    ///      boundary in both variants.
    function _assertExecutabilityAtTheCapacityBoundaryAndFullComparison(uint8 path) private {
        for (uint256 direction; direction < 2; direction++) {
            bool zeroForOne = direction == 0;
            _assertExecutabilityAtTheCapacityBoundary(path, zeroForOne);
            for (uint256 variant; variant < 2; variant++) {
                Scenario memory s = _scenario(path, zeroForOne, variant == 1);
                s.limitDistanceTicks = zeroForOne ? -CAPACITY_LIMIT_DISTANCE_TICKS : CAPACITY_LIMIT_DISTANCE_TICKS;
                s.atCapacityBoundary = true;
                _differential(s);
            }
        }
    }
}

/// @title ReferralSwapWordEdgeTest
/// @notice An exact-output swap whose fee is on the output, with and without a discount, when its price path
///         crosses an edge of the pool's tick-bitmap words: the pool core then runs two curve steps, one up to
///         the edge and one from it. Conservation and the hook's delta accounting are asserted exactly. The
///         rounding deviation from a one-step replay is pinned at what the core does: crossing the edge upward
///         it takes the same input as the replay, downward one or two wei more, and the LP fee of the
///         undiscounted swap follows that input while the discounted swap keeps the replayed one.
/// @dev Outside these pins nothing is asserted wei for wei about the difference between the two runs: away
///      from word edges the two agree exactly, which the other contract of this file asserts.
contract ReferralSwapWordEdgeTest is ReferralSwapDifferentialFixture {
    using StateLibrary for IPoolManager;

    /// @notice One measured crossing of the word edge at tick 0.
    struct EdgeCase {
        /// @notice Direction of the measured swap; true crosses the edge downward.
        bool zeroForOne;
        /// @notice Exact-input amount, in the opposite direction, that puts the price on the other side of
        ///         the edge and binds the principal on the way.
        uint256 positioningInput;
        uint256 requestedNetOutput;
        /// @notice Core input of the two-step undiscounted swap minus the one-step replay of its target.
        int256 coreInputDeviation;
        /// @notice LP fee the hook charged the undiscounted swap minus the replayed LP fee of the discounted one.
        int256 lpFeeDeviation;
        /// @notice Input the trader saved, minus what the one-step replay puts between the two targets.
        int256 savingDeviation;
    }

    /// @dev Downward crossing, measured: the core takes one wei more input than the replay for the
    ///      undiscounted target, which lifts the LP fee of the undiscounted swap by one wei over the replayed
    ///      one, and with it the input the trader saves.
    int256 internal constant DOWNWARD_CORE_INPUT_DEVIATION = 1;
    int256 internal constant DOWNWARD_LP_FEE_DEVIATION = 1;
    int256 internal constant DOWNWARD_SAVING_DEVIATION = 1;

    function _startTick() internal pure override returns (int24) {
        return 0;
    }

    /// @dev Reserves of a shape no rounding identity is likely to reproduce.
    function _liquidityAmounts() internal pure override returns (uint256, uint256) {
        return (100 ether + 12_345, 100 ether + 67_890);
    }

    /// @notice Both crossings of the tick-0 word edge: upward and downward. Each delivers the request in both
    ///         runs, keeps every exact property, and pins the measured rounding deviations.
    function test_WordEdge_ExactOutFeeOnOutput_PinsTheRoundingDeviationAndKeepsTheExactProperties() public {
        EdgeCase[2] memory cases;
        // Upward: from a vanishing fraction of a tick below tick 0 into word 0.
        cases[0] = EdgeCase({
            zeroForOne: false,
            positioningInput: 1_000_000,
            requestedNetOutput: 0.5 ether,
            coreInputDeviation: 0,
            lpFeeDeviation: 0,
            savingDeviation: 0
        });
        // Downward: from 17 ticks above tick 0 into word -1.
        cases[1] = EdgeCase({
            zeroForOne: true,
            positioningInput: 99_649_807_002_208_586,
            requestedNetOutput: 154_372_303_354_905_384,
            coreInputDeviation: DOWNWARD_CORE_INPUT_DEVIATION,
            lpFeeDeviation: DOWNWARD_LP_FEE_DEVIATION,
            savingDeviation: DOWNWARD_SAVING_DEVIATION
        });
        for (uint256 i; i < cases.length; i++) {
            _assertWordEdgeCase(cases[i]);
        }
    }

    /// @dev Runs one crossing from the fixture state and leaves the state as it found it.
    function _assertWordEdgeCase(EdgeCase memory c) internal {
        string memory what = c.zeroForOne ? "downward" : "upward";
        uint256 base = vm.snapshotState();
        _configureFeeLegForDirection(false, c.zeroForOne);
        _setFlatLaunchFee(1_000);
        registry.setSplitBps(0, 0);
        _swapAs(address(this), _params(true, !c.zeroForOne, c.positioningInput, 0), abi.encodePacked(REFERRER));
        vm.warp(block.timestamp + DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC + 1);

        SwapParams memory params = _params(false, c.zeroForOne, c.requestedNetOutput, 0);
        (uint128 liquidity, uint160 preSqrtPriceX96) = _poolState();
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(_feeBpsOf(address(this), params));
        uint256 undiscountedTarget = FullMath.mulDivRoundingUp(
            c.requestedNetOutput, FeeMath.BPS_BASE - feeSplit.lpFeeBps, FeeMath.BPS_BASE - feeSplit.totalFeeBps
        );
        uint256 replayedCoreInput = _coreInputForExactOut(liquidity, preSqrtPriceX96, c.zeroForOne, undiscountedTarget);
        uint256 replayedLpFee = _inputLpFee(replayedCoreInput, feeSplit.lpFeeBps);
        uint256 replayedDiscountedCoreInput =
            _coreInputForExactOut(liquidity, preSqrtPriceX96, c.zeroForOne, c.requestedNetOutput);

        uint256 snapshot = vm.snapshotState();
        Outcome memory plain = _run(address(this), params, "");
        vm.revertToState(snapshot);
        // The whole protocol fee is the discount, so the pool is asked for the request itself.
        registry.setSplitBps(0, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        Outcome memory referred = _run(address(this), params, "");
        // Read before the revert: it restores the Registry's call log to the state right after the binding.
        ReferralRegistryMock.ReferredSwapCall memory reported = registry.lastReferredSwapCall();
        vm.revertToState(snapshot);

        assertFalse(
            plain.reverted, string(abi.encodePacked(what, ": the undiscounted swap settles across the word edge"))
        );
        assertFalse(
            referred.reverted, string(abi.encodePacked(what, ": the discounted swap settles across the word edge"))
        );
        _assertCrossedTheWordEdge(plain, what);
        _assertCrossedTheWordEdge(referred, what);

        // The undiscounted run: target, protocol fee, and the LP fee on the input the pool really took.
        uint256 grossProtocolFee = undiscountedTarget - c.requestedNetOutput;
        uint256 undiscountedLpFee = _lpFeeHeld(plain);
        assertEq(
            plain.grossOutput,
            undiscountedTarget,
            string(abi.encodePacked(what, ": no discount, pool output is the undiscounted target"))
        );
        assertEq(
            plain.traderOutputReceived,
            c.requestedNetOutput,
            string(abi.encodePacked(what, ": no discount, requested output delivered"))
        );
        assertEq(
            _treasuryFee(plain),
            grossProtocolFee,
            string(abi.encodePacked(what, ": no discount, whole P reaches the treasury"))
        );
        assertEq(
            undiscountedLpFee,
            _inputLpFee(plain.coreInput, feeSplit.lpFeeBps),
            string(abi.encodePacked(what, ": no discount, LP fee on the input the pool took"))
        );
        assertEq(
            plain.traderInputPaid,
            plain.coreInput + undiscountedLpFee,
            string(abi.encodePacked(what, ": no discount, input = core input + LP fee"))
        );

        // The discounted run: the pool is asked for the request itself and the trader keeps the whole P.
        assertEq(
            referred.grossOutput,
            c.requestedNetOutput,
            string(abi.encodePacked(what, ": discounted, pool output is the request itself"))
        );
        assertEq(
            referred.traderOutputReceived,
            c.requestedNetOutput,
            string(abi.encodePacked(what, ": discounted, requested output delivered"))
        );
        assertEq(
            _lpFeeHeld(referred),
            replayedLpFee,
            string(abi.encodePacked(what, ": discounted, LP fee is the one-step replay's, to the wei"))
        );
        assertEq(
            referred.traderInputPaid,
            referred.coreInput + replayedLpFee,
            string(abi.encodePacked(what, ": discounted, input = core input + replayed LP fee"))
        );
        assertEq(
            referred.referredCalls,
            plain.referredCalls,
            string(abi.encodePacked(what, ": discounted, reported once like the undiscounted run"))
        );
        assertEq(referred.referredCalls, 2, string(abi.encodePacked(what, ": one report since the binding")));

        // Conservation and the hook's delta accounting, exactly.
        assertEq(
            reported.protocolFee, grossProtocolFee, string(abi.encodePacked(what, ": the Registry is asked for P"))
        );
        assertEq(reported.discount, grossProtocolFee, string(abi.encodePacked(what, ": the discount is the whole P")));
        assertEq(_treasuryFee(referred), 0, string(abi.encodePacked(what, ": discounted, treasury receives nothing")));
        assertEq(_custodyFee(referred), 0, string(abi.encodePacked(what, ": discounted, no rebate custody")));
        _assertHookDeltasMatchTakes(
            plain, undiscountedLpFee, grossProtocolFee, string(abi.encodePacked(what, ": no discount"))
        );
        _assertHookDeltasMatchTakes(referred, replayedLpFee, 0, string(abi.encodePacked(what, ": discounted")));

        // The rounding deviations of the two-step core against the one-step replay.
        assertEq(
            int256(plain.coreInput) - int256(replayedCoreInput),
            c.coreInputDeviation,
            string(abi.encodePacked(what, ": core input of the two-step swap minus the one-step replay"))
        );
        assertEq(
            int256(undiscountedLpFee) - int256(replayedLpFee),
            c.lpFeeDeviation,
            string(abi.encodePacked(what, ": LP fee of the undiscounted swap minus the LP fee of the discounted swap"))
        );
        assertEq(
            (int256(plain.traderInputPaid) - int256(referred.traderInputPaid))
                - (int256(replayedCoreInput) - int256(replayedDiscountedCoreInput)),
            c.savingDeviation,
            string(abi.encodePacked(what, ": input saved minus the one-step replay's difference of the two targets"))
        );
        vm.revertToState(base);
    }

    /// @dev Inverse of the single-word guard: the swap crossed the word edge at tick 0.
    function _assertCrossedTheWordEdge(Outcome memory o, string memory what) private view {
        (int16 preWord,) = TickBitmap.position(TickBitmap.compress(o.preTick, key.tickSpacing));
        (int16 postWord,) = TickBitmap.position(TickBitmap.compress(o.postTick, key.tickSpacing));
        assertTrue(preWord != postWord, string(abi.encodePacked(what, ": the price path left its tick-bitmap word")));
        int256 wordBelowTheEdge = int16(-1);
        assertEq(
            int256(preWord),
            o.zeroForOne ? int256(0) : wordBelowTheEdge,
            string(abi.encodePacked(what, ": started next to tick 0"))
        );
        assertEq(
            int256(postWord),
            o.zeroForOne ? wordBelowTheEdge : int256(0),
            string(abi.encodePacked(what, ": ended on the far side of tick 0"))
        );
    }
}
