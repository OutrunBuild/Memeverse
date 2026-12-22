// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../src/referral/MemeverseReferralRegistryUpgradeable.sol";
import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {DynamicFeeMath} from "../../src/swap/libraries/DynamicFeeMath.sol";
import {MemeversePoolKeyLib} from "../../src/swap/libraries/MemeversePoolKeyLib.sol";
import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";
import {LiquidityAmounts} from "../../src/swap/libraries/LiquidityAmounts.sol";
import {LiquidityQuote} from "../../src/swap/libraries/LiquidityQuote.sol";

import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";

/// @title ReferralRules
/// @notice Terms of the referral service and the labels of the boundary counters, shared by the handler
///         and the tests of this file.
/// @dev Written out here and not imported from the contracts under test. The shadow ledger is built from
///      these numbers, so a change in an implementation cannot move the expectation along with it.
library ReferralRules {
    // Windows, epochs, tiers and the discount setting.
    uint64 internal constant REBATE_WINDOW = 730 days;
    uint64 internal constant DISCOUNT_WINDOW = 365 days;
    uint64 internal constant EPOCH_DURATION = 30 days;
    uint32 internal constant TIER_2_MIN_ACTIVE = 15;
    uint32 internal constant TIER_3_MIN_ACTIVE = 50;
    uint16 internal constant MAX_DISCOUNT_BPS = 1_500;
    /// @dev Largest total give-away of any tier, in nominal bps of the total swap fee. The protocol keeps
    ///      3500 nominal bps of that fee; amounts are computed on the gross protocol fee `P` as
    ///      `P * bps / 3500`, so a rebate plus a discount of at most 1500 nominal bps leaves the treasury
    ///      at least 2000/3500 of `P`.
    uint16 internal constant MAX_GIVE_AWAY_BPS = 1_500;
    /// @dev Smallest share of the total swap fee the treasury keeps, in bps.
    uint256 internal constant TREASURY_FLOOR_BPS = 2_000;
    /// @dev Protocol share of the total swap fee. A rebate or discount rate of `x` bps of the total fee
    ///      is paid out of the gross protocol fee as `protocolFee * x / 3_500`, rounded down.
    uint256 internal constant PROTOCOL_SHARE_BPS = 3_500;

    // Settlement paths: which side the request fixes, and which leg carries the protocol fee.
    uint8 internal constant PATH_EXACT_IN_FEE_ON_INPUT = 1;
    uint8 internal constant PATH_EXACT_OUT_FEE_ON_OUTPUT = 2;
    uint8 internal constant PATH_EXACT_IN_FEE_ON_OUTPUT = 3;
    uint8 internal constant PATH_EXACT_OUT_FEE_ON_INPUT = 4;

    // The principals a random run swaps with. Their states when a run opens, in this order: unbound and
    // never traded; bound and never traded; traded, inside both windows; traded, past the discount window.
    uint256 internal constant MAIN_TRADER_COUNT = 4;

    // Pool geometry: one tick-bitmap word spans 256 entries of the tick spacing.
    int24 internal constant TICK_SPACING = 200;
    int24 internal constant WORD_TICKS = 256 * 200;
    /// @dev Ticks a price keeps away from both edges of its word, so that it never sits on an edge.
    int24 internal constant WORD_EDGE_MARGIN_TICKS = 16 * 200;

    // What the random distributions have to be able to reach. Each label counts how often a run got there.
    bytes32 internal constant REACH_SWAPS = keccak256("swaps");
    bytes32 internal constant REACH_SWAP_PATH_1 = keccak256("swap.path.1");
    bytes32 internal constant REACH_SWAP_PATH_2 = keccak256("swap.path.2");
    bytes32 internal constant REACH_SWAP_PATH_3 = keccak256("swap.path.3");
    bytes32 internal constant REACH_SWAP_PATH_4 = keccak256("swap.path.4");
    bytes32 internal constant REACH_REQUEST_ZERO = keccak256("swap.request.zero");
    bytes32 internal constant REACH_REQUEST_DUST = keccak256("swap.request.dust");
    bytes32 internal constant REACH_REQUEST_NEAR_CAPACITY = keccak256("swap.request.nearCapacity");
    bytes32 internal constant REACH_REQUEST_AT_CAPACITY = keccak256("swap.request.atCapacity");
    bytes32 internal constant REACH_REQUEST_PAST_CAPACITY = keccak256("swap.request.pastCapacity");
    bytes32 internal constant REACH_REFUSED_PAST_CAPACITY = keccak256("swap.refused.pastCapacity");
    bytes32 internal constant REACH_REFUSED_BY_THE_DISCOUNT = keccak256("swap.refused.discountDoesNotFit");
    bytes32 internal constant REACH_LANDED_ON_LIMIT = keccak256("swap.landedOnItsPriceLimit");
    bytes32 internal constant REACH_FIRST_TRADE = keccak256("swap.firstTrade");
    bytes32 internal constant REACH_FIRST_TRADE_BOUND = keccak256("swap.firstTrade.leavesTheRefereeBound");
    bytes32 internal constant REACH_FIRST_TRADE_UNBOUND = keccak256("swap.firstTrade.leavesTheRefereeUnbound");
    bytes32 internal constant REACH_DISCOUNT_APPLIED = keccak256("swap.discountApplied");
    bytes32 internal constant REACH_REBATE_ACCRUED = keccak256("swap.rebateAccrued");
    bytes32 internal constant REACH_PAST_DISCOUNT_WINDOW = keccak256("swap.pastDiscountWindow");
    bytes32 internal constant REACH_PAST_REBATE_WINDOW = keccak256("swap.pastRebateWindow");
    bytes32 internal constant REACH_SWAP_TIER_1 = keccak256("swap.tier.1");
    bytes32 internal constant REACH_SWAP_TIER_2 = keccak256("swap.tier.2");
    bytes32 internal constant REACH_SWAP_TIER_3 = keccak256("swap.tier.3");
    bytes32 internal constant REACH_AT_TIME_BOUNDARY = keccak256("swap.atATimeBoundary");
    bytes32 internal constant REACH_CLAIM_PAID = keccak256("claim.paid");
    bytes32 internal constant REACH_CLAIM_NOTHING_PENDING = keccak256("claim.nothingPending");
    bytes32 internal constant REACH_CLAIM_ZERO_RECIPIENT = keccak256("claim.zeroRecipientRefused");
    bytes32 internal constant REACH_SETTING_ZERO = keccak256("setting.zero");
    bytes32 internal constant REACH_SETTING_MAXIMUM = keccak256("setting.maximum");
    bytes32 internal constant REACH_SETTING_TIER_FLOOR = keccak256("setting.atATierFloor");
    bytes32 internal constant REACH_SETTING_REFUSED = keccak256("setting.aboveTheMaximumRefused");
    bytes32 internal constant REACH_WARP_EPOCH_BOUNDARY = keccak256("warp.toAnEpochBoundary");
    bytes32 internal constant REACH_WARP_DISCOUNT_EXPIRY = keccak256("warp.toADiscountExpiry");
    bytes32 internal constant REACH_WARP_REBATE_EXPIRY = keccak256("warp.toARebateExpiry");
    bytes32 internal constant REACH_WARP_EXACT = keccak256("warp.landsWithinASecondOfTheBoundary");
    bytes32 internal constant REACH_BIND_WRITTEN = keccak256("bind.written");
    bytes32 internal constant REACH_BIND_REFUSED = keccak256("bind.refused");
    bytes32 internal constant REACH_ACTIVATION = keccak256("tierHistory.activationSwaps");
}

/// @title ReferralSwapInvariantHandler
/// @notice Random actions on the real referral swap stack, the shadow ledger they are compared with, and
///         the check behind every invariant of the suite.
/// @dev The stack is the production hook, the production Registry behind its proxy, and the real v4
///      PoolManager.
///
///      Every swap is measured twice from one pool state. First a never-bound twin makes the same request
///      with no referrer on its hook data; that run has no referral economics, so its whole protocol fee
///      reaches the treasury. The run is made on a state snapshot that is undone afterwards, so it leaves
///      no trace. Then the trader makes the request. The twin run is where the gross protocol fee `P` and
///      the LP fee are read from: balances, never the fee formulas of the contracts under test. The rebate,
///      the discount and the treasury share the trader should get are then cut out of `P` with the rates of
///      the shadow ledger.
///
///      The shadow ledger is written from the rules in `ReferralRules` and from what the actions asked for,
///      never from the storage of the contracts. Its bindings, trade clocks, activity counts, tiers,
///      discount settings and pending balances are what the state invariant compares the Registry with.
///
///      No action reverts on a failed check: the fuzzer drops a reverted call without a trace. Each check
///      returns a failure text instead, naming the step, the trader and the path, and the invariant
///      functions turn it into a failure. An action body that reverts for any other reason is caught and
///      recorded the same way.
///
///      Single-step precondition. The pool core runs one curve step per tick-bitmap word and rounds the
///      price at the end of every step. A quote that replays the curve once therefore equals the core only
///      while the price path stays inside one word, and only path 2 with a discount depends on such a
///      replay for its LP fee. The fixture pools start mid-word, every request carries a price limit that
///      keeps the price inside a band away from both word edges, and a loud check reports any swap whose
///      price path left its word. A request whose target exactly fills its price limit makes the core take
///      a price-based amount, so such requests are kept off path 2, where the no-referral run would land on
///      the limit; the same check reports them.
contract ReferralSwapInvariantHandler is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    int24 internal constant MIN_LIMIT_DISTANCE_TICKS = 8;
    int24 internal constant MAX_LIMIT_DISTANCE_TICKS = 2_048;
    /// @dev Room a request of a stated size needs in front of it before it is turned around.
    int24 internal constant STATED_LIMIT_MIN_ROOM_TICKS = 1_024;
    uint8 internal constant WORD_EDGE_MARGIN_BITS = 16;

    uint256 internal constant TWIN_INDEX = 4;
    uint256 internal constant AUXILIARY_OFFSET = 5;

    uint256 internal constant BUCKET_ZERO = 0;
    uint256 internal constant BUCKET_DUST = 1;
    uint256 internal constant BUCKET_FRACTION = 2;
    uint256 internal constant BUCKET_NEAR_CAPACITY = 3;
    uint256 internal constant BUCKET_PAST_CAPACITY = 4;
    uint256 internal constant BUCKET_STATED = 5;
    uint256 internal constant DUST_REQUEST_FLOOR = 1_000_000;
    uint256 internal constant DUST_REQUEST_SPAN = 1_000_000_000;

    uint8 internal constant OUTCOME_SETTLES = 0;
    uint8 internal constant OUTCOME_REFUSED_LIKE_THE_TWIN = 1;
    uint8 internal constant OUTCOME_REFUSED_BY_THE_DISCOUNT = 2;

    uint256 internal constant KIND_BALANCES = 0;
    uint256 internal constant KIND_DELTAS = 1;
    uint256 internal constant KIND_LP_FEE = 2;
    uint256 internal constant KIND_PROTOCOL_FEE = 3;
    uint256 internal constant KIND_PRECONDITION = 4;
    uint256 internal constant KIND_BINDING = 5;
    uint256 internal constant KIND_TRADED_UNBOUND = 6;
    uint256 internal constant KIND_ACTIVE_CREDIT = 7;
    uint256 internal constant KIND_GIVE_AWAY_CAP = 8;
    uint256 internal constant KIND_CACHE_BINDING = 9;

    /// @dev Actions a random run may run in total. Each swap costs two real swaps on the v4 core, so past
    ///      this budget every action is a no-op and the state stays as it is.
    uint256 internal constant STEP_BUDGET = 64;
    /// @dev Share, in thousandths of the capacity up to the price limit, of the swaps that build the
    ///      history: small enough to fit whatever the price and the fee are.
    uint256 internal constant HISTORY_SHARE = 20;
    /// @dev Most swaps one activation action runs.
    uint256 internal constant ACTIVATION_SWAPS = 4;

    /// @notice One pool: its key, its two tokens, and the band of ticks its price may move in.
    struct Pool {
        PoolKey key;
        PoolId poolId;
        MockERC20 token0;
        MockERC20 token1;
        int24 bandLowerTick;
        int24 bandUpperTick;
    }

    /// @notice A swap request the handler runs.
    struct SwapSpec {
        /// @dev Index into the trader list: the four principals, then the twin, then the auxiliary referees.
        uint256 traderIndex;
        uint256 poolIndex;
        bool zeroForOne;
        bool exactIn;
        /// @dev True when the request is stated: `amount` itself, or, when `share` is set, that many
        ///      thousandths of the largest request the hook lets through up to the price limit. False when
        ///      the request is picked from `amountSeed`.
        bool stated;
        uint256 amount;
        uint256 share;
        uint256 amountSeed;
        uint256 limitSeed;
        address hint;
        /// @dev True when the request is aimed at the end of the range, so that the price path may leave
        ///      its tick-bitmap word. Only the suite that pins a word crossing states such a request.
        bool toRangeEnd;
    }

    /// @notice Token flows and events of one measured swap.
    struct Run {
        bool reverted;
        /// @notice Innermost error the swap raised, and the hook callback that raised it (zero for the core).
        bytes4 reason;
        bytes4 callback;
        uint160 prePrice;
        uint160 postPrice;
        int16 preWord;
        uint8 preBit;
        int16 postWord;
        uint8 postBit;
        /// @notice The swap ended exactly on the price limit it was given.
        bool landedOnLimit;
        uint256 traderInput;
        uint256 traderOutput;
        /// @notice Input tokens the pool core kept, and output tokens it paid out before any fee was taken.
        uint256 coreInput;
        uint256 grossOutput;
        uint256 treasuryIn;
        uint256 treasuryOut;
        uint256 hookIn;
        uint256 hookOut;
        uint256 custodyIn;
        uint256 custodyOut;
        uint256 lpFeeEvent;
        uint256 protocolFeeEvent;
        uint256 protocolFeeEventCount;
        uint256 rebateEvent;
        uint256 rebateEventCount;
        uint256 discountEvent;
        uint8 discountEventTier;
        uint256 discountEventCount;
        uint256 firstTradeEventCount;
        address firstTradeEventReferrer;
        uint256 boundEventCount;
        address boundEventReferrer;
        uint256 activeEventCount;
        uint64 activeEventEpoch;
        uint8[2] tierEventFrom;
        uint8[2] tierEventTo;
        uint64[2] tierEventEpoch;
        uint256 tierEventCount;
        /// @notice Referrer and currency named by the referral events, and events naming another one.
        address eventReferrer;
        address eventCurrency;
        uint256 eventMismatchCount;
        uint256 otherReferralEventCount;
    }

    /// @notice What the shadow ledger says a swap has to do: which events it logs and which amounts it moves.
    struct Expectation {
        bool firstTrade;
        /// @notice This swap writes the referee's binding: its first trade, carrying a valid address, into
        ///         an empty slot.
        bool bound;
        /// @notice The swap has a referrer, so the hook reports it to the Registry exactly once. The
        ///         referrer can be the swap's own address, which need not be the bound one.
        bool reported;
        address referrer;
        /// @notice Epoch and tier the swap is settled in. The tier is 0 when the Registry does no accounting.
        uint64 epoch;
        uint8 tier;
        uint256 rebate;
        uint256 discount;
        bool activeEvent;
        uint256 tierEventCount;
        uint8[2] tierEventFrom;
        uint8[2] tierEventTo;
        uint64[2] tierEventEpoch;
    }

    /// @notice One swap: the request, both measured runs, and what the shadow ledger expects of it.
    struct SwapRecord {
        uint256 step;
        uint256 timestamp;
        uint256 traderIndex;
        uint256 poolIndex;
        bool zeroForOne;
        bool exactIn;
        bool feeOnInput;
        uint8 path;
        uint256 amountBucket;
        uint256 amount;
        /// @notice Largest request without a discount whose target still fits up to the price limit.
        uint256 capacityRequest;
        address hint;
        address tokenIn;
        address tokenOut;
        address feeCurrency;
        int24 limitTick;
        /// @notice True when the request was aimed at the end of the range, across word edges.
        bool toRangeEnd;
        /// @notice Input the pool core can still take before its price reaches the limit.
        uint256 inputCapacity;
        bool quoteExecutableTrader;
        bool quoteExecutableTwin;
        uint256 feeQuotedTrader;
        uint256 feeQuotedTwin;
        /// @dev 0 settles; 1 is refused exactly like its twin; 2 is refused on path 1 because the discount
        ///      does not fit the room the core input target left.
        uint8 expectedOutcome;
        Expectation shadow;
        /// @notice Gross protocol fee `P` of the request: what the treasury received in the no-referral run.
        uint256 grossProtocolFee;
        /// @notice Core input of one curve-step replay of the undiscounted output target. Filled on path 2
        ///          with a discount, the one place the hook prices the LP fee off a replay.
        uint256 replayedCoreInput;
        Run plain;
        Run real;
    }

    /// @notice One rebate claim as it was asked for and as it went.
    struct ClaimRecord {
        uint256 step;
        address referrer;
        address currency;
        address recipient;
        bool expectedRevert;
        bool reverted;
        bytes4 reason;
        uint256 expectedAmount;
        uint256 returnedAmount;
        uint256 custodyDecrease;
        uint256 hookBalanceDecrease;
        uint256 recipientIncrease;
        uint256 claimedEventCount;
        uint256 claimedEventAmount;
    }

    /// @notice One registrar binding as it was asked for and as it went.
    struct BindRecord {
        uint256 step;
        address referee;
        address referrer;
        bool expectedAnswer;
        bool answered;
        bool expectedBound;
        uint256 boundEventCount;
    }

    /// @notice One discount setting as it was asked for and as it went.
    struct SettingRecord {
        uint256 step;
        address referrer;
        uint16 bps;
        uint256 eventCount;
    }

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
    }

    struct ShadowBinding {
        address referrer;
        uint64 boundAt;
        uint64 firstTradeAt;
    }

    /// @notice Protocol fee one referee added up in one currency during one epoch.
    struct ShadowFee {
        uint64 epoch;
        uint256 amount;
    }

    enum Action {
        None,
        Swap,
        SetDiscount,
        Warp,
        Claim,
        Bind,
        ActivateReferees
    }

    // -----------------------------------------------------------------
    // What the handler is wired to
    // -----------------------------------------------------------------

    IPoolManager internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    IMemeverseReferralRegistry internal registry;
    address internal registryProxy;
    RealV4SwapIntegrator internal integrator;
    ReferralRegistrarMock internal registrar;
    address internal treasury;
    address internal payoutAddress;

    Pool[] internal pools;
    MockERC20[] internal tokens;
    address[] internal referrers;
    address[] internal traders;
    address internal twin;
    /// @dev First auxiliary referee of each referrer in the trader list, and how many there are.
    uint256[] internal auxiliaryFirst;
    uint256[] internal auxiliaryCount;
    /// @notice Referees a registrar binding may name: every trader up to here.
    uint256 internal bindableTraders;
    /// @dev For each settlement path, the pools and directions that realize it, packed as
    ///      `poolIndex * 2 + (zeroForOne ? 1 : 0)`. Index 0 is unused.
    uint8[][] internal pathChoices;

    // -----------------------------------------------------------------
    // The shadow ledger
    // -----------------------------------------------------------------

    mapping(address referee => ShadowBinding) internal shadowBinding;
    /// @notice Referrer and `boundAt` of the one binding write, kept forever. A binding is final, so the
    ///         Registry must still answer these exact values for every referee whose slot was written.
    mapping(address referee => ShadowBinding) internal shadowBoundSnapshot;
    mapping(address referrer => uint16) internal shadowSetting;
    mapping(address referrer => mapping(address currency => uint256)) internal shadowPending;
    /// @notice Referees counted active per referrer and epoch.
    mapping(address referrer => mapping(uint64 epoch => uint32)) internal shadowActiveCount;
    mapping(address referee => mapping(address currency => ShadowFee)) internal shadowFee;
    /// @notice Epoch a referee was last counted active in, stored as `epoch + 1`; 0 means never.
    mapping(address referee => uint64) internal shadowCountedEpoch;
    /// @notice Active credits the shadow ledger granted each referee in an epoch, and to which referrer.
    ///         A referee counts at most once per epoch, for the referrer of the swap that crossed the
    ///         threshold.
    mapping(address referee => mapping(uint64 epoch => address)) internal shadowActiveCreditReferrer;
    /// @notice Every credit granted in the current epoch, summed across referees and referrers. The
    ///         Registry's `activeCount` sums of the epoch must match it, which no double credit can.
    mapping(uint64 epoch => uint256) internal shadowCreditTotal;

    /// @notice One referee and epoch an active credit was granted in, tracked once so a check can walk the
    ///         credits instead of every epoch of every referee.
    struct CreditPair {
        address referee;
        uint64 epoch;
    }

    /// @notice `RefereeActive` events of settled swaps, per referee and epoch, with the referrer each named
    ///         and how many were logged. The invariant of the event is one per referee and epoch, so a
    ///         second one is the observable form of a second `activeCount` increment.
    mapping(address referee => mapping(uint64 epoch => uint256)) internal liveActiveCreditCount;
    mapping(address referee => mapping(uint64 epoch => address)) internal liveActiveCreditReferrer;
    CreditPair[] internal liveCreditPairs;
    mapping(address referee => mapping(uint64 epoch => bool)) internal liveCreditPairTracked;
    /// @notice Referees whose binding slot was written, so the immutability check covers every write.
    address[] internal writtenBindings;
    mapping(address referee => bool) internal writtenBindingTracked;
    /// @notice Referees that reached `TRADED_UNBOUND`, the one state a first trade can leave final.
    address[] internal tradedUnboundReferees;
    /// @notice Referees whose trade clock the shadow ledger started, so their hook cache must be resolved.
    address[] internal resolvedReferees;
    mapping(address referee => bool) internal resolvedTracked;
    /// @notice Last tier announced for a referrer. History only: tiers are computed live.
    mapping(address referrer => uint8) internal shadowLastTier;
    mapping(address currency => uint256) internal shadowThreshold;
    uint64 internal shadowEpochStart;

    // -----------------------------------------------------------------
    // What the handler remembers of the actions
    // -----------------------------------------------------------------

    /// @notice Number of the step being run. Every swap and every fuzzed action opens a new step.
    uint256 public step;
    uint256 internal fuzzSteps;
    uint256 internal stepBudget = STEP_BUDGET;
    Action internal action;

    SwapRecord internal lastSwap;
    ClaimRecord public lastClaim;
    BindRecord public lastBind;
    SettingRecord public lastSetting;

    /// @notice The swap measured last, with the no-referral run it is compared with.
    function lastSwapRecord() external view returns (SwapRecord memory) {
        return lastSwap;
    }

    /// @notice Last swap of each trader on each pool: when its address batch started.
    mapping(uint256 traderIndex => mapping(uint256 poolIndex => uint256 timestamp)) internal lastSwapAt;
    /// @notice LP fees the hook booked per token since the fixture was built, summed from its own events.
    mapping(address token => uint256) internal lpBooked;

    /// @notice First failure of each record-based check, seen while an action ran several swaps.
    string[10] public firstFailure;
    bool public actionReverted;
    string public actionFailure;

    /// @notice How often each boundary was reached; the labels live in `ReferralRules`.
    mapping(bytes32 label => uint256 count) public reach;

    /// @param manager_ The real v4 PoolManager.
    /// @param hook_ The hook proxy.
    /// @param registry_ The Registry proxy.
    /// @param integrator_ Contract the traders swap through.
    /// @param registrar_ Whitelisted registrar.
    /// @param payoutAddress_ A payout destination a referrer may name besides itself.
    constructor(
        IPoolManager manager_,
        MemeverseUniswapHookUpgradeable hook_,
        IMemeverseReferralRegistry registry_,
        RealV4SwapIntegrator integrator_,
        ReferralRegistrarMock registrar_,
        address treasury_,
        address payoutAddress_
    ) {
        manager = manager_;
        hook = hook_;
        registry = registry_;
        registryProxy = address(registry_);
        integrator = integrator_;
        registrar = registrar_;
        treasury = treasury_;
        payoutAddress = payoutAddress_;
        for (uint256 path; path < 5; path++) {
            pathChoices.push();
        }
    }

    // -----------------------------------------------------------------
    // Wiring, used only while the fixture is built
    // -----------------------------------------------------------------

    /// @notice Adds a pool token to the list the checks read balances of.
    function addToken(MockERC20 token) external {
        tokens.push(token);
    }

    /// @notice Adds a pool and the band of ticks its price may move in.
    function addPool(PoolKey memory key, int24 bandLowerTick, int24 bandUpperTick) external {
        Pool storage pool = pools.push();
        pool.key = key;
        pool.poolId = key.toId();
        pool.token0 = MockERC20(Currency.unwrap(key.currency0));
        pool.token1 = MockERC20(Currency.unwrap(key.currency1));
        pool.bandLowerTick = bandLowerTick;
        pool.bandUpperTick = bandUpperTick;
        // The protocol fee is on the input leg when the input is a registered fee currency or the output
        // is not. That rule decides which paths this pool realizes in each direction.
        for (uint256 direction; direction < 2; direction++) {
            bool zeroForOne = direction == 1;
            uint8 packed = uint8((pools.length - 1) * 2 + direction);
            pathChoices[_pathOf(true, _feeOnInput(pool, zeroForOne))].push(packed);
            pathChoices[_pathOf(false, _feeOnInput(pool, zeroForOne))].push(packed);
        }
    }

    /// @notice Adds a referrer: an account that sets a discount and claims rebates.
    function addReferrer(address referrer) external {
        referrers.push(referrer);
        auxiliaryFirst.push();
        auxiliaryCount.push();
    }

    /// @notice Adds a trader: the first four are the principals of the random swaps, the fifth is the
    ///          never-bound twin, the rest are auxiliary referees that only build tier history.
    function addTrader(address trader) external {
        traders.push(trader);
    }

    /// @notice Marks the fifth trader as the twin.
    function markTwin() external {
        twin = traders[TWIN_INDEX];
    }

    /// @notice Makes every trader added so far nameable by a registrar binding, the
    ///         twin excepted. The fixture calls it once the principals and the first referrer's referees
    ///         are added: those referees have not traded when a run opens, so their slots can still be
    ///         written.
    function markBindable() external {
        bindableTraders = traders.length;
    }

    /// @notice Opens the group of auxiliary referees of a referrer: the traders added until
    ///          `closeAuxiliaryReferees` belong to it.
    function openAuxiliaryReferees(uint256 referrerIndex) external {
        auxiliaryFirst[referrerIndex] = traders.length;
    }

    /// @notice Closes the group of auxiliary referees of a referrer.
    function closeAuxiliaryReferees(uint256 referrerIndex) external {
        auxiliaryCount[referrerIndex] = traders.length - auxiliaryFirst[referrerIndex];
    }

    /// @notice Records the activity threshold of a currency as the fixture set it.
    function setShadowThreshold(address currency, uint256 amount) external {
        shadowThreshold[currency] = amount;
    }

    /// @notice Records when the activity clock started.
    function setShadowEpochStart(uint64 start) external {
        shadowEpochStart = start;
    }

    /// @notice Sets how many actions a random run may run; the fixture raises it for scripted sequences.
    function setStepBudget(uint256 budget) external {
        stepBudget = budget;
    }

    /// @notice Address of a referrer.
    function referrerAt(uint256 index) external view returns (address) {
        return referrers[index];
    }

    /// @notice Address of a trader: a principal, the twin, or an auxiliary referee.
    function traderAt(uint256 index) external view returns (address) {
        return traders[index];
    }

    /// @notice How many traders the handler knows.
    function traderCount() external view returns (uint256) {
        return traders.length;
    }

    // -----------------------------------------------------------------
    // History the random runs start from, built through the same actions
    // -----------------------------------------------------------------

    /// @notice Brings the fixture to the state the random runs start from, using only real swaps and real
    ///         Registry calls: one referrer at each tier, and the four principals in four different states.
    /// @dev The activity clock started at `shadowEpochStart`. The run opens 400 days later. By then the
    ///      fourth principal traded 390 days ago: past its discount window, inside its rebate window. The
    ///      third traded 5 days ago, inside both windows. The second is bound by the registrar and never
    ///      traded. The first never traded and is unbound. The second and the third referrer ended the
    ///      epoch before the run with 15 and 50 active referees, so they hold tier 2 and tier 3 on that
    ///      count alone until the run's own activity decides otherwise. Every check is asserted on the way.
    function buildHistory() external {
        uint64 genesis = shadowEpochStart;
        // Pools must be past their launch fee before anything trades on them.
        require(block.timestamp >= genesis + 901, "history: warp past the launch fee first");

        vm.warp(genesis + 10 days);
        _historySwap(3, 0, false, referrers[1]);
        vm.warp(genesis + 362 days);
        _activateAllAuxiliaryReferees(1);
        _activateAllAuxiliaryReferees(2);
        vm.warp(genesis + 395 days);
        _historySwap(2, 0, true, referrers[2]);

        step += 1;
        lastBind = _bindByRegistrar(traders[1], referrers[0]);
        step += 1;
        _setDiscount(referrers[0], 200);
        step += 1;
        _setDiscount(referrers[1], 0);
        step += 1;
        _setDiscount(referrers[2], 1_500);

        vm.warp(genesis + 400 days);
        // The scripted history is not part of a random run.
        fuzzSteps = 0;
    }

    /// @notice Runs one swap of a stated size, aimed at the end of the price range. Only the fixture and
    ///         the scripted tests call it.
    /// @dev With the end of the range as its price limit the swap goes as far as its request takes it,
    ///      across word edges included: this is the request the word-crossing suite is built on.
    function statedSwap(
        uint256 traderIndex,
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        address hint
    ) external {
        step += 1;
        SwapSpec memory request = _statedSwap(traderIndex, poolIndex, zeroForOne, exactIn, amount, hint);
        request.toRangeEnd = true;
        _swap(request);
    }

    // -----------------------------------------------------------------
    // Actions the fuzzer may call
    // -----------------------------------------------------------------

    /// @notice A swap of one of the four principals: any path, either direction, any pool.
    function swap(
        uint256 traderSeed,
        uint256 pathSeed,
        uint256 comboSeed,
        uint256 amountSeed,
        uint256 limitSeed,
        uint256 hintSeed
    ) external {
        if (!_begin(Action.Swap)) return;
        _run(abi.encodeCall(this.doSwap, (traderSeed, pathSeed, comboSeed, amountSeed, limitSeed, hintSeed)));
    }

    /// @notice Body of `swap`.
    function doSwap(
        uint256 traderSeed,
        uint256 pathSeed,
        uint256 comboSeed,
        uint256 amountSeed,
        uint256 limitSeed,
        uint256 hintSeed
    ) external {
        SwapSpec memory s;
        s.traderIndex = traderSeed % ReferralRules.MAIN_TRADER_COUNT;
        // The path is drawn first and a pool and direction that realize it second, so that all four paths
        // are drawn as often although more pools charge the fee on the input.
        uint8[] memory choices = pathChoices[1 + pathSeed % 4];
        uint8 choice = choices[comboSeed % choices.length];
        s.poolIndex = uint256(choice) / 2;
        s.zeroForOne = choice % 2 == 1;
        s.exactIn = pathSeed % 4 < 2;
        s.amountSeed = amountSeed;
        s.limitSeed = limitSeed;
        s.hint = _hintOf(s.traderIndex, hintSeed);
        _swap(s);
    }

    /// @notice A referrer stores a new discount setting, sometimes one above the maximum.
    function setDiscount(uint256 referrerSeed, uint256 bpsSeed) external {
        if (!_begin(Action.SetDiscount)) return;
        _run(abi.encodeCall(this.doSetDiscount, (referrerSeed, bpsSeed)));
    }

    /// @notice Body of `setDiscount`.
    function doSetDiscount(uint256 referrerSeed, uint256 bpsSeed) external {
        _setDiscount(referrers[referrerSeed % referrers.length], _discountChoice(bpsSeed));
    }

    /// @notice Time moves on: to an epoch boundary, to the end of a trade clock's discount or rebate
    ///          window, or by a random stretch.
    function warp(uint256 kindSeed, uint256 traderSeed, uint256 offsetSeed, uint256 jumpSeed) external {
        if (!_begin(Action.Warp)) return;
        _run(abi.encodeCall(this.doWarp, (kindSeed, traderSeed, offsetSeed, jumpSeed)));
    }

    /// @notice Body of `warp`.
    function doWarp(uint256 kindSeed, uint256 traderSeed, uint256 offsetSeed, uint256 jumpSeed) external {
        uint256 kind = kindSeed % 5;
        int256 offset = _boundaryOffset(offsetSeed);
        bool toBoundary = kind <= 2;
        uint256 target;
        if (kind == 0) {
            target = shadowEpochStart + (_currentEpoch() + 1) * ReferralRules.EPOCH_DURATION;
        } else if (toBoundary) {
            uint64 firstTradeAt = shadowBinding[traders[traderSeed % ReferralRules.MAIN_TRADER_COUNT]].firstTradeAt;
            // A clock that never started has no boundary: a second ahead instead.
            target = firstTradeAt == 0
                ? block.timestamp + 1
                : firstTradeAt + (kind == 1 ? ReferralRules.DISCOUNT_WINDOW : ReferralRules.REBATE_WINDOW);
        } else {
            target = block.timestamp + 1 + jumpSeed % (kind == 3 ? 400 days : 3_600);
        }
        // Time never moves backwards. A boundary that already passed is not visited again, and a jump
        // that would land before it only reaches the earliest time allowed.
        uint256 earliest = block.timestamp + (toBoundary ? 0 : 1);
        target = uint256(int256(target) + offset);
        if (target >= earliest && toBoundary) {
            _count(
                kind == 0
                    ? ReferralRules.REACH_WARP_EPOCH_BOUNDARY
                    : (kind == 1 ? ReferralRules.REACH_WARP_DISCOUNT_EXPIRY : ReferralRules.REACH_WARP_REBATE_EXPIRY)
            );
            if (offset >= -1 && offset <= 1) _count(ReferralRules.REACH_WARP_EXACT);
        }
        if (target < earliest) target = earliest;
        vm.warp(target);
    }

    /// @notice A referrer claims its pending rebate, sometimes to the zero address.
    function claim(uint256 referrerSeed, uint256 currencySeed, uint256 recipientSeed) external {
        if (!_begin(Action.Claim)) return;
        _run(abi.encodeCall(this.doClaim, (referrerSeed, currencySeed, recipientSeed)));
    }

    /// @notice Body of `claim`.
    function doClaim(uint256 referrerSeed, uint256 currencySeed, uint256 recipientSeed) external {
        address referrer = referrers[referrerSeed % referrers.length];
        uint256 pick = recipientSeed % 8;
        address recipient = pick == 0 ? address(0) : (pick % 3 == 0 ? payoutAddress : referrer);
        lastClaim = _claim(referrer, tokens[currencySeed % tokens.length], recipient);
    }

    /// @notice The whitelisted registrar binds a referrer to a referee that may still be bound.
    function bindByRegistrar(uint256 traderSeed, uint256 referrerSeed) external {
        if (!_begin(Action.Bind)) return;
        _run(abi.encodeCall(this.doBind, (traderSeed, referrerSeed)));
    }

    /// @notice Body of `bindByRegistrar`.
    function doBind(uint256 traderSeed, uint256 referrerSeed) external {
        lastBind = _bindByRegistrar(_bindableReferee(traderSeed), referrers[referrerSeed % referrers.length]);
    }

    /// @dev The referee a registrar binding names, drawn over the bindable referees. The twin is left
    ///      out: it has to stay never bound, or its swaps would carry referral economics.
    function _bindableReferee(uint256 traderSeed) private view returns (address) {
        uint256 index = traderSeed % (bindableTraders - 1);
        if (index >= TWIN_INDEX) index += 1;
        return traders[index];
    }

    /// @notice One to four auxiliary referees of one referrer trade, so that the referrer's tier is built
    ///          by real activity in the epoch the run is in.
    function activateReferees(uint256 referrerSeed, uint256 countSeed) external {
        if (!_begin(Action.ActivateReferees)) return;
        _run(abi.encodeCall(this.doActivateReferees, (referrerSeed, countSeed)));
    }

    /// @notice Body of `activateReferees`.
    function doActivateReferees(uint256 referrerSeed, uint256 countSeed) external {
        uint256 referrerIndex = referrerSeed % referrers.length;
        uint256 count = auxiliaryCount[referrerIndex];
        uint256 swaps = 1 + countSeed % ACTIVATION_SWAPS;
        for (uint256 i = 0; i < swaps && count != 0; i++) {
            // Round robin over the referees of that referrer: one that is already active in this epoch
            // only adds a fee, one that is not may tip over the threshold.
            uint256 traderIndex = auxiliaryFirst[referrerIndex] + (i + countSeed / ACTIVATION_SWAPS) % count;
            SwapSpec memory s = _historyRequest(traderIndex, 0, true, referrers[referrerIndex]);
            step += 1;
            _swap(s);
            // An action may run many swaps: the record-based checks run here, while the record is this one.
            _checkInsideTheAction();
            _count(ReferralRules.REACH_ACTIVATION);
        }
    }

    // -----------------------------------------------------------------
    // Running an action
    // -----------------------------------------------------------------

    /// @dev Opens a fuzzed action. Past the budget every action is a no-op.
    function _begin(Action current) private returns (bool) {
        if (fuzzSteps >= stepBudget) return false;
        fuzzSteps += 1;
        step += 1;
        action = current;
        return true;
    }

    /// @dev Runs the body of an action. A revert would be dropped by the fuzzer without a trace, so it is
    ///      caught here and kept: the state goes back to what it was before the body, shadow ledger
    ///      included, and the run goes on.
    function _run(bytes memory body) private {
        (bool ok, bytes memory returned) = address(this).call(body);
        if (!ok && !actionReverted) {
            actionReverted = true;
            actionFailure = string.concat(
                "step ", vm.toString(step), ": action ", _actionName(), " reverted with ", vm.toString(returned)
            );
        }
    }

    function _actionName() private view returns (string memory) {
        if (action == Action.Swap) return "swap";
        if (action == Action.SetDiscount) return "setDiscount";
        if (action == Action.Warp) return "warp";
        if (action == Action.Claim) return "claim";
        if (action == Action.Bind) return "bindByRegistrar";
        if (action == Action.ActivateReferees) return "activateReferees";
        return "none";
    }

    function _count(bytes32 label) private {
        reach[label] += 1;
    }

    // -----------------------------------------------------------------
    // One swap, measured twice
    // -----------------------------------------------------------------

    function _statedSwap(
        uint256 traderIndex,
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        address hint
    ) private pure returns (SwapSpec memory s) {
        s.traderIndex = traderIndex;
        s.poolIndex = poolIndex;
        s.zeroForOne = zeroForOne;
        s.exactIn = exactIn;
        s.amount = amount;
        s.hint = hint;
        s.stated = true;
    }

    function _historyRequest(uint256 traderIndex, uint256 poolIndex, bool zeroForOne, address hint)
        private
        pure
        returns (SwapSpec memory s)
    {
        s.traderIndex = traderIndex;
        s.poolIndex = poolIndex;
        s.zeroForOne = zeroForOne;
        s.exactIn = true;
        s.hint = hint;
        s.stated = true;
        s.share = HISTORY_SHARE;
    }

    function _historySwap(uint256 traderIndex, uint256 poolIndex, bool zeroForOne, address hint) private {
        step += 1;
        _swap(_historyRequest(traderIndex, poolIndex, zeroForOne, hint));
        _requireEveryCheckHolds();
    }

    /// @notice Measures one swap twice and hands it, with what the shadow ledger expects, to the checks.
    /// @dev The twin run and the swap start from the very same state: the twin runs on a snapshot that is
    ///      undone before the swap, so neither the pool, nor the fee history, nor the Registry keeps a
    ///      trace of it. The swap's own shadow entry is only written when the swap settled: a swap that
    ///      reverts changes nothing, in the shadow ledger as little as in the contracts.
    function _swap(SwapSpec memory s) private {
        address trader = traders[s.traderIndex];
        // The fee of a request depends on the trader's own history for a few seconds after its last swap
        // on the same pool, and the twin has no history. Wait until that has lapsed: then both are
        // quoted the same fee for the same request.
        uint256 earliest = lastSwapAt[s.traderIndex][s.poolIndex] + uint256(DynamicFeeMath.ADDRESS_BATCH_WINDOW_SEC);
        if (block.timestamp < earliest) vm.warp(earliest);

        SwapRecord memory r;
        r.step = step;
        r.timestamp = block.timestamp;
        r.traderIndex = s.traderIndex;
        r.poolIndex = s.poolIndex;
        r.amountBucket = s.stated ? BUCKET_STATED : _bucketOf(s.amountSeed);
        r.hint = s.hint;
        r.exactIn = s.exactIn;

        int24 limitTick;
        if (s.stated) {
            (r.zeroForOne, limitTick) = _limitTickOf(
                s.poolIndex,
                s.zeroForOne,
                uint256(int256(MAX_LIMIT_DISTANCE_TICKS - MIN_LIMIT_DISTANCE_TICKS)),
                STATED_LIMIT_MIN_ROOM_TICKS
            );
        } else {
            (r.zeroForOne, limitTick) = _limitTickOf(s.poolIndex, s.zeroForOne, s.limitSeed, MIN_LIMIT_DISTANCE_TICKS);
        }
        r.limitTick = limitTick;
        r.toRangeEnd = s.toRangeEnd;
        uint160 limitX96 = s.toRangeEnd ? _rangeEndPrice(r.zeroForOne) : TickMath.getSqrtPriceAtTick(limitTick);

        Pool storage pool = pools[s.poolIndex];
        r.feeOnInput = _feeOnInput(pool, r.zeroForOne);
        r.path = _pathOf(s.exactIn, r.feeOnInput);
        (r.tokenIn, r.tokenOut) =
            r.zeroForOne ? (address(pool.token0), address(pool.token1)) : (address(pool.token1), address(pool.token0));
        r.feeCurrency = r.feeOnInput ? r.tokenIn : r.tokenOut;

        r.amount = s.amount;
        if (r.amountBucket == BUCKET_DUST) {
            r.amount = DUST_REQUEST_FLOOR + (s.amountSeed >> 4) % DUST_REQUEST_SPAN;
        } else if (!s.stated && r.amountBucket != BUCKET_ZERO) {
            // The capacity is the twin's: it has no discount. A discounted trader on path 1 then finds
            // that the discount does not fit next to a request close to the capacity.
            r.capacityRequest = _largestExecutableRequest(s.poolIndex, r.zeroForOne, s.exactIn, limitX96, twin);
            r.amount = _requestOf(r.amountBucket, s.amountSeed, r.path, r.capacityRequest);
        }
        if (s.stated && s.share != 0) {
            // A stated share of the capacity follows the price and the fee wherever they are.
            r.capacityRequest = _largestExecutableRequest(s.poolIndex, r.zeroForOne, s.exactIn, limitX96, twin);
            r.amount = r.capacityRequest * s.share / 1_000;
            if (r.amount == 0) r.amount = 1;
        }
        r.inputCapacity = _inputCapacityTo(s.poolIndex, limitX96, r.zeroForOne);

        (r.quoteExecutableTrader, r.feeQuotedTrader) =
            this.quoteRequest(s.poolIndex, r.zeroForOne, s.exactIn, r.amount, limitX96, trader);
        (r.quoteExecutableTwin, r.feeQuotedTwin) =
            this.quoteRequest(s.poolIndex, r.zeroForOne, s.exactIn, r.amount, limitX96, twin);

        SwapParams memory params = SwapParams({
            zeroForOne: r.zeroForOne,
            amountSpecified: s.exactIn ? -int256(r.amount) : int256(r.amount),
            sqrtPriceLimitX96: limitX96
        });

        uint256 snapshot = vm.snapshotState();
        r.plain = _measure(twin, s.poolIndex, params, "", limitX96);
        vm.revertToState(snapshot);

        r.real = _measure(
            trader, s.poolIndex, params, s.hint == address(0) ? bytes("") : abi.encodePacked(s.hint), limitX96
        );

        // P is what the treasury received when nobody was referred: the whole protocol fee of the request.
        r.grossProtocolFee = r.feeOnInput ? r.plain.treasuryIn : r.plain.treasuryOut;
        if (r.plain.reverted) {
            r.expectedOutcome = OUTCOME_REFUSED_LIKE_THE_TWIN;
        } else if (r.real.reverted) {
            // The shadow entry is computed to know the discount that did not fit, and then undone.
            uint256 undo = vm.snapshotState();
            r.shadow = _shadowSettle(trader, s.hint, r.feeCurrency, r.grossProtocolFee);
            vm.revertToState(undo);
            r.expectedOutcome = OUTCOME_REFUSED_BY_THE_DISCOUNT;
        } else {
            r.shadow = _shadowSettle(trader, s.hint, r.feeCurrency, r.grossProtocolFee);
            lpBooked[r.tokenIn] += r.real.lpFeeEvent;
            r.expectedOutcome = OUTCOME_SETTLES;
            if (r.path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT && r.shadow.discount != 0) {
                r.replayedCoreInput = _replayedCoreInput(r);
            }
            lastSwapAt[s.traderIndex][s.poolIndex] = block.timestamp;
        }

        lastSwap = r;
        _countSwap(r);
    }

    /// @notice Whether the hook lets a request through before the swap, and the fee it quotes for it.
    /// @dev Read-only: the hook's quote runs the same plan and the same capacity gate as the swap, and
    ///      answers a request exactly when the swap would settle. It is declared without `view` at the hook,
    ///      because it delegates to a facet, so this is not a view either. Used to find the request that
    ///      fills the capacity, and to check that trader and twin are quoted alike.
    function quoteRequest(
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        uint160 limitX96,
        address account
    ) external returns (bool executable, uint256 feeBps) {
        Pool storage pool = pools[poolIndex];
        PoolId poolId = pool.poolId;
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: limitX96
        });
        try hook.quoteSwapFeeWithContext(
            poolId, params, account, _priceOf(poolId), manager.getLiquidity(poolId), _feeOnInput(pool, zeroForOne)
        ) returns (
            IDynamicFeeFacet.PreparedSwapFee memory quoted
        ) {
            return (true, quoted.feeBps);
        } catch {
            return (false, 0);
        }
    }

    /// @dev Token flows and events of one swap, whether it settled or reverted.
    function _measure(
        address account,
        uint256 poolIndex,
        SwapParams memory params,
        bytes memory hookData,
        uint160 limitX96
    ) private returns (Run memory r) {
        Pool storage pool = pools[poolIndex];
        PoolKey memory key = pool.key;
        MockERC20 tokenIn = params.zeroForOne ? pool.token0 : pool.token1;
        MockERC20 tokenOut = params.zeroForOne ? pool.token1 : pool.token0;
        Balances memory before_ = _balancesOf(account, tokenIn, tokenOut);
        r.prePrice = _priceOf(pool.poolId);
        (r.preWord, r.preBit) = _positionOf(TickMath.getTickAtSqrtPrice(r.prePrice));

        vm.recordLogs();
        try AtomicSessionAccount(account)
            .executeSession(
                hook, address(integrator), abi.encodeCall(RealV4SwapIntegrator.swap, (key, params, account, hookData))
            ) {
            r.reverted = false;
        } catch (bytes memory reason) {
            r.reverted = true;
            (r.reason, r.callback) = _classifyRevert(reason);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // A reverted swap moved nothing, by the rules of the EVM; only a settled one is measured.
        if (!r.reverted) {
            Balances memory after_ = _balancesOf(account, tokenIn, tokenOut);
            r.traderInput = before_.traderIn - after_.traderIn;
            r.traderOutput = after_.traderOut - before_.traderOut;
            r.coreInput = after_.poolIn - before_.poolIn;
            r.grossOutput = before_.poolOut - after_.poolOut;
            r.treasuryIn = after_.treasuryIn - before_.treasuryIn;
            r.treasuryOut = after_.treasuryOut - before_.treasuryOut;
            r.hookIn = after_.hookIn - before_.hookIn;
            r.hookOut = after_.hookOut - before_.hookOut;
            r.custodyIn = after_.custodyIn - before_.custodyIn;
            r.custodyOut = after_.custodyOut - before_.custodyOut;
            r.postPrice = _priceOf(pool.poolId);
            (r.postWord, r.postBit) = _positionOf(TickMath.getTickAtSqrtPrice(r.postPrice));
            r.landedOnLimit = r.postPrice == limitX96;
        }
        _readLogs(logs, account, r);
        // The no-referral run happens on a snapshot that is undone: its events never reach a ledger.
        if (account != twin && !r.reverted) _noteLiveCredits(logs, account);
    }

    /// @dev Records every `RefereeActive` event of a settled swap. The event is exactly the observable form
    ///      of one `activeCount` increment, so a second event for the same referee and epoch is the state
    ///      the once-per-epoch rule forbids, whatever referrer it names.
    function _noteLiveCredits(Vm.Log[] memory logs, address referee) private {
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (
                log.emitter != registryProxy || log.topics.length != 3
                    || log.topics[0] != IMemeverseReferralRegistry.RefereeActive.selector
                    || _indexedAddress(log, 1) != referee
            ) {
                continue;
            }
            uint64 epoch = abi.decode(log.data, (uint64));
            address referrer = _indexedAddress(log, 2);
            liveActiveCreditCount[referee][epoch] += 1;
            liveActiveCreditReferrer[referee][epoch] = referrer;
            if (!liveCreditPairTracked[referee][epoch]) {
                liveCreditPairTracked[referee][epoch] = true;
                liveCreditPairs.push(CreditPair({referee: referee, epoch: epoch}));
            }
        }
    }

    function _balancesOf(address account, MockERC20 tokenIn, MockERC20 tokenOut)
        private
        view
        returns (Balances memory b)
    {
        b.traderIn = tokenIn.balanceOf(account);
        b.traderOut = tokenOut.balanceOf(account);
        b.poolIn = tokenIn.balanceOf(address(manager));
        b.poolOut = tokenOut.balanceOf(address(manager));
        b.treasuryIn = tokenIn.balanceOf(treasury);
        b.treasuryOut = tokenOut.balanceOf(treasury);
        b.hookIn = tokenIn.balanceOf(address(hook));
        b.hookOut = tokenOut.balanceOf(address(hook));
        b.custodyIn = hook.rebateCustodyOf(Currency.wrap(address(tokenIn)));
        b.custodyOut = hook.rebateCustodyOf(Currency.wrap(address(tokenOut)));
    }

    /// @dev The error a swap raised: the innermost one, and the hook callback that raised it. The pool
    ///      core wraps what the hook raised, and the hook wraps what one of its facets raised, so the
    ///      wrappers are unwrapped until an error of their own is left.
    function _classifyRevert(bytes memory reason) private view returns (bytes4 inner, bytes4 callback) {
        callback = bytes4(0);
        bytes memory current = reason;
        for (uint256 depth = 0; depth < 4; depth++) {
            if (current.length < 132 || bytes4(current) != CustomRevert.WrappedError.selector) break;
            bytes memory body = new bytes(current.length - 4);
            for (uint256 i = 0; i < body.length; i++) {
                body[i] = current[i + 4];
            }
            (address target, bytes4 selector, bytes memory nested,) = abi.decode(body, (address, bytes4, bytes, bytes));
            if (target == address(hook)) callback = selector;
            if (nested.length < 4) break;
            current = nested;
        }
        inner = current.length < 4 ? bytes4(0) : bytes4(current);
    }

    /// @dev Reads the hook's fee events and the Registry's referral events out of the logs of one swap.
    function _readLogs(Vm.Log[] memory logs, address trader, Run memory r) private view {
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (log.topics.length == 0) continue;
            if (log.emitter == address(hook)) {
                if (log.topics[0] == IMemeverseUniswapHook.ProtocolFeeCollected.selector) {
                    r.protocolFeeEvent += abi.decode(log.data, (uint256));
                    r.protocolFeeEventCount += 1;
                    address currency = _indexedAddress(log, 2);
                    if (r.eventCurrency == address(0)) {
                        r.eventCurrency = currency;
                    } else if (r.eventCurrency != currency) {
                        r.eventMismatchCount += 1;
                    }
                } else if (log.topics[0] == IMemeverseUniswapHook.LPFeeCollected.selector) {
                    r.lpFeeEvent += abi.decode(log.data, (uint256));
                }
                continue;
            }
            if (log.emitter != registryProxy) continue;
            bytes32 topic = log.topics[0];
            if (topic == IMemeverseReferralRegistry.ReferralRebateAccrued.selector) {
                _noteReferralEvent(log, trader, r);
                r.rebateEvent += abi.decode(log.data, (uint256));
                r.rebateEventCount += 1;
            } else if (topic == IMemeverseReferralRegistry.RefereeDiscountApplied.selector) {
                _noteReferralEvent(log, trader, r);
                (r.discountEvent, r.discountEventTier) = abi.decode(log.data, (uint256, uint8));
                r.discountEventCount += 1;
            } else if (topic == IMemeverseReferralRegistry.RefereeFirstTrade.selector) {
                if (log.topics.length != 3 || _indexedAddress(log, 1) != trader) {
                    r.eventMismatchCount += 1;
                }
                r.firstTradeEventReferrer = _indexedAddress(log, 2);
                r.firstTradeEventCount += 1;
            } else if (topic == IMemeverseReferralRegistry.ReferralBound.selector) {
                if (log.topics.length != 3 || _indexedAddress(log, 1) != trader) {
                    r.eventMismatchCount += 1;
                }
                r.boundEventReferrer = _indexedAddress(log, 2);
                r.boundEventCount += 1;
            } else if (topic == IMemeverseReferralRegistry.RefereeActive.selector) {
                // This one indexes the referee and the referrer only: its epoch is in the data.
                if (log.topics.length != 3 || _indexedAddress(log, 1) != trader) {
                    r.eventMismatchCount += 1;
                } else if (r.eventReferrer != address(0) && r.eventReferrer != _indexedAddress(log, 2)) {
                    r.eventMismatchCount += 1;
                }
                r.activeEventEpoch = abi.decode(log.data, (uint64));
                r.activeEventCount += 1;
            } else if (topic == IMemeverseReferralRegistry.ReferrerTierChanged.selector) {
                if (r.tierEventCount < 2) {
                    (uint8 from, uint8 to, uint64 epoch) = abi.decode(log.data, (uint8, uint8, uint64));
                    r.tierEventFrom[r.tierEventCount] = from;
                    r.tierEventTo[r.tierEventCount] = to;
                    r.tierEventEpoch[r.tierEventCount] = epoch;
                }
                r.tierEventCount += 1;
            } else {
                r.otherReferralEventCount += 1;
            }
        }
    }

    /// @dev A referral event that indexes referee, referrer and currency: all of them must be the swap's.
    function _noteReferralEvent(Vm.Log memory log, address trader, Run memory r) private pure {
        if (log.topics.length != 4 || _indexedAddress(log, 1) != trader) {
            r.eventMismatchCount += 1;
            return;
        }
        address referrer = _indexedAddress(log, 2);
        address currency = _indexedAddress(log, 3);
        if (r.eventReferrer == address(0) && r.eventCurrency == address(0)) {
            r.eventReferrer = referrer;
            r.eventCurrency = currency;
        } else if (r.eventReferrer != referrer || r.eventCurrency != currency) {
            r.eventMismatchCount += 1;
        }
    }

    function _indexedAddress(Vm.Log memory log, uint256 index) private pure returns (address) {
        if (log.topics.length <= index) return address(0);
        return address(uint160(uint256(log.topics[index])));
    }

    // -----------------------------------------------------------------
    // Choosing the request
    // -----------------------------------------------------------------

    function _bucketOf(uint256 seed) private pure returns (uint256) {
        uint256 roll = seed % 16;
        if (roll == 0) return BUCKET_ZERO;
        if (roll <= 3) return BUCKET_DUST;
        if (roll <= 11) return BUCKET_FRACTION;
        if (roll <= 13) return BUCKET_NEAR_CAPACITY;
        return BUCKET_PAST_CAPACITY;
    }

    /// @dev The request of a bucket, as a share of the request that fills the capacity up to the price
    ///      limit, so the sizes follow the pool wherever its price is. Dust is drawn elsewhere.
    function _requestOf(uint256 bucket, uint256 seed, uint8 path, uint256 capacityRequest)
        private
        pure
        returns (uint256 amount)
    {
        // An exact-out request that fills the price limit exactly makes the pool core take a price-based
        // amount instead of its target. On path 2 the LP fee of the discounted swap is priced against the
        // one-step replay of that target, so such a request stays one wei inside the limit; on path 4 it
        // is kept off the limit as well, because what the core fills there is not checked against anything.
        uint256 closest = path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT
            || path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT
            ? 0
            : 1;
        uint256 roll = seed >> 4;
        uint256 back = roll % 64;
        if (back < closest) back = closest;
        if (bucket == BUCKET_NEAR_CAPACITY) {
            if (back >= capacityRequest) return capacityRequest == 0 ? 0 : 1;
            return capacityRequest - back;
        }
        if (bucket == BUCKET_PAST_CAPACITY) return capacityRequest + 1 + roll % 64;
        // A fraction between a billionth and all of it, drawn evenly per decade.
        uint256 numerator = 1 + roll % 10_000;
        uint256 divisor = 10_000 * 10 ** uint256((roll / 10_000) % 6);
        amount = capacityRequest * numerator / divisor;
        uint256 headroom = capacityRequest > closest ? capacityRequest - closest : 0;
        if (amount > headroom) amount = headroom;
        if (amount == 0) amount = 1;
    }

    /// @notice Largest request the hook lets through for an account, whose core target still fits up to
    ///          the price limit.
    /// @dev Input generation only, with the hook's own quote as the oracle: it reverts for a request the
    ///      capacity gate refuses. The request that fills the capacity follows from the capacity and the
    ///      fee, and the fee moves a little with the request: the first estimate is made with the fee
    ///      quoted halfway to the capacity, then up to twice more with the fee quoted at the estimate
    ///      itself. What is left is bracketed from the estimate, the step doubling while the answer stays
    ///      the same, and bisected.
    function _largestExecutableRequest(
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint160 limitX96,
        address account
    ) private returns (uint256 amount) {
        PoolId poolId = pools[poolIndex].poolId;
        OrdinarySwapMath.CapacityResult memory room =
            OrdinarySwapMath.calculateCapacity(manager.getLiquidity(poolId), _priceOf(poolId), zeroForOne, limitX96);
        uint256 gated = exactIn ? room.inputCapacity : room.outputCapacity;
        bool feeOnInput = _feeOnInput(pools[poolIndex], zeroForOne);
        amount = _requestFilling(
            gated, exactIn, feeOnInput, _feeQuoted(poolIndex, zeroForOne, exactIn, gated / 2, limitX96, account)
        );
        for (uint256 pass = 0; pass < 2; pass++) {
            if (!_requestFits(poolIndex, zeroForOne, exactIn, amount, limitX96, account)) break;
            uint256 refined = _requestFilling(
                gated, exactIn, feeOnInput, _feeQuoted(poolIndex, zeroForOne, exactIn, amount, limitX96, account)
            );
            if (refined <= amount || !_requestFits(poolIndex, zeroForOne, exactIn, refined, limitX96, account)) {
                break;
            }
            amount = refined;
        }

        // The boundary is bracketed by a request that fits, `low`, and one that does not, `high`.
        uint256 low;
        uint256 high;
        if (_requestFits(poolIndex, zeroForOne, exactIn, amount, limitX96, account)) {
            low = amount;
            for (high = amount + 1; _requestFits(poolIndex, zeroForOne, exactIn, high, limitX96, account);) {
                low = high;
                high = amount + 2 * (high - amount);
            }
        } else {
            high = amount;
            low = amount > 1 ? amount - 1 : 1;
            for (uint256 back = 1; !_requestFits(poolIndex, zeroForOne, exactIn, low, limitX96, account);) {
                if (low == 1) return 0;
                high = low;
                back *= 2;
                low = amount > back ? amount - back : 1;
            }
        }
        while (high - low > 1) {
            uint256 middle = (low + high) / 2;
            if (_requestFits(poolIndex, zeroForOne, exactIn, middle, limitX96, account)) {
                low = middle;
            } else {
                high = middle;
            }
        }
        amount = low;
    }

    /// @dev The request whose fee-free target fills `gated`, at a fee. An exact-in request leaves the
    ///      core what remains after the fee on the input; an exact-out request with the fee on the output
    ///      makes the pool pay the request and the fee; with the fee on the input the request is the target.
    function _requestFilling(uint256 gated, bool exactIn, bool feeOnInput, uint256 feeBps)
        private
        pure
        returns (uint256)
    {
        OrdinarySwapMath.FeeSplit memory feeSplit = OrdinarySwapMath.deriveFeeSplit(feeBps);
        if (exactIn) {
            uint256 inputFeeBps = feeOnInput ? feeSplit.totalFeeBps : feeSplit.lpFeeBps;
            return FullMath.mulDiv(gated, 10_000, 10_000 - inputFeeBps);
        }
        if (feeOnInput) return gated;
        return FullMath.mulDiv(gated, 10_000 - feeSplit.totalFeeBps, 10_000 - feeSplit.lpFeeBps);
    }

    /// @dev Whether the hook's quote answers for a request of `account`.
    function _requestFits(
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        uint160 limitX96,
        address account
    ) private returns (bool) {
        (bool executable,) = this.quoteRequest(poolIndex, zeroForOne, exactIn, amount, limitX96, account);
        return executable;
    }

    /// @dev The fee the hook quotes for a request of `account`.
    function _feeQuoted(
        uint256 poolIndex,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        uint160 limitX96,
        address account
    ) private returns (uint256) {
        (, uint256 feeBps) = this.quoteRequest(poolIndex, zeroForOne, exactIn, amount, limitX96, account);
        return feeBps;
    }

    /// @notice The price limit of a swap, as a tick.
    /// @dev A random distance ahead of the price, never beyond the band that keeps the price inside one
    ///      tick-bitmap word. Where the price has less room than `minRoom` left in front of it, the swap is
    ///      turned around: the other side of the band always has room.
    function _limitTickOf(uint256 poolIndex, bool zeroForOne, uint256 distanceSeed, int24 minRoom)
        private
        view
        returns (bool direction, int24 limitTick)
    {
        Pool storage pool = pools[poolIndex];
        int24 tick = TickMath.getTickAtSqrtPrice(_priceOf(pool.poolId));
        int24 distance = MIN_LIMIT_DISTANCE_TICKS
            + int24(
                int256(bound(distanceSeed, 0, uint256(int256(MAX_LIMIT_DISTANCE_TICKS - MIN_LIMIT_DISTANCE_TICKS))))
            );
        direction = zeroForOne;
        limitTick = _towardBandEdge(tick, direction, distance, pool.bandLowerTick, pool.bandUpperTick);
        int24 room = direction ? tick - limitTick : limitTick - tick;
        if (room < minRoom) {
            direction = !zeroForOne;
            limitTick = _towardBandEdge(tick, direction, distance, pool.bandLowerTick, pool.bandUpperTick);
        }
    }

    function _towardBandEdge(int24 tick, bool zeroForOne, int24 distance, int24 bandLowerTick, int24 bandUpperTick)
        private
        pure
        returns (int24 limitTick)
    {
        limitTick = zeroForOne ? tick - distance : tick + distance;
        if (limitTick < bandLowerTick) limitTick = bandLowerTick;
        if (limitTick > bandUpperTick) limitTick = bandUpperTick;
    }

    /// @dev The price limit of a request aimed at the end of the range: the core's own bounds.
    function _rangeEndPrice(bool zeroForOne) private pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }

    function _inputCapacityTo(uint256 poolIndex, uint160 limitX96, bool zeroForOne) private view returns (uint256) {
        PoolId poolId = pools[poolIndex].poolId;
        uint160 price = _priceOf(poolId);
        uint128 liquidity = manager.getLiquidity(poolId);
        return zeroForOne
            ? SqrtPriceMath.getAmount0Delta(limitX96, price, liquidity, true)
            : SqrtPriceMath.getAmount1Delta(price, limitX96, liquidity, true);
    }

    function _hintOf(uint256 traderIndex, uint256 hintSeed) private view returns (address hint) {
        uint256 pick = hintSeed % 8;
        if (pick <= 2) return address(0);
        // The trader's own address is an invalid hint: it falls back to the binding and binds nothing.
        if (pick == 7) return traders[traderIndex];
        return referrers[(hintSeed >> 3) % referrers.length];
    }

    /// @dev A discount setting at the values the clamp is decided by, and now and then one above the maximum.
    function _discountChoice(uint256 seed) private pure returns (uint16 bps) {
        uint256 pick = seed % 16;
        if (pick == 15) return uint16(1_501 + (seed >> 8) % 2_000);
        if (pick == 0) return 0;
        if (pick == 1) return ReferralRules.MAX_DISCOUNT_BPS;
        if (pick == 2) return 250;
        if (pick == 3) return 500;
        if (pick == 4) return 750;
        if (pick == 5) return 1_000;
        return uint16((seed >> 8) % (uint256(ReferralRules.MAX_DISCOUNT_BPS) + 1));
    }

    /// @dev Where a time jump lands: a second before, exactly on, a second after, or within a day of its target.
    function _boundaryOffset(uint256 seed) private pure returns (int256 offset) {
        uint256 pick = seed % 4;
        if (pick == 0) return -1;
        if (pick == 1) return 0;
        if (pick == 2) return 1;
        return int256((seed >> 2) % 2 days) - 1 days;
    }

    function _feeOnInput(Pool storage pool, bool zeroForOne) private view returns (bool) {
        address tokenIn = address(zeroForOne ? pool.token0 : pool.token1);
        address tokenOut = address(zeroForOne ? pool.token1 : pool.token0);
        return hook.supportedProtocolFeeCurrencies(tokenIn) || !hook.supportedProtocolFeeCurrencies(tokenOut);
    }

    function _pathOf(bool exactIn, bool feeOnInput) private pure returns (uint8) {
        if (exactIn) {
            return feeOnInput ? ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT : ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT;
        }
        return feeOnInput ? ReferralRules.PATH_EXACT_OUT_FEE_ON_INPUT : ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT;
    }

    function _positionOf(int24 tick) private pure returns (int16 word, uint8 bit) {
        return TickBitmap.position(TickBitmap.compress(tick, ReferralRules.TICK_SPACING));
    }

    /// @dev Current sqrt price of a pool, read from the pool core's own state.
    function _priceOf(PoolId poolId) private view returns (uint160) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        return sqrtPriceX96;
    }

    function _currentEpoch() private view returns (uint64) {
        return (uint64(block.timestamp) - shadowEpochStart) / ReferralRules.EPOCH_DURATION;
    }

    /// @dev The activity epoch that contains `timestamp`, which may be earlier than now.
    function _epochAt(uint256 timestamp) private view returns (uint64) {
        return uint64(timestamp - shadowEpochStart) / ReferralRules.EPOCH_DURATION;
    }

    /// @notice Core input of one curve-step replay of the undiscounted output target, with the core's own
    ///          step math toward the end of the position.
    function _replayedCoreInput(SwapRecord memory r) private view returns (uint256 coreInput) {
        uint160 rangeEndPrice = TickMath.getSqrtPriceAtTick(
            r.zeroForOne ? MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK : MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK
        );
        // The pool holds one full-range position, so its liquidity is the same before and after a swap.
        (, coreInput,,) = SwapMath.computeSwapStep(
            r.plain.prePrice,
            rangeEndPrice,
            manager.getLiquidity(pools[r.poolIndex].poolId),
            int256(r.plain.grossOutput),
            0
        );
    }

    // -----------------------------------------------------------------
    // The other actions
    // -----------------------------------------------------------------

    function _setDiscount(address referrer, uint16 bps) private {
        vm.recordLogs();
        vm.prank(referrer);
        try registry.setReferrerDiscountBps(bps) {
            // The body of a fuzzed action must not revert on a failed rule; a setting above the maximum
            // that was stored is reported by the state check instead.
            lastSetting = SettingRecord({
                step: step,
                referrer: referrer,
                bps: bps,
                eventCount: _countEvents(vm.getRecordedLogs(), IMemeverseReferralRegistry.ReferrerSplitUpdated.selector)
            });
            shadowSetting[referrer] = bps;
            if (bps == 0) _count(ReferralRules.REACH_SETTING_ZERO);
            else if (bps == ReferralRules.MAX_DISCOUNT_BPS) _count(ReferralRules.REACH_SETTING_MAXIMUM);
            else if (bps == 250 || bps == 500) _count(ReferralRules.REACH_SETTING_TIER_FLOOR);
        } catch (bytes memory reason) {
            // Only a setting above the maximum may be refused.
            if (
                bps <= ReferralRules.MAX_DISCOUNT_BPS
                    || bytes4(reason) != IMemeverseReferralRegistry.InvalidDiscount.selector
            ) {
                revert("the discount setting was refused for another reason than the maximum");
            }
            _count(ReferralRules.REACH_SETTING_REFUSED);
        }
    }

    function _claim(address referrer, MockERC20 token, address recipient) private returns (ClaimRecord memory c) {
        address currency = address(token);
        c.step = step;
        c.referrer = referrer;
        c.currency = currency;
        c.recipient = recipient;
        // The zero address is checked before anything is read, so such a claim is always refused.
        c.expectedRevert = recipient == address(0);
        c.expectedAmount = shadowPending[referrer][currency];
        uint256 recipientBefore = recipient == address(0) ? 0 : token.balanceOf(recipient);
        uint256 custodyBefore = hook.rebateCustodyOf(Currency.wrap(currency));
        uint256 hookBalanceBefore = token.balanceOf(address(hook));

        vm.recordLogs();
        vm.prank(referrer);
        try registry.claimRebate(currency, recipient) returns (uint256 amount) {
            c.reverted = false;
            c.returnedAmount = amount;
            shadowPending[referrer][currency] = 0;
        } catch (bytes memory reason) {
            c.reverted = true;
            c.reason = bytes4(reason);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();

        c.custodyDecrease = custodyBefore - hook.rebateCustodyOf(Currency.wrap(currency));
        c.hookBalanceDecrease = hookBalanceBefore - token.balanceOf(address(hook));
        c.recipientIncrease = recipient == address(0) ? 0 : token.balanceOf(recipient) - recipientBefore;
        (c.claimedEventCount, c.claimedEventAmount) = _claimEvents(logs);

        if (c.reverted) {
            if (!c.expectedRevert || c.reason != IMemeverseReferralRegistry.InvalidRecipient.selector) {
                revert("the claim was refused for another reason than the zero recipient");
            }
            _count(ReferralRules.REACH_CLAIM_ZERO_RECIPIENT);
        } else if (c.expectedRevert) {
            revert("a claim to the zero address went through");
        } else if (c.returnedAmount == 0) {
            _count(ReferralRules.REACH_CLAIM_NOTHING_PENDING);
        } else {
            _count(ReferralRules.REACH_CLAIM_PAID);
        }
    }

    function _bindByRegistrar(address referee, address referrer) private returns (BindRecord memory b) {
        b.step = step;
        b.referee = referee;
        b.referrer = referrer;
        ShadowBinding storage binding = shadowBinding[referee];
        // A referee that already traded cannot be bound any more, and a binding is final: only an empty
        // slot of a referee that has not traded takes the referrer.
        if (binding.firstTradeAt == 0) {
            b.expectedBound = binding.referrer == address(0);
            b.expectedAnswer = b.expectedBound;
        }

        vm.recordLogs();
        b.answered = registrar.bind(referee, referrer);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        b.boundEventCount = _countEvents(logs, IMemeverseReferralRegistry.ReferralBound.selector);

        if (b.expectedBound) {
            _writeBinding(referee, referrer);
            _count(ReferralRules.REACH_BIND_WRITTEN);
        } else {
            _count(ReferralRules.REACH_BIND_REFUSED);
        }
    }

    function _countEvents(Vm.Log[] memory logs, bytes32 topic) private view returns (uint256 count) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == registryProxy && logs[i].topics.length != 0 && logs[i].topics[0] == topic) {
                count += 1;
            }
        }
    }

    /// @dev Amount of the first `ReferralRebateClaimed` event of the logs, next to how many were logged.
    function _claimEvents(Vm.Log[] memory logs) private view returns (uint256 count, uint256 amount) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == registryProxy && logs[i].topics.length != 0
                    && logs[i].topics[0] == IMemeverseReferralRegistry.ReferralRebateClaimed.selector
            ) {
                if (count == 0) amount = abi.decode(logs[i].data, (uint256));
                count += 1;
            }
        }
    }

    function _activateAllAuxiliaryReferees(uint256 referrerIndex) private {
        uint256 count = auxiliaryCount[referrerIndex];
        for (uint256 i = 0; i < count; i++) {
            step += 1;
            _swap(_historyRequest(auxiliaryFirst[referrerIndex] + i, 0, true, referrers[referrerIndex]));
            _requireEveryCheckHolds();
            _count(ReferralRules.REACH_ACTIVATION);
        }
    }

    // -----------------------------------------------------------------
    // What the random distributions reached
    // -----------------------------------------------------------------

    function _countSwap(SwapRecord memory r) private {
        _count(ReferralRules.REACH_SWAPS);
        _count(_pathLabel(r.path));
        if (r.amountBucket == BUCKET_ZERO) {
            _count(ReferralRules.REACH_REQUEST_ZERO);
        } else if (r.amountBucket == BUCKET_DUST) {
            _count(ReferralRules.REACH_REQUEST_DUST);
        } else if (r.amountBucket == BUCKET_PAST_CAPACITY) {
            _count(ReferralRules.REACH_REQUEST_PAST_CAPACITY);
        } else if (r.amountBucket == BUCKET_NEAR_CAPACITY) {
            _count(
                r.amount == r.capacityRequest
                    ? ReferralRules.REACH_REQUEST_AT_CAPACITY
                    : ReferralRules.REACH_REQUEST_NEAR_CAPACITY
            );
        }
        if (r.plain.reverted) {
            // Only a request past the capacity is a refused swap; no request at all is none.
            if (r.amount != 0) _count(ReferralRules.REACH_REFUSED_PAST_CAPACITY);
            return;
        }
        if (r.real.reverted) {
            _count(ReferralRules.REACH_REFUSED_BY_THE_DISCOUNT);
            return;
        }
        if (r.real.landedOnLimit) _count(ReferralRules.REACH_LANDED_ON_LIMIT);
        Expectation memory e = r.shadow;
        if (e.firstTrade) {
            _count(ReferralRules.REACH_FIRST_TRADE);
            _count(
                shadowBinding[traders[r.traderIndex]].referrer != address(0)
                    ? ReferralRules.REACH_FIRST_TRADE_BOUND
                    : ReferralRules.REACH_FIRST_TRADE_UNBOUND
            );
        }
        if (e.discount != 0) _count(ReferralRules.REACH_DISCOUNT_APPLIED);
        if (e.rebate != 0) _count(ReferralRules.REACH_REBATE_ACCRUED);
        if (e.tier == 3) _count(ReferralRules.REACH_SWAP_TIER_3);
        else if (e.tier == 2) _count(ReferralRules.REACH_SWAP_TIER_2);
        else if (e.tier == 1) _count(ReferralRules.REACH_SWAP_TIER_1);
        ShadowBinding memory binding = shadowBinding[traders[r.traderIndex]];
        if (binding.firstTradeAt == 0) return;
        // The clock as it was when the swap settled.
        uint64 firstTradeAt = e.firstTrade ? uint64(r.timestamp) : binding.firstTradeAt;
        uint64 age = uint64(r.timestamp) - firstTradeAt;
        if (e.reported && age >= ReferralRules.DISCOUNT_WINDOW) _count(ReferralRules.REACH_PAST_DISCOUNT_WINDOW);
        if (age >= ReferralRules.REBATE_WINDOW) _count(ReferralRules.REACH_PAST_REBATE_WINDOW);
        // A swap a second around the end of a window or of an epoch exercises the edge of a rule.
        if (_isAtATimeBoundary(r.timestamp, firstTradeAt)) _count(ReferralRules.REACH_AT_TIME_BOUNDARY);
    }

    function _pathLabel(uint8 path) private pure returns (bytes32) {
        if (path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT) return ReferralRules.REACH_SWAP_PATH_1;
        if (path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT) return ReferralRules.REACH_SWAP_PATH_2;
        if (path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT) return ReferralRules.REACH_SWAP_PATH_3;
        return ReferralRules.REACH_SWAP_PATH_4;
    }

    /// @dev Within a second of the end of one of a trade clock's windows, or of an epoch boundary.
    function _isAtATimeBoundary(uint256 timestamp, uint64 firstTradeAt) private view returns (bool) {
        uint64 epochStart = shadowEpochStart + _currentEpoch() * ReferralRules.EPOCH_DURATION;
        uint256[4] memory marks = [
            uint256(firstTradeAt) + ReferralRules.DISCOUNT_WINDOW,
            uint256(firstTradeAt) + ReferralRules.REBATE_WINDOW,
            epochStart,
            epochStart + ReferralRules.EPOCH_DURATION
        ];
        for (uint256 i = 0; i < marks.length; i++) {
            if (timestamp + 1 >= marks[i] && timestamp <= marks[i] + 1) return true;
        }
        return false;
    }

    // -----------------------------------------------------------------
    // The shadow ledger
    // -----------------------------------------------------------------

    /// @dev Accounts one settled swap in the shadow ledger and returns what the swap had to do.
    ///      The order is the Registry's: the trade clock starts and the hint may bind; the referrer of this
    ///      swap is resolved from the hint and the binding; a swap with a referrer is reported, in the tier
    ///      in force at that moment; the rebate is credited; only then does the swap's fee count for the
    ///      referee's activity, which can move the tier of later swaps.
    ///      The hint of a swap is its referrer whenever it is valid, even when the binding names another
    ///      address: everything accounted and announced by the swap follows the hint, and the binding is
    ///      left as it was.
    function _shadowSettle(address referee, address hint, address currency, uint256 protocolFee)
        private
        returns (Expectation memory e)
    {
        ShadowBinding storage binding = shadowBinding[referee];
        bool hintIsValid = hint != address(0) && hint != referee;
        // Resolved before the first-trade write: a hint that binds the slot is the same address, so the
        // order does not change the answer, and every other path leaves the binding untouched.
        address referrer = hintIsValid ? hint : binding.referrer;
        if (binding.firstTradeAt == 0) {
            // The first public swap starts the clock. The hint binds only when it is valid and the slot is
            // empty, and nothing after the first trade ever writes the slot again.
            binding.firstTradeAt = uint64(block.timestamp);
            e.firstTrade = true;
            if (!resolvedTracked[referee]) {
                resolvedTracked[referee] = true;
                resolvedReferees.push(referee);
            }
            if (binding.referrer == address(0) && hintIsValid) {
                _writeBinding(referee, hint);
                e.bound = true;
            } else if (binding.referrer == address(0)) {
                tradedUnboundReferees.push(referee);
            }
        }

        e.referrer = referrer;
        // An unbound referee's swap is not reported: the whole protocol fee is the treasury's.
        if (referrer == address(0)) return e;
        e.reported = true;
        // A currency without a threshold takes no part, whatever the fee.
        if (shadowThreshold[currency] == 0) return e;

        uint64 firstTradeAt = binding.firstTradeAt;
        bool inRebateWindow = block.timestamp < firstTradeAt + ReferralRules.REBATE_WINDOW;
        bool inDiscountWindow = block.timestamp < firstTradeAt + ReferralRules.DISCOUNT_WINDOW;
        // Past both windows nothing is accounted at all.
        if (!inRebateWindow && !inDiscountWindow) return e;

        uint64 epoch = _currentEpoch();
        uint8 tier = _tierOf(_activeReferees(referrer, epoch));
        e.epoch = epoch;
        e.tier = tier;
        _shadowRecordTier(referrer, tier, epoch, e);

        (uint256 rebateBps, uint256 discountBps) = _splitOf(tier, shadowSetting[referrer]);
        if (inRebateWindow) {
            e.rebate = FullMath.mulDiv(protocolFee, rebateBps, ReferralRules.PROTOCOL_SHARE_BPS);
        }
        if (inDiscountWindow) {
            e.discount = FullMath.mulDiv(protocolFee, discountBps, ReferralRules.PROTOCOL_SHARE_BPS);
        }
        if (e.rebate > 0) {
            shadowPending[referrer][currency] += e.rebate;
        }

        if (inRebateWindow) {
            // Each currency adds up on its own, and the first time one reaches the threshold in an epoch
            // the referee counts once for its referrer in that epoch.
            ShadowFee storage fee = shadowFee[referee][currency];
            if (fee.epoch != epoch) {
                fee.epoch = epoch;
                fee.amount = 0;
            }
            fee.amount += protocolFee;
            if (fee.amount >= shadowThreshold[currency] && shadowCountedEpoch[referee] != epoch + 1) {
                shadowCountedEpoch[referee] = epoch + 1;
                shadowActiveCount[referrer][epoch] += 1;
                shadowActiveCreditReferrer[referee][epoch] = referrer;
                shadowCreditTotal[epoch] += 1;
                e.activeEvent = true;
                // The activity of this swap moves the tier of the next one, never of this one.
                _shadowRecordTier(referrer, _tierOf(_activeReferees(referrer, epoch)), epoch, e);
            }
        }
    }

    /// @dev Records the one write of a referee's binding slot and keeps the immutable snapshot the
    ///      binding check compares against. `boundAt` is audit trail only; the trade clock is written
    ///      separately.
    function _writeBinding(address referee, address referrer) private {
        ShadowBinding storage binding = shadowBinding[referee];
        binding.referrer = referrer;
        binding.boundAt = uint64(block.timestamp);
        // The snapshot is taken at the first write and never touched again: a second write would move the
        // live slot away from it and be reported, instead of being copied over.
        if (!writtenBindingTracked[referee]) {
            writtenBindingTracked[referee] = true;
            ShadowBinding storage written = shadowBoundSnapshot[referee];
            written.referrer = referrer;
            written.boundAt = uint64(block.timestamp);
            writtenBindings.push(referee);
        }
    }

    /// @dev Keeps the announced tier of a referrer in step with a freshly computed one.
    function _shadowRecordTier(address referrer, uint8 tier, uint64 epoch, Expectation memory e) private {
        uint8 announced = shadowLastTier[referrer];
        if (announced == tier) return;
        if (e.tierEventCount < 2) {
            e.tierEventFrom[e.tierEventCount] = announced;
            e.tierEventTo[e.tierEventCount] = tier;
            e.tierEventEpoch[e.tierEventCount] = epoch;
        }
        e.tierEventCount += 1;
        shadowLastTier[referrer] = tier;
    }

    /// @dev Active referees that decide a referrer's tier in an epoch: the larger of this epoch's and the
    ///      previous epoch's count. The previous epoch counts as empty in the first epoch.
    function _activeReferees(address referrer, uint64 epoch) private view returns (uint32 active) {
        uint32 current = shadowActiveCount[referrer][epoch];
        uint32 previous = epoch == 0 ? 0 : shadowActiveCount[referrer][epoch - 1];
        return current >= previous ? current : previous;
    }

    function _tierOf(uint32 active) private pure returns (uint8) {
        if (active >= ReferralRules.TIER_3_MIN_ACTIVE) return 3;
        if (active >= ReferralRules.TIER_2_MIN_ACTIVE) return 2;
        return 1;
    }

    /// @dev The give-away of a tier, split by the referrer's setting: the effective discount is the setting
    ///      clamped between the tier's floor and what leaves the tier's minimum rebate.
    function _splitOf(uint8 tier, uint16 setting) private pure returns (uint256 rebateBps, uint256 discountBps) {
        (uint256 carveBps, uint256 floorBps, uint256 minimumRebateBps) = tier == 3
            ? (uint256(1_500), uint256(500), uint256(500))
            : tier == 2 ? (uint256(1_000), uint256(250), uint256(250)) : (uint256(500), uint256(0), uint256(0));
        discountBps = setting;
        if (discountBps < floorBps) {
            discountBps = floorBps;
        } else if (discountBps > carveBps - minimumRebateBps) {
            discountBps = carveBps - minimumRebateBps;
        }
        rebateBps = carveBps - discountBps;
    }

    // -----------------------------------------------------------------
    // Checks. Each returns a failure text, empty when the property holds.
    // -----------------------------------------------------------------

    /// @notice Token conservation across the last swap and the last claim, and the tokens the hook holds.
    function balanceConservationFailure() external view returns (string memory) {
        return _firstFailureOf(_balanceFailure(), firstFailure[KIND_BALANCES]);
    }

    /// @notice The hook's swap deltas equal its takes on every path, and every swap settles or is refused
    ///          exactly where the rules say.
    function hookDeltaFailure() external view returns (string memory) {
        return _firstFailureOf(_deltaFailure(), firstFailure[KIND_DELTAS]);
    }

    /// @notice The LP fee is the same with and without a discount.
    function lpFeeFailure() external view returns (string memory) {
        return _firstFailureOf(_lpFeeFailure(), firstFailure[KIND_LP_FEE]);
    }

    /// @notice The gross protocol fee splits into treasury, rebate and discount as the shadow ledger says,
    ///          and the discount lands on the side the request leaves free.
    function protocolFeeFailure() external view returns (string memory) {
        return _firstFailureOf(_protocolFeeFailure(), firstFailure[KIND_PROTOCOL_FEE]);
    }

    /// @notice The single-step precondition of the wei-for-wei comparisons held.
    function preconditionFailure() external view returns (string memory) {
        return _firstFailureOf(_preconditionFailure(), firstFailure[KIND_PRECONDITION]);
    }

    /// @notice The rebate custody is backed by tokens and equals the pending ledger.
    function custodySolventFailure() external view returns (string memory) {
        return _custodyFailure();
    }

    /// @notice Bindings, trade clocks, tiers, expiries, settings, activity, pending balances and the
    ///          events of the last actions equal the shadow ledger.
    function stateMachineFailure() external view returns (string memory) {
        return _stateMachineFailure();
    }

    /// @notice Every binding written into a referee's empty slot still holds the same referrer and
    ///          `boundAt`.
    function bindingImmutabilityFailure() external view returns (string memory) {
        return _firstFailureOf(_bindingImmutabilityFailure(), firstFailure[KIND_BINDING]);
    }

    /// @notice Every referee whose first trade left it unbound is still unbound.
    function tradedUnboundFailure() external view returns (string memory) {
        return _firstFailureOf(_tradedUnboundFailure(), firstFailure[KIND_TRADED_UNBOUND]);
    }

    /// @notice A referee is counted active at most once in an epoch, for the referrer of the swap that
    ///          crossed the threshold, and every `activeCount` increase is backed by such a credit.
    function activeCreditFailure() external view returns (string memory) {
        return _firstFailureOf(_activeCreditFailure(), firstFailure[KIND_ACTIVE_CREDIT]);
    }

    /// @notice Each settled swap gives away at most 1500/3500 of the gross protocol fee `P` (1500 nominal
    ///          bps of the total fee) and leaves the treasury at least 2000/3500 of `P`.
    function giveAwayCapFailure() external view returns (string memory) {
        return _firstFailureOf(_giveAwayCapFailure(), firstFailure[KIND_GIVE_AWAY_CAP]);
    }

    /// @notice After every swap the hook cache mirrors the Registry binding of the same principal.
    function cacheBindingFailure() external view returns (string memory) {
        return _firstFailureOf(_cacheBindingFailure(), firstFailure[KIND_CACHE_BINDING]);
    }

    /// @notice The bindings of every auxiliary referee equal the shadow ledger.
    function auxiliaryRefereeFailure() external view returns (string memory) {
        for (uint256 i = AUXILIARY_OFFSET; i < traders.length; i++) {
            string memory failure = _bindingFailure(i);
            if (bytes(failure).length != 0) return failure;
        }
        return "";
    }

    /// @dev A failure found while an action ran several swaps outlives the record it was found on.
    function _firstFailureOf(string memory own, string memory remembered) private pure returns (string memory) {
        return bytes(own).length != 0 ? own : remembered;
    }

    function _checkInsideTheAction() private {
        _remember(KIND_BALANCES, _balanceFailure());
        _remember(KIND_DELTAS, _deltaFailure());
        _remember(KIND_LP_FEE, _lpFeeFailure());
        _remember(KIND_PROTOCOL_FEE, _protocolFeeFailure());
        _remember(KIND_PRECONDITION, _preconditionFailure());
        // These are about one swap each, so an action that runs several of them must check every swap
        // before its record is overwritten by the next.
        _remember(KIND_GIVE_AWAY_CAP, _giveAwayCapFailure());
        _remember(KIND_BINDING, _bindingImmutabilityFailure());
        _remember(KIND_TRADED_UNBOUND, _tradedUnboundFailure());
        _remember(KIND_ACTIVE_CREDIT, _activeCreditFailure());
        _remember(KIND_CACHE_BINDING, _cacheBindingFailure());
    }

    function _remember(uint256 kind, string memory failure) private {
        if (bytes(firstFailure[kind]).length == 0) firstFailure[kind] = failure;
    }

    /// @dev Used where the history is built: a broken rule must stop the fixture right there.
    ///      Each check is evaluated once and reverts on its own failure, so the success path does not pay
    ///      for repeated evaluations through eagerly evaluated `require` message arguments.
    function _requireEveryCheckHolds() private view {
        _requireNoFailure(_balanceFailure());
        _requireNoFailure(_deltaFailure());
        _requireNoFailure(_lpFeeFailure());
        _requireNoFailure(_protocolFeeFailure());
        _requireNoFailure(_preconditionFailure());
        _requireNoFailure(_custodyFailure());
        _requireNoFailure(_stateMachineFailure());
        _requireNoFailure(_bindingImmutabilityFailure());
        _requireNoFailure(_tradedUnboundFailure());
        _requireNoFailure(_activeCreditFailure());
        _requireNoFailure(_giveAwayCapFailure());
        _requireNoFailure(_cacheBindingFailure());
    }

    function _requireNoFailure(string memory failure) private pure {
        if (bytes(failure).length != 0) revert(failure);
    }

    // ----- token conservation -----

    function _balanceFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        string memory context = _swapContext(r);
        string memory failure = _runBalanceFailure(context, r.plain, "no-referral run");
        if (bytes(failure).length != 0) return failure;
        failure = _runBalanceFailure(context, r.real, "swap");
        if (bytes(failure).length != 0) return failure;

        // A claim moves the rebate from the custody to the recipient: custody, hook balance and recipient
        // all move by the amount.
        ClaimRecord memory c = lastClaim;
        if (c.step != 0 && !c.reverted && c.returnedAmount != 0) {
            if (c.custodyDecrease != c.recipientIncrease || c.hookBalanceDecrease != c.recipientIncrease) {
                return string.concat(
                    "step ",
                    vm.toString(c.step),
                    ": claim of referrer ",
                    vm.toString(c.referrer),
                    " in token ",
                    vm.toString(c.currency),
                    ": the custody gave up ",
                    vm.toString(c.custodyDecrease),
                    ", the hook paid ",
                    vm.toString(c.hookBalanceDecrease),
                    ", the recipient received ",
                    vm.toString(c.recipientIncrease)
                );
            }
        }
        return _hookHoldingsFailure();
    }

    /// @dev Token flows of one run. Every token the trader paid went to the pool core, the treasury or the
    ///      hook; every token the pool paid out went to the trader, the treasury or the hook; and the
    ///      tokens the hook received are exactly the LP fee it booked plus the rebate custody it credited.
    function _runBalanceFailure(string memory context, Run memory m, string memory which)
        private
        pure
        returns (string memory)
    {
        if (m.reverted) return "";
        string memory prefix = string.concat(context, " [", which, "]: ");
        if (int256(m.traderInput) != int256(m.coreInput) + int256(m.treasuryIn) + int256(m.hookIn)) {
            return string.concat(
                prefix,
                "the input token is not conserved: the trader paid ",
                vm.toString(m.traderInput),
                ", the pool core kept ",
                vm.toString(m.coreInput),
                ", the treasury took ",
                vm.toString(m.treasuryIn),
                ", the hook took ",
                vm.toString(m.hookIn)
            );
        }
        if (int256(m.grossOutput) != int256(m.traderOutput) + int256(m.treasuryOut) + int256(m.hookOut)) {
            return string.concat(
                prefix,
                "the output token is not conserved: the pool core paid ",
                vm.toString(m.grossOutput),
                ", the trader received ",
                vm.toString(m.traderOutput),
                ", the treasury took ",
                vm.toString(m.treasuryOut),
                ", the hook took ",
                vm.toString(m.hookOut)
            );
        }
        if (int256(m.hookIn) != int256(m.lpFeeEvent) + int256(m.custodyIn)) {
            return string.concat(
                prefix,
                "input tokens the hook took (",
                vm.toString(m.hookIn),
                ") are not its booked LP fee (",
                vm.toString(m.lpFeeEvent),
                ") plus its rebate custody (",
                vm.toString(m.custodyIn),
                ")"
            );
        }
        if (m.hookOut != m.custodyOut) {
            return string.concat(
                prefix,
                "output tokens the hook took (",
                vm.toString(m.hookOut),
                ") are not its rebate custody (",
                vm.toString(m.custodyOut),
                ")"
            );
        }
        return "";
    }

    /// @dev The hook holds nothing of its own: for every token, its balance is its rebate custody plus the
    ///      LP fees it booked since the fixture was built.
    function _hookHoldingsFailure() private view returns (string memory) {
        for (uint256 i = 0; i < tokens.length; i++) {
            address token = address(tokens[i]);
            uint256 held = tokens[i].balanceOf(address(hook));
            uint256 attributed = hook.rebateCustodyOf(Currency.wrap(token)) + lpBooked[token];
            if (held != attributed) {
                return string.concat(
                    "step ",
                    vm.toString(step),
                    ": the hook holds ",
                    vm.toString(held),
                    " of token ",
                    vm.toString(token),
                    " but attributes ",
                    vm.toString(attributed),
                    " to rebate custody and booked LP fees"
                );
            }
        }
        return "";
    }

    // ----- the hook's deltas against its takes -----

    function _deltaFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        string memory context = _swapContext(r);
        Run memory m = r.real;
        Run memory p = r.plain;

        if (p.reverted) {
            // Two refusals are asked for: no request at all, and a request past the capacity.
            bool askedFor = (r.amountBucket == BUCKET_ZERO && p.reason == IPoolManager.SwapAmountCannotBeZero.selector)
                || (r.amountBucket == BUCKET_PAST_CAPACITY
                    && p.callback == IHooks.beforeSwap.selector
                    && p.reason == OrdinarySwapMath.FinalTargetNotExecutable.selector);
            if (!askedFor) {
                return string.concat(
                    context,
                    ": the no-referral run was refused with ",
                    _selectorText(p.reason),
                    " raised in ",
                    _selectorText(p.callback),
                    ", which nothing asked for"
                );
            }
            if (m.reason != p.reason || m.callback != p.callback) {
                return string.concat(
                    context,
                    ": the no-referral run was refused with ",
                    _selectorText(p.reason),
                    " and the swap with ",
                    _selectorText(m.reason),
                    " raised in ",
                    _selectorText(m.callback)
                );
            }
            return "";
        }
        if (r.amountBucket == BUCKET_PAST_CAPACITY) {
            return string.concat(context, ": a request past the capacity settled in the no-referral run");
        }
        if (m.reverted) {
            // The one refusal a settling twin does not predict: on path 1 the discount rides inside the
            // core input, and the larger target may not fit the room up to the price limit.
            bool discountDidNotFit = r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT
                && m.callback == IHooks.beforeSwap.selector
                && m.reason == OrdinarySwapMath.FinalTargetNotExecutable.selector
                && int256(p.coreInput) + int256(r.shadow.discount) > int256(r.inputCapacity);
            if (discountDidNotFit) return "";
            return string.concat(
                context,
                ": the swap was refused with ",
                _selectorText(m.reason),
                " raised in ",
                _selectorText(m.callback),
                " although its no-referral run settled (core input ",
                vm.toString(p.coreInput),
                ", discount ",
                vm.toString(r.shadow.discount),
                ", room to the limit ",
                vm.toString(r.inputCapacity),
                ")"
            );
        }

        // Read the hook's two swap deltas off the fund flow. The specified side is the leg the request
        // names: what the trader paid into it beyond the core swap, or what the pool paid out there
        // beyond what the trader received. The unspecified side is the other leg.
        int256 specified =
            r.exactIn ? int256(m.traderInput) - int256(m.coreInput) : int256(m.grossOutput) - int256(m.traderOutput);
        int256 unspecified =
            r.exactIn ? int256(m.grossOutput) - int256(m.traderOutput) : int256(m.traderInput) - int256(m.coreInput);
        // The takes of each leg: what the hook and the treasury received there.
        int256 inputTakes = int256(m.hookIn) + int256(m.treasuryIn);
        int256 outputTakes = int256(m.hookOut) + int256(m.treasuryOut);
        int256 lpFee = int256(m.hookIn) - int256(m.custodyIn);
        int256 feeKept =
            int256(r.feeOnInput ? m.treasuryIn : m.treasuryOut) + int256(r.feeOnInput ? m.custodyIn : m.custodyOut);

        // What each delta must be, path by path. They are not the same shape: the specified delta of
        // path 3 is the LP fee on the input leg and its unspecified delta the protocol fee on the output
        // leg, while path 2 has its specified delta on the output leg and only the LP fee on the input.
        int256 expectedSpecified;
        int256 expectedUnspecified;
        string memory specifiedIs;
        string memory unspecifiedIs;
        // The specified amount is what the request fixes: the input of an exact-in swap, the output of
        // an exact-out one.
        bool specifiedOnInput = r.exactIn;
        if (r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT) {
            expectedSpecified = lpFee + feeKept;
            expectedUnspecified = 0;
            specifiedIs = "the LP fee plus the protocol fee kept, on the input leg";
            unspecifiedIs = "nothing, on the output leg";
        } else if (r.path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT) {
            expectedSpecified = feeKept;
            expectedUnspecified = lpFee;
            specifiedIs = "the protocol fee kept, on the output leg";
            unspecifiedIs = "the LP fee, on the input leg";
        } else if (r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT) {
            expectedSpecified = lpFee;
            expectedUnspecified = feeKept;
            specifiedIs = "the LP fee, on the input leg";
            unspecifiedIs = "the protocol fee kept, on the output leg";
        } else {
            expectedSpecified = 0;
            expectedUnspecified = lpFee + feeKept;
            specifiedIs = "nothing, on the output leg";
            unspecifiedIs = "the LP fee plus the protocol fee kept, on the input leg";
        }
        string memory numbers = string.concat(
            " [specified delta ",
            vm.toString(specified),
            ", unspecified delta ",
            vm.toString(unspecified),
            ", LP fee ",
            vm.toString(lpFee),
            ", protocol fee kept ",
            vm.toString(feeKept),
            "]"
        );
        if (specified != expectedSpecified) {
            return string.concat(context, ": the specified-side delta must be ", specifiedIs, numbers);
        }
        if (unspecified != expectedUnspecified) {
            return string.concat(context, ": the unspecified-side delta must be ", unspecifiedIs, numbers);
        }
        // Per currency, the hook's delta credits equal its takes: the leg without a fee saw no take, and
        // the leg with one saw exactly the delta of that leg.
        if (inputTakes != (specifiedOnInput ? specified : unspecified)) {
            return string.concat(
                context, ": the takes on the input leg (", vm.toString(inputTakes), ") differ from its delta", numbers
            );
        }
        if (outputTakes != (specifiedOnInput ? unspecified : specified)) {
            return string.concat(
                context, ": the takes on the output leg (", vm.toString(outputTakes), ") differ from its delta", numbers
            );
        }
        return "";
    }

    // ----- the LP fee -----

    function _lpFeeFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.plain.reverted || r.real.reverted) return "";
        string memory context = _swapContext(r);
        // The LP fee is what the hook kept in the input token beyond the rebate custody it credited.
        int256 plainLpFee = int256(r.plain.hookIn) - int256(r.plain.custodyIn);
        int256 swapLpFee = int256(r.real.hookIn) - int256(r.real.custodyIn);
        if (plainLpFee != int256(r.plain.lpFeeEvent) || swapLpFee != int256(r.real.lpFeeEvent)) {
            return string.concat(
                context,
                ": tokens the hook kept beyond the rebate custody (no-referral run ",
                vm.toString(plainLpFee),
                ", swap ",
                vm.toString(swapLpFee),
                ") differ from the LP fee it booked (",
                vm.toString(int256(r.plain.lpFeeEvent)),
                ", ",
                vm.toString(int256(r.real.lpFeeEvent)),
                ")"
            );
        }
        if (r.toRangeEnd && r.path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT && r.shadow.discount != 0) {
            // Across a word edge the two LP fees may differ. The no-referral run is priced on the input
            // the core really took; the discounted swap on the one-step replay of the undiscounted target.
            // Each is pinned to its own input with the standard input-side formula.
            (uint256 expectedPlain, uint256 expectedSwap) = _replayLpFees(r);
            if (plainLpFee != int256(expectedPlain) || swapLpFee != int256(expectedSwap)) {
                return string.concat(
                    context,
                    ": across the word edge the LP fee of the no-referral run (",
                    vm.toString(plainLpFee),
                    ") must be the input-side fee of the core input the run took (",
                    vm.toString(expectedPlain),
                    "), and the LP fee of the swap (",
                    vm.toString(swapLpFee),
                    ") the input-side fee of the one-step replay (",
                    vm.toString(expectedSwap),
                    ")"
                );
            }
            return "";
        }
        if (swapLpFee != plainLpFee) {
            return string.concat(
                context,
                ": the discount moved the LP fee: ",
                vm.toString(plainLpFee),
                " without a referral, ",
                vm.toString(swapLpFee),
                " with one"
            );
        }
        return "";
    }

    /// @dev The two LP fees of a path 2 swap with a discount when the price path leaves one curve step:
    ///      the fee on the core input the no-referral run took, and the fee on the one-step replay of the
    ///      undiscounted output target.
    function _replayLpFees(SwapRecord memory r) private pure returns (uint256 plainLpFee, uint256 swapLpFee) {
        // The LP share of the fee is what is left of the total fee once the protocol share is rounded down.
        uint256 lpFeeBps =
            r.feeQuotedTrader - FullMath.mulDiv(r.feeQuotedTrader, ReferralRules.PROTOCOL_SHARE_BPS, 10_000);
        plainLpFee = _inputSideLpFee(r.plain.coreInput, lpFeeBps);
        swapLpFee = _inputSideLpFee(r.replayedCoreInput, lpFeeBps);
    }

    /// @dev Fee-inclusive input of `coreInput` minus the input: the standard input-side LP fee, rounded up.
    function _inputSideLpFee(uint256 coreInput, uint256 lpFeeBps) private pure returns (uint256) {
        return FullMath.mulDivRoundingUp(coreInput, lpFeeBps, 10_000 - lpFeeBps);
    }

    // ----- the gross protocol fee and where the discount lands -----

    function _protocolFeeFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.plain.reverted || r.real.reverted) return "";
        string memory context = _swapContext(r);
        Run memory m = r.real;
        Run memory p = r.plain;
        uint256 protocolFee = r.grossProtocolFee;
        uint256 plainTreasuryFee = r.feeOnInput ? p.treasuryIn : p.treasuryOut;

        // The twin is never bound: it earns nothing and the whole protocol fee is the treasury's.
        if (
            p.custodyIn != 0 || p.custodyOut != 0 || p.rebateEventCount != 0 || p.discountEventCount != 0
                || p.activeEventCount != 0 || p.tierEventCount != 0 || p.boundEventCount != 0
                || p.eventReferrer != address(0)
        ) {
            return string.concat(context, ": the never-bound twin got referral economics in the no-referral run");
        }
        if (p.protocolFeeEvent != plainTreasuryFee || p.protocolFeeEventCount != (plainTreasuryFee > 0 ? 1 : 0)) {
            return string.concat(
                context,
                ": in the no-referral run the treasury received ",
                vm.toString(plainTreasuryFee),
                " and ProtocolFeeCollected logged ",
                vm.toString(p.protocolFeeEvent),
                " ",
                vm.toString(p.protocolFeeEventCount),
                " times"
            );
        }

        uint256 rebate = r.shadow.rebate;
        uint256 discount = r.shadow.discount;
        uint256 treasuryFee = r.feeOnInput ? m.treasuryIn : m.treasuryOut;
        uint256 custodyFee = r.feeOnInput ? m.custodyIn : m.custodyOut;
        if (rebate > protocolFee || discount > protocolFee - rebate) {
            return string.concat(
                context,
                ": rebate (",
                vm.toString(rebate),
                ") plus discount (",
                vm.toString(discount),
                ") exceed the gross protocol fee (",
                vm.toString(protocolFee),
                ")"
            );
        }
        if (custodyFee != rebate) {
            return string.concat(
                context,
                ": the rebate custody grew by ",
                vm.toString(custodyFee),
                " instead of the rebate ",
                vm.toString(rebate),
                " the shadow ledger cuts out of P = ",
                vm.toString(protocolFee)
            );
        }
        if (treasuryFee != protocolFee - rebate - discount) {
            return string.concat(
                context,
                ": the treasury received ",
                vm.toString(treasuryFee),
                " instead of P - rebate - discount = ",
                vm.toString(protocolFee - rebate - discount),
                " (P ",
                vm.toString(protocolFee),
                ", rebate ",
                vm.toString(rebate),
                ", discount ",
                vm.toString(discount),
                ")"
            );
        }
        if (m.protocolFeeEvent != treasuryFee || m.protocolFeeEventCount != (protocolFee > 0 ? 1 : 0)) {
            return string.concat(
                context,
                ": ProtocolFeeCollected logged ",
                vm.toString(m.protocolFeeEvent),
                " ",
                vm.toString(m.protocolFeeEventCount),
                " times where the treasury received ",
                vm.toString(treasuryFee),
                " and P is ",
                vm.toString(protocolFee)
            );
        }
        if (m.rebateEvent != rebate || m.rebateEventCount != (rebate > 0 ? 1 : 0)) {
            return string.concat(
                context,
                ": ReferralRebateAccrued logged ",
                vm.toString(m.rebateEvent),
                " ",
                vm.toString(m.rebateEventCount),
                " times where the rebate is ",
                vm.toString(rebate)
            );
        }
        if (m.discountEvent != discount || m.discountEventCount != (discount > 0 ? 1 : 0)) {
            return string.concat(
                context,
                ": RefereeDiscountApplied logged ",
                vm.toString(m.discountEvent),
                " ",
                vm.toString(m.discountEventCount),
                " times where the discount is ",
                vm.toString(discount)
            );
        }
        if (discount > 0 && m.discountEventTier != r.shadow.tier) {
            return string.concat(
                context,
                ": RefereeDiscountApplied names tier ",
                vm.toString(uint256(m.discountEventTier)),
                " where the swap settled in tier ",
                vm.toString(uint256(r.shadow.tier))
            );
        }
        return _discountLandingFailure(context, r, p, m);
    }

    /// @dev The side the request fixes does not move, and the discount lands on the other side by the
    ///      rule of the path. The core swap moves by the discount only on the two paths that know the fee
    ///      before the swap.
    function _discountLandingFailure(string memory context, SwapRecord memory r, Run memory p, Run memory m)
        private
        pure
        returns (string memory)
    {
        int256 discount = int256(r.shadow.discount);
        string memory side;
        if (r.exactIn) {
            if (int256(m.traderInput) != int256(r.amount) || int256(p.traderInput) != int256(r.amount)) {
                return string.concat(context, ": an exact-in request must pay exactly what it asked");
            }
            side = "the exact-in swap must receive";
            if (r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT) {
                if (int256(m.traderOutput) != int256(p.traderOutput) + discount) {
                    return string.concat(context, ": ", side, " its no-referral output plus the discount");
                }
            } else if (m.traderOutput < p.traderOutput) {
                return string.concat(context, ": ", side, " no less than without a discount");
            }
            if (r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT) {
                if (int256(m.coreInput) != int256(p.coreInput) + discount) {
                    return string.concat(context, ": on path 1 the core input must grow by the discount");
                }
            } else if (m.coreInput != p.coreInput || m.grossOutput != p.grossOutput || m.postPrice != p.postPrice) {
                return string.concat(context, ": on this path the core swap must be the one without a discount");
            }
            return "";
        }
        if (int256(m.traderOutput) != int256(r.amount) || int256(p.traderOutput) != int256(r.amount)) {
            return string.concat(context, ": an exact-out request must receive exactly what it asked");
        }
        if (r.path == ReferralRules.PATH_EXACT_OUT_FEE_ON_INPUT) {
            if (int256(m.traderInput) != int256(p.traderInput) - discount) {
                return string.concat(context, ": the exact-out swap must pay its no-referral input minus the discount");
            }
        } else if (m.traderInput > p.traderInput) {
            return string.concat(context, ": the exact-out swap must pay no more than without a discount");
        }
        if (r.path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT) {
            if (int256(m.grossOutput) != int256(p.grossOutput) - discount) {
                return string.concat(context, ": on path 2 the pool output must shrink by the discount");
            }
            return "";
        }
        if (m.coreInput != p.coreInput || m.grossOutput != p.grossOutput || m.postPrice != p.postPrice) {
            return string.concat(context, ": on this path the core swap must be the one without a discount");
        }
        return "";
    }

    // ----- the single-step precondition -----

    function _preconditionFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        string memory context = _swapContext(r);
        // The twin stands in for the trader only where both are quoted the same fee for the same request.
        if (r.quoteExecutableTrader != r.quoteExecutableTwin) {
            return string.concat(
                context,
                ": the hook's quote lets the request through for one of trader and twin only (trader ",
                vm.toString(r.quoteExecutableTrader),
                ", twin ",
                vm.toString(r.quoteExecutableTwin),
                ")"
            );
        }
        if (r.quoteExecutableTrader && r.feeQuotedTrader != r.feeQuotedTwin) {
            return string.concat(
                context,
                ": trader and never-bound twin are not quoted the same fee (",
                vm.toString(r.feeQuotedTrader),
                " bps against ",
                vm.toString(r.feeQuotedTwin),
                " bps): the trader's own swap history still counts"
            );
        }
        // Only a request aimed at the end of the range is allowed to cross word edges. The no-referral
        // run of such a request is measured over two core steps, so it is not held to one.
        if (r.toRangeEnd) return "";

        // A request that fills the room up to its price limit ends on it. That is harmless on path 1,
        // where the fee is known before the swap, and on path 3, where it is read off the swap. It is
        // not harmless on the exact-out paths, and there the requests are kept one wei inside the limit.
        bool mayLandOnLimit =
            r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT || r.path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT;
        // A refused run has no price path to check.
        if (!r.plain.reverted) {
            string memory failure = _singleStepFailure(context, r.plain, "no-referral run", mayLandOnLimit);
            if (bytes(failure).length != 0) return failure;
        }
        if (r.real.reverted) return "";
        return _singleStepFailure(context, r.real, "swap", mayLandOnLimit);
    }

    /// @dev Loud guard: the price path of a run stayed inside one tick-bitmap word, away from both edges,
    ///      and did not end on its price limit unless that is harmless on its path.
    function _singleStepFailure(string memory context, Run memory m, string memory which, bool mayLandOnLimit)
        private
        pure
        returns (string memory)
    {
        string memory path = string.concat(
            " [",
            which,
            ": tick word ",
            vm.toString(int256(m.preWord)),
            " bit ",
            vm.toString(uint256(m.preBit)),
            " -> word ",
            vm.toString(int256(m.postWord)),
            " bit ",
            vm.toString(uint256(m.postBit)),
            "]"
        );
        if (m.preWord != m.postWord) {
            return string.concat(context, ": the price path left its tick-bitmap word", path);
        }
        if (m.preBit < WORD_EDGE_MARGIN_BITS || m.preBit > 255 - WORD_EDGE_MARGIN_BITS) {
            return string.concat(context, ": the price started too close to a word edge", path);
        }
        if (!m.reverted && (m.postBit < WORD_EDGE_MARGIN_BITS || m.postBit > 255 - WORD_EDGE_MARGIN_BITS)) {
            return string.concat(context, ": the price ended too close to a word edge", path);
        }
        if (m.landedOnLimit && !mayLandOnLimit) {
            return string.concat(context, ": the run ended on its price limit", path);
        }
        return "";
    }

    // ----- custody solvency -----

    /// @dev For every token: the hook holds at least its rebate custody, and the custody equals the sum of
    ///      all pending balances.
    function _custodyFailure() private view returns (string memory) {
        for (uint256 i = 0; i < tokens.length; i++) {
            address token = address(tokens[i]);
            uint256 held = tokens[i].balanceOf(address(hook));
            uint256 custody = hook.rebateCustodyOf(Currency.wrap(token));
            if (held < custody) {
                return string.concat(
                    "step ",
                    vm.toString(step),
                    ": the rebate custody of token ",
                    vm.toString(token),
                    " is ",
                    vm.toString(custody),
                    " but the hook holds only ",
                    vm.toString(held)
                );
            }
            uint256 pending;
            for (uint256 r = 0; r < referrers.length; r++) {
                pending += registry.pendingRebate(referrers[r], token);
            }
            if (custody != pending) {
                return string.concat(
                    "step ",
                    vm.toString(step),
                    ": the rebate custody of token ",
                    vm.toString(token),
                    " is ",
                    vm.toString(custody),
                    " but the pending balances add up to ",
                    vm.toString(pending)
                );
            }
        }
        return "";
    }

    // ----- the state machine against the shadow ledger -----

    function _stateMachineFailure() private view returns (string memory) {
        for (uint256 i = 0; i < ReferralRules.MAIN_TRADER_COUNT; i++) {
            string memory failure = _bindingFailure(i);
            if (bytes(failure).length != 0) return failure;
        }

        uint64 epoch = _currentEpoch();
        for (uint256 i = 0; i < referrers.length; i++) {
            address referrer = referrers[i];
            string memory who = string.concat(
                "step ",
                vm.toString(step),
                ": referrer ",
                vm.toString(referrer),
                " in epoch ",
                vm.toString(uint256(epoch))
            );
            uint32 active = _activeReferees(referrer, epoch);
            uint8 liveTier = registry.referrerTier(referrer);
            if (liveTier != _tierOf(active)) {
                return string.concat(
                    who,
                    ": reads tier ",
                    vm.toString(uint256(liveTier)),
                    " where the shadow ledger counts ",
                    vm.toString(uint256(active)),
                    " active referees, which is tier ",
                    vm.toString(uint256(_tierOf(active)))
                );
            }
            uint16 liveSetting = registry.referralSettings(referrer);
            if (liveSetting != shadowSetting[referrer]) {
                return string.concat(
                    who,
                    ": stores discount setting ",
                    vm.toString(uint256(liveSetting)),
                    " where the shadow ledger has ",
                    vm.toString(uint256(shadowSetting[referrer]))
                );
            }
            for (uint256 t = 0; t < tokens.length; t++) {
                address token = address(tokens[t]);
                uint256 livePending = registry.pendingRebate(referrer, token);
                if (livePending != shadowPending[referrer][token]) {
                    return string.concat(
                        who,
                        ": pending rebate of token ",
                        vm.toString(token),
                        " is ",
                        vm.toString(livePending),
                        " where the shadow ledger has ",
                        vm.toString(shadowPending[referrer][token])
                    );
                }
            }
            // The counts of the previous, the current and the next epoch are what the tier reads.
            for (uint256 e = epoch == 0 ? 0 : epoch - 1; e <= epoch + 1; e++) {
                uint32 liveCount = registry.activeCount(referrer, uint64(e));
                if (liveCount != shadowActiveCount[referrer][uint64(e)]) {
                    return string.concat(
                        who,
                        ": active referee count of epoch ",
                        vm.toString(e),
                        " is ",
                        vm.toString(uint256(liveCount)),
                        " where the shadow ledger counted ",
                        vm.toString(uint256(shadowActiveCount[referrer][uint64(e)]))
                    );
                }
            }
        }

        // Then every other referee a registrar binding may name: their bindings move
        // outside their own swaps.
        for (uint256 i = ReferralRules.MAIN_TRADER_COUNT; i < bindableTraders; i++) {
            string memory failure = _bindingFailure(i);
            if (bytes(failure).length != 0) return failure;
        }
        // Two of the remaining auxiliary referees per step, in turn.
        uint256 rest = traders.length - bindableTraders;
        for (uint256 i = 0; i < 2 && rest != 0; i++) {
            string memory failure = _bindingFailure(bindableTraders + (step * 2 + i) % rest);
            if (bytes(failure).length != 0) return failure;
        }
        return _eventFailure();
    }

    /// @dev Binding, trade clock and hook cache of one referee against the shadow ledger.
    function _bindingFailure(uint256 traderIndex) private view returns (string memory) {
        address referee = traders[traderIndex];
        ShadowBinding memory expected = shadowBinding[referee];
        IMemeverseReferralRegistry.Binding memory live = registry.bindingOf(referee);
        string memory who = string.concat(
            "step ",
            vm.toString(step),
            ": referee ",
            vm.toString(referee),
            " (#",
            vm.toString(traderIndex),
            ", ",
            traderName(traderIndex),
            ")"
        );
        if (
            live.referrer != expected.referrer || live.boundAt != expected.boundAt
                || live.firstTradeAt != expected.firstTradeAt
        ) {
            return string.concat(
                who,
                ": bound to referrer ",
                vm.toString(live.referrer),
                ", at ",
                vm.toString(uint256(live.boundAt)),
                ", first trade at ",
                vm.toString(uint256(live.firstTradeAt)),
                "; the shadow ledger has referrer ",
                vm.toString(expected.referrer),
                ", at ",
                vm.toString(uint256(expected.boundAt)),
                ", first trade at ",
                vm.toString(uint256(expected.firstTradeAt))
            );
        }
        // A clock that never started has no expiry; the two windows run from the first trade.
        uint64 expectedRebateExpiry =
            expected.firstTradeAt == 0 ? 0 : expected.firstTradeAt + ReferralRules.REBATE_WINDOW;
        uint64 expectedDiscountExpiry =
            expected.firstTradeAt == 0 ? 0 : expected.firstTradeAt + ReferralRules.DISCOUNT_WINDOW;
        uint64 liveRebateExpiry = registry.referrerExpiresAt(referee);
        uint64 liveDiscountExpiry = registry.discountExpiresAt(referee);
        bool liveHasTraded = registry.hasTraded(referee);
        if (
            liveHasTraded != (expected.firstTradeAt != 0) || registry.referrerOf(referee) != expected.referrer
                || liveRebateExpiry != expectedRebateExpiry || liveDiscountExpiry != expectedDiscountExpiry
        ) {
            return string.concat(
                who,
                ": has traded ",
                vm.toString(liveHasTraded),
                ", rebate expires at ",
                vm.toString(uint256(liveRebateExpiry)),
                ", discount expires at ",
                vm.toString(uint256(liveDiscountExpiry)),
                "; the shadow ledger has ",
                vm.toString(expected.firstTradeAt != 0),
                ", ",
                vm.toString(uint256(expectedRebateExpiry)),
                ", ",
                vm.toString(uint256(expectedDiscountExpiry))
            );
        }
        // The hook's cache is resolved exactly once the clock started, and then mirrors the binding.
        (address cacheReferrer, uint64 cacheFirstTradeAt, bool resolved) = hook.referralCacheOf(referee);
        bool shouldResolve = expected.firstTradeAt != 0;
        if (
            resolved != shouldResolve || cacheFirstTradeAt != (shouldResolve ? expected.firstTradeAt : 0)
                || (shouldResolve && cacheReferrer != expected.referrer)
        ) {
            return string.concat(
                who,
                ": the hook cache holds referrer ",
                vm.toString(cacheReferrer),
                ", first trade at ",
                vm.toString(uint256(cacheFirstTradeAt)),
                ", resolved ",
                vm.toString(resolved),
                "; the shadow ledger has referrer ",
                vm.toString(expected.referrer),
                ", first trade at ",
                vm.toString(uint256(expected.firstTradeAt)),
                ", resolved ",
                vm.toString(shouldResolve)
            );
        }
        return "";
    }

    /// @dev The events of the last swap, binding and claim against what the shadow ledger says they
    ///      had to be.
    function _eventFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.step != 0 && r.expectedOutcome == OUTCOME_SETTLES) {
            string memory failure = _swapEventFailure(r);
            if (bytes(failure).length != 0) return failure;
        }

        BindRecord memory b = lastBind;
        if (b.step != 0) {
            if (b.answered != b.expectedAnswer || b.boundEventCount != (b.expectedBound ? 1 : 0)) {
                return string.concat(
                    "step ",
                    vm.toString(b.step),
                    ": registrar binding of referee ",
                    vm.toString(b.referee),
                    " to ",
                    vm.toString(b.referrer),
                    ": answered ",
                    vm.toString(b.answered),
                    ", logged ReferralBound ",
                    vm.toString(b.boundEventCount),
                    " times; the rules say answered ",
                    vm.toString(b.expectedAnswer),
                    ", ReferralBound ",
                    vm.toString(b.expectedBound)
                );
            }
        }

        ClaimRecord memory c = lastClaim;
        if (c.step != 0 && !c.reverted) {
            if (
                c.returnedAmount != c.expectedAmount || c.claimedEventCount != (c.expectedAmount > 0 ? 1 : 0)
                    || c.claimedEventAmount != c.expectedAmount
            ) {
                return string.concat(
                    "step ",
                    vm.toString(c.step),
                    ": claim of referrer ",
                    vm.toString(c.referrer),
                    " in token ",
                    vm.toString(c.currency),
                    ": paid ",
                    vm.toString(c.returnedAmount),
                    " and logged ReferralRebateClaimed with amount ",
                    vm.toString(c.claimedEventAmount),
                    " ",
                    vm.toString(c.claimedEventCount),
                    " times; the pending balance was ",
                    vm.toString(c.expectedAmount)
                );
            }
        }

        SettingRecord memory d = lastSetting;
        if (d.step != 0 && d.eventCount != 1) {
            return string.concat(
                "step ",
                vm.toString(d.step),
                ": discount setting of referrer ",
                vm.toString(d.referrer),
                " to ",
                vm.toString(uint256(d.bps)),
                " bps logged ReferrerSplitUpdated ",
                vm.toString(d.eventCount),
                " times"
            );
        }
        return "";
    }

    // ----- the five rules that the attribution of a swap must not break -----

    /// @dev B45. A binding written once keeps its referrer and `boundAt` for the rest of the run. The
    ///      snapshot is taken at the first write, so a later write into the same slot cannot hide by being
    ///      copied over it. The two actions that can write a slot (the last swap and the last registrar
    ///      binding) are checked every time, and a rotating window walks the other slots the run wrote; a
    ///      slot that moves stays moved for every later visit.
    function _bindingImmutabilityFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.step != 0) {
            string memory failure = _writtenBindingFailure(traders[r.traderIndex]);
            if (bytes(failure).length != 0) return failure;
        }
        BindRecord memory b = lastBind;
        if (b.step != 0) {
            string memory failure = _writtenBindingFailure(b.referee);
            if (bytes(failure).length != 0) return failure;
        }
        for (uint256 i = 0; i < 4 && writtenBindings.length != 0; i++) {
            uint256 index = (step + i) % writtenBindings.length;
            string memory failure = _writtenBindingFailure(writtenBindings[index]);
            if (bytes(failure).length != 0) return failure;
        }
        return "";
    }

    /// @dev One written slot against the snapshot taken at its write.
    function _writtenBindingFailure(address referee) private view returns (string memory) {
        ShadowBinding memory written = shadowBoundSnapshot[referee];
        if (written.referrer == address(0)) return "";
        IMemeverseReferralRegistry.Binding memory live = registry.bindingOf(referee);
        if (live.referrer != written.referrer || live.boundAt != written.boundAt) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": the binding of referee ",
                vm.toString(referee),
                " was written as referrer ",
                vm.toString(written.referrer),
                " at ",
                vm.toString(uint256(written.boundAt)),
                " but now reads referrer ",
                vm.toString(live.referrer),
                " at ",
                vm.toString(uint256(live.boundAt))
            );
        }
        return "";
    }

    /// @dev B46. A referee whose first trade carried no valid address keeps an empty slot: later swaps that
    ///      do carry an address attribute that swap alone. The trader of the last swap is the only one the
    ///      action could have bound, so it is checked every time; a rotating window then walks the rest.
    function _tradedUnboundFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.step != 0) {
            string memory failure = _tradedUnboundOfFailure(traders[r.traderIndex]);
            if (bytes(failure).length != 0) return failure;
        }
        for (uint256 i = 0; i < 4 && tradedUnboundReferees.length != 0; i++) {
            uint256 index = (step + i) % tradedUnboundReferees.length;
            string memory failure = _tradedUnboundOfFailure(tradedUnboundReferees[index]);
            if (bytes(failure).length != 0) return failure;
        }
        return "";
    }

    /// @dev One referee that reached `TRADED_UNBOUND`: its slot must still be empty.
    function _tradedUnboundOfFailure(address referee) private view returns (string memory) {
        if (shadowBinding[referee].firstTradeAt == 0 || shadowBinding[referee].referrer != address(0)) return "";
        address live = registry.referrerOf(referee);
        if (live != address(0)) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": referee ",
                vm.toString(referee),
                " reached TRADED_UNBOUND but now reads referrer ",
                vm.toString(live)
            );
        }
        return "";
    }

    /// @dev B47. A referee is counted active at most once in an epoch, always for the referrer of the swap
    ///      that crossed the threshold. Three views must agree: the `RefereeActive` events of the settled
    ///      swaps (at most one per referee and epoch, naming that referrer), the number of credits the
    ///      shadow ledger granted, and the Registry's own `activeCount`s of the current epoch. Credits are
    ///      only ever granted in the epoch of the swap that earns them, so the current epoch is the one an
    ///      action can have changed; a rotating window still walks the pairs the run saw.
    function _activeCreditFailure() private view returns (string memory) {
        for (uint256 i = 0; i < 4 && liveCreditPairs.length != 0; i++) {
            uint256 index = (step + i) % liveCreditPairs.length;
            string memory failure = _activeCreditOfFailure(liveCreditPairs[index]);
            if (bytes(failure).length != 0) return failure;
        }
        // A referee that earned nothing in the shadow ledger but logged an event is a credit it never had;
        // the last swap is the one that would have logged it, in the epoch of its own timestamp.
        SwapRecord memory r = lastSwap;
        if (r.step != 0 && r.expectedOutcome == OUTCOME_SETTLES) {
            CreditPair memory pair = CreditPair({referee: traders[r.traderIndex], epoch: _epochAt(r.timestamp)});
            string memory failure = _activeCreditOfFailure(pair);
            if (bytes(failure).length != 0) return failure;
        }
        // The current epoch is the only one this action can have changed, and there every referrer a swap
        // can name is one of the handler's: a second credit for a referee adds an extra unit here.
        uint64 epoch = _currentEpoch();
        uint256 liveTotal;
        for (uint256 i = 0; i < referrers.length; i++) {
            liveTotal += registry.activeCount(referrers[i], epoch);
        }
        if (liveTotal != shadowCreditTotal[epoch]) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": epoch ",
                vm.toString(uint256(epoch)),
                " holds ",
                vm.toString(liveTotal),
                " active referees across the referrers where ",
                vm.toString(shadowCreditTotal[epoch]),
                " credits were granted"
            );
        }
        return "";
    }

    /// @dev One referee and epoch against the `RefereeActive` events and the shadow ledger's credit.
    function _activeCreditOfFailure(CreditPair memory pair) private view returns (string memory) {
        uint256 live = liveActiveCreditCount[pair.referee][pair.epoch];
        uint256 expectedCount = shadowActiveCreditReferrer[pair.referee][pair.epoch] == address(0) ? 0 : 1;
        if (live != expectedCount) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": referee ",
                vm.toString(pair.referee),
                " logged RefereeActive ",
                vm.toString(live),
                " times in epoch ",
                vm.toString(uint256(pair.epoch)),
                " where the shadow ledger grants ",
                vm.toString(expectedCount),
                " credit"
            );
        }
        if (live == 0) return "";
        address expected = shadowActiveCreditReferrer[pair.referee][pair.epoch];
        address named = liveActiveCreditReferrer[pair.referee][pair.epoch];
        if (named != expected) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": the active credit of referee ",
                vm.toString(pair.referee),
                " in epoch ",
                vm.toString(uint256(pair.epoch)),
                " names referrer ",
                vm.toString(named),
                " where the threshold was crossed under ",
                vm.toString(expected)
            );
        }
        return "";
    }

    /// @dev B48. A settled swap gives away at most 1500/3500 of the gross protocol fee `P` (the
    ///      `MAX_GIVE_AWAY_BPS` cap in nominal bps of the total swap fee) and leaves the treasury at least
    ///      2000/3500 of `P` (the `TREASURY_FLOOR_BPS` nominal floor). The amounts are the ones the swap
    ///      moved, so the bound holds for every tier and every discount setting without trusting the shadow
    ///      ledger.
    function _giveAwayCapFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.step == 0 || r.expectedOutcome != OUTCOME_SETTLES) return "";
        Run memory m = r.real;
        uint256 giveAway = m.rebateEvent + m.discountEvent;
        uint256 cap =
            FullMath.mulDiv(r.grossProtocolFee, ReferralRules.MAX_GIVE_AWAY_BPS, ReferralRules.PROTOCOL_SHARE_BPS);
        if (giveAway > cap) {
            return string.concat(
                _swapContext(r),
                ": rebate plus discount is ",
                vm.toString(giveAway),
                " where the 1500/3500 cap of the gross protocol fee P is ",
                vm.toString(cap)
            );
        }
        uint256 treasuryFloor =
            FullMath.mulDiv(r.grossProtocolFee, ReferralRules.TREASURY_FLOOR_BPS, ReferralRules.PROTOCOL_SHARE_BPS);
        uint256 treasuryKept = r.feeOnInput ? m.treasuryIn : m.treasuryOut;
        if (treasuryKept < treasuryFloor) {
            return string.concat(
                _swapContext(r),
                ": the treasury keeps ",
                vm.toString(treasuryKept),
                " where 2000/3500 of the gross protocol fee P is ",
                vm.toString(treasuryFloor)
            );
        }
        return "";
    }

    /// @dev B49. The hook cache of a referee whose clock started mirrors the Registry binding: the same
    ///      referrer, the same first trade, resolved. The cache is written only when the first swap
    ///      resolves it, so the trader of the last swap and the last registrar binding are checked every
    ///      time, and a rotating window walks the rest of the resolved referees.
    function _cacheBindingFailure() private view returns (string memory) {
        SwapRecord memory r = lastSwap;
        if (r.step != 0) {
            string memory failure = _cacheOfRefereeFailure(traders[r.traderIndex]);
            if (bytes(failure).length != 0) return failure;
        }
        BindRecord memory b = lastBind;
        if (b.step != 0) {
            string memory failure = _cacheOfRefereeFailure(b.referee);
            if (bytes(failure).length != 0) return failure;
        }
        for (uint256 i = 0; i < 2 && resolvedReferees.length != 0; i++) {
            uint256 index = (step + i) % resolvedReferees.length;
            string memory failure = _cacheOfRefereeFailure(resolvedReferees[index]);
            if (bytes(failure).length != 0) return failure;
        }
        return "";
    }

    /// @dev The hook cache of one referee against the Registry binding it mirrors.
    function _cacheOfRefereeFailure(address referee) private view returns (string memory) {
        if (shadowBinding[referee].firstTradeAt == 0) return "";
        IMemeverseReferralRegistry.Binding memory live = registry.bindingOf(referee);
        (address cacheReferrer, uint64 cacheFirstTradeAt, bool resolved) = hook.referralCacheOf(referee);
        if (
            !resolved || cacheReferrer != live.referrer || cacheFirstTradeAt != live.firstTradeAt
                || live.firstTradeAt == 0
        ) {
            return string.concat(
                "step ",
                vm.toString(step),
                ": the hook cache of referee ",
                vm.toString(referee),
                " holds referrer ",
                vm.toString(cacheReferrer),
                ", first trade at ",
                vm.toString(uint256(cacheFirstTradeAt)),
                ", resolved ",
                vm.toString(resolved),
                " where the Registry binding is referrer ",
                vm.toString(live.referrer),
                " at ",
                vm.toString(uint256(live.firstTradeAt))
            );
        }
        return "";
    }

    function _swapEventFailure(SwapRecord memory r) private view returns (string memory) {
        string memory context = _swapContext(r);
        Expectation memory e = r.shadow;
        Run memory m = r.real;
        if (
            m.firstTradeEventCount != (e.firstTrade ? 1 : 0)
                || (e.firstTrade && m.firstTradeEventReferrer != e.referrer)
        ) {
            return string.concat(
                context,
                ": RefereeFirstTrade logged ",
                vm.toString(m.firstTradeEventCount),
                " times with referrer ",
                vm.toString(m.firstTradeEventReferrer),
                "; the swap was a first trade ",
                vm.toString(e.firstTrade),
                " and leaves referrer ",
                vm.toString(e.referrer)
            );
        }
        if (m.boundEventCount != (e.bound ? 1 : 0) || (e.bound && m.boundEventReferrer != e.referrer)) {
            return string.concat(
                context,
                ": ReferralBound logged ",
                vm.toString(m.boundEventCount),
                " times with referrer ",
                vm.toString(m.boundEventReferrer),
                "; expected ",
                vm.toString(e.bound)
            );
        }
        if (m.activeEventCount != (e.activeEvent ? 1 : 0) || (e.activeEvent && m.activeEventEpoch != e.epoch)) {
            return string.concat(
                context,
                ": RefereeActive logged ",
                vm.toString(m.activeEventCount),
                " times for epoch ",
                vm.toString(uint256(m.activeEventEpoch)),
                "; expected ",
                vm.toString(e.activeEvent),
                " in epoch ",
                vm.toString(uint256(e.epoch))
            );
        }
        if (m.tierEventCount != e.tierEventCount) {
            return string.concat(
                context,
                ": ReferrerTierChanged logged ",
                vm.toString(m.tierEventCount),
                " times where the shadow ledger announces ",
                vm.toString(e.tierEventCount)
            );
        }
        for (uint256 i = 0; i < e.tierEventCount && i < 2; i++) {
            if (
                m.tierEventFrom[i] != e.tierEventFrom[i] || m.tierEventTo[i] != e.tierEventTo[i]
                    || m.tierEventEpoch[i] != e.tierEventEpoch[i]
            ) {
                return string.concat(
                    context,
                    ": ReferrerTierChanged number ",
                    vm.toString(i),
                    " went ",
                    vm.toString(uint256(m.tierEventFrom[i])),
                    " -> ",
                    vm.toString(uint256(m.tierEventTo[i])),
                    " in epoch ",
                    vm.toString(uint256(m.tierEventEpoch[i])),
                    "; expected ",
                    vm.toString(uint256(e.tierEventFrom[i])),
                    " -> ",
                    vm.toString(uint256(e.tierEventTo[i])),
                    " in epoch ",
                    vm.toString(uint256(e.tierEventEpoch[i]))
                );
            }
        }
        if (m.eventMismatchCount != 0 || m.otherReferralEventCount != 0) {
            return string.concat(
                context,
                ": referral events naming another referee, referrer or currency: ",
                vm.toString(m.eventMismatchCount),
                ", referral events of another kind: ",
                vm.toString(m.otherReferralEventCount)
            );
        }
        // Every referral event of a swap that paid something names the referrer it was accounted to. A
        // swap that paid nothing, because it was not reported or its shares rounded to zero, logs none.
        address expectedEventReferrer = (e.rebate > 0 || e.discount > 0) ? e.referrer : address(0);
        if (m.eventReferrer != expectedEventReferrer) {
            return string.concat(
                context,
                ": referral events name referrer ",
                vm.toString(m.eventReferrer),
                " where the swap was accounted to ",
                vm.toString(expectedEventReferrer)
            );
        }
        if (m.protocolFeeEventCount != 0 && m.eventCurrency != r.feeCurrency) {
            return string.concat(
                context,
                ": fee events name currency ",
                vm.toString(m.eventCurrency),
                " where the fee is charged in ",
                vm.toString(r.feeCurrency)
            );
        }
        return "";
    }

    // ----- names for the failure texts -----

    /// @notice Name of a trader for the failure texts.
    function traderName(uint256 traderIndex) public pure returns (string memory) {
        if (traderIndex == TWIN_INDEX) return "the never-bound twin";
        if (traderIndex == 0) return "initially unbound";
        if (traderIndex == 1) return "initially bound, never traded";
        if (traderIndex == 2) return "initially traded, inside both windows";
        if (traderIndex == 3) return "initially traded, past the discount window";
        return "auxiliary referee";
    }

    /// @dev Where in the run the swap was, whose it was, on which path, and for how much.
    function _swapContext(SwapRecord memory r) private view returns (string memory) {
        return string.concat(
            "step ",
            vm.toString(r.step),
            ": swap of trader #",
            vm.toString(r.traderIndex),
            " (",
            traderName(r.traderIndex),
            ") at timestamp ",
            vm.toString(r.timestamp),
            ", pool ",
            vm.toString(r.poolIndex),
            ", ",
            r.zeroForOne ? "zeroForOne" : "oneForZero",
            ", path ",
            vm.toString(uint256(r.path)),
            " (",
            _pathName(r.path),
            "), request ",
            vm.toString(r.amount),
            " [",
            _bucketName(r.amountBucket),
            "], referrer ",
            vm.toString(r.shadow.referrer),
            ", setting ",
            vm.toString(uint256(shadowSetting[r.shadow.referrer]))
        );
    }

    function _pathName(uint8 path) private pure returns (string memory) {
        if (path == ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT) return "exact-in, fee on input";
        if (path == ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT) return "exact-out, fee on output";
        if (path == ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT) return "exact-in, fee on output";
        return "exact-out, fee on input";
    }

    function _bucketName(uint256 bucket) private pure returns (string memory) {
        if (bucket == BUCKET_ZERO) return "no request";
        if (bucket == BUCKET_DUST) return "dust";
        if (bucket == BUCKET_FRACTION) return "fraction of the capacity";
        if (bucket == BUCKET_NEAR_CAPACITY) return "near the capacity";
        if (bucket == BUCKET_PAST_CAPACITY) return "past the capacity";
        return "stated size";
    }

    function _selectorText(bytes4 selector) private pure returns (string memory) {
        return vm.toString(abi.encodePacked(selector));
    }
}

/// @title ReferralSwapInvariantFixture
/// @notice The real referral swap stack the invariant suite runs on: the production hook behind its
///         flag-address proxy, the production Registry behind its UUPS proxy, and the real v4 PoolManager.
/// @dev Three pools on six tokens:
///      - pool 0: both tokens are fee currencies, so the protocol fee is always on the input side;
///      - pool 1: only currency1 is a fee currency: the fee is on the output side when currency0 is sold
///        and on the input side the other way;
///      - pool 2: only currency0 is a fee currency, the mirror image of pool 1.
///      Together they realize all four settlement paths in both directions.
///
///      Each pool is seeded to about twice `POOL_LIQUIDITY`. The budgets come from what a full-range
///      position of that liquidity holds at the start price: such a position needs its liquidity times
///      the distance to either end of the range in both tokens, so a fixed token budget would leave a
///      pool with a liquidity of a few wei and no room for a swap of any size.
///
///      Every pool starts in the middle of a tick-bitmap word, and the handler keeps every price inside a
///      band of that word. This contract owns the hook and the Registry and holds the liquidity; a
///      referrer setting a discount or claiming are the only impersonated callers.
abstract contract ReferralSwapInvariantFixture is StdInvariant, HookStorageHelper {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint64 internal constant GENESIS = 1_700_000_000;
    uint256 internal constant TRADER_FUNDING = 1_000_000 ether;
    /// @dev Tokens minted to this contract per pool token: more than the budget of its pool.
    uint256 internal constant LIQUIDITY_FUNDING = 1e38;
    /// @dev Half of the liquidity each pool is seeded with.
    uint128 internal constant POOL_LIQUIDITY = 2.5e18;
    /// @dev Protocol fee one referee must generate in an epoch to count as active, in every fee currency.
    ///      Below the fee of every history swap, and above the fee of a random swap only when that swap
    ///      is of a fair size.
    uint256 internal constant ACTIVITY_THRESHOLD = 1e11;
    uint256 internal constant TOKEN_COUNT = 6;
    uint256 internal constant POOL_COUNT = 3;
    uint256 internal constant REFERRER_COUNT = 3;
    int24 internal constant MID_WORD_TICK = -25_600;

    IPoolManager internal manager;
    MockERC20[] internal stackTokens;
    PoolKey[] internal stackPoolKeys;
    PoolId[] internal stackPoolIds;
    address internal treasury;
    address internal payoutAddress;
    address internal registryProxy;
    IMemeverseReferralRegistry internal registry;
    MemeverseUniswapHookUpgradeable internal hook;
    RealV4SwapIntegrator internal integrator;
    ReferralRegistrarMock internal registrar;
    ReferralSwapInvariantHandler internal handler;

    // -----------------------------------------------------------------
    // Deployment
    // -----------------------------------------------------------------

    /// @notice Deploys and wires the stack, in the order the protocol prescribes: Registry implementation
    ///         and proxy, hook bound to that proxy, owner configuration, pools, trader accounts, handler.
    /// @param allowWordCrossing True only for the suite that pins what happens across a word edge.
    /// @param startTicks Start tick of each pool. Mid-word ticks keep a swap inside one word.
    function _deployStack(bool allowWordCrossing, int24[POOL_COUNT] memory startTicks) internal {
        vm.warp(GENESIS);
        manager = deployRealPoolManager();
        treasury = makeAddr("treasury");
        payoutAddress = makeAddr("rebate-payout");
        for (uint256 i = 0; i < TOKEN_COUNT; i++) {
            stackTokens.push(new MockERC20(_tokenName(i), "TKN", 18));
            stackTokens[i].mint(address(this), LIQUIDITY_FUNDING);
        }

        MemeverseReferralRegistryUpgradeable registryImplementation = new MemeverseReferralRegistryUpgradeable();
        registryProxy = address(
            new ERC1967Proxy(
                address(registryImplementation),
                abi.encodeCall(MemeverseReferralRegistryCore.initialize, (address(this)))
            )
        );
        registry = IMemeverseReferralRegistry(registryProxy);
        address hookProxy = deployHookAtFlagAddress(manager, address(this), treasury, address(this), registryProxy);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        integrator = new RealV4SwapIntegrator(manager);
        registrar = new ReferralRegistrarMock(registryProxy);

        registry.setHook(hookProxy);
        registry.setRegistrar(address(registrar), true);
        hook.setPoolInitializer(address(this));

        for (uint256 i = 0; i < TOKEN_COUNT; i++) {
            stackTokens[i].approve(hookProxy, type(uint256).max);
        }
        _seedPool(0, startTicks[0], 2);
        _seedPool(1, startTicks[1], 1);
        _seedPool(2, startTicks[2], 0);

        handler =
            new ReferralSwapInvariantHandler(manager, hook, registry, integrator, registrar, treasury, payoutAddress);
        for (uint256 i = 0; i < TOKEN_COUNT; i++) {
            handler.addToken(stackTokens[i]);
        }
        for (uint256 i = 0; i < POOL_COUNT; i++) {
            (int24 bandLowerTick, int24 bandUpperTick) = allowWordCrossing
                ? (MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK, MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK)
                : _bandOf(startTicks[i]);
            handler.addPool(stackPoolKeys[i], bandLowerTick, bandUpperTick);
        }
        for (uint256 i = 0; i < REFERRER_COUNT; i++) {
            handler.addReferrer(makeAddr(string.concat("referrer", vm.toString(i))));
        }
        for (uint256 i = 0; i < TOKEN_COUNT; i++) {
            if (registry.activityThreshold(address(stackTokens[i])) != 0) {
                handler.setShadowThreshold(address(stackTokens[i]), ACTIVITY_THRESHOLD);
            }
        }
        handler.setShadowEpochStart(GENESIS);

        for (uint256 i = 0; i < ReferralRules.MAIN_TRADER_COUNT; i++) {
            handler.addTrader(_newFundedAccount(TOKEN_COUNT));
        }
        handler.addTrader(_newFundedAccount(TOKEN_COUNT));
        handler.markTwin();
        // Auxiliary referees only ever trade on pool 0, so they need no other token.
        for (uint256 i = 0; i < REFERRER_COUNT; i++) {
            handler.openAuxiliaryReferees(i);
            for (uint256 j = 0; j < _auxiliaryRefereeCount(i); j++) {
                handler.addTrader(_newFundedAccount(2));
            }
            handler.closeAuxiliaryReferees(i);
            if (i == 0) handler.markBindable();
        }

        // A fresh pool charges its launch fee for a while. Nothing trades before it decayed.
        vm.warp(GENESIS + 901);
    }

    /// @dev Auxiliary referees each referrer can call on to become active by real swaps. The counts stay
    ///      below the tier thresholds, so a tier is only ever reached by the referee count.
    function _auxiliaryRefereeCount(uint256 referrerIndex) private pure returns (uint256) {
        return referrerIndex == 0 ? 8 : referrerIndex == 1 ? 15 : 50;
    }

    function _tokenName(uint256 index) private pure returns (string memory) {
        return string.concat("Token", vm.toString(index));
    }

    /// @dev Current sqrt price of a seeded pool, read from the pool core's own state.
    function _priceOf(uint256 poolIndex) internal view returns (uint160) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(stackPoolIds[poolIndex]);
        return sqrtPriceX96;
    }

    /// @notice Initializes a pool at `startTick`, registers its fee currencies, and seeds it with
    ///         full-range liquidity held by this contract.
    /// @param registeredLegs Which legs are fee currencies: 2 both, 1 only currency1, 0 only currency0.
    function _seedPool(uint256 index, int24 startTick, uint256 registeredLegs) private {
        (Currency currency0, Currency currency1,) =
            MemeversePoolKeyLib.sortedCurrencies(address(stackTokens[2 * index]), address(stackTokens[2 * index + 1]));
        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 0x800000,
            tickSpacing: ReferralRules.TICK_SPACING,
            hooks: IHooks(address(hook))
        });
        uint160 startPrice = TickMath.getSqrtPriceAtTick(startTick);
        hook.authorizePoolInitialization(key, startPrice, false);
        manager.initialize(key, startPrice);

        // A fee currency must be registered at the hook and carry a threshold at the Registry. The other
        // leg is never a fee currency and has no threshold.
        bool register0 = registeredLegs != 1;
        bool register1 = registeredLegs != 0;
        if (register0) {
            hook.setProtocolFeeCurrency(currency0, true);
            registry.setActivityThreshold(Currency.unwrap(currency0), ACTIVITY_THRESHOLD);
        }
        if (register1) {
            hook.setProtocolFeeCurrency(currency1, true);
            registry.setActivityThreshold(Currency.unwrap(currency1), ACTIVITY_THRESHOLD);
        }

        stackPoolKeys.push();
        stackPoolKeys[index] = key;
        stackPoolIds.push();
        stackPoolIds[index] = key.toId();

        // Twice what a position of `POOL_LIQUIDITY` holds: with both budgets doubled the pool gets at
        // least that liquidity, whatever the start price.
        (uint256 amount0Held, uint256 amount1Held) = LiquidityAmounts.getAmountsForLiquidity(
            startPrice, LiquidityQuote.MIN_SQRT_PRICE_X96, LiquidityQuote.MAX_SQRT_PRICE_X96, POOL_LIQUIDITY
        );
        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: currency0,
                currency1: currency1,
                amount0Desired: 2 * amount0Held + 1,
                amount1Desired: 2 * amount1Held + 1,
                to: address(this)
            })
        );
    }

    /// @dev The band of ticks that keeps a price inside the word of `startTick`, away from both edges.
    function _bandOf(int24 startTick) private pure returns (int24 bandLowerTick, int24 bandUpperTick) {
        int24 word = TickBitmap.compress(startTick, ReferralRules.TICK_SPACING) >> 8;
        bandLowerTick = word * ReferralRules.WORD_TICKS + ReferralRules.WORD_EDGE_MARGIN_TICKS;
        bandUpperTick = (word + 1) * ReferralRules.WORD_TICKS - ReferralRules.WORD_EDGE_MARGIN_TICKS - 1;
    }

    /// @dev A contract account funded in the first `tokenCount` tokens, approved to pay the integrator.
    function _newFundedAccount(uint256 tokenCount) internal returns (address account) {
        account = address(new AtomicSessionAccount());
        for (uint256 i = 0; i < tokenCount; i++) {
            stackTokens[i].mint(account, TRADER_FUNDING);
            AtomicSessionAccount(account).approveToken(address(stackTokens[i]), address(integrator), type(uint256).max);
        }
    }

    // -----------------------------------------------------------------
    // Running the checks outside the invariant functions
    // -----------------------------------------------------------------

    /// @dev Asserts every check on the state as it is now. Used where no fuzzer calls the invariants.
    function _assertEveryCheckHolds() internal view {
        _assertHolds(handler.balanceConservationFailure());
        _assertHolds(handler.hookDeltaFailure());
        _assertHolds(handler.lpFeeFailure());
        _assertHolds(handler.protocolFeeFailure());
        _assertHolds(handler.preconditionFailure());
        _assertHolds(handler.custodySolventFailure());
        _assertHolds(handler.stateMachineFailure());
        _assertHolds(handler.bindingImmutabilityFailure());
        _assertHolds(handler.tradedUnboundFailure());
        _assertHolds(handler.activeCreditFailure());
        _assertHolds(handler.giveAwayCapFailure());
        _assertHolds(handler.cacheBindingFailure());
        _assertHolds(handler.actionFailure());
    }

    function _assertHolds(string memory failure) internal pure {
        assertEq(bytes(failure).length, 0, failure);
    }
}

/// @title ReferralSwapInvariantTest
/// @notice Stateful invariant suite of the referral swap settlement on the real v4 stack. After every
///         action of a random sequence it checks token conservation, the hook's delta accounting, the LP
///         fee, the protocol fee split, the solvency of the rebate custody, and the whole referral state
///         machine against a shadow ledger.
/// @dev Each invariant calls the check of the handler named after it. A check runs when the handler has
///      acted since that invariant last looked: past the step budget an action changes nothing, and the
///      default fuzzer depth is far larger than the budget, so most calls are no-ops. A no-op still costs
///      the runner a handler call and one call per invariant: at the default depth of 500 a run makes 436
///      of them around its 64 actions, and most of the time of the campaign goes to them. A depth of 64
///      (`--invariant-depth 64`) makes every call an action.
contract ReferralSwapInvariantTest is ReferralSwapInvariantFixture {
    /// @dev Steps of the scripted sequence that has to reach every boundary.
    uint256 internal constant SCRIPTED_WALK_STEPS = 280;

    /// @dev Last step each invariant checked.
    uint256[12] private stepSeenBy;

    /// @notice Deploys the stack, builds the history the random runs start from, checks that it already
    ///         satisfies every invariant, and targets the handler's six actions.
    function setUp() public {
        int24[POOL_COUNT] memory startTicks = [MID_WORD_TICK, int24(25_600), MID_WORD_TICK];
        _deployStack(false, startTicks);
        handler.buildHistory();
        // The state the random runs start from already satisfies every invariant.
        _assertEveryInvariant();
        _assertHolds(handler.auxiliaryRefereeFailure());

        targetContract(address(handler));
        bytes4[6] memory actions = [
            ReferralSwapInvariantHandler.swap.selector,
            ReferralSwapInvariantHandler.setDiscount.selector,
            ReferralSwapInvariantHandler.warp.selector,
            ReferralSwapInvariantHandler.claim.selector,
            ReferralSwapInvariantHandler.bindByRegistrar.selector,
            ReferralSwapInvariantHandler.activateReferees.selector
        ];
        for (uint256 i = 0; i < actions.length; i++) {
            bytes4[] memory selectors = new bytes4[](1);
            selectors[0] = actions[i];
            targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        }
    }

    // -----------------------------------------------------------------
    // Invariants
    // -----------------------------------------------------------------

    /// @notice No token appears or disappears: what the last swap or claim moved among trader, LP,
    ///         treasury, rebate custody, pool and hook adds up to nothing per token, and the hook holds
    ///         nothing it does not attribute to the LPs or to the rebate custody.
    function invariant_BalancesAreConservedAcrossEverySwapAndClaim() external {
        if (!_actedSince(0)) return;
        _assertHolds(handler.balanceConservationFailure());
    }

    /// @notice The hook's specified-side and unspecified-side swap deltas equal its takes, each on its own
    ///         leg, with the shape of its path; and a swap settles unless the rules refuse it.
    function invariant_HookDeltasEqualItsTakesOnEveryPath() external {
        if (!_actedSince(1)) return;
        _assertHolds(handler.hookDeltaFailure());
    }

    /// @notice The LP fee of a swap is the one the same request pays without a referral, to the wei.
    function invariant_LpFeeIsTheSameWithAndWithoutTheDiscount() external {
        if (!_actedSince(2)) return;
        _assertHolds(handler.lpFeeFailure());
    }

    /// @notice Treasury plus rebate custody plus discount equal the gross protocol fee of the request, each
    ///         part is the one the shadow ledger cuts out of it, the events say the same, and the discount
    ///         lands on the side the request leaves free.
    function invariant_ProtocolFeeSplitsIntoTreasuryRebateAndDiscount() external {
        if (!_actedSince(3)) return;
        _assertHolds(handler.protocolFeeFailure());
    }

    /// @notice The hook holds at least its rebate custody in every token, and the custody equals the sum of
    ///         all pending rebates.
    function invariant_CustodyIsBackedByTokensAndEqualsThePendingLedger() external {
        if (!_actedSince(4)) return;
        _assertHolds(handler.custodySolventFailure());
    }

    /// @notice Bindings, first trades, tiers, expiries, settings, activity, pending balances and events
    ///         equal the shadow ledger after every action.
    function invariant_StateMatchesTheShadowLedger() external {
        if (!_actedSince(5)) return;
        _assertHolds(handler.stateMachineFailure());
    }

    /// @notice Loud guard: every swap's price path stayed inside one tick-bitmap word, away from the edges
    ///         and off its price limit, and trader and twin were quoted the same fee.
    function invariant_SwapPricePathsStayInsideOneTickBitmapWord() external {
        if (!_actedSince(6)) return;
        _assertHolds(handler.preconditionFailure());
    }

    /// @notice No action reverted: the fuzzer would drop such a call without a trace.
    function invariant_EveryActionRanToItsEnd() external view {
        assertFalse(handler.actionReverted(), handler.actionFailure());
    }

    /// @notice Once a referee's binding is written, its referrer and `boundAt` never change, and no
    ///         referee the shadow ledger leaves unbound carries one.
    function invariant_BindingIsWrittenOnceAndNeverChanges() external {
        if (!_actedSince(7)) return;
        _assertHolds(handler.bindingImmutabilityFailure());
    }

    /// @notice A referee whose first trade carried no valid address stays unbound through any later swap
    ///         sequence; an address on those swaps attributes that swap alone.
    function invariant_TradedUnboundRefereesStayUnbound() external {
        if (!_actedSince(8)) return;
        _assertHolds(handler.tradedUnboundFailure());
    }

    /// @notice A referee is counted active at most once per epoch, always for the referrer of the swap that
    ///         crossed the threshold, and the Registry's counts add up to those credits.
    function invariant_ActiveCreditHappensOncePerRefereeAndEpoch() external {
        if (!_actedSince(9)) return;
        _assertHolds(handler.activeCreditFailure());
    }

    /// @notice A settled swap gives away at most 1500/3500 of the gross protocol fee `P` as rebate plus
    ///         discount, which leaves the treasury at least 2000/3500 of `P`.
    function invariant_GiveAwayStaysWithinTheCapAndTheTreasuryFloor() external {
        if (!_actedSince(10)) return;
        _assertHolds(handler.giveAwayCapFailure());
    }

    /// @notice After every swap the hook cache of a traded referee mirrors the Registry binding.
    function invariant_CacheReferrerEqualsTheRegistryBinding() external {
        if (!_actedSince(11)) return;
        _assertHolds(handler.cacheBindingFailure());
    }

    /// @notice Runs the balance check on the state as it is now, for the tests that prove it can fail.
    function checkBalancesNow() external view {
        _assertHolds(handler.balanceConservationFailure());
    }

    /// @notice Runs the custody check on the state as it is now, for the tests that prove it can fail.
    function checkCustodyNow() external view {
        _assertHolds(handler.custodySolventFailure());
    }

    /// @notice Runs the state check on the state as it is now, for the tests that prove it can fail.
    function checkStateNow() external view {
        _assertHolds(handler.stateMachineFailure());
    }

    /// @notice Runs the binding-immutability check on the state as it is now, for the test that proves it
    ///         can fail.
    function checkBindingImmutabilityNow() external view {
        _assertHolds(handler.bindingImmutabilityFailure());
    }

    /// @notice Runs the active-credit check on the state as it is now, for the test that proves it can
    ///         fail.
    function checkActiveCreditNow() external view {
        _assertHolds(handler.activeCreditFailure());
    }

    /// @notice Runs the traded-unbound check on the state as it is now, for the test that proves it can
    ///         fail.
    function checkTradedUnboundNow() external view {
        _assertHolds(handler.tradedUnboundFailure());
    }

    /// @notice Runs the cache check on the state as it is now, for the test that proves it can fail.
    function checkCacheBindingNow() external view {
        _assertHolds(handler.cacheBindingFailure());
    }

    /// @dev True when the handler has acted since the invariant with this number last looked.
    function _actedSince(uint256 which) private returns (bool) {
        uint256 stepNow = handler.step();
        if (stepSeenBy[which] == stepNow) return false;
        stepSeenBy[which] = stepNow;
        return true;
    }

    function _assertEveryInvariant() internal {
        this.invariant_BalancesAreConservedAcrossEverySwapAndClaim();
        this.invariant_HookDeltasEqualItsTakesOnEveryPath();
        this.invariant_LpFeeIsTheSameWithAndWithoutTheDiscount();
        this.invariant_ProtocolFeeSplitsIntoTreasuryRebateAndDiscount();
        this.invariant_CustodyIsBackedByTokensAndEqualsThePendingLedger();
        this.invariant_StateMatchesTheShadowLedger();
        this.invariant_SwapPricePathsStayInsideOneTickBitmapWord();
        this.invariant_EveryActionRanToItsEnd();
        this.invariant_BindingIsWrittenOnceAndNeverChanges();
        this.invariant_TradedUnboundRefereesStayUnbound();
        this.invariant_ActiveCreditHappensOncePerRefereeAndEpoch();
        this.invariant_GiveAwayStaysWithinTheCapAndTheTreasuryFloor();
        this.invariant_CacheReferrerEqualsTheRegistryBinding();
    }

    // -----------------------------------------------------------------
    // What the fixture gives the invariants, and proof that the checks can fail
    // -----------------------------------------------------------------

    /// @notice A run opens with one referrer at each tier and the four principals in four states.
    function test_SetUp_LeavesOneReferrerAtEachTierAndFourTraderStates() public view {
        for (uint256 i = 0; i < REFERRER_COUNT; i++) {
            assertEq(registry.referrerTier(handler.referrerAt(i)), uint8(i + 1), "referrer tier when a run opens");
        }
        address unbound = handler.traderAt(0);
        address boundUntraded = handler.traderAt(1);
        address inWindow = handler.traderAt(2);
        address pastDiscount = handler.traderAt(3);
        assertTrue(
            registry.referrerOf(unbound) == address(0) && !registry.hasTraded(unbound),
            "first principal: unbound and never traded"
        );
        assertTrue(
            registry.referrerOf(boundUntraded) != address(0) && !registry.hasTraded(boundUntraded),
            "second principal: bound and never traded"
        );
        assertLt(block.timestamp, registry.discountExpiresAt(inWindow), "third principal: inside the discount window");
        assertLt(block.timestamp, registry.referrerExpiresAt(inWindow), "third principal: inside the rebate window");
        assertGe(
            block.timestamp, registry.discountExpiresAt(pastDiscount), "fourth principal: past the discount window"
        );
        assertLt(
            block.timestamp, registry.referrerExpiresAt(pastDiscount), "fourth principal: inside the rebate window"
        );
    }

    /// @notice The custody check fails when a pending balance is read off the custody.
    function test_CustodyInvariant_FailsWhenAPendingBalanceIsReadOffTheCustody() public {
        address referrer = handler.referrerAt(2);
        // The history swaps of the auxiliary referees sell currency0 of pool 0, so that is where their
        // rebates are pending.
        address currency = Currency.unwrap(stackPoolKeys[0].currency0);
        uint256 pending = registry.pendingRebate(referrer, currency);
        assertGt(pending, 0, "precondition: the referrer has a pending rebate");

        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.pendingRebate, (referrer, currency)),
            abi.encode(pending + 1)
        );
        vm.expectRevert();
        this.checkCustodyNow();
    }

    /// @notice The balance check fails when the hook holds a token it attributes to nobody.
    function test_BalanceInvariant_FailsWhenTheHookHoldsUnattributedTokens() public {
        stackTokens[0].mint(address(hook), 1);
        vm.expectRevert();
        this.checkBalancesNow();
    }

    /// @notice The state check fails when the Registry answers a trade clock that never started.
    function test_StateInvariant_FailsWhenATradeClockIsMocked() public {
        address referee = handler.traderAt(1);
        IMemeverseReferralRegistry.Binding memory moved = registry.bindingOf(referee);
        moved.firstTradeAt = GENESIS;
        vm.mockCall(registryProxy, abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)), abi.encode(moved));
        vm.expectRevert();
        this.checkStateNow();
    }

    /// @notice The binding-immutability check fails when the Registry answers a different referrer for a
    ///         slot that was already written.
    function test_BindingImmutabilityInvariant_FailsWhenTheBoundReferrerMoves() public {
        // The last history swap was the third principal's, so its slot is the one the check reads first.
        address referee = handler.traderAt(2);
        IMemeverseReferralRegistry.Binding memory moved = registry.bindingOf(referee);
        assertTrue(moved.referrer != address(0), "precondition: the history bound this referee");
        moved.referrer = address(0xBADB0A7);
        vm.mockCall(registryProxy, abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)), abi.encode(moved));
        vm.expectRevert();
        this.checkBindingImmutabilityNow();
    }

    /// @notice The cache check fails when the hook cache and the Registry binding name different
    ///         referrers.
    function test_CacheInvariant_FailsWhenTheCacheMirrorsAnotherBinding() public {
        address referee = handler.traderAt(2);
        (address cacheReferrer,,) = hook.referralCacheOf(referee);
        assertTrue(cacheReferrer != address(0), "precondition: the history resolved this referee's cache");

        IMemeverseReferralRegistry.Binding memory moved = registry.bindingOf(referee);
        moved.referrer = address(0xBADB0A7);
        vm.mockCall(registryProxy, abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)), abi.encode(moved));
        vm.expectRevert();
        this.checkCacheBindingNow();
    }

    /// @notice The traded-unbound check fails when a slot that a first trade left empty is written
    ///         afterwards.
    function test_TradedUnboundInvariant_FailsWhenTheEmptySlotIsWrittenLater() public {
        // The first principal's first swap carries no address, so it reaches TRADED_UNBOUND.
        handler.swap(0, 0, 0, 1, 0, 0);
        address referee = handler.traderAt(0);
        assertEq(registry.referrerOf(referee), address(0), "precondition: the first trade left it unbound");

        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.referrerOf, (referee)),
            abi.encode(address(0xBADB0A7))
        );
        vm.expectRevert();
        this.checkTradedUnboundNow();
    }

    /// @notice The active-credit check fails when an epoch's `activeCount` sum counts one more referee
    ///         than the credits the run granted.
    function test_ActiveCreditInvariant_FailsWhenAnEpochCountsAnExtraCredit() public {
        uint64 epoch = uint64((block.timestamp - GENESIS) / ReferralRules.EPOCH_DURATION);
        address referrer = handler.referrerAt(0);
        uint256 count = registry.activeCount(referrer, epoch);

        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.activeCount, (referrer, epoch)),
            abi.encode(count + 1)
        );
        vm.expectRevert();
        this.checkActiveCreditNow();
    }

    // -----------------------------------------------------------------
    // A long scripted sequence: every check holds all the way, and every boundary is reachable
    // -----------------------------------------------------------------

    /// @notice Drives the actions the fuzzer drives and asserts every invariant after each one: first a
    ///         prefix that walks up to each boundary with stated seeds, then a random walk from a fixed
    ///         seed. In the end every boundary must have been reached.
    function test_ScriptedSequence_HoldsEveryInvariantAndReachesEveryBoundary() public {
        handler.setStepBudget(type(uint256).max);
        _scriptedPrefix();
        uint256 seed = 0x5EED5EED;
        for (uint256 i = 0; i < SCRIPTED_WALK_STEPS; i++) {
            uint256[6] memory d;
            for (uint256 j = 0; j < d.length; j++) {
                d[j] = uint256(keccak256(abi.encodePacked(seed, j)));
            }
            seed = d[0];
            uint256 which = seed % 6;
            if (which == 0) {
                handler.swap(d[1], d[2], d[3], d[4], d[5], d[0] / 7);
            } else if (which == 1) {
                handler.setDiscount(d[1], d[2]);
            } else if (which == 2) {
                handler.warp(d[1], d[2], d[3], d[4]);
            } else if (which == 3) {
                handler.claim(d[1], d[2], d[3]);
            } else if (which == 4) {
                handler.bindByRegistrar(d[1], d[2]);
            } else {
                handler.activateReferees(d[1], d[2]);
            }
            _assertEveryInvariant();
        }
        _assertHolds(handler.auxiliaryRefereeFailure());

        string[38] memory names = [
            "swaps",
            "swap on path 1 (exact-in, fee on input)",
            "swap on path 2 (exact-out, fee on output)",
            "swap on path 3 (exact-in, fee on output)",
            "swap on path 4 (exact-out, fee on input)",
            "request of zero",
            "dust request",
            "request near the capacity",
            "request that fills the capacity",
            "request past the capacity",
            "swap refused: request past the capacity",
            "swap refused: the discount does not fit the room (path 1)",
            "swap that ended on its price limit",
            "first trade",
            "first trade that leaves the referee bound",
            "first trade that leaves the referee unbound",
            "discount applied",
            "rebate accrued",
            "swap past the discount window, rebate still live",
            "swap past the rebate window",
            "swap settled in tier 1",
            "swap settled in tier 2",
            "swap settled in tier 3",
            "swap within a second of a time boundary",
            "claim that paid",
            "claim with nothing pending",
            "claim to the zero address refused",
            "discount setting 0",
            "discount setting at the maximum",
            "discount setting at a tier floor",
            "discount setting above the maximum refused",
            "warp to an epoch boundary",
            "warp to a discount expiry",
            "warp to a rebate expiry",
            "warp within a second of its boundary",
            "registrar binding written",
            "registrar binding refused",
            "tier history rebuilt by activation swaps"
        ];
        bytes32[38] memory labels = [
            ReferralRules.REACH_SWAPS,
            ReferralRules.REACH_SWAP_PATH_1,
            ReferralRules.REACH_SWAP_PATH_2,
            ReferralRules.REACH_SWAP_PATH_3,
            ReferralRules.REACH_SWAP_PATH_4,
            ReferralRules.REACH_REQUEST_ZERO,
            ReferralRules.REACH_REQUEST_DUST,
            ReferralRules.REACH_REQUEST_NEAR_CAPACITY,
            ReferralRules.REACH_REQUEST_AT_CAPACITY,
            ReferralRules.REACH_REQUEST_PAST_CAPACITY,
            ReferralRules.REACH_REFUSED_PAST_CAPACITY,
            ReferralRules.REACH_REFUSED_BY_THE_DISCOUNT,
            ReferralRules.REACH_LANDED_ON_LIMIT,
            ReferralRules.REACH_FIRST_TRADE,
            ReferralRules.REACH_FIRST_TRADE_BOUND,
            ReferralRules.REACH_FIRST_TRADE_UNBOUND,
            ReferralRules.REACH_DISCOUNT_APPLIED,
            ReferralRules.REACH_REBATE_ACCRUED,
            ReferralRules.REACH_PAST_DISCOUNT_WINDOW,
            ReferralRules.REACH_PAST_REBATE_WINDOW,
            ReferralRules.REACH_SWAP_TIER_1,
            ReferralRules.REACH_SWAP_TIER_2,
            ReferralRules.REACH_SWAP_TIER_3,
            ReferralRules.REACH_AT_TIME_BOUNDARY,
            ReferralRules.REACH_CLAIM_PAID,
            ReferralRules.REACH_CLAIM_NOTHING_PENDING,
            ReferralRules.REACH_CLAIM_ZERO_RECIPIENT,
            ReferralRules.REACH_SETTING_ZERO,
            ReferralRules.REACH_SETTING_MAXIMUM,
            ReferralRules.REACH_SETTING_TIER_FLOOR,
            ReferralRules.REACH_SETTING_REFUSED,
            ReferralRules.REACH_WARP_EPOCH_BOUNDARY,
            ReferralRules.REACH_WARP_DISCOUNT_EXPIRY,
            ReferralRules.REACH_WARP_REBATE_EXPIRY,
            ReferralRules.REACH_WARP_EXACT,
            ReferralRules.REACH_BIND_WRITTEN,
            ReferralRules.REACH_BIND_REFUSED,
            ReferralRules.REACH_ACTIVATION
        ];
        _assertReached(names, labels);
    }

    /// @dev Prints how often each boundary was reached and fails naming every one that never was.
    function _assertReached(string[38] memory names, bytes32[38] memory labels) private view {
        string memory missing;
        for (uint256 i = 0; i < labels.length; i++) {
            uint256 count = handler.reach(labels[i]);
            console2.log(count, names[i]);
            if (count == 0) missing = string.concat(missing, bytes(missing).length == 0 ? "" : ", ", names[i]);
        }
        assertEq(bytes(missing).length, 0, string.concat("the scripted sequence never reached: ", missing));
    }

    /// @dev Runs one action with stated seeds and asserts every invariant right after it.
    function _act(bytes memory call) private {
        (bool ok,) = address(handler).call(call);
        require(ok, "an action of the scripted prefix reverted");
        _assertEveryInvariant();
    }

    /// @notice The seeds of the swaps, in the order the handler reads them: the trader, the path draw,
    ///         the pool and direction, the amount, the price limit, and the referrer hint.
    /// @dev A path draw of 0, 1, 2 or 3 realizes path 1, path 3, path 2 or path 4: draws 0 and 3 name a
    ///      pool and direction that charge the fee on the input, draws 1 and 2 one that charges it on
    ///      the output, and draws 0 and 1 are exact-in.
    ///      An amount seed picks its bucket with its low four bits (0 none, 1 to 3 dust, 4 to 11 a
    ///      fraction, 12 and 13 near the capacity, 14 and 15 past it) and the roll with the rest: 12 is
    ///      the request that fills the capacity, 28 one wei under it, 1 the smallest dust request. A
    ///      limit seed of 0 is the closest price limit and 2000 a distance of 2_008 ticks. A hint seed
    ///      below 3 is no hint.
    function _scriptedPrefix() private {
        // The principals trade, each in the state a run opens in. The first and the second principal
        // trade for the first time: one without a referrer and left unbound, one bound beforehand.
        _act(abi.encodeCall(handler.swap, (0, 0, 0, 1, 0, 0)));
        _act(abi.encodeCall(handler.swap, (1, 0, 0, 4, 0, 0)));
        // A request that fills the room up to its price limit: settled by a referee whose discount
        // lapsed, refused by one whose discount does not fit next to it, and one wei under it.
        _act(abi.encodeCall(handler.swap, (3, 0, 0, 12, 2000, 0)));
        _act(abi.encodeCall(handler.swap, (2, 0, 0, 12, 2000, 0)));
        _act(abi.encodeCall(handler.swap, (2, 1, 0, 28, 2000, 0)));
        // The other paths, for referees inside and past their windows.
        _act(abi.encodeCall(handler.swap, (2, 2, 0, 5, 0, 0)));
        _act(abi.encodeCall(handler.swap, (3, 3, 0, 5, 0, 0)));
        // No request at all, and one past the capacity.
        _act(abi.encodeCall(handler.swap, (0, 0, 0, 0, 0, 0)));
        _act(abi.encodeCall(handler.swap, (0, 0, 0, 14, 0, 0)));

        // Discount settings at zero, at the maximum, at two tier floors, and one above the maximum.
        _act(abi.encodeCall(handler.setDiscount, (0, 0)));
        _act(abi.encodeCall(handler.setDiscount, (0, 1)));
        _act(abi.encodeCall(handler.setDiscount, (0, 2)));
        _act(abi.encodeCall(handler.setDiscount, (0, 3)));
        _act(abi.encodeCall(handler.setDiscount, (0, 15)));

        // Claims: to the zero address; then in every token, which pays the rebates that are pending
        // and finds nothing in the other tokens.
        _act(abi.encodeCall(handler.claim, (2, 0, 0)));
        for (uint256 currency = 0; currency < TOKEN_COUNT; currency++) {
            _act(abi.encodeCall(handler.claim, (2, currency, 1)));
        }

        // A referee that has not traded and has an empty slot: the registrar binds it, and is refused
        // when it tries again with the same or another referrer; another such referee is bound outright.
        _act(abi.encodeCall(handler.bindByRegistrar, (5, 2)));
        _act(abi.encodeCall(handler.bindByRegistrar, (5, 1)));
        _act(abi.encodeCall(handler.bindByRegistrar, (5, 0)));
        _act(abi.encodeCall(handler.bindByRegistrar, (6, 0)));

        // An auxiliary referee of the first referrer trades for the first time. It carries referrer #0's
        // address while the registrar bound it to referrer #2: the binding stands, and this swap is
        // attributed to the address it carries.
        _act(abi.encodeCall(handler.activateReferees, (0, 0)));

        // Time: onto the next epoch boundary and a swap on it; a second before the end of the rebate
        // window of the fourth principal and a swap still inside it; a second after it and a swap
        // past it; and a second after the end of the discount window of the third principal.
        _act(abi.encodeCall(handler.warp, (0, 0, 1, 0)));
        _act(abi.encodeCall(handler.swap, (3, 0, 1, 5, 0, 0)));
        _act(abi.encodeCall(handler.warp, (2, 3, 0, 0)));
        _act(abi.encodeCall(handler.swap, (3, 0, 0, 5, 0, 0)));
        _act(abi.encodeCall(handler.warp, (2, 3, 2, 0)));
        _act(abi.encodeCall(handler.swap, (3, 0, 1, 5, 0, 0)));
        _act(abi.encodeCall(handler.warp, (1, 2, 2, 0)));
        _act(abi.encodeCall(handler.swap, (2, 0, 0, 5, 0, 0)));
    }
}

/// @title ReferralSwapWordEdgeTest
/// @notice What happens when the price path of a swap leaves its tick-bitmap word: the pool core then runs
///         two curve steps and rounds the price at the word edge, so what the core moves differs from the
///         one-step replay the hook prices a discounted path 2 LP fee off by rounding dust.
/// @dev Pool 1 starts 12 ticks below the word edge at tick 0 and pool 2 starts 12 ticks above it. Every swap
///      of the script crosses that edge, on all four paths in both directions. The exact properties hold on
///      every one of them: token conservation, the hook's delta accounting, custody solvency, and the
///      state machine against the shadow ledger. The LP fee is identical with and without a discount on
///      every path, path 2 included: each run is priced on its own input, rounded up, and the two fees
///      agree. What is pinned is that input: going down, the two-step run takes one wei more than the
///      replay; going up, the two agree.
contract ReferralSwapWordEdgeTest is ReferralSwapInvariantFixture {
    using StateLibrary for IPoolManager;

    /// @dev Ticks a crossing swap travels beyond the word edge.
    int24 internal constant CROSSING_MARGIN_TICKS = 150;
    /// @dev The principal that trades: bound, inside both windows, to the referrer with the widest give-away.
    uint256 internal constant TRADER = 2;

    /// @dev Measured on this fixture. Going down, the two core steps of the no-referral run take one
    ///      wei more input than the one-step replay the discounted swap is priced on, and the LP fee,
    ///      rounded up from both, is the same. Going up, the two agree to the wei.
    int256 internal constant DOWNWARD_CORE_INPUT_DEVIATION = 1;
    int256 internal constant DOWNWARD_LP_FEE_DEVIATION = 0;
    int256 internal constant UPWARD_CORE_INPUT_DEVIATION = 0;
    int256 internal constant UPWARD_LP_FEE_DEVIATION = 0;

    /// @notice Both crossings of the word edge at tick 0, on all four paths: the exact properties hold
    ///         everywhere, and the LP fee of a discounted path 2 swap deviates by the pinned dust.
    function test_PricePathAcrossAWordEdge_ExactPropertiesHoldAndTheLpFeeDeviationIsPinned() public {
        int24[POOL_COUNT] memory startTicks = [MID_WORD_TICK, int24(-12), int24(12)];
        _deployStack(true, startTicks);
        handler.buildHistory();
        _assertEveryCheckHolds();

        // Pool 1 starts below the edge: the paths with the fee on the input cross it upward, the paths with
        // the fee on the output cross it downward.
        _crossingSwap(1, false, true, ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT);
        (int256 coreInputDeviation, int256 lpFeeDeviation) =
            _crossingSwap(1, true, false, ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT);
        _pinPath2(coreInputDeviation, lpFeeDeviation, true);
        _crossingSwap(1, false, false, ReferralRules.PATH_EXACT_OUT_FEE_ON_INPUT);
        _crossingSwap(1, true, true, ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT);
        // Pool 2 starts above it: the mirror image.
        _crossingSwap(2, true, false, ReferralRules.PATH_EXACT_OUT_FEE_ON_INPUT);
        _crossingSwap(2, false, true, ReferralRules.PATH_EXACT_IN_FEE_ON_OUTPUT);
        _crossingSwap(2, true, true, ReferralRules.PATH_EXACT_IN_FEE_ON_INPUT);
        (coreInputDeviation, lpFeeDeviation) =
            _crossingSwap(2, false, false, ReferralRules.PATH_EXACT_OUT_FEE_ON_OUTPUT);
        _pinPath2(coreInputDeviation, lpFeeDeviation, false);

        _assertHolds(handler.auxiliaryRefereeFailure());
    }

    /// @notice Runs one swap across the word edge ahead of the price and asserts every exact property.
    /// @return coreInputDeviation Core input of the two-step no-referral run minus the one-step replay.
    /// @return lpFeeDeviation LP fee of the no-referral run minus the LP fee of the discounted swap.
    function _crossingSwap(uint256 poolIndex, bool zeroForOne, bool exactIn, uint8 expectedPath)
        private
        returns (int256 coreInputDeviation, int256 lpFeeDeviation)
    {
        PoolId poolId = stackPoolIds[poolIndex];
        uint160 price = _priceOf(poolIndex);
        uint128 liquidity = manager.getLiquidity(poolId);
        int24 word = TickBitmap.compress(TickMath.getTickAtSqrtPrice(price), ReferralRules.TICK_SPACING) >> 8;
        // Aim well beyond the edge in the direction of travel.
        int24 targetTick = zeroForOne
            ? word * ReferralRules.WORD_TICKS - CROSSING_MARGIN_TICKS
            : (word + 1) * ReferralRules.WORD_TICKS + CROSSING_MARGIN_TICKS;
        uint160 targetPrice = TickMath.getSqrtPriceAtTick(targetTick);
        uint256 amount;
        if (exactIn) {
            // Nine tenths of the input the pool can take up to the target: the core input stays under it.
            uint256 capacity = zeroForOne
                ? SqrtPriceMath.getAmount0Delta(targetPrice, price, liquidity, true)
                : SqrtPriceMath.getAmount1Delta(price, targetPrice, liquidity, true);
            amount = capacity * 9 / 10;
        } else {
            // Ninety-five hundredths of the output the pool can pay up to the target.
            uint256 capacity = zeroForOne
                ? SqrtPriceMath.getAmount1Delta(targetPrice, price, liquidity, false)
                : SqrtPriceMath.getAmount0Delta(price, targetPrice, liquidity, false);
            amount = capacity * 95 / 100;
        }

        handler.statedSwap(TRADER, poolIndex, zeroForOne, exactIn, amount, address(0));
        ReferralSwapInvariantHandler.SwapRecord memory r = handler.lastSwapRecord();
        assertEq(uint256(r.path), uint256(expectedPath), "the pool and the direction realize the path");
        assertTrue(r.plain.preWord != r.plain.postWord, "the no-referral run crossed the word edge");
        assertTrue(r.real.preWord != r.real.postWord, "the swap crossed the word edge");
        assertGt(r.shadow.discount, 0, "the swap carried a discount");
        _assertEveryCheckHolds();

        coreInputDeviation = int256(r.plain.coreInput) - int256(r.replayedCoreInput);
        lpFeeDeviation = int256(r.plain.hookIn) - (int256(r.real.hookIn) - int256(r.real.custodyIn));
    }

    /// @dev A path 2 crossing: the two deviations are the pinned ones.
    function _pinPath2(int256 coreInputDeviation, int256 lpFeeDeviation, bool downward) private pure {
        int256 pinnedCoreInput = downward ? DOWNWARD_CORE_INPUT_DEVIATION : UPWARD_CORE_INPUT_DEVIATION;
        int256 pinnedLpFee = downward ? DOWNWARD_LP_FEE_DEVIATION : UPWARD_LP_FEE_DEVIATION;
        assertEq(coreInputDeviation, pinnedCoreInput, "core input of the two-step run over the one-step replay");
        assertEq(lpFeeDeviation, pinnedLpFee, "LP fee of the no-referral run over the LP fee of the discounted swap");
    }
}
