// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/**
 * @title IMemeverseReferralRegistry
 * @notice Interface, events, and errors of the Memeverse referral Registry: the single source of truth for
 *         referral bindings, per-currency activity thresholds, and referrer rebate ledgers.
 * @dev Call directions and trust boundary:
 *      - hook -> Registry (`onFirstSwap`, `onReferredSwap`): only the hook may call. Both run on the swap
 *        path, so they write Registry storage and emit events but never make external calls.
 *      - Registry -> hook: `payRebate` on a claim, the only state-changing call and the only one that
 *        moves funds, outside the swap path. Owner-only configuration also makes read-only getter
 *        STATICCALLs: `setHook` reads `referralRegistry()` and `setActivityThreshold` (non-zero amount)
 *        reads `supportedProtocolFeeCurrencies(currency)`.
 *      - external registrar -> Registry (`bindReferral`): only whitelisted registrars.
 *      `currency` arguments are plain token addresses, matching the key the hook registers its
 *      protocol-fee currencies with.
 *
 *      Attribution. Every public swap carries a referrer address in its hook data (`referrerHint`). The
 *      referrer of a swap is that address when it is valid (non-zero and not the referee itself), otherwise
 *      the referrer of the referee's binding, which is zero when the referee is unbound. Tier, discount
 *      setting, rebate recipient, activity credit and the `referrer` of every event follow the referrer of
 *      that one swap.
 *
 *      Binding. A referee holds one binding per chain. It is written exactly once, by a whitelisted
 *      registrar before the referee's first swap or by the first swap itself when it carries a valid
 *      address, and no path changes it afterwards: an address carried by any later swap attributes that
 *      swap only. Bindings are per chain; the Registry has no cross-chain channel.
 *
 *      Ownership. `owner()` and `transferOwnership` come from the `OutrunOwnableUpgradeable` base. Only
 *      `owner()` is declared here; ownership cannot be renounced because the base has no
 *      `renounceOwnership`.
 */
interface IMemeverseReferralRegistry {
    /// @notice One referee's binding on this chain. Packed into two storage slots.
    struct Binding {
        /// @notice Referrer (link owner); zero when the referee is unbound.
        address referrer;
        /// @notice Timestamp of the binding. Audit trail only; never used for expiry.
        uint64 boundAt;
        /// @notice Timestamp of the referee's first public swap on this chain; zero means never traded.
        ///         Start of both referral windows (referrer rebate and referee discount).
        uint64 firstTradeAt;
    }

    // -----------------------------------------------------------------
    // Binding and swap accounting
    // -----------------------------------------------------------------

    /// @notice Binds `referrer` to `referee` on behalf of a whitelisted registrar.
    /// @dev Caller must be a whitelisted registrar, otherwise `NotRegistrar`. Writes only the empty slot of
    ///      a referee who has not traded yet; returns false without reverting when the referee is already
    ///      bound, whatever referrer it holds, or has already traded. A zero address reverts `ZeroAddress`
    ///      and `referrer == referee` reverts `SelfReferral`. Moves no funds.
    /// @param referee Account being referred.
    /// @param referrer Referrer to bind.
    /// @return bound True when the referee's slot was empty; false when the referee is already bound or has
    ///      already traded.
    function bindReferral(address referee, address referrer) external returns (bool bound);

    /// @notice Starts `referee`'s trade clock on its first public swap and binds the referrer hint when the
    ///         referee has no binding yet.
    /// @dev Only the hook may call, otherwise `NotHook`. The trade clock starts at most once per referee: the hook
    ///      keeps asking on the referee's swaps until a call answers with a clock, and a zero clock is not
    ///      cached, so the next swap asks again. When the referee has already traded it returns the existing
    ///      state without writing. The hint binds only when it is valid, that is non-zero and not the
    ///      referee itself, and the slot is empty; an existing binding is left untouched whatever the hint,
    ///      and nothing is announced for it. `RefereeFirstTrade` names the referrer of this swap, which is
    ///      the hint when it is valid and may therefore differ from the returned binding.
    /// @param referee Account-session principal of the swap.
    /// @param referrerHint Referrer address carried by the swap's hook data.
    /// @return referrer Referrer of `referee`'s binding after the call; zero when the referee stays unbound.
    /// @return firstTradeAt Timestamp of the referee's first public swap on this chain.
    function onFirstSwap(address referee, address referrerHint) external returns (address referrer, uint64 firstTradeAt);

    /// @notice Accounts one swap and returns how its gross protocol fee is split.
    /// @dev Only the hook may call, otherwise `NotHook`. `protocolFee` is the swap's pre-discount gross
    ///      protocol fee in `currency`. Both amounts round down and never exceed `protocolFee`. Returns zero
    ///      amounts when the referee never traded, the swap has no referrer, the currency has no activity
    ///      threshold, or both referral windows have expired. The swap's referrer is `referrerHint` when it
    ///      is valid, otherwise the referrer of `referee`'s binding; everything accounted and announced here
    ///      follows it. A valid hint attributes this swap only: the binding is never written here. Writes
    ///      storage and emits events only: it never calls out, so it is safe on the swap path.
    /// @param referee Account-session principal of the swap.
    /// @param referrerHint Referrer address carried by the swap's hook data.
    /// @param currency Currency the protocol fee is charged in.
    /// @param protocolFee Gross protocol fee of the swap, before any referral discount.
    /// @return rebate Referral rebate credited to the swap's referrer.
    /// @return discount Fee reduction kept by the trader.
    function onReferredSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        returns (uint256 rebate, uint256 discount);

    /// @notice Pays the caller's pending rebate in `currency` to `recipient`.
    /// @dev Pending rebates belong to the caller. Zero pending returns zero without reverting. Checks-effects-
    ///      interactions: the pending balance is zeroed before the hook is asked to pay, so a failed payout
    ///      rolls the whole call back. `recipient == address(0)` reverts `InvalidRecipient`.
    /// @param currency Currency of the pending rebate.
    /// @param recipient Payout destination.
    /// @return amount Paid out.
    function claimRebate(address currency, address recipient) external returns (uint256 amount);

    // -----------------------------------------------------------------
    // Owner configuration
    // -----------------------------------------------------------------

    /// @notice Returns the current owner.
    /// @return owner_ Address authorized for owner-only configuration and upgrades. Ownership cannot be
    ///      renounced: there is no `renounceOwnership`.
    function owner() external view returns (address owner_);

    /// @notice Adds or removes a registrar from the whitelist.
    /// @dev Only the owner.
    /// @param registrar Registrar contract.
    /// @param allowed Whether it may call `bindReferral`.
    function setRegistrar(address registrar, bool allowed) external;

    /// @notice Binds the hook whose swaps this Registry accounts.
    /// @dev Only the owner, and only once: a second call reverts `HookAlreadySet`. `hook_ == address(0)`
    ///      reverts `ZeroAddress`; `hook_.referralRegistry()` must return this Registry, otherwise
    ///      `HookMismatch`. Also starts the activity epoch clock.
    /// @param hook_ Hook proxy address.
    function setHook(address hook_) external;

    /// @notice Sets the activity threshold of a currency.
    /// @dev Only the owner. The threshold is the protocol-fee amount a referee must generate in one epoch to
    ///      count as active; zero makes the currency ineligible for referral economics and is always accepted.
    ///      A non-zero amount requires the hook to be bound and to support `currency` as a protocol-fee
    ///      currency: an unbound Registry reverts `HookNotBound`, and a currency the hook does not support
    ///      reverts `ActivityThresholdCurrencyUnsupported`. A zero currency reverts `InvalidThreshold`.
    /// @param currency Protocol-fee currency.
    /// @param amount Threshold in the currency's base units.
    function setActivityThreshold(address currency, uint256 amount) external;

    /// @notice Sets the caller's discount setting.
    /// @dev The caller is the referrer the setting applies to; it only affects later swaps. Values above
    ///      1500 bps revert `InvalidDiscount`.
    /// @param discountBps Requested discount, in bps of the total swap fee.
    function setReferrerDiscountBps(uint16 discountBps) external;

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Returns the referrer bound to `referee`, or zero when unbound.
    /// @dev The binding is written once and never changes, so this is not the referrer of any one swap: a
    ///      swap that carries a valid address is attributed to that address instead.
    function referrerOf(address referee) external view returns (address referrer);

    /// @notice Returns `referee`'s binding.
    function bindingOf(address referee) external view returns (Binding memory binding);

    /// @notice Returns whether `referee` has already made its first public swap on this chain.
    function hasTraded(address referee) external view returns (bool traded);

    /// @notice Returns a referrer's tier (1, 2, or 3), computed live from its active referee count.
    function referrerTier(address referrer) external view returns (uint8 tier);

    /// @notice Returns how many referees of `referrer` were counted active in `epoch`.
    function activeCount(address referrer, uint64 epoch) external view returns (uint32 count);

    /// @notice Returns a referrer's stored discount setting, in bps of the total swap fee.
    function referralSettings(address referrer) external view returns (uint16 discountBps);

    /// @notice Returns the activity threshold of a currency; zero means the currency is ineligible.
    function activityThreshold(address currency) external view returns (uint256 amount);

    /// @notice Returns a referrer's accrued, unclaimed rebate in a currency.
    function pendingRebate(address referrer, address currency) external view returns (uint256 amount);

    /// @notice Returns when `referee`'s referrer stops earning rebates: the first-trade timestamp plus the
    ///         rebate window. Zero while `referee` has not traded on this chain, because its windows have
    ///         not started.
    function referrerExpiresAt(address referee) external view returns (uint64 expiresAt);

    /// @notice Returns when `referee`'s discount stops applying: the first-trade timestamp plus the
    ///         discount window. Zero while `referee` has not traded on this chain.
    function discountExpiresAt(address referee) external view returns (uint64 expiresAt);

    /// @notice Returns the bound hook; zero until `setHook`.
    function hook() external view returns (address hookAddress);

    /// @notice Returns the timestamp activity epochs are counted from; zero until `setHook`.
    function epochStart() external view returns (uint64 start);

    /// @notice Returns whether `registrar` may call `bindReferral`.
    function isRegistrar(address registrar) external view returns (bool allowed);

    /// @notice Previews `onReferredSwap` for a referee who has already traded.
    /// @dev Read-only: writes nothing. Returns all zeros when the referee never traded. The previewed
    ///      swap's referrer is `referrerHint` when it is valid, otherwise the referee's bound referrer.
    /// @param referee Referee to preview for.
    /// @param referrerHint Referrer address the swap's hook data would carry.
    /// @param currency Currency the protocol fee would be charged in.
    /// @param protocolFee Gross protocol fee to preview.
    /// @return tier Tier used for the preview.
    /// @return rebate Rebate `onReferredSwap` would credit.
    /// @return discount Discount `onReferredSwap` would return.
    /// @return eligible Whether the swap produces any referral economics.
    function previewReferral(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        view
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible);

    /// @notice Previews a referee's first public swap: the split of the swap's referrer, with the full
    ///         referral windows starting now.
    /// @dev Read-only: writes nothing. Returns all zeros when the referee has already traded. The swap's
    ///      referrer is `referrerHint` when it is valid, otherwise the referrer a registrar bound before
    ///      the first swap; an unbound referee without a valid hint previews zeros.
    /// @param referee Referee to preview for.
    /// @param referrerHint Referrer address the swap's hook data would carry.
    /// @param currency Currency the protocol fee would be charged in.
    /// @param protocolFee Gross protocol fee to preview.
    /// @return tier Tier used for the preview.
    /// @return rebate Rebate the first swap would credit.
    /// @return discount Discount the first swap would return.
    /// @return eligible Whether the swap produces any referral economics.
    function previewFirstSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        view
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    /// @notice Emitted when a binding is written into an empty slot: by a registrar before the referee's
    ///         first swap, or by the first swap itself when it carries a valid referrer address.
    /// @dev A referee's binding is written once, so this is emitted at most once per referee. An address
    ///      carried by a later swap never emits it.
    event ReferralBound(address indexed referee, address indexed referrer, uint64 boundAt);

    /// @notice Emitted on a referee's first public swap on this chain.
    /// @param referrer The referrer of that first swap: the address the swap carried when valid, otherwise
    ///        the referrer bound before it; zero when there is neither.
    event RefereeFirstTrade(address indexed referee, address indexed referrer, uint64 firstTradeAt);

    /// @notice Emitted when a swap credits a non-zero rebate to a referrer's pending balance.
    /// @param referrer The referrer of that swap.
    event ReferralRebateAccrued(
        address indexed referee, address indexed referrer, address indexed currency, uint256 amount
    );

    /// @notice Emitted when a pending rebate is paid out.
    event ReferralRebateClaimed(
        address indexed referrer, address indexed currency, address indexed recipient, uint256 amount
    );

    /// @notice Emitted when a swap applies a non-zero fee discount to a referee.
    /// @param referrer The referrer of that swap, whose tier and discount setting decided the amount.
    /// @param tier Tier used for that swap.
    event RefereeDiscountApplied(
        address indexed referee, address indexed referrer, address indexed currency, uint256 amount, uint8 tier
    );

    /// @notice Emitted the first time a referee reaches the activity threshold in an epoch.
    /// @param referrer The referrer of the swap that crossed the threshold.
    event RefereeActive(address indexed referee, address indexed referrer, uint64 epoch);

    /// @notice Emitted when a referrer's tier changes.
    event ReferrerTierChanged(address indexed referrer, uint8 oldTier, uint8 newTier, uint64 epoch);

    /// @notice Emitted when a referrer changes its discount setting.
    event ReferrerSplitUpdated(address indexed referrer, uint16 oldDiscountBps, uint16 newDiscountBps);

    /// @notice Emitted when the owner changes a currency's activity threshold.
    event ActivityThresholdUpdated(address indexed currency, uint256 oldThreshold, uint256 newThreshold);

    /// @notice Emitted when the owner changes the registrar whitelist.
    event RegistrarUpdated(address indexed registrar, bool allowed);

    /// @notice Emitted when the owner binds the hook.
    event HookUpdated(address indexed hook);

    /// @notice Emitted when `setHook` starts the activity epoch clock.
    event EpochStarted(uint64 epochStart);

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    /// @notice Reverts when `bindReferral` is called by a registrar that is not whitelisted.
    error NotRegistrar();

    /// @notice Reverts when `onFirstSwap` / `onReferredSwap` is called by an address other than the bound hook.
    error NotHook();

    /// @notice Reverts when a binding would use the same address as referee and referrer.
    error SelfReferral();

    /// @notice Reverts when `setHook` is called a second time.
    error HookAlreadySet();

    /// @notice Reverts when `setHook` receives a hook bound to a different Registry.
    error HookMismatch();

    /// @notice Reverts when `setActivityThreshold` receives the zero currency.
    error InvalidThreshold();

    /// @notice Reverts when a non-zero activity threshold is set while no hook is bound.
    error HookNotBound();

    /// @notice Reverts when a non-zero activity threshold is set for a currency the bound hook does not
    ///         register as a protocol-fee currency.
    /// @param hook The bound hook.
    /// @param currency Currency the threshold was configured for.
    error ActivityThresholdCurrencyUnsupported(address hook, address currency);

    /// @notice Reverts when a discount setting exceeds 1500 bps.
    error InvalidDiscount();

    /// @notice Reverts when `claimRebate` receives the zero address as recipient.
    error InvalidRecipient();

    /// @notice Reverts when a required address is the zero address.
    error ZeroAddress();
}
