// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

// File placement: the system under test is POLendUpgradeable's credit path (GenesisCredit itself is
// exercised through a pausable burnable mock ERC20 stand-in, plus one real-token composition test),
// so this suite lives under test/polend/.
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {MintableToken, BurnableMockERC20} from "../mocks/polend/POLendMocks.sol";
import {MockPOL} from "../mocks/polend/MockPOL.sol";
import {MockGenesisCreditRegistry} from "../mocks/credit/MockGenesisCreditRegistry.sol";
import {MockGenesisCreditEndpoint} from "../mocks/credit/MockGenesisCreditEndpoint.sol";
import {PausableBurnableMockERC20} from "../mocks/credit/PausableBurnableMockERC20.sol";

/// @dev Minimal probe for the routed-credit surface so this suite also compiles against the
///      pre-implementation ABI and fails at runtime before the selectors exist.
interface ICreditRouterProbe {
    event CreditRouterChanged(address indexed oldRouter, address indexed newRouter);

    function creditRouter() external view returns (address);

    function setCreditRouter(address newRouter) external;

    function leveragedGenesisWithCreditFor(uint256 verseId, uint256 creditAmount, address user)
        external
        returns (uint256 borrowedAmount);
}

/// @notice Launcher mock that drives a verse through Genesis -> Locked -> Settled for the
///         mixed real+credit integration test. Unlike the POLendUpgradeable unit-test launcher mock, it
///         implements `redeemMemecoinLiquidity` so the settlement POL-burn path can produce both
///         uAsset and memecoin residuals end-to-end (the unit-test mock reverts on that call).
contract IntegrationLauncher {
    struct RedeemOutput {
        uint256 uAsset;
        uint256 memecoin;
    }

    mapping(uint256 => uint256) internal _normalFunds;
    mapping(uint256 => address) internal _uAssets;
    mapping(address => uint256) internal _minTotalFunds;
    mapping(uint256 => uint256) internal _polAmounts;
    mapping(uint256 => uint256) internal _lpUAssets;
    mapping(uint256 => RedeemOutput) internal _redeemOutputs;
    // Launch-gate simulation state. `_stages` defaults to Genesis (enum index 0), so credit
    // participation (which requires Genesis) works until `changeStage` advances the verse.
    mapping(uint256 => IMemeverseLauncher.Stage) internal _stages;
    mapping(uint256 => bool) internal _flashGenesis;
    mapping(uint256 => uint128) internal _endTimes;
    address internal _polend;

    MockERC20 internal _pol;
    MockERC20 internal _memecoin;

    function setErcTokens(MockERC20 pol, MockERC20 memecoin) external {
        _pol = pol;
        _memecoin = memecoin;
    }

    function setGenesisFunds(uint256 verseId, uint256 amount) external {
        _normalFunds[verseId] = amount;
    }

    function setVerseUAsset(uint256 verseId, address uAsset) external {
        _uAssets[verseId] = uAsset;
    }

    function setMinTotalFund(address uAsset, uint256 minTotalFund) external {
        _minTotalFunds[uAsset] = minTotalFund;
    }

    function setSettlementResult(uint256 verseId, uint256 polAmount, uint256 lpUAsset) external {
        _polAmounts[verseId] = polAmount;
        _lpUAssets[verseId] = lpUAsset;
    }

    function setRedeemOutput(uint256 verseId, uint256 uAssetOut, uint256 memecoinOut) external {
        _redeemOutputs[verseId] = RedeemOutput({uAsset: uAssetOut, memecoin: memecoinOut});
    }

    function setPolend(address polend) external {
        _polend = polend;
    }

    function setFlashGenesis(uint256 verseId, bool flag) external {
        _flashGenesis[verseId] = flag;
    }

    function setEndTime(uint256 verseId, uint128 endTime) external {
        _endTimes[verseId] = endTime;
    }

    // --- IMemeverseLauncher surface exercised by POLendUpgradeable ---

    function totalNormalFunds(uint256 verseId) external view returns (uint256) {
        return _normalFunds[verseId];
    }

    function getUAssetByVerseId(uint256 verseId) external view returns (address) {
        return _uAssets[verseId];
    }

    /// @dev Returns the tracked stage; defaults to Genesis (enum 0) until `changeStage` advances it.
    ///      POLendUpgradeable reads this during `leveragedGenesis` / `leveragedGenesisWithCredit`, which require
    ///      Genesis, so credit participation must precede `changeStage`.
    function getStageByVerseId(uint256 verseId) external view returns (IMemeverseLauncher.Stage) {
        return _stages[verseId];
    }

    /// @dev Mirrors `MemeverseLaunchImpl._handleGenesisStage` launch gate: a verse leaves Genesis when
    ///      `totalNormalFunds + totalRealLeveragedInterest >= minTotalFund` (GenesisCredit excluded).
    ///      On `Genesis -> Refund`, calls `markRefundable` when `totalLeveragedDebt != 0` so credit-only
    ///      participants can reclaim escrowed GenesisCredit.
    function changeStage(uint256 verseId) external returns (IMemeverseLauncher.Stage) {
        IMemeverseLauncher.Stage current = _stages[verseId];
        require(
            current != IMemeverseLauncher.Stage.Refund && current != IMemeverseLauncher.Stage.Unlocked,
            IMemeverseLauncher.ReachedFinalStage()
        );
        if (current != IMemeverseLauncher.Stage.Genesis) return current;

        address uAsset = _uAssets[verseId];
        uint256 minTotalFund = _minTotalFunds[uAsset];
        uint256 totalRealLeveragedInterest = IPOLend(_polend).getTotalRealLeveragedInterest(verseId);
        uint256 totalLeveragedDebt = IPOLend(_polend).getTotalLeveragedDebt(verseId);
        bool meetMinTotalFund = _normalFunds[verseId] + totalRealLeveragedInterest >= minTotalFund;
        uint128 endTime = _endTimes[verseId];

        if ((_flashGenesis[verseId] && meetMinTotalFund) || (block.timestamp > endTime && meetMinTotalFund)) {
            _stages[verseId] = IMemeverseLauncher.Stage.Locked;
            return IMemeverseLauncher.Stage.Locked;
        }
        require(block.timestamp > endTime, IMemeverseLauncher.StillInGenesisStage(endTime));
        _stages[verseId] = IMemeverseLauncher.Stage.Refund;
        if (totalLeveragedDebt != 0) IPOLend(_polend).markRefundable(verseId);
        return IMemeverseLauncher.Stage.Refund;
    }

    function getDebtCapBaseByVerseId(uint256 verseId) external view returns (uint256) {
        address uAsset = _uAssets[verseId];
        uint256 funds = _normalFunds[verseId];
        uint256 minFund = _minTotalFunds[uAsset];
        return funds > minFund ? funds : minFund;
    }

    function settleLeveragedAuxiliaryLiquidity(uint256 verseId)
        external
        view
        returns (uint256 polAmount, uint256 ptAmount, uint256 uAssetAmount)
    {
        // ptAmount is always zero in these tests so the splitter PT-redeem path is never reached.
        return (_polAmounts[verseId], 0, _lpUAssets[verseId]);
    }

    /// @dev POLendUpgradeable approved `polAmount` of POL to this launcher. Consume it and send the
    ///      pre-configured uAsset + memecoin redemption back to the caller (POLendUpgradeable). The amounts
    ///      transferred become the `_burnSettledPol` deltas POLendUpgradeable measures via balance diffs.
    function redeemMemecoinLiquidity(uint256 verseId, uint256 polAmount, bool, uint256, uint256, uint256)
        external
        returns (uint256)
    {
        require(_pol.transferFrom(msg.sender, address(this), polAmount), "POL transferFrom failed");
        RedeemOutput memory out = _redeemOutputs[verseId];
        if (out.uAsset != 0) {
            require(MockERC20(_uAssets[verseId]).transfer(msg.sender, out.uAsset), "uAsset transfer failed");
        }
        if (out.memecoin != 0) {
            require(_memecoin.transfer(msg.sender, out.memecoin), "memecoin transfer failed");
        }
        return out.uAsset;
    }
}

/// @notice Minimal splitter mock: returns the configured POL and memecoin addresses. Only the
///         methods POLendUpgradeable touches during `executeGlobalSettlement` and `claimResidual` are
///         implemented (`getPOLAndMemecoin`, `getMemecoin`).
contract IntegrationSplitter {
    address internal _pol;
    address internal _memecoin;

    function setSplitInfo(address pol, address memecoin) external {
        _pol = pol;
        _memecoin = memecoin;
    }

    function getPOLAndMemecoin(uint256) external view returns (address, address) {
        return (_pol, _memecoin);
    }

    function getMemecoin(uint256) external view returns (address) {
        return _memecoin;
    }
}

/// @notice End-to-end integration of mixed real-uAsset + GenesisCredit participation across the
///         full POLendUpgradeable lifecycle (Genesis -> Locked -> Settled). Verifies the credit-path
///         invariants that the per-function unit tests in `POLend.t.sol` cannot exercise together:
///         - GenesisCredit escrowed at genesis, burned at finalize (supply reduced, no stray transfer).
///         - Debt minted from the aggregate (real + credit) interest, while the full real-uAsset
///           slice sweeps to treasury; finalize does not fund the settlement dust reserve.
///         - `claimLeveragedYT` and `claimResidual` split pro-rata over the aggregate interest, so a
///           credit-only participant is never blocked by a real-only gate and conservation holds:
///           aliceYT + bobYT == totalLeveragedYT, and aliceResidual + bobResidual == residual per asset.
contract GenesisCreditPOLendIntegration is Test {
    uint256 internal constant VERSE_ID = 1;
    uint128 internal constant MAX_DUST = 1e9;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CREDIT_ROUTER = address(0xC01D);
    address internal constant ROTATED_ROUTER = address(0xC01E);
    address internal constant STRANGER = address(0xBAD);
    address internal constant ALICE_REC = address(0xA11CE01);
    address internal constant BOB_REC = address(0xB0B02);
    // Credit-token admin: distinct from the POLend owner (the test contract) so pause prank sites
    // read as the credit token's own emergency switch, not a POLend-owner action.
    address internal constant CREDIT_OWNER = address(0xC0DE17);
    address internal constant DUMMY_SINK = address(0x516C);

    BurnableMockERC20 internal uAsset;
    PausableBurnableMockERC20 internal credit;
    MintableToken internal yt;
    MockERC20 internal memecoin;
    MockPOL internal pol;
    IntegrationLauncher internal launcher;
    IntegrationSplitter internal splitter;
    MockGenesisCreditRegistry internal creditFactory;
    POLendUpgradeable internal polend;

    event ClaimRefund(uint256 indexed verseId, address indexed user, address indexed to, uint256 refundedAmount);
    event CreditRefunded(uint256 indexed verseId, address indexed user, address indexed to, uint256 amount);
    event CreditRefundPending(uint256 indexed verseId, address indexed user, uint256 amount);
    event CreditRouterChanged(address indexed oldRouter, address indexed newRouter);
    event LeveragedGenesisWithCredit(
        uint256 indexed verseId, address indexed payer, address indexed user, uint256 creditAmount
    );

    function setUp() external {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        credit = new PausableBurnableMockERC20("CREDIT", "CREDIT", CREDIT_OWNER);
        yt = new MintableToken("YT", "YT");
        memecoin = new MockERC20("MEME", "MEME", 18);
        pol = new MockPOL(address(memecoin));

        launcher = new IntegrationLauncher();
        splitter = new IntegrationSplitter();
        splitter.setSplitInfo(address(pol), address(memecoin));
        launcher.setErcTokens(MockERC20(address(pol)), memecoin);
        launcher.setVerseUAsset(VERSE_ID, address(uAsset));
        launcher.setGenesisFunds(VERSE_ID, 1_000 ether);
        launcher.setMinTotalFund(address(uAsset), 1_000 ether);

        creditFactory = new MockGenesisCreditRegistry();
        creditFactory.setCreditOf(address(uAsset), address(credit));

        // interestRate = 0.1e18 => debt = interest * 10; leveragedDebtFactor = 10e18.
        polend = _deployPOLend(1e17, 10e18, address(this), address(launcher), address(splitter), address(creditFactory));
        // Wire the launcher mock back to POLendUpgradeable so `changeStage` can read the real aggregate interest
        // for the launch-gate simulation.
        launcher.setPolend(address(polend));

        polend.setMaxSettlementDustReserve(address(uAsset), MAX_DUST);
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_ID);
    }

    function _deployPOLend(
        uint256 interestRate,
        uint256 leveragedDebtFactor,
        address treasury,
        address launcher_,
        address splitter_,
        address creditFactory_
    ) internal returns (POLendUpgradeable) {
        return _deployPOLendWithRatio(
            interestRate, leveragedDebtFactor, treasury, launcher_, splitter_, creditFactory_, 10000
        );
    }

    function _deployPOLendWithRatio(
        uint256 interestRate,
        uint256 leveragedDebtFactor,
        address treasury,
        address launcher_,
        address splitter_,
        address creditFactory_,
        uint256 creditDebtCapRatio
    ) internal returns (POLendUpgradeable) {
        POLendUpgradeable impl = new POLendUpgradeable();
        bytes memory data = abi.encodeCall(
            POLendUpgradeable.initialize,
            (
                address(this),
                interestRate,
                leveragedDebtFactor,
                treasury,
                launcher_,
                splitter_,
                creditFactory_,
                creditDebtCapRatio
            )
        );
        return POLendUpgradeable(address(new ERC1967Proxy(address(impl), data)));
    }

    /// @dev Arm the settlement POL-redeem path: POLendUpgradeable recovers `uAssetOut` uAsset and
    ///      `memecoinOut` memecoin by burning `polAmount` of POL. Mints the POL to POLendUpgradeable (so its
    ///      approve + the launcher's transferFrom succeed) and the redemption output to the launcher
    ///      (so its transfers back to POLendUpgradeable succeed). `uAssetOut` must equal `debt + residualUAsset`.
    function _armSettlement(uint256 polAmount, uint256 uAssetOut, uint256 memecoinOut) internal {
        launcher.setSettlementResult(VERSE_ID, polAmount, 0);
        launcher.setRedeemOutput(VERSE_ID, uAssetOut, memecoinOut);
        pol.mint(address(polend), polAmount);
        uAsset.mint(address(launcher), uAssetOut);
        memecoin.mint(address(launcher), memecoinOut);
    }

    // ===== Mixed real (alice) + credit (bob) full lifecycle =====

    /// @dev alice pays 10 uAsset real interest, bob pays 5 GenesisCredit. Aggregate interest 15,
    ///      debt 150. YT total 150 splits 100/50; residual 45 uAsset + 30 memecoin splits 30/15 and 20/10.
    function test_MixedRealAndCredit_FullLifecycleConservation() external {
        // --- Genesis: real path (alice) + credit path (bob) ---
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 15 ether, "aggregate interest");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 5 ether, "credit interest tally");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 150 ether, "aggregate debt");
        assertEq(credit.balanceOf(address(polend)), 5 ether, "credit escrowed pre-finalize");

        // --- Finalize: full real slice sweeps to treasury, credit slice burns, aggregate debt mints ---
        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        uint256 creditSupplyBefore = credit.totalSupply();

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Locked), "locked");
        // Aggregate debt (real + credit) is minted to the launcher from the real-uAsset token.
        assertEq(uAsset.balanceOf(address(launcher)), 150 ether, "aggregate debt minted to launcher");
        // Treasury receives the full real-uAsset interest sweep; credit funds nothing here.
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, 10 ether, "treasury real-only");
        // Credit escrow burned in-place; supply reduced by exactly the credit-funded interest.
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow burned");
        assertEq(credit.totalSupply(), creditSupplyBefore - 5 ether, "credit supply reduced");
        assertEq(credit.burnedAmount(), 5 ether, "credit burn recorded");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 150 ether, "global debt after finalize");

        // --- recordLeveragedYT + YT claims (pro-rata over aggregate interest) ---
        vm.prank(address(launcher));
        polend.recordLeveragedYT(VERSE_ID, address(yt), 150 ether);
        yt.mint(address(polend), 150 ether);

        vm.prank(ALICE);
        uint256 aliceYT = polend.claimLeveragedYT(VERSE_ID, ALICE_REC);
        vm.prank(BOB);
        uint256 bobYT = polend.claimLeveragedYT(VERSE_ID, BOB_REC);

        // alice 10/15 of 150 = 100; bob 5/15 of 150 = 50. Exact (no rounding dust).
        assertEq(aliceYT, 100 ether, "alice YT share");
        assertEq(bobYT, 50 ether, "bob YT share (credit-only participant not blocked)");
        assertEq(aliceYT + bobYT, 150 ether, "YT conservation");
        assertEq(yt.balanceOf(ALICE_REC), 100 ether, "alice recipient YT");
        assertEq(yt.balanceOf(BOB_REC), 50 ether, "bob recipient YT");
        assertEq(yt.balanceOf(address(polend)), 0, "polend YT drained");

        // --- Global settlement: POL burn recovers uAsset + memecoin; residual split pro-rata ---
        // recovered uAsset = 195 = debt(150) + residual(45); residual memecoin = 30.
        _armSettlement(100 ether, 195 ether, 30 ether);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Settled), "settled");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt cleared");
        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 45 ether, "residual uAsset = recovered - debt");
        assertEq(residualMemecoin, 30 ether, "residual memecoin");

        vm.prank(ALICE);
        (uint256 aliceU, uint256 aliceM) = polend.claimResidual(VERSE_ID, ALICE_REC);
        vm.prank(BOB);
        (uint256 bobU, uint256 bobM) = polend.claimResidual(VERSE_ID, BOB_REC);

        // uAsset: alice 30, bob 15 (10/15 and 5/15 of 45). memecoin: alice 20, bob 10 (of 30). Exact.
        assertEq(aliceU, 30 ether, "alice residual uAsset");
        assertEq(bobU, 15 ether, "bob residual uAsset");
        assertEq(aliceU + bobU, residualUAsset, "residual uAsset conservation");
        assertEq(aliceM, 20 ether, "alice residual memecoin");
        assertEq(bobM, 10 ether, "bob residual memecoin");
        assertEq(aliceM + bobM, residualMemecoin, "residual memecoin conservation");
        assertEq(uAsset.balanceOf(ALICE_REC), 30 ether, "alice recipient uAsset");
        assertEq(uAsset.balanceOf(BOB_REC), 15 ether, "bob recipient uAsset");
        assertEq(memecoin.balanceOf(ALICE_REC), 20 ether, "alice recipient memecoin");
        assertEq(memecoin.balanceOf(BOB_REC), 10 ether, "bob recipient memecoin");
    }

    // ===== Pure-credit lifecycle: a credit-only participant completes the full flow unblocked =====

    /// @dev bob pays 15 GenesisCredit only (no real uAsset interest). Before the credit-path fix a
    ///      pure-credit participant would be blocked by real-only judgement in claim paths. Here bob
    ///      receives the full YT and residual, proving the aggregate-interest numerator admits credit-only.
    function test_PureCredit_FullLifecycleConservation() external {
        credit.mint(BOB, 15 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 15 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 15 ether, BOB);

        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 15 ether, "credit-only interest");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 15 ether, "all interest is credit");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 150 ether, "debt minted from credit");
        assertEq(credit.balanceOf(address(polend)), 15 ether, "credit escrowed");

        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        // Pure-credit: realInterest = 0 => no treasury sweep, no dust credit; only burn + debt mint.
        assertEq(uAsset.balanceOf(address(this)), treasuryBefore, "no treasury sweep on pure-credit");
        assertEq(uAsset.balanceOf(address(launcher)), 150 ether, "debt minted from credit-only interest");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow burned");
        assertEq(credit.burnedAmount(), 15 ether, "credit burn recorded");

        vm.prank(address(launcher));
        polend.recordLeveragedYT(VERSE_ID, address(yt), 150 ether);
        yt.mint(address(polend), 150 ether);

        vm.prank(BOB);
        uint256 bobYT = polend.claimLeveragedYT(VERSE_ID, BOB_REC);
        assertEq(bobYT, 150 ether, "credit-only YT claim not blocked");
        assertEq(yt.balanceOf(BOB_REC), 150 ether, "bob recipient YT");
        assertEq(yt.balanceOf(address(polend)), 0, "polend YT drained");

        _armSettlement(100 ether, 195 ether, 30 ether);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 45 ether, "residual uAsset");
        assertEq(residualMemecoin, 30 ether, "residual memecoin");

        vm.prank(BOB);
        (uint256 bobU, uint256 bobM) = polend.claimResidual(VERSE_ID, BOB_REC);
        // Sole participant: bob receives the entire residual. Conservation trivially holds.
        assertEq(bobU, 45 ether, "credit-only residual uAsset not blocked");
        assertEq(bobU, residualUAsset, "residual uAsset conservation");
        assertEq(bobM, 30 ether, "credit-only residual memecoin not blocked");
        assertEq(bobM, residualMemecoin, "residual memecoin conservation");
        assertEq(uAsset.balanceOf(BOB_REC), 45 ether, "bob recipient uAsset");
        assertEq(memecoin.balanceOf(BOB_REC), 30 ether, "bob recipient memecoin");
    }

    // ===== Credit-only self-bootstrap rejected: credit does not count toward launch gate =====

    /// @dev Even with `creditDebtCapRatio == 10000` and `flashGenesis == true`, pure GenesisCredit
    ///      filling the entire debt cap cannot launch a verse. Before `endTime`, `changeStage` reverts
    ///      `StillInGenesisStage`; after `endTime`, the verse enters `Refund`, `markRefundable` is
    ///      called, and credit participants reclaim 100% of their escrowed GenesisCredit.
    function test_CreditOnlyBootstrap_CannotLaunchRefundsAndReturnsCredit() external {
        uint256 minTotalFund = 150 ether;
        launcher.setGenesisFunds(VERSE_ID, 0);
        launcher.setMinTotalFund(address(uAsset), minTotalFund);
        uint128 endTime = uint128(block.timestamp + 1 days);
        launcher.setEndTime(VERSE_ID, endTime);
        launcher.setFlashGenesis(VERSE_ID, true);

        // Fill the entire debt cap using GenesisCredit only (normal = 0, realInterest = 0).
        credit.mint(BOB, 50 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 50 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 50 ether, BOB);

        credit.mint(ALICE, 100 ether);
        vm.prank(ALICE);
        credit.approve(address(polend), 100 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 100 ether, ALICE);

        assertEq(launcher.totalNormalFunds(VERSE_ID), 0, "no normal funds");
        assertEq(polend.getTotalRealLeveragedInterest(VERSE_ID), 0, "no real leveraged interest");
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), minTotalFund, "aggregate interest == minTotalFund");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), minTotalFund, "all interest is credit");

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.totalLeveragedDebt, info.debtCap, "credit fills entire debt cap");

        // Before endTime: flashGenesis cannot trigger because real funds == 0 < minTotalFund.
        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(endTime)));
        launcher.changeStage(VERSE_ID);
        assertEq(
            uint256(launcher.getStageByVerseId(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Genesis), "still genesis"
        );

        // After endTime: enters Refund and marks the POLend market refundable.
        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "pure-credit verse refunds"
        );
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Refund), "market refund");

        // Both credit participants reclaim 100% of their escrowed GenesisCredit.
        uint256 bobUAssetBefore = uAsset.balanceOf(BOB_REC);
        vm.prank(BOB);
        uint256 bobRealRefund = polend.claimRefund(VERSE_ID, BOB_REC);
        assertEq(bobRealRefund, 0, "bob real refund is zero");
        assertEq(credit.balanceOf(BOB), 50 ether, "bob reclaimed full credit");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to bob recipient");
        assertEq(uAsset.balanceOf(BOB_REC), bobUAssetBefore, "no uAsset materialized for bob");

        uint256 aliceUAssetBefore = uAsset.balanceOf(ALICE_REC);
        vm.prank(ALICE);
        uint256 aliceRealRefund = polend.claimRefund(VERSE_ID, ALICE_REC);
        assertEq(aliceRealRefund, 0, "alice real refund is zero");
        assertEq(credit.balanceOf(ALICE), 100 ether, "alice reclaimed full credit");
        assertEq(credit.balanceOf(ALICE_REC), 0, "no credit sent to alice recipient");
        assertEq(uAsset.balanceOf(ALICE_REC), aliceUAssetBefore, "no uAsset materialized for alice");

        assertEq(credit.balanceOf(address(polend)), 0, "polend credit escrow drained");
    }

    // ===== A2 mixed real funds + pure-normal with pure-credit + creditDebtCapRatio=5000 =====

    function test_MixedRealFunds_NormalPlusRealInterestMeetsMinTotalFund() external {
        uint256 minTotalFund = 150 ether;
        launcher.setGenesisFunds(VERSE_ID, 60 ether);
        launcher.setMinTotalFund(address(uAsset), minTotalFund);
        uint128 endTime = uint128(block.timestamp + 1 days);
        launcher.setEndTime(VERSE_ID, endTime);
        launcher.setFlashGenesis(VERSE_ID, true);

        uAsset.mint(ALICE, 90 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 90 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 90 ether, ALICE);

        assertLt(launcher.totalNormalFunds(VERSE_ID), minTotalFund, "normal alone below min");
        assertLt(polend.getTotalRealLeveragedInterest(VERSE_ID), minTotalFund, "real interest alone below min");
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Locked),
            "mixed real funds lock via A2 sum"
        );
    }

    function test_NormalMeetsMin_PureCreditLeverage_FinalizesWithoutTreasurySweep() external {
        uint256 minTotalFund = 150 ether;
        launcher.setGenesisFunds(VERSE_ID, minTotalFund);
        launcher.setMinTotalFund(address(uAsset), minTotalFund);
        uint128 endTime = uint128(block.timestamp + 1 days);
        launcher.setEndTime(VERSE_ID, endTime);
        launcher.setFlashGenesis(VERSE_ID, true);

        credit.mint(BOB, 15 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 15 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 15 ether, BOB);

        assertEq(polend.getTotalRealLeveragedInterest(VERSE_ID), 0, "no real leveraged interest");
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Locked),
            "normal meets min with credit-only leverage"
        );

        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        assertEq(uAsset.balanceOf(address(this)), treasuryBefore, "treasury sweep skipped");
        assertEq(uAsset.balanceOf(address(launcher)), 150 ether, "debt minted from credit");
        assertEq(credit.burnedAmount(), 15 ether, "credit burned");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow emptied");
    }

    function test_CreditDebtCapRatio5000_BlocksExcessCreditWhileRealLeverageUnblocked() external {
        uint256 verseId = 3;
        POLendUpgradeable polend50 = _deployPOLendWithRatio(
            1e17, 10e18, address(this), address(launcher), address(splitter), address(creditFactory), 5000
        );
        polend50.setMaxSettlementDustReserve(address(uAsset), MAX_DUST);
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setMinTotalFund(address(uAsset), 100 ether);
        vm.prank(address(launcher));
        polend50.registerLendMarket(verseId);

        // debtCap = 1000 ether, creditDebtCap = 500 ether => max credit interest = 50 ether.
        credit.mint(BOB, 51 ether);
        vm.prank(BOB);
        credit.approve(address(polend50), 51 ether);
        vm.prank(BOB);
        polend50.leveragedGenesisWithCredit(verseId, 50 ether, BOB);

        vm.prank(BOB);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend50.leveragedGenesisWithCredit(verseId, 1, BOB);

        // Real leveragedGenesis can still consume the remaining 500 ether debt (50 ether interest).
        uAsset.mint(ALICE, 50 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend50), 50 ether);
        vm.prank(ALICE);
        assertEq(polend50.leveragedGenesis(verseId, 50 ether, ALICE), 500 ether, "real leverage unblocked");
    }

    // ===== Mixed pool: two verses sharing one uAsset + one GenesisCredit token =====

    /// @dev Two verses A + B share the same uAsset, so the credit factory keys them to a single
    ///      GenesisCredit token (creditOf is keyed by uAsset). POLendUpgradeable escrows both verses' credit
    ///      interest in one balance (the mixed pool). Verse A finalizes, which must burn exactly A's
    ///      `totalCreditInterest` and leave B's escrowed share untouched; verse B then fails into
    ///      Refund and returns B's credit to the user. Conservation: the shared escrow drops by A's
    ///      amount on finalize, by B's amount on refund, and ends at zero — no cross-verse burn.
    function test_MixedPool_MultiVerse_BurnPrecision() external {
        uint256 verseA = VERSE_ID; // 1, registered in setUp
        uint256 verseB = 2;
        // Register verse B against the SAME uAsset so both verses share one GenesisCredit token.
        launcher.setVerseUAsset(verseB, address(uAsset));
        vm.prank(address(launcher));
        polend.registerLendMarket(verseB);

        uint256 aliceCredit = 10 ether; // verse A credit interest
        uint256 bobCredit = 5 ether; // verse B credit interest

        // --- Both verses escrow GenesisCredit into the shared mixed-pool balance ---
        credit.mint(ALICE, aliceCredit);
        vm.prank(ALICE);
        credit.approve(address(polend), aliceCredit);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(verseA, aliceCredit, ALICE);

        credit.mint(BOB, bobCredit);
        vm.prank(BOB);
        credit.approve(address(polend), bobCredit);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(verseB, bobCredit, BOB);

        assertEq(polend.getTotalCreditInterest(verseA), aliceCredit, "verse A credit interest tally");
        assertEq(polend.getTotalCreditInterest(verseB), bobCredit, "verse B credit interest tally");
        // Mixed-pool escrow holds BOTH verses' credit in a single GenesisCredit balance.
        assertEq(credit.balanceOf(address(polend)), aliceCredit + bobCredit, "mixed-pool escrow = A + B");

        // --- Finalize verse A: burn EXACTLY A's totalCreditInterest, never B's share ---
        uint256 creditSupplyBefore = credit.totalSupply();
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(verseA);

        assertEq(credit.burnedAmount(), aliceCredit, "burn == verse A totalCreditInterest only");
        assertEq(credit.balanceOf(address(polend)), bobCredit, "escrow reduced by A; B share intact");
        assertEq(credit.totalSupply(), creditSupplyBefore - aliceCredit, "supply reduced by A only");
        // Verse B's ledger and stage are untouched by A's finalize (no cross-verse contamination).
        assertEq(polend.getTotalCreditInterest(verseB), bobCredit, "verse B credit interest unchanged");
        assertEq(
            uint256(polend.getLendMarket(verseB).state),
            uint256(IPOLend.MarketState.Genesis),
            "verse B still genesis after A finalize"
        );

        // --- Refund verse B: return B's credit to bob, unaffected by A's burn ---
        vm.prank(address(launcher));
        polend.markRefundable(verseB);
        assertEq(uint256(polend.getLendMarket(verseB).state), uint256(IPOLend.MarketState.Refund), "verse B refund");

        uint256 bobBefore = credit.balanceOf(BOB);
        vm.prank(BOB);
        polend.claimRefund(verseB, BOB_REC);

        assertEq(credit.balanceOf(BOB) - bobBefore, bobCredit, "bob refunded B's credit");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to bob recipient");
        assertEq(credit.balanceOf(address(polend)), 0, "mixed-pool escrow drained to zero");
        // A's burn is not reversed by B's refund; B's refund is a transfer, not a burn.
        assertEq(credit.burnedAmount(), aliceCredit, "A burn persists after B refund");
        assertEq(credit.totalSupply(), creditSupplyBefore - aliceCredit, "supply unchanged by B refund");
    }

    // ===== GenesisCredit pause x POLendUpgradeable interaction =====

    /// @dev Pausing the GenesisCredit token (not POLend) blocks only the credit-funded entry path:
    ///      `leveragedGenesisWithCredit` does its ledger writes first (CEI) and then pulls credit via
    ///      `safeTransferFrom`, which reverts `EnforcedPause` and bubbles up through
    ///      OutrunSafeERC20, rolling the whole call back — zero ledger/escrow movement. The real-uAsset
    ///      path `leveragedGenesis` touches a different token, so it keeps working in the same pause state.
    function test_RevertWhen_CreditPaused_LeveragedGenesisWithCredit_RevertsAndRealPathUnaffected() external {
        // Baseline real participation so the market is live before the pause.
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        // Arm the credit allowance BEFORE pausing: like OZ ERC20Pausable, only token moves are gated.
        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);

        vm.prank(CREDIT_OWNER);
        credit.pause();

        // Credit entry reverts with the credit token's own pause error, bubbled through safeTransferFrom.
        vm.prank(BOB);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        // The failed call's CEI writes all rolled back: no credit interest, no aggregate bump, no escrow.
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 10 ether, "aggregate interest unchanged");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0, "credit interest unchanged");
        // Bob's per-user credit ledger is implied by the verse-level zero above (he is this test's only
        // credit participant).
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow unchanged");
        assertEq(credit.balanceOf(BOB), 5 ether, "bob credit balance unchanged");

        // Same pause state: the real-uAsset path still pays, borrows and escrows.
        uAsset.mint(ALICE, 2 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 2 ether);
        vm.prank(ALICE);
        uint256 borrowed = polend.leveragedGenesis(VERSE_ID, 2 ether, ALICE);

        assertEq(borrowed, 20 ether, "real path borrows while credit paused");
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 12 ether, "real interest accrues");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0, "credit tally still zero");
        assertEq(uAsset.balanceOf(address(polend)), 12 ether, "real escrow grew");
    }

    /// @dev Refund terminal state under credit pause: the `claimRefund` legs are independent, so a
    ///      real-only participant (`creditInterestPaid == 0`) never touches the paused token and
    ///      withdraws uAsset normally, while a mixed participant's credit leg defers
    ///      (`CreditRefundPending`, credit still escrowed) without rolling back the real leg. A
    ///      retry while still paused re-emits pending and pays nothing twice; after unpause the
    ///      retry pays the credit leg only (zero return, no second `ClaimRefund`).
    function test_CreditPaused_RefundClaim_RealOnlyUnblockedMixedDelayedUntilUnpause() external {
        // Real-only participant: only `leveragedInterestPaid` is non-zero.
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        // Mixed participant: both ledgers non-zero (10 real + 5 credit).
        uAsset.mint(BOB, 10 ether);
        vm.prank(BOB);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(BOB);
        polend.leveragedGenesis(VERSE_ID, 10 ether, BOB);
        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        assertEq(credit.balanceOf(address(polend)), 5 ether, "credit escrowed");

        // Verse fails into the Refund terminal state, then the credit token is paused.
        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Refund), "refund");

        vm.prank(CREDIT_OWNER);
        credit.pause();

        // Real-only claim: the credit branch is skipped entirely, so the pause never bites.
        vm.prank(ALICE);
        uint256 aliceRefunded = polend.claimRefund(VERSE_ID, ALICE_REC);
        assertEq(aliceRefunded, 10 ether, "alice refund amount");
        assertEq(uAsset.balanceOf(ALICE_REC), 10 ether, "alice recipient uAsset while paused");

        // Mixed claim while paused: the real leg pays `to` normally; only the credit leg defers.
        vm.expectEmit(true, true, true, true);
        emit ClaimRefund(VERSE_ID, BOB, BOB_REC, 10 ether);
        vm.expectEmit(true, true, true, true);
        emit CreditRefundPending(VERSE_ID, BOB, 5 ether);
        vm.prank(BOB);
        uint256 bobRefunded = polend.claimRefund(VERSE_ID, BOB_REC);
        assertEq(bobRefunded, 10 ether, "bob refund amount is the real slice");
        assertEq(uAsset.balanceOf(BOB_REC), 10 ether, "mixed real leg paid while paused");
        assertEq(credit.balanceOf(BOB), 0, "mixed credit leg deferred");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to bob recipient");
        assertEq(uAsset.balanceOf(address(polend)), 0, "bob real escrow drained");
        assertEq(credit.balanceOf(address(polend)), 5 ether, "bob credit still escrowed");

        // Retry while still paused: credit leg only, re-emits pending, pays nothing twice.
        vm.expectEmit(true, true, true, true);
        emit CreditRefundPending(VERSE_ID, BOB, 5 ether);
        vm.prank(BOB);
        assertEq(polend.claimRefund(VERSE_ID, BOB_REC), 0, "paused retry refunds no real amount");
        assertEq(uAsset.balanceOf(BOB_REC), 10 ether, "real leg not paid twice");
        assertEq(credit.balanceOf(address(polend)), 5 ether, "credit still escrowed after retry");

        // Unpause releases the deferred credit leg: the retry pays credit only, with no second
        // `ClaimRefund` for the already-claimed real leg.
        vm.prank(CREDIT_OWNER);
        credit.unpause();

        vm.recordLogs();
        vm.prank(BOB);
        uint256 bobRetryRefunded = polend.claimRefund(VERSE_ID, BOB_REC);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 claimRefundSig = keccak256("ClaimRefund(uint256,address,address,uint256)");
        bytes32 creditRefundedSig = keccak256("CreditRefunded(uint256,address,address,uint256)");
        uint256 claimRefundCount;
        uint256 creditRefundedCount;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(polend)) continue;
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == claimRefundSig) ++claimRefundCount;
            else if (logs[i].topics[0] == creditRefundedSig) ++creditRefundedCount;
        }
        assertEq(bobRetryRefunded, 0, "retry returns no real amount");
        assertEq(claimRefundCount, 0, "no second ClaimRefund on credit retry");
        assertEq(creditRefundedCount, 1, "one CreditRefunded on retry");
        assertEq(uAsset.balanceOf(BOB_REC), 10 ether, "bob recipient uAsset unchanged by retry");
        assertEq(credit.balanceOf(BOB), 5 ether, "bob caller credit after retry");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to bob recipient");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow drained by retry");

        // Both legs claimed: a further call reverts InvalidClaim (double-claim guard preserved).
        vm.prank(BOB);
        vm.expectRevert(IPOLend.InvalidClaim.selector);
        polend.claimRefund(VERSE_ID, BOB_REC);
    }

    /// @dev Finalize skips the credit burn entirely for a real-only market (`totalCreditInterest == 0`
    ///      guards the `IGenesisCredit.burn` call), so a paused credit token cannot block a verse whose
    ///      participants never used credit: debt is minted, the real slice sweeps to treasury, and the
    ///      paused token is never called.
    function test_CreditPaused_RealOnlyMarket_FinalizesWithoutCreditBurn() external {
        // Second verse on the same uAsset: real-only participation, so the (shared) credit token is
        // resolved by the factory but never entered on this verse.
        uint256 verse2 = 2;
        launcher.setVerseUAsset(verse2, address(uAsset));
        vm.prank(address(launcher));
        polend.registerLendMarket(verse2);

        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(verse2, 10 ether, ALICE);
        assertEq(polend.getTotalCreditInterest(verse2), 0, "no credit on verse 2");

        vm.prank(CREDIT_OWNER);
        credit.pause();

        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        uint256 creditSupplyBefore = credit.totalSupply();

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(verse2);

        assertEq(
            uint256(polend.getLendMarket(verse2).state), uint256(IPOLend.MarketState.Locked), "real-only market locks"
        );
        assertEq(uAsset.balanceOf(address(launcher)), 100 ether, "debt minted to launcher");
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, 10 ether, "treasury real sweep");
        assertEq(credit.burnedAmount(), 0, "no credit burn attempted");
        assertEq(credit.totalSupply(), creditSupplyBefore, "credit supply unchanged");
    }

    // ===== Credit entry pinning (payer == user) and credit refund routing =====

    /// @dev The credit path is self-only: a payer funding another user's position reverts
    ///      `CreditPayerMismatch` with no ledger or escrow movement. The real-uAsset path keeps its
    ///      sponsor semantics (pinned unmodified in the mixed lifecycle tests above).
    function test_RevertWhen_LeveragedGenesisWithCreditPayerNotUser() external {
        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);

        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditPayerMismatch.selector, BOB, ALICE));
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, ALICE);

        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0, "no credit interest recorded");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 0, "no ledger credited to user");
        assertEq(credit.balanceOf(BOB), 5 ether, "payer credit balance unchanged");
        assertEq(credit.balanceOf(address(polend)), 0, "no credit escrowed");
    }

    /// @dev Revert precedence: `CreditPayerMismatch` fires before both the per-verse credit
    ///      sub-cap check and the launcher-stage state check, so a mismatched payer never
    ///      surfaces `CreditDebtCapExceeded` or `InvalidState`.
    function test_RevertWhen_CreditPayerMismatchPrecedesStateAndCap() external {
        launcher.setFlashGenesis(VERSE_ID, true);

        // Saturate the credit sub-cap with a self entry (defaults: debtCap 10_000 ether at
        // ratio 10000, interestRate 0.1e18 => max credit interest 1_000 ether).
        credit.mint(BOB, 1_000 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 1_000 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1_000 ether, BOB);
        assertEq(polend.getLeveragedDebtInfo(VERSE_ID).remainingAdditionalCreditInterest, 0, "credit sub-cap saturated");

        credit.mint(ALICE, 1);
        vm.prank(ALICE);
        credit.approve(address(polend), 1);

        // Dual fault 1: payer != user AND sub-cap exhausted — mismatch reported, not the cap error.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditPayerMismatch.selector, ALICE, BOB));
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, BOB);

        // Dual fault 2: payer != user AND verse advanced out of Genesis — mismatch reported,
        // not InvalidState.
        assertEq(uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Locked), "verse locked");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditPayerMismatch.selector, ALICE, BOB));
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, BOB);

        // Neither dual-fault call moved ledgers or escrow.
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 1_000 ether, "credit tally unchanged");
        assertEq(credit.balanceOf(ALICE), 1, "mismatched payer balance unchanged");
        assertEq(credit.balanceOf(address(polend)), 1_000 ether, "escrow unchanged");
    }

    /// @dev Mixed participant: the real leg pays the `to` argument while the credit leg always
    ///      returns to the caller, and each event carries its actual recipient.
    function test_ClaimRefund_CreditReturnsToSelfRealToArgument() external {
        uAsset.mint(BOB, 10 ether);
        vm.prank(BOB);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(BOB);
        polend.leveragedGenesis(VERSE_ID, 10 ether, BOB);

        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        vm.expectEmit(true, true, true, true);
        emit ClaimRefund(VERSE_ID, BOB, BOB_REC, 10 ether);
        vm.expectEmit(true, true, true, true);
        emit CreditRefunded(VERSE_ID, BOB, BOB, 5 ether);
        vm.prank(BOB);
        uint256 refunded = polend.claimRefund(VERSE_ID, BOB_REC);

        assertEq(refunded, 10 ether, "return value is the real slice");
        assertEq(uAsset.balanceOf(BOB_REC), 10 ether, "real leg paid to argument");
        assertEq(credit.balanceOf(BOB), 5 ether, "credit leg returned to caller");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to argument");
    }

    /// @dev Credit-only participant: `to` receives nothing; the full credit amount returns to the
    ///      caller and no `ClaimRefund` event fires (real leg skipped).
    function test_ClaimRefund_CreditOnlyReturnsToSelf() external {
        credit.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        vm.recordLogs();
        vm.prank(BOB);
        uint256 refunded = polend.claimRefund(VERSE_ID, BOB_REC);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 claimRefundSig = keccak256("ClaimRefund(uint256,address,address,uint256)");
        bytes32 creditRefundedSig = keccak256("CreditRefunded(uint256,address,address,uint256)");
        uint256 claimRefundCount;
        uint256 creditRefundedCount;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(polend)) continue;
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == claimRefundSig) ++claimRefundCount;
            else if (logs[i].topics[0] == creditRefundedSig) ++creditRefundedCount;
        }

        assertEq(refunded, 0, "no real amount refunded");
        assertEq(credit.balanceOf(BOB), 5 ether, "credit returned to caller");
        assertEq(credit.balanceOf(BOB_REC), 0, "no credit sent to argument");
        assertEq(claimRefundCount, 0, "no ClaimRefund event");
        assertEq(creditRefundedCount, 1, "one CreditRefunded event");
    }

    /// @dev Composition pin with the real GenesisCredit token: escrow-in and refund-out both pass
    ///      the sink gate (POLendUpgradeable is the registered sink), and the credit refund lands
    ///      back at the caller, not at the `to` argument.
    function test_RealGenesisCredit_EscrowAndRefundRoundTrip() external {
        MockGenesisCreditEndpoint endpoint = new MockGenesisCreditEndpoint();
        GenesisCredit realCredit = new GenesisCredit("RealCredit", "RC", address(endpoint), address(this));
        // Sink registration must precede the first mint (an empty sink set halts minting).
        realCredit.setCreditSink(address(polend), true);
        realCredit.setMintCap(address(this), type(uint256).max);

        MockGenesisCreditRegistry realFactory = new MockGenesisCreditRegistry();
        realFactory.setCreditOf(address(uAsset), address(realCredit));
        polend.setCreditFactory(address(realFactory));

        realCredit.mint(BOB, 5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);
        assertEq(realCredit.balanceOf(address(polend)), 5 ether, "real credit escrowed via sink gate");
        assertEq(realCredit.balanceOf(BOB), 0, "user credit escrowed");

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        vm.prank(BOB);
        uint256 refunded = polend.claimRefund(VERSE_ID, BOB_REC);
        assertEq(refunded, 0, "no real uAsset in round trip");
        assertEq(realCredit.balanceOf(BOB), 5 ether, "real credit returned to caller");
        assertEq(realCredit.balanceOf(BOB_REC), 0, "no real credit sent to argument");
        assertEq(realCredit.balanceOf(address(polend)), 0, "escrow drained");
    }

    /// @dev Sink-deregistration deferral with the real GenesisCredit token: once POLendUpgradeable
    ///      is deregistered as a credit sink (a dummy sink keeps the sink set non-empty), the
    ///      POLend -> caller credit transfer reverts the sink gate, so `claimRefund` pays the real
    ///      leg, emits `CreditRefundPending`, and leaves the credit escrowed. Re-registering
    ///      POLend as sink lets a second call pay the credit leg only.
    function test_RealGenesisCredit_ClaimRefundDefersCreditWhenPOLendDeregisteredSink() external {
        MockGenesisCreditEndpoint endpoint = new MockGenesisCreditEndpoint();
        GenesisCredit realCredit = new GenesisCredit("RealCredit", "RC", address(endpoint), address(this));
        realCredit.setCreditSink(address(polend), true);
        realCredit.setMintCap(address(this), type(uint256).max);

        MockGenesisCreditRegistry realFactory = new MockGenesisCreditRegistry();
        realFactory.setCreditOf(address(uAsset), address(realCredit));
        polend.setCreditFactory(address(realFactory));

        // Mixed participant: 10 ether real interest + 5 ether real-credit interest.
        uAsset.mint(BOB, 10 ether);
        vm.prank(BOB);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(BOB);
        polend.leveragedGenesis(VERSE_ID, 10 ether, BOB);

        realCredit.mint(BOB, 5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);
        assertEq(realCredit.balanceOf(address(polend)), 5 ether, "real credit escrowed via sink gate");

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        // Deregister POLend as sink (dummy sink registered first so the set stays non-empty):
        // the POLend -> BOB credit leg now fails the sink gate (neither side is a sink).
        realCredit.setCreditSink(DUMMY_SINK, true);
        realCredit.setCreditSink(address(polend), false);
        assertFalse(realCredit.isCreditSink(address(polend)), "polend deregistered as sink");
        assertEq(realCredit.creditSinkCount(), 1, "dummy sink keeps set non-empty");

        vm.expectEmit(true, true, true, true);
        emit ClaimRefund(VERSE_ID, BOB, BOB_REC, 10 ether);
        vm.expectEmit(true, true, true, true);
        emit CreditRefundPending(VERSE_ID, BOB, 5 ether);
        vm.prank(BOB);
        uint256 refunded = polend.claimRefund(VERSE_ID, BOB_REC);
        assertEq(refunded, 10 ether, "real leg paid despite deregistered sink");
        assertEq(uAsset.balanceOf(BOB_REC), 10 ether, "real leg paid to argument");
        assertEq(realCredit.balanceOf(BOB), 0, "credit leg deferred, caller not paid");
        assertEq(realCredit.balanceOf(address(polend)), 5 ether, "credit escrow intact while deregistered");

        // Re-register POLend as sink: the retry pays the credit leg only.
        realCredit.setCreditSink(address(polend), true);
        vm.recordLogs();
        vm.prank(BOB);
        uint256 retryRefunded = polend.claimRefund(VERSE_ID, BOB_REC);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 claimRefundSig = keccak256("ClaimRefund(uint256,address,address,uint256)");
        bytes32 creditRefundedSig = keccak256("CreditRefunded(uint256,address,address,uint256)");
        uint256 claimRefundCount;
        uint256 creditRefundedCount;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(polend)) continue;
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == claimRefundSig) ++claimRefundCount;
            else if (logs[i].topics[0] == creditRefundedSig) ++creditRefundedCount;
        }
        assertEq(retryRefunded, 0, "retry refunds no real amount");
        assertEq(claimRefundCount, 0, "no second ClaimRefund on credit retry");
        assertEq(creditRefundedCount, 1, "one CreditRefunded on retry");
        assertEq(realCredit.balanceOf(BOB), 5 ether, "credit paid to caller after re-registration");
        assertEq(realCredit.balanceOf(BOB_REC), 0, "no real credit sent to argument");
        assertEq(realCredit.balanceOf(address(polend)), 0, "credit escrow drained by retry");
    }

    // ===== Routed Credit entry, shared accounting, and trust boundaries =====

    /// @dev Deploy the real GenesisCredit fixture owned by this test, register only POLend as a
    ///      sink, configure its factory, and fund BOB. Tests set approval precision explicitly.
    function _deployRealCreditFixture(uint256 bobAmount) internal returns (GenesisCredit realCredit) {
        MockGenesisCreditEndpoint endpoint = new MockGenesisCreditEndpoint();
        realCredit = new GenesisCredit("RealCredit", "RC", address(endpoint), address(this));
        realCredit.setCreditSink(address(polend), true);
        realCredit.setMintCap(address(this), type(uint256).max);

        MockGenesisCreditRegistry realFactory = new MockGenesisCreditRegistry();
        realFactory.setCreditOf(address(uAsset), address(realCredit));
        polend.setCreditFactory(address(realFactory));

        if (bobAmount != 0) realCredit.mint(BOB, bobAmount);
    }

    function _assertNoCreditAccounting(GenesisCredit realCredit, uint256 expectedAllowance) internal view {
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0, "routed failure records no credit interest");
        assertEq(polend.totalInterestPaid(VERSE_ID, BOB), 0, "routed failure records no user interest");
        assertEq(realCredit.balanceOf(BOB), 5 ether, "routed failure leaves user balance");
        assertEq(realCredit.balanceOf(address(polend)), 0, "routed failure leaves POLend escrow empty");
        assertEq(realCredit.allowance(BOB, address(polend)), expectedAllowance, "routed failure leaves allowance");
    }

    function test_CreditRouter_Admin() external {
        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        _deployRealCreditFixture(0);

        assertEq(routed.creditRouter(), address(0), "routed entry starts disabled");

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", ALICE));
        routed.setCreditRouter(CREDIT_ROUTER);

        vm.expectEmit(true, true, false, true, address(polend));
        emit CreditRouterChanged(address(0), CREDIT_ROUTER);
        routed.setCreditRouter(CREDIT_ROUTER);
        assertEq(routed.creditRouter(), CREDIT_ROUTER, "owner can enable the router");
    }

    function test_CreditRouter_OnlyCurrentRouter() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        assertEq(routed.creditRouter(), address(0), "initially disabled");

        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 5 ether);

        routed.setCreditRouter(CREDIT_ROUTER);
        vm.prank(STRANGER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 5 ether);

        routed.setCreditRouter(ROTATED_ROUTER);
        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 5 ether);

        routed.setCreditRouter(address(0));
        vm.prank(ROTATED_ROUTER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 5 ether);
    }

    function test_CreditRouter_EscrowsForCaller() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);

        vm.expectEmit(true, true, true, true, address(polend));
        emit LeveragedGenesisWithCredit(VERSE_ID, BOB, BOB, 5 ether);
        vm.prank(CREDIT_ROUTER);
        uint256 borrowed = routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);

        assertEq(borrowed, 50 ether, "debt derives from the routed credit");
        assertEq(polend.totalInterestPaid(VERSE_ID, BOB), 5 ether, "interest is credited to the user");
        assertEq(realCredit.balanceOf(address(polend)), 5 ether, "POLend escrows the user's credit");
        assertEq(realCredit.balanceOf(CREDIT_ROUTER), 0, "router never holds credit");
    }

    function test_CreditRouter_PauseAndRevoke() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);

        polend.pause();
        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(bytes4(keccak256("EnforcedPause()")));
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 0, address(0));
        polend.unpause();

        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(IPOLend.ZeroInput.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 0, BOB);

        routed.setCreditRouter(address(0));
        assertEq(routed.creditRouter(), address(0), "router revoked");

        vm.prank(BOB);
        assertEq(polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB), 50 ether, "direct entry still works");
        assertEq(realCredit.balanceOf(address(polend)), 5 ether, "direct escrow still succeeds");
    }

    function test_CreditRouter_DirectParity() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);

        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 2 ether, BOB);

        // The market cache must survive factory replacement after the first direct credit entry.
        MockGenesisCreditRegistry switchedFactory = new MockGenesisCreditRegistry();
        polend.setCreditFactory(address(switchedFactory));
        vm.prank(CREDIT_ROUTER);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 3 ether, BOB);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(market.creditToken, address(realCredit), "cached credit token survives factory switch");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 5 ether, "direct and routed entries share the ledger");

        // Total debt capacity still has headroom, but the credit sub-cap is saturated.
        polend.setCreditDebtCapRatio(50);
        assertGt(polend.getLeveragedDebtInfo(VERSE_ID).remainingAdditionalInterest, 1, "total cap remains open");
        realCredit.mint(BOB, 1);
        vm.prank(BOB);
        realCredit.approve(address(polend), 1);
        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 1, BOB);
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 5 ether, "sub-cap failure leaves accounting unchanged");
    }

    function test_CreditRouter_PausedBlocksWithoutAccounting() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);
        polend.pause();

        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(bytes4(keccak256("EnforcedPause()")));
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 5 ether);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "no market cache mutation while paused");
    }

    function test_CreditRouter_InsufficientAllowance() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 4 ether);

        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);

        vm.prank(CREDIT_ROUTER);
        vm.expectRevert();
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);
        _assertNoCreditAccounting(realCredit, 4 ether);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "failed pull leaves cache unchanged");
    }

    function test_CreditRouter_RemovedSink() external {
        GenesisCredit realCredit = _deployRealCreditFixture(5 ether);
        vm.prank(BOB);
        realCredit.approve(address(polend), 5 ether);
        ICreditRouterProbe routed = ICreditRouterProbe(address(polend));
        routed.setCreditRouter(CREDIT_ROUTER);

        realCredit.setCreditSink(address(polend), false);
        vm.prank(CREDIT_ROUTER);
        vm.expectRevert(abi.encodeWithSignature("NonSinkTransfer(address,address)", BOB, address(polend)));
        routed.leveragedGenesisWithCreditFor(VERSE_ID, 5 ether, BOB);

        _assertNoCreditAccounting(realCredit, 5 ether);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "failed sink transfer leaves cache unchanged");
    }
}
