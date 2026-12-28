// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {IERC20} from "../common/token/OutrunERC20Init.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {OutrunSafeERC20} from "../common/token/OutrunSafeERC20.sol";
import {IPOLend} from "./interfaces/IPOLend.sol";
import {IPOLSplitter} from "./interfaces/IPOLSplitter.sol";
import {POLRedeemLib} from "./POLRedeemLib.sol";
import {IUniversalAssets} from "./interfaces/IUniversalAssets.sol";
import {IMemeverseLauncher} from "../verse/interfaces/IMemeverseLauncher.sol";
import {IGenesisCredit} from "../credit/interfaces/IGenesisCredit.sol";
import {OutrunOwnableUpgradeable} from "../common/access/OutrunOwnableUpgradeable.sol";

/// @title POLendUpgradeable
/// @notice Leveraged-genesis lend market: escrows leveraged interest (real uAsset and GenesisCredit),
///         mints debt to the launcher, runs global settlement, and distributes YT/residuals pro-rata.
contract POLendUpgradeable layout at erc7201("outrun.storage.POLend")
    is
    Initializable,
    OutrunOwnableUpgradeable,
    UUPSUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardTransient,
    IPOLend
{
    using OutrunSafeERC20 for IERC20;

    // Per-user claim flags: one bit per claim type, OR-ed into `claimFlags[verseId][account]` by
    // `_consumeClaimFlag` so each user can claim each type at most once (double-claim protection).
    uint8 internal constant CLAIM_REFUND = 1 << 0; // Refund leveraged interest after the verse fails (Refund state).
    uint8 internal constant CLAIM_LEVERAGED_YT = 1 << 1; // Claim YT share pro-rata to interest paid (Locked/Settled states).
    uint8 internal constant CLAIM_RESIDUAL = 1 << 2; // Claim residual uAsset/memecoin share pro-rata (Settled state).
    uint8 internal constant CLAIM_CREDIT_REFUND = 1 << 3; // Credit leg of claimRefund, decoupled from CLAIM_REFUND.
    // Lower bound on the product `leveragedDebtFactor * interestRate` (both 1e18-scaled),
    // i.e. (1e18)^2. Enforced in `_validateLeverageConfig` via `debtFactor >= ceil(1e36 / interestRate)`,
    // so a market always carries a non-trivial minimum leveraged-debt notional.
    uint256 internal constant MIN_LEVERAGED_DEBT_PRODUCT = 1e36;
    // Aggregate cap on normal + leveraged genesis funds (uAsset notional), bounding `_debtCapacity`'s
    // aggregate clamp below uint256.max and keeping settlement debt accounting within uint128 headroom.
    uint256 internal constant MAX_SUPPORTED_TOTAL_GENESIS_FUNDS = type(uint128).max;
    uint256 internal constant MAX_LEVERAGED_DEBT_FACTOR = uint256(type(uint128).max) * 1e18;
    uint256 internal constant BPS_BASE = 10000;

    /// @custom:storage-location erc7201:outrun.storage.POLend
    struct POLendStorage {
        uint256 defaultInterestRate;
        uint256 leveragedDebtFactor;
        address treasury;
        address launcher;
        address splitter;
        // GenesisCredit interest per user, recorded by leveragedGenesisWithCredit; added on top
        // of leveragedInterestPaid.
        mapping(uint256 => mapping(address => uint256)) creditInterestPaid;
        // Owner-managed uAsset -> GenesisCredit binding; one slot, preserving all other offsets.
        mapping(address uAsset => address credit) creditTokens;
        mapping(uint256 => LendMarket) lendMarkets;
        // Real-uAsset interest only (per user); credit is in creditInterestPaid, and the `totalInterestPaid`
        // getter sums both.
        mapping(uint256 => mapping(address => uint256)) leveragedInterestPaid;
        mapping(uint256 => ResidualState) residualStates;
        mapping(address => uint256) globalDebtByUAsset;
        mapping(address uAsset => SettlementDustState state) settlementDustStates;
        mapping(uint256 => mapping(address => uint8)) claimFlags;
        // Single-verse GenesisCredit debt sub-cap ratio in bps [0, BPS_BASE], appended at the end
        // so existing ERC-7201 slot offsets 0..12 stay unchanged.
        uint256 creditDebtCapRatio;
        // Trusted router allowed to call `leveragedGenesisWithCreditFor`; zero disables routed entry.
        // Appended after `creditDebtCapRatio` so existing slots 0..13 stay unchanged.
        address creditRouter;
    }

    POLendStorage private polendStorage;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    modifier onlyLauncher() {
        if (msg.sender != polendStorage.launcher) revert PermissionDenied();
        _;
    }

    modifier onlySplitter() {
        if (msg.sender != polendStorage.splitter) revert PermissionDenied();
        _;
    }

    /// @notice One-time proxy initializer. Sets the owner plus all integration pointers and leverage parameters.
    /// @param initialOwner Address to grant contract ownership.
    /// @param interestRate_ Default interest rate (1e18-scaled; (0, 1e18]).
    /// @param leveragedDebtFactor_ Leveraged-debt factor applied to the launcher debt cap.
    /// @param treasury_ Protocol treasury receiving the full real-uAsset leveraged interest slice at finalize, plus dust-reserve overflow from over-capacity funding.
    /// @param launcher_ MemeverseLauncherUpgradeable authorized to drive verse lifecycle.
    /// @param splitter_ POLSplitterUpgradeable authorized to redeem PTs and burn backing.
    /// @param creditDebtCapRatio_ Single-verse GenesisCredit debt sub-cap ratio in bps (`0..10000`).
    function initialize(
        address initialOwner,
        uint256 interestRate_,
        uint256 leveragedDebtFactor_,
        address treasury_,
        address launcher_,
        address splitter_,
        uint256 creditDebtCapRatio_
    ) external initializer {
        if (interestRate_ == 0) revert ZeroInput();
        if (interestRate_ > 1e18) revert InvalidConfig();
        if (treasury_ == address(0) || launcher_ == address(0) || splitter_ == address(0)) revert ZeroInput();
        if (creditDebtCapRatio_ > BPS_BASE) revert InvalidConfig();
        _validateLeverageConfig(interestRate_, leveragedDebtFactor_);

        __OutrunOwnable_init(initialOwner);
        __Pausable_init();

        polendStorage.defaultInterestRate = interestRate_;
        polendStorage.leveragedDebtFactor = leveragedDebtFactor_;
        polendStorage.treasury = treasury_;
        polendStorage.launcher = launcher_;
        polendStorage.splitter = splitter_;
        polendStorage.creditDebtCapRatio = creditDebtCapRatio_;
    }

    /// @notice Update the protocol treasury (onlyOwner). Emits `ProtocolTreasuryChanged`.
    /// @param newTreasury New treasury address (must not be zero).
    function setProtocolTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroInput();

        address oldTreasury = polendStorage.treasury;
        polendStorage.treasury = newTreasury;
        emit ProtocolTreasuryChanged(oldTreasury, newTreasury);
    }

    /// @notice Bind or unbind the GenesisCredit token for a uAsset (onlyOwner).
    /// @dev Reverts when `uAsset` is zero. A non-zero `newCredit` must differ from `uAsset`, report
    ///      18 decimals for both tokens, and answer the read-only `IGenesisCredit` accounting probe
    ///      (`mintCap`, `minted`, saturating `remainingMintCap` for this contract); passing zero
    ///      unbinds future cold markets without changing an already cached `market.creditToken`.
    /// @param uAsset Universal asset key.
    /// @param newCredit GenesisCredit token address, or zero to unbind.
    function setCredit(address uAsset, address newCredit) external onlyOwner {
        if (uAsset == address(0)) revert ZeroInput();
        if (newCredit != address(0)) {
            if (newCredit == uAsset) revert InvalidConfig();
            uint8 uAssetDecimals = IERC20Metadata(uAsset).decimals();
            uint8 creditDecimals = IERC20Metadata(newCredit).decimals();
            if (uAssetDecimals != 18 || creditDecimals != 18) {
                revert CreditDecimalsMismatch(uAssetDecimals, creditDecimals);
            }
            uint256 creditCap = IGenesisCredit(newCredit).mintCap(address(this));
            uint256 creditMinted = IGenesisCredit(newCredit).minted(address(this));
            uint256 creditRemaining = IGenesisCredit(newCredit).remainingMintCap(address(this));
            uint256 expectedRemaining = creditCap > creditMinted ? creditCap - creditMinted : 0;
            if (creditRemaining != expectedRemaining) revert InvalidConfig();
        }

        address oldCredit = polendStorage.creditTokens[uAsset];
        // The event is emitted immediately below; lint cannot associate the namespaced mapping
        // write with it.
        // forge-lint: disable-next-line(missing-events-access-control)
        polendStorage.creditTokens[uAsset] = newCredit;
        // forge-lint: disable-next-line(reentrancy-events)
        emit CreditTokenChanged(uAsset, oldCredit, newCredit);
    }

    /// @notice Set the single trusted address allowed to route Credit entries (onlyOwner).
    ///         Zero disables routed entry while keeping the direct self-only entry available.
    /// @param newRouter New trusted router address, or zero to revoke.
    function setCreditRouter(address newRouter) external onlyOwner {
        address oldRouter = polendStorage.creditRouter;
        // The event is emitted immediately below; lint cannot associate the struct write with it.
        // forge-lint: disable-next-line(missing-events-access-control)
        polendStorage.creditRouter = newRouter;
        // forge-lint: disable-next-line(reentrancy-events)
        emit CreditRouterChanged(oldRouter, newRouter);
    }

    /// @notice Update the default interest rate applied to future markets (onlyOwner). Emits `DefaultInterestRateChanged`.
    /// @param newRate New rate (1e18-scaled; (0, 1e18]).
    function setDefaultInterestRate(uint256 newRate) external onlyOwner {
        if (newRate == 0) revert ZeroInput();
        if (newRate > 1e18) revert InvalidConfig();

        _validateLeverageConfig(newRate, polendStorage.leveragedDebtFactor);
        uint256 oldRate = polendStorage.defaultInterestRate;
        polendStorage.defaultInterestRate = newRate;
        emit DefaultInterestRateChanged(oldRate, newRate);
    }

    /// @notice Update the leveraged-debt factor applied to the launcher debt cap (onlyOwner). Emits `LeveragedDebtFactorChanged`.
    /// @param newFactor New factor (must satisfy the leverage-config validation).
    function setLeveragedDebtFactor(uint256 newFactor) external onlyOwner {
        _validateLeverageConfig(polendStorage.defaultInterestRate, newFactor);
        uint256 oldFactor = polendStorage.leveragedDebtFactor;
        polendStorage.leveragedDebtFactor = newFactor;
        emit LeveragedDebtFactorChanged(oldFactor, newFactor);
    }

    /// @notice Update the single-verse GenesisCredit debt sub-cap ratio (onlyOwner).
    ///         Emits `CreditDebtCapRatioChanged`.
    /// @dev Reverts `InvalidConfig` if `newRatio > BPS_BASE`. `0` pauses new credit deposits while
    ///      leaving real leveraged genesis, refunds, and finalize unaffected; `BPS_BASE` removes the
    ///      independent sub-cap. Non-retroactive for already escrowed credit.
    /// @param newRatio New ratio in bps (`0..10000`).
    function setCreditDebtCapRatio(uint256 newRatio) external onlyOwner {
        if (newRatio > BPS_BASE) revert InvalidConfig();
        uint256 oldRatio = polendStorage.creditDebtCapRatio;
        polendStorage.creditDebtCapRatio = newRatio;
        emit CreditDebtCapRatioChanged(oldRatio, newRatio);
    }

    /// @notice Configure the settlement-dust reserve cap for a uAsset (onlyOwner). Emits `SettlementDustReserveConfigured`.
    /// @param uAsset Universal-asset address (must not be zero).
    /// @param maxReserve New reserve cap (must be >= the currently funded reserve).
    /// @dev Lifecycle constraints: the cap can never be zero (`maxReserve == 0` is the
    ///      "not configured" sentinel, also reused by `registerLendMarket`, `_debtCapacity`
    ///      and `fundSettlementDustReserve`) and lowering it below the currently funded
    ///      reserve reverts `InvalidConfig`. The reserve balance itself is a one-way pool —
    ///      see `fundSettlementDustReserve`'s dev note.
    function setMaxSettlementDustReserve(address uAsset, uint128 maxReserve) external onlyOwner {
        if (uAsset == address(0) || maxReserve == 0) revert ZeroInput();

        SettlementDustState storage state = polendStorage.settlementDustStates[uAsset];
        if (state.reserve > maxReserve) revert InvalidConfig();
        uint128 oldMaxReserve = state.maxReserve;
        state.maxReserve = maxReserve;
        emit SettlementDustReserveConfigured(uAsset, oldMaxReserve, maxReserve);
    }

    /// @notice Register a new lend market for a verse (onlyLauncher). Resolves the uAsset from the launcher
    ///         and seeds a market in `None` state with the default interest rate. The verse's uAsset must
    ///         already have a non-zero settlement-dust reserve configured.
    /// @param verseId Verse identifier to register.
    function registerLendMarket(uint256 verseId) external onlyLauncher {
        if (polendStorage.lendMarkets[verseId].uAsset != address(0)) revert InvalidState();
        _validateLeverageConfig(polendStorage.defaultInterestRate, polendStorage.leveragedDebtFactor);
        address uAsset = IMemeverseLauncher(polendStorage.launcher).getUAssetByVerseId(verseId);
        if (uAsset == address(0)) revert ZeroInput();
        if (polendStorage.settlementDustStates[uAsset].maxReserve == 0) revert InvalidConfig();
        // Seed only the non-zero identity/config fields: the market slot is fresh (uAsset guard
        // above), so yt, the three interest/YT totals, state (None) and creditToken already read
        // as their zero defaults — explicit zero stores would be pure gas cost.
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        market.uAsset = uAsset;
        market.interestRate = polendStorage.defaultInterestRate;
        emit LendMarketRegistered(verseId, uAsset, polendStorage.defaultInterestRate);
    }

    /// @notice Open or top up a leveraged-genesis position by paying real-uAsset interest.
    ///         Pulls `interestAmount` of uAsset from the payer (`msg.sender`) and accrues the
    ///         borrowed debt (interest / rate) against the verse, credited to `user`. Caps enforce
    ///         the per-verse debt ceiling and the aggregate genesis-funds limit.
    /// @param verseId Verse identifier (must be in Genesis stage).
    /// @param interestAmount uAsset interest to pay (must be > 0).
    /// @param user Address credited with the leveraged position (may differ from the payer).
    /// @return borrowedAmount Leveraged debt generated by this interest payment.
    function leveragedGenesis(uint256 verseId, uint256 interestAmount, address user)
        external
        whenNotPaused
        returns (uint256 borrowedAmount)
    {
        if (interestAmount == 0 || user == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        // Cache state once: all interleaved calls are external view, so `market.state` cannot
        // change between the guard and the None->Genesis transition below.
        MarketState currentState = market.state;
        // Cache rate and launcher once: the launcher calls below are external, so any read
        // between them would otherwise force a fresh SLOAD each time.
        uint256 rate = market.interestRate;
        if (rate == 0) revert InvalidState();
        if (currentState != MarketState.None && currentState != MarketState.Genesis) revert InvalidState();
        address marketUAsset_ = market.uAsset;
        address launcher_ = polendStorage.launcher;
        if (IMemeverseLauncher(launcher_).getStageByVerseId(verseId) != IMemeverseLauncher.Stage.Genesis) {
            revert InvalidState();
        }
        (uint256 nextTotalInterest,) = _checkLeverageCaps(market, verseId, interestAmount, rate, launcher_);

        borrowedAmount = Math.mulDiv(interestAmount, 1e18, rate);
        polendStorage.leveragedInterestPaid[verseId][user] += interestAmount;
        market.totalLeveragedInterest = nextTotalInterest;
        if (currentState == MarketState.None) market.state = MarketState.Genesis;
        IERC20(marketUAsset_).safeTransferFrom(msg.sender, address(this), interestAmount);
        emit LeveragedGenesis(verseId, msg.sender, user, interestAmount);
    }

    /// @notice Same accounting as `leveragedGenesis`, but interest is paid in GenesisCredit
    ///         (escrowed in POLendUpgradeable) instead of the verse's uAsset. Pulled from the
    ///         payer (`msg.sender`); the position is credited to `user`, which must equal the payer.
    /// @dev    Credit interest is tracked in a dedicated ledger (`creditInterestPaid` +
    ///         `market.totalCreditInterest`) and also added to `totalLeveragedInterest`, so debt
    ///         math and downstream settlement/claim logic stay identical to the real-uAsset path.
    ///         Authoritative aggregate-interest rationale: every debt/claim view sums
    ///         `leveragedInterestPaid + creditInterestPaid` per user over `totalLeveragedInterest`
    ///         (= real + credit) before converting or pro-rating.
    ///         CEI is preserved: state updates happen before the external transferFrom.
    /// @param verseId Verse identifier (must be in Genesis stage).
    /// @param creditAmount GenesisCredit to pay (must be > 0).
    /// @param user Address credited with the leveraged position (must equal the payer `msg.sender`;
    ///        a distinct payer reverts `CreditPayerMismatch` right after the zero-input check).
    /// @return borrowedAmount Leveraged debt generated by this credit payment.
    function leveragedGenesisWithCredit(uint256 verseId, uint256 creditAmount, address user)
        external
        whenNotPaused
        returns (uint256 borrowedAmount)
    {
        if (creditAmount == 0 || user == address(0)) revert ZeroInput();
        // Self-only credit entry: GenesisCredit is sink-only, so one holder cannot fund a position
        // credited to another. Checked before the state and cap checks below.
        if (msg.sender != user) revert CreditPayerMismatch(msg.sender, user);

        return _enterCredit(verseId, creditAmount, user);
    }

    /// @notice Open or top up a leveraged-genesis position through the trusted Credit router.
    ///         POLend pulls GenesisCredit directly from `user`; the router never holds credit.
    /// @dev Only the configured non-zero router may call this entry. The caller must be the
    ///      router so a revoked or never-configured address cannot open positions for users.
    /// @param verseId Verse identifier (must be in Genesis stage).
    /// @param creditAmount GenesisCredit to escrow (must be > 0).
    /// @param user Address credited with the leveraged position.
    /// @return borrowedAmount Leveraged debt generated by this credit payment.
    function leveragedGenesisWithCreditFor(uint256 verseId, uint256 creditAmount, address user)
        external
        whenNotPaused
        returns (uint256 borrowedAmount)
    {
        address router_ = polendStorage.creditRouter;
        if (router_ == address(0) || msg.sender != router_) revert PermissionDenied();
        if (creditAmount == 0 || user == address(0)) revert ZeroInput();

        return _enterCredit(verseId, creditAmount, user);
    }

    /// @notice Mark a verse's market as refundable (onlyLauncher). Transitions a `Genesis`-state
    ///         market to `Refund`, enabling `claimRefund` for participants of a failed verse.
    /// @param verseId Verse identifier to transition.
    function markRefundable(uint256 verseId) external onlyLauncher {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Genesis) revert InvalidState();
        market.state = MarketState.Refund;
        emit MarketRefundable(verseId);
    }

    /// @notice Finalize a verse's leveraged genesis and lock its debt (onlyLauncher). Sweeps the
    ///         full real-uAsset interest to the treasury, mints the aggregate debt as uAsset to the
    ///         launcher, burns the escrowed GenesisCredit for the credit-funded slice, and accrues
    ///         the verse debt to the per-uAsset global ledger.
    /// @dev The per-uAsset settlement-dust reserve is NOT funded from interest here — it is funded
    ///      solely by the Launcher's bootstrap unused uAsset (`_handleBootstrapResiduals` ->
    ///      `fundSettlementDustReserve`) and manual `fundSettlementDustReserve` calls.
    /// @param verseId Verse identifier to finalize.
    function finalizeLeveragedGenesis(uint256 verseId) external onlyLauncher {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Genesis) revert InvalidState();
        uint256 debt = _totalLeveragedDebt(market);
        if (debt == 0) revert InvalidState();

        address marketUAsset_ = market.uAsset;
        uint256 totalLeveragedInterest = market.totalLeveragedInterest;
        uint256 totalCredit = market.totalCreditInterest;
        // Only the real-uAsset slice was actually escrowed in this contract as `marketUAsset_`;
        // sweep it in full to the treasury. Credit-funded interest has no uAsset inflow and is
        // burned below. (Settlement-dust reserve funding sources: see the @dev above.)
        uint256 realInterest = totalLeveragedInterest - totalCredit;

        market.state = MarketState.Locked;
        polendStorage.globalDebtByUAsset[marketUAsset_] += debt;

        // Debt minting uses the aggregate (real + credit) interest via `_totalLeveragedDebt`, so
        // credit interest still backs `debt` for the launcher — the only behavioral change is that
        // the real-uAsset slice now sweeps entirely to treasury instead of being split reserve/treasury.
        IUniversalAssets(marketUAsset_).mint(polendStorage.launcher, debt);
        if (realInterest != 0) IERC20(marketUAsset_).safeTransfer(polendStorage.treasury, realInterest);

        // Burn the escrowed GenesisCredit so the credit-funded portion exits supply at finalize
        // time. Per-verse `totalCreditInterest` is exclusive of other verses (state machine
        // forbids re-entering `Genesis`), keeping the same-uAsset multi-verse pool conserved.
        if (totalCredit != 0) {
            // Read the cached credit token locked at first credit entry, not the live uAsset ->
            // credit binding (which setCredit could have changed). Guard against zero as defense
            // in depth — finalize only runs for markets that had credit participation, so the
            // cache is always populated when totalCredit != 0.
            address credit = market.creditToken;
            if (credit == address(0)) revert NoCreditForUAsset();
            IGenesisCredit(credit).burn(totalCredit);
            emit CreditBurned(verseId, marketUAsset_, totalCredit);
        }
        emit LeveragedGenesisFinalized(verseId, marketUAsset_, debt, realInterest, totalCredit);
    }

    /// @notice Record the YT token and its total supply for a locked verse (onlyLauncher). Enables
    ///         `claimLeveragedYT` to distribute YT pro-rata to leveraged participants.
    /// @param verseId Verse identifier (must be in Locked state).
    /// @param yt YT token address (must not be zero).
    /// @param totalLeveragedYT Total YT to distribute (must be > 0).
    function recordLeveragedYT(uint256 verseId, address yt, uint256 totalLeveragedYT) external onlyLauncher {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Locked || market.yt != address(0)) revert InvalidState();
        if (yt == address(0) || totalLeveragedYT == 0) revert ZeroInput();
        market.yt = yt;
        market.totalLeveragedYT = totalLeveragedYT;
        emit LeveragedYTRecorded(verseId, yt, totalLeveragedYT);
    }

    /// @notice Execute global settlement for a verse (onlyLauncher). Recovers uAsset from POL and
    ///         PT redemption, repays the verse debt, consumes the settlement-dust reserve to cover any
    ///         deficit, stores the residual uAsset/memecoin for pro-rata claims, and transitions the
    ///         market to `Settled`. Reverts if the reserve cannot cover a deficit.
    /// @param verseId Verse identifier (must be in Locked state).
    function executeGlobalSettlement(uint256 verseId) external onlyLauncher nonReentrant {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Locked) revert InvalidState();
        address marketUAsset_ = market.uAsset;

        // Stage 1 — recover auxiliary liquidity: pull POL/PT/LP backing the leveraged position from
        // the launcher, burn settled POL into uAsset (+memecoin), and redeem any PT into uAsset.
        (uint256 polAmount, uint256 ptAmount, uint256 lpUAsset) =
            IMemeverseLauncher(polendStorage.launcher).settleLeveragedAuxiliaryLiquidity(verseId);
        (uint256 burnedPolUAsset, uint256 burnedPolMemecoin) = _burnSettledPol(verseId, polAmount);
        uint256 redeemedPtUAsset;
        if (ptAmount != 0) {
            redeemedPtUAsset = IPOLSplitter(polendStorage.splitter).redeemPT(verseId, ptAmount, address(this));
        }

        // Stage 2 — compare total recovered uAsset against the leveraged debt. A surplus becomes the
        // claimable residual; a deficit is covered by the per-uAsset settlement-dust reserve (revert
        // if the reserve cannot cover it). The reserve SSTORE happens here so the ledger is consistent
        // before any external repay below.
        uint256 totalRecoveredUAsset = lpUAsset + burnedPolUAsset + redeemedPtUAsset;
        uint256 debt = _totalLeveragedDebt(market);
        SettlementDustState storage dustState = polendStorage.settlementDustStates[marketUAsset_];
        uint256 reserveBeforeSettlement = dustState.reserve;
        uint256 reserveAfterSettlement = reserveBeforeSettlement;

        uint256 residualUAsset;
        uint256 consumedSettlementDustReserve;
        if (totalRecoveredUAsset >= debt) {
            residualUAsset = totalRecoveredUAsset - debt;
        } else {
            uint256 deficit = debt - totalRecoveredUAsset;
            if (deficit > reserveBeforeSettlement) revert SettlementDustInsufficient(deficit, reserveBeforeSettlement);
            consumedSettlementDustReserve = deficit;
            reserveAfterSettlement = reserveBeforeSettlement - deficit;
            dustState.reserve = uint128(reserveAfterSettlement);
            emit SettlementDustReserveConsumed(verseId, marketUAsset_, deficit, reserveAfterSettlement);
        }

        // Stage 3 — persist residual claim state, mark the market settled, and clear the leveraged
        // debt from the per-uAsset global ledger BEFORE the external repay, so the ledger decrement
        // cannot be skipped or observed mid-repay.
        // Settlement runs once per verse (Locked-only, Settled is terminal), so the residual slot
        // is fresh: zero residuals are already the storage default and only non-zero values pay
        // for a store.
        ResidualState storage residual = polendStorage.residualStates[verseId];
        if (residualUAsset != 0) residual.residualUAsset = residualUAsset;
        if (burnedPolMemecoin != 0) residual.residualMemecoin = burnedPolMemecoin;
        market.state = MarketState.Settled;
        if (debt != 0) polendStorage.globalDebtByUAsset[marketUAsset_] -= debt;

        // Stage 4 — repay the debt in uAsset to this contract's own balance via the universal asset.
        if (debt != 0) IUniversalAssets(marketUAsset_).repay(address(this), debt);

        emit GlobalSettlementExecuted(
            verseId,
            marketUAsset_,
            debt,
            totalRecoveredUAsset,
            consumedSettlementDustReserve,
            reserveAfterSettlement,
            residualUAsset,
            burnedPolMemecoin
        );
    }

    /// @notice Fund the settlement-dust reserve for a uAsset. Pulls `amount` from the caller; the
    ///         in-cap portion is credited to the reserve and any excess is forwarded to the treasury.
    ///         The launcher may over-fund beyond the cap (excess still spills to treasury); other
    ///         callers are rejected if `amount` exceeds the remaining capacity.
    /// @param uAsset Universal-asset address (must have a configured reserve cap).
    /// @param amount uAsset amount to deposit (must be > 0).
    /// @dev The reserve is a one-way pool: it only increases here (credited) and only
    ///      decreases through bounded settlement deficits in `executeGlobalSettlement`; no
    ///      active withdrawal path exists. Launcher bootstrap residuals are routed here
    ///      automatically with no opt-out; over-capacity excess spills to treasury and only
    ///      covers new funding, never the funded balance.
    function fundSettlementDustReserve(address uAsset, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroInput();

        SettlementDustState storage state = polendStorage.settlementDustStates[uAsset];
        uint256 maxReserve = state.maxReserve;
        if (maxReserve == 0) revert InvalidConfig();

        uint256 reserve = state.reserve;
        uint256 capacity = maxReserve - reserve;
        bool fromLauncher = msg.sender == polendStorage.launcher;
        if (!fromLauncher && amount > capacity) revert SettlementDustReserveExceeded(amount, capacity);

        IERC20(uAsset).safeTransferFrom(msg.sender, address(this), amount);
        uint256 credited = Math.min(amount, capacity);
        uint256 excess = amount - credited;
        // Skip the no-op SSTORE when reserve is already at capacity (launcher path: the
        // full amount spills to treasury as excess, credited == 0, reserve unchanged).
        if (credited != 0) state.reserve = uint128(reserve + credited);
        if (excess != 0) IERC20(uAsset).safeTransfer(polendStorage.treasury, excess);
        emit SettlementDustReserveFunded(uAsset, msg.sender, amount, credited, excess);
    }

    /// @notice Pre-redeem a PT-fee amount and mint its uAsset backing ahead of settlement (onlyLauncher).
    ///         Accrues the resulting uAsset backing to the per-uAsset global debt and mints it as
    ///         uAsset to `mintTo` for immediate distribution; `settle` later repays an equal amount
    ///         to POLendUpgradeable out of the settled uAsset.
    /// @param verseId Verse identifier (must be in Locked state).
    /// @param ptAmount PT amount to pre-redeem (must be > 0).
    /// @param mintTo Recipient of the minted uAsset backing (must not be zero).
    /// @return uAssetBacking uAsset amount minted for the PT fee.
    function preRedeemPTFee(uint256 verseId, uint256 ptAmount, address mintTo)
        external
        onlyLauncher
        returns (uint256 uAssetBacking)
    {
        if (ptAmount == 0 || mintTo == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Locked) revert InvalidState();

        uAssetBacking = IPOLSplitter(polendStorage.splitter).preRedeemPTFee(verseId, ptAmount);
        polendStorage.globalDebtByUAsset[market.uAsset] += uAssetBacking;
        IUniversalAssets(market.uAsset).mint(mintTo, uAssetBacking);
        emit PreRedeemPTFee(verseId, market.uAsset, ptAmount, uAssetBacking, mintTo);
    }

    /// @notice Burn previously pre-redeemed uAsset backing (onlySplitter). Reverses the debt accrued
    ///         by `preRedeemPTFee` by repaying the uAsset from the splitter, keeping the global debt
    ///         ledger consistent after PT redemption.
    /// @param verseId Verse identifier whose backing to burn.
    /// @param amount uAsset amount to repay (must be > 0).
    function burnPreRedeemedBacking(uint256 verseId, uint256 amount) external onlySplitter {
        if (amount == 0) revert ZeroInput();

        address marketUAsset_ = polendStorage.lendMarkets[verseId].uAsset;
        polendStorage.globalDebtByUAsset[marketUAsset_] -= amount;
        IUniversalAssets(marketUAsset_).repay(polendStorage.splitter, amount);
    }

    /// @notice Refund a caller's leveraged-genesis interest after the verse fails and the market
    ///         enters `Refund`. Returns the real-uAsset interest paid in this call; any GenesisCredit
    ///         interest paid by the same caller is also refunded as the same-denomination credit token.
    /// @dev    The legs are independent, each gated by its own claim-flag bit (`CLAIM_REFUND` for the
    ///         real-uAsset leg, `CLAIM_CREDIT_REFUND` for the credit leg) so a credit leg that cannot
    ///         move in this call — the credit token is paused, or POLendUpgradeable is no longer a
    ///         registered credit sink — defers (`CreditRefundPending`, credit still escrowed, credit
    ///         bit still unset) instead of rolling back a real-uAsset payout in the same call. The
    ///         caller retries the credit leg with a second `claimRefund` call, which then pays the
    ///         credit leg only and returns zero. The entry guard rejects only when neither leg is
    ///         pending (both ledgers zero or already claimed), preserving double-claim `InvalidClaim`
    ///         semantics. The real leg consumes its flag before its transfer (CEI); the credit bit is
    ///         consumed only after its transfer succeeds, and `nonReentrant` covers the credit
    ///         transfer in between. Accumulator state is left intact; the per-verse state-machine
    ///         (Refund is terminal for these ledgers) provides the non-replay invariant — only the
    ///         per-user `claimFlags` bits need to flip.
    /// @param verseId Verse identifier (must be in Refund state).
    /// @param to Recipient of the refunded real-uAsset part (must not be zero); any GenesisCredit
    ///        part always returns to the caller, never to `to`.
    /// @return refundedAmount Real-uAsset amount refunded in this call (zero for credit-only
    ///         participants, on a credit-only retry, or when the real leg was already claimed).
    function claimRefund(uint256 verseId, address to) external nonReentrant returns (uint256 refundedAmount) {
        if (to == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Refund) revert InvalidState();

        uint256 realPaid = polendStorage.leveragedInterestPaid[verseId][msg.sender];
        uint256 creditPaid = polendStorage.creditInterestPaid[verseId][msg.sender];
        uint8 flags = polendStorage.claimFlags[verseId][msg.sender];
        bool realPending = realPaid != 0 && (flags & CLAIM_REFUND) == 0;
        bool creditPending = creditPaid != 0 && (flags & CLAIM_CREDIT_REFUND) == 0;
        // Reject only when neither leg is pending: both ledgers zero, or every positive leg already claimed.
        if (!realPending && !creditPending) revert InvalidClaim();

        // A positive credit ledger with no cached credit token is corrupt state (entry caches the
        // token), not a deferrable credit failure — keep the historical `NoCreditForUAsset` revert
        // atomic by checking before either leg pays.
        // Cached credit token, not the live uAsset -> credit binding — rationale: `finalizeLeveragedGenesis`.
        address credit = market.creditToken;
        if (creditPending && credit == address(0)) revert NoCreditForUAsset();

        if (realPending) {
            flags |= CLAIM_REFUND;
            polendStorage.claimFlags[verseId][msg.sender] = flags;
            // Returned value keeps the historical contract: real-uAsset interest refunded in this call.
            // Credit interest is surfaced through the `CreditRefunded` event.
            refundedAmount = realPaid;
            IERC20(market.uAsset).safeTransfer(to, realPaid);
            emit ClaimRefund(verseId, msg.sender, to, realPaid);
        }
        if (creditPending) {
            // Credit always returns to the caller, never to `to`: a refund must not move sink-only
            // credit to a third party. The real-uAsset leg above still pays `to`. A failed credit
            // transfer (paused token, deregistered sink) defers this leg only: the credit bit stays
            // unset and the credit stays escrowed for a retry call. The external `transfer` call is
            // used because `try` cannot wrap the internal-library `safeTransfer`; a `false` return
            // defers exactly like a revert.
            if (_tryCreditTransfer(credit, msg.sender, creditPaid)) {
                polendStorage.claimFlags[verseId][msg.sender] = flags | CLAIM_CREDIT_REFUND;
                emit CreditRefunded(verseId, msg.sender, msg.sender, creditPaid);
            } else {
                emit CreditRefundPending(verseId, msg.sender, creditPaid);
            }
        }
    }

    /// @notice Claim a caller's pro-rata share of leveraged YT for a locked or settled verse.
    ///         Share is `(real + credit interest paid) / totalLeveragedInterest` of the verse's
    ///         total YT; the per-user claim flag prevents double-claiming.
    /// @param verseId Verse identifier (Locked or Settled state).
    /// @param to Recipient of the YT (must not be zero).
    /// @return amount YT tokens transferred to `to`.
    function claimLeveragedYT(uint256 verseId, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Locked && market.state != MarketState.Settled) revert InvalidState();

        uint256 interestPaid = polendStorage.leveragedInterestPaid[verseId][msg.sender]
            + polendStorage.creditInterestPaid[verseId][msg.sender];
        uint256 totalLeveragedInterest = market.totalLeveragedInterest;
        if (interestPaid == 0 || totalLeveragedInterest == 0) revert InvalidClaim();

        _consumeClaimFlag(verseId, msg.sender, CLAIM_LEVERAGED_YT);
        // Floor (mulDiv default) is deliberate — same rationale as POLSplitterUpgradeable._ptToUAsset (authoritative).
        amount = Math.mulDiv(market.totalLeveragedYT, interestPaid, totalLeveragedInterest);
        IERC20(market.yt).safeTransfer(to, amount);
        emit ClaimLeveragedYT(verseId, msg.sender, to, amount);
    }

    /// @notice Claim a caller's pro-rata share of post-settlement residual uAsset and memecoin.
    ///         Share is `(real + credit interest paid) / totalLeveragedInterest` of the verse's
    ///         residual assets; the per-user claim flag prevents double-claiming.
    /// @param verseId Verse identifier (must be in Settled state).
    /// @param to Recipient of the residual assets (must not be zero).
    /// @return uAssetAmount Residual uAsset transferred to `to`.
    /// @return memecoinAmount Residual memecoin transferred to `to`.
    function claimResidual(uint256 verseId, address to)
        external
        nonReentrant
        returns (uint256 uAssetAmount, uint256 memecoinAmount)
    {
        if (to == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.state != MarketState.Settled) revert InvalidState();

        uint256 interestPaid = polendStorage.leveragedInterestPaid[verseId][msg.sender]
            + polendStorage.creditInterestPaid[verseId][msg.sender];
        uint256 totalLeveragedInterest = market.totalLeveragedInterest;
        if (interestPaid == 0 || totalLeveragedInterest == 0) revert InvalidClaim();

        _consumeClaimFlag(verseId, msg.sender, CLAIM_RESIDUAL);

        ResidualState storage residual = polendStorage.residualStates[verseId];
        // Floor (mulDiv default) is deliberate — same rationale as POLSplitterUpgradeable._ptToUAsset (authoritative).
        uAssetAmount = Math.mulDiv(residual.residualUAsset, interestPaid, totalLeveragedInterest);
        memecoinAmount = Math.mulDiv(residual.residualMemecoin, interestPaid, totalLeveragedInterest);

        if (uAssetAmount != 0) IERC20(market.uAsset).safeTransfer(to, uAssetAmount);
        if (memecoinAmount != 0) {
            address memecoin = IPOLSplitter(polendStorage.splitter).getMemecoin(verseId);
            IERC20(memecoin).safeTransfer(to, memecoinAmount);
        }
        emit ClaimResidual(verseId, msg.sender, to, uAssetAmount, memecoinAmount);
    }

    // --- View functions (replacing auto-generated public getters) ---

    /// @notice Default per-verse interest rate applied to newly registered lend markets.
    /// @return Configured default interest rate (1e18-scaled).
    function defaultInterestRate() external view returns (uint256) {
        return polendStorage.defaultInterestRate;
    }

    /// @notice Leveraged-debt multiplier factor (1e18-scaled) applied to the launcher debt cap base.
    function leveragedDebtFactor() external view returns (uint256) {
        return polendStorage.leveragedDebtFactor;
    }

    /// @notice Single-verse GenesisCredit debt sub-cap ratio in basis points (`0..10000`).
    /// @return Configured ratio applied to the clamped effective debt cap.
    function creditDebtCapRatio() external view returns (uint256) {
        return polendStorage.creditDebtCapRatio;
    }

    /// @notice Protocol treasury receiving leveraged-interest sweeps and dust-reserve overflow.
    /// @return Configured treasury address.
    function treasury() external view returns (address) {
        return polendStorage.treasury;
    }

    /// @notice Address of the authorized MemeverseLauncher integration.
    /// @return Configured launcher address.
    function launcher() external view returns (address) {
        return polendStorage.launcher;
    }

    /// @notice Address of the authorized POLSplitter integration.
    /// @return Configured splitter address.
    function splitter() external view returns (address) {
        return polendStorage.splitter;
    }

    /// @notice GenesisCredit token bound to `uAsset`, or zero when unbound.
    /// @param uAsset Universal asset key.
    /// @return credit Bound credit token address.
    function creditOf(address uAsset) external view returns (address credit) {
        return polendStorage.creditTokens[uAsset];
    }

    /// @notice Address of the trusted router allowed to call `leveragedGenesisWithCreditFor`.
    /// @return Configured router address, or zero when routed credit entry is disabled.
    function creditRouter() external view returns (address) {
        return polendStorage.creditRouter;
    }

    /// @notice Aggregate interest (real uAsset + GenesisCredit) a user paid into a verse's leveraged genesis.
    /// @param verseId Verse identifier.
    /// @param user Participant address.
    /// @return Combined real-uAsset and credit interest paid by the user.
    function totalInterestPaid(uint256 verseId, address user) external view returns (uint256) {
        // Sums the split real/credit ledgers — aggregate rationale: `leveragedGenesisWithCredit`'s @dev.
        return polendStorage.leveragedInterestPaid[verseId][user] + polendStorage.creditInterestPaid[verseId][user];
    }

    /// @notice Post-settlement residual assets claimable pro-rata by leveraged participants.
    /// @param verseId Settled verse identifier.
    /// @return residualUAsset Recovered uAsset left after repaying debt.
    /// @return residualMemecoin Recovered memecoin left after settlement.
    function residualStates(uint256 verseId) external view returns (uint256 residualUAsset, uint256 residualMemecoin) {
        ResidualState storage r = polendStorage.residualStates[verseId];
        residualUAsset = r.residualUAsset;
        residualMemecoin = r.residualMemecoin;
    }

    /// @notice Settlement-dust reserve configuration for a uAsset.
    /// @param uAsset Universal-asset address.
    /// @return reserve Current funded reserve covering settlement deficits.
    /// @return maxReserve Configured cap on the reserve.
    function settlementDustStates(address uAsset) external view returns (uint128 reserve, uint128 maxReserve) {
        SettlementDustState storage state = polendStorage.settlementDustStates[uAsset];
        return (state.reserve, state.maxReserve);
    }

    // --- External view helpers ---

    /// @notice Total leveraged debt owed by a verse (totalLeveragedInterest / interestRate).
    /// @param verseId Verse identifier.
    /// @return Computed leveraged debt for the verse.
    function getTotalLeveragedDebt(uint256 verseId) external view returns (uint256) {
        return _totalLeveragedDebt(polendStorage.lendMarkets[verseId]);
    }

    /// @notice A user's pro-rata share of a verse's leveraged debt (real + credit interest aggregated).
    /// @param verseId Verse identifier.
    /// @param user Participant address (must not be zero).
    /// @return Debt attributable to the user's combined paid interest.
    function getUserLeveragedDebt(uint256 verseId, address user) external view returns (uint256) {
        if (user == address(0)) revert ZeroInput();

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.interestRate == 0) revert InvalidState();
        // Interest is summed across the split ledgers before the single rate conversion —
        // aggregate rationale: `leveragedGenesisWithCredit`'s @dev.
        uint256 totalInterest =
            polendStorage.leveragedInterestPaid[verseId][user] + polendStorage.creditInterestPaid[verseId][user];
        // Debt is derived by dividing by the rate — direction rationale: `_totalLeveragedDebt`
        // (authoritative).
        return Math.mulDiv(totalInterest, 1e18, market.interestRate);
    }

    /// @notice Alias for `globalDebtByUAsset` with an explicit zero-address guard.
    /// @param uAsset Universal-asset address (must not be zero).
    /// @return Total uAsset debt currently accounted under this uAsset.
    function getTotalDebtByUAsset(address uAsset) external view returns (uint256) {
        if (uAsset == address(0)) revert ZeroInput();
        return polendStorage.globalDebtByUAsset[uAsset];
    }

    /// @notice Consolidated leveraged-debt snapshot for a verse: totals, rate, and remaining capacity.
    /// @dev Reverts `InvalidState` when the market is unregistered. Cumulative and rate fields are
    ///      returned for every registered `MarketState` regardless of `maxReserve`; the four capacity
    ///      fields are zero outside active Genesis markets or when `maxReserve == 0` or
    ///      `totalNormalFunds >= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS`.
    /// @param verseId Verse identifier.
    /// @return info LeveragedDebtInfo struct with current totals, debt, rate, and headroom figures.
    function getLeveragedDebtInfo(uint256 verseId) external view returns (LeveragedDebtInfo memory info) {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        if (market.interestRate == 0) revert InvalidState();

        uint256 totalLeveragedInterest = market.totalLeveragedInterest;
        uint256 totalCreditInterest = market.totalCreditInterest;
        info.totalLeveragedInterest = totalLeveragedInterest;
        info.totalRealLeveragedInterest = totalLeveragedInterest - totalCreditInterest;
        info.totalCreditInterest = totalCreditInterest;
        info.totalLeveragedDebt = _totalLeveragedDebt(market);
        info.interestRate = market.interestRate;
        (info.debtCap, info.remainingAdditionalInterest, info.creditDebtCap, info.remainingAdditionalCreditInterest) =
            _debtCapacity(verseId, market);
    }

    /// @notice Total interest (real uAsset + GenesisCredit combined) paid into a verse's leveraged genesis.
    /// @param verseId Verse identifier.
    /// @return Aggregate interest backing the verse's leveraged debt.
    function getTotalLeveragedInterest(uint256 verseId) external view returns (uint256) {
        return polendStorage.lendMarkets[verseId].totalLeveragedInterest;
    }

    /// @notice Real-uAsset leveraged interest slice for a verse (aggregate minus GenesisCredit).
    /// @dev Returns `0` when the verse market is unregistered, matching `getTotalLeveragedInterest`
    ///      and `getTotalCreditInterest`.
    /// @param verseId Verse identifier.
    /// @return Real-uAsset interest paid into the verse's leveraged genesis.
    function getTotalRealLeveragedInterest(uint256 verseId) external view returns (uint256) {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        return market.totalLeveragedInterest - market.totalCreditInterest;
    }

    /// @notice GenesisCredit-funded slice of a verse's total leveraged interest.
    /// @param verseId Verse identifier.
    /// @return Total credit interest paid into the verse.
    function getTotalCreditInterest(uint256 verseId) external view returns (uint256) {
        return polendStorage.lendMarkets[verseId].totalCreditInterest;
    }

    /// @notice Convenience wrapper returning the full lend-market snapshot for a verse.
    /// @param verseId Verse identifier.
    /// @return market LendMarket struct copy for the verse.
    function getLendMarket(uint256 verseId) external view returns (LendMarket memory market) {
        return polendStorage.lendMarkets[verseId];
    }

    /// @notice Returns the verse uAsset bound to the market at registration.
    /// @param verseId Verse identifier.
    /// @return uAsset Address of the market's bound uAsset; address(0) when unregistered.
    function marketUAsset(uint256 verseId) external view returns (address) {
        return polendStorage.lendMarkets[verseId].uAsset;
    }

    // --- Internal ---

    /// @dev Shared accounting for direct and router-routed GenesisCredit entries.
    ///      Payer, credited user, and refund identity are all `user`; the outer entry has already
    ///      enforced the direct self-only or trusted-router caller check.
    function _enterCredit(uint256 verseId, uint256 creditAmount, address user)
        internal
        returns (uint256 borrowedAmount)
    {
        LendMarket storage market = polendStorage.lendMarkets[verseId];
        // Cache state once: all interleaved calls are external view and the cold-path
        // `market.creditToken` write is a masked write preserving the state bits in the same
        // slot, so `currentState` stays valid until the None->Genesis transition below.
        MarketState currentState = market.state;
        uint256 rate = market.interestRate;
        if (rate == 0) revert InvalidState();
        if (currentState != MarketState.None && currentState != MarketState.Genesis) revert InvalidState();
        address launcher_ = polendStorage.launcher;
        if (IMemeverseLauncher(launcher_).getStageByVerseId(verseId) != IMemeverseLauncher.Stage.Genesis) {
            revert InvalidState();
        }
        // Read the cached credit token first; only resolve via the internal uAsset -> credit binding
        // on first credit entry for this verse — identity-lock rationale: see the `creditToken`
        // field comment in IPOLend's `LendMarket`.
        address credit = market.creditToken;
        if (credit == address(0)) {
            // Cold path only (first credit entry for this verse): resolves the credit token from
            // the internal binding and runs the 18-decimals guard. Declared inside the block rather
            // than at the function top so the warm path — which skips this block — does not pay a
            // cold SLOAD of market.uAsset (slot 0) it would never use.
            address marketUAsset_ = market.uAsset;
            credit = polendStorage.creditTokens[marketUAsset_];
            if (credit == address(0)) revert NoCreditForUAsset();
            // 18-decimals invariant: see `CreditDecimalsMismatch`'s @dev in IPOLend. The binding is
            // owner-mutable, so guard at the use boundary too, before caching. Runs once per verse.
            uint8 uAssetDecimals = IERC20Metadata(marketUAsset_).decimals();
            uint8 creditDecimals = IERC20Metadata(credit).decimals();
            if (uAssetDecimals != 18 || creditDecimals != 18) {
                revert CreditDecimalsMismatch(uAssetDecimals, creditDecimals);
            }
            market.creditToken = credit;
        }

        (uint256 nextTotalInterest, uint256 effectiveDebtCap) =
            _checkLeverageCaps(market, verseId, creditAmount, rate, launcher_);
        // Enforce the credit sub-cap against the clamped effectiveDebtCap (never the saturating
        // rawDebtCap) after aggregate and total-debt checks pass, preserving revert precedence.
        // Uses the exact inverse bound: after the aggregate check above, nextTotalCreditInterest is
        // bounded and `floor(nextTotalCreditInterest * 1e18 / rate) <= creditDebtCap` holds iff
        // `nextTotalCreditInterest <= _maxTotalInterestForDebtCap(creditDebtCap, rate)`.
        uint256 nextTotalCreditInterest = market.totalCreditInterest + creditAmount;
        if (nextTotalCreditInterest > _maxTotalInterestForDebtCap(_creditDebtCap(effectiveDebtCap), rate)) {
            revert CreditDebtCapExceeded();
        }

        borrowedAmount = Math.mulDiv(creditAmount, 1e18, rate);
        polendStorage.creditInterestPaid[verseId][user] += creditAmount;
        market.totalCreditInterest = nextTotalCreditInterest;
        market.totalLeveragedInterest = nextTotalInterest;
        if (currentState == MarketState.None) market.state = MarketState.Genesis;
        // Direct entries constrain msg.sender == user; routed entries require the owner-configured
        // router and forward only that router's caller as user.
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        IERC20(credit).safeTransferFrom(user, address(this), creditAmount);
        // State updates precede the external pull; the event records the applied accounting entry.
        // forge-lint: disable-next-line(reentrancy-events)
        emit LeveragedGenesisWithCredit(verseId, user, user, creditAmount);
    }

    /// Authoritative direction rationale for every interest -> debt conversion in this contract:
    /// the market's `interestRate` is the interest's share of the borrowed notional (1e18-scaled,
    /// in (0, 1e18], fixed at registration), not a principal-times-rate rate. Debt derives by
    /// DIVIDING: debt = interest * 1e18 / interestRate >= interest, because the payer fronts only
    /// the interest slice of the notional the launcher borrows in full. The division is deliberate:
    /// switching it to multiplication would invert the leverage from 1/rate-x to rate-x.
    function _totalLeveragedDebt(LendMarket storage market) internal view returns (uint256) {
        if (market.interestRate == 0) revert InvalidState();
        return Math.mulDiv(market.totalLeveragedInterest, 1e18, market.interestRate);
    }

    function _debtCapacity(uint256 verseId, LendMarket storage market)
        internal
        view
        returns (
            uint256 debtCap,
            uint256 remainingAdditionalInterest,
            uint256 creditDebtCap,
            uint256 remainingAdditionalCreditInterest
        )
    {
        if (market.state != MarketState.None && market.state != MarketState.Genesis) {
            return (0, 0, 0, 0);
        }
        if (polendStorage.settlementDustStates[market.uAsset].maxReserve == 0) return (0, 0, 0, 0);
        address launcher_ = polendStorage.launcher;
        if (IMemeverseLauncher(launcher_).getStageByVerseId(verseId) != IMemeverseLauncher.Stage.Genesis) {
            return (0, 0, 0, 0);
        }

        debtCap = _debtCap(verseId, launcher_);
        uint256 actualNormalFunds = IMemeverseLauncher(launcher_).totalNormalFunds(verseId);
        if (actualNormalFunds >= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS) return (0, 0, 0, 0);
        uint256 aggregateDebtCap = MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - actualNormalFunds;
        if (debtCap > aggregateDebtCap) debtCap = aggregateDebtCap;

        uint256 rate = market.interestRate;
        uint256 maxTotalInterest = _maxTotalInterestForDebtCap(debtCap, rate);
        uint256 totalInterest = market.totalLeveragedInterest;
        if (maxTotalInterest > totalInterest) remainingAdditionalInterest = maxTotalInterest - totalInterest;

        creditDebtCap = _creditDebtCap(debtCap);
        uint256 maxTotalCreditInterest = _maxTotalInterestForDebtCap(creditDebtCap, rate);
        uint256 totalCredit = market.totalCreditInterest;
        uint256 remainingCreditSubCap = maxTotalCreditInterest > totalCredit ? maxTotalCreditInterest - totalCredit : 0;
        remainingAdditionalCreditInterest = Math.min(remainingAdditionalInterest, remainingCreditSubCap);
    }

    function _creditDebtCap(uint256 effectiveDebtCap) internal view returns (uint256) {
        return Math.mulDiv(effectiveDebtCap, polendStorage.creditDebtCapRatio, BPS_BASE);
    }

    /// Shared cap pre-check for both leveraged-genesis entries: derives the post-payment total
    /// interest and its implied debt, then reverts when the aggregate genesis-funds ceiling or
    /// the per-verse debt cap would be exceeded. Check order is load-bearing: the aggregate
    /// ceiling is enforced before the per-verse cap, and both entries call this after their own
    /// stage/credit-token resolution, keeping revert precedence identical across the two paths.
    function _checkLeverageCaps(
        LendMarket storage market,
        uint256 verseId,
        uint256 amount,
        uint256 rate,
        address launcher_
    ) internal view returns (uint256 nextTotalInterest, uint256 effectiveDebtCap) {
        uint256 actualNormalFunds = IMemeverseLauncher(launcher_).totalNormalFunds(verseId);
        if (actualNormalFunds > MAX_SUPPORTED_TOTAL_GENESIS_FUNDS) revert InvalidConfig();

        nextTotalInterest = market.totalLeveragedInterest + amount;
        // Debt is derived by dividing by the rate — direction rationale: `_totalLeveragedDebt`
        // (authoritative).
        uint256 previewTotalDebt = Math.mulDiv(nextTotalInterest, 1e18, rate);
        // Aggregate genesis funds include all leveraged debt already accumulated for the verse.
        uint256 aggregateDebtCap = MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - actualNormalFunds;
        if (previewTotalDebt > aggregateDebtCap) revert InvalidConfig();
        uint256 rawDebtCap = _debtCap(verseId, launcher_);
        if (previewTotalDebt > rawDebtCap) revert DebtCapExceeded();
        effectiveDebtCap = Math.min(rawDebtCap, aggregateDebtCap);
    }

    function _validateLeverageConfig(uint256 interestRate, uint256 debtFactor) internal pure {
        if (debtFactor == 0) revert ZeroInput();
        if (debtFactor > MAX_LEVERAGED_DEBT_FACTOR) revert InvalidConfig();

        uint256 minDebtFactor = Math.mulDiv(MIN_LEVERAGED_DEBT_PRODUCT, 1, interestRate, Math.Rounding.Ceil);
        if (debtFactor < minDebtFactor) revert InvalidConfig();
    }

    /// Derive the max total interest whose implied debt (floor(interest * 1e18 / rate)) still fits
    /// under `cap`. The largest M with floor(M * 1e18 / rate) <= cap is ((cap + 1) * rate - 1) / 1e18,
    /// because ceil(X / 1e18) - 1 == (X - 1) / 1e18 for X >= 1. X cannot overflow: callers bound
    /// `cap <= uint128.max` and `1 <= rate <= 1e18`, so `1 <= X <= 2^128 * 1e18 < 2^256`.
    /// A future widening of MAX_SUPPORTED_TOTAL_GENESIS_FUNDS must re-derive this formula.
    function _maxTotalInterestForDebtCap(uint256 cap, uint256 rate) internal pure returns (uint256) {
        return ((cap + 1) * rate - 1) / 1e18;
    }

    function _debtCap(uint256 verseId, address launcher_) internal view returns (uint256) {
        uint256 capBase = IMemeverseLauncher(launcher_).getDebtCapBaseByVerseId(verseId);
        return _mulDiv1e18Saturating(polendStorage.leveragedDebtFactor, capBase);
    }

    function _mulDiv1e18Saturating(uint256 a, uint256 b) internal pure returns (uint256 result) {
        unchecked {
            // 512-bit product a * b = prod1 * 2^256 + prod0 (Math.mul512 returns high, low).
            (uint256 prod1, uint256 prod0) = Math.mul512(a, b);

            // Saturate when floor(a * b / 1e18) would be >= type(uint256).max.
            // (2^256 - 1) * 1e18 = (1e18 - 1) * 2^256 + (2^256 - 1e18)
            if (prod1 > 1e18 - 1) return type(uint256).max;
            if (prod1 == 1e18 - 1 && prod0 >= type(uint256).max - (1e18 - 1)) return type(uint256).max;

            return Math.mulDiv(a, b, 1e18);
        }
    }

    /// @dev Attempts the deferred credit-leg payout; returns false (instead of reverting) when the
    ///      token refuses the move, so `claimRefund` can emit `CreditRefundPending` and leave the
    ///      credit escrowed for a retry. A `false` ERC-20 return defers exactly like a revert.
    function _tryCreditTransfer(address credit, address to, uint256 amount) internal returns (bool) {
        try IERC20(credit).transfer(to, amount) returns (bool transferred) {
            return transferred;
        } catch {
            return false;
        }
    }

    function _consumeClaimFlag(uint256 verseId, address account, uint8 mask) internal {
        uint8 flags = polendStorage.claimFlags[verseId][account];
        if (flags & mask != 0) revert InvalidClaim();
        polendStorage.claimFlags[verseId][account] = flags | mask;
    }

    /// @notice Burns settled POL through the launcher and measures the recovered uAsset/memecoin
    ///         by balance delta via the shared `POLRedeemLib.redeemAndMeasure`. The zero-amount
    ///         short-circuit stays at this call site on purpose: a zero free-POL burn is a valid
    ///         no-op here, while the splitter's settle must fail loudly on zero collateral. The
    ///         caller (settlement flow) guarantees this contract holds the POL being burned.
    function _burnSettledPol(uint256 verseId, uint256 polAmount)
        internal
        returns (uint256 uAssetAmount, uint256 memecoinAmount)
    {
        if (polAmount == 0) return (0, 0);

        LendMarket storage market = polendStorage.lendMarkets[verseId];
        (address pol, address memecoin) = IPOLSplitter(polendStorage.splitter).getPOLAndMemecoin(verseId);

        (uAssetAmount, memecoinAmount) =
            POLRedeemLib.redeemAndMeasure(polendStorage.launcher, pol, market.uAsset, memecoin, verseId, polAmount);
    }

    /// @notice Pause leveraged-genesis entry (onlyOwner). Blocks `leveragedGenesis` and
    ///         `leveragedGenesisWithCredit` via `whenNotPaused`.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause leveraged-genesis entry (onlyOwner). Re-enables `leveragedGenesis` and
    ///         `leveragedGenesisWithCredit`.
    function unpause() external onlyOwner {
        _unpause();
    }

    function _authorizeUpgrade(address) internal view override onlyOwner {}
}
