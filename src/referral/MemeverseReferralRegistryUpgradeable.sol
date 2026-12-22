// SPDX-License-Identifier: GPL-3.0
/* solhint-disable one-contract-per-file */
pragma solidity ^0.8.35;

/**
 * @title Memeverse referral Registry (logic and deployed leaf)
 * @notice Two contracts share this file. `MemeverseReferralRegistryCore` is abstract and holds the
 *         storage layout and all logic. `MemeverseReferralRegistryUpgradeable` is the deployed leaf: it
 *         fixes the two referral windows and binds the storage to its ERC-7201 namespace.
 * @dev The core is abstract for one reason only: the windows may change only through an implementation
 *      upgrade, and an upgrade must not fork the accounting. A window-extension implementation inherits
 *      the core, overrides just the two window functions, and is installed with an `upgradeToAndCall`
 *      that carries no call data, so nothing is re-initialized and no relationship is migrated.
 *
 *      Storage namespace. Every leaf that inherits the core MUST repeat this clause on its own contract
 *      header: `layout at erc7201("outrun.storage.MemeverseReferralRegistry")`. The clause can only sit
 *      on a leaf: the compiler rejects it on the abstract core, and forbids deriving from a contract that
 *      already carries it, so the core cannot pass it down. A leaf without the clause still compiles and
 *      addresses its storage from slot zero. Behind a proxy it reads none of the namespaced state and
 *      writes where no namespaced leaf ever looks, and the owner-only upgrade gate cannot detect it: the
 *      gate performs no target or layout check of its own, so a leaf that omits the clause installs
 *      cleanly. A codeless or non-proxiable target fails closed inside the UUPS `proxiableUUID()` probe.
 *      A leaf must not declare state variables of its own either. State
 *      is laid out from the base-most contract to the most derived one, so such a variable would land
 *      inside the namespace right after the Registry struct, exactly where the next appended field goes.
 *
 *      Ownership is not part of that namespace: the `OutrunOwnableUpgradeable` base keeps the owner in
 *      its own, `outrun.storage.Ownable`.
 *
 *      Attribution and binding. Every public swap carries a referrer address. The referrer of a swap is
 *      that address when it is valid, otherwise the referrer of the referee's binding, and tier, discount
 *      setting, rebate recipient, activity credit and events all follow the referrer of that one swap. A
 *      binding is written once, by a registrar before the referee's first swap or by the first swap
 *      itself, and no path changes it afterwards. Bindings are per chain: the Registry has no cross-chain
 *      channel.
 */

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {OutrunOwnable} from "../common/access/OutrunOwnable.sol";
import {OutrunOwnableUpgradeable} from "../common/access/OutrunOwnableUpgradeable.sol";
import {IMemeverseReferralRegistry} from "./interfaces/IMemeverseReferralRegistry.sol";
import {ReferralMath} from "./libraries/ReferralMath.sol";
import {IMemeverseUniswapHook} from "../swap/interfaces/IMemeverseUniswapHook.sol";

/**
 * @title MemeverseReferralRegistryCore
 * @notice Logic of the referral Registry: referral bindings, referrer tiers, rebate accounting, and rebate
 *         payout, on top of the repository's never-renounceable ownable base.
 * @dev Split from the deployable contract only to pin the two referral windows: they are abstract here
 *      and fixed by the leaf, because the windows may change only through an implementation upgrade, and
 *      that upgrade must reuse this accounting unchanged. The core cannot carry the storage namespace
 *      clause itself: every leaf declares the same `layout at erc7201(...)` on its own header, as the
 *      file header explains, since a proxy keeps its storage across upgrades.
 *
 *      Trust boundary:
 *      - Only the bound hook may account swaps (`onFirstSwap`, `onReferredSwap`). Both run on the swap
 *        path, so they write storage and emit events but never call out.
 *      - Outside the swap path, the Registry calls the hook in two ways: `payRebate` on a claim, the
 *        only state-changing call and the only one that moves funds; and read-only getter STATICCALLs
 *        during owner-only configuration (`referralRegistry()` in `setHook`,
 *        `supportedProtocolFeeCurrencies(currency)` in `setActivityThreshold` for a non-zero amount).
 *      - Only whitelisted registrars may bind on a user's behalf, and only before the user's first swap.
 *      - The owner is an explicit trust assumption: it can upgrade to any logic.
 */
abstract contract MemeverseReferralRegistryCore is
    IMemeverseReferralRegistry,
    OutrunOwnableUpgradeable,
    UUPSUpgradeable,
    ReentrancyGuardTransient
{
    using ReferralMath for uint64;
    using ReferralMath for uint32;
    using ReferralMath for uint8;
    using ReferralMath for uint256;

    /// @notice Protocol fee one referee generated in one currency within one epoch.
    struct EpochFee {
        uint64 epoch;
        uint256 amount;
    }

    /// @notice Per-referrer settings packed into a single storage word.
    /// @dev Field order keeps both fields in one slot: 2 bytes of `discountBps` followed by 1 byte of
    ///      `lastTier` (3 bytes total).
    struct ReferrerSettings {
        uint16 discountBps;
        uint8 lastTier;
    }

    /// @notice Read-only outcome of a referred swap, shared by the settlement and the previews.
    struct ReferredSplit {
        bool inRebateWindow;
        bool inDiscountWindow;
        uint64 epoch;
        uint8 tier;
        /// @dev The referrer's previous tier, read alongside the discount setting from the same packed
        ///      word before settlement.
        uint8 recordedTier;
        uint256 rebate;
        uint256 discount;
        /// @dev Activity threshold read when qualifying the currency; reused for the active-count comparison.
        uint256 activityThreshold;
    }

    /// @notice Storage layout of the referral Registry. Append-only: new fields go at the tail, never
    ///         reordered, renamed or retyped.
    /// @custom:storage-location erc7201:outrun.storage.MemeverseReferralRegistry
    struct ReferralRegistryStorage {
        /// @dev One binding per referee on this chain, written once and never changed. `firstTradeAt == 0`
        ///      means never traded.
        mapping(address referee => Binding) binding;
        /// @dev Packed per-referrer settings in one word: `discountBps` is the stored discount setting,
        ///      clamped per tier at settlement; `lastTier` is event and UI history only, while tiers are
        ///      computed live.
        mapping(address referrer => ReferrerSettings) referrerSettings;
        /// @dev Referees counted active per epoch. Written on the active event only, never cleared in bulk.
        mapping(address referrer => mapping(uint64 epoch => uint32)) activeCount;
        mapping(address referee => mapping(address currency => EpochFee)) epochFee;
        /// @dev Epoch a referee was last counted active in, stored as `epoch + 1`; 0 means never.
        mapping(address referee => uint64) lastActiveEpoch;
        mapping(address referrer => mapping(address currency => uint256)) pendingRebate;
        /// @dev Protocol fee a referee must generate in one epoch to count as active; 0 opts the
        ///      currency out of referral economics.
        mapping(address currency => uint256) activityThreshold;
        mapping(address registrar => bool) isRegistrar;
        /// @dev The one hook whose swaps are accounted; also the only caller of the swap accounting.
        address hook;
        /// @dev Start of the activity epoch clock, stamped when the hook is bound.
        uint64 epochStart;
    }

    /// @dev Namespaced storage. The leaf contract's `layout at erc7201(...)` binds this struct to the
    ///      ERC-7201 base slot of "outrun.storage.MemeverseReferralRegistry".
    ReferralRegistryStorage private referralRegistryStorage;

    /// @dev Restricts a call to whitelisted registrars.
    modifier onlyRegistrar() {
        if (!referralRegistryStorage.isRegistrar[msg.sender]) revert NotRegistrar();
        _;
    }

    /// @dev Restricts a call to the bound hook.
    ///      This also rejects every caller while no hook is bound, because the zero address can never be
    ///      `msg.sender`: until `setHook` the first public swap fails closed instead of starting trade
    ///      clocks that nobody accounts.
    modifier onlyHook() {
        if (msg.sender != referralRegistryStorage.hook) revert NotHook();
        _;
    }

    // -----------------------------------------------------------------
    // Initialization
    // -----------------------------------------------------------------

    /// @notice One-time proxy initializer. Writes the owner and nothing else.
    /// @dev The hook, activity thresholds and registrars start unset; the owner configures them after
    ///      deployment. The owner lives in the base's own namespace, outside the Registry storage.
    ///      Reverts `ZeroAddress` for a zero owner.
    /// @param initialOwner Address that becomes the initial owner.
    function initialize(address initialOwner) external initializer {
        if (initialOwner == address(0)) revert ZeroAddress();

        __OutrunOwnable_init(initialOwner);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Bridges the base's owner getter to the interface; the owner slot belongs to the base alone.
    function owner() public view override(OutrunOwnable, IMemeverseReferralRegistry) returns (address) {
        return super.owner();
    }

    // -----------------------------------------------------------------
    // Binding and swap accounting
    // -----------------------------------------------------------------

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Checks run in the order caller, addresses, state, so a rejected call never reaches a write.
    ///      A binding is final: this writes an empty slot of a referee who has not traded, nothing else.
    function bindReferral(address referee, address referrer) external override onlyRegistrar returns (bool bound) {
        if (referee == address(0) || referrer == address(0)) revert ZeroAddress();
        if (referrer == referee) revert SelfReferral();

        Binding storage current = referralRegistryStorage.binding[referee];
        if (current.firstTradeAt != 0 || current.referrer != address(0)) {
            // Already traded, so the slot is closed for good, or already bound: nothing is written.
            return false;
        }

        uint64 boundAt = _now();
        // The write is announced right below by `ReferralBound`; no call sits between the write and its
        // event.
        // forge-lint: disable-next-line(missing-events-access-control)
        current.referrer = referrer;
        current.boundAt = boundAt;
        emit ReferralBound(referee, referrer, boundAt);
        return true;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev The trade clock is written before the binding is resolved, so the binding and the clock start
    ///      are the same event: both windows run from this swap, never from an earlier registrar binding.
    ///      The returned referrer is the one of the binding, which is what the hook mirrors into its
    ///      cache; the first-trade event names the referrer of this swap, which may be another address.
    function onFirstSwap(address referee, address referrerHint)
        external
        override
        onlyHook
        returns (address referrer, uint64 firstTradeAt)
    {
        Binding storage current = referralRegistryStorage.binding[referee];
        if (current.firstTradeAt != 0) {
            // Defensive idempotency: a referee's trade clock starts at most once. The hook stops asking
            // once a call answered with a clock, so this branch guards a repeated call: it answers with the
            // existing state and must neither move the clock nor rebind.
            return (current.referrer, current.firstTradeAt);
        }
        firstTradeAt = _now();
        current.firstTradeAt = firstTradeAt;

        if (current.referrer == address(0) && _isValidReferrer(referee, referrerHint)) {
            // Only an empty slot is written: a binding is written once, here or by a registrar before this
            // swap, and never changes afterwards. The write is announced by `ReferralBound` right below.
            // forge-lint: disable-next-line(missing-events-access-control)
            current.referrer = referrerHint;
            current.boundAt = firstTradeAt;
            emit ReferralBound(referee, referrerHint, firstTradeAt);
        }
        emit RefereeFirstTrade(referee, _swapReferrer(current, referee, referrerHint), firstTradeAt);
        return (current.referrer, firstTradeAt);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Order matters: the tier in force at this call settles this swap, the rebate is credited, and
    ///      only then is this swap's fee counted for the referee's activity, which can move the tier of
    ///      later swaps but never of this one. Activity is counted inside the rebate window only: a
    ///      referee whose discount lapsed still counts, one whose rebate lapsed does not. Every account
    ///      and event below is taken under the referrer of this swap; the binding is not touched.
    function onReferredSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        override
        onlyHook
        returns (uint256 rebate, uint256 discount)
    {
        ReferralRegistryStorage storage $ = referralRegistryStorage;
        Binding storage current = $.binding[referee];
        address referrer = _swapReferrer(current, referee, referrerHint);
        ReferredSplit memory split = _referredSplit($, current.firstTradeAt, referrer, currency, protocolFee, _now());
        if (!split.inRebateWindow && !split.inDiscountWindow) {
            return (0, 0);
        }

        _recordTier($, referrer, split.tier, split.epoch, split.recordedTier);

        if (split.rebate > 0) {
            // The credit is announced by `ReferralRebateAccrued` on the next line, with no call between
            // the write and its event.
            // forge-lint: disable-next-line(missing-events-access-control)
            $.pendingRebate[referrer][currency] += split.rebate;
            emit ReferralRebateAccrued(referee, referrer, currency, split.rebate);
        }

        if (split.inRebateWindow) {
            EpochFee storage fee = $.epochFee[referee][currency];
            if (fee.epoch != split.epoch) {
                // Epochs are never cleared in bulk: a fee record resets the first time a newer epoch
                // touches it.
                fee.epoch = split.epoch;
                fee.amount = protocolFee;
            } else {
                fee.amount += protocolFee;
            }
            if (fee.amount >= split.activityThreshold && $.lastActiveEpoch[referee] != split.epoch + 1) {
                // First time this referee qualifies in this epoch. One referee counts once per epoch,
                // whatever eligible currency it qualified in, and it counts for the referrer of the swap
                // that crossed the threshold: a swap of the same referee and epoch under another referrer
                // never adds to that referrer's count.
                $.lastActiveEpoch[referee] = split.epoch + 1;
                ++$.activeCount[referrer][split.epoch];
                emit RefereeActive(referee, referrer, split.epoch);
                // The first `_recordTier` call above left `split.tier` as the recorded tier.
                _recordTier($, referrer, _activeReferees($, referrer, split.epoch).countTier(), split.epoch, split.tier);
            }
        }

        if (split.discount > 0) {
            emit RefereeDiscountApplied(referee, referrer, currency, split.discount, split.tier);
        }
        return (split.rebate, split.discount);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Effects, then the log, then the interaction: the pending balance is zeroed and the claim is
    ///      announced before the hook is asked to pay, so a payout that re-enters can never pay the same
    ///      rebate twice and anything the payout logs comes after the claim it follows. A payout that
    ///      reverts reverts the whole call, the log included. A pending balance only ever accrues through
    ///      a bound hook, so the hook check cannot trip in practice; it is kept so a rebate can never be
    ///      burned by paying into a codeless address.
    function claimRebate(address currency, address recipient) external override nonReentrant returns (uint256 amount) {
        if (recipient == address(0)) revert InvalidRecipient();

        ReferralRegistryStorage storage $ = referralRegistryStorage;
        amount = $.pendingRebate[msg.sender][currency];
        if (amount == 0) {
            return 0;
        }
        address hook_ = $.hook;
        if (hook_ == address(0)) revert NotHook();

        $.pendingRebate[msg.sender][currency] = 0;
        emit ReferralRebateClaimed(msg.sender, currency, recipient, amount);
        IMemeverseUniswapHook(hook_).payRebate(Currency.wrap(currency), recipient, amount);
    }

    // -----------------------------------------------------------------
    // Configuration
    // -----------------------------------------------------------------

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev `onlyOwner` only compares `msg.sender` with the owner slot and makes no call, so nothing can
    ///      run between the write and the event that announces it.
    function setRegistrar(address registrar, bool allowed) external override onlyOwner {
        // forge-lint: disable-next-line(missing-events-access-control)
        referralRegistryStorage.isRegistrar[registrar] = allowed;
        // forge-lint: disable-next-line(reentrancy-events)
        emit RegistrarUpdated(registrar, allowed);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev The hook pointer and the epoch clock are set together, so no swap can be accounted before
    ///      the clock runs: `setHook` is what opens the swap accounting (`onlyHook` rejects everyone
    ///      until then). The only call before the writes is the STATICCALL to the hook's
    ///      `referralRegistry()` getter: a static call can neither write state nor log, so it cannot
    ///      reorder anything. As in `setRegistrar`, `onlyOwner` makes no call either.
    function setHook(address hook_) external override onlyOwner {
        ReferralRegistryStorage storage $ = referralRegistryStorage;
        if ($.hook != address(0)) revert HookAlreadySet();
        if (hook_ == address(0)) revert ZeroAddress();
        if (IMemeverseUniswapHook(hook_).referralRegistry() != address(this)) revert HookMismatch();

        uint64 epochStart_ = _now();
        // forge-lint: disable-next-line(missing-events-access-control)
        $.hook = hook_;
        $.epochStart = epochStart_;
        // forge-lint: disable-next-line(reentrancy-events)
        emit HookUpdated(hook_);
        // forge-lint: disable-next-line(reentrancy-events)
        emit EpochStarted(epochStart_);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev The hook check is one-directional and runs only on a non-zero write: `setHook` does not walk
    ///      the threshold map, and zero is always accepted so a currency can be unwound once its hook no
    ///      longer supports it. The check carries one STATICCALL to the bound hook's
    ///      `supportedProtocolFeeCurrencies` getter before any write; a static call cannot write state or
    ///      emit events. `onlyOwner` makes no call, and the write is announced by the event right below it.
    function setActivityThreshold(address currency, uint256 amount) external override onlyOwner {
        if (currency == address(0)) revert InvalidThreshold();

        ReferralRegistryStorage storage $ = referralRegistryStorage;
        if (amount != 0) {
            address hook_ = $.hook;
            if (hook_ == address(0)) revert HookNotBound();
            if (!IMemeverseUniswapHook(hook_).supportedProtocolFeeCurrencies(currency)) {
                revert ActivityThresholdCurrencyUnsupported(hook_, currency);
            }
        }
        uint256 previousThreshold = $.activityThreshold[currency];
        // forge-lint: disable-next-line(missing-events-access-control)
        $.activityThreshold[currency] = amount;
        // forge-lint: disable-next-line(reentrancy-events)
        emit ActivityThresholdUpdated(currency, previousThreshold, amount);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev The caller is the referrer the setting applies to. Only the stored wish changes; the
    ///      effective discount is clamped per tier at settlement.
    function setReferrerDiscountBps(uint16 discountBps) external override {
        if (discountBps > ReferralMath.MAX_DISCOUNT_BPS) revert InvalidDiscount();

        ReferralRegistryStorage storage $ = referralRegistryStorage;
        ReferrerSettings storage settings = $.referrerSettings[msg.sender];
        uint16 previousDiscountBps = settings.discountBps;
        // Writes only the discount field so the packed `lastTier` byte is preserved.
        settings.discountBps = discountBps;
        emit ReferrerSplitUpdated(msg.sender, previousDiscountBps, discountBps);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @inheritdoc IMemeverseReferralRegistry
    function referrerOf(address referee) external view override returns (address referrer) {
        referrer = referralRegistryStorage.binding[referee].referrer;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function bindingOf(address referee) external view override returns (Binding memory binding) {
        binding = referralRegistryStorage.binding[referee];
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function hasTraded(address referee) external view override returns (bool traded) {
        traded = referralRegistryStorage.binding[referee].firstTradeAt != 0;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function referrerTier(address referrer) external view override returns (uint8 tier) {
        tier = _activeReferees(referralRegistryStorage, referrer, _currentEpoch()).countTier();
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function activeCount(address referrer, uint64 epoch) external view override returns (uint32 count) {
        count = referralRegistryStorage.activeCount[referrer][epoch];
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function referralSettings(address referrer) external view override returns (uint16 discountBps) {
        discountBps = referralRegistryStorage.referrerSettings[referrer].discountBps;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function activityThreshold(address currency) external view override returns (uint256 amount) {
        amount = referralRegistryStorage.activityThreshold[currency];
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function pendingRebate(address referrer, address currency) external view override returns (uint256 amount) {
        amount = referralRegistryStorage.pendingRebate[referrer][currency];
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Zero while the referee has not traded: an unstarted clock has no expiry, so the answer is
    ///      never the bare window.
    function referrerExpiresAt(address referee) external view override returns (uint64 expiresAt) {
        uint64 firstTradeAt = referralRegistryStorage.binding[referee].firstTradeAt;
        expiresAt = firstTradeAt == 0 ? 0 : firstTradeAt + _rebateWindow();
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Zero before the first trade, like `referrerExpiresAt`.
    function discountExpiresAt(address referee) external view override returns (uint64 expiresAt) {
        uint64 firstTradeAt = referralRegistryStorage.binding[referee].firstTradeAt;
        expiresAt = firstTradeAt == 0 ? 0 : firstTradeAt + _discountWindow();
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function hook() external view override returns (address hookAddress) {
        hookAddress = referralRegistryStorage.hook;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function epochStart() external view override returns (uint64 start) {
        start = referralRegistryStorage.epochStart;
    }

    /// @inheritdoc IMemeverseReferralRegistry
    function isRegistrar(address registrar) external view override returns (bool allowed) {
        allowed = referralRegistryStorage.isRegistrar[registrar];
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Read-only: runs the same `_referredSplit` as `onReferredSwap`, minus the ledger writes.
    function previewReferral(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        view
        override
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible)
    {
        ReferralRegistryStorage storage $ = referralRegistryStorage;
        Binding storage current = $.binding[referee];
        address referrer = _swapReferrer(current, referee, referrerHint);
        ReferredSplit memory split = _referredSplit($, current.firstTradeAt, referrer, currency, protocolFee, _now());
        return (split.tier, split.rebate, split.discount, split.inRebateWindow);
    }

    /// @inheritdoc IMemeverseReferralRegistry
    /// @dev Read-only: applies the binding rule of `onFirstSwap` without writing. The first trade is
    ///      taken to be `now`, so both windows are fully open.
    function previewFirstSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        view
        override
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible)
    {
        ReferralRegistryStorage storage $ = referralRegistryStorage;
        Binding storage current = $.binding[referee];
        if (current.firstTradeAt != 0) {
            return (0, 0, 0, false);
        }
        uint64 now_ = _now();
        // The binding the first swap would leave: the hint when it is valid, otherwise the referrer a
        // registrar bound before the first swap, if any.
        address referrer = _swapReferrer(current, referee, referrerHint);
        ReferredSplit memory split = _referredSplit($, now_, referrer, currency, protocolFee, now_);
        return (split.tier, split.rebate, split.discount, split.inRebateWindow);
    }

    // -----------------------------------------------------------------
    // Internal: windows, upgrade gate
    // -----------------------------------------------------------------

    /// @notice Length of the referrer rebate window, counted from the referee's first trade.
    /// @dev Fixed by the leaf. Lengthening it is an upgrade: every relationship, existing ones included,
    ///      is dated live by `firstTradeAt + window`, and nothing is backfilled for the past gap.
    function _rebateWindow() internal pure virtual returns (uint64);

    /// @notice Length of the referee discount window, counted from the referee's first trade.
    /// @dev Independent of the rebate window, but must never exceed it: the settlement rules are
    ///      written for two independent windows, and an upgrade that would open discounts after the
    ///      rebate window needs the rule set revised first.
    function _discountWindow() internal pure virtual returns (uint64);

    /// @inheritdoc UUPSUpgradeable
    /// @dev Owner-only UUPS gate with no target check of its own: a codeless target fails closed inside the UUPS
    ///      upgrade path (`proxiableUUID()` probe returns empty data and its ABI decoding reverts). This is not a
    ///      security boundary: the owner can upgrade to any logic, including one that no longer declares this
    ///      storage namespace, which the gate cannot see.
    function _authorizeUpgrade(address) internal view override onlyOwner {}

    // -----------------------------------------------------------------
    // Internal and private helpers
    // -----------------------------------------------------------------

    /// @dev Single read of the chain clock. Windows and epochs are dated in seconds: a validator
    ///      jittering the timestamp by a few seconds can only move a boundary swap by seconds. `uint64`
    ///      holds every timestamp for tens of billions of years, so the narrowing cannot truncate.
    function _now() internal view returns (uint64 timestamp) {
        // forge-lint: disable-next-line(unsafe-typecast)
        timestamp = uint64(block.timestamp);
    }

    /// @dev Index of the epoch that contains now.
    function _currentEpoch() private view returns (uint64) {
        return referralRegistryStorage.epochStart.epochOf(_now());
    }

    /// @dev Active referees that decide a referrer's tier in `epoch`: the larger of this epoch's and the
    ///      previous epoch's count. Every epoch starts at zero, so the previous count keeps a referrer's
    ///      tier for one epoch without activity; after a second quiet epoch both counts are zero and the
    ///      referrer settles at tier 1.
    function _activeReferees(ReferralRegistryStorage storage $, address referrer, uint64 epoch)
        private
        view
        returns (uint32 active)
    {
        uint32 currentEpochCount = $.activeCount[referrer][epoch];
        uint32 previousEpochCount = epoch == 0 ? 0 : $.activeCount[referrer][epoch - 1];
        active = currentEpochCount >= previousEpochCount ? currentEpochCount : previousEpochCount;
    }

    /// @dev The caller supplies the recorded tier for comparison with the newly computed tier. Only a tier
    ///      change requires a write and emits an event. The recorded tier is history only; it never feeds
    ///      back into a settlement.
    function _recordTier(
        ReferralRegistryStorage storage $,
        address referrer,
        uint8 tier,
        uint64 epoch,
        uint8 recordedTier
    ) private {
        if (recordedTier == tier) {
            return;
        }
        // Writes only the tier field so the packed discount setting is preserved.
        $.referrerSettings[referrer].lastTier = tier;
        emit ReferrerTierChanged(referrer, recordedTier, tier, epoch);
    }

    /// @dev Whether an address carried by a swap can be its referrer: it must be non-zero and differ from
    ///      the referee itself. A zero address or the referee's own is no address, never a revert.
    function _isValidReferrer(address referee, address referrerHint) private pure returns (bool) {
        return referrerHint != address(0) && referrerHint != referee;
    }

    /// @dev The referrer of one swap. The address the swap carries when it is valid, otherwise the
    ///      referrer of the referee's binding, which is zero when the referee is unbound. Shared by
    ///      `onFirstSwap`, `onReferredSwap` and both previews, so the four cannot drift apart. It reads
    ///      the binding as it stands when called: `onFirstSwap` calls it after its own binding write, so
    ///      a hint that binds is also the referrer of that first swap.
    function _swapReferrer(Binding storage binding, address referee, address referrerHint)
        private
        view
        returns (address referrer)
    {
        if (_isValidReferrer(referee, referrerHint)) {
            return referrerHint;
        }
        return binding.referrer;
    }

    /// @dev Read-only part of a referred swap under `referrer`. The outcome fields (window flags, epoch,
    ///      tier, rebate and discount) are zero or false when there is nothing to settle: the referee
    ///      never traded, the swap has no referrer, both windows have lapsed, or the currency takes no
    ///      part in referral economics. The windows are checked first, from the already-loaded clock
    ///      arguments alone, so a lapsed relationship never reads `activityThreshold`; it is read only
    ///      when at least one window is open and a threshold is configured, and is reused for the
    ///      rebate-window active-count comparison. The packed referrer settings word is loaded once, after
    ///      those early exits, and supplies both the discount setting and the recorded tier. Each amount is
    ///      paid only inside its own window, so a lapsed discount leaves its share with the treasury while
    ///      the rebate keeps accruing.
    function _referredSplit(
        ReferralRegistryStorage storage $,
        uint64 firstTradeAt,
        address referrer,
        address currency,
        uint256 protocolFee,
        uint64 now_
    ) private view returns (ReferredSplit memory split) {
        if (firstTradeAt == 0 || referrer == address(0)) {
            return split;
        }
        bool inRebateWindow = now_ < firstTradeAt + _rebateWindow();
        bool inDiscountWindow = now_ < firstTradeAt + _discountWindow();
        if (!inRebateWindow && !inDiscountWindow) {
            return split;
        }
        uint256 threshold = $.activityThreshold[currency];
        if (threshold == 0) {
            return split;
        }
        split.inRebateWindow = inRebateWindow;
        split.inDiscountWindow = inDiscountWindow;
        split.activityThreshold = threshold;
        ReferrerSettings storage settings = $.referrerSettings[referrer];
        split.recordedTier = settings.lastTier;
        split.epoch = $.epochStart.epochOf(now_);
        split.tier = _activeReferees($, referrer, split.epoch).countTier();
        (uint16 rebateBps, uint16 discountBps) = split.tier.splitBps(settings.discountBps);
        if (split.inRebateWindow) {
            split.rebate = protocolFee.shareOfFee(rebateBps);
        }
        if (split.inDiscountWindow) {
            split.discount = protocolFee.shareOfFee(discountBps);
        }
    }
}

/**
 * @title MemeverseReferralRegistryUpgradeable
 * @notice Deployable referral Registry: the Registry logic with a 730-day referrer rebate window and a
 *         365-day referee discount window, behind a UUPS proxy.
 * @dev This is the UUPS implementation contract. Do not call it directly: use the proxy for all
 *      interactions. The storage lives in the ERC-7201 namespace "outrun.storage.MemeverseReferralRegistry";
 *      an upgraded implementation must keep that namespace and the storage layout, and can only append.
 *      The namespace clause is repeated on this header on purpose, because every leaf of the core has to
 *      carry it, as the file header explains. The owner is kept by the `OutrunOwnableUpgradeable` base in
 *      its own namespace and can be transferred but never renounced.
 *
 *      The leaf takes no constructor argument. Its runtime code still embeds the address it is deployed
 *      at, through the `__self` immutable of the UUPS base, so the same creation code gives a different
 *      runtime code at every address.
 *
 *      The leaf declares no external function of its own: every one is inherited from the core and its
 *      bases. Refer to a function through the interface (`IMemeverseReferralRegistry.bindReferral`) or
 *      through the contract that declares it (`MemeverseReferralRegistryCore.initialize`,
 *      `UUPSUpgradeable.upgradeToAndCall`). `MemeverseReferralRegistryUpgradeable.<function>` does not
 *      compile for an inherited function: a member access on a contract name only reaches the public
 *      functions that contract itself declares.
 */
contract MemeverseReferralRegistryUpgradeable layout at erc7201("outrun.storage.MemeverseReferralRegistry")
    is
    MemeverseReferralRegistryCore
{
    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @notice Constructor of the UUPS implementation contract.
    /// @dev Takes no argument and writes no Registry-namespace state: it only disables the initializers on
    ///      the implementation itself, which must never be initialized directly, by locking OpenZeppelin's
    ///      Initializable storage in its own namespace and emitting `Initialized(type(uint64).max)`.
    ///      Ownership is written behind the proxy by `initialize`; the hook, activity thresholds and
    ///      registrars start unset and are configured by owner calls after deployment.
    constructor() {
        _disableInitializers();
    }

    /// @dev Rebates accrue, and activity is counted, for 730 days after the referee's first trade.
    function _rebateWindow() internal pure override returns (uint64) {
        return 730 days;
    }

    /// @dev The referee's fee discount applies for 365 days after its first trade.
    function _discountWindow() internal pure override returns (uint64) {
        return 365 days;
    }
}
