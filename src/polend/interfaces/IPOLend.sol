// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

interface IPOLend {
    enum MarketState {
        None,
        Genesis,
        Locked,
        Settled,
        Refund
    }

    /// @dev Registration-sentinel contract: `uAsset` is written exactly once by
    ///      `registerLendMarket` and never cleared, and no other field may be persistently
    ///      written while `uAsset == address(0)` — every later writer gates on a post-registration
    ///      value (`interestRate != 0` or the `state` machine). Registration seeds only the
    ///      non-zero fields and relies on the never-written slot reading zero for the rest, so a
    ///      zero-sentinel struct is definitionally all-zero.
    struct LendMarket {
        address uAsset;
        address yt;
        uint256 interestRate;
        // totalLeveragedInterest keeps storing the aggregate (real + credit) so existing
        // settlement / claim math is unchanged. real genesis = total - totalCreditInterest.
        uint256 totalLeveragedInterest;
        uint256 totalCreditInterest;
        uint256 totalLeveragedYT;
        MarketState state;
        // Cached GenesisCredit token address for this verse's uAsset, written on first
        // `leveragedGenesisWithCredit`. Locks the credit token identity at entry so finalize
        // burn / claimRefund payout never re-resolve via the mutable uAsset -> credit mapping
        // (which could drift if `setCredit` is changed mid-flight).
        address creditToken;
    }

    struct ResidualState {
        uint256 residualUAsset;
        uint256 residualMemecoin;
    }

    /// @notice Consolidated leveraged-debt snapshot for a registered verse.
    /// @dev Field order is positional ABI: 1-3 are interest raw units (real + GenesisCredit); 4 is
    ///      derived uAsset debt principal (`interest * 1e18 / interestRate`, debt units); 5 is the
    ///      1e18-scaled fixed market rate in `(0, 1e18]`; 6-9 are effective capacity figures.
    struct LeveragedDebtInfo {
        /// @notice Combined interest paid into the verse (`real + credit`, 18-dec raw units).
        uint256 totalLeveragedInterest;
        /// @notice Real-uAsset sliced interest (`totalLeveragedInterest - totalCreditInterest`, 18-dec raw units).
        uint256 totalRealLeveragedInterest;
        /// @notice GenesisCredit sliced interest (18-dec raw units).
        uint256 totalCreditInterest;
        /// @notice Derived aggregate leveraged debt principal (`totalLeveragedInterest * 1e18 / interestRate`, 18-dec raw units).
        uint256 totalLeveragedDebt;
        /// @notice Fixed market interest rate at registration (1e18-scaled, `(0, 1e18]`).
        uint256 interestRate;
        /// @notice Effective total debt cap clamped by aggregate genesis funds (debt units); `0` when inactive/closed.
        uint256 debtCap;
        /// @notice Max additional combined interest fitting under `debtCap` (interest raw units); `0` when inactive/closed.
        uint256 remainingAdditionalInterest;
        /// @notice Credit sub-cap (`Math.mulDiv(debtCap, creditDebtCapRatio, 10000)`, debt units); `0` when inactive/closed.
        uint256 creditDebtCap;
        /// @notice Additional Credit interest headroom under BOTH total and credit sub-caps.
        /// @dev Equals `min(remainingAdditionalInterest, remainingCreditSubCap)` (interest raw units), NOT isolated sub-cap
        ///      headroom when the shared total `debtCap` is tighter; `0` when inactive/closed.
        uint256 remainingAdditionalCreditInterest;
    }

    struct SettlementDustState {
        uint128 reserve;
        uint128 maxReserve;
    }

    error InvalidState();
    error InvalidClaim();
    error InvalidConfig();
    error DebtCapExceeded();
    /// @notice Reverts when `leveragedGenesisWithCredit` would push a verse's credit-derived
    ///         leveraged debt above the single-verse credit debt sub-cap (`creditDebtCap`).
    error CreditDebtCapExceeded();
    error PermissionDenied();
    error ZeroInput();
    error SettlementDustReserveExceeded(uint256 amount, uint256 capacity);
    error SettlementDustInsufficient(uint256 deficit, uint256 availableReserve);
    /// @notice Reverts when `leveragedGenesisWithCredit` is called for a verse whose uAsset has no
    ///         GenesisCredit token bound in the POLend uAsset -> credit mapping.
    error NoCreditForUAsset();

    /// @notice Reverts when `leveragedGenesisWithCredit` is called with `msg.sender` different
    ///         from the credited `user`: GenesisCredit is sink-only, so a credit-funded position
    ///         can only be opened by its holder for themselves (no sponsor-paid credit entries).
    /// @dev Fires immediately after the `ZeroInput` check, before the market-state checks and
    ///      the per-verse credit sub-cap check, so it takes precedence over `InvalidState`,
    ///      `DebtCapExceeded`, and `CreditDebtCapExceeded` for a mismatched payer.
    error CreditPayerMismatch(address payer, address user);

    /// @notice Reverts when a GenesisCredit binding or first use involves a non-18-decimal token.
    /// @dev GenesisCredit is fixed at 18 decimals, so credit-path raw-unit accounting only stays
    ///      correct when both the uAsset and the credit token are 18 decimals. Enforced when
    ///      `setCredit` binds a non-zero credit and again on the first credit entry before
    ///      caching `market.creditToken`.
    error CreditDecimalsMismatch(uint8 uAssetDecimals, uint8 creditDecimals);

    event ProtocolTreasuryChanged(address indexed oldTreasury, address indexed newTreasury);
    event DefaultInterestRateChanged(uint256 oldRate, uint256 newRate);
    event LeveragedDebtFactorChanged(uint256 oldFactor, uint256 newFactor);
    /// @notice Emitted when the owner updates the single-verse GenesisCredit debt sub-cap ratio.
    /// @param oldRatio Previous ratio in basis points (`0..10000`).
    /// @param newRatio New ratio in basis points (`0..10000`).
    event CreditDebtCapRatioChanged(uint256 oldRatio, uint256 newRatio);
    event LeveragedGenesis(
        uint256 indexed verseId, address indexed payer, address indexed user, uint256 interestAmount
    );
    event PreRedeemPTFee(
        uint256 indexed verseId, address indexed uAsset, uint256 ptAmount, uint256 uAssetBacking, address mintTo
    );
    event SettlementDustReserveConfigured(address indexed uAsset, uint128 oldMaxReserve, uint128 newMaxReserve);
    /// @notice Emitted when leveraged-genesis finalization burns the GenesisCredit escrowed by
    ///         POLendUpgradeable for credit-funded participants of `verseId`.
    /// @dev `totalCreditInterest` mirrors `market.totalCreditInterest` at finalization and matches
    ///      the amount burned from POLendUpgradeable's credit balance.
    event CreditBurned(uint256 indexed verseId, address indexed uAsset, uint256 totalCreditInterest);
    event SettlementDustReserveFunded(
        address indexed uAsset, address indexed funder, uint256 amount, uint256 credited, uint256 excess
    );
    event SettlementDustReserveConsumed(
        uint256 indexed verseId, address indexed uAsset, uint256 consumed, uint256 reserveAfter
    );
    event GlobalSettlementExecuted(
        uint256 indexed verseId,
        address indexed uAsset,
        uint256 verseDebt,
        uint256 recoveredUAsset,
        uint256 consumedSettlementDustReserve,
        uint256 settlementDustReserveAfter,
        uint256 residualUAsset,
        uint256 residualMemecoin
    );
    event ClaimRefund(uint256 indexed verseId, address indexed user, address indexed to, uint256 refundedAmount);
    /// @notice Emitted in `claimRefund` when the caller's GenesisCredit interest is refunded.
    /// @dev Independent from `ClaimRefund` so credit-only participants still emit a signal even
    ///      though the real-uAsset branch is skipped (real interest == 0). Mixed participants emit
    ///      both events in a single call. The credit `to` is always the caller (`user`): the credit
    ///      leg ignores `claimRefund`'s `to` argument, so the two events in one call can carry
    ///      different actual recipients.
    event CreditRefunded(uint256 indexed verseId, address indexed user, address indexed to, uint256 amount);
    /// @notice Emitted in `claimRefund` when the credit leg cannot be paid in this call (for
    ///         example while the credit token is paused or POLendUpgradeable is no longer a
    ///         registered credit sink).
    /// @dev The credit amount stays escrowed in POLendUpgradeable and the credit claim flag
    ///      stays unconsumed, so the caller can retry by calling `claimRefund` again once the
    ///      credit token can move again; the retry pays the credit leg only.
    event CreditRefundPending(uint256 indexed verseId, address indexed user, uint256 amount);
    event ClaimLeveragedYT(uint256 indexed verseId, address indexed user, address indexed to, uint256 amount);
    event ClaimResidual(
        uint256 indexed verseId, address indexed user, address indexed to, uint256 uAssetAmount, uint256 memecoinAmount
    );
    /// @notice Emitted when the owner binds or unbinds the GenesisCredit token for a uAsset.
    /// @param uAsset Universal asset whose credit binding changed.
    /// @param oldCredit Previous credit token address (zero when previously unbound).
    /// @param newCredit New credit token address (zero when unbound).
    event CreditTokenChanged(address indexed uAsset, address indexed oldCredit, address indexed newCredit);
    /// @notice Emitted when the owner enables, rotates, or revokes the trusted Credit router.
    /// @param oldRouter Previous router address (zero when disabled).
    /// @param newRouter New router address (zero when disabled).
    event CreditRouterChanged(address indexed oldRouter, address indexed newRouter);
    /// @notice Emitted when a user opens (or adds to) a leveraged-genesis position by escrowing
    ///         GenesisCredit (instead of the raw uAsset) as interest.
    /// @dev Escrow only — the credit is not burned here. It is burned later in
    ///      `finalizeLeveragedGenesis` (`CreditBurned`), or returned on the refund path (`claimRefund`, `CreditRefunded`).
    event LeveragedGenesisWithCredit(
        uint256 indexed verseId, address indexed payer, address indexed user, uint256 creditAmount
    );

    /// @notice Emitted when a verse's lend market is registered by the launcher.
    /// @param verseId Verse identifier the market was registered for.
    /// @param uAsset Universal asset backing the market.
    /// @param interestRate Interest rate (1e18-scaled) applied to the market.
    event LendMarketRegistered(uint256 indexed verseId, address indexed uAsset, uint256 interestRate);
    /// @notice Emitted when a failed verse's market transitions to `Refund`, enabling `claimRefund`.
    /// @param verseId Verse identifier whose market became refundable.
    event MarketRefundable(uint256 indexed verseId);
    /// @notice Emitted when a verse's leveraged genesis is finalized and its debt is locked.
    /// @param verseId Verse identifier that was finalized.
    /// @param uAsset Universal asset backing the market.
    /// @param debt Total leveraged debt locked for the verse.
    /// @param realInterestSwept Real-uAsset interest swept to the treasury.
    /// @param creditBurned GenesisCredit interest burned at finalization.
    event LeveragedGenesisFinalized(
        uint256 indexed verseId, address indexed uAsset, uint256 debt, uint256 realInterestSwept, uint256 creditBurned
    );
    /// @notice Emitted when the YT token and its total supply are recorded for a locked verse.
    /// @param verseId Verse identifier the YT was recorded for.
    /// @param yt YT token address.
    /// @param totalLeveragedYT Total YT to distribute pro-rata to leveraged participants.
    event LeveragedYTRecorded(uint256 indexed verseId, address indexed yt, uint256 totalLeveragedYT);

    function pause() external;

    function unpause() external;

    function setProtocolTreasury(address newTreasury) external;

    function setDefaultInterestRate(uint256 newRate) external;

    function setLeveragedDebtFactor(uint256 newFactor) external;

    /// @notice Update the single-verse GenesisCredit debt sub-cap ratio (onlyOwner).
    /// @dev Reverts `InvalidConfig` if `newRatio > 10000` (`0` pauses new credit entries; `10000`
    ///      disables the independent sub-cap). Non-retroactive: only affects subsequent
    ///      `leveragedGenesisWithCredit` writes and capacity previews for active Genesis markets.
    /// @param newRatio New ratio in basis points (`0..10000`).
    function setCreditDebtCapRatio(uint256 newRatio) external;

    function setMaxSettlementDustReserve(address uAsset, uint128 maxReserve) external;

    /// @notice Bind or unbind the GenesisCredit token for a uAsset (onlyOwner).
    /// @dev Reverts `ZeroInput` when `uAsset` is zero. A non-zero `newCredit` requires both the
    ///      uAsset and credit token to report 18 decimals, otherwise reverts
    ///      `CreditDecimalsMismatch`. Passing address(0) unbinds the uAsset for future cold
    ///      markets; an already cached `market.creditToken` remains unchanged.
    /// @param uAsset Universal asset key.
    /// @param newCredit Credit token address, or zero to unbind.
    function setCredit(address uAsset, address newCredit) external;

    /// @notice Set the single trusted address allowed to call `leveragedGenesisWithCreditFor`.
    /// @dev Zero disables routed credit entry without affecting the direct self-only entry.
    /// @param newRouter New trusted router address, or zero to disable.
    function setCreditRouter(address newRouter) external;

    function registerLendMarket(uint256 verseId) external;

    /// @notice Open or top up a leveraged-genesis position by paying real-uAsset interest.
    ///         Pulls `interestAmount` of uAsset from the payer (`msg.sender`) and credits the
    ///         leveraged position to `user`.
    /// @param verseId Memeverse identifier.
    /// @param interestAmount uAsset interest to pay (must be > 0).
    /// @param user Address credited with the leveraged position (may differ from the payer).
    /// @return borrowedAmount uAsset-denominated debt minted against this interest.
    function leveragedGenesis(uint256 verseId, uint256 interestAmount, address user)
        external
        returns (uint256 borrowedAmount);

    /// @notice Open or add to a leveraged-genesis position by paying interest in GenesisCredit
    ///         instead of the verse's uAsset. The credit token is escrowed (not burned) by POLendUpgradeable.
    ///         Pulled from the payer (`msg.sender`); the position is credited to `user`, which must
    ///         equal the payer.
    /// @dev A paused POLend reverts `EnforcedPause()` before any check below. Reverts `CreditPayerMismatch(payer, user)` immediately after the zero-input check when
    ///      `msg.sender != user`, before the state checks and the caps below. Caps then revert in
    ///      strict precedence: aggregate genesis-funds ceiling `InvalidConfig()`, total debt
    ///      cap `DebtCapExceeded()`, then single-verse credit sub-cap `CreditDebtCapExceeded()` where
    ///      `previewCreditDebt > Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, 10000)` (equivalently
    ///      `nextTotalCreditInterest > ((creditDebtCap + 1) * rate - 1) / 1e18`). Also reverts
    ///      `NoCreditForUAsset()` when the uAsset has no bound credit token, and
    ///      `CreditDecimalsMismatch` when first resolving a bound non-18-decimal token.
    /// @param verseId Memeverse identifier.
    /// @param creditAmount Amount of GenesisCredit to escrow as interest.
    /// @param user Address credited with the leveraged position (must equal `msg.sender`).
    /// @return borrowedAmount uAsset-denominated debt minted against this interest.
    function leveragedGenesisWithCredit(uint256 verseId, uint256 creditAmount, address user)
        external
        returns (uint256 borrowedAmount);

    /// @notice Open or add to a leveraged-genesis position through the trusted Credit router.
    ///         POLend pulls GenesisCredit directly from `user`; the router never holds or transfers credit.
    /// @dev Only the configured non-zero credit router may call this entry. The router must pass
    ///      its own caller as `user`, preserving self-funded ownership and refund routing.
    /// @param verseId Memeverse identifier.
    /// @param creditAmount Amount of GenesisCredit to escrow as interest.
    /// @param user Address credited with the leveraged position.
    /// @return borrowedAmount uAsset-denominated debt minted against this interest.
    function leveragedGenesisWithCreditFor(uint256 verseId, uint256 creditAmount, address user)
        external
        returns (uint256 borrowedAmount);

    function markRefundable(uint256 verseId) external;

    function finalizeLeveragedGenesis(uint256 verseId) external;

    function recordLeveragedYT(uint256 verseId, address yt, uint256 totalLeveragedYT) external;

    function executeGlobalSettlement(uint256 verseId) external;

    function fundSettlementDustReserve(address uAsset, uint256 amount) external;

    function preRedeemPTFee(uint256 verseId, uint256 ptAmount, address mintTo) external returns (uint256 uAssetBacking);

    function burnPreRedeemedBacking(uint256 verseId, uint256 amount) external;

    /// @notice Claim the caller's refunded leveraged interest for a Refund verse.
    /// @dev The two legs are independent: the real-uAsset part is paid to `to`, while the
    ///      GenesisCredit part is returned to the caller (`msg.sender`) regardless of `to`
    ///      (see `CreditRefunded`). If the credit token cannot move in this call (paused, or
    ///      POLendUpgradeable deregistered as a credit sink), the credit leg defers instead of
    ///      reverting: the real leg still pays, `CreditRefundPending` is emitted, the credit
    ///      stays escrowed, and a second `claimRefund` call retries the credit leg only once
    ///      the token can move again. Reverts `InvalidClaim` when both legs are zero or
    ///      already claimed.
    /// @param verseId Verse identifier (must be in Refund state).
    /// @param to Recipient of the real-uAsset refunded part (must not be zero).
    /// @return refundedAmount Real-uAsset amount refunded in this call (zero for credit-only
    ///         participants, on a credit-only retry, or when the real leg was already claimed).
    function claimRefund(uint256 verseId, address to) external returns (uint256 refundedAmount);

    function claimLeveragedYT(uint256 verseId, address to) external returns (uint256 amount);

    function claimResidual(uint256 verseId, address to) external returns (uint256 uAssetAmount, uint256 memecoinAmount);

    function getTotalLeveragedDebt(uint256 verseId) external view returns (uint256);

    function getUserLeveragedDebt(uint256 verseId, address user) external view returns (uint256);

    function getTotalDebtByUAsset(address uAsset) external view returns (uint256);

    function settlementDustStates(address uAsset) external view returns (uint128 reserve, uint128 maxReserve);

    /// @notice Returns the single-verse GenesisCredit debt sub-cap ratio in basis points (`0..10000`).
    /// @return Configured ratio applied to the clamped effective debt cap.
    function creditDebtCapRatio() external view returns (uint256);

    /// @notice Returns the GenesisCredit token bound to `uAsset`, or zero when unbound.
    /// @param uAsset Universal asset key.
    /// @return credit Bound credit token address.
    function creditOf(address uAsset) external view returns (address credit);

    /// @notice Returns the trusted address allowed to route Credit entries, or zero when disabled.
    /// @return Configured credit router address.
    function creditRouter() external view returns (address);

    /// @notice Consolidated leveraged-debt snapshot for a registered verse.
    /// @dev Reverts `InvalidState()` when the verse market is unregistered (`market.interestRate == 0`).
    ///      For all registered `MarketState`s (`None`/`Genesis`/`Locked`/`Settled`/`Refund`, regardless of
    ///      `maxReserve`), fields 1-5 hold cumulative totals and rate (`None` => `0` totals). Fields 6-9
    ///      (capacity figures) are computed only while market is `None`/`Genesis`, `maxReserve > 0`,
    ///      Launcher is in `Stage.Genesis`, and `totalNormalFunds < MAX_SUPPORTED_TOTAL_GENESIS_FUNDS`;
    ///      in all other states/conditions all four capacity fields return `0`.
    /// @param verseId Verse identifier.
    /// @return LeveragedDebtInfo struct with totals, rate, and capacity headroom.
    function getLeveragedDebtInfo(uint256 verseId) external view returns (LeveragedDebtInfo memory);

    function getTotalLeveragedInterest(uint256 verseId) external view returns (uint256);

    /// @notice Real-uAsset leveraged interest slice for a verse (aggregate minus GenesisCredit).
    /// @dev Returns `0` when the verse market is unregistered, matching `getTotalLeveragedInterest`
    ///      and `getTotalCreditInterest`.
    /// @param verseId Verse identifier.
    /// @return Real-uAsset interest paid into the verse's leveraged genesis.
    function getTotalRealLeveragedInterest(uint256 verseId) external view returns (uint256);

    function getTotalCreditInterest(uint256 verseId) external view returns (uint256);

    function getLendMarket(uint256 verseId) external view returns (LendMarket memory market);

    /// @notice Returns the verse uAsset bound to the market at registration.
    /// @param verseId Verse identifier.
    /// @return uAsset Address of the market's bound uAsset; address(0) when unregistered.
    function marketUAsset(uint256 verseId) external view returns (address);
}
