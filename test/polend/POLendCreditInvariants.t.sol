// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

// File placement: the system under test is POLendUpgradeable's credit path (GenesisCredit itself is
// exercised only through a burnable mock ERC20 stand-in), so this suite lives under test/polend/.
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {BurnableMockERC20} from "../mocks/polend/POLendMocks.sol";

/// @notice Pausable credit token mock mirroring GenesisCredit's total pause block on transfer,
///         transferFrom, and burn so the stateful handler can fuzz pause/unpause transitions.
contract PausableCreditMock is MockERC20 {
    bool public paused;
    uint256 public burnedAmount;
    mapping(address minter => uint256 cap) public mintCap;
    mapping(address minter => uint256 amount) public minted;

    constructor() MockERC20("CREDIT", "CREDIT", 18) {}

    function setPaused(bool paused_) external {
        paused = paused_;
    }

    function mint(address to, uint256 value) public override {
        minted[msg.sender] += value;
        super.mint(to, value);
    }

    function remainingMintCap(address minter) external view returns (uint256) {
        uint256 cap = mintCap[minter];
        uint256 used = minted[minter];
        return cap > used ? cap - used : 0;
    }

    function burn(uint256 amount) external {
        require(!paused, "PausableCreditMock: paused");
        burnedAmount += amount;
        _burn(msg.sender, amount);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!paused, "PausableCreditMock: paused");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!paused, "PausableCreditMock: paused");
        return super.transferFrom(from, to, amount);
    }
}

/// @notice Minimal launcher mock for the credit-accounting invariant. Only the launcher surface
///         POLendUpgradeable reads during the credit lifecycle is implemented (genesis funds, uAsset lookup,
///         debt-cap base, stage). The stage is pinned to Genesis: POLendUpgradeable's own market state machine
///         (None -> Genesis -> Locked/Refund) gates re-entry, so the launcher stage never needs to
///         advance for these accounting invariants.
contract InvariantLauncher {
    mapping(uint256 => address) internal _uAssets;
    mapping(uint256 => uint256) internal _normalFunds;
    mapping(address => uint256) internal _minTotalFunds;

    function setVerseUAsset(uint256 verseId, address uAsset) external {
        _uAssets[verseId] = uAsset;
    }

    function setGenesisFunds(uint256 verseId, uint256 amount) external {
        _normalFunds[verseId] = amount;
    }

    function setMinTotalFund(address uAsset, uint256 min) external {
        _minTotalFunds[uAsset] = min;
    }

    function totalNormalFunds(uint256 verseId) external view returns (uint256) {
        return _normalFunds[verseId];
    }

    function getUAssetByVerseId(uint256 verseId) external view returns (address) {
        return _uAssets[verseId];
    }

    function getStageByVerseId(uint256) external pure returns (IMemeverseLauncher.Stage) {
        return IMemeverseLauncher.Stage.Genesis;
    }

    function getDebtCapBaseByVerseId(uint256 verseId) external view returns (uint256) {
        address u = _uAssets[verseId];
        uint256 funds = _normalFunds[verseId];
        uint256 min = _minTotalFunds[u];
        return funds > min ? funds : min;
    }

    // --- Settlement surface (Tier 2) ---
    // POLendUpgradeable calls settleLeveragedAuxiliaryLiquidity during executeGlobalSettlement. The handler
    // pre-loads the uAsset amount to mint to POLendUpgradeable (debt + a fuzzed residual) so recovered uAsset
    // always covers debt — no dust-reserve shortfall — and leaves the chosen residual for
    // claimResidual. polAmount=ptAmount=0 skips the POL/splitter paths this mock does not model.
    BurnableMockERC20 internal _uAsset;
    address internal _polend;
    uint256 public pendingSettlementLpUAsset;

    function setDependencies(address uAsset_, address polend_) external {
        _uAsset = BurnableMockERC20(uAsset_);
        _polend = polend_;
    }

    function setSettlementLpUAsset(uint256 amount) external {
        pendingSettlementLpUAsset = amount;
    }

    function settleLeveragedAuxiliaryLiquidity(
        uint256 /*verseId */
    )
        external
        returns (uint256 polAmount, uint256 ptAmount, uint256 uAssetAmount)
    {
        polAmount = 0;
        ptAmount = 0;
        uAssetAmount = pendingSettlementLpUAsset;
        if (uAssetAmount != 0) _uAsset.mint(_polend, uAssetAmount);
    }
}

/// @notice Stateful invariant handler exercising mixed-pool credit accounting across two verses
///         that share one uAsset (and therefore one GenesisCredit token). The fuzzer drives a random
///         sequence of credit/real interest participation, finalize, and refund calls; the
///         `invariant_*` functions in `GenesisCreditInvariants` assert INV-21 after every call.
/// @dev One actor per verse keeps per-user credit interest equal to the verse's market total, so the
///      escrow-vs-outstanding accounting stays tight at every transition. All reverting paths (debt
///      cap, double claim, empty ledgers) are swallowed by try/catch so a skipped call never breaks
///      the run; the invariant is re-asserted after every handler call regardless.
contract CreditAccountingHandler is Test {
    uint256 internal constant VERSE_A = 1;
    uint256 internal constant VERSE_B = 2;
    address internal constant ACTOR_A = address(0xA1);
    address internal constant ACTOR_B = address(0xB1);
    address internal constant REC_A = address(0xA2);
    address internal constant REC_B = address(0xB2);
    address internal constant PROBE_ACTOR = address(0xA9);
    uint256 internal constant RATE = 1e17;
    uint256 internal constant INITIAL_FACTOR = 20e18;
    uint256 internal constant MIN_FACTOR = 10e18; // ceil(1e36 / RATE)
    uint256 internal constant MAX_FACTOR = 40e18;

    BurnableMockERC20 internal uAsset;
    PausableCreditMock internal credit;
    // Both verses share one YT instance, mirroring the shared uAsset/credit pool; the YT conservation
    // invariant must therefore hold globally across verses, not per-verse.
    BurnableMockERC20 internal yt;
    InvariantLauncher internal launcher;
    POLendUpgradeable internal polend;

    // Ghost counter incremented on each successful claimLeveragedYT. The canary test
    // (test_ClaimLifecycleReachable) uses it to prove the Locked->claim lifecycle is reachable
    // through the handler, so a future guard regression cannot silently make the fuzz invariants
    // vacuous (asserting 0==0) the way the original None-state deadlock did.
    uint256 public successfulYTClaims;

    // Tier-2 ghosts: residual-claim counters for the Settled-state claim invariant.
    uint256 public successfulResidualClaims;
    uint256 public totalResidualClaimedUAsset;

    // Independent ghost accumulators for accepted real/credit interest per verse (oracle for
    // getTotalLeveragedInterest / getTotalRealLeveragedInterest / getTotalCreditInterest).
    uint256 public ghostRealA;
    uint256 public ghostRealB;
    uint256 public ghostCreditA;
    uint256 public ghostCreditB;

    // Dynamic configuration ghosts (mirror the live owner-mutable knobs driven by handler actions).
    uint256 public ghostRatio = 5000;
    uint256 public ghostFactor = INITIAL_FACTOR;
    uint256 public ghostMinTotalFund = 1_000 ether;
    uint256 public ghostNormalA;
    uint256 public ghostNormalB;

    // Strict credit-flow conservation ghosts.
    uint256 public ghostCreditDeposited;
    uint256 public ghostCreditRefunded;
    uint256 public ghostCreditBurned;

    // Exact-boundary probe telemetry and per-verse cap-cleanliness flags (config mutations are
    // non-retroactive, so debt<=cap is enforced only after a deposit under unchanged config).
    uint256 public successfulProbes;
    uint256 public probeViolations;
    uint256 public pauseViolations;
    mapping(uint256 => bool) public capDirty;

    constructor() {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        credit = new PausableCreditMock();
        yt = new BurnableMockERC20("YT", "YT");
        launcher = new InvariantLauncher();

        // interestRate 0.1e18 => debt = interest * 10; leveragedDebtFactor 20e18 leaves room to
        // lower to 10e18 and raise to 40e18 mid-flight while remaining valid.
        polend = _deployPOLend(RATE, INITIAL_FACTOR, address(this), address(launcher));
        polend.setCredit(address(uAsset), address(credit));
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(1e9));
        launcher.setDependencies(address(uAsset), address(polend));

        // Two verses share the SAME uAsset => one shared GenesisCredit token (mixed pool).
        launcher.setVerseUAsset(VERSE_A, address(uAsset));
        launcher.setVerseUAsset(VERSE_B, address(uAsset));
        launcher.setMinTotalFund(address(uAsset), 1_000 ether);
        launcher.setGenesisFunds(VERSE_A, 0);
        launcher.setGenesisFunds(VERSE_B, 0);

        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_A);
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_B);
    }

    function _deployPOLend(uint256 interestRate, uint256 leveragedDebtFactor, address treasury, address launcher_)
        internal
        returns (POLendUpgradeable)
    {
        POLendUpgradeable impl = new POLendUpgradeable();
        // Splitter is never exercised by the credit lifecycle (no settlement); a non-zero placeholder
        // satisfies initialize's address(0) validation.
        bytes memory data = abi.encodeCall(
            POLendUpgradeable.initialize,
            (address(this), interestRate, leveragedDebtFactor, treasury, launcher_, address(this), 5000)
        );
        return POLendUpgradeable(address(new ERC1967Proxy(address(impl), data)));
    }

    // --- Fuzzer entry points (called in random order) ---

    /// @dev Add GenesisCredit interest to a fuzzed verse. Allow None OR Genesis: the production
    ///      guard (POLendUpgradeable.sol:207) accepts both and transitions None->Genesis on first call, so a
    ///      Genesis-only filter here would freeze both verses at None and make the whole lifecycle
    ///      (finalize/recordYT/claimYT) unreachable — the invariant would run vacuously.
    ///      Skips once the verse left Genesis (Locked/Refund/Settled); swallows debt-cap reverts.
    function addCreditInterest(uint256 verseSeed, uint256 amountSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        IPOLend.MarketState state_ = polend.getLendMarket(verseId).state;
        if (state_ != IPOLend.MarketState.None && state_ != IPOLend.MarketState.Genesis) return;
        address actor = (verseId == VERSE_A) ? ACTOR_A : ACTOR_B;
        uint256 amount = bound(amountSeed, 1, 50 ether);
        credit.mint(actor, amount);
        vm.prank(actor);
        credit.approve(address(polend), amount);
        uint256 escrowBefore = credit.balanceOf(address(polend));
        bool wasPaused = credit.paused();
        vm.prank(actor);
        try polend.leveragedGenesisWithCredit(verseId, amount, actor) {
            if (wasPaused) pauseViolations++;
            if (verseId == VERSE_A) ghostCreditA += amount;
            else ghostCreditB += amount;
            ghostCreditDeposited += amount;
            capDirty[verseId] = false;
        } catch {
            if (credit.balanceOf(address(polend)) != escrowBefore) pauseViolations++;
        }
    }

    /// @dev Add real-uAsset leveraged interest to a fuzzed verse. Same None||Genesis guard as
    ///      addCreditInterest (POLendUpgradeable.sol:170 accepts both, transitions None->Genesis); skips once
    ///      the verse left Genesis. try/catch absorbs debt-cap reverts so the run continues.
    function addRealInterest(uint256 verseSeed, uint256 amountSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        IPOLend.MarketState state_ = polend.getLendMarket(verseId).state;
        if (state_ != IPOLend.MarketState.None && state_ != IPOLend.MarketState.Genesis) return;
        address actor = (verseId == VERSE_A) ? ACTOR_A : ACTOR_B;
        uint256 amount = bound(amountSeed, 1, 50 ether);
        uAsset.mint(actor, amount);
        vm.prank(actor);
        uAsset.approve(address(polend), amount);
        vm.prank(actor);
        try polend.leveragedGenesis(verseId, amount, actor) {
            if (verseId == VERSE_A) ghostRealA += amount;
            else ghostRealB += amount;
        } catch {}
    }

    /// @dev Finalize a fuzzed verse (Genesis -> Locked), burning its totalCreditInterest. Skips if
    ///      not in Genesis or if no debt has accrued (finalize reverts on zero debt).
    function finalizeVerse(uint256 verseSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Genesis) return;
        if (polend.getTotalLeveragedDebt(verseId) == 0) return;
        uint256 supplyBefore = credit.totalSupply();
        bool wasPaused = credit.paused();
        bool ok;
        vm.prank(address(launcher));
        try polend.finalizeLeveragedGenesis(verseId) {
            ok = true;
        } catch {}
        if (ok) {
            uint256 burned = supplyBefore - credit.totalSupply();
            if (wasPaused && burned != 0) pauseViolations++;
            ghostCreditBurned += burned;
        } else if (credit.totalSupply() != supplyBefore) {
            pauseViolations++;
        }
    }

    /// @dev Transition a fuzzed verse to Refund (if still Genesis) and refund the actor's credit.
    ///      markRefundable is guarded to Genesis so it cannot revert; claimRefund is try/caught to
    ///      absorb double-claim or empty-ledger reverts.
    function refundVerse(uint256 verseSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        address actor = (verseId == VERSE_A) ? ACTOR_A : ACTOR_B;
        address recipient = (verseId == VERSE_A) ? REC_A : REC_B;
        IPOLend.MarketState state = polend.getLendMarket(verseId).state;
        if (state == IPOLend.MarketState.Genesis) {
            vm.prank(address(launcher));
            try polend.markRefundable(verseId) {
                state = IPOLend.MarketState.Refund;
            } catch {}
        }
        if (state == IPOLend.MarketState.Refund) {
            // Credit leg always returns to the caller (`actor`); `recipient` only receives the
            // real-uAsset leg, so credit deltas are tracked on the actor.
            uint256 actorCreditBefore = credit.balanceOf(actor);
            bool wasPaused = credit.paused();
            vm.prank(actor);
            try polend.claimRefund(verseId, recipient) {
                uint256 delta = credit.balanceOf(actor) - actorCreditBefore;
                if (wasPaused && delta != 0) pauseViolations++;
                ghostCreditRefunded += delta;
            } catch {
                if (credit.balanceOf(actor) != actorCreditBefore) pauseViolations++;
            }
        }
    }

    // --- Dynamic config + pause + exact boundary probe actions ---

    function pauseCredit() external {
        if (!credit.paused()) credit.setPaused(true);
    }

    function unpauseCredit() external {
        if (credit.paused()) credit.setPaused(false);
    }

    function setCreditDebtCapRatioSeed(uint256 seed) external {
        uint256 newRatio = bound(seed, 0, 10000);
        if (newRatio == ghostRatio) return;
        polend.setCreditDebtCapRatio(newRatio);
        ghostRatio = newRatio;
        capDirty[VERSE_A] = true;
        capDirty[VERSE_B] = true;
    }

    function setLeveragedDebtFactorSeed(uint256 seed) external {
        uint256 newFactor = bound(seed, MIN_FACTOR, MAX_FACTOR);
        if (newFactor == ghostFactor) return;
        polend.setLeveragedDebtFactor(newFactor);
        ghostFactor = newFactor;
        capDirty[VERSE_A] = true;
        capDirty[VERSE_B] = true;
    }

    function setMinTotalFundSeed(uint256 seed) external {
        uint256 newMin = bound(seed, 1, 10_000 ether);
        if (newMin == ghostMinTotalFund) return;
        launcher.setMinTotalFund(address(uAsset), newMin);
        ghostMinTotalFund = newMin;
        capDirty[VERSE_A] = true;
        capDirty[VERSE_B] = true;
    }

    function setNormalFundsSeed(uint256 verseSeed, uint256 amountSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        uint256 amount;
        if (amountSeed % 16 == 0) {
            amount = bound(amountSeed, 0, uint256(type(uint128).max) + 1_000);
        } else {
            amount = bound(amountSeed, 0, 5_000 ether);
        }
        launcher.setGenesisFunds(verseId, amount);
        if (verseId == VERSE_A) ghostNormalA = amount;
        else ghostNormalB = amount;
        capDirty[verseId] = true;
    }

    /// @dev Probes the documented wei-exact boundary: accepts exactly `remainingAdditionalCreditInterest`,
    ///      asserts the headroom collapses to zero, then asserts `+1` wei reverts with the exact
    ///      precedence-selected error computed by an independent oracle.
    function probeCreditBoundary(uint256 verseSeed) external {
        if (credit.paused()) return;
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        IPOLend.MarketState state = polend.getLendMarket(verseId).state;
        if (state != IPOLend.MarketState.None && state != IPOLend.MarketState.Genesis) return;

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(verseId);
        uint256 rem = info.remainingAdditionalCreditInterest;
        uint256 mintAmount = rem + 1;
        credit.mint(PROBE_ACTOR, mintAmount);
        vm.prank(PROBE_ACTOR);
        credit.approve(address(polend), mintAmount);

        if (rem > 0) {
            vm.prank(PROBE_ACTOR);
            try polend.leveragedGenesisWithCredit(verseId, rem, PROBE_ACTOR) {
                if (verseId == VERSE_A) ghostCreditA += rem;
                else ghostCreditB += rem;
                ghostCreditDeposited += rem;
                capDirty[verseId] = false;
                IPOLend.LeveragedDebtInfo memory afterFill = polend.getLeveragedDebtInfo(verseId);
                if (afterFill.remainingAdditionalCreditInterest != 0) probeViolations++;
                if (Math.mulDiv(afterFill.totalCreditInterest, 1e18, RATE) > afterFill.creditDebtCap) {
                    probeViolations++;
                }
                info = afterFill;
                successfulProbes++;
            } catch {
                probeViolations++;
                return;
            }
        }

        bytes4 expected =
            _expectedCreditEntryRevertSelector(verseId, info.totalLeveragedInterest + 1, info.totalCreditInterest + 1);
        if (expected == bytes4(0)) {
            probeViolations++;
            return;
        }

        vm.prank(PROBE_ACTOR);
        (bool ok, bytes memory ret) =
            address(polend).call(abi.encodeCall(IPOLend.leveragedGenesisWithCredit, (verseId, 1, PROBE_ACTOR)));
        if (ok || ret.length < 4 || bytes4(ret) != expected) probeViolations++;
    }

    function _expectedCreditEntryRevertSelector(uint256 verseId, uint256 nextTotal, uint256 nextCredit)
        internal
        view
        returns (bytes4)
    {
        uint256 normal = verseId == VERSE_A ? ghostNormalA : ghostNormalB;
        if (normal > uint256(type(uint128).max)) return IPOLend.InvalidConfig.selector;
        uint256 aggregateDebtCap = uint256(type(uint128).max) - normal;
        uint256 previewTotalDebt = Math.mulDiv(nextTotal, 1e18, RATE);
        if (previewTotalDebt > aggregateDebtCap) return IPOLend.InvalidConfig.selector;
        uint256 capBase = normal > ghostMinTotalFund ? normal : ghostMinTotalFund;
        uint256 rawDebtCap = _expectedRawDebtCap(ghostFactor, capBase);
        if (previewTotalDebt > rawDebtCap) return IPOLend.DebtCapExceeded.selector;
        uint256 effectiveDebtCap = rawDebtCap < aggregateDebtCap ? rawDebtCap : aggregateDebtCap;
        uint256 creditDebtCap = Math.mulDiv(effectiveDebtCap, ghostRatio, 10000);
        if (nextCredit > _expectedMaxTotalInterest(creditDebtCap, RATE)) {
            return IPOLend.CreditDebtCapExceeded.selector;
        }
        return bytes4(0);
    }

    /// @dev Independent oracle for `getLeveragedDebtInfo(verseId)` derived only from handler ghosts
    ///      and the launcher's live state fields (not from POLend's capacity math).
    function expectedDebtInfo(uint256 verseId) external view returns (IPOLend.LeveragedDebtInfo memory info) {
        uint256 realInterest = verseId == VERSE_A ? ghostRealA : ghostRealB;
        uint256 creditInterest = verseId == VERSE_A ? ghostCreditA : ghostCreditB;
        uint256 total = realInterest + creditInterest;
        info.totalLeveragedInterest = total;
        info.totalRealLeveragedInterest = realInterest;
        info.totalCreditInterest = creditInterest;
        info.totalLeveragedDebt = Math.mulDiv(total, 1e18, RATE);
        info.interestRate = RATE;

        IPOLend.MarketState state = polend.getLendMarket(verseId).state;
        if (state != IPOLend.MarketState.None && state != IPOLend.MarketState.Genesis) return info;

        uint256 normal = verseId == VERSE_A ? ghostNormalA : ghostNormalB;
        if (normal >= uint256(type(uint128).max)) return info;

        uint256 aggregateDebtCap = uint256(type(uint128).max) - normal;
        uint256 capBase = normal > ghostMinTotalFund ? normal : ghostMinTotalFund;
        uint256 rawDebtCap = _expectedRawDebtCap(ghostFactor, capBase);
        uint256 debtCap = rawDebtCap < aggregateDebtCap ? rawDebtCap : aggregateDebtCap;
        uint256 creditDebtCap = Math.mulDiv(debtCap, ghostRatio, 10000);
        uint256 maxTotalInterest = _expectedMaxTotalInterest(debtCap, RATE);
        uint256 remainingTotal = maxTotalInterest > total ? maxTotalInterest - total : 0;
        uint256 maxCreditInterest = _expectedMaxTotalInterest(creditDebtCap, RATE);
        uint256 remainingCreditSub = maxCreditInterest > creditInterest ? maxCreditInterest - creditInterest : 0;

        info.debtCap = debtCap;
        info.remainingAdditionalInterest = remainingTotal;
        info.creditDebtCap = creditDebtCap;
        info.remainingAdditionalCreditInterest =
            remainingTotal < remainingCreditSub ? remainingTotal : remainingCreditSub;
    }

    function _expectedMaxTotalInterest(uint256 cap, uint256 rate) internal pure returns (uint256) {
        return ((cap + 1) * rate - 1) / 1e18;
    }

    function _expectedRawDebtCap(uint256 a, uint256 b) internal pure returns (uint256) {
        (uint256 prod1, uint256 prod0) = Math.mul512(a, b);
        (uint256 max1, uint256 max0) = Math.mul512(type(uint256).max, 1e18);
        if (prod1 > max1 || (prod1 == max1 && prod0 >= max0)) return type(uint256).max;
        return Math.mulDiv(a, b, 1e18);
    }

    /// @dev Record the leveraged YT token on a fuzzed verse (Locked only, onlyLauncher). Skips
    ///      unless the verse is Locked and YT is unrecorded, so each verse records at most once and
    ///      never trips recordLeveragedYT's InvalidState guard. YT is minted to POLendUpgradeable upfront so
    ///      claimLeveragedYT's safeTransfer has inventory to draw from.
    function recordYT(uint256 verseSeed, uint256 ytSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Locked) return;
        if (polend.getLendMarket(verseId).yt != address(0)) return;
        uint256 total = bound(ytSeed, 1, 200 ether);
        yt.mint(address(polend), total);
        vm.prank(address(launcher));
        try polend.recordLeveragedYT(verseId, address(yt), total) {} catch {}
    }

    /// @dev Claim leveraged YT on a fuzzed verse to the actor's recipient (Locked/Settled). Skips
    ///      if YT has not been recorded. try/catch absorbs double-claim (already-consumed flag),
    ///      no-interest (interestPaid == 0), and empty-ledger reverts so the run continues.
    function claimYT(uint256 verseSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        address actor = (verseId == VERSE_A) ? ACTOR_A : ACTOR_B;
        address recipient = (verseId == VERSE_A) ? REC_A : REC_B;
        if (polend.getLendMarket(verseId).yt == address(0)) return;
        vm.prank(actor);
        try polend.claimLeveragedYT(verseId, recipient) {
            successfulYTClaims++;
        } catch {}
    }

    /// @dev Settle a fuzzed verse (Locked -> Settled). The launcher mock mints debt + a fuzzed
    ///      residual of uAsset to POLendUpgradeable during the call, so recovered uAsset always covers debt
    ///      (no dust-reserve shortfall) and leaves the chosen residual for claimResidual.
    ///      polAmount=ptAmount=0 skips the POL/splitter paths this mock does not model. try/catch
    ///      swallows any revert so the run continues.
    function settleVerse(uint256 verseSeed, uint256 residualSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Locked) return;
        uint256 debt = polend.getTotalLeveragedDebt(verseId);
        if (debt == 0) return;
        uint256 residual = bound(residualSeed, 0, 100 ether);
        launcher.setSettlementLpUAsset(debt + residual);
        vm.prank(address(launcher));
        try polend.executeGlobalSettlement(verseId) {} catch {}
    }

    /// @dev Claim the settlement residual on a fuzzed verse (Settled only) to the actor's recipient.
    ///      try/catch absorbs double-claim, non-participant (interestPaid == 0), and empty-residual
    ///      reverts. On success the returned uAsset amount is accumulated for the residual-bounded
    ///      invariant.
    function claimResidual(uint256 verseSeed) external {
        uint256 verseId = (verseSeed % 2 == 0) ? VERSE_A : VERSE_B;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Settled) return;
        address actor = (verseId == VERSE_A) ? ACTOR_A : ACTOR_B;
        address recipient = (verseId == VERSE_A) ? REC_A : REC_B;
        vm.prank(actor);
        try polend.claimResidual(verseId, recipient) returns (uint256 uAssetAmount, uint256) {
            successfulResidualClaims++;
            totalResidualClaimedUAsset += uAssetAmount;
        } catch {}
    }

    // --- Invariant view helpers ---

    /// @dev Σ totalCreditInterest over verses still in Genesis (un-finalized, un-refunded). These
    ///      are the verses whose escrowed credit has not yet been burned or returned, i.e. the
    ///      outstanding credit debt the escrow must cover.
    function outstandingCreditInterest() public view returns (uint256) {
        uint256 sum;
        if (polend.getLendMarket(VERSE_A).state == IPOLend.MarketState.Genesis) {
            sum += polend.getTotalCreditInterest(VERSE_A);
        }
        if (polend.getLendMarket(VERSE_B).state == IPOLend.MarketState.Genesis) {
            sum += polend.getTotalCreditInterest(VERSE_B);
        }
        return sum;
    }

    function creditEscrowBalance() public view returns (uint256) {
        return credit.balanceOf(address(polend));
    }

    /// @dev Global YT conservation for the shared YT instance: POLendUpgradeable's escrow plus the two
    ///      recipients' claimed balances must equal Σ totalLeveragedYT over recorded verses. Both
    ///      verses share one YT token, so the equation is global — per-verse balances would
    ///      cross-contaminate. Returns (held, expected) for the invariant to assert strictly.
    function ytConservation() public view returns (uint256 held, uint256 expected) {
        held = yt.balanceOf(address(polend)) + yt.balanceOf(REC_A) + yt.balanceOf(REC_B);
        if (polend.getLendMarket(VERSE_A).yt != address(0)) {
            expected += polend.getLendMarket(VERSE_A).totalLeveragedYT;
        }
        if (polend.getLendMarket(VERSE_B).yt != address(0)) {
            expected += polend.getLendMarket(VERSE_B).totalLeveragedYT;
        }
    }

    /// @dev globalDebtByUAsset must equal Σ debt of verses currently in Locked. finalize adds the
    ///      verse's debt on Genesis->Locked; executeGlobalSettlement subtracts it on Locked->Settled.
    ///      No handler path mutates globalDebtByUAsset outside those two, so the equality is strict.
    function globalDebtByUAsset() public view returns (uint256) {
        return polend.getTotalDebtByUAsset(address(uAsset));
    }

    function sumLockedDebt() public view returns (uint256 sum) {
        if (polend.getLendMarket(VERSE_A).state == IPOLend.MarketState.Locked) {
            sum += polend.getTotalLeveragedDebt(VERSE_A);
        }
        if (polend.getLendMarket(VERSE_B).state == IPOLend.MarketState.Locked) {
            sum += polend.getTotalLeveragedDebt(VERSE_B);
        }
    }

    /// @dev Σ residualUAsset over Settled verses. residualStates is set at settlement and not
    ///      decremented by claim, so this is the constant upper bound for claimed residual.
    function sumSettledResidualUAsset() public view returns (uint256 sum) {
        if (polend.getLendMarket(VERSE_A).state == IPOLend.MarketState.Settled) {
            (uint256 r,) = polend.residualStates(VERSE_A);
            sum += r;
        }
        if (polend.getLendMarket(VERSE_B).state == IPOLend.MarketState.Settled) {
            (uint256 r,) = polend.residualStates(VERSE_B);
            sum += r;
        }
    }

    function totalLeveragedA() external view returns (uint256) {
        return polend.getTotalLeveragedInterest(VERSE_A);
    }

    function totalCreditA() external view returns (uint256) {
        return polend.getTotalCreditInterest(VERSE_A);
    }

    function totalLeveragedB() external view returns (uint256) {
        return polend.getTotalLeveragedInterest(VERSE_B);
    }

    function totalCreditB() external view returns (uint256) {
        return polend.getTotalCreditInterest(VERSE_B);
    }

    function totalRealA() external view returns (uint256) {
        return polend.getTotalRealLeveragedInterest(VERSE_A);
    }

    function totalRealB() external view returns (uint256) {
        return polend.getTotalRealLeveragedInterest(VERSE_B);
    }

    function actualDebtInfo(uint256 verseId) external view returns (IPOLend.LeveragedDebtInfo memory) {
        return polend.getLeveragedDebtInfo(verseId);
    }

    function creditDebtSnapshot(bool isVerseA)
        external
        view
        returns (IPOLend.MarketState state, uint256 creditDebt, uint256 creditDebtCap)
    {
        uint256 verseId = isVerseA ? VERSE_A : VERSE_B;
        IPOLend.LendMarket memory market = polend.getLendMarket(verseId);
        state = market.state;
        // Independent oracle: derive credit debt from ghost credit interest and creditDebtCap from
        // the dynamic configuration ghosts.
        uint256 ghostCredit = isVerseA ? ghostCreditA : ghostCreditB;
        creditDebt = Math.mulDiv(ghostCredit, 1e18, RATE);
        uint256 normalFunds = isVerseA ? ghostNormalA : ghostNormalB;
        if (normalFunds >= uint256(type(uint128).max)) return (state, creditDebt, 0);
        uint256 capBase = normalFunds > ghostMinTotalFund ? normalFunds : ghostMinTotalFund;
        uint256 rawDebtCap = _expectedRawDebtCap(ghostFactor, capBase);
        uint256 aggDebtCap = uint256(type(uint128).max) - normalFunds;
        uint256 effectiveDebtCap = rawDebtCap < aggDebtCap ? rawDebtCap : aggDebtCap;
        creditDebtCap = Math.mulDiv(effectiveDebtCap, ghostRatio, 10000);
    }
}

/// @notice INV-21 credit-accounting invariants for the mixed-pool GenesisCredit path. Asserted
///         after every fuzzer-driven handler call on the two-verse shared-uAsset pool.
contract GenesisCreditInvariants is StdInvariant, Test {
    CreditAccountingHandler internal handler;

    function setUp() external {
        handler = new CreditAccountingHandler();
        targetContract(address(handler));
    }

    /// @dev POLendUpgradeable's escrowed GenesisCredit balance for the shared uAsset must always cover the
    ///      total credit interest still outstanding (verses in Genesis). Finalize burns a verse's
    ///      share and refund returns it, so both sides move in lockstep; the `>=` admits the excess
    ///      where a Refund verse's credit is still escrowed pending claim.
    function invariant_POLendCreditEscrowCoversOutstanding() external view {
        assertGe(handler.creditEscrowBalance(), handler.outstandingCreditInterest(), "escrow covers outstanding credit");
    }

    /// @dev Per verse, the aggregate leveraged interest (real + credit) must be >= the credit
    ///      sub-accumulator. A break would underflow the realInterest derivation in finalize
    ///      (`totalLeveragedInterest - totalCreditInterest`) and corrupt reserve/treasury/burn math.
    function invariant_TotalLeveragedInterestGeTotalCredit() external view {
        assertGe(handler.totalLeveragedA(), handler.totalCreditA(), "verse A: leveraged >= credit");
        assertGe(handler.totalLeveragedB(), handler.totalCreditB(), "verse B: leveraged >= credit");
    }

    /// @dev Real-interest view and raw ledgers must match the independent ghost accumulators for both verses.
    function invariant_TotalRealLeveragedInterestMatchesDifference() external view {
        assertEq(handler.totalRealA(), handler.ghostRealA(), "verse A: real view == ghost real");
        assertEq(handler.totalRealB(), handler.ghostRealB(), "verse B: real view == ghost real");
        assertEq(
            handler.totalLeveragedA(),
            handler.ghostRealA() + handler.ghostCreditA(),
            "verse A: total == ghost real + credit"
        );
        assertEq(
            handler.totalLeveragedB(),
            handler.ghostRealB() + handler.ghostCreditB(),
            "verse B: total == ghost real + credit"
        );
        assertEq(handler.totalCreditA(), handler.ghostCreditA(), "verse A: credit view == ghost credit");
        assertEq(handler.totalCreditB(), handler.ghostCreditB(), "verse B: credit view == ghost credit");
        assertEq(
            handler.totalRealA(),
            handler.totalLeveragedA() - handler.totalCreditA(),
            "verse A: real == leveraged - credit"
        );
        assertEq(
            handler.totalRealB(),
            handler.totalLeveragedB() - handler.totalCreditB(),
            "verse B: real == leveraged - credit"
        );
    }

    /// @dev While a market is open (`None` or `Genesis`) and no retroactive config mutation happened
    ///      since the last accepted deposit, implied credit debt never exceeds `creditDebtCap`.
    function invariant_CreditDebtWithinCapWhileOpen() external view {
        (IPOLend.MarketState stateA, uint256 creditDebtA, uint256 creditDebtCapA) = handler.creditDebtSnapshot(true);
        if ((stateA == IPOLend.MarketState.None || stateA == IPOLend.MarketState.Genesis) && !handler.capDirty(1)) {
            assertLe(creditDebtA, creditDebtCapA, "verse A: credit debt <= creditDebtCap");
        }
        (IPOLend.MarketState stateB, uint256 creditDebtB, uint256 creditDebtCapB) = handler.creditDebtSnapshot(false);
        if ((stateB == IPOLend.MarketState.None || stateB == IPOLend.MarketState.Genesis) && !handler.capDirty(2)) {
            assertLe(creditDebtB, creditDebtCapB, "verse B: credit debt <= creditDebtCap");
        }
    }

    /// @dev Exact credit-flow conservation across deposits, refunds, and finalize burns.
    function invariant_CreditEscrowConservationExact() external view {
        uint256 deposited = handler.ghostCreditDeposited();
        uint256 outflows = handler.ghostCreditRefunded() + handler.ghostCreditBurned();
        assertGe(deposited, outflows, "credit outflows <= deposits");
        assertEq(handler.creditEscrowBalance(), deposited - outflows, "exact escrow conservation");
        assertEq(handler.ghostCreditA() + handler.ghostCreditB(), deposited, "ghost credit totals == deposits");
    }

    /// @dev All nine `LeveragedDebtInfo` fields for both verses equal the independent oracle derived
    ///      from handler ghosts and live dynamic configuration.
    function invariant_LeveragedDebtInfoMatchesOracle() external view {
        _assertDebtInfoMatches(1, "verse A");
        _assertDebtInfoMatches(2, "verse B");
    }

    function _assertDebtInfoMatches(uint256 verseId, string memory tag) internal view {
        IPOLend.LeveragedDebtInfo memory actual = handler.actualDebtInfo(verseId);
        IPOLend.LeveragedDebtInfo memory expected = handler.expectedDebtInfo(verseId);
        assertEq(actual.totalLeveragedInterest, expected.totalLeveragedInterest, string.concat(tag, ": total"));
        assertEq(actual.totalRealLeveragedInterest, expected.totalRealLeveragedInterest, string.concat(tag, ": real"));
        assertEq(actual.totalCreditInterest, expected.totalCreditInterest, string.concat(tag, ": credit"));
        assertEq(actual.totalLeveragedDebt, expected.totalLeveragedDebt, string.concat(tag, ": debt"));
        assertEq(actual.interestRate, expected.interestRate, string.concat(tag, ": rate"));
        assertEq(actual.debtCap, expected.debtCap, string.concat(tag, ": debtCap"));
        assertEq(
            actual.remainingAdditionalInterest,
            expected.remainingAdditionalInterest,
            string.concat(tag, ": remaining total")
        );
        assertEq(actual.creditDebtCap, expected.creditDebtCap, string.concat(tag, ": creditDebtCap"));
        assertEq(
            actual.remainingAdditionalCreditInterest,
            expected.remainingAdditionalCreditInterest,
            string.concat(tag, ": remaining credit")
        );
    }

    /// @dev Exact-boundary probe must never observe a mismatch between advertised wei headroom and
    ///      actual accept/revert behavior or revert-selector precedence.
    function invariant_CreditBoundaryProbeClean() external view {
        assertEq(handler.probeViolations(), 0, "boundary probe violations");
    }

    /// @dev While GenesisCredit is paused, no credit token transfer/burn may succeed and no credit
    ///      ledger or escrow balance may move on reverted entry/refund/finalize operations.
    function invariant_CreditPauseInvariantsHold() external view {
        assertEq(handler.pauseViolations(), 0, "credit pause violations");
    }

    /// @dev Canary proving the Locked->claim lifecycle is reachable end-to-end through the handler.
    ///      Guards against a repeat of the vacuity regression (genesis-entry guards freezing the
    ///      market at None). If this stops passing, the fuzz invariants are asserting 0==0.
    function test_ClaimLifecycleReachable() external {
        handler.addRealInterest(0, 10 ether); // VERSE_A, ACTOR_A participates with 10 real uAsset
        handler.finalizeVerse(0); // Genesis -> Locked
        handler.recordYT(0, 100 ether); // launcher records 100 YT on VERSE_A
        handler.claimYT(0); // ACTOR_A claims YT to REC_A
        assertGt(handler.successfulYTClaims(), 0, "happy-path claim must succeed");
        // Conservation holds on the happy path: 100 YT recorded, all claimed to REC_A, polend holds 0.
        (uint256 held, uint256 expected) = handler.ytConservation();
        assertGt(expected, 0, "YT recorded on happy path");
        assertEq(held, expected, "YT conserved on happy path");
    }

    /// @dev Leveraged YT is conserved globally across the shared-YT mixed pool: POLendUpgradeable's unclaimed
    ///      escrow plus the two recipients' claimed balances equals Σ totalLeveragedYT over recorded
    ///      verses. Strict equality (not >=): in this handler no YT enters or leaves the
    ///      {polend, REC_A, REC_B} set, so a break signals out-of-band mint/burn/transfer or a
    ///      claimLeveragedYT split-accounting bug.
    function invariant_LeveragedYTSplitConserved() external view {
        (uint256 held, uint256 expected) = handler.ytConservation();
        assertEq(held, expected, "YT split conserved");
    }

    /// @dev globalDebtByUAsset(uAsset) == Σ debt of Locked verses. finalizeLeveragedGenesis adds the
    ///      verse's debt on Genesis->Locked; executeGlobalSettlement subtracts it on Locked->Settled.
    ///      No handler path touches globalDebtByUAsset outside those two transitions, so strict.
    function invariant_GlobalDebtByUAssetConserved() external view {
        assertEq(handler.globalDebtByUAsset(), handler.sumLockedDebt(), "globalDebt == sum Locked debt");
    }

    /// @dev Claimed residual uAsset never exceeds the total residual recorded at settlement. mulDiv
    ///      rounds down and the per-actor claimFlag prevents replay, so Σ claimed <= residual; a flag
    ///      bypass would push it over. One-sided (assertLe) because rounding leaves dust unclaimed.
    function invariant_ResidualClaimBounded() external view {
        assertLe(
            handler.totalResidualClaimedUAsset(),
            handler.sumSettledResidualUAsset(),
            "claimed residual <= settled residual"
        );
    }

    /// @dev Canary proving the Locked->Settled->claimResidual lifecycle is reachable end-to-end
    ///      through the handler, and that globalDebtByUAsset tracks the finalize/settle transitions
    ///      non-trivially. Guards against a repeat of the vacuity regression.
    function test_SettlementLifecycleReachable() external {
        handler.addRealInterest(0, 10 ether); // VERSE_A participates with 10 real uAsset
        handler.addRealInterest(1, 20 ether); // VERSE_B participates with 20 real uAsset
        handler.finalizeVerse(0); // A: Genesis -> Locked
        handler.finalizeVerse(1); // B: Genesis -> Locked
        // Both verses Locked: globalDebt == A.debt + B.debt, and non-zero.
        assertEq(handler.globalDebtByUAsset(), handler.sumLockedDebt(), "debt after finalize");
        assertGt(handler.globalDebtByUAsset(), 0, "non-trivial debt after finalize");
        handler.settleVerse(0, 5 ether); // A: Locked -> Settled, residual 5 uAsset
        // Only B remains Locked: globalDebt == B.debt.
        assertEq(handler.globalDebtByUAsset(), handler.sumLockedDebt(), "debt after settle A");
        handler.claimResidual(0); // A claims residual to REC_A
        assertGt(handler.successfulResidualClaims(), 0, "settlement happy-path claim must succeed");
        // Bound holds on the happy path (deterministic, seed-independent): sole claimant A receives
        // the full 5 uAsset residual, so claimed == settled residual.
        assertLe(
            handler.totalResidualClaimedUAsset(), handler.sumSettledResidualUAsset(), "residual bound on happy path"
        );
    }

    /// @dev Canary proving the credit-interest lifecycle is reachable end-to-end through the
    ///      handler. Guards against a vacuity regression on the credit dimension: the two credit
    ///      invariants (escrow covers outstanding credit, leveraged >= credit) hold trivially at
    ///      zero, so a broken leveragedGenesisWithCredit guard would otherwise pass silently.
    function test_CreditLifecycleReachable() external {
        handler.addCreditInterest(0, 10 ether); // VERSE_A, ACTOR_A pays 10 GenesisCredit
        assertEq(handler.ghostCreditA(), 10 ether, "ghost credit tracked");
        assertGt(handler.totalCreditA(), 0, "credit interest accrued");
        assertGt(handler.creditEscrowBalance(), 0, "credit escrowed before finalize");
        handler.finalizeVerse(0); // Genesis -> Locked, burns escrowed credit
        assertGt(handler.totalCreditA(), 0, "credit interest survives finalize");
        assertEq(handler.creditEscrowBalance(), 0, "escrowed credit burned at finalize");
        assertEq(handler.ghostCreditBurned(), 10 ether, "burn ghost tracked");
    }

    /// @dev Canary proving the dynamic config actions and exact-boundary probe are reachable.
    function test_DynamicConfigAndBoundaryProbeReachable() external {
        handler.setCreditDebtCapRatioSeed(10000);
        assertEq(handler.ghostRatio(), 10000, "ratio action applied");
        handler.addCreditInterest(0, 10 ether);
        assertEq(handler.ghostCreditA(), 10 ether, "credit accepted under 10000 ratio");

        handler.probeCreditBoundary(0);
        assertGt(handler.successfulProbes(), 0, "exact headroom fill succeeded");
        assertEq(handler.probeViolations(), 0, "exact boundary and +1 matched oracle");
        assertEq(handler.capDirty(1), false, "cap clean after exact fill");

        handler.setLeveragedDebtFactorSeed(10e18);
        assertEq(handler.ghostFactor(), 10e18, "factor action applied");
        handler.setMinTotalFundSeed(500 ether);
        assertEq(handler.ghostMinTotalFund(), 500 ether, "min fund action applied");
        handler.setNormalFundsSeed(0, 100 ether);
        assertEq(handler.ghostNormalA(), 100 ether, "normal funds action applied");
    }

    /// @dev Canary proving pause/unpause state transitions and liveness restoration through the handler.
    function test_CreditPauseStateMachineReachable() external {
        handler.addCreditInterest(0, 10 ether); // VERSE_A
        handler.addCreditInterest(1, 10 ether); // VERSE_B
        handler.pauseCredit();
        assertEq(handler.creditEscrowBalance(), 20 ether, "escrow before paused ops");

        handler.addCreditInterest(0, 5 ether);
        assertEq(handler.ghostCreditA(), 10 ether, "paused credit entry rejected");
        assertEq(handler.creditEscrowBalance(), 20 ether, "escrow unchanged after rejected entry");

        handler.addRealInterest(1, 5 ether);
        assertEq(handler.ghostRealB(), 5 ether, "real entry succeeds while credit paused");

        handler.refundVerse(0);
        assertEq(handler.ghostCreditRefunded(), 0, "paused refund rolled back");
        assertEq(handler.creditEscrowBalance(), 20 ether, "escrow unchanged after paused refund");

        handler.finalizeVerse(1);
        assertEq(handler.ghostCreditBurned(), 0, "paused finalize rolled back");
        assertEq(handler.creditEscrowBalance(), 20 ether, "escrow unchanged after paused finalize");

        handler.unpauseCredit();
        handler.refundVerse(0);
        assertEq(handler.ghostCreditRefunded(), 10 ether, "refund completes after unpause");
        handler.finalizeVerse(1);
        assertEq(handler.ghostCreditBurned(), 10 ether, "finalize burns credit after unpause");
        assertEq(handler.creditEscrowBalance(), 0, "escrow drained after unpause");
        assertEq(handler.pauseViolations(), 0, "no pause invariant violations");
    }
}
