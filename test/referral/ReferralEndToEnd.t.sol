// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../src/referral/MemeverseReferralRegistryUpgradeable.sol";
import {ReferralMath} from "../../src/referral/libraries/ReferralMath.sol";
import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";
import {MemeversePoolKeyLib} from "../../src/swap/libraries/MemeversePoolKeyLib.sol";

import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";

/// @title ReferralEndToEndFixture
/// @notice Real-stack referral harness shared by the end-to-end and the Lens quote suites: the production
///         Registry behind its UUPS proxy, the production hook behind its flag-address proxy, and the real
///         v4 PoolManager.
/// @dev Every swap runs through the bare `RealV4SwapIntegrator` from an `AtomicSessionAccount`, so each
///      trader is its own account-session principal, which is the referee the hook reports.
///      This contract owns the hook and the Registry; a referrer setting its discount and a referrer
///      claiming are the only impersonated callers.
///      The clock starts at `GENESIS`, which `setHook` stamps as the first second of activity epoch 0.
///      Every pool starts in the middle of a tick-bitmap word, where the PoolManager runs a swap as one curve
///      step and a quote equals the swap wei for wei. One extra pool starts on a word edge, for the one test that
///      pins how the quote deviates there.
abstract contract ReferralEndToEndFixture is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using ReferralMath for uint256;
    using ReferralMath for uint8;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    /// @dev Start tick of the pool of every chain and of the ineligible pool: the middle of a tick-bitmap word.
    ///      The fee bridge, and with it the Lens, replays a swap as ONE curve step. The PoolManager runs it as
    ///      one step only while the price stays inside its word: a swap that leaves the word is split at its
    ///      edge and rounds differently. Starting mid-word keeps every test swap inside the word, and
    ///      `_assertSingleStep` fails loudly if a test ever drifts a pool onto an edge.
    int24 internal constant POOL_START_TICK = -25_600;

    /// @dev Liquidity seeded into those pools. Token1 limits it: a pool holds `SEED_AMOUNT1` of token1 and
    ///      whatever the start price asks for in token0, which `SEED_AMOUNT0` more than covers.
    uint256 internal constant SEED_AMOUNT0 = 1_400 ether;
    uint256 internal constant SEED_AMOUNT1 = 100 ether;

    /// @dev Timestamp every test starts at; the first second of activity epoch 0.
    uint64 internal constant GENESIS = 1_700_000_000;

    /// @dev Seconds a fresh pool needs before its launch fee has decayed to the floor.
    uint64 internal constant LAUNCH_MATURITY = 900;

    /// @dev Protocol fee one referee must generate in an epoch to count as active, in either token.
    uint256 internal constant ACTIVITY_THRESHOLD = 1e15;
    uint256 internal constant SWAP_AMOUNT = 1 ether;
    uint256 internal constant EXACT_OUT_AMOUNT = 0.5 ether;
    uint256 internal constant TRADER_FUNDING = 1_000_000 ether;

    address internal constant REFERRER = address(0xCAFE0001);
    address internal constant OTHER_REFERRER = address(0xCAFE0002);
    /// @dev A third referrer, so a test can tell by the amounts which referrer's terms a quote used. It keeps
    ///      the default setting and gives its whole carve-out to the rebate.
    address internal constant THIRD_REFERRER = address(0xCAFE0003);

    /// @dev Discount settings that give three referrers three different tier-1 splits: `REFERRER` rebates
    ///      300 bps of the total fee and discounts 200, `OTHER_REFERRER` gives its whole 500 bps to the discount.
    uint16 internal constant REFERRER_DISCOUNT_BPS = 200;
    uint16 internal constant OTHER_REFERRER_DISCOUNT_BPS = 500;
    /// @dev An account with no role at all.
    address internal constant NOBODY = address(0xBADBAD);
    /// @dev Payout destination a claiming referrer names.
    address internal constant PAYOUT_RECIPIENT = address(0xFEE0);

    /// @notice One chain's referral stack: its Registry, its hook, and the pool the hook manages.
    /// @dev Named `ChainContext` because `Chain` is a struct type of the inherited forge-std `Test`.
    struct ChainContext {
        IMemeverseReferralRegistry registry;
        /// @notice Registry proxy address.
        address registryProxy;
        MemeverseUniswapHookUpgradeable hook;
        PoolKey key;
        PoolId poolId;
    }

    /// @notice The undiscounted swap, as the hook's own fee bridge quotes it and the shared settlement math
    ///         settles it. It is the reference every referral amount is cut from.
    struct PlainSwap {
        bool protocolFeeOnInput;
        uint256 feeBps;
        uint256 coreInput;
        uint256 userInput;
        uint256 userNetOutput;
        uint256 lpFee;
        /// @notice Gross protocol fee P, before any rebate or discount.
        uint256 grossProtocolFee;
        /// @notice Price and active liquidity the swap starts from, for curve replays taken after it.
        uint160 preSqrtPriceX96;
        uint128 liquidity;
    }

    /// @notice One settled swap as the test observed it: token flows, the hook's events, the Registry's.
    struct Outcome {
        Vm.Log[] logs;
        address feeCurrency;
        uint256 traderInputPaid;
        uint256 traderOutputReceived;
        /// @notice Input tokens the pool received: the core swap's input.
        uint256 poolInputReceived;
        /// @notice Fee-currency tokens that reached the treasury, and the logged `ProtocolFeeCollected` amount.
        uint256 treasuryDelta;
        uint256 treasuryEvent;
        uint256 custodyDelta;
        uint256 custodyAfter;
        /// @notice Change of the observed referrer's pending balance in the fee currency.
        uint256 pendingDelta;
        uint256 rebate;
        uint256 discount;
        uint8 discountTier;
        uint256 lpFeeCollected;
        uint256 lpFeeCollectedCount;
    }

    IPoolManager internal manager;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal treasury;
    ChainContext internal chainA;
    /// @notice A second pool on chain A's hook and Registry, started exactly on a tick-bitmap word edge. Only
    ///         the test that pins the quote's deviation there trades on it.
    ChainContext internal wordEdgePool;
    MemeverseUniswapHookLens internal lens;
    /// @notice Bound to chain A's hook.
    MemeverseSwapRouter internal router;
    RealV4SwapIntegrator internal integrator;
    /// @notice Every leg a new trader is funded with: the two pool legs, plus those of the word-edge pool and
    ///         of the ineligible pool once they are deployed.
    MockERC20[] internal traderTokens;

    function setUp() public virtual {
        vm.warp(GENESIS);
        manager = deployRealPoolManager();
        treasury = makeAddr("treasury");
        MockERC20 tokenA = new MockERC20("TokenA", "TKA", 18);
        MockERC20 tokenB = new MockERC20("TokenB", "TKB", 18);
        // `token0` and `token1` follow Uniswap currency order, not deployment order.
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(address(this), TRADER_FUNDING);
        token1.mint(address(this), TRADER_FUNDING);
        traderTokens.push(token0);
        traderTokens.push(token1);
        lens = new MemeverseUniswapHookLens(manager);
        integrator = new RealV4SwapIntegrator(manager);

        chainA = _deployChain();
        wordEdgePool = _deployWordEdgePool();
        router = new MemeverseSwapRouter(manager, chainA.hook, lens, IPermit2(address(new MockPermit2ForRouterTest())));

        // A fresh pool charges its launch fee, far above the floor, for a while. Trade only after it decayed.
        vm.warp(GENESIS + LAUNCH_MATURITY);
    }

    // -----------------------------------------------------------------
    // Deployment
    // -----------------------------------------------------------------

    /// @notice Deploys one chain in the deployment order the protocol prescribes: Registry implementation,
    ///         Registry proxy, hook bound to that proxy, then the owner's Registry configuration, then the pool.
    function _deployChain() internal returns (ChainContext memory chain) {
        MemeverseReferralRegistryUpgradeable implementation = new MemeverseReferralRegistryUpgradeable();
        chain.registryProxy = address(
            new ERC1967Proxy(
                address(implementation), abi.encodeCall(MemeverseReferralRegistryCore.initialize, (address(this)))
            )
        );
        chain.registry = IMemeverseReferralRegistry(chain.registryProxy);

        // The hook needs the Registry's address up front, and the Registry only accounts swaps of its hook.
        address hookProxy =
            deployHookAtFlagAddress(manager, address(this), treasury, address(this), chain.registryProxy);
        chain.hook = MemeverseUniswapHookUpgradeable(hookProxy);
        chain.key = _poolKey(hookProxy);
        chain.poolId = chain.key.toId();

        chain.registry.setHook(hookProxy);
        // Both legs are registered as protocol-fee currencies, as uAssets are, so a fee charged in either is
        // a currency the hook accepts referral amounts in. The hook support comes first: the Registry
        // accepts a non-zero threshold only for a currency the bound hook registers. With both registered
        // the fee is taken on the input.
        chain.hook.setProtocolFeeCurrency(chain.key.currency0, true);
        chain.hook.setProtocolFeeCurrency(chain.key.currency1, true);
        chain.registry.setActivityThreshold(address(token0), ACTIVITY_THRESHOLD);
        chain.registry.setActivityThreshold(address(token1), ACTIVITY_THRESHOLD);

        token0.approve(hookProxy, type(uint256).max);
        token1.approve(hookProxy, type(uint256).max);
        _seedPool(chain, TickMath.getSqrtPriceAtTick(POOL_START_TICK), SEED_AMOUNT0, SEED_AMOUNT1);
    }

    function _poolKey(address hookAddress) internal view returns (PoolKey memory) {
        return _poolKey(Currency.wrap(address(token0)), Currency.wrap(address(token1)), hookAddress);
    }

    function _poolKey(Currency currency0_, Currency currency1_, address hookAddress)
        private
        pure
        returns (PoolKey memory)
    {
        return PoolKey({
            currency0: currency0_, currency1: currency1_, fee: 0x800000, tickSpacing: 200, hooks: IHooks(hookAddress)
        });
    }

    /// @notice Initializes the pool of `chain` at `sqrtPriceX96` and seeds it with full-range liquidity.
    function _seedPool(ChainContext memory chain, uint160 sqrtPriceX96, uint256 amount0, uint256 amount1) internal {
        chain.hook.setPoolInitializer(address(this));
        chain.hook.authorizePoolInitialization(chain.key, sqrtPriceX96, false);
        manager.initialize(chain.key, sqrtPriceX96);
        chain.hook
            .addLiquidityCore(
                IMemeverseUniswapHook.AddLiquidityCoreParams({
                    currency0: chain.key.currency0,
                    currency1: chain.key.currency1,
                    amount0Desired: amount0,
                    amount1Desired: amount1,
                    to: address(this)
                })
            );
    }

    /// @notice Deploys a fresh token pair, funds the fixture and future traders with it, and returns the pool
    ///         that pair forms on chain A's hook, not initialized yet.
    function _newPoolOnChainA() internal returns (ChainContext memory pool) {
        MockERC20 tokenA = new MockERC20("TokenC", "TKC", 18);
        MockERC20 tokenB = new MockERC20("TokenD", "TKD", 18);
        MockERC20 leg0 = address(tokenA) < address(tokenB) ? tokenA : tokenB;
        MockERC20 leg1 = address(tokenA) < address(tokenB) ? tokenB : tokenA;
        leg0.mint(address(this), TRADER_FUNDING);
        leg1.mint(address(this), TRADER_FUNDING);
        leg0.approve(address(chainA.hook), type(uint256).max);
        leg1.approve(address(chainA.hook), type(uint256).max);
        traderTokens.push(leg0);
        traderTokens.push(leg1);

        pool = chainA;
        pool.key = _poolKey(Currency.wrap(address(leg0)), Currency.wrap(address(leg1)), address(chainA.hook));
        pool.poolId = pool.key.toId();
    }

    /// @notice A pool that takes part in referral economics like any other, but starts on a word edge: at par,
    ///         which is tick 0, with 100 ether of each leg.
    function _deployWordEdgePool() internal returns (ChainContext memory pool) {
        pool = _newPoolOnChainA();
        pool.hook.setProtocolFeeCurrency(pool.key.currency0, true);
        pool.hook.setProtocolFeeCurrency(pool.key.currency1, true);
        pool.registry.setActivityThreshold(Currency.unwrap(pool.key.currency0), ACTIVITY_THRESHOLD);
        pool.registry.setActivityThreshold(Currency.unwrap(pool.key.currency1), ACTIVITY_THRESHOLD);
        _seedPool(pool, SQRT_PRICE_1_1, 100 ether, 100 ether);
    }

    /// @notice Adds a pool shaped like a PT/POL pair on chain A, on the same hook and Registry: neither leg is
    ///         registered as a protocol-fee currency and neither has an activity threshold.
    /// @return ineligible Chain A with its pool swapped for the new one.
    function _deployIneligiblePool() internal returns (ChainContext memory ineligible) {
        ineligible = _newPoolOnChainA();
        _seedPool(ineligible, TickMath.getSqrtPriceAtTick(POOL_START_TICK), SEED_AMOUNT0, SEED_AMOUNT1);
    }

    // -----------------------------------------------------------------
    // Traders, requests, and fee legs
    // -----------------------------------------------------------------

    /// @notice A funded contract account that swaps as its own account-session principal.
    function _newTrader() internal returns (AtomicSessionAccount trader) {
        trader = new AtomicSessionAccount();
        for (uint256 i = 0; i < traderTokens.length; i++) {
            traderTokens[i].mint(address(trader), TRADER_FUNDING);
            trader.approveToken(address(traderTokens[i]), address(integrator), type(uint256).max);
        }
    }

    function _params(bool zeroForOne, bool exactIn, uint256 amount) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
    }

    /// @notice Registers exactly one pool leg, so that a swap in the `zeroForOne` direction is charged its
    ///         protocol fee on the `feeOnInput` side. A swap in the other direction is charged on the opposite
    ///         side of the same registered leg.
    function _configureFeeSide(ChainContext memory chain, bool zeroForOne, bool feeOnInput) internal {
        bool registerToken0 = zeroForOne == feeOnInput;
        _setFeeLegSupported(chain, chain.key.currency0, registerToken0);
        _setFeeLegSupported(chain, chain.key.currency1, !registerToken0);
    }

    /// @dev Changes one leg's protocol-fee currency flag while keeping the cross-contract invariant: a
    ///      currency can be unregistered only after its Registry threshold is zero, and a re-registered
    ///      currency gets its configured threshold back. A leg that stays registered keeps its threshold as
    ///      is, so a test that opted a currency out with a zero threshold is not overridden.
    function _setFeeLegSupported(ChainContext memory chain, Currency currency, bool supported) internal {
        address token = Currency.unwrap(currency);
        if (!supported) {
            if (chain.registry.activityThreshold(token) != 0) {
                chain.registry.setActivityThreshold(token, 0);
            }
            if (chain.hook.supportedProtocolFeeCurrencies(token)) {
                chain.hook.setProtocolFeeCurrency(currency, false);
            }
            return;
        }
        if (!chain.hook.supportedProtocolFeeCurrencies(token)) {
            chain.hook.setProtocolFeeCurrency(currency, true);
            chain.registry.setActivityThreshold(token, ACTIVITY_THRESHOLD);
        }
    }

    /// @notice Simulates the legacy misconfiguration of a PT/POL pool, where both legs are unregistered while
    ///         the Registry still holds referral thresholds: the fee is taken on the input leg, and any
    ///         referral amount in that currency fails closed at settlement.
    /// @dev The normal setters reject this state (`setProtocolFeeCurrency(currency, false)` reverts while
    ///      `activityThreshold(currency)` is non-zero), so the hook's supported-currency mapping is written
    ///      directly in its ERC-7201 namespace. The Registry thresholds stay untouched.
    function _registerNoLeg(ChainContext memory chain) internal {
        _writeSupportedFeeCurrency(chain.hook, chain.key.currency0, false);
        _writeSupportedFeeCurrency(chain.hook, chain.key.currency1, false);
    }

    /// @dev Writes `supportedProtocolFeeCurrencies[currency]` directly in the hook's ERC-7201 storage.
    function _writeSupportedFeeCurrency(MemeverseUniswapHookUpgradeable hook_, Currency currency, bool supported)
        private
    {
        bytes32 slot = keccak256(
            abi.encode(Currency.unwrap(currency), bytes32(uint256(HOOK_SLOT) + OFF_SUPPORTED_FEE_CURRENCIES))
        );
        _writeSlot(address(hook_), slot, bytes32(uint256(supported ? 1 : 0)));
    }

    function _feeOnInput(ChainContext memory chain, bool zeroForOne) internal view returns (bool) {
        (Currency currencyIn, Currency currencyOut) = _swapCurrencies(chain.key, zeroForOne);
        return chain.hook.supportedProtocolFeeCurrencies(Currency.unwrap(currencyIn))
            || !chain.hook.supportedProtocolFeeCurrencies(Currency.unwrap(currencyOut));
    }

    function _feeCurrency(ChainContext memory chain, bool zeroForOne) internal view returns (Currency) {
        (Currency currencyIn, Currency currencyOut) = _swapCurrencies(chain.key, zeroForOne);
        return _feeOnInput(chain, zeroForOne) ? currencyIn : currencyOut;
    }

    /// @notice The active liquidity and the price of the chain's pool right now.
    function _poolState(ChainContext memory chain) internal view returns (uint128 liquidity, uint160 sqrtPriceX96) {
        liquidity = manager.getLiquidity(chain.poolId);
        (sqrtPriceX96,,,) = manager.getSlot0(chain.poolId);
    }

    /// @dev Input and output leg of a direction. Same rule as `SwapFeeMath.swapCurrencies`, spelled out
    ///      because that function only accepts a calldata key and the chain's key lives in memory.
    function _swapCurrencies(PoolKey memory key, bool zeroForOne)
        private
        pure
        returns (Currency currencyIn, Currency currencyOut)
    {
        return zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
    }

    /// @notice The referrer sets its own discount, as the Registry's `setReferrerDiscountBps` requires.
    function _setDiscount(address referrer, uint16 discountBps) internal {
        vm.prank(referrer);
        chainA.registry.setReferrerDiscountBps(discountBps);
    }

    /// @notice Binds `trader` to `referrer` the way a user does: by carrying the referrer on its first swap.
    function _bindByFirstSwap(ChainContext memory chain, AtomicSessionAccount trader, address referrer) internal {
        _swapAndMeasure(chain, trader, _params(true, true, SWAP_AMOUNT), abi.encodePacked(referrer), referrer);
        _assertBound(chain, address(trader), referrer, uint64(block.timestamp));
    }

    // -----------------------------------------------------------------
    // Swaps and quotes
    // -----------------------------------------------------------------

    /// @notice One Registry call a swap is expected to make.
    struct RegistryCallExpectation {
        bytes data;
    }

    /// @notice The swap makes a Registry call with this calldata.
    function _once(bytes memory data) internal pure returns (RegistryCallExpectation memory) {
        return RegistryCallExpectation({data: data});
    }

    /// @notice A one-entry expectation list.
    function _only(RegistryCallExpectation memory expectation)
        internal
        pure
        returns (RegistryCallExpectation[] memory expectations)
    {
        expectations = new RegistryCallExpectation[](1);
        expectations[0] = expectation;
    }

    /// @notice Runs one public swap from `trader`'s own account session and records what it moved and logged.
    function _swapAndMeasure(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        SwapParams memory params,
        bytes memory hookData,
        address referrer
    ) internal returns (Outcome memory outcome) {
        RegistryCallExpectation[] memory noExpectations = new RegistryCallExpectation[](0);
        return _swapAndMeasure(chain, trader, params, hookData, referrer, noExpectations);
    }

    /// @notice Same swap, also asserting the Registry calls the hook makes while settling it.
    /// @dev The expectations are armed right before the swap, so the swap is the call they are checked against
    ///      and not the balance and custody reads taken above it.
    function _swapAndMeasure(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        SwapParams memory params,
        bytes memory hookData,
        address referrer,
        RegistryCallExpectation[] memory registryCalls
    ) internal returns (Outcome memory outcome) {
        Outcome memory before_ = _balancesBefore(chain, params.zeroForOne, address(trader), referrer);

        vm.recordLogs();
        for (uint256 i = 0; i < registryCalls.length; i++) {
            vm.expectCall(chain.registryProxy, registryCalls[i].data);
        }
        trader.executeSession(
            chain.hook,
            address(integrator),
            abi.encodeCall(RealV4SwapIntegrator.swap, (chain.key, params, address(trader), hookData))
        );
        before_.logs = vm.getRecordedLogs();
        outcome = _balancesAfter(chain, params.zeroForOne, address(trader), referrer, before_);
        outcome.logs = before_.logs;
        _readSettlementEvents(chain, outcome.logs, outcome);
    }

    /// @notice The input and output leg of a direction on the chain's own pool. The chains and the extra pools
    ///         do not all trade the same tokens.
    function _legs(ChainContext memory chain, bool zeroForOne)
        private
        pure
        returns (MockERC20 tokenIn, MockERC20 tokenOut)
    {
        (Currency currencyIn, Currency currencyOut) = _swapCurrencies(chain.key, zeroForOne);
        tokenIn = MockERC20(Currency.unwrap(currencyIn));
        tokenOut = MockERC20(Currency.unwrap(currencyOut));
    }

    /// @notice Balances and counters as they stand before a swap. The `Outcome` fields hold the "before" side
    ///         of each difference; `logs` stays empty here.
    function _balancesBefore(ChainContext memory chain, bool zeroForOne, address trader, address referrer)
        internal
        view
        returns (Outcome memory before_)
    {
        (MockERC20 tokenIn, MockERC20 tokenOut) = _legs(chain, zeroForOne);
        Currency feeCurrency = _feeCurrency(chain, zeroForOne);
        before_.feeCurrency = Currency.unwrap(feeCurrency);
        before_.traderInputPaid = tokenIn.balanceOf(trader);
        before_.traderOutputReceived = tokenOut.balanceOf(trader);
        before_.poolInputReceived = tokenIn.balanceOf(address(manager));
        before_.treasuryDelta = MockERC20(before_.feeCurrency).balanceOf(treasury);
        before_.custodyAfter = chain.hook.rebateCustodyOf(feeCurrency);
        before_.pendingDelta = referrer == address(0) ? 0 : chain.registry.pendingRebate(referrer, before_.feeCurrency);
    }

    /// @notice What the swap moved and changed, as differences against the balances taken before it.
    function _balancesAfter(
        ChainContext memory chain,
        bool zeroForOne,
        address trader,
        address referrer,
        Outcome memory before_
    ) internal view returns (Outcome memory outcome) {
        (MockERC20 tokenIn, MockERC20 tokenOut) = _legs(chain, zeroForOne);
        outcome.feeCurrency = before_.feeCurrency;
        outcome.traderInputPaid = before_.traderInputPaid - tokenIn.balanceOf(trader);
        outcome.traderOutputReceived = tokenOut.balanceOf(trader) - before_.traderOutputReceived;
        outcome.poolInputReceived = tokenIn.balanceOf(address(manager)) - before_.poolInputReceived;
        outcome.treasuryDelta = MockERC20(outcome.feeCurrency).balanceOf(treasury) - before_.treasuryDelta;
        outcome.custodyAfter = chain.hook.rebateCustodyOf(Currency.wrap(outcome.feeCurrency));
        outcome.custodyDelta = outcome.custodyAfter - before_.custodyAfter;
        outcome.pendingDelta = chain.registry.pendingRebate(referrer, outcome.feeCurrency) - before_.pendingDelta;
    }

    /// @dev The two referral amounts are read from the Registry's own events and the treasury receipt from the
    ///      hook's, so the expectations never depend on how the amounts were computed.
    function _readSettlementEvents(ChainContext memory chain, Vm.Log[] memory logs, Outcome memory outcome)
        internal
        pure
    {
        (Vm.Log memory log, uint256 count) =
            _findLog(logs, chain.registryProxy, IMemeverseReferralRegistry.ReferralRebateAccrued.selector);
        assertLe(count, 1, "at most one rebate accrual per swap");
        if (count != 0) outcome.rebate = abi.decode(log.data, (uint256));

        (log, count) = _findLog(logs, chain.registryProxy, IMemeverseReferralRegistry.RefereeDiscountApplied.selector);
        assertLe(count, 1, "at most one discount event per swap");
        if (count != 0) (outcome.discount, outcome.discountTier) = abi.decode(log.data, (uint256, uint8));

        (log, count) = _findLog(logs, address(chain.hook), IMemeverseUniswapHook.ProtocolFeeCollected.selector);
        assertLe(count, 1, "at most one ProtocolFeeCollected per swap");
        // A zero protocol fee is not logged: the event amount then counts as zero.
        if (count != 0) outcome.treasuryEvent = abi.decode(log.data, (uint256));

        (log, count) = _findLog(logs, address(chain.hook), IMemeverseUniswapHook.LPFeeCollected.selector);
        outcome.lpFeeCollectedCount = count;
        if (count != 0) (outcome.lpFeeCollected,) = abi.decode(log.data, (uint256, uint256));
    }

    /// @notice External swap runner: lets a test catch a swap revert. Not a test.
    function swapAndBubble(
        ChainContext calldata chain,
        AtomicSessionAccount trader,
        SwapParams calldata params,
        bytes calldata hookData
    ) external {
        trader.executeSession(
            chain.hook,
            address(integrator),
            abi.encodeCall(RealV4SwapIntegrator.swap, (chain.key, params, address(trader), hookData))
        );
    }

    /// @notice Runs a swap that must revert and returns the hook callback's own revert: its error selector, the
    ///         word behind it when the error has an argument, and the callback it came from.
    /// @dev v4 wraps a hook callback's revert. The catch body only hands the wrapper out: cheatcodes are
    ///      not allowed there, so it is decoded here, in the test frame.
    function _swapRevertReason(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        SwapParams memory params,
        bytes memory hookData
    ) internal returns (bytes4 reason, bytes4 callback, bytes32 firstArgument) {
        bytes memory wrapped;
        // The catch body only hands the wrapper out; see the dev note above.
        try this.swapAndBubble(chain, trader, params, hookData) {
            revert("expected the swap to revert");
        } catch (bytes memory caught) {
            wrapped = caught;
        }
        assertEq(bytes4(wrapped), CustomRevert.WrappedError.selector, "the hook revert is wrapped by v4");
        // v4 writes the wrapper by hand: the hook address, the callback selector, then the hook's own revert
        // data behind an offset. The words are read at those positions. Behind a 4-byte selector an argument
        // straddles two words: the first 28 bytes of it sit in the selector's word, the last 4 in the next one.
        address target;
        uint256 reasonOffset;
        uint256 reasonLength;
        uint256 reasonLengthPosition;
        assembly ("memory-safe") {
            target := mload(add(wrapped, 0x24))
            callback := mload(add(wrapped, 0x44))
            reasonOffset := mload(add(wrapped, 0x64))
            reasonLengthPosition := add(0x24, reasonOffset)
            reasonLength := mload(add(wrapped, reasonLengthPosition))
            let head := mload(add(wrapped, add(reasonLengthPosition, 0x20)))
            let tail := mload(add(wrapped, add(reasonLengthPosition, 0x40)))
            reason := and(head, 0xffffffff00000000000000000000000000000000000000000000000000000000)
            firstArgument := or(shl(32, head), shr(224, tail))
        }
        assertEq(target, address(chain.hook), "the revert was raised by the hook");
        assertGe(reasonLength, 4, "the hook reverted with an error selector");
    }

    /// @notice The undiscounted swap for `trader`, straight from the hook's fee bridge.
    function _plainSwap(ChainContext memory chain, SwapParams memory params, address trader)
        internal
        returns (PlainSwap memory plain)
    {
        plain.protocolFeeOnInput = _feeOnInput(chain, params.zeroForOne);
        (uint160 preSqrtPriceX96,,,) = manager.getSlot0(chain.poolId);
        plain.preSqrtPriceX96 = preSqrtPriceX96;
        plain.liquidity = manager.getLiquidity(chain.poolId);
        IDynamicFeeFacet.PreparedSwapFee memory feeQuote = chain.hook
            .quoteSwapFeeWithContext(
                chain.poolId, params, trader, preSqrtPriceX96, plain.liquidity, plain.protocolFeeOnInput
            );

        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeQuote.feeBps);
        OrdinarySwapMath.SettlementPlan memory plan =
            OrdinarySwapMath.deriveSettlementPlan(params.amountSpecified, plain.protocolFeeOnInput, feeSplit);
        // An exact-out request's core input is the one its gross input uniquely represents.
        uint256 inputSurvivalBps =
            FeeMath.BPS_BASE - (plain.protocolFeeOnInput ? feeSplit.totalFeeBps : feeSplit.lpFeeBps);
        plain.coreInput = params.amountSpecified < 0
            ? plan.coreInputTarget
            : FullMath.mulDiv(feeQuote.estimatedInputAmount, inputSurvivalBps, FeeMath.BPS_BASE);

        OrdinarySwapMath.FinalSettlement memory settlement = OrdinarySwapMath.deriveFinalSettlement(
            params.amountSpecified,
            plain.protocolFeeOnInput,
            feeSplit,
            plan,
            OrdinarySwapMath.CurveResult({
                coreInput: plain.coreInput, coreGrossOutput: feeQuote.estimatedGrossOutputAmount, postSqrtPriceX96: 0
            })
        );
        plain.feeBps = feeQuote.feeBps;
        plain.userInput = settlement.userInput;
        plain.userNetOutput = settlement.userNetOutput;
        plain.lpFee = settlement.lpFee;
        plain.grossProtocolFee = settlement.protocolFee;
    }

    function _quote(ChainContext memory chain, SwapParams memory params, address trader, address referrerHint)
        internal
        view
        returns (IMemeverseUniswapHook.SwapQuote memory quote)
    {
        quote = lens.quoteSwapWithReferrer(chain.hook, chain.key, params, trader, referrerHint);
    }

    /// @notice Runs a trader's first swap carrying `hint`, then checks the settled swap, and a quote taken
    ///         right before it, against the live terms of the referrer the hint leaves bound. A zero `referrer`
    ///         means the swap must carry no referral economics at all.
    /// @dev The terms are read after the swap, so this suits a swap that does not move its referrer's tier.
    function _checkedFirstSwap(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        address hint,
        address referrer,
        SwapParams memory params
    ) internal returns (Outcome memory outcome) {
        PlainSwap memory plain = _plainSwap(chain, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chain, params, address(trader), hint);
        outcome = _swapAndMeasure(chain, trader, params, abi.encodePacked(hint), referrer);
        _assertSettledWith(chain, outcome, plain, referrer, params, quote);
    }

    /// @notice Same for a later swap of a trader whose binding is already settled, with no referrer in the hook
    ///         data.
    function _checkedLaterSwap(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        address referrer,
        SwapParams memory params
    ) internal returns (Outcome memory outcome) {
        PlainSwap memory plain = _plainSwap(chain, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chain, params, address(trader), address(0));
        outcome = _swapAndMeasure(chain, trader, params, "", referrer);
        _assertSettledWith(chain, outcome, plain, referrer, params, quote);
    }

    /// @dev One place that knows what a settled swap and its quote must show: the live terms of `referrer`, or
    ///      nothing at all for the zero referrer.
    function _assertSettledWith(
        ChainContext memory chain,
        Outcome memory outcome,
        PlainSwap memory plain,
        address referrer,
        SwapParams memory params,
        IMemeverseUniswapHook.SwapQuote memory quote
    ) internal view {
        if (referrer == address(0)) {
            _assertUnreferredSettlement(chain, params, outcome, plain);
            _assertQuoteIsPlain(quote, plain);
            return;
        }
        _assertSettlementAtLiveTerms(chain, outcome, plain, referrer, params);
        _assertQuoteSettled(chain, params, quote, outcome, plain);
    }

    // -----------------------------------------------------------------
    // Assertions
    // -----------------------------------------------------------------

    /// @notice Fails if the PoolManager would run the core swap of `params` as more than one curve step.
    /// @dev The fee bridge, and with it the Lens, replays a swap as ONE `computeSwapStep`. The core steps to
    ///      the next initialized tick within the current bitmap word, or to that word's edge when there is
    ///      none, so a swap that leaves its word is computed in two steps and differs from the quote by
    ///      rounding dust. Every test but the word-edge ones keeps its pools inside one word; this makes a
    ///      violation loud instead of a mysterious wei.
    function _assertSingleStep(
        ChainContext memory chain,
        SwapParams memory params,
        PlainSwap memory plain,
        uint256 discount
    ) internal view {
        if (params.amountSpecified == 0) return;
        assertEq(
            _coreStepCount(chain, params, _coreAmount(params, plain, discount)),
            1,
            "single-step pool state: the swap stays inside one tick-bitmap word"
        );
    }

    /// @dev The amount the core swap itself is given: the core input, negative, for an exact-in request, where
    ///      a fee-on-input discount rides the core input; the undiscounted core output target, positive, for an
    ///      exact-out one. A fee-on-output discount asks the core for less than that target, but the undiscounted
    ///      target is replayed in one step as well, to price the LP fee, and its price path contains the shorter
    ///      one, so guarding it guards both.
    function _coreAmount(SwapParams memory params, PlainSwap memory plain, uint256 discount)
        internal
        pure
        returns (int256)
    {
        if (params.amountSpecified < 0) {
            return -int256(plain.coreInput + (plain.protocolFeeOnInput ? discount : 0));
        }
        return int256(plain.protocolFeeOnInput ? plain.userNetOutput : plain.userNetOutput + plain.grossProtocolFee);
    }

    /// @notice How many curve steps the PoolManager takes for the core swap of `params` from the pool's current
    ///         state, replayed with the core's own stepping rule at zero pool fee. Steps that move nothing do
    ///         not count: a swap that starts exactly on a word edge takes one such step first.
    /// @dev `coreAmount` is negative for an exact-in core input and positive for an exact-out core output.
    function _coreStepCount(ChainContext memory chain, SwapParams memory params, int256 coreAmount)
        internal
        view
        returns (uint256 steps)
    {
        return CoreSwapStepper.countSteps(manager, chain.poolId, chain.key.tickSpacing, params, coreAmount);
    }

    /// @notice The live referral terms of `referrer`: its tier, and the two shares of `grossProtocolFee`.
    function _expectedSplit(ChainContext memory chain, address referrer, uint256 grossProtocolFee)
        internal
        view
        returns (uint8 tier, uint256 rebate, uint256 discount)
    {
        tier = chain.registry.referrerTier(referrer);
        (uint16 rebateBps, uint16 discountBps) = tier.splitBps(chain.registry.referralSettings(referrer));
        rebate = grossProtocolFee.shareOfFee(rebateBps);
        discount = grossProtocolFee.shareOfFee(discountBps);
    }

    /// @notice Checks one swap that earned referral economics against the undiscounted swap, the Registry's
    ///         terms, and the conservation of the gross protocol fee.
    /// @param tier Tier the swap must have settled at.
    function _assertSettlement(
        ChainContext memory chain,
        Outcome memory outcome,
        PlainSwap memory plain,
        uint8 tier,
        uint256 expectedRebate,
        uint256 expectedDiscount,
        SwapParams memory params
    ) internal view {
        _assertSingleStep(chain, params, plain, expectedDiscount);
        // Registry accounting and the hook's fund flow.
        assertEq(outcome.rebate, expectedRebate, "rebate accrued");
        assertEq(outcome.discount, expectedDiscount, "discount applied");
        // The discount event is logged for a non-zero discount only, so it names the tier only then.
        assertEq(uint256(outcome.discountTier), expectedDiscount == 0 ? 0 : uint256(tier));
        assertGt(expectedRebate + expectedDiscount, 0, "the swap must carry referral economics");
        assertEq(outcome.custodyDelta, expectedRebate, "the rebate is taken into the hook custody");
        assertEq(outcome.pendingDelta, expectedRebate, "the rebate is credited to the referrer's pending balance");
        assertEq(
            outcome.treasuryDelta,
            plain.grossProtocolFee - expectedRebate - expectedDiscount,
            "treasury = P - rebate - discount"
        );
        assertEq(outcome.treasuryEvent, outcome.treasuryDelta, "ProtocolFeeCollected.amount is the receipt");
        assertEq(
            outcome.treasuryDelta + expectedRebate + expectedDiscount,
            plain.grossProtocolFee,
            "treasury + rebate + discount = P"
        );
        assertGe(
            MockERC20(outcome.feeCurrency).balanceOf(address(chain.hook)),
            outcome.custodyAfter,
            "the custody is backed by tokens the hook holds"
        );
        assertEq(outcome.lpFeeCollected, plain.lpFee, "the LP fee is the undiscounted one");
        assertEq(outcome.lpFeeCollectedCount, 1, "LPFeeCollected logged once");

        // Where the discount lands: on the trader's side. The core swap itself changes only where the discount
        // rides the trader's input (exact-in, fee on the input) or lowers the output the pool is asked for
        // (exact-out, fee on the output).
        if (params.amountSpecified < 0) {
            assertEq(outcome.traderInputPaid, plain.userInput, "an exact-in request pays its gross input");
            if (plain.protocolFeeOnInput) {
                assertEq(
                    outcome.poolInputReceived, plain.coreInput + expectedDiscount, "the discount rides the core input"
                );
                if (expectedDiscount == 0) {
                    assertEq(outcome.traderOutputReceived, plain.userNetOutput, "no discount: the plain output");
                } else {
                    assertGt(outcome.traderOutputReceived, plain.userNetOutput, "the larger core input buys more");
                }
            } else {
                assertEq(outcome.poolInputReceived, plain.coreInput, "the core swap is the undiscounted one");
                assertEq(
                    outcome.traderOutputReceived,
                    plain.userNetOutput + expectedDiscount,
                    "the net output grows by the discount"
                );
            }
        } else if (expectedDiscount != 0 && !plain.protocolFeeOnInput) {
            // Fee on the output, with a discount: the pool fills the undiscounted target less the discount. The
            // trader receives the output it asked for and pays the reduced core input plus the undiscounted LP
            // fee, so what it saves is the core input of the output the hook no longer reserves.
            uint256 undiscountedTarget = plain.userNetOutput + plain.grossProtocolFee;
            uint256 discountedTarget = undiscountedTarget - expectedDiscount;
            uint256 undiscountedCoreInput =
                _coreInputForExactOut(plain.liquidity, plain.preSqrtPriceX96, params.zeroForOne, undiscountedTarget);
            uint256 discountedCoreInput =
                _coreInputForExactOut(plain.liquidity, plain.preSqrtPriceX96, params.zeroForOne, discountedTarget);
            assertEq(plain.coreInput, undiscountedCoreInput, "the undiscounted core input is the one off the curve");
            assertEq(outcome.poolInputReceived, discountedCoreInput, "the core fills the discounted target");
            assertEq(outcome.traderOutputReceived, plain.userNetOutput, "an exact-out request gets its net output");
            assertEq(
                outcome.traderInputPaid,
                discountedCoreInput + plain.lpFee,
                "the reduced core input plus the undiscounted LP fee"
            );
            assertEq(
                plain.userInput - outcome.traderInputPaid,
                undiscountedCoreInput - discountedCoreInput,
                "input saved = core input of the undiscounted target - core input of the discounted target"
            );
        } else {
            assertEq(outcome.poolInputReceived, plain.coreInput, "the core swap is the undiscounted one");
            assertEq(outcome.traderOutputReceived, plain.userNetOutput, "an exact-out request gets its net output");
            assertEq(
                outcome.traderInputPaid,
                plain.userInput - (plain.protocolFeeOnInput ? expectedDiscount : 0),
                "only a fee-on-input discount reduces the input"
            );
        }
    }

    /// @dev Core input the pool needs to deliver `coreOutputTarget` from `preSqrtPriceX96`, replayed with v4's
    ///      own swap step toward the full-range endpoint. Independent of the settlement math under test.
    function _coreInputForExactOut(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint256 coreOutputTarget
    ) internal pure returns (uint256 coreInput) {
        uint160 fullRangeEnd = TickMath.getSqrtPriceAtTick(
            zeroForOne ? MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK : MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK
        );
        (, coreInput,,) =
            SwapMath.computeSwapStep(preSqrtPriceX96, fullRangeEnd, liquidity, int256(coreOutputTarget), 0);
    }

    /// @notice Checks one swap of a bound referee against the Registry's live terms for `referrer`.
    function _assertSettlementAtLiveTerms(
        ChainContext memory chain,
        Outcome memory outcome,
        PlainSwap memory plain,
        address referrer,
        SwapParams memory params
    ) internal view {
        (uint8 tier, uint256 rebate, uint256 discount) = _expectedSplit(chain, referrer, plain.grossProtocolFee);
        _assertSettlement(chain, outcome, plain, tier, rebate, discount, params);
    }

    /// @notice Checks one swap that earns no referral economics: the whole gross protocol fee is the treasury's.
    function _assertUnreferredSettlement(
        ChainContext memory chain,
        SwapParams memory params,
        Outcome memory outcome,
        PlainSwap memory plain
    ) internal view {
        _assertSingleStep(chain, params, plain, 0);
        assertEq(outcome.rebate, 0, "no rebate");
        assertEq(outcome.discount, 0, "no discount");
        assertEq(outcome.custodyDelta, 0, "no custody");
        assertEq(outcome.treasuryDelta, plain.grossProtocolFee, "the whole P reaches the treasury");
        assertEq(outcome.treasuryEvent, outcome.treasuryDelta, "ProtocolFeeCollected.amount is the receipt");
        assertEq(outcome.traderInputPaid, plain.userInput, "the trader pays the undiscounted input");
        assertEq(outcome.traderOutputReceived, plain.userNetOutput, "the trader gets the undiscounted output");
        assertEq(outcome.poolInputReceived, plain.coreInput, "the core swap is the undiscounted one");
        assertEq(outcome.lpFeeCollected, plain.lpFee, "the LP fee is the undiscounted one");
    }

    /// @notice Checks a Lens quote against the swap it previewed once that swap settled: wei for wei.
    function _assertQuoteSettled(
        ChainContext memory chain,
        SwapParams memory params,
        IMemeverseUniswapHook.SwapQuote memory quote,
        Outcome memory outcome,
        PlainSwap memory plain
    ) internal view {
        _assertSingleStep(chain, params, plain, quote.referralDiscountAmount);
        assertEq(quote.feeBps, plain.feeBps, "quote fee");
        assertEq(quote.protocolFeeOnInput, plain.protocolFeeOnInput, "quote fee side");
        assertEq(quote.referralRebateAmount, outcome.rebate, "quote rebate = accrued rebate");
        assertEq(quote.referralDiscountAmount, outcome.discount, "quote discount = applied discount");
        assertEq(quote.estimatedUserInputAmount, outcome.traderInputPaid, "quote input = paid input");
        assertEq(quote.estimatedUserOutputAmount, outcome.traderOutputReceived, "quote output = received output");
        assertEq(quote.estimatedLpFeeAmount, plain.lpFee, "quote LP fee");
        assertEq(
            quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount,
            plain.grossProtocolFee,
            "estimated protocol fee + discount = P"
        );
        assertEq(
            quote.estimatedProtocolFeeAmount - quote.referralRebateAmount,
            outcome.treasuryDelta,
            "treasury receipt = estimated protocol fee - rebate"
        );
        if (quote.protocolFeeOnInput) {
            // Protocol fee and LP fee share the input leg, so they add up to the trader's whole input fee.
            assertEq(
                quote.estimatedLpFeeAmount + quote.estimatedProtocolFeeAmount,
                outcome.traderInputPaid - outcome.poolInputReceived,
                "on the input side, LP fee + protocol fee is the whole input fee"
            );
        }
    }

    /// @notice Checks a Lens quote against the undiscounted swap: no referral economics at all.
    function _assertQuoteIsPlain(IMemeverseUniswapHook.SwapQuote memory quote, PlainSwap memory plain) internal pure {
        assertEq(quote.feeBps, plain.feeBps, "quote fee");
        assertEq(quote.protocolFeeOnInput, plain.protocolFeeOnInput, "quote fee side");
        assertEq(quote.estimatedUserInputAmount, plain.userInput, "quote input = undiscounted input");
        assertEq(quote.estimatedUserOutputAmount, plain.userNetOutput, "quote output = undiscounted output");
        assertEq(quote.estimatedLpFeeAmount, plain.lpFee, "quote LP fee = undiscounted LP fee");
        assertEq(quote.estimatedProtocolFeeAmount, plain.grossProtocolFee, "quote protocol fee = P");
        assertEq(quote.referralRebateAmount, 0, "no quoted rebate");
        assertEq(quote.referralDiscountAmount, 0, "no quoted discount");
    }

    /// @notice Checks that two quotes agree field by field.
    function _assertQuotesEqual(
        IMemeverseUniswapHook.SwapQuote memory quote,
        IMemeverseUniswapHook.SwapQuote memory other
    ) internal pure {
        assertEq(quote.feeBps, other.feeBps, "feeBps");
        assertEq(quote.protocolFeeOnInput, other.protocolFeeOnInput, "protocolFeeOnInput");
        assertEq(quote.estimatedUserInputAmount, other.estimatedUserInputAmount, "estimatedUserInputAmount");
        assertEq(quote.estimatedUserOutputAmount, other.estimatedUserOutputAmount, "estimatedUserOutputAmount");
        assertEq(quote.estimatedLpFeeAmount, other.estimatedLpFeeAmount, "estimatedLpFeeAmount");
        assertEq(quote.estimatedProtocolFeeAmount, other.estimatedProtocolFeeAmount, "estimatedProtocolFeeAmount");
        assertEq(quote.referralRebateAmount, other.referralRebateAmount, "referralRebateAmount");
        assertEq(quote.referralDiscountAmount, other.referralDiscountAmount, "referralDiscountAmount");
    }

    /// @notice Checks the binding a chain holds for `referee`, and the hook's cache of it.
    function _assertBound(ChainContext memory chain, address referee, address referrer, uint64 firstTradeAt)
        internal
        view
    {
        IMemeverseReferralRegistry.Binding memory binding = chain.registry.bindingOf(referee);
        assertEq(binding.referrer, referrer, "binding referrer");
        assertEq(binding.firstTradeAt, firstTradeAt, "trade clock");
        assertEq(chain.registry.referrerOf(referee), referrer, "referrerOf");
        assertEq(chain.registry.hasTraded(referee), firstTradeAt != 0, "hasTraded");

        (address cached, uint64 cachedFirstTradeAt, bool resolved) = chain.hook.referralCacheOf(referee);
        assertEq(cached, referrer, "hook cache referrer");
        assertEq(cachedFirstTradeAt, firstTradeAt, "hook cache clock");
        assertTrue(resolved, "hook cache resolved");
    }

    /// @notice Whether the swap logged an event with `topic0` from the chain's Registry.
    function _found(Outcome memory outcome, ChainContext memory chain, bytes32 topic0) internal pure returns (bool) {
        (, uint256 count) = _findLog(outcome.logs, chain.registryProxy, topic0);
        return count != 0;
    }

    function _assertNoReferralEvents(Outcome memory outcome, ChainContext memory chain) internal pure {
        assertFalse(
            _found(outcome, chain, IMemeverseReferralRegistry.ReferralRebateAccrued.selector), "no rebate event"
        );
        assertFalse(
            _found(outcome, chain, IMemeverseReferralRegistry.RefereeDiscountApplied.selector), "no discount event"
        );
    }

    /// @notice Checks that a swap rewrote nothing of the referee's binding.
    function _assertNoBindingWrite(Outcome memory outcome, ChainContext memory chain) internal pure {
        assertFalse(
            _found(outcome, chain, IMemeverseReferralRegistry.ReferralBound.selector), "no ReferralBound logged"
        );
    }

    /// @notice Position of the first log `emitter` wrote with `topic0`; `type(uint256).max` when there is none.
    function _firstLogIndex(Vm.Log[] memory logs, address emitter, bytes32 topic0)
        internal
        pure
        returns (uint256 index)
    {
        index = type(uint256).max;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) {
                return i;
            }
        }
    }

    function _findLog(Vm.Log[] memory logs, address emitter, bytes32 topic0)
        internal
        pure
        returns (Vm.Log memory log, uint256 count)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) {
                if (count == 0) log = logs[i];
                count++;
            }
        }
    }
}

/// @title CoreSwapStepper
/// @notice Replays a core swap the way the PoolManager executes it and counts its curve steps.
/// @dev The fee bridge, and with it the Lens, replays a swap as ONE `computeSwapStep`. The core steps to the
///      next initialized tick within the current bitmap word, or to the edge of that word when there is none,
///      so a swap that leaves its word is computed in two steps and rounds differently from the quote. Tests
///      that compare a quote with execution wei for wei use this to prove the core ran one step.
///      Only for a pool that holds full-range liquidity: liquidity is read once, and a step may not end on an
///      initialized tick.
library CoreSwapStepper {
    using StateLibrary for IPoolManager;

    /// @notice Number of steps that move anything, from the pool's current state.
    /// @dev `coreAmount` is negative for an exact-in core input and positive for an exact-out core output. The
    ///      pool fee is zero, as in the hook's pools, where the hook takes the fees itself. A step that starts
    ///      exactly on a word edge moves nothing first and does not count.
    function countSteps(
        IPoolManager manager,
        PoolId poolId,
        int24 tickSpacing,
        SwapParams memory params,
        int256 coreAmount
    ) internal view returns (uint256 steps) {
        (uint160 sqrtPriceX96, int24 tick,,) = manager.getSlot0(poolId);
        uint128 liquidity = manager.getLiquidity(poolId);
        int256 remaining = coreAmount;
        while (remaining != 0 && sqrtPriceX96 != params.sqrtPriceLimitX96) {
            (int24 tickNext, bool initialized) = _nextTick(manager, poolId, tickSpacing, tick, params.zeroForOne);
            require(!initialized, "full-range liquidity only: a step never ends on an initialized tick");
            if (tickNext <= TickMath.MIN_TICK) tickNext = TickMath.MIN_TICK;
            if (tickNext >= TickMath.MAX_TICK) tickNext = TickMath.MAX_TICK;
            uint160 sqrtPriceNextX96 = TickMath.getSqrtPriceAtTick(tickNext);
            (uint160 nextPrice, uint256 amountIn, uint256 amountOut,) = SwapMath.computeSwapStep(
                sqrtPriceX96,
                SwapMath.getSqrtPriceTarget(params.zeroForOne, sqrtPriceNextX96, params.sqrtPriceLimitX96),
                liquidity,
                remaining,
                0
            );
            if (amountIn != 0 || amountOut != 0) steps++;
            // The core's tick bookkeeping: landing on the target price pre-skips the tick for the next step.
            if (nextPrice == sqrtPriceNextX96) {
                tick = params.zeroForOne ? tickNext - 1 : tickNext;
            } else if (nextPrice != sqrtPriceX96) {
                tick = TickMath.getTickAtSqrtPrice(nextPrice);
            }
            sqrtPriceX96 = nextPrice;
            remaining = coreAmount < 0 ? remaining + int256(amountIn) : remaining - int256(amountOut);
        }
    }

    /// @dev The core's rule for a step's target tick, on the bitmap word read through the PoolManager: the
    ///      next initialized tick within the word, or the edge of the word when there is none.
    function _nextTick(IPoolManager manager, PoolId poolId, int24 tickSpacing, int24 tick, bool zeroForOne)
        private
        view
        returns (int24 next, bool initialized)
    {
        unchecked {
            int24 compressed = TickBitmap.compress(tick, tickSpacing);
            (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
            uint256 masked;
            if (zeroForOne) {
                // All the initialized ticks at or to the right of the current one, in this word.
                masked =
                    manager.getTickBitmap(poolId, wordPos) & (type(uint256).max >> (uint256(type(uint8).max) - bitPos));
                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * tickSpacing
                    : (compressed - int24(uint24(bitPos))) * tickSpacing;
            } else {
                // The current tick's own bit does not matter: start from the word of the next tick.
                (wordPos, bitPos) = TickBitmap.position(++compressed);
                masked = manager.getTickBitmap(poolId, wordPos) & ~((1 << bitPos) - 1);
                initialized = masked != 0;
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * tickSpacing
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * tickSpacing;
            }
        }
    }
}

/// @title ReferralEndToEndTest
/// @notice The referral service end to end on its real parts: the production Registry behind its UUPS proxy,
///         the production hook behind its flag-address proxy, and the real v4 PoolManager.
/// @dev Inherits the deployment and measurement helpers of `ReferralEndToEndFixture`. Every trader is its own
///      `AtomicSessionAccount`, so every referee is a distinct account-session principal. Expected amounts come
///      from the Registry's live terms, from the swap's own events, or from token flows.
contract ReferralEndToEndTest is ReferralEndToEndFixture {
    using ReferralMath for uint256;

    /// @dev A swap whose gross protocol fee stays under the activity threshold: it never counts as active.
    uint256 internal constant DUST_AMOUNT = 0.01 ether;

    /// @dev Give-away of a tier whose referrer kept the default setting, in bps of the total swap fee.
    uint16 internal constant TIER_1_REBATE_BPS = 500;
    uint16 internal constant TIER_2_REBATE_BPS = 750;
    uint16 internal constant TIER_2_DISCOUNT_BPS = 250;

    /// @dev `REFERRER` with its 200 bps setting at tier 1: of the total fee, 300 bps rebate and 200 bps discount.
    uint16 internal constant REFERRER_REBATE_SHARE_BPS = 300;
    uint16 internal constant REFERRER_DISCOUNT_SHARE_BPS = 200;

    // -----------------------------------------------------------------
    // First swap and later swaps
    // -----------------------------------------------------------------

    /// @notice A first swap that carries a referrer binds it and earns from that very swap: the Registry
    ///         starts the trade clock first and accounts the swap right after, inside one settlement.
    function test_FirstSwapWithHint_BindsAndEarnsInTheSameSettlement() public {
        AtomicSessionAccount trader = _newTrader();
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), REFERRER);
        assertEq(chainA.registry.referrerExpiresAt(address(trader)), 0, "no rebate deadline before the first swap");
        assertEq(chainA.registry.discountExpiresAt(address(trader)), 0, "no discount deadline before the first swap");

        // The hook asks the Registry to start the trade clock and bind the hint, then accounts this same swap.
        RegistryCallExpectation[] memory calls = new RegistryCallExpectation[](2);
        calls[0] = _once(abi.encodeCall(IMemeverseReferralRegistry.onFirstSwap, (address(trader), REFERRER)));
        calls[1] = _once(
            abi.encodeCall(
                IMemeverseReferralRegistry.onReferredSwap,
                (address(trader), REFERRER, address(token0), plain.grossProtocolFee)
            )
        );
        Outcome memory outcome = _swapAndMeasure(chainA, trader, params, abi.encodePacked(REFERRER), REFERRER, calls);

        uint64 firstTradeAt = uint64(block.timestamp);
        _assertBound(chainA, address(trader), REFERRER, firstTradeAt);
        assertEq(
            chainA.registry.referrerExpiresAt(address(trader)),
            firstTradeAt + 730 days,
            "the rebate window runs from the first swap"
        );
        assertEq(
            chainA.registry.discountExpiresAt(address(trader)),
            firstTradeAt + 365 days,
            "the discount window runs from the first swap"
        );
        _assertSettlementAtLiveTerms(chainA, outcome, plain, REFERRER, params);
        _assertQuoteSettled(chainA, params, quote, outcome, plain);
        assertLt(
            _firstLogIndex(outcome.logs, chainA.registryProxy, IMemeverseReferralRegistry.ReferralBound.selector),
            _firstLogIndex(
                outcome.logs, chainA.registryProxy, IMemeverseReferralRegistry.ReferralRebateAccrued.selector
            ),
            "the referrer is bound before the swap is accounted"
        );
        (Vm.Log memory bound, uint256 boundCount) =
            _findLog(outcome.logs, chainA.registryProxy, IMemeverseReferralRegistry.ReferralBound.selector);
        assertEq(boundCount, 1, "one binding event");
        assertEq(bound.topics[1], bytes32(uint256(uint160(address(trader)))), "bound: referee");
        assertEq(bound.topics[2], bytes32(uint256(uint160(REFERRER))), "bound: referrer");
        uint64 boundAt = abi.decode(bound.data, (uint64));
        assertEq(boundAt, firstTradeAt, "bound: at the first trade");
        assertTrue(
            _found(outcome, chainA, IMemeverseReferralRegistry.RefereeActive.selector),
            "the swap's fee reached the activity threshold"
        );
        assertEq(chainA.registry.activeCount(REFERRER, 0), 1, "counted active in epoch 0");
    }

    /// @notice A first swap without a valid referrer leaves the referee unbound for good. A referrer carried
    ///         by a later swap attributes that one swap only: it earns, and the binding stays empty; the next
    ///         swap without an address earns nothing again.
    function test_TradedUnboundReferee_HintOnALaterSwapAttributesOnlyThatSwap() public {
        AtomicSessionAccount trader = _newTrader();
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        PlainSwap memory openingPlain = _plainSwap(chainA, params, address(trader));
        Outcome memory opening = _swapAndMeasure(chainA, trader, params, "", address(0));
        _assertUnreferredSettlement(chainA, params, opening, openingPlain);
        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));

        // The address-carrying swap is settled under that address's terms, and only for this swap.
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), REFERRER);
        Outcome memory later = _swapAndMeasure(
            chainA,
            trader,
            params,
            abi.encodePacked(REFERRER),
            REFERRER,
            _only(
                _once(
                    abi.encodeCall(
                        IMemeverseReferralRegistry.onReferredSwap,
                        (address(trader), REFERRER, address(token0), plain.grossProtocolFee)
                    )
                )
            )
        );

        _assertSettlementAtLiveTerms(chainA, later, plain, REFERRER, params);
        _assertQuoteSettled(chainA, params, quote, later, plain);
        _assertNoBindingWrite(later, chainA);
        assertGt(later.rebate, 0, "the hinted referrer earns on this swap");
        _assertBound(chainA, address(trader), address(0), uint64(block.timestamp));
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), later.rebate, "accrued to the hint");

        // Without an address the next swap has no referrer again and pays the whole fee.
        PlainSwap memory quietPlain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quietQuote = _quote(chainA, params, address(trader), address(0));
        Outcome memory quiet = _swapAndMeasure(chainA, trader, params, "", address(0));
        _assertUnreferredSettlement(chainA, params, quiet, quietPlain);
        _assertQuoteIsPlain(quietQuote, quietPlain);
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), later.rebate, "no second accrual");
    }

    /// @notice Once bound, every later swap without an address reports to the Registry exactly once and
    ///         settles the bound referrer's rebate, discount, treasury share and custody, on all four paths
    ///         and in both directions. A later swap that carries another address is attributed to that
    ///         address for that swap only.
    function test_LaterSwaps_SettleRebateDiscountTreasuryAndCustody_OnEveryPathThatCanLandADiscount() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory opening = _params(true, true, SWAP_AMOUNT);
        // The opening swap charges its fee on token0, so its rebate is already in custody there.
        Outcome memory first = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, opening);
        uint64 firstTradeAt = uint64(block.timestamp);
        uint256 custodyInToken0 = first.custodyAfter;
        uint256 custodyInToken1;

        for (uint8 shape = 0; shape < 8; shape++) {
            bool zeroForOne = shape % 2 == 0;
            bool exactIn = shape < 4;
            bool feeOnInput = shape % 4 < 2;

            _configureFeeSide(chainA, zeroForOne, feeOnInput);
            SwapParams memory next = _params(zeroForOne, exactIn, exactIn ? SWAP_AMOUNT : EXACT_OUT_AMOUNT);
            PlainSwap memory plain = _plainSwap(chainA, next, address(trader));
            IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, next, address(trader), address(0));
            address feeCurrency = Currency.unwrap(_feeCurrency(chainA, zeroForOne));
            // No address in the hook data: the swap falls back to the binding.
            Outcome memory outcome = _swapAndMeasure(
                chainA,
                trader,
                next,
                "",
                REFERRER,
                _only(
                    _once(
                        abi.encodeCall(
                            IMemeverseReferralRegistry.onReferredSwap,
                            (address(trader), address(0), feeCurrency, plain.grossProtocolFee)
                        )
                    )
                )
            );

            _assertSettlementAtLiveTerms(chainA, outcome, plain, REFERRER, next);
            _assertQuoteSettled(chainA, next, quote, outcome, plain);
            _assertNoBindingWrite(outcome, chainA);
            if (feeCurrency == address(token0)) {
                custodyInToken0 += outcome.rebate;
                assertEq(outcome.custodyAfter, custodyInToken0, "token0 custody accumulates swap by swap");
            } else {
                custodyInToken1 += outcome.rebate;
                assertEq(outcome.custodyAfter, custodyInToken1, "token1 custody accumulates swap by swap");
            }
        }

        assertGt(custodyInToken0, first.custodyAfter, "token0 saw later swaps");
        assertGt(custodyInToken1, 0, "token1 saw swaps");
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), custodyInToken0, "token0 pending = custody");
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token1)), custodyInToken1, "token1 pending = custody");
        // Later swaps never restart the clock.
        _assertBound(chainA, address(trader), REFERRER, firstTradeAt);

        // A later swap that carries another address: that one swap is attributed to it, the binding stays.
        uint256 atState = vm.snapshotState();
        _configureFeeSide(chainA, true, true);
        SwapParams memory hinted = _params(true, true, SWAP_AMOUNT);
        PlainSwap memory hintedPlain = _plainSwap(chainA, hinted, address(trader));
        Outcome memory attributed = _swapAndMeasure(
            chainA,
            trader,
            hinted,
            abi.encodePacked(OTHER_REFERRER),
            OTHER_REFERRER,
            _only(
                _once(
                    abi.encodeCall(
                        IMemeverseReferralRegistry.onReferredSwap,
                        (address(trader), OTHER_REFERRER, address(token0), hintedPlain.grossProtocolFee)
                    )
                )
            )
        );
        _assertSettlementAtLiveTerms(chainA, attributed, hintedPlain, OTHER_REFERRER, hinted);
        _assertNoBindingWrite(attributed, chainA);
        _assertBound(chainA, address(trader), REFERRER, firstTradeAt);
        vm.revertToState(atState);
    }

    // -----------------------------------------------------------------
    // Where a binding can come from
    // -----------------------------------------------------------------

    /// @notice A referrer bound by a registrar is not replaced by the referrer the first swap carries, and
    ///         that first swap is attributed to the address it carries, for that swap only.
    function test_RegistrarBinding_HoldsAgainstTheFirstSwapHint() public {
        ReferralRegistrarMock registrar = new ReferralRegistrarMock(chainA.registryProxy);
        chainA.registry.setRegistrar(address(registrar), true);
        _setDiscount(OTHER_REFERRER, OTHER_REFERRER_DISCOUNT_BPS);
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);

        assertTrue(registrar.bind(address(trader), OTHER_REFERRER), "the registrar binds an empty slot");
        IMemeverseReferralRegistry.Binding memory prebound = chainA.registry.bindingOf(address(trader));
        assertEq(prebound.referrer, OTHER_REFERRER, "registrar binding");
        assertEq(prebound.firstTradeAt, 0, "a registrar binding does not start the trade clock");
        assertFalse(chainA.registry.hasTraded(address(trader)), "not traded yet");
        (address cached, uint64 cachedClock, bool resolved) = chainA.hook.referralCacheOf(address(trader));
        assertEq(cached, address(0), "the hook has not asked about this referee yet");
        assertEq(uint256(cachedClock), 0, "no cached clock yet");
        assertFalse(resolved, "cache unresolved before the first swap");

        // The first swap carries another referrer: it is the referrer of this swap, while the registrar's
        // binding stays in place and the hook cache mirrors the binding.
        Outcome memory outcome = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);

        _assertBound(chainA, address(trader), OTHER_REFERRER, uint64(block.timestamp));
        // The hinted referrer rebates 300 bps and discounts 200; the registrar's gives its whole carve-out
        // to the discount and rebates nothing.
        assertGt(outcome.rebate, 0, "settled with the hinted referrer");
        assertGt(outcome.discount, 0, "the hinted referrer discounts");
        assertFalse(registrar.bind(address(trader), REFERRER), "a local binding is final");
        assertEq(chainA.registry.referrerOf(address(trader)), OTHER_REFERRER, "still the registrar's referrer");

        // Without an address the next swap falls back to the registrar's referrer.
        Outcome memory boundSwap = _checkedLaterSwap(chainA, trader, OTHER_REFERRER, params);
        assertEq(boundSwap.rebate, 0, "the registrar's referrer gives its whole carve-out to the discount");
        assertGt(boundSwap.discount, 0, "the registrar's referrer discounts");

        // Off the whitelist, the same registrar can no longer bind.
        chainA.registry.setRegistrar(address(registrar), false);
        vm.expectRevert(IMemeverseReferralRegistry.NotRegistrar.selector);
        registrar.bind(address(0xBEEF0001), REFERRER);
    }

    // -----------------------------------------------------------------
    // Tiers
    // -----------------------------------------------------------------

    /// @notice Fifteen referees active in one epoch raise their referrer to tier 2 for the swaps after them.
    ///         The tier survives one quiet epoch and falls back to tier 1 after a second.
    function test_Tier_RisesWithActiveReferees_AndFallsAfterTwoQuietEpochs() public {
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        Outcome memory outcome;
        for (uint256 i = 0; i < 15; i++) {
            AtomicSessionAccount referee = _newTrader();
            outcome = _swapAndMeasure(chainA, referee, params, abi.encodePacked(REFERRER), REFERRER);
            // A swap settles at the tier in force when it is accounted; its own activity moves later swaps only.
            _assertPaidWithin(outcome, TIER_1_REBATE_BPS, 0, 0);
            assertTrue(
                _found(outcome, chainA, IMemeverseReferralRegistry.RefereeActive.selector),
                "each swap reached the activity threshold"
            );
        }
        assertEq(chainA.registry.activeCount(REFERRER, 0), 15, "fifteen referees active in epoch 0");
        assertEq(chainA.registry.referrerTier(REFERRER), 2, "fifteen active referees make tier 2");
        (, uint256 raised) =
            _findLog(outcome.logs, chainA.registryProxy, IMemeverseReferralRegistry.ReferrerTierChanged.selector);
        assertEq(raised, 1, "the crossing swap announced the new tier");

        AtomicSessionAccount late = _newTrader();
        Outcome memory atTier2 = _swapAndMeasure(chainA, late, params, abi.encodePacked(REFERRER), REFERRER);
        _assertPaidWithin(atTier2, TIER_2_REBATE_BPS, TIER_2_DISCOUNT_BPS, 2);

        // A quiet epoch: the previous epoch's count keeps the tier. The small swap stays under the threshold.
        // The warps are dated from the epoch start, not from the block time read after a warp: the optimizer
        // is free to reuse an earlier `block.timestamp` read within one function.
        SwapParams memory dust = _params(true, true, DUST_AMOUNT);
        vm.warp(GENESIS + 30 days);
        Outcome memory held = _swapAndMeasure(chainA, late, dust, "", REFERRER);
        _assertPaidWithin(held, TIER_2_REBATE_BPS, TIER_2_DISCOUNT_BPS, 2);
        assertLt(
            held.treasuryDelta + held.rebate + held.discount,
            ACTIVITY_THRESHOLD,
            "the small swap did not reach the activity threshold"
        );
        assertEq(chainA.registry.activeCount(REFERRER, 1), 0, "no referee active in the quiet epoch");

        // A second quiet epoch: both counts are zero, the referrer is back at tier 1.
        vm.warp(GENESIS + 60 days);
        Outcome memory fell = _swapAndMeasure(chainA, late, dust, "", REFERRER);
        _assertPaidWithin(fell, TIER_1_REBATE_BPS, 0, 0);
        assertEq(chainA.registry.activeCount(REFERRER, 2), 0, "no referee active in the second quiet epoch");
        assertEq(chainA.registry.referrerTier(REFERRER), 1, "back to tier 1");
        (Vm.Log memory lowered, uint256 loweredCount) =
            _findLog(fell.logs, chainA.registryProxy, IMemeverseReferralRegistry.ReferrerTierChanged.selector);
        assertEq(loweredCount, 1, "the downgrade was announced");
        (uint8 oldTier, uint8 newTier, uint64 epoch) = abi.decode(lowered.data, (uint8, uint8, uint64));
        assertEq(oldTier, 2, "downgrade: from tier 2");
        assertEq(newTier, 1, "downgrade: to tier 1");
        assertEq(epoch, 2, "downgrade: announced in epoch 2");
    }

    // -----------------------------------------------------------------
    // Referral windows
    // -----------------------------------------------------------------

    /// @notice Both windows run from the first trade and lapse on their own: the discount after 365 days, the
    ///         rebate after 730. An accrued rebate stays claimable after both.
    function test_Windows_RunFromTheFirstTrade_AndLapseIndependently() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);
        uint64 firstTradeAt = uint64(block.timestamp);

        // Last second of the discount window: both shares.
        vm.warp(firstTradeAt + 365 days - 1);
        _assertPaidWithin(
            _swapAndMeasure(chainA, trader, params, "", REFERRER),
            REFERRER_REBATE_SHARE_BPS,
            REFERRER_DISCOUNT_SHARE_BPS,
            1
        );

        // First second after it: the discount share stays with the treasury, the rebate continues.
        vm.warp(firstTradeAt + 365 days);
        _assertPaidWithin(_swapAndMeasure(chainA, trader, params, "", REFERRER), REFERRER_REBATE_SHARE_BPS, 0, 0);

        // Last second of the rebate window.
        vm.warp(firstTradeAt + 730 days - 1);
        _assertPaidWithin(_swapAndMeasure(chainA, trader, params, "", REFERRER), REFERRER_REBATE_SHARE_BPS, 0, 0);

        // After it nothing accrues and nothing counts, and the clock never restarts.
        uint256 pendingBefore = chainA.registry.pendingRebate(REFERRER, address(token0));
        assertGt(pendingBefore, 0, "precondition: rebates accrued");
        // Dated arithmetically, not from the block time: see the note in the tier test.
        uint64 epochThen = uint64((firstTradeAt + 730 days - 1 - chainA.registry.epochStart()) / 30 days);
        uint256 activeBefore = chainA.registry.activeCount(REFERRER, epochThen);

        vm.warp(firstTradeAt + 730 days);
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        Outcome memory expired = _swapAndMeasure(chainA, trader, params, "", REFERRER);

        _assertUnreferredSettlement(chainA, params, expired, plain);
        _assertNoReferralEvents(expired, chainA);
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), pendingBefore, "no rebate after the window");
        assertEq(chainA.registry.activeCount(REFERRER, epochThen), activeBefore, "no activity counted after the window");
        _assertBound(chainA, address(trader), REFERRER, firstTradeAt);

        // What accrued before is still claimable.
        vm.prank(REFERRER);
        uint256 claimed = chainA.registry.claimRebate(address(token0), PAYOUT_RECIPIENT);
        assertEq(claimed, pendingBefore, "accrued rebates remain claimable");
    }

    // -----------------------------------------------------------------
    // Claim
    // -----------------------------------------------------------------

    /// @notice A claim moves tokens out of the hook's real custody to the recipient, zeroes the pending balance,
    ///         and leaves the custody equal to what is still pending, in every currency.
    function test_Claim_PaysFromTheHookCustody_AndCustodyKeepsBackingThePendingLedger() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        address[] memory referrers = new address[](3);
        referrers[0] = REFERRER;
        referrers[1] = OTHER_REFERRER;
        referrers[2] = THIRD_REFERRER;
        _assertCustodyBacksPending(chainA, referrers);

        // Three referrers accrue rebates across both pool legs.
        SwapParams memory zeroForOne = _params(true, true, SWAP_AMOUNT);
        SwapParams memory oneForZero = _params(false, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, zeroForOne);
        _checkedFirstSwap(chainA, _newTrader(), OTHER_REFERRER, OTHER_REFERRER, oneForZero);
        _checkedFirstSwap(chainA, _newTrader(), THIRD_REFERRER, THIRD_REFERRER, zeroForOne);
        _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, oneForZero);
        _assertCustodyBacksPending(chainA, referrers);

        uint256 pending = chainA.registry.pendingRebate(REFERRER, address(token0));
        uint256 pendingInToken1 = chainA.registry.pendingRebate(REFERRER, address(token1));
        uint256 custodyBefore = chainA.hook.rebateCustodyOf(Currency.wrap(address(token0)));
        uint256 hookBalanceBefore = token0.balanceOf(address(chainA.hook));
        vm.expectEmit(true, true, true, true, chainA.registryProxy);
        emit IMemeverseReferralRegistry.ReferralRebateClaimed(REFERRER, address(token0), PAYOUT_RECIPIENT, pending);
        vm.prank(REFERRER);
        uint256 claimed = chainA.registry.claimRebate(address(token0), PAYOUT_RECIPIENT);

        assertEq(claimed, pending, "claimed the whole pending balance");
        assertEq(token0.balanceOf(PAYOUT_RECIPIENT), pending, "the tokens left the hook for the recipient");
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), 0, "pending zeroed");
        assertEq(
            chainA.registry.pendingRebate(REFERRER, address(token1)), pendingInToken1, "the other currency is untouched"
        );
        assertEq(
            chainA.hook.rebateCustodyOf(Currency.wrap(address(token0))),
            custodyBefore - pending,
            "custody released by the payout"
        );
        assertEq(
            token0.balanceOf(address(chainA.hook)), hookBalanceBefore - pending, "the hook paid from its own balance"
        );
        _assertCustodyBacksPending(chainA, referrers);

        // Nothing is left in that currency, and nobody claims on the referrer's behalf.
        vm.prank(REFERRER);
        assertEq(chainA.registry.claimRebate(address(token0), PAYOUT_RECIPIENT), 0, "nothing left to claim");
        vm.prank(NOBODY);
        assertEq(chainA.registry.claimRebate(address(token0), PAYOUT_RECIPIENT), 0, "a stranger has no pending");
        vm.prank(REFERRER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidRecipient.selector);
        chainA.registry.claimRebate(address(token0), address(0));

        // A swap after the claim accrues again from zero.
        Outcome memory again = _checkedFirstSwap(chainA, _newTrader(), REFERRER, REFERRER, zeroForOne);
        assertGt(again.rebate, 0, "the claim did not disable accrual");
        assertEq(chainA.registry.pendingRebate(REFERRER, address(token0)), again.rebate, "accrued from zero");
        _assertCustodyBacksPending(chainA, referrers);
    }

    // -----------------------------------------------------------------
    // No referral economics
    // -----------------------------------------------------------------

    /// @notice A swap with no protocol fee is still reported for a bound referee and earns nothing on any side.
    function test_ZeroProtocolFee_IsStillReported_AndEarnsNothing() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));

        // Two wei in with the fee on the input leave less than one wei of protocol fee.
        SwapParams memory params = _params(true, true, 2);
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        assertEq(plain.grossProtocolFee, 0, "precondition: no protocol fee");
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), address(0));
        Outcome memory outcome = _swapAndMeasure(
            chainA,
            trader,
            params,
            "",
            REFERRER,
            _only(
                _once(
                    abi.encodeCall(
                        IMemeverseReferralRegistry.onReferredSwap, (address(trader), address(0), address(token0), 0)
                    )
                )
            )
        );

        _assertUnreferredSettlement(chainA, params, outcome, plain);
        _assertNoReferralEvents(outcome, chainA);
        _assertQuoteIsPlain(quote, plain);
        assertEq(outcome.custodyDelta, 0, "no custody");
        assertEq(outcome.pendingDelta, 0, "no rebate");
    }

    /// @notice A currency without an activity threshold takes no part in referral economics: a bound referee's
    ///         swap is still reported there, and the whole fee is the treasury's.
    function test_ZeroActivityThreshold_OptsTheCurrencyOutOfReferralEconomics() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, params);

        chainA.registry.setActivityThreshold(address(token0), 0);
        PlainSwap memory plain = _plainSwap(chainA, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(chainA, params, address(trader), address(0));
        Outcome memory optedOut = _swapAndMeasure(
            chainA,
            trader,
            params,
            "",
            REFERRER,
            _only(
                _once(
                    abi.encodeCall(
                        IMemeverseReferralRegistry.onReferredSwap,
                        (address(trader), address(0), address(token0), plain.grossProtocolFee)
                    )
                )
            )
        );
        _assertUnreferredSettlement(chainA, params, optedOut, plain);
        _assertNoReferralEvents(optedOut, chainA);
        _assertQuoteIsPlain(quote, plain);

        // Setting a threshold again switches the economics back on.
        chainA.registry.setActivityThreshold(address(token0), ACTIVITY_THRESHOLD);
        Outcome memory backIn = _checkedLaterSwap(chainA, trader, REFERRER, params);
        assertGt(backIn.rebate, 0, "the rebate is back");
        assertGt(backIn.discount, 0, "the discount is back");
    }

    /// @notice A pool none of whose legs takes part in referral economics still binds a referrer carried by the
    ///         first swap and still starts the trade clock; it just never earns. The same referee then earns on
    ///         an eligible pool, with its windows dated from that first trade.
    function test_IneligiblePool_BindsAndStartsTheClock_ButEarnsNothing() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        ChainContext memory ineligible = _deployIneligiblePool();
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, true, SWAP_AMOUNT);
        address ineligibleCurrency = Currency.unwrap(_feeCurrency(ineligible, true));
        assertEq(chainA.registry.activityThreshold(ineligibleCurrency), 0, "precondition: the fee leg has no threshold");

        PlainSwap memory plain = _plainSwap(ineligible, params, address(trader));
        assertGt(plain.grossProtocolFee, 0, "precondition: the fee is charged all the same");
        IMemeverseUniswapHook.SwapQuote memory quote = _quote(ineligible, params, address(trader), REFERRER);
        RegistryCallExpectation[] memory calls = new RegistryCallExpectation[](2);
        calls[0] = _once(abi.encodeCall(IMemeverseReferralRegistry.onFirstSwap, (address(trader), REFERRER)));
        calls[1] = _once(
            abi.encodeCall(
                IMemeverseReferralRegistry.onReferredSwap,
                (address(trader), REFERRER, ineligibleCurrency, plain.grossProtocolFee)
            )
        );
        Outcome memory outcome =
            _swapAndMeasure(ineligible, trader, params, abi.encodePacked(REFERRER), REFERRER, calls);

        _assertUnreferredSettlement(ineligible, params, outcome, plain);
        _assertNoReferralEvents(outcome, ineligible);
        _assertQuoteIsPlain(quote, plain);
        assertEq(chainA.registry.activeCount(REFERRER, 0), 0, "nothing counted as active");
        _assertBound(chainA, address(trader), REFERRER, uint64(block.timestamp));

        // The binding is the chain's, so the eligible pool earns for the same referee.
        Outcome memory eligible = _checkedLaterSwap(chainA, trader, REFERRER, _params(true, true, SWAP_AMOUNT));
        assertGt(eligible.rebate, 0, "the rebate is back");
        assertGt(eligible.discount, 0, "the discount is back");
    }

    // -----------------------------------------------------------------
    // Exact-out with the fee on the output
    // -----------------------------------------------------------------

    /// @notice An exact-out swap with the fee on the output settles the rebate when no discount is due on it.
    function test_ExactOutWithFeeOnOutput_SettlesTheRebateWhenNoDiscountIsDue() public {
        _configureFeeSide(chainA, true, false);
        AtomicSessionAccount trader = _newTrader();
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);
        // `THIRD_REFERRER` keeps the default setting: at tier 1 its whole carve-out is the rebate.
        Outcome memory outcome = _checkedFirstSwap(chainA, trader, THIRD_REFERRER, THIRD_REFERRER, params);

        assertGt(outcome.rebate, 0, "the rebate reaches this path");
        assertEq(outcome.discount, 0, "no discount is due");
        _assertBound(chainA, address(trader), THIRD_REFERRER, uint64(block.timestamp));
    }

    /// @notice The same swap with a discount due settles it: the pool is asked for the undiscounted output target
    ///         less the discount, the trader receives the output it asked for and pays less input, the LP fee is
    ///         the undiscounted one, and the quote taken right before the swap is what the swap settled. It holds
    ///         for a later swap of a referee bound earlier, the Registry being asked once in `beforeSwap`, and for
    ///         a first swap, which binds the referrer and takes the discount in the same settlement.
    function test_ExactOutWithFeeOnOutput_LandsADiscountDue_OnALaterSwapAndOnTheFirstSwap() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        SwapParams memory params = _params(true, false, EXACT_OUT_AMOUNT);
        // The fee is charged on token1 from here on.
        (,, uint256 dueDiscount) = _expectedSplit(chainA, REFERRER, 1 ether);
        assertGt(dueDiscount, 0, "precondition: a discount is due for this referee");

        // A later swap of a referee that is already bound.
        _configureFeeSide(chainA, true, true);
        AtomicSessionAccount trader = _newTrader();
        _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));
        uint64 firstTradeAt = uint64(block.timestamp);
        _configureFeeSide(chainA, true, false);
        _assertDiscountedExactOutSettlesItsQuote(chainA, trader, params, "", false);

        _assertBound(chainA, address(trader), REFERRER, firstTradeAt);

        // A first swap that binds the referrer: asked to start the trade clock first, then to account the swap.
        _assertDiscountedExactOutSettlesItsQuote(chainA, _newTrader(), params, abi.encodePacked(REFERRER), true);
    }

    /// @notice Checks one exact-output swap with the fee on the output and a discount due, as a later swap of a
    ///         bound referee or as a first swap that binds `REFERRER` from the referrer its hook data carries.
    function _assertDiscountedExactOutSettlesItsQuote(
        ChainContext memory chain,
        AtomicSessionAccount trader,
        SwapParams memory params,
        bytes memory hookData,
        bool firstSwap
    ) internal {
        PlainSwap memory plain = _plainSwap(chain, params, address(trader));
        IMemeverseUniswapHook.SwapQuote memory quote =
            _quote(chain, params, address(trader), firstSwap ? REFERRER : address(0));
        // The gross protocol fee is fixed before the core swap on this path, so the Registry is asked for it once,
        // in `beforeSwap`, right after the first-swap call that binds the referee.
        bytes memory accounted = abi.encodeCall(
            IMemeverseReferralRegistry.onReferredSwap,
            (address(trader), firstSwap ? REFERRER : address(0), address(token1), plain.grossProtocolFee)
        );
        RegistryCallExpectation[] memory calls = new RegistryCallExpectation[](firstSwap ? 2 : 1);
        if (firstSwap) {
            calls[0] = _once(abi.encodeCall(IMemeverseReferralRegistry.onFirstSwap, (address(trader), REFERRER)));
            calls[1] = _once(accounted);
        } else {
            calls[0] = _once(accounted);
        }
        Outcome memory outcome = _swapAndMeasure(chain, trader, params, hookData, REFERRER, calls);

        _assertSettlementAtLiveTerms(chain, outcome, plain, REFERRER, params);
        _assertQuoteSettled(chain, params, quote, outcome, plain);
        assertGt(outcome.discount, 0, "the discount landed");
        assertLt(outcome.traderInputPaid, plain.userInput, "the trader pays less input than the undiscounted swap");
        assertEq(outcome.traderOutputReceived, uint256(params.amountSpecified), "the trader receives its request");
    }

    // -----------------------------------------------------------------
    // A known deviation of the quote at a tick-bitmap word edge
    // -----------------------------------------------------------------

    /// @notice PINS a known deviation of the shared quote math. The fee bridge, and with it the Lens, replays a
    ///         swap as ONE curve step. When the PoolManager splits the swap at a tick-bitmap word edge it takes
    ///         TWO, and the two round differently: on the exact-in swaps pinned here the quote promises more
    ///         output than the swap delivers, on the exact-out one it promises less input than the swap takes.
    ///         The deviation is pre-existing in the shared quote math and pending a decision on whether the quote
    ///         should step like the core. Apart from one corner pinned in the Lens quote tests, no other test
    ///         trades on a word edge.
    /// @dev The word-edge pool starts at par, which is tick 0: a word edge at its tick spacing. Going down from
    ///      inside tick 0, the core steps down to tick 0 first and on with the rest. Going up from below
    ///      tick -200, the top of the word below, it steps up to -200 first. Every amount but the trader's
    ///      output is quoted exactly on both exact-in swaps, and every amount but the trader's input on the
    ///      exact-out one.
    function test_WordEdge_QuotePromisesMoreOutputThanTheSwapDelivers() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        ChainContext memory pool = wordEdgePool;
        SwapParams memory down = _params(true, true, SWAP_AMOUNT);
        SwapParams memory up = _params(false, true, SWAP_AMOUNT);
        uint256 atStart = vm.snapshotState();

        // Down, then up: the price ends inside tick 0, above the edge the pool started on.
        _swapAndMeasure(pool, _newTrader(), down, abi.encodePacked(REFERRER), REFERRER);
        _swapAndMeasure(pool, _newTrader(), up, abi.encodePacked(OTHER_REFERRER), OTHER_REFERRER);

        // A first swap with no discount due, quoted on the entry that carries the referrer: zeroForOne, exact-in.
        AtomicSessionAccount trader = _newTrader();
        PlainSwap memory firstPlain = _plainSwap(pool, down, address(trader));
        IMemeverseUniswapHook.SwapQuote memory firstQuote = _quote(pool, down, address(trader), THIRD_REFERRER);
        assertEq(firstQuote.referralDiscountAmount, 0, "no discount on this swap");
        assertEq(firstQuote.estimatedUserOutputAmount, firstPlain.userNetOutput, "the Lens quotes the bridge amount");
        assertEq(_coreStepCount(pool, down, _coreAmount(down, firstPlain, 0)), 2, "the core splits the swap at tick 0");
        Outcome memory first = _swapAndMeasure(pool, trader, down, abi.encodePacked(THIRD_REFERRER), THIRD_REFERRER);

        assertEq(firstQuote.estimatedUserOutputAmount, 969_069_076_428_050_603, "quoted output");
        assertEq(first.traderOutputReceived, 969_069_076_428_050_601, "received output");
        assertEq(
            firstQuote.estimatedUserOutputAmount - first.traderOutputReceived, 2, "the quote promises two wei more"
        );
        assertEq(firstQuote.estimatedUserInputAmount, first.traderInputPaid, "the input is as quoted");
        assertEq(firstQuote.referralRebateAmount, first.rebate, "the rebate is as quoted");
        assertEq(first.poolInputReceived, firstPlain.coreInput, "the core input is the quoted one");

        // Back to the pool's start for the second case.
        vm.revertToState(atStart);

        // A bound referee's later swaps, fee on the input: down, down, then oneForZero up from below tick -200.
        // The address-free later swaps fall back to the binding, whose terms are `REFERRER`'s.
        AtomicSessionAccount bound = _newTrader();
        _configureFeeSide(pool, true, true);
        _swapAndMeasure(pool, bound, down, abi.encodePacked(REFERRER), REFERRER);
        _swapAndMeasure(pool, bound, down, "", REFERRER);
        _configureFeeSide(pool, false, true);
        PlainSwap memory laterPlain = _plainSwap(pool, up, address(bound));
        IMemeverseUniswapHook.SwapQuote memory laterQuote = _quote(pool, up, address(bound), address(0));
        assertGt(laterQuote.referralDiscountAmount, 0, "a discounted swap");
        assertEq(
            _coreStepCount(pool, up, _coreAmount(up, laterPlain, laterQuote.referralDiscountAmount)),
            2,
            "the core splits the swap at tick -200"
        );
        Outcome memory later = _swapAndMeasure(pool, bound, up, "", REFERRER);

        assertEq(laterQuote.estimatedUserOutputAmount, 993_753_107_960_311_032, "quoted output");
        assertEq(later.traderOutputReceived, 993_753_107_960_311_031, "received output");
        assertEq(
            laterQuote.estimatedUserOutputAmount - later.traderOutputReceived, 1, "the quote promises one wei more"
        );
        assertEq(laterQuote.estimatedUserInputAmount, later.traderInputPaid, "the input is as quoted");
        assertEq(laterQuote.referralRebateAmount, later.rebate, "the rebate is as quoted");
        assertEq(laterQuote.referralDiscountAmount, later.discount, "the discount is as quoted");

        // Back to the pool's start for the third case: a bound referee's exact-output swap with the fee on the
        // output and a discount due, which asks the core for the undiscounted target less the discount. The
        // price ends inside tick 0 again, so the reduced target crosses the edge at tick 0 downward.
        vm.revertToState(atStart);
        _swapAndMeasure(pool, _newTrader(), down, abi.encodePacked(REFERRER), REFERRER);
        _swapAndMeasure(pool, _newTrader(), up, abi.encodePacked(OTHER_REFERRER), OTHER_REFERRER);
        // The referee is bound on the chain's other pool, so this is a later swap, quoted without a referrer.
        AtomicSessionAccount discounted = _newTrader();
        _bindByFirstSwap(chainA, discounted, REFERRER);
        _configureFeeSide(pool, true, false);
        SwapParams memory exactOut = _params(true, false, EXACT_OUT_AMOUNT);
        PlainSwap memory discountedPlain = _plainSwap(pool, exactOut, address(discounted));
        (, uint256 rebate, uint256 discount) = _expectedSplit(pool, REFERRER, discountedPlain.grossProtocolFee);
        uint256 undiscountedTarget = discountedPlain.userNetOutput + discountedPlain.grossProtocolFee;
        uint256 discountedTarget = undiscountedTarget - discount;
        IMemeverseUniswapHook.SwapQuote memory discountedQuote = _quote(pool, exactOut, address(discounted), address(0));
        assertEq(
            _coreStepCount(pool, exactOut, int256(discountedTarget)), 2, "the core splits the reduced target at tick 0"
        );
        Outcome memory discountedSwap = _swapAndMeasure(pool, discounted, exactOut, "", REFERRER);

        // Everything but the trader's input is quoted exactly: the output it asked for, the rebate and the
        // discount by the Registry's terms, the undiscounted LP fee, and the protocol fee net of the discount.
        assertGt(discount, 0, "a discounted swap");
        assertEq(discountedQuote.estimatedUserOutputAmount, EXACT_OUT_AMOUNT, "quoted output");
        assertEq(discountedSwap.traderOutputReceived, EXACT_OUT_AMOUNT, "received output");
        assertEq(discountedQuote.referralRebateAmount, rebate, "quoted rebate = the Registry's terms");
        assertEq(discountedSwap.rebate, rebate, "accrued rebate");
        assertEq(discountedQuote.referralDiscountAmount, discount, "quoted discount = the Registry's terms");
        assertEq(discountedSwap.discount, discount, "applied discount");
        assertEq(
            discountedQuote.estimatedProtocolFeeAmount + discountedQuote.referralDiscountAmount,
            discountedPlain.grossProtocolFee,
            "estimated protocol fee + discount = P"
        );
        assertEq(
            discountedSwap.treasuryDelta,
            discountedQuote.estimatedProtocolFeeAmount - discountedQuote.referralRebateAmount,
            "treasury receipt = estimated protocol fee - rebate"
        );
        assertEq(
            discountedQuote.estimatedLpFeeAmount, discountedPlain.lpFee, "the quoted LP fee is the undiscounted one"
        );
        assertEq(discountedSwap.lpFeeCollected, discountedQuote.estimatedLpFeeAmount, "the LP fee is as quoted");
        assertEq(
            discountedSwap.poolInputReceived + discountedSwap.lpFeeCollected,
            discountedSwap.traderInputPaid,
            "paid = pool input + LP fee"
        );

        // The trader's input is where the two step counts differ: the quote prices the reduced target in one
        // curve step, the core crosses tick 0 in two and takes two wei more.
        assertEq(discountedQuote.estimatedUserInputAmount, 507_468_570_318_294_830, "quoted input");
        assertEq(discountedSwap.traderInputPaid, 507_468_570_318_294_832, "paid input");
        assertEq(
            discountedSwap.traderInputPaid - discountedQuote.estimatedUserInputAmount,
            2,
            "the quote promises two wei less input"
        );
        assertEq(discountedSwap.poolInputReceived, 504_169_361_442_642_891, "core input taken in two steps");
        assertEq(
            discountedSwap.poolInputReceived
                - _coreInputForExactOut(
                    discountedPlain.liquidity, discountedPlain.preSqrtPriceX96, true, discountedTarget
                ),
            2,
            "two wei more than one curve step prices for the reduced target"
        );
    }

    // -----------------------------------------------------------------
    // Configuration cross-checks
    // -----------------------------------------------------------------

    /// @notice A non-zero activity threshold for a currency the hook does not support reverts and leaves the
    ///         Registry unchanged; zero is still accepted for it.
    function test_SetActivityThreshold_RevertIf_CurrencyUnsupportedByHook() public {
        MockERC20 unsupported = new MockERC20("Unsupported", "UNS", 18);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseReferralRegistry.ActivityThresholdCurrencyUnsupported.selector,
                address(chainA.hook),
                address(unsupported)
            )
        );
        chainA.registry.setActivityThreshold(address(unsupported), ACTIVITY_THRESHOLD);
        assertEq(chainA.registry.activityThreshold(address(unsupported)), 0, "threshold stays unset");

        chainA.registry.setActivityThreshold(address(unsupported), 0);
        assertEq(chainA.registry.activityThreshold(address(unsupported)), 0, "zero stays accepted");
    }

    /// @notice Unregistering a currency with a non-zero Registry threshold reverts; after clearing the
    ///         threshold the unregister succeeds.
    function test_SetProtocolFeeCurrency_RevertIf_ActivityThresholdSet_ThenSucceedsAfterClear() public {
        Currency currency0 = chainA.key.currency0;
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseUniswapHook.ActivityThresholdSet.selector, Currency.unwrap(currency0), ACTIVITY_THRESHOLD
            )
        );
        chainA.hook.setProtocolFeeCurrency(currency0, false);
        assertTrue(chainA.hook.supportedProtocolFeeCurrencies(Currency.unwrap(currency0)), "currency stays registered");

        chainA.registry.setActivityThreshold(Currency.unwrap(currency0), 0);
        chainA.hook.setProtocolFeeCurrency(currency0, false);
        assertFalse(chainA.hook.supportedProtocolFeeCurrencies(Currency.unwrap(currency0)), "currency unregistered");

        // Re-registering restores the configuration the rest of the suite expects.
        chainA.hook.setProtocolFeeCurrency(currency0, true);
        chainA.registry.setActivityThreshold(Currency.unwrap(currency0), ACTIVITY_THRESHOLD);
        assertTrue(chainA.hook.supportedProtocolFeeCurrencies(Currency.unwrap(currency0)), "currency re-registered");
    }

    /// @notice The configuration-time cross-checks do not change normal swap economics: a quoted referred
    ///         swap on the cross-checked configuration still settles its rebate and discount.
    function test_ConfigurationCrossChecks_DoNotChangeNormalSwapEconomics() public {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        AtomicSessionAccount trader = _newTrader();

        Outcome memory outcome = _checkedFirstSwap(chainA, trader, REFERRER, REFERRER, _params(true, true, SWAP_AMOUNT));

        assertGt(outcome.rebate, 0, "rebate still accrues");
        assertGt(outcome.discount, 0, "discount still applies");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev Checks a settled swap against the give-away it must have used. Each share is cut from the swap's
    ///      gross protocol fee, which the three payouts add up to; the treasury takes the rest; the rebate
    ///      reached the custody and the pending ledger. `tier` is what the discount event names, zero when no
    ///      discount is due and so no event is logged.
    function _assertPaidWithin(Outcome memory outcome, uint16 rebateBps, uint16 discountBps, uint8 tier) internal pure {
        uint256 grossProtocolFee = outcome.treasuryDelta + outcome.rebate + outcome.discount;
        assertEq(outcome.rebate, grossProtocolFee.shareOfFee(rebateBps), "rebate");
        assertEq(outcome.discount, grossProtocolFee.shareOfFee(discountBps), "discount");
        assertEq(uint256(outcome.discountTier), uint256(tier), "tier named by the discount event");
        assertEq(outcome.custodyDelta, outcome.rebate, "the rebate is taken into custody");
        assertEq(outcome.pendingDelta, outcome.rebate, "the rebate is credited as pending");
    }

    /// @dev In each pool leg, the hook's custody equals the pending balances of every referrer that earned,
    ///      and the hook holds at least that many tokens.
    function _assertCustodyBacksPending(ChainContext memory chain, address[] memory referrers) internal view {
        for (uint256 leg = 0; leg < traderTokens.length; leg++) {
            address currency = address(traderTokens[leg]);
            uint256 totalPending = 0;
            for (uint256 i = 0; i < referrers.length; i++) {
                totalPending += chain.registry.pendingRebate(referrers[i], currency);
            }
            uint256 custody = chain.hook.rebateCustodyOf(Currency.wrap(currency));
            assertEq(custody, totalPending, "custody = sum of the pending balances");
            assertGe(MockERC20(currency).balanceOf(address(chain.hook)), custody, "the hook holds what it owes");
        }
    }
}
