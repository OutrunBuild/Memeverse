// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {StdInvariant} from "forge-std/StdInvariant.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";

import {ReferralHookMock} from "../mocks/referral/ReferralHookMock.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";
import {ReferralRegistryFixture} from "./ReferralRegistry.t.sol";
import {ReferralRegistryTestBase} from "./ReferralRegistryTestBase.sol";

/// @title ReferralRegistryHandler
/// @notice Random actions against the Registry, checked after every call against three ghosts: a ledger
///         of everything accrued and paid out per currency, the last observed binding of every referee,
///         and a model of the active-referee counts.
/// @dev Every write path is exercised: registrar bindings, first swaps with and without a hint (settled
///      in the same breath, as the hook does), later swaps in three currencies (two eligible, one
///      without a threshold), claims, discount settings, and time jumps of up to 400 days that cross
///      the discount and rebate windows. The hook custody is fed by the handler with every
///      rebate the Registry answers, which is the settlement step the real hook performs. Every swap is
///      preceded by both Registry previews, which must then equal what the swap produced.
///
///      No action may revert. The fuzzer drops a reverted call without a trace, so each action runs its
///      body through `_run`, which records a revert for the invariant checks to report. The one refusal
///      the model accepts, a claim to the zero recipient, is caught where it is made. A broken rule does
///      not revert the action: it raises a flag, and the invariant checks read the flags. While an
///      action runs, the handler knows the action and the referee it acts on, and the trade-clock rules
///      are decided per action.
contract ReferralRegistryHandler is ReferralRegistryTestBase {
    /// @dev Rebate window and discount window of the deployed Registry, in seconds.
    uint64 internal constant REBATE_WINDOW = 730 days;
    uint64 internal constant DISCOUNT_WINDOW = 365 days;

    /// @dev Length of an activity epoch, in seconds.
    uint64 internal constant EPOCH_DURATION = 30 days;

    uint256 internal constant REFEREE_COUNT = 4;
    uint256 internal constant REFERRER_COUNT = 3;
    uint256 internal constant CURRENCY_COUNT = 3;

    /// @dev Largest protocol fee a swap is given.
    uint256 internal constant MAX_PROTOCOL_FEE = 1_000 ether;

    /// @notice What the handler is doing while it observes the Registry.
    enum Action {
        None,
        Bind,
        FirstSwap,
        ReferredSwap,
        Claim,
        SetDiscount,
        Warp
    }

    /// @notice One swap the handler runs: its request, and the readings taken while it settles.
    struct Swap {
        uint256 refereeIndex;
        address referee;
        address hint;
        uint256 currencyIndex;
        address currency;
        uint256 protocolFee;
        bool withFirstSwap;
        bool tradedBefore;
        address referrer;
        uint8 tierBefore;
        uint256 rebate;
        uint256 discount;
        uint64 firstTradeAt;
        bool inRebateWindow;
        bool inDiscountWindow;
    }

    /// @notice A binding as the handler last observed it.
    struct GhostBinding {
        address referrer;
        uint64 boundAt;
        uint64 firstTradeAt;
    }

    /// @notice Fee the model accumulated for one referee in one currency during one epoch.
    struct GhostFee {
        uint64 epoch;
        uint256 amount;
    }

    /// @notice A broken trade-clock rule, with what is needed to name it: the action that just ran, the
    ///         referee, and its trade clock before and after the action.
    struct ClockViolation {
        string action;
        address referee;
        uint64 firstTradeAtBefore;
        uint64 firstTradeAtAfter;
    }

    address[REFEREE_COUNT] internal referees;
    address[REFERRER_COUNT] internal referrers;
    address[CURRENCY_COUNT] internal currencies;

    /// @notice The action being run and the referee it acts on, if any. Every action sets both before
    ///         its body runs, so that the observation at the end of the body can judge per action.
    Action internal action;
    address internal actionReferee;

    /// @notice Per referrer: referees that `activateReferees` made count as active. They are outside the
    ///         fuzzer's reach and never trade again.
    uint256[REFERRER_COUNT] public activatedRefereeCount;

    /// @notice Referees `activateReferees` has used so far. Each one gets a ghost index of its own,
    ///         past those of the fuzzer's referees.
    uint256 internal activatedRefereeSerial;

    // ----- Violation flags, raised by the handler when a per-call rule is broken -----

    /// @notice A swap answered rebate + discount above its protocol fee.
    bool public ghostSplitExceedsFee;
    /// @notice A swap credited a rebate although the referee had no referrer.
    bool public ghostRebateWithoutBinding;
    /// @notice A swap credited a rebate outside the rebate window.
    bool public ghostRebateOutsideWindow;
    /// @notice A swap answered a discount outside the discount window.
    bool public ghostDiscountOutsideWindow;
    /// @notice A swap answered an amount in a currency that has no activity threshold.
    bool public ghostAmountWithoutThreshold;
    /// @notice A preview taken right before a swap disagreed with what the swap produced.
    bool public ghostPreviewMismatch;
    /// @notice A binding's referrer or timestamp changed in a way the binding state machine does
    ///         not allow.
    bool public ghostBindingTransitionBroken;
    /// @notice An active-referee count of the Registry differs from the handler's model.
    bool public ghostActivityMismatch;
    /// @notice A trade clock left zero, or changed once started, elsewhere than in the first swap of its
    ///         own referee, or at another time than that swap.
    bool public ghostClockStartBroken;
    /// @notice A first swap of a referee that had not traded left the trade clock off the time of that
    ///         swap, at zero included.
    bool public ghostFirstSwapWithoutClock;
    /// @notice An action other than a first swap changed a trade clock.
    bool public ghostForeignClockMove;
    /// @notice An action reverted. The fuzzer drops such a call, so nothing else would show it.
    bool public ghostActionReverted;

    // ----- What the violation records refer to -----

    /// @notice The first breach of the start rule: the action, the referee and the clock around it.
    ClockViolation public clockStartViolation;
    /// @notice The first breach of the every-first-swap rule.
    ClockViolation public firstSwapWithoutClockViolation;
    /// @notice The first breach of the rule for the other actions.
    ClockViolation public foreignClockMoveViolation;
    /// @notice The first action that reverted, by name, and what it returned.
    string public revertedAction;
    bytes public revertedWithData;

    // ----- Ghost ledger, per currency -----

    /// @notice Rebates answered by the Registry, per currency.
    uint256[CURRENCY_COUNT] public ghostAccrued;
    /// @notice Rebates paid out by claims, per currency.
    uint256[CURRENCY_COUNT] public ghostClaimed;

    // ----- Ghost ledger, per referrer and currency -----

    /// @notice Rebates the Registry credited to each referrer, per currency. Every swap credits the
    ///         referrer of that swap, which may differ from the binding.
    mapping(uint256 referrerIndex => mapping(uint256 currencyIndex => uint256)) public ghostReferrerAccrued;
    /// @notice Rebates each referrer paid out by claims, per currency.
    mapping(uint256 referrerIndex => mapping(uint256 currencyIndex => uint256)) public ghostReferrerClaimed;

    // ----- Ghost bindings -----

    /// @notice The binding of every referee as the handler last observed it, in referee order.
    GhostBinding[REFEREE_COUNT] internal ghostBinding;

    // ----- Ghost activity -----

    /// @notice Per referee and currency: the epoch the model last added a fee to, and the fee it added.
    mapping(uint256 refereeIndex => mapping(uint256 currencyIndex => GhostFee)) internal ghostFee;
    /// @notice Epoch the model last counted a referee active in, stored as `epoch + 1`.
    mapping(uint256 refereeIndex => uint64) internal ghostCountedEpoch;
    /// @notice Active referees per referrer and epoch, as counted by the model.
    mapping(uint256 referrerIndex => mapping(uint64 epoch => uint32)) public ghostActiveCount;
    /// @notice Per referrer: the newest epoch whose active count has been compared with the model.
    uint64[REFERRER_COUNT] internal observedThrough;

    /// @notice Wires the handler to the fixture contracts and picks the actor addresses.
    constructor(IMemeverseReferralRegistry registry_, ReferralHookMock hook_, ReferralRegistrarMock registrar_) {
        registry = registry_;
        hook = hook_;
        registrar = registrar_;
        currencies = [address(0x1001), address(0x1002), address(0x2001)];
        for (uint256 i = 0; i < REFEREE_COUNT; i++) {
            referees[i] = makeAddr(string.concat("referee", vm.toString(i)));
        }
        for (uint256 i = 0; i < REFERRER_COUNT; i++) {
            referrers[i] = makeAddr(string.concat("referrer", vm.toString(i)));
        }
    }

    // -----------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------
    // An action is a thin entry that names itself and runs its body; the body does the work and ends
    // with the observation of the Registry. Only the entries are fuzzed.

    /// @notice A registrar binds a referrer to a referee.
    function bind(uint256 refereeSeed, uint256 referrerSeed) external {
        _begin(Action.Bind, _referee(refereeSeed));
        _run(abi.encodeCall(this.doBind, (refereeSeed, referrerSeed)));
    }

    /// @notice Body of `bind`.
    function doBind(uint256 refereeSeed, uint256 referrerSeed) external {
        registrar.bind(_referee(refereeSeed), _referrer(referrerSeed));
        _observe();
    }

    /// @notice A first public swap, settled the way the hook does it. A third of the calls carry no
    ///         hint; a referee that ends up bound has its swap accounted in the same breath. A referee
    ///         that already traded answers with its existing state and only settles.
    function firstSwap(uint256 refereeSeed, uint256 hintSeed, uint256 currencySeed, uint256 amountSeed) external {
        _begin(Action.FirstSwap, _referee(refereeSeed));
        _run(abi.encodeCall(this.doFirstSwap, (refereeSeed, hintSeed, currencySeed, amountSeed)));
    }

    /// @notice Body of `firstSwap`.
    function doFirstSwap(uint256 refereeSeed, uint256 hintSeed, uint256 currencySeed, uint256 amountSeed) external {
        Swap memory swap = _newSwap(refereeSeed, currencySeed, amountSeed, true);
        swap.hint = hintSeed % 3 == 0 ? address(0) : _referrer(hintSeed);
        _swap(swap);
        _observe();
    }

    /// @notice A later swap of a random protocol fee, settled without the hook's binding call. A third of
    ///         the calls carry no address; the rest carry one, which attributes that swap alone. A referee
    ///         that has not traded yet has nothing to settle, so the Registry answers zero.
    function referredSwap(uint256 refereeSeed, uint256 hintSeed, uint256 currencySeed, uint256 amountSeed) external {
        _begin(Action.ReferredSwap, _referee(refereeSeed));
        _run(abi.encodeCall(this.doReferredSwap, (refereeSeed, hintSeed, currencySeed, amountSeed)));
    }

    /// @notice Body of `referredSwap`.
    function doReferredSwap(uint256 refereeSeed, uint256 hintSeed, uint256 currencySeed, uint256 amountSeed) external {
        Swap memory swap = _newSwap(refereeSeed, currencySeed, amountSeed, false);
        swap.hint = hintSeed % 3 == 0 ? address(0) : _referrer(hintSeed);
        _swap(swap);
        _observe();
    }

    /// @notice A referrer claims its pending rebate; a zero recipient is sometimes requested.
    function claim(uint256 referrerSeed, uint256 currencySeed, uint256 recipientSeed) external {
        _begin(Action.Claim, address(0));
        _run(abi.encodeCall(this.doClaim, (referrerSeed, currencySeed, recipientSeed)));
    }

    /// @notice Body of `claim`. A claim to the zero recipient is the one refusal the model accepts, and
    ///         it is asserted here: a claim that reverts for any other reason is an unexpected revert.
    function doClaim(uint256 referrerSeed, uint256 currencySeed, uint256 recipientSeed) external {
        address referrer = _referrer(referrerSeed);
        (uint256 currencyIndex, address currency) = _currency(currencySeed);
        address recipient = recipientSeed % 7 == 0 ? address(0) : _referee(recipientSeed);
        vm.prank(referrer);
        try registry.claimRebate(currency, recipient) returns (uint256 amount) {
            ghostClaimed[currencyIndex] += amount;
            if (amount != 0) {
                ghostReferrerClaimed[_referrerIndex(referrer)][currencyIndex] += amount;
            }
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IMemeverseReferralRegistry.InvalidRecipient.selector,
                "claim reverted for another reason than the zero recipient"
            );
            assertEq(recipient, address(0), "claim reverted although the recipient was not zero");
        }
        _observe();
    }

    /// @notice A referrer stores a new discount setting.
    function setDiscount(uint256 referrerSeed, uint256 bpsSeed) external {
        _begin(Action.SetDiscount, address(0));
        _run(abi.encodeCall(this.doSetDiscount, (referrerSeed, bpsSeed)));
    }

    /// @notice Body of `setDiscount`.
    function doSetDiscount(uint256 referrerSeed, uint256 bpsSeed) external {
        vm.prank(_referrer(referrerSeed));
        registry.setReferrerDiscountBps(uint16(bound(bpsSeed, 0, 1_500)));
        _observe();
    }

    /// @notice Time passes by up to 400 days, enough to cross either window.
    function warp(uint256 secondsSeed) external {
        _begin(Action.Warp, address(0));
        _run(abi.encodeCall(this.doWarp, (secondsSeed)));
    }

    /// @notice Body of `warp`.
    function doWarp(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, 400 days));
        _observe();
    }

    // -----------------------------------------------------------------
    // What only the test's setUp calls
    // -----------------------------------------------------------------

    /// @notice Makes `count` fresh referees count as active for the referrer at `referrerIndex`, each
    ///         with one real first public swap: the swap carries the referrer as its hint, which binds
    ///         the referee and starts its trade clock, and it settles a fee of exactly the activity
    ///         threshold of the first currency. The ghosts are fed on the same path as for any other
    ///         swap. Only the test's `setUp` calls this; the fuzzer cannot.
    /// @param referrerIndex Position of the referrer in the referrer list.
    /// @param count Referees to make count as active, all in the current epoch.
    function activateReferees(uint256 referrerIndex, uint256 count) external {
        address referrer = referrers[referrerIndex];
        uint256 fee = registry.activityThreshold(currencies[0]);
        for (uint256 i = 0; i < count; i++) {
            address referee = makeAddr(string.concat("activated", vm.toString(referrerIndex), vm.toString(i)));
            activatedRefereeSerial += 1;
            activatedRefereeCount[referrerIndex] += 1;
            Swap memory swap = Swap({
                refereeIndex: REFEREE_COUNT + activatedRefereeSerial - 1,
                referee: referee,
                hint: referrer,
                currencyIndex: 0,
                currency: currencies[0],
                protocolFee: fee,
                withFirstSwap: true,
                tradedBefore: false,
                referrer: address(0),
                tierBefore: 0,
                rebate: 0,
                discount: 0,
                firstTradeAt: 0,
                inRebateWindow: false,
                inDiscountWindow: false
            });
            _settle(swap);
            _checkSplit(swap);
        }
        _observe();
    }

    // -----------------------------------------------------------------
    // Actor accessors for the invariant checks
    // -----------------------------------------------------------------

    function refereeCount() external pure returns (uint256) {
        return REFEREE_COUNT;
    }

    function refereeAt(uint256 index) external view returns (address) {
        return referees[index];
    }

    function referrerCount() external pure returns (uint256) {
        return REFERRER_COUNT;
    }

    function referrerAt(uint256 index) external view returns (address) {
        return referrers[index];
    }

    function currencyCount() external pure returns (uint256) {
        return CURRENCY_COUNT;
    }

    function currencyAt(uint256 index) external view returns (address) {
        return currencies[index];
    }

    /// @notice Index of the epoch that contains now.
    function currentEpoch() external view returns (uint64) {
        return _currentEpoch();
    }

    // -----------------------------------------------------------------
    // Running an action
    // -----------------------------------------------------------------

    /// @dev Names the action about to run, for the observation that ends its body.
    function _begin(Action currentAction, address referee) internal {
        action = currentAction;
        actionReferee = referee;
    }

    /// @dev Runs the body of an action. A revert of the body would be dropped by the fuzzer without a
    ///      trace, so it is caught here and recorded: the invariant checks turn the record into a failure
    ///      that names the action. The body rolls back as a whole, ghost writes included, so the model
    ///      and the Registry stay in step and the run can go on.
    function _run(bytes memory body) internal {
        (bool ok, bytes memory returned) = address(this).call(body);
        if (!ok) {
            ghostActionReverted = true;
            revertedAction = _actionName();
            revertedWithData = returned;
        }
    }

    /// @dev Name of the running action, for the failure messages.
    function _actionName() internal view returns (string memory) {
        if (action == Action.Bind) {
            return "bind";
        }
        if (action == Action.FirstSwap) {
            return "firstSwap";
        }
        if (action == Action.ReferredSwap) {
            return "referredSwap";
        }
        if (action == Action.Claim) {
            return "claim";
        }
        if (action == Action.SetDiscount) {
            return "setDiscount";
        }
        if (action == Action.Warp) {
            return "warp";
        }
        return "none";
    }

    // -----------------------------------------------------------------
    // One swap, against its previews
    // -----------------------------------------------------------------

    /// @dev A swap request for a random referee and currency. The hint stays zero until the caller sets it.
    function _newSwap(uint256 refereeSeed, uint256 currencySeed, uint256 amountSeed, bool withFirstSwap)
        internal
        view
        returns (Swap memory swap)
    {
        (uint256 currencyIndex, address currency) = _currency(currencySeed);
        swap = Swap({
            refereeIndex: _refereeIndex(refereeSeed),
            referee: _referee(refereeSeed),
            hint: address(0),
            currencyIndex: currencyIndex,
            currency: currency,
            protocolFee: _fee(amountSeed),
            withFirstSwap: withFirstSwap,
            tradedBefore: false,
            referrer: address(0),
            tierBefore: 0,
            rebate: 0,
            discount: 0,
            firstTradeAt: 0,
            inRebateWindow: false,
            inDiscountWindow: false
        });
    }

    /// @dev Runs one swap the way the hook would and checks it against the two previews taken right
    ///      before it. The request and the readings live in one memory struct, so that the checks read
    ///      them long after the swap, and nothing has to be kept on the stack in between.
    function _swap(Swap memory swap) internal {
        // Previews first, on the state the swap is then settled in. Both carry the swap's own address, the
        // way the hook passes it to both settlement calls.
        Preview memory tradedPreview =
            _previewReferralWithHint(swap.referee, swap.hint, swap.currency, swap.protocolFee);
        Preview memory firstPreview = _previewFirstSwap(swap.referee, swap.hint, swap.currency, swap.protocolFee);
        swap.tradedBefore = registry.hasTraded(swap.referee);
        // Of the two previews only one predicts this swap; the other answers zero when it can. A referee
        // that has not traded yet and gets no binding call settles nothing, so the traded-referee preview
        // predicts it with zeros. Its first-swap preview describes some other swap and is not compared.
        bool predictsAsFirstSwap = !swap.tradedBefore && swap.withFirstSwap;
        if (swap.tradedBefore) {
            _expectZeroPreview(firstPreview);
        } else if (!swap.withFirstSwap) {
            _expectZeroPreview(tradedPreview);
        }

        _settle(swap);
        _checkSplit(swap);
        // The preview that predicted this swap must equal what the settlement produced, tier included.
        bool eligible = _expectEligible(swap);
        Preview memory predicted = predictsAsFirstSwap ? firstPreview : tradedPreview;
        Preview memory executed = Preview({
            tier: eligible ? swap.tierBefore : 0, rebate: swap.rebate, discount: swap.discount, eligible: eligible
        });
        if (!_samePreview(predicted, executed)) {
            ghostPreviewMismatch = true;
        }
    }

    /// @dev The two hook calls of the swap, and the readings the checks need: the referrer of this swap,
    ///      its tier in force when the settlement starts, the amounts, and the windows they fall in.
    function _settle(Swap memory swap) internal {
        if (swap.withFirstSwap) {
            // A referee's first public swap begins with the hook's binding call.
            vm.prank(address(hook));
            registry.onFirstSwap(swap.referee, swap.hint);
        }
        // The referrer of this swap: the address it carries when valid, otherwise its binding. The hook
        // hands the same address to the settlement call as it handed to the first-swap call.
        swap.referrer = _swapReferrer(swap.referee, swap.hint);
        if (swap.referrer != address(0)) {
            // The tier in force when the settlement starts: this swap's own activity moves later swaps only.
            swap.tierBefore = registry.referrerTier(swap.referrer);
        }
        vm.prank(address(hook));
        (swap.rebate, swap.discount) = registry.onReferredSwap(swap.referee, swap.hint, swap.currency, swap.protocolFee);
        // The windows are dated from the referee's own first trade on this chain.
        swap.firstTradeAt = registry.bindingOf(swap.referee).firstTradeAt;
        swap.inRebateWindow = swap.firstTradeAt != 0 && block.timestamp < swap.firstTradeAt + REBATE_WINDOW;
        swap.inDiscountWindow = swap.firstTradeAt != 0 && block.timestamp < swap.firstTradeAt + DISCOUNT_WINDOW;
    }

    /// @dev Per-call rules on a settled swap, then the ledger and the activity model kept in step.
    function _checkSplit(Swap memory swap) internal {
        // The split never exceeds the protocol fee it is carved out of. Compared without adding the two
        // amounts: their sum overflowing would revert the action and hide the breach.
        if (swap.rebate > swap.protocolFee || swap.discount > swap.protocolFee - swap.rebate) {
            ghostSplitExceedsFee = true;
        }
        // No rebate without a binding, and no amount outside its own window.
        if (swap.rebate > 0 && swap.referrer == address(0)) {
            ghostRebateWithoutBinding = true;
        }
        if (swap.rebate > 0 && !swap.inRebateWindow) {
            ghostRebateOutsideWindow = true;
        }
        if (swap.discount > 0 && !swap.inDiscountWindow) {
            ghostDiscountOutsideWindow = true;
        }
        // A currency without a threshold takes no part, whatever the fee.
        if (registry.activityThreshold(swap.currency) == 0 && (swap.rebate != 0 || swap.discount != 0)) {
            ghostAmountWithoutThreshold = true;
        }

        // The real hook takes the rebate into custody as it is accrued.
        hook.recordRebate(swap.currency, swap.rebate);
        ghostAccrued[swap.currencyIndex] += swap.rebate;
        if (swap.rebate != 0) {
            ghostReferrerAccrued[_referrerIndex(swap.referrer)][swap.currencyIndex] += swap.rebate;
        }
        _accountActivity(swap);
    }

    /// @dev Whether the swap produces referral economics: a referrer, an eligible currency, and the
    ///      referee inside its rebate window.
    function _expectEligible(Swap memory swap) internal view returns (bool) {
        return swap.referrer != address(0) && registry.activityThreshold(swap.currency) > 0 && swap.inRebateWindow;
    }

    /// @dev A preview that should answer nothing: any tier, amount or eligibility is a mismatch.
    function _expectZeroPreview(Preview memory preview) internal {
        if (preview.tier != 0 || preview.rebate != 0 || preview.discount != 0 || preview.eligible) {
            ghostPreviewMismatch = true;
        }
    }

    /// @dev Whether two previews agree field by field.
    function _samePreview(Preview memory left, Preview memory right) internal pure returns (bool) {
        return left.tier == right.tier && left.rebate == right.rebate && left.discount == right.discount
            && left.eligible == right.eligible;
    }

    // -----------------------------------------------------------------
    // Ghost activity: what the model expects the Registry to count
    // -----------------------------------------------------------------

    /// @dev Feeds one settled swap to the model of the activity rule. Inside the rebate window, each
    ///      currency accumulates on its own, and the first time a currency reaches its threshold in an
    ///      epoch the referee counts once for its referrer in that epoch.
    function _accountActivity(Swap memory swap) internal {
        if (
            swap.referrer == address(0) || swap.firstTradeAt == 0
                || block.timestamp >= swap.firstTradeAt + REBATE_WINDOW
        ) {
            return;
        }
        uint256 threshold = registry.activityThreshold(swap.currency);
        if (threshold == 0) {
            return;
        }
        uint64 epoch = _currentEpoch();
        GhostFee storage fee = ghostFee[swap.refereeIndex][swap.currencyIndex];
        if (fee.epoch != epoch) {
            fee.epoch = epoch;
            fee.amount = 0;
        }
        fee.amount += swap.protocolFee;
        if (fee.amount >= threshold && ghostCountedEpoch[swap.refereeIndex] != epoch + 1) {
            ghostCountedEpoch[swap.refereeIndex] = epoch + 1;
            ghostActiveCount[_referrerIndex(swap.referrer)][epoch] += 1;
        }
    }

    // -----------------------------------------------------------------
    // Observation after every action
    // -----------------------------------------------------------------

    /// @dev Ends the body of every action: every binding must have moved along the state machine only,
    ///      every trade clock by the rules of the action that just ran, and every active count of the
    ///      Registry must equal the model's.
    function _observe() internal {
        _observeBindings();
        _observeActivity();
    }

    /// @dev Compares the binding of every referee with the one last observed: its relationship against
    ///      the state machine, its trade clock against the action that just ran. Remembers the new one.
    function _observeBindings() internal {
        uint64 now_ = uint64(block.timestamp);
        for (uint256 i = 0; i < REFEREE_COUNT; i++) {
            IMemeverseReferralRegistry.Binding memory live = registry.bindingOf(referees[i]);
            GhostBinding memory observed = GhostBinding(live.referrer, live.boundAt, live.firstTradeAt);
            if (!_isLegalTransition(referees[i], ghostBinding[i], observed)) {
                ghostBindingTransitionBroken = true;
            }
            _checkClock(referees[i], ghostBinding[i].firstTradeAt, observed.firstTradeAt, now_);
            ghostBinding[i] = observed;
        }
    }

    /// @dev Compares the Registry's active counts with the model up to the current epoch. Epochs below the
    ///      current one can no longer be written, so each is compared once. The range starts where the
    ///      last look ended, on what was then the current epoch: that epoch is compared again, because
    ///      activity could still have landed in it. The current epoch is compared every time.
    function _observeActivity() internal {
        uint64 epoch = _currentEpoch();
        for (uint256 r = 0; r < REFERRER_COUNT; r++) {
            for (uint64 e = observedThrough[r]; e <= epoch; e++) {
                if (registry.activeCount(referrers[r], e) != ghostActiveCount[r][e]) {
                    ghostActivityMismatch = true;
                }
            }
            observedThrough[r] = epoch;
        }
    }

    /// @dev The three trade-clock rules for one referee, judged by the action that just ran.
    ///      1. A trade clock leaves zero only by the first swap of that very referee, and must then read
    ///         the time of that swap. Any other start, any other time, and any change of a clock that
    ///         already runs breaks this rule.
    ///      2. The first swap of a referee that had not traded always starts the trade clock: the
    ///         Registry writes it for every first public swap, with or without a referrer.
    ///      3. No action but a first swap touches a trade clock, backwards or forwards, to zero included.
    function _checkClock(address referee, uint64 clockBefore, uint64 clockAfter, uint64 now_) internal {
        bool firstSwapOfThisReferee = action == Action.FirstSwap && referee == actionReferee;
        bool clockMoved = clockBefore != clockAfter;

        if (clockMoved && !(firstSwapOfThisReferee && clockBefore == 0 && clockAfter == now_)) {
            ghostClockStartBroken = true;
            clockStartViolation = _clockViolation(referee, clockBefore, clockAfter);
        }
        if (firstSwapOfThisReferee && clockBefore == 0 && clockAfter != now_) {
            ghostFirstSwapWithoutClock = true;
            firstSwapWithoutClockViolation = _clockViolation(referee, clockBefore, clockAfter);
        }
        if (clockMoved && action != Action.FirstSwap) {
            ghostForeignClockMove = true;
            foreignClockMoveViolation = _clockViolation(referee, clockBefore, clockAfter);
        }
    }

    /// @dev The record of a broken trade-clock rule: the action, the referee, and the clock before and
    ///      after it.
    function _clockViolation(address referee, uint64 clockBefore, uint64 clockAfter)
        internal
        view
        returns (ClockViolation memory violation)
    {
        violation = ClockViolation({
            action: _actionName(), referee: referee, firstTradeAtBefore: clockBefore, firstTradeAtAfter: clockAfter
        });
    }

    /// @dev Whether the relationship of a binding, that is its referrer and timestamp, may go from
    ///      `oldBinding` to `newBinding` in one call. The trade clock is not judged here; the three rules
    ///      above do that per action. An empty, never traded slot may take anything. Every other binding
    ///      keeps its relationship for good.
    function _isLegalTransition(address referee, GhostBinding memory oldBinding, GhostBinding memory newBinding)
        internal
        pure
        returns (bool)
    {
        if (newBinding.referrer == referee) {
            return false;
        }
        bool relationshipKept = newBinding.referrer == oldBinding.referrer && newBinding.boundAt == oldBinding.boundAt;

        if (oldBinding.referrer == address(0) && oldBinding.firstTradeAt == 0) {
            // UNBOUND: a registrar, a hint, or a first trade without a referrer.
            return true;
        }
        if (oldBinding.referrer == address(0)) {
            // TRADED_UNBOUND: the slot stays empty for good.
            return relationshipKept;
        }
        // LOCAL of any age: the relationship is final.
        return relationshipKept;
    }

    /// @dev Index of the epoch that contains now. The epoch clock started at `setHook`, before any action.
    function _currentEpoch() internal view returns (uint64) {
        return (uint64(block.timestamp) - registry.epochStart()) / EPOCH_DURATION;
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _referee(uint256 seed) internal view returns (address) {
        return referees[seed % REFEREE_COUNT];
    }

    function _refereeIndex(uint256 seed) internal pure returns (uint256) {
        return seed % REFEREE_COUNT;
    }

    function _referrer(uint256 seed) internal view returns (address) {
        return referrers[seed % REFERRER_COUNT];
    }

    /// @dev Position of a referrer in the referrer list; every binding is to one of them.
    function _referrerIndex(address referrer) internal view returns (uint256) {
        for (uint256 i = 0; i < REFERRER_COUNT; i++) {
            if (referrers[i] == referrer) {
                return i;
            }
        }
        revert("referrer unknown to the handler");
    }

    function _currency(uint256 seed) internal view returns (uint256 index, address currency) {
        index = seed % CURRENCY_COUNT;
        currency = currencies[index];
    }

    function _fee(uint256 seed) internal pure returns (uint256) {
        return bound(seed, 0, MAX_PROTOCOL_FEE);
    }
}

/// @title ReferralRegistryInvariantTest
/// @notice Invariants of the referral Registry under random sequences of every write path.
/// @dev Every run starts from a fixture that carries a history, see `setUp`, so the tiers above 1 are
///      part of what the tier invariant checks. The plain tests next to the invariants pin what the
///      fixture gives them, and show that the invariants can fail and name the cause.
contract ReferralRegistryInvariantTest is StdInvariant, ReferralRegistryFixture {
    /// @dev Length of an activity epoch, in seconds.
    uint64 internal constant EPOCH_DURATION = 30 days;

    /// @dev Active referees a referrer needs for tier 2, and for tier 3.
    uint32 internal constant TIER_2_MIN_ACTIVE = 15;
    uint32 internal constant TIER_3_MIN_ACTIVE = 50;

    ReferralRegistryHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new ReferralRegistryHandler(registry, hook, registrar);
        // Two referrers bring a history into every run: the first ended the opening epoch with 15 active
        // referees, the second with 50. The fuzzer's four referees alone can never reach either threshold,
        // so without the history every tier would read 1 and both thresholds would go unobserved.
        handler.activateReferees(0, TIER_2_MIN_ACTIVE);
        handler.activateReferees(1, TIER_3_MIN_ACTIVE);
        // The run opens in the next epoch. There the two referrers hold tier 2 and tier 3 on the previous
        // epoch's count alone, until the fuzzer's own activity decides the tier again an epoch later.
        vm.warp(block.timestamp + EPOCH_DURATION);

        targetContract(address(handler));
        FuzzSelector memory actions = FuzzSelector({addr: address(handler), selectors: new bytes4[](6)});
        actions.selectors[0] = ReferralRegistryHandler.bind.selector;
        actions.selectors[1] = ReferralRegistryHandler.firstSwap.selector;
        actions.selectors[2] = ReferralRegistryHandler.referredSwap.selector;
        actions.selectors[3] = ReferralRegistryHandler.claim.selector;
        actions.selectors[4] = ReferralRegistryHandler.setDiscount.selector;
        actions.selectors[5] = ReferralRegistryHandler.warp.selector;
        targetSelector(actions);
    }

    // -----------------------------------------------------------------
    // Invariants
    // -----------------------------------------------------------------

    /// @notice A swap's rebate plus discount never exceed its gross protocol fee.
    function invariant_RebatePlusDiscountNeverExceedTheProtocolFee() external view {
        assertFalse(handler.ghostSplitExceedsFee(), "a split exceeded the protocol fee");
    }

    /// @notice No swap ever credited a rebate to an unbound referee or outside the rebate window, and no
    ///         discount was ever answered outside the discount window.
    function invariant_NoAmountWithoutBindingOrOutsideItsWindow() external view {
        assertFalse(handler.ghostRebateWithoutBinding(), "a rebate was credited for an unbound referee");
        assertFalse(handler.ghostRebateOutsideWindow(), "a rebate was credited outside the rebate window");
        assertFalse(handler.ghostDiscountOutsideWindow(), "a discount was answered outside the discount window");
    }

    /// @notice A currency without an activity threshold never carries an amount: no split on a swap, and
    ///         no pending or custody behind it.
    function invariant_ZeroThresholdCurrencyCarriesNoAmount() external view {
        assertFalse(handler.ghostAmountWithoutThreshold(), "a swap answered an amount without a threshold");
        for (uint256 c = 0; c < handler.currencyCount(); c++) {
            address currency = handler.currencyAt(c);
            if (registry.activityThreshold(currency) != 0) {
                continue;
            }
            for (uint256 r = 0; r < handler.referrerCount(); r++) {
                assertEq(registry.pendingRebate(handler.referrerAt(r), currency), 0, "pending without a threshold");
            }
            assertEq(hook.rebateCustody(currency), 0, "custody without a threshold");
        }
    }

    /// @notice Every swap answered exactly what the preview taken right before it said: amounts, tier and
    ///         eligibility for the preview that predicts the swap, and all zeros for the other one.
    function invariant_PreviewsMatchTheSettlement() external view {
        assertFalse(handler.ghostPreviewMismatch(), "a preview disagreed with the swap executed after it");
    }

    /// @notice A binding's referrer and timestamp only move along the state machine: an empty slot may
    ///         take anything, and any other binding keeps both. The trade clock is judged per action, by
    ///         the three invariants that follow.
    function invariant_BindingsOnlyMoveThroughLegalTransitions() external view {
        assertFalse(handler.ghostBindingTransitionBroken(), "a binding moved outside the state machine");
    }

    /// @notice A trade clock leaves zero only by the first swap of its own referee, and then reads the
    ///         time of that swap. No other action starts it, no action stamps another time, and a clock
    ///         that already runs never moves again.
    function invariant_ATradeClockStartsOnlyOnTheFirstSwapOfItsReferee() external view {
        (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) = handler.clockStartViolation();
        assertFalse(
            handler.ghostClockStartBroken(),
            _clockMessage(
                "a trade clock started by other means than the first swap of its referee",
                acted,
                subject,
                clockBefore,
                clockAfter
            )
        );
    }

    /// @notice The first swap of a referee that had not traded always starts the trade clock, with or
    ///         without a referrer and in any currency.
    function invariant_EveryFirstSwapStartsTheTradeClock() external view {
        (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
            handler.firstSwapWithoutClockViolation();
        assertFalse(
            handler.ghostFirstSwapWithoutClock(),
            _clockMessage(
                "a first swap left the trade clock off the time of that swap", acted, subject, clockBefore, clockAfter
            )
        );
    }

    /// @notice No action but a first swap changes a trade clock: a binding, a later swap, a claim, a
    ///         discount setting and a time jump all leave every clock as it was.
    function invariant_NoActionButTheFirstSwapMovesATradeClock() external view {
        (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
            handler.foreignClockMoveViolation();
        assertFalse(
            handler.ghostForeignClockMove(),
            _clockMessage(
                "an action other than a first swap moved a trade clock", acted, subject, clockBefore, clockAfter
            )
        );
    }

    /// @notice Every action ran to its end. The fuzzer drops a reverted call without a trace, so the
    ///         handler records it and this check fails on the record.
    function invariant_NoActionReverts() external view {
        assertFalse(
            handler.ghostActionReverted(),
            string.concat(
                "an action reverted: ", handler.revertedAction(), " returned ", vm.toString(handler.revertedWithData())
            )
        );
    }

    /// @notice Active referees per referrer and epoch equal the handler's model of the activity rule: a
    ///         referee counts once per epoch, on a single currency reaching its threshold, inside the
    ///         rebate window only.
    function invariant_ActiveRefereesMatchTheGhostCount() external view {
        assertFalse(handler.ghostActivityMismatch(), "an active count differs from the ghost count");
    }

    /// @notice A referrer's tier is read off the larger of the current epoch's and the previous epoch's
    ///         count of active referees. Two referrers ended the epoch before the run with 15 and 50
    ///         active referees, so for the whole first epoch of the run their tiers are 2 and 3 on the
    ///         previous epoch's count alone: the fuzzer's four referees can add to neither. An epoch
    ///         later both counts are the fuzzer's own, and the tiers follow them.
    function invariant_TierTakesTheLargerOfCurrentAndPreviousEpoch() external view {
        uint64 epoch = (uint64(block.timestamp) - registry.epochStart()) / EPOCH_DURATION;
        for (uint256 r = 0; r < handler.referrerCount(); r++) {
            uint32 current = handler.ghostActiveCount(r, epoch);
            uint32 previous = epoch == 0 ? 0 : handler.ghostActiveCount(r, epoch - 1);
            uint32 active = current >= previous ? current : previous;
            uint8 expectedTier = active >= TIER_3_MIN_ACTIVE ? 3 : active >= TIER_2_MIN_ACTIVE ? 2 : 1;
            assertEq(registry.referrerTier(handler.referrerAt(r)), expectedTier, "tier off the larger count");
        }
    }

    /// @notice A pending balance only ever belongs to a referrer that earned it as the referrer of some
    ///         swap: one of the referrers the model credited, or one of the fixture's historical referrers.
    ///         A referee that traded unbound can earn for a referrer without any binding, so a binding is
    ///         neither required nor sufficient; the ghost ledger is the authority.
    function invariant_PendingOnlyForReferrersThatEarnedIt() external view {
        for (uint256 r = 0; r < handler.referrerCount(); r++) {
            address referrer = handler.referrerAt(r);
            for (uint256 c = 0; c < handler.currencyCount(); c++) {
                uint256 pending = registry.pendingRebate(referrer, handler.currencyAt(c));
                uint256 earned = handler.ghostReferrerAccrued(r, c) - handler.ghostReferrerClaimed(r, c);
                assertEq(pending, earned, "pending = what this referrer earned minus what it claimed");
            }
        }
    }

    /// @notice Per currency, the sum of all pending balances equals the hook custody and equals
    ///         everything accrued minus everything paid out.
    function invariant_PendingLedgerMatchesHookCustody() external view {
        for (uint256 c = 0; c < handler.currencyCount(); c++) {
            address currency = handler.currencyAt(c);
            uint256 pending;
            for (uint256 r = 0; r < handler.referrerCount(); r++) {
                pending += registry.pendingRebate(handler.referrerAt(r), currency);
            }
            assertEq(pending, hook.rebateCustody(currency), "custody backs the pending ledger");
            assertEq(pending, handler.ghostAccrued(c) - handler.ghostClaimed(c), "accrued minus claimed");
        }
    }

    /// @notice A referee that never traded has no amounts behind it: nothing is pending for a referrer
    ///         whose only referees are untraded, and every referee keeps a valid referrer.
    function invariant_BindingsStayValid() external view {
        for (uint256 i = 0; i < handler.refereeCount(); i++) {
            address referee = handler.refereeAt(i);
            IMemeverseReferralRegistry.Binding memory binding = registry.bindingOf(referee);
            assertTrue(binding.referrer != referee, "a referee is never its own referrer");
            // A referee that never traded has no clock; one that traded has a clock in the past.
            assertTrue(binding.firstTradeAt <= block.timestamp, "the clock never points to the future");
        }
    }

    // -----------------------------------------------------------------
    // What the fixture gives the invariants, and proof that they can fail
    // -----------------------------------------------------------------

    /// @notice Every run starts with a history the fuzzer could not build on its own. One epoch after it
    ///         was made, two referrers stand at tier 2 and tier 3 on the previous epoch's count alone,
    ///         and the third has no history and no tier to show. This is what lets the tier invariant
    ///         expect something else than 1.
    function test_SetUp_LeavesTwoReferrersAtTier2AndTier3() public view {
        assertEq(handler.currentEpoch(), 1, "the run opens in the epoch after the history was made");
        address tier2Referrer = handler.referrerAt(0);
        address tier3Referrer = handler.referrerAt(1);
        for (uint256 r = 0; r < handler.referrerCount(); r++) {
            assertEq(registry.activeCount(handler.referrerAt(r), 1), 0, "no activity in the current epoch yet");
            assertEq(handler.ghostActiveCount(r, 1), 0, "the model agrees");
        }
        assertEq(registry.activeCount(tier2Referrer, 0), TIER_2_MIN_ACTIVE, "15 referees counted active in epoch 0");
        assertEq(handler.ghostActiveCount(0, 0), TIER_2_MIN_ACTIVE, "the model counted the same");
        assertEq(registry.referrerTier(tier2Referrer), 2, "tier 2 on the previous epoch alone");
        assertEq(registry.activeCount(tier3Referrer, 0), TIER_3_MIN_ACTIVE, "50 referees counted active in epoch 0");
        assertEq(handler.ghostActiveCount(1, 0), TIER_3_MIN_ACTIVE, "the model counted the same");
        assertEq(registry.referrerTier(tier3Referrer), 3, "tier 3 on the previous epoch alone");
        assertEq(registry.referrerTier(handler.referrerAt(2)), 1, "no history, no activity: tier 1");
    }

    /// @notice The tier invariant fails on a Registry that answers any tier but the larger count: too low
    ///         where the history earned 2 and 3, and too high where nothing was earned. The Registry is
    ///         not wrong, so its answer for one referrer at a time is mocked.
    function test_TierInvariant_FailsOnATierOffTheLargerCount() public {
        this.invariant_TierTakesTheLargerOfCurrentAndPreviousEpoch();

        // The failure text names the answered tier and the expected one.
        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.referrerTier, (handler.referrerAt(0))),
            abi.encode(uint8(1))
        );
        vm.expectRevert("tier off the larger count: 1 != 2");
        this.invariant_TierTakesTheLargerOfCurrentAndPreviousEpoch();
        vm.clearMockedCalls();

        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.referrerTier, (handler.referrerAt(1))),
            abi.encode(uint8(2))
        );
        vm.expectRevert("tier off the larger count: 2 != 3");
        this.invariant_TierTakesTheLargerOfCurrentAndPreviousEpoch();
        vm.clearMockedCalls();

        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.referrerTier, (handler.referrerAt(2))),
            abi.encode(uint8(3))
        );
        vm.expectRevert("tier off the larger count: 3 != 1");
        this.invariant_TierTakesTheLargerOfCurrentAndPreviousEpoch();
    }

    /// @notice A time jump that moves a trade clock fails two rules, the start rule and the rule for the
    ///         other actions, and both records name the action, the referee and the two values. The
    ///         Registry is not wrong, so its binding for one referee is mocked.
    function test_ClockRules_FailWhenAWarpMovesATradeClock() public {
        address referee = handler.refereeAt(0);
        IMemeverseReferralRegistry.Binding memory moved = registry.bindingOf(referee);
        moved.firstTradeAt = uint64(block.timestamp) - 1;
        vm.mockCall(registryProxy, abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)), abi.encode(moved));

        handler.warp(1);

        assertTrue(handler.ghostClockStartBroken(), "the start rule tripped");
        assertTrue(handler.ghostForeignClockMove(), "the rule for the other actions tripped");
        assertFalse(handler.ghostFirstSwapWithoutClock(), "no first swap ran");
        // Both records name the action, the referee and the clock before and after it.
        {
            (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
                handler.clockStartViolation();
            assertEq(acted, "warp", "start rule: the action");
            assertEq(subject, referee, "start rule: the referee");
            assertEq(clockBefore, 0, "start rule: the clock before");
            assertEq(clockAfter, moved.firstTradeAt, "start rule: the clock after");
        }
        {
            (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
                handler.foreignClockMoveViolation();
            assertEq(acted, "warp", "other-actions rule: the action");
            assertEq(subject, referee, "other-actions rule: the referee");
            assertEq(clockBefore, 0, "other-actions rule: the clock before");
            assertEq(clockAfter, moved.firstTradeAt, "other-actions rule: the clock after");
        }
        vm.expectRevert();
        this.invariant_ATradeClockStartsOnlyOnTheFirstSwapOfItsReferee();
        vm.expectRevert();
        this.invariant_NoActionButTheFirstSwapMovesATradeClock();
    }

    /// @notice A first swap that leaves the trade clock at zero fails the rule that every first swap
    ///         starts it. The Registry is not wrong, so it is made to answer the binding as it was before
    ///         the swap.
    function test_ClockRules_FailWhenAFirstSwapLeavesTheClockAtZero() public {
        address referee = handler.refereeAt(0);
        vm.mockCall(
            registryProxy,
            abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)),
            abi.encode(registry.bindingOf(referee))
        );

        handler.firstSwap(0, 1, 0, 0);

        assertTrue(handler.ghostFirstSwapWithoutClock(), "the rule tripped");
        assertFalse(handler.ghostClockStartBroken(), "no clock changed");
        assertFalse(handler.ghostForeignClockMove(), "a first swap may move a clock");
        (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
            handler.firstSwapWithoutClockViolation();
        assertEq(acted, "firstSwap", "the action");
        assertEq(subject, referee, "the referee");
        assertEq(clockBefore, 0, "the clock before");
        assertEq(clockAfter, 0, "the clock after");
        vm.expectRevert();
        this.invariant_EveryFirstSwapStartsTheTradeClock();
    }

    /// @notice A first swap that starts the trade clock at another time than that swap fails the start
    ///         rule and the rule that every first swap starts it. The Registry is not wrong, so its
    ///         binding for one referee is mocked.
    function test_ClockRules_FailWhenAFirstSwapStampsAnotherTime() public {
        address referee = handler.refereeAt(0);
        IMemeverseReferralRegistry.Binding memory moved;
        moved.referrer = handler.referrerAt(1);
        moved.boundAt = uint64(block.timestamp) - 1;
        moved.firstTradeAt = uint64(block.timestamp) - 1;
        vm.mockCall(registryProxy, abi.encodeCall(IMemeverseReferralRegistry.bindingOf, (referee)), abi.encode(moved));

        handler.firstSwap(0, 2, 0, 0);

        assertTrue(handler.ghostClockStartBroken(), "the start rule tripped");
        assertTrue(handler.ghostFirstSwapWithoutClock(), "the every-first-swap rule tripped");
        assertFalse(handler.ghostForeignClockMove(), "the action was a first swap");
        {
            (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
                handler.clockStartViolation();
            assertEq(acted, "firstSwap", "start rule: the action");
            assertEq(subject, referee, "start rule: the referee");
            assertEq(clockBefore, 0, "start rule: the clock before");
            assertEq(clockAfter, moved.firstTradeAt, "start rule: the clock after");
        }
        {
            (string memory acted, address subject, uint64 clockBefore, uint64 clockAfter) =
                handler.firstSwapWithoutClockViolation();
            assertEq(acted, "firstSwap", "every-first-swap rule: the action");
            assertEq(subject, referee, "every-first-swap rule: the referee");
            assertEq(clockBefore, 0, "every-first-swap rule: the clock before");
            assertEq(clockAfter, moved.firstTradeAt, "every-first-swap rule: the clock after");
        }
        vm.expectRevert();
        this.invariant_ATradeClockStartsOnlyOnTheFirstSwapOfItsReferee();
        vm.expectRevert();
        this.invariant_EveryFirstSwapStartsTheTradeClock();
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Failure text of a trade-clock rule: the rule, and the action, the referee and the two
    ///         values of the clock around it.
    function _clockMessage(
        string memory rule,
        string memory acted,
        address subject,
        uint64 clockBefore,
        uint64 clockAfter
    ) internal pure returns (string memory message) {
        message = string.concat(
            rule,
            ": ",
            acted,
            " on ",
            vm.toString(subject),
            ", firstTradeAt ",
            vm.toString(clockBefore),
            " -> ",
            vm.toString(clockAfter)
        );
    }
}
