// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {
    MintableToken,
    BurnableMockERC20,
    HookedBurnableMockERC20,
    ReentrantClaimMockERC20
} from "../mocks/polend/POLendMocks.sol";
import {MockPOL} from "../mocks/polend/MockPOL.sol";
import {MockGenesisCredit} from "../mocks/credit/MockGenesisCredit.sol";
import {POLendStorageHelper} from "../mocks/polend/POLendStorageHelper.sol";
import {MockLauncherForPOLend, MockSplitterForPOLend} from "../mocks/polend/POLendTestMocks.sol";

contract POLendTest is Test, POLendStorageHelper {
    uint256 internal constant VERSE_ID = 1;
    uint256 internal constant OTHER_VERSE_ID = 2;
    uint256 internal constant MAX_SETTLEMENT_DUST = 1e9;
    uint256 internal constant MAX_LEVERAGED_DEBT_FACTOR = uint256(type(uint128).max) * 1e18;
    bytes4 internal constant INVALID_INITIALIZATION_SELECTOR = bytes4(keccak256("InvalidInitialization()"));
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCAFE);

    event ProtocolTreasuryChanged(address indexed oldTreasury, address indexed newTreasury);
    event DefaultInterestRateChanged(uint256 oldRate, uint256 newRate);
    event LeveragedDebtFactorChanged(uint256 oldFactor, uint256 newFactor);
    event CreditDebtCapRatioChanged(uint256 oldRatio, uint256 newRatio);
    event LeveragedGenesis(
        uint256 indexed verseId, address indexed payer, address indexed user, uint256 interestAmount
    );
    event PreRedeemPTFee(
        uint256 indexed verseId, address indexed uAsset, uint256 ptAmount, uint256 uAssetBacking, address mintTo
    );
    event SettlementDustReserveConfigured(address indexed uAsset, uint128 oldMaxReserve, uint128 newMaxReserve);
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
    event LeveragedGenesisWithCredit(
        uint256 indexed verseId, address indexed payer, address indexed user, uint256 creditAmount
    );
    event CreditBurned(uint256 indexed verseId, address indexed uAsset, uint256 totalCreditInterest);
    event LendMarketRegistered(uint256 indexed verseId, address indexed uAsset, uint256 interestRate);
    event MarketRefundable(uint256 indexed verseId);
    event LeveragedGenesisFinalized(
        uint256 indexed verseId, address indexed uAsset, uint256 debt, uint256 realInterestSwept, uint256 creditBurned
    );
    event LeveragedYTRecorded(uint256 indexed verseId, address indexed yt, uint256 totalLeveragedYT);
    event ClaimRefund(uint256 indexed verseId, address indexed user, address indexed to, uint256 refundedAmount);
    event CreditRefunded(uint256 indexed verseId, address indexed user, address indexed to, uint256 amount);
    event ClaimLeveragedYT(uint256 indexed verseId, address indexed user, address indexed to, uint256 amount);
    event ClaimResidual(
        uint256 indexed verseId, address indexed user, address indexed to, uint256 uAssetAmount, uint256 memecoinAmount
    );

    BurnableMockERC20 internal uAsset;
    BurnableMockERC20 internal otherUAsset;
    MintableToken internal yt;
    MintableToken internal pt;
    MockERC20 internal memecoin;
    MockPOL internal pol;
    MockLauncherForPOLend internal launcher;
    MockSplitterForPOLend internal splitter;
    POLendUpgradeable internal polend;

    function setUp() external {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        otherUAsset = new BurnableMockERC20("OTHER", "OTHER");
        yt = new MintableToken("YT", "YT");
        pt = new MintableToken("PT", "PT");
        memecoin = new MockERC20("MEME", "MEME", 18);
        pol = new MockPOL(address(memecoin));
        launcher = new MockLauncherForPOLend();
        splitter = new MockSplitterForPOLend();
        splitter.setTokens(address(pt), address(yt));
        splitter.setSplitInfo(address(pol), address(memecoin), address(uAsset));

        polend = _deployPOLend(1e17, 10e18, address(this), address(launcher), address(splitter));
        uAsset.mint(address(this), 10_000 ether);
        otherUAsset.mint(address(this), 10_000 ether);
        uAsset.approve(address(polend), type(uint256).max);
        otherUAsset.approve(address(polend), type(uint256).max);

        launcher.setGenesisFunds(VERSE_ID, 1_000 ether);
        launcher.setGenesisFunds(OTHER_VERSE_ID, 1_000 ether);
        launcher.setVerseUAsset(VERSE_ID, address(uAsset));
        launcher.setVerseUAsset(OTHER_VERSE_ID, address(otherUAsset));
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        launcher.setFundMetaData(address(otherUAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        polend.setMaxSettlementDustReserve(address(otherUAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_ID);
        vm.prank(address(launcher));
        polend.registerLendMarket(OTHER_VERSE_ID);
    }

    function _deployPOLend(
        uint256 interestRate,
        uint256 leveragedDebtFactor,
        address treasury,
        address launcher_,
        address splitter_
    ) internal returns (POLendUpgradeable deployed) {
        POLendUpgradeable implementation = new POLendUpgradeable();
        return _deployPOLendWithImplementation(
            implementation, interestRate, leveragedDebtFactor, treasury, launcher_, splitter_
        );
    }

    function _deployPOLendWithImplementation(
        POLendUpgradeable implementation,
        uint256 interestRate,
        uint256 leveragedDebtFactor,
        address treasury,
        address launcher_,
        address splitter_
    ) internal returns (POLendUpgradeable deployed) {
        return _deployPOLendWithRatio(
            implementation, interestRate, leveragedDebtFactor, treasury, launcher_, splitter_, 10000
        );
    }

    function _deployPOLendWithRatio(
        POLendUpgradeable implementation,
        uint256 interestRate,
        uint256 leveragedDebtFactor,
        address treasury,
        address launcher_,
        address splitter_,
        uint256 creditDebtCapRatio_
    ) internal returns (POLendUpgradeable deployed) {
        bytes memory data = abi.encodeCall(
            POLendUpgradeable.initialize,
            (address(this), interestRate, leveragedDebtFactor, treasury, launcher_, splitter_, creditDebtCapRatio_)
        );
        return POLendUpgradeable(address(new ERC1967Proxy(address(implementation), data)));
    }

    function _fundDustReserveFromAlice(uint256 amount) internal {
        uAsset.mint(ALICE, amount);
        vm.prank(ALICE);
        uAsset.approve(address(polend), amount);
        vm.prank(ALICE);
        polend.fundSettlementDustReserve(address(uAsset), amount);
    }

    function testInitialize_RevertsWhenInterestRateZeroOrAboveOne() external {
        POLendUpgradeable implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.ZeroInput.selector);
        _deployPOLendWithImplementation(implementation, 0, 10e18, address(this), address(launcher), address(splitter));

        implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        _deployPOLendWithImplementation(
            implementation, 1e18 + 1, 10e18, address(this), address(launcher), address(splitter)
        );

        implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.ZeroInput.selector);
        _deployPOLendWithImplementation(implementation, 1e18, 0, address(this), address(launcher), address(splitter));

        implementation = new POLendUpgradeable();

        POLendUpgradeable deployed = _deployPOLendWithImplementation(
            implementation, 1e18, MAX_LEVERAGED_DEBT_FACTOR, address(this), address(launcher), address(splitter)
        );
        assertEq(deployed.leveragedDebtFactor(), MAX_LEVERAGED_DEBT_FACTOR, "max factor stored");
    }

    function testInitialize_RevertsWhenLeveragedDebtFactorExceedsMax() external {
        POLendUpgradeable implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        _deployPOLendWithImplementation(
            implementation, 1e18, MAX_LEVERAGED_DEBT_FACTOR + 1, address(this), address(launcher), address(splitter)
        );
    }

    function testInitialize_RevertsWhenRequiredAddressesAreZero() external {
        POLendUpgradeable implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.ZeroInput.selector);
        _deployPOLendWithImplementation(implementation, 1e17, 10e18, address(0), address(launcher), address(splitter));

        implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.ZeroInput.selector);
        _deployPOLendWithImplementation(implementation, 1e17, 10e18, address(this), address(0), address(splitter));

        implementation = new POLendUpgradeable();

        vm.expectRevert(IPOLend.ZeroInput.selector);
        _deployPOLendWithImplementation(implementation, 1e17, 10e18, address(this), address(launcher), address(0));
    }

    function testImplementationInitializerIsDisabled() external {
        POLendUpgradeable implementation = new POLendUpgradeable();

        vm.expectRevert(INVALID_INITIALIZATION_SELECTOR);
        implementation.initialize(
            address(this), 1e17, 10e18, address(this), address(launcher), address(splitter), 10000
        );
    }

    function testSetMaxSettlementDustReserve_ConfiguresGlobalState() external {
        BurnableMockERC20 extraUAsset = new BurnableMockERC20("EXTRA", "EXTRA");

        vm.expectEmit(true, false, false, true);
        emit SettlementDustReserveConfigured(address(extraUAsset), 0, uint128(MAX_SETTLEMENT_DUST));
        polend.setMaxSettlementDustReserve(address(extraUAsset), uint128(MAX_SETTLEMENT_DUST));

        (uint128 reserve, uint128 maxReserve) = polend.settlementDustStates(address(extraUAsset));
        assertEq(reserve, 0, "reserve");
        assertEq(maxReserve, uint128(MAX_SETTLEMENT_DUST), "max reserve");
    }

    function testSetMaxSettlementDustReserve_RevertsWhenLoweringBelowReserve() external {
        _fundDustReserveFromAlice(MAX_SETTLEMENT_DUST);

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST - 1));
    }

    function testRegisterLendMarket_RevertsWhenSettlementDustReserveUnconfigured() external {
        POLendUpgradeable localPolend = _deployPOLend(1e17, 10e18, address(this), address(launcher), address(splitter));
        uint256 verseId = 98;
        launcher.setVerseUAsset(verseId, address(uAsset));

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
    }

    function testLeveragedGenesis_AccumulatesInterestAndDebt() external {
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        uint256 borrowed = polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);
        assertEq(borrowed, 100 ether, "borrowed");

        uint256 interestPaid = polend.totalInterestPaid(VERSE_ID, ALICE);
        assertEq(interestPaid, 10 ether, "interest");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 100 ether, "debt");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 100 ether, "total debt");
    }

    function testLeveragedGenesis_EmitsLeveragedGenesis() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.expectEmit(true, true, true, true);
        emit LeveragedGenesis(VERSE_ID, ALICE, ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);
    }

    function testLeveragedGenesis_ReentrantTransferKeepsAccumulatedInterest() external {
        HookedBurnableMockERC20 hookedUAsset = new HookedBurnableMockERC20("HOOK", "HOOK");
        polend.setMaxSettlementDustReserve(address(hookedUAsset), uint128(MAX_SETTLEMENT_DUST));
        hookedUAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        hookedUAsset.approve(address(polend), 10 ether);

        launcher.setVerseUAsset(VERSE_ID, address(hookedUAsset));
        launcher.setFundMetaData(address(hookedUAsset), 1_000 ether, 1);
        seedMarketUAssetForTest(address(polend), VERSE_ID, address(hookedUAsset));
        hookedUAsset.enableLeveragedGenesisReentry(address(polend), VERSE_ID, 5 ether);

        vm.prank(ALICE);
        uint256 borrowed = polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        assertEq(borrowed, 100 ether, "borrowed");
        assertEq(hookedUAsset.balanceOf(address(polend)), 15 ether, "transferred");
        assertEq(polend.totalInterestPaid(VERSE_ID, ALICE), 10 ether, "interest");
        assertEq(polend.totalInterestPaid(VERSE_ID, address(hookedUAsset)), 5 ether, "reentry interest");
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 15 ether, "total interest");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 150 ether, "total debt");
    }

    function testLeveragedGenesis_UsesFullPrecisionDebtMathForLargeInterest() external {
        uint256 largeInterest = uint256(type(uint128).max) / 2;
        uint256 verseId = 101;
        POLendUpgradeable localPolend = _deployPOLend(1e18, 1e18, address(this), address(launcher), address(splitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), largeInterest, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        uAsset.mint(ALICE, largeInterest);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), largeInterest);

        vm.prank(ALICE);
        uint256 borrowed = localPolend.leveragedGenesis(verseId, largeInterest, ALICE);

        assertEq(borrowed, largeInterest, "borrowed");
        assertEq(localPolend.getUserLeveragedDebt(verseId, ALICE), largeInterest, "user debt");
        assertEq(localPolend.getTotalLeveragedDebt(verseId), largeInterest, "total debt");
    }

    function testLeveragedGenesis_RevertsOutsideLauncherGenesisWithoutStateOrTransfer() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Locked);
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uAsset.balanceOf(address(polend)), 0, "no transfer");
        assertEq(market.totalLeveragedInterest, 0, "interest unchanged");
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.None), "state unchanged");
        assertEq(polend.totalInterestPaid(VERSE_ID, ALICE), 0, "position unchanged");
    }

    function testLeveragedGenesis_UsesMinTotalFundForDebtCapWhenNormalFundsAreZero() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        launcher.setGenesisFunds(VERSE_ID, 0);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        uAsset.mint(ALICE, 1_001 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 1_001 ether);

        vm.prank(ALICE);
        assertEq(polend.leveragedGenesis(VERSE_ID, 1_000 ether, ALICE), 10_000 ether, "within cap");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        polend.leveragedGenesis(VERSE_ID, 1 ether, ALICE);
    }

    function testMarketUAsset_ReturnsBoundUAsset() external {
        assertEq(polend.marketUAsset(VERSE_ID), address(uAsset));
    }

    /// @notice The leveraged ledger is keyed by `user`, not by the payer: a payer distinct from
    ///         `user` funds the interest, the position accrues to `user`, and the payer keeps no
    ///         ledger entry and receives no uAsset.
    function testLeveragedGenesis_CreditsUserWhenPayerDiffers() external {
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        uint256 borrowed = polend.leveragedGenesis(VERSE_ID, 10 ether, BOB);

        assertEq(borrowed, 100 ether, "borrowed");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, BOB), 100 ether, "ledger keyed by user");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 0, "payer carries no ledger");
        assertEq(uAsset.balanceOf(ALICE), 0, "interest pulled from payer");
        assertEq(uAsset.balanceOf(BOB), 0, "user receives no funds at entry");
    }

    function testLeveragedGenesis_RevertsWhenUserZero() external {
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.leveragedGenesis(VERSE_ID, 10 ether, address(0));
    }

    // --- leveragedGenesisWithCredit ---

    /// @dev Stand up a fresh credit token, bind the (uAsset -> credit) pair in POLend, fund
    ///      `user` with `amount`, and approve POLendUpgradeable.
    function _setupCreditPath(address user, uint256 amount) internal returns (BurnableMockERC20 credit) {
        credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));
        credit.mint(user, amount);
        vm.prank(user);
        credit.approve(address(polend), amount);
    }

    function test_LeveragedGenesisWithCredit_TransfersCreditAndAccumulates() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 10 ether);

        vm.expectEmit(true, true, true, true);
        emit LeveragedGenesisWithCredit(VERSE_ID, ALICE, ALICE, 10 ether);
        vm.prank(ALICE);
        uint256 borrowed = polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);

        assertEq(borrowed, 100 ether, "borrowed");
        assertEq(credit.balanceOf(address(polend)), 10 ether, "polend escrows credit");
        assertEq(credit.balanceOf(ALICE), 0, "user credit consumed");

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(market.totalLeveragedInterest, 10 ether, "aggregate interest");
        assertEq(market.totalCreditInterest, 10 ether, "credit interest tally");
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.Genesis), "state genesis");
        // Aggregate debt view sees real + credit interest converted through the same rate.
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 100 ether, "user debt");
    }

    function test_RevertWhen_NoCreditForUAsset() external {
        // No credit token is bound for `uAsset` => creditOf returns address(0).
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.NoCreditForUAsset.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
    }

    function test_RevertWhen_LeveragedGenesisWithCredit_ZeroAmount() external {
        _setupCreditPath(ALICE, 0);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 0, ALICE);
    }

    /// @notice Credit entry is self-only: a payer distinct from `user` reverts
    ///         `CreditPayerMismatch` and no credit ledger is accrued to anyone.
    function test_RevertWhen_LeveragedGenesisWithCreditPayerDiffers() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 5 ether);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditPayerMismatch.selector, ALICE, BOB));
        polend.leveragedGenesisWithCredit(VERSE_ID, 5 ether, BOB);

        assertEq(polend.getUserLeveragedDebt(VERSE_ID, BOB), 0, "no credit ledger keyed by user");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 0, "payer carries no credit ledger");
        assertEq(credit.balanceOf(address(polend)), 0, "no credit escrowed from payer");
        assertEq(credit.balanceOf(ALICE), 5 ether, "payer credit balance unchanged");
    }

    function testLeveragedGenesisWithCredit_RevertsWhenUserZero() external {
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, address(0));
    }

    function test_RevertWhen_LeveragedGenesisWithCredit_NotGenesisStage() external {
        _setupCreditPath(ALICE, 10 ether);
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Locked);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
    }

    /// @dev GenesisCredit is fixed at 18 decimals, so setCredit rejects both 6-dec uAssets and
    ///      6-dec credit tokens at the binding boundary with `CreditDecimalsMismatch`.
    function test_RevertWhen_SetCredit_DecimalsMismatch() external {
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");

        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(6), uint8(18)));
        polend.setCredit(address(usdc), address(credit));

        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(18), uint8(6)));
        polend.setCredit(address(uAsset), address(usdc));

        assertEq(polend.creditOf(address(usdc)), address(0), "failed bind leaves uAsset unmapped");
        assertEq(polend.creditOf(address(uAsset)), address(0), "failed bind leaves canonical uAsset unmapped");
    }

    function test_RevertWhen_CreditEntryAfterUnbind_NoCreditForUAsset() external {
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));
        polend.setCredit(address(uAsset), address(0));

        assertEq(polend.creditOf(address(uAsset)), address(0), "unbound mapping");
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.NoCreditForUAsset.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
    }

    function test_RevertWhen_SetCredit_BindsUAssetAsCredit() external {
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.setCredit(address(uAsset), address(uAsset));
        assertEq(polend.creditOf(address(uAsset)), address(0), "self-binding rejected");
    }

    function test_RevertWhen_SetCredit_CodelessCreditAddress() external {
        vm.expectRevert();
        polend.setCredit(address(uAsset), address(0xE0A));
        assertEq(polend.creditOf(address(uAsset)), address(0), "codeless credit rejected");
    }

    function test_RevertWhen_SetCredit_Plain18DecimalsErc20() external {
        MintableToken plain = new MintableToken("PLAIN", "PLAIN");
        vm.expectRevert();
        polend.setCredit(address(uAsset), address(plain));
        assertEq(polend.creditOf(address(uAsset)), address(0), "non-credit ERC20 rejected");
    }

    function test_SetCredit_AcceptsCapAboveMinted() external {
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        credit.setMintCap(address(polend), 100 ether);
        credit.setMinted(address(polend), 40 ether);
        assertEq(credit.remainingMintCap(address(polend)), 60 ether, "saturated remaining is cap minus minted");

        polend.setCredit(address(uAsset), address(credit));
        assertEq(polend.creditOf(address(uAsset)), address(credit), "cap above minted binds");
    }

    function test_SetCredit_AcceptsCapBelowMintedSaturatingZero() external {
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        credit.setMintCap(address(polend), 20 ether);
        credit.setMinted(address(polend), 40 ether);
        assertEq(credit.remainingMintCap(address(polend)), 0, "saturated remaining floors at zero");

        polend.setCredit(address(uAsset), address(credit));
        assertEq(polend.creditOf(address(uAsset)), address(credit), "cap below minted binds at zero remaining");
    }

    function test_RevertWhen_SetCredit_RemainingMintCapInconsistent() external {
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        credit.setMintCap(address(polend), 100 ether);
        credit.setMinted(address(polend), 40 ether);
        credit.setRemainingMintCapOverride(address(polend), 61 ether);

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.setCredit(address(uAsset), address(credit));
        assertEq(polend.creditOf(address(uAsset)), address(0), "inconsistent probe leaves mapping unset");
    }

    /// @dev The owner-mutable binding can drift to a non-18-decimal token after setCredit; the
    ///      first credit entry for a cold market must still reject it before caching.
    function test_RevertWhen_ColdCreditEntry_DecimalsMismatchAfterBind() external {
        MutableDecimalsGenesisCredit credit = new MutableDecimalsGenesisCredit();
        polend.setCredit(address(uAsset), address(credit));
        credit.setDecimals(6);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(18), uint8(6)));
        polend.leveragedGenesisWithCredit(VERSE_ID, 1 ether, ALICE);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "cold direct entry leaves cache unset");
    }

    function test_RevertWhen_ColdRoutedCreditEntry_DecimalsMismatchAfterBind() external {
        address creditRouter_ = address(0xC0DE);
        MutableDecimalsGenesisCredit credit = new MutableDecimalsGenesisCredit();
        polend.setCredit(address(uAsset), address(credit));
        polend.setCreditRouter(creditRouter_);
        credit.setDecimals(6);

        vm.prank(creditRouter_);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(18), uint8(6)));
        polend.leveragedGenesisWithCreditFor(VERSE_ID, 1 ether, BOB);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "cold routed entry leaves cache unset");
    }

    function test_RevertWhen_LeveragedGenesisWithCredit_UAssetDecimalsDriftsToNon18() external {
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));
        vm.mockCall(address(uAsset), abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(6), uint8(18)));
        polend.leveragedGenesisWithCredit(VERSE_ID, 1 ether, ALICE);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "cold direct entry leaves cache unset");
    }

    function test_RevertWhen_LeveragedGenesisWithCreditFor_UAssetDecimalsDriftsToNon18() external {
        address creditRouter_ = address(0xC0DE);
        MockGenesisCredit credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));
        polend.setCreditRouter(creditRouter_);
        vm.mockCall(address(uAsset), abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));

        vm.prank(creditRouter_);
        vm.expectRevert(abi.encodeWithSelector(IPOLend.CreditDecimalsMismatch.selector, uint8(6), uint8(18)));
        polend.leveragedGenesisWithCreditFor(VERSE_ID, 1 ether, BOB);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "cold routed entry leaves cache unset");
    }

    function test_LeveragedGenesisWithCredit_RespectsDebtCap() external {
        // Configure tight debt cap: interestRate=1e18, factor=2e18, minTotalFund=100 → cap=200 debt.
        uint256 verseId = 250;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 100, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 201);
        vm.prank(ALICE);
        credit.approve(address(localPolend), 201);

        // 200 credit interest => previewDebt = 200 == cap, accepted.
        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 200, ALICE);

        // 1 more credit => previewDebt = 201 > 200 => DebtCapExceeded.
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);
    }

    function test_LeveragedGenesisWithCredit_RevertsWhenAggregateTotalGenesisFundsWouldExceedSupportedMaximum()
        external
    {
        // normalFunds at the uint128 ceiling => aggregate genesis cap = 0. With
        // actualNormalFunds == MAX the strict-`>` normalFunds guard in _checkLeverageCaps
        // is false, and the huge capBase keeps the _debtCap check out of reach, so any
        // credit debt hits only the MAX_SUPPORTED aggregate guard
        // => InvalidConfig (not DebtCapExceeded).
        // Mirrors the real-uAsset aggregate case (testLeveragedGenesis_...Aggregate...).
        uint256 verseId = 251;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, type(uint128).max);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 1);
        vm.prank(ALICE);
        credit.approve(address(localPolend), 1);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);
    }

    function test_LeveragedGenesisWithCredit_RevertsWhenCumulativeAggregateTotalGenesisFundsWouldExceedSupportedMaximum()
        external
    {
        // normalFunds = MAX - 10 => aggregate genesis cap = 10. capBase = max(1,
        // MAX-10) is huge, so the _debtCap check in _checkLeverageCaps never binds; the
        // MAX_SUPPORTED aggregate guard is the sole gate. First credit(10) fits exactly
        // (previewDebt == cap); a further credit(1) pushes cumulative debt to 11 > 10
        // => InvalidConfig.
        // Mirrors the real-uAsset cumulative case (testLeveragedGenesis_...Cumulative...).
        uint256 verseId = 252;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, uint256(type(uint128).max) - 10);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 11);
        vm.prank(ALICE);
        credit.approve(address(localPolend), 11);

        // First credit(10): previewDebt 10 == aggregate cap 10, accepted.
        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 10, ALICE);

        // Second credit(1): cumulative previewDebt 11 > aggregate cap 10 => InvalidConfig.
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);
    }

    function test_LeveragedGenesisWithCredit_MixedWithRealGenesis() external {
        // Real leveraged genesis first.
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        // Then credit-funded leveraged genesis for the same verse & user.
        BurnableMockERC20 credit = _setupCreditPath(BOB, 4 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 4 ether, BOB);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(market.totalLeveragedInterest, 14 ether, "aggregate interest");
        assertEq(market.totalCreditInterest, 4 ether, "credit-only tally");
        assertEq(uAsset.balanceOf(address(polend)), 10 ether, "uAsset escrow unchanged");
        assertEq(credit.balanceOf(address(polend)), 4 ether, "credit escrow");
        assertEq(polend.totalInterestPaid(VERSE_ID, ALICE), 10 ether, "alice real interest");
        // Getter now returns the view-layer aggregate (real + credit): BOB has 0 real + 4e18 credit.
        assertEq(polend.totalInterestPaid(VERSE_ID, BOB), 4 ether, "bob combined real+credit interest");
        // BOB's debt comes from credit ledger only; aggregate user debt view sums both ledgers.
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, BOB), 40 ether, "bob debt via credit");
        assertEq(polend.getUserLeveragedDebt(VERSE_ID, ALICE), 100 ether, "alice debt via real");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 140 ether, "total debt aggregates");
    }

    function testRegisterLendMarket_TargetABIReadsUAssetAndDoesNotInitializeTokens() external {
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e17, 10e18, address(this), address(launcher), address(localSplitter));
        uint256 verseId = 99;
        launcher.setVerseUAsset(verseId, address(uAsset));
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));

        vm.expectEmit(true, true, false, true);
        emit LendMarketRegistered(verseId, address(uAsset), 1e17);
        vm.prank(address(launcher));
        (bool success,) = address(localPolend).call(abi.encodeWithSignature("registerLendMarket(uint256)", verseId));

        assertTrue(success, "one-arg register");
        IPOLend.LendMarket memory market = localPolend.getLendMarket(verseId);
        assertEq(market.uAsset, address(uAsset), "uAsset from launcher");
        assertEq(localSplitter.deployTokensCallCount(), 0, "no deployTokens during register");
        assertEq(localSplitter.initializeVerseCallCount(), 0, "no initializeVerse during register");
    }

    function testRegisterLendMarket_RevertsOnDuplicateVerse() external {
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e17, 10e18, address(this), address(launcher), address(localSplitter));
        uint256 verseId = 100;
        launcher.setVerseUAsset(verseId, address(uAsset));
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));

        vm.startPrank(address(launcher));
        (bool first,) = address(localPolend).call(abi.encodeWithSignature("registerLendMarket(uint256)", verseId));
        (bool second,) = address(localPolend).call(abi.encodeWithSignature("registerLendMarket(uint256)", verseId));
        vm.stopPrank();

        assertTrue(first, "first register");
        assertFalse(second, "duplicate register");
    }

    function testRegisterLendMarket_TreatsExistingUAssetAsRegisteredWhenRateIsZero() external {
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e17, 10e18, address(this), address(launcher), address(localSplitter));
        uint256 verseId = 101;
        launcher.setVerseUAsset(verseId, address(uAsset));
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        seedMarketUAssetForTest(address(localPolend), verseId, address(uAsset));

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.InvalidState.selector);
        localPolend.registerLendMarket(verseId);
    }

    function testRegisterLendMarket_RevertsWhenLauncherReturnsZeroUAsset() external {
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e17, 10e18, address(this), address(launcher), address(localSplitter));
        uint256 verseId = 102;

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.ZeroInput.selector);
        localPolend.registerLendMarket(verseId);
    }

    function testSetDefaultInterestRate_RevertsWhenDebtFactorAndRateCannotReachThreshold() external {
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 1e18, address(this), address(launcher), address(localSplitter));

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.setDefaultInterestRate(1);

        assertEq(localPolend.defaultInterestRate(), 1e18, "rate unchanged");
    }

    function testDebtCapacityAndLeveragedGenesis_DoNotPanicAtLargeFactorAndLargeFundBase() external {
        uint256 largeFactor = 2e18;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, largeFactor, address(this), address(launcher), address(localSplitter));
        uint256 verseId = 103;
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), type(uint128).max, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);

        assertEq(info.totalLeveragedInterest, 0, "interest");
        assertEq(info.debtCap, type(uint128).max, "debt cap clamped by aggregate cap");
        assertGt(info.remainingAdditionalInterest, 0, "remaining");
    }

    function testDebtCapacity_SaturatedDebtCapDoesNotReportUnreachableRemainingInterest() external {
        uint256 verseId = 107;
        uint256 rate = 5e17;
        uint256 largeFactor = MAX_LEVERAGED_DEBT_FACTOR;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(rate, largeFactor, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), type(uint128).max, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);
        uint256 clampedDebtCap = type(uint128).max;
        uint256 expectedMaxTotalInterest = Math.mulDiv(clampedDebtCap + 1, rate, 1e18, Math.Rounding.Ceil) - 1;

        assertEq(info.debtCap, type(uint128).max, "debt cap clamped by aggregate cap");
        assertEq(info.remainingAdditionalInterest, expectedMaxTotalInterest, "bounded remaining interest");
    }

    function testLeveragedGenesis_RevertsWhenAggregateTotalGenesisFundsWouldExceedSupportedMaximum() external {
        uint256 verseId = 108;
        uint256 rate = 1e18;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(rate, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, type(uint128).max);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        uAsset.mint(ALICE, 1);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), 1);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesis(verseId, 1, ALICE);
    }

    function testLeveragedGenesis_RevertsWhenCumulativeAggregateTotalGenesisFundsWouldExceedSupportedMaximum()
        external
    {
        uint256 verseId = 109;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, uint256(type(uint128).max) - 10);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        uAsset.mint(ALICE, 11);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), 11);

        vm.prank(ALICE);
        assertEq(localPolend.leveragedGenesis(verseId, 10, ALICE), 10, "first debt");
        assertEq(localPolend.getTotalLeveragedDebt(verseId), 10, "total debt");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesis(verseId, 1, ALICE);
    }

    /// @notice Verifies leveragedGenesis reverts with DebtCapExceeded when interest pushes debt exactly 1 unit over the debt cap.
    function testLeveragedGenesis_RevertsWhenDebtExceedsCapByOne() external {
        // Setup: interestRate = 1e18 (1:1 mapping), debtFactor = 2e18, minTotalFund = 100
        // debtCap = debtFactor * capBase / 1e18 = 2e18 * 100 / 1e18 = 200
        // With interestRate = 1e18: previewTotalDebt = interest * 1e18 / 1e18 = interest
        // So: borrow 200 interest => debt = 200 = debtCap => succeeds
        // Then: borrow 1 more interest => debt would be 201 > 200 => reverts
        uint256 verseId = 150;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 100, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        // Verify debt cap = 200
        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(info.debtCap, 200, "debt cap");

        // Borrow exactly up to the cap: 200 interest => previewTotalDebt = 200 = debtCap
        uAsset.mint(ALICE, 200);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), 200);
        vm.prank(ALICE);
        localPolend.leveragedGenesis(verseId, 200, ALICE);

        // Borrow 1 more => previewTotalDebt = 201 > 200 => revert
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        localPolend.leveragedGenesis(verseId, 1, ALICE);
    }

    function testGetLeveragedDebtInfo_UsesCeilDerivedRemainingInterestCapacity() external {
        uint256 verseId = 106;
        POLendUpgradeable localPolend =
            _deployPOLend(0.7 ether, 2 ether, address(this), address(launcher), address(splitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);

        assertEq(info.debtCap, 2, "debt cap");
        assertEq(info.remainingAdditionalInterest, 2, "ceil-derived capacity");
    }

    function testGetLeveragedDebtInfo_ReturnsZeroCapacityWhenDustCapUnset() external {
        seedSettlementDustStateForTest(address(polend), address(uAsset), 0, 0);
        IPOLend.LeveragedDebtInfo memory info = _getLeveragedDebtInfo(VERSE_ID);

        assertEq(info.totalLeveragedInterest, 0, "interest");
        assertEq(info.totalRealLeveragedInterest, 0, "real interest");
        assertEq(info.totalCreditInterest, 0, "credit interest");
        assertEq(info.totalLeveragedDebt, 0, "debt");
        assertEq(info.interestRate, 1e17, "rate");
        assertEq(info.debtCap, 0, "debt cap");
        assertEq(info.remainingAdditionalInterest, 0, "remaining");
        assertEq(info.creditDebtCap, 0, "credit debt cap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "remaining credit");
    }

    function testFinalizeLeveragedGenesis_LocksMarketMintsDebtAndSweepsInterest() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        vm.prank(address(launcher));
        (bool success,) = address(polend).call(abi.encodeWithSignature("finalizeLeveragedGenesis(uint256)", VERSE_ID));

        assertTrue(success, "finalize");
        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uint256(market.state), 2, "state locked");
        assertEq(uAsset.balanceOf(address(launcher)), 100 ether, "minted debt to launcher");
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, 10 ether, "interest swept to treasury");
    }

    function testFinalizeLeveragedGenesis_SweepsFullInterestToTreasuryNoReserveCredit() external {
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);
        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserve, 0, "no reserve credit from interest");
        assertEq(uAsset.balanceOf(address(this)), treasuryBefore + 10 ether, "full treasury sweep");
        assertEq(uAsset.balanceOf(address(polend)), 0, "all interest swept out of polend");
    }

    // --- finalizeLeveragedGenesis: credit-aware split & burn ---

    /// @notice Mixed-source finalize: the full real-uAsset slice sweeps to the treasury; the
    ///         credit-funded slice is burned in-place from POLendUpgradeable's escrow.
    function test_Finalize_RealInterestSweepsToTreasuryCreditBurned() external {
        // Real 100e18 (uAsset) + credit 50e18 (mock credit) => aggregate 150e18 interest,
        // debt = 150e18 / 0.1e18 = 1_500e18.
        uAsset.mint(ALICE, 100 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 100 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 100 ether, ALICE);

        BurnableMockERC20 credit = _setupCreditPath(BOB, 50 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 50 ether, BOB);

        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        uint256 polendCreditBefore = credit.balanceOf(address(polend));
        assertEq(polendCreditBefore, 50 ether, "polend escrows credit pre-finalize");

        vm.expectEmit(true, true, false, true);
        emit CreditBurned(VERSE_ID, address(uAsset), 50 ether);
        vm.expectEmit(true, true, false, true);
        emit LeveragedGenesisFinalized(VERSE_ID, address(uAsset), 1_500 ether, 100 ether, 50 ether);
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        // Aggregate debt still minted to launcher.
        assertEq(uAsset.balanceOf(address(launcher)), 1_500 ether, "aggregate debt minted");
        // Full real interest sweeps to treasury; no reserve credit from interest.
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, 100 ether, "full real interest to treasury");
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserve, 0, "no reserve credit from interest");
        // Credit escrow burned to zero; no credit transferred elsewhere.
        assertEq(credit.balanceOf(address(polend)), 0, "credit burned from escrow");
        assertEq(credit.totalSupply(), 0, "credit supply reduced by burn");
    }

    /// @notice A second credit entry after a factory swap must still escrow into the token cached
    ///     at first entry. The finalize/claimRefund factory-swap tests enter only once, so they
    ///     cannot catch a regression that re-resolves and overwrites the cache on every entry
    ///     (which would strand the first entrant's credit once the factory mapping changes).
    function test_LeveragedGenesisWithCredit_SecondEntryUsesCachedCreditTokenAfterFactoryChange() external {
        // First entry locks the cache to creditA.
        BurnableMockERC20 creditA = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);

        // Swap the factory mapping to a different token for the same uAsset.
        BurnableMockERC20 creditB = new MockGenesisCredit("CREDIT_B", "CREDIT_B");
        polend.setCredit(address(uAsset), address(creditB));

        // BOB approves both tokens so the entry succeeds whichever token it pulls; the balance
        // assertions below discriminate, rather than relying on a transferFrom revert.
        creditA.mint(BOB, 10 ether);
        creditB.mint(BOB, 10 ether);
        vm.startPrank(BOB);
        creditA.approve(address(polend), 10 ether);
        creditB.approve(address(polend), 10 ether);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, BOB);
        vm.stopPrank();

        // Second entry must escrow into the cached creditA, not re-resolve to creditB.
        assertEq(creditA.balanceOf(address(polend)), 20 ether, "both entries escrowed in creditA");
        assertEq(creditB.balanceOf(address(polend)), 0, "creditB not pulled");
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(creditA), "cache still creditA");
    }

    /// @notice Finalize burns the credit token cached at entry even if the factory mapping changes.
    function test_Finalize_ReadsCachedCreditTokenAfterFactoryChange() external {
        BurnableMockERC20 creditA = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
        BurnableMockERC20 creditB = new MockGenesisCredit("CREDIT_B", "CREDIT_B");
        polend.setCredit(address(uAsset), address(creditB));
        creditB.mint(address(polend), 10 ether);

        uint256 polendCreditABefore = creditA.balanceOf(address(polend));
        uint256 creditASupplyBefore = creditA.totalSupply();
        uint256 polendCreditBBefore = creditB.balanceOf(address(polend));
        uint256 creditBSupplyBefore = creditB.totalSupply();

        // Factory changes after entry must not redirect the cached credit escrow.
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        assertEq(creditA.burnedAmount(), polendCreditABefore, "creditA burned");
        assertEq(creditA.balanceOf(address(polend)), 0, "creditA escrow cleared");
        assertEq(creditA.totalSupply(), creditASupplyBefore - polendCreditABefore, "creditA supply burned");
        assertEq(creditB.burnedAmount(), 0, "creditB not burned");
        assertEq(creditB.balanceOf(address(polend)), polendCreditBBefore, "creditB decoy unchanged");
        assertEq(creditB.totalSupply(), creditBSupplyBefore, "creditB supply unchanged");
    }

    /// @notice Pure-credit finalize: real slice is zero, so no dust/treasury movement; only burn.
    function test_Finalize_PureCredit_NoReserveTreasury_OnlyBurn() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);

        uint256 treasuryBefore = uAsset.balanceOf(address(this));
        (uint128 reserveBefore,) = polend.settlementDustStates(address(uAsset));

        vm.expectEmit(true, true, false, true);
        emit CreditBurned(VERSE_ID, address(uAsset), 10 ether);
        vm.expectEmit(true, true, false, true);
        emit LeveragedGenesisFinalized(VERSE_ID, address(uAsset), 100 ether, 0, 10 ether);
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        assertEq(uAsset.balanceOf(address(this)), treasuryBefore, "no treasury sweep");
        (uint128 reserveAfter,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserveAfter, reserveBefore, "no reserve credit");
        // Debt = 10e18 / 0.1e18 = 100e18, still minted from credit-only interest.
        assertEq(uAsset.balanceOf(address(launcher)), 100 ether, "debt minted from credit");
        assertEq(credit.balanceOf(address(polend)), 0, "credit fully burned");
        assertEq(credit.totalSupply(), 0, "credit supply zero");
    }

    /// @notice Pure-real finalize: no credit participants => no burn call, behavior matches
    ///         pre-credit-feature finalize.
    function test_Finalize_PureReal_NoBurn() external {
        // Register a credit factory + token so any errant burn would be observable.
        BurnableMockERC20 credit = _setupCreditPath(BOB, 0);
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        uint256 creditSupplyBefore = credit.totalSupply();
        uint256 polendCreditBefore = credit.balanceOf(address(polend));
        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        // No CreditBurned fires; the full real interest sweeps to treasury.
        vm.recordLogs();
        vm.expectEmit(true, true, false, true);
        emit LeveragedGenesisFinalized(VERSE_ID, address(uAsset), 100 ether, 10 ether, 0);
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 creditBurnedTopic = keccak256("CreditBurned(uint256,address,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics.length == 0 || logs[i].topics[0] != creditBurnedTopic, "no CreditBurned");
        }

        assertEq(credit.totalSupply(), creditSupplyBefore, "credit supply unchanged");
        assertEq(credit.balanceOf(address(polend)), polendCreditBefore, "no credit escrow change");
        assertEq(uAsset.balanceOf(address(launcher)), 100 ether, "debt minted");
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, 10 ether, "treasury swept real interest");
    }

    function testClaimRefund_ReturnsInterestOnlyInRefund() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        uAsset.mint(address(polend), 10 ether);

        vm.prank(ALICE);
        uint256 refunded = _claimRefund(VERSE_ID, CAROL);
        assertEq(refunded, 10 ether, "refund interest only");
        assertEq(uAsset.balanceOf(CAROL), 10 ether, "recipient refunded");
        assertEq(uAsset.balanceOf(ALICE), 0, "caller not recipient");
    }

    function testClaimRefund_MarksCallerAndRejectsZeroRecipient() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 5 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        uAsset.mint(address(polend), 15 ether);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimRefund(uint256,address)", VERSE_ID, address(0)), IPOLend.ZeroInput.selector
        );

        vm.prank(ALICE);
        assertEq(_claimRefund(VERSE_ID, CAROL), 10 ether, "alice refund");

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimRefund(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );

        vm.prank(BOB);
        assertEq(_claimRefund(VERSE_ID, ALICE), 5 ether, "bob refund");
        assertEq(uAsset.balanceOf(ALICE), 5 ether, "bob recipient");
    }

    function testClaimRefund_BlocksReentrantClaim() external {
        ReentrantClaimMockERC20 hookedUAsset = new ReentrantClaimMockERC20("HOOK", "HOOK");
        POLendUpgradeable localPolend = _deployPOLend(1e17, 10e18, address(this), address(launcher), address(splitter));
        uint256 verseId = 201;
        launcher.setVerseUAsset(verseId, address(hookedUAsset));
        localPolend.setMaxSettlementDustReserve(address(hookedUAsset), uint128(MAX_SETTLEMENT_DUST));

        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        seedLeveragedPositionForTest(address(localPolend), verseId, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(localPolend), verseId, BOB, 5 ether);
        setRefundStateForTest(address(localPolend), verseId);
        hookedUAsset.mint(address(localPolend), 15 ether);
        hookedUAsset.armReentry(
            address(localPolend),
            abi.encodeWithSignature("claimRefund(uint256,address)", verseId, BOB),
            bytes4(keccak256("ReentrancyGuardReentrantCall()"))
        );

        vm.prank(ALICE);
        localPolend.claimRefund(verseId, CAROL);

        assertTrue(hookedUAsset.sawExpectedRevert(), "reentrant refund blocked");
    }

    /// @dev Mixed participant: holds both real-uAsset and credit interest. Refund must pay out
    ///      both ledgers and emit both events.
    function test_ClaimRefund_RefundsCreditAndUAsset() external {
        BurnableMockERC20 credit = _wireCreditFactoryForUAsset(address(uAsset));
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 100 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 50 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        // Direct-seeded credit position bypasses leveragedGenesisWithCredit, so cache the credit token
        // the production claimRefund reads; otherwise it reverts NoCreditForUAsset.
        seedMarketCreditTokenForTest(address(polend), VERSE_ID, address(credit));
        uAsset.mint(address(polend), 100 ether);
        credit.mint(address(polend), 50 ether);

        vm.expectEmit(true, true, true, true);
        emit ClaimRefund(VERSE_ID, ALICE, CAROL, 100 ether);
        vm.expectEmit(true, true, true, true);
        emit CreditRefunded(VERSE_ID, ALICE, ALICE, 50 ether);
        vm.prank(ALICE);
        uint256 refunded = _claimRefund(VERSE_ID, CAROL);

        assertEq(refunded, 100 ether, "returns real-uAsset amount only");
        assertEq(uAsset.balanceOf(CAROL), 100 ether, "uAsset refunded");
        assertEq(credit.balanceOf(ALICE), 50 ether, "credit refunded to caller");
        assertEq(credit.balanceOf(CAROL), 0, "no credit sent to recipient argument");
    }

    /// @notice Refund pays the credit token cached at entry even if the factory mapping changes.
    function test_ClaimRefund_ReadsCachedCreditTokenAfterFactoryChange() external {
        BurnableMockERC20 creditA = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
        BurnableMockERC20 creditB = new MockGenesisCredit("CREDIT_B", "CREDIT_B");
        polend.setCredit(address(uAsset), address(creditB));
        creditB.mint(address(polend), 10 ether);

        uint256 polendCreditBBefore = creditB.balanceOf(address(polend));

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        // Factory changes after entry must not redirect the cached credit refund.
        vm.prank(ALICE);
        _claimRefund(VERSE_ID, CAROL);

        assertEq(creditA.balanceOf(ALICE), 10 ether, "caller got creditA");
        assertEq(creditA.balanceOf(CAROL), 0, "carol got no creditA");
        assertEq(creditB.balanceOf(CAROL), 0, "carol got no creditB");
        assertEq(creditA.balanceOf(address(polend)), 0, "creditA escrow cleared");
        assertEq(creditB.balanceOf(address(polend)), polendCreditBBefore, "creditB decoy unchanged");
        assertEq(creditB.burnedAmount(), 0, "creditB not burned");
    }

    /// @dev Pure credit participant: realPaid == 0 must not revert; only credit branch fires.
    function test_ClaimRefund_PureCreditUser_GetsNoUAsset_OnlyCredit() external {
        BurnableMockERC20 credit = _wireCreditFactoryForUAsset(address(uAsset));
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 50 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        // Direct-seeded credit position bypasses leveragedGenesisWithCredit, so cache the credit token
        // the production claimRefund reads; otherwise it reverts NoCreditForUAsset.
        seedMarketCreditTokenForTest(address(polend), VERSE_ID, address(credit));
        credit.mint(address(polend), 50 ether);

        vm.recordLogs();
        vm.prank(ALICE);
        uint256 refunded = _claimRefund(VERSE_ID, CAROL);

        assertEq(refunded, 0, "no real-uAsset refunded");
        assertEq(uAsset.balanceOf(CAROL), 0, "no uAsset transferred");
        assertEq(credit.balanceOf(ALICE), 50 ether, "credit refunded to caller");
        assertEq(credit.balanceOf(CAROL), 0, "no credit sent to recipient argument");

        // No `ClaimRefund` event should fire when realPaid == 0; `CreditRefunded` must fire exactly once.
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
        assertEq(claimRefundCount, 0, "no ClaimRefund event");
        assertEq(creditRefundedCount, 1, "one CreditRefunded event");
    }

    /// @dev Back-compat: pure real-uAsset participant matches legacy behaviour exactly (no credit
    ///      branch, no factory call, ClaimRefund only).
    function test_ClaimRefund_PureRealUser_BackCompat() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        uAsset.mint(address(polend), 10 ether);

        vm.expectEmit(true, true, true, true);
        emit ClaimRefund(VERSE_ID, ALICE, CAROL, 10 ether);
        vm.prank(ALICE);
        uint256 refunded = _claimRefund(VERSE_ID, CAROL);

        assertEq(refunded, 10 ether, "refund returns real amount");
        assertEq(uAsset.balanceOf(CAROL), 10 ether, "uAsset refunded");
    }

    function test_RevertWhen_ClaimRefund_BothLedgersZero() external {
        setRefundStateForTest(address(polend), VERSE_ID);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimRefund(uint256,address)", VERSE_ID, CAROL), IPOLend.InvalidClaim.selector
        );
    }

    function test_RevertWhen_ClaimRefund_AlreadyClaimedAcrossBothLedgers() external {
        BurnableMockERC20 credit = _wireCreditFactoryForUAsset(address(uAsset));
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 5 ether);
        setRefundStateForTest(address(polend), VERSE_ID);
        // Direct-seeded credit position bypasses leveragedGenesisWithCredit, so cache the credit token
        // the production claimRefund reads; otherwise it reverts NoCreditForUAsset.
        seedMarketCreditTokenForTest(address(polend), VERSE_ID, address(credit));
        uAsset.mint(address(polend), 10 ether);
        credit.mint(address(polend), 5 ether);

        vm.prank(ALICE);
        _claimRefund(VERSE_ID, CAROL);

        // Second claim must revert via the `CLAIM_REFUND` flag, regardless of remaining balance.
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimRefund(uint256,address)", VERSE_ID, CAROL), IPOLend.InvalidClaim.selector
        );
    }

    /// @dev Stand up a fresh credit token for the given uAsset and bind it in POLendUpgradeable.
    ///      Returns the credit token so tests can mint/inspect balances.
    function _wireCreditFactoryForUAsset(address uAsset_) internal returns (BurnableMockERC20 credit) {
        credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(uAsset_, address(credit));
    }

    function testClaimLeveragedYT_MarksCallerAndTransfersToRecipient() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 30 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 40 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 400 ether);
        yt.mint(address(polend), 400 ether);

        vm.prank(ALICE);
        assertEq(_claimLeveragedYT(VERSE_ID, CAROL), 100 ether, "alice yt");
        assertEq(yt.balanceOf(CAROL), 100 ether, "recipient yt");
        assertEq(yt.balanceOf(ALICE), 0, "caller not recipient");

        vm.prank(BOB);
        assertEq(_claimLeveragedYT(VERSE_ID, ALICE), 300 ether, "bob yt");
        assertEq(yt.balanceOf(ALICE), 300 ether, "bob can still claim");

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    function testClaimLeveragedYT_RevertsWhenRecipientIsZero() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 100 ether);
        yt.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, address(0)),
            IPOLend.ZeroInput.selector
        );
    }

    function testClaimLeveragedYT_UsesInterestShareInsteadOfRoundedDebtShare() external {
        uint256 verseId = 104;
        POLendUpgradeable localPolend = _deployPOLend(3, 1e36, address(this), address(launcher), address(splitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        seedLeveragedPositionForTest(address(localPolend), verseId, ALICE, 1);
        seedLeveragedPositionForTest(address(localPolend), verseId, BOB, 2);
        seedMarketForTest(address(localPolend), verseId, address(yt), 3);
        setLockedStateForTest(address(localPolend), verseId, 300 ether);
        yt.mint(address(localPolend), 300 ether);

        vm.prank(ALICE);
        (bool success, bytes memory data) =
            address(localPolend).call(abi.encodeWithSignature("claimLeveragedYT(uint256,address)", verseId, CAROL));

        assertTrue(success, "claim");
        assertEq(abi.decode(data, (uint256)), 100 ether, "interest-proportional yt");
        assertEq(yt.balanceOf(CAROL), 100 ether, "recipient yt");
    }

    /// @dev Pure-credit participant: real==0, credit==50e18, total=100e18 (BOB holds 50e18 real).
    ///      Credit user must receive YT pro-rata to their credit interest share.
    function test_ClaimLeveragedYT_CreditUserGetsProRataYT() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 50 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 100 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 400 ether);
        yt.mint(address(polend), 400 ether);

        vm.prank(ALICE);
        assertEq(_claimLeveragedYT(VERSE_ID, CAROL), 200 ether, "credit-only YT share");
        assertEq(yt.balanceOf(CAROL), 200 ether, "recipient yt");
    }

    /// @dev Mixed participant: real=30, credit=20, total=100 (BOB holds 50 real).
    ///      Claim must use real+credit aggregate as the numerator.
    function test_ClaimLeveragedYT_MixedUser_GetsAggregatedShare() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 30 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 20 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 100 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 400 ether);
        yt.mint(address(polend), 400 ether);

        vm.prank(ALICE);
        assertEq(_claimLeveragedYT(VERSE_ID, CAROL), 200 ether, "aggregated YT share");
        assertEq(yt.balanceOf(CAROL), 200 ether, "recipient yt");
    }

    /// @dev Both ledgers zero must revert via InvalidClaim, even when totalLeveragedInterest > 0.
    function test_RevertWhen_ClaimLeveragedYT_BothZero() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 50 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 100 ether);
        yt.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, CAROL), IPOLend.InvalidClaim.selector
        );
    }

    function testClaimLeveragedYT_BlocksReentrantClaim() external {
        ReentrantClaimMockERC20 hookedYT = new ReentrantClaimMockERC20("HOOKYT", "HOOKYT");
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 5 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(hookedYT), 15 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 150 ether);
        hookedYT.mint(address(polend), 150 ether);
        hookedYT.armReentry(
            address(polend),
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, BOB),
            bytes4(keccak256("ReentrancyGuardReentrantCall()"))
        );

        vm.prank(ALICE);
        polend.claimLeveragedYT(VERSE_ID, CAROL);

        assertTrue(hookedYT.sawExpectedRevert(), "reentrant yt claim blocked");
    }

    function testClaimResidual_MarksCallerAndTransfersToRecipient() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 30 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 40 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 50 ether, "uAsset");
        assertEq(memecoinAmount, 25 ether, "memecoin");
        assertEq(uAsset.balanceOf(CAROL), 50 ether, "recipient uAsset");
        assertEq(memecoin.balanceOf(CAROL), 25 ether, "recipient memecoin");
        assertEq(uAsset.balanceOf(ALICE), 0, "caller not recipient uAsset");
        assertEq(memecoin.balanceOf(ALICE), 0, "caller not recipient memecoin");

        vm.prank(BOB);
        (uAssetAmount, memecoinAmount) = _claimResidual(VERSE_ID, ALICE);
        assertEq(uAssetAmount, 150 ether, "bob uAsset");
        assertEq(memecoinAmount, 75 ether, "bob memecoin");
        assertEq(uAsset.balanceOf(ALICE), 150 ether, "bob can still claim");

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    function testClaimResidual_RevertsWhenRecipientIsZero() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedResidualForTest(address(polend), VERSE_ID, 50 ether, 25 ether, 10 ether);
        uAsset.mint(address(polend), 50 ether);
        memecoin.mint(address(polend), 25 ether);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, address(0)), IPOLend.ZeroInput.selector
        );
    }

    function testClaimResidual_UsesInterestShareInsteadOfRoundedDebtShare() external {
        uint256 verseId = 105;
        POLendUpgradeable localPolend = _deployPOLend(3, 1e36, address(this), address(launcher), address(splitter));
        launcher.setVerseUAsset(verseId, address(uAsset));
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        seedLeveragedPositionForTest(address(localPolend), verseId, ALICE, 1);
        seedLeveragedPositionForTest(address(localPolend), verseId, BOB, 2);
        seedResidualForTest(address(localPolend), verseId, 300 ether, 600 ether, 3);
        uAsset.mint(address(localPolend), 300 ether);
        memecoin.mint(address(localPolend), 600 ether);

        vm.prank(ALICE);
        (bool success, bytes memory data) =
            address(localPolend).call(abi.encodeWithSignature("claimResidual(uint256,address)", verseId, CAROL));

        assertTrue(success, "claim");
        (uint256 uAssetAmount, uint256 memecoinAmount) = abi.decode(data, (uint256, uint256));
        assertEq(uAssetAmount, 100 ether, "interest-proportional uAsset");
        assertEq(memecoinAmount, 200 ether, "interest-proportional memecoin");
        assertEq(uAsset.balanceOf(CAROL), 100 ether, "recipient uAsset");
        assertEq(memecoin.balanceOf(CAROL), 200 ether, "recipient memecoin");
    }

    function testClaimResidual_BlocksReentrantClaim() external {
        ReentrantClaimMockERC20 hookedUAsset = new ReentrantClaimMockERC20("HOOK", "HOOK");
        seedMarketUAssetForTest(address(polend), VERSE_ID, address(hookedUAsset));
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 5 ether);
        seedResidualForTest(address(polend), VERSE_ID, 150 ether, 0, 15 ether);
        hookedUAsset.mint(address(polend), 150 ether);
        hookedUAsset.armReentry(
            address(polend),
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB),
            bytes4(keccak256("ReentrancyGuardReentrantCall()"))
        );

        vm.prank(ALICE);
        polend.claimResidual(VERSE_ID, CAROL);

        assertTrue(hookedUAsset.sawExpectedRevert(), "reentrant residual claim blocked");
    }

    /// @dev Pure-credit participant: real==0, credit==50e18, total=100e18 (BOB holds 50e18 real).
    ///      Credit user must receive residual uAsset+memecoin pro-rata to their credit interest share
    ///      (denominator totalLeveragedInterest already includes credit).
    function test_ClaimResidual_PureCreditUser_CanClaim() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 50 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 100 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 100 ether, "credit-only uAsset share");
        assertEq(memecoinAmount, 50 ether, "credit-only memecoin share");
        assertEq(uAsset.balanceOf(CAROL), 100 ether, "recipient uAsset");
        assertEq(memecoin.balanceOf(CAROL), 50 ether, "recipient memecoin");
    }

    /// @dev Mixed participant: real=30, credit=20, total=100 (BOB holds 50 real).
    ///      Claim must use real+credit aggregate as the numerator.
    function test_ClaimResidual_CreditUserGetsProRataResidual() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 30 ether);
        seedCreditPositionForTest(address(polend), VERSE_ID, ALICE, 20 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 100 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 100 ether, "aggregated uAsset share");
        assertEq(memecoinAmount, 50 ether, "aggregated memecoin share");
    }

    /// @dev Both ledgers zero must revert via InvalidClaim, even when totalLeveragedInterest > 0.
    function test_RevertWhen_ClaimResidual_BothZero() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 50 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 100 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, CAROL), IPOLend.InvalidClaim.selector
        );
    }

    /// @dev Lock-in helper: both users pay `aliceInterest` / `bobInterest` into VERSE_ID via the
    ///      real leveragedGenesis path, then the launcher finalizes. Each test drives the remaining
    ///      lifecycle steps (recordLeveragedYT / executeGlobalSettlement) itself.
    function _fundAndFinalizeLeveragedVerse(uint256 aliceInterest, uint256 bobInterest) internal {
        uAsset.mint(ALICE, aliceInterest);
        vm.startPrank(ALICE);
        uAsset.approve(address(polend), aliceInterest);
        polend.leveragedGenesis(VERSE_ID, aliceInterest, ALICE);
        vm.stopPrank();

        uAsset.mint(BOB, bobInterest);
        vm.startPrank(BOB);
        uAsset.approve(address(polend), bobInterest);
        polend.leveragedGenesis(VERSE_ID, bobInterest, BOB);
        vm.stopPrank();

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
    }

    /// @notice Lock-in: residual payout floors to `mulDiv(residual, paid, totalLeveragedInterest)`.
    ///         Non-divisible shares leave the rounding dust on POLendUpgradeable's balance forever (no sweep), and
    ///         both participants' claim flags are consumed even though Σ payout < residual.
    function testClaimResidual_NonDivisibleShares_LeavesDustInPOLend() external {
        // ALICE 1 / BOB 2 of totalLeveragedInterest 3; rate 1e17 => debt = 30 wei.
        // Recovered 130 wei => residualUAsset = 100 wei (not divisible by 3).
        _fundAndFinalizeLeveragedVerse(1, 2);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 130);
        uAsset.mint(address(polend), 130);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset,) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 100, "residual non-divisible by 3");

        vm.prank(ALICE);
        (uint256 aliceUAsset, uint256 aliceMemecoin) = _claimResidual(VERSE_ID, CAROL);
        assertEq(aliceUAsset, 33, "alice floor share mulDiv(100,1,3)");
        assertEq(aliceMemecoin, 0, "no memecoin residual");

        vm.prank(BOB);
        (uint256 bobUAsset, uint256 bobMemecoin) = _claimResidual(VERSE_ID, CAROL);
        assertEq(bobUAsset, 66, "bob floor share mulDiv(100,2,3)");
        assertEq(bobMemecoin, 0, "no memecoin residual");

        uint256 totalClaimed = aliceUAsset + bobUAsset;
        assertLt(totalClaimed, residualUAsset, "sum of floor shares < residual");
        // The 1 wei rounding dust is never swept and stays on POLendUpgradeable's balance.
        assertEq(uAsset.balanceOf(address(polend)), residualUAsset - totalClaimed, "dust stays in POLendUpgradeable");
        assertEq(uAsset.balanceOf(CAROL), totalClaimed, "recipient received exactly the floor shares");

        // Both claim flags consumed: a second call reverts InvalidClaim.
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
        vm.prank(BOB);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, ALICE), IPOLend.InvalidClaim.selector
        );
    }

    /// @notice Lock-in: a floor-0 residual payout must still succeed and mark `residualClaimed` —
    ///         it is not a revert path.
    function testClaimResidual_ZeroPayout_StillMarksClaimed() external {
        // ALICE 1 / BOB 100 of totalLeveragedInterest 101; debt = 1010 wei, recovered 1011 =>
        // residualUAsset = 1 wei, so ALICE's share mulDiv(1, 1, 101) floors to 0.
        _fundAndFinalizeLeveragedVerse(1, 100);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 1011);
        uAsset.mint(address(polend), 1011);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset,) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 1, "tiny residual");

        // `_claimResidual` asserts the call succeeds — the point is this is NOT a revert.
        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 0, "zero uAsset payout");
        assertEq(memecoinAmount, 0, "zero memecoin payout");
        assertEq(uAsset.balanceOf(CAROL), 0, "nothing transferred");
        assertEq(uAsset.balanceOf(address(polend)), 1, "residual stays in POLendUpgradeable");

        // Flag consumed despite zero payout.
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    /// @notice Lock-in: the leveraged-YT payout `mulDiv(totalLeveragedYT, paid, totalLeveragedInterest)`
    ///         floors to 0; the claim still succeeds, transfers nothing, and consumes `leveragedYTClaimed`.
    function testClaimLeveragedYT_ZeroPayout_StillMarksClaimed() external {
        // ALICE 1 / BOB 2 of totalLeveragedInterest 3; totalLeveragedYT = 2 =>
        // ALICE's share mulDiv(2, 1, 3) = 0.
        _fundAndFinalizeLeveragedVerse(1, 2);
        vm.prank(address(launcher));
        polend.recordLeveragedYT(VERSE_ID, address(yt), 2);
        yt.mint(address(polend), 2);

        // `_claimLeveragedYT` asserts the call succeeds — zero payout is not a revert.
        vm.prank(ALICE);
        uint256 amount = _claimLeveragedYT(VERSE_ID, CAROL);
        assertEq(amount, 0, "mulDiv(2,1,3) floors to zero");
        assertEq(yt.balanceOf(CAROL), 0, "no YT transferred");
        assertEq(yt.balanceOf(address(polend)), 2, "YT pool untouched");

        // Flag consumed despite zero payout.
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    /// @notice Lock-in: break-even settlement (residual == (0, 0)) still consumes the flag — the
    ///         participant's claim succeeds and returns (0, 0) instead of reverting.
    function testClaimResidual_BreakEvenZeroResidual_StillMarksClaimed() external {
        // ALICE 1 / BOB 2 of totalLeveragedInterest 3; debt = 30 wei, recovered exactly 30 =>
        // residual (0, 0).
        _fundAndFinalizeLeveragedVerse(1, 2);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 30);
        uAsset.mint(address(polend), 30);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 0, "no uAsset residual");
        assertEq(residualMemecoin, 0, "no memecoin residual");

        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 0, "zero uAsset payout");
        assertEq(memecoinAmount, 0, "zero memecoin payout");

        // Flag consumed despite (0, 0) residual.
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    function testOwnerSetters_ValidateOwnerBoundsAndEmitEvents() external {
        vm.prank(ALICE);
        _expectLowLevelRevert(abi.encodeWithSignature("setProtocolTreasury(address)", CAROL), bytes4(0));

        _expectLowLevelRevert(
            abi.encodeWithSignature("setProtocolTreasury(address)", address(0)), IPOLend.ZeroInput.selector
        );

        vm.expectEmit(true, true, false, true);
        emit ProtocolTreasuryChanged(address(this), CAROL);
        (bool treasurySuccess,) = address(polend).call(abi.encodeWithSignature("setProtocolTreasury(address)", CAROL));
        assertTrue(treasurySuccess, "set treasury");
        assertEq(polend.treasury(), CAROL, "treasury");

        // setCredit mirrors setProtocolTreasury: owner-only, rejects zero uAsset, emits CreditTokenChanged.
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        BurnableMockERC20 validCredit = new MockGenesisCredit("CREDIT", "CREDIT");
        vm.prank(ALICE);
        _expectLowLevelRevert(abi.encodeWithSignature("setCredit(address,address)", CAROL, CAROL), bytes4(0));

        _expectLowLevelRevert(
            abi.encodeWithSignature("setCredit(address,address)", address(0), address(validCredit)),
            IPOLend.ZeroInput.selector
        );

        vm.expectEmit(true, true, true, true);
        emit IPOLend.CreditTokenChanged(address(uAsset), address(0), address(validCredit));
        (bool creditSuccess,) = address(polend)
            .call(abi.encodeWithSignature("setCredit(address,address)", address(uAsset), address(validCredit)));
        assertTrue(creditSuccess, "set credit");
        assertEq(polend.creditOf(address(uAsset)), address(validCredit), "creditOf");
        assertEq(polend.creditOf(address(usdc)), address(0), "unmapped uAsset");

        vm.expectEmit(true, true, true, true);
        emit IPOLend.CreditTokenChanged(address(uAsset), address(validCredit), address(0));
        (bool unbindSuccess,) =
            address(polend).call(abi.encodeWithSignature("setCredit(address,address)", address(uAsset), address(0)));
        assertTrue(unbindSuccess, "unbind credit");
        assertEq(polend.creditOf(address(uAsset)), address(0), "unbind clears mapping");

        vm.prank(ALICE);
        _expectLowLevelRevert(abi.encodeWithSignature("setDefaultInterestRate(uint256)", 2e17), bytes4(0));

        _expectLowLevelRevert(abi.encodeWithSignature("setDefaultInterestRate(uint256)", 0), IPOLend.ZeroInput.selector);
        _expectLowLevelRevert(
            abi.encodeWithSignature("setDefaultInterestRate(uint256)", 1e18 + 1), IPOLend.InvalidConfig.selector
        );

        vm.expectEmit(false, false, false, true);
        emit DefaultInterestRateChanged(1e17, 2e17);
        (bool rateSuccess,) = address(polend).call(abi.encodeWithSignature("setDefaultInterestRate(uint256)", 2e17));
        assertTrue(rateSuccess, "set rate");
        assertEq(polend.defaultInterestRate(), 2e17, "default rate");

        assertEq(polend.getLendMarket(VERSE_ID).interestRate, 1e17, "existing market rate");

        uint256 newVerseId = 3;
        launcher.setVerseUAsset(newVerseId, address(uAsset));
        launcher.setGenesisFunds(newVerseId, 1_000 ether);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        polend.registerLendMarket(newVerseId);

        assertEq(polend.getLendMarket(newVerseId).interestRate, 2e17, "new market rate");
    }

    function testSetDefaultInterestRate_RevertsWhenCurrentDebtFactorDoesNotSupportRate() external {
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.setDefaultInterestRate(1);

        assertEq(polend.defaultInterestRate(), 1e17, "rate unchanged");
    }

    function testSetLeveragedDebtFactor_OnlyOwnerAndValidatesBounds() external {
        bytes4 ownableUnauthorizedAccount = bytes4(keccak256("OwnableUnauthorizedAccount(address)"));

        vm.prank(ALICE);
        (bool ownerSuccess, bytes memory ownerRevertData) =
            address(polend).call(abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", 20e18));
        assertFalse(ownerSuccess, "owner-only");
        assertGe(ownerRevertData.length, 4, "owner revert selector length");
        assertEq(bytes4(ownerRevertData), ownableUnauthorizedAccount, "owner revert selector");

        _expectLowLevelRevert(abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", 0), IPOLend.ZeroInput.selector);
        _expectLowLevelRevert(
            abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", 1e18), IPOLend.InvalidConfig.selector
        );
        _expectLowLevelRevert(
            abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", MAX_LEVERAGED_DEBT_FACTOR + 1),
            IPOLend.InvalidConfig.selector
        );

        vm.expectEmit(false, false, false, true);
        emit LeveragedDebtFactorChanged(10e18, 20e18);
        (bool success,) = address(polend).call(abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", 20e18));
        assertTrue(success, "set factor");
        assertEq(polend.leveragedDebtFactor(), 20e18, "factor");
    }

    function testSetLeveragedDebtFactor_UpdatesGenesisCapacityWithoutChangingRegisteredRates() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));

        IPOLend.LendMarket memory existingMarket = polend.getLendMarket(VERSE_ID);
        IPOLend.LeveragedDebtInfo memory beforeInfo = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(existingMarket.interestRate, 1e17, "existing rate before");
        assertEq(beforeInfo.debtCap, 10_000 ether, "debt cap before");

        (bool success,) = address(polend).call(abi.encodeWithSignature("setLeveragedDebtFactor(uint256)", 20e18));
        assertTrue(success, "set factor");

        existingMarket = polend.getLendMarket(VERSE_ID);
        IPOLend.LeveragedDebtInfo memory afterInfo = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(existingMarket.interestRate, 1e17, "existing rate after");
        assertEq(afterInfo.debtCap, 20_000 ether, "debt cap after");

        uint256 newVerseId = 3;
        launcher.setVerseUAsset(newVerseId, address(uAsset));
        launcher.setGenesisFunds(newVerseId, 1_000 ether);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        vm.prank(address(launcher));
        polend.registerLendMarket(newVerseId);

        IPOLend.LendMarket memory newMarket = polend.getLendMarket(newVerseId);
        IPOLend.LeveragedDebtInfo memory newInfo = polend.getLeveragedDebtInfo(newVerseId);
        assertEq(newMarket.interestRate, 1e17, "new market rate");
        assertEq(newInfo.debtCap, 20_000 ether, "new debt cap");
    }

    function testGetLeveragedDebtInfo_DebtCapTracksLauncherCurrentCapBase() external {
        uint256 verseId = 190;
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 100 ether);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        polend.registerLendMarket(verseId);

        assertEq(polend.getLeveragedDebtInfo(verseId).debtCap, 10_000 ether, "initial min fund cap");

        launcher.setGenesisFunds(verseId, 2_000 ether);
        assertEq(polend.getLeveragedDebtInfo(verseId).debtCap, 20_000 ether, "normal funds cap");

        launcher.setFundMetaData(address(uAsset), 3_000 ether, 1);
        assertEq(polend.getLeveragedDebtInfo(verseId).debtCap, 30_000 ether, "updated min fund cap");
    }

    /// @notice Verifies that lowering leveragedDebtFactor blocks new leveragedGenesis that was
    /// within the old debt cap but exceeds the new one, while existing interest is unaffected.
    function testSetLeveragedDebtFactor_ReducingFactorBlocksNewLeverageForGenesisMarket() external {
        // interestRate = 1e18 (1:1), debtFactor = 2e18
        // minDebtFactor = 1e36 / 1e18 = 1e18,  debtFactor=2e18 >= 1e18 ✔
        // normalFunds = 1_000 ether, minTotalFund = 1_000 ether
        // debtCap = 2e18 * 1_000 ether / 1e18 = 2_000 ether
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        localSplitter.setTokens(address(pt), address(yt));
        localSplitter.setSplitInfo(address(pol), address(memecoin), address(uAsset));
        POLendUpgradeable localPolend =
            _deployPOLend(1e18, 2e18, address(this), address(launcher), address(localSplitter));

        uint256 verseId = 200;
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 1_000 ether);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);

        assertEq(localPolend.getLeveragedDebtInfo(verseId).debtCap, 2_000 ether, "initial cap");

        // Deposit 1_500 ether interest → debt = 1_500 ether, below initial cap of 2_000
        uAsset.mint(ALICE, 1_500 ether);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), 1_500 ether);
        vm.prank(ALICE);
        localPolend.leveragedGenesis(verseId, 1_500 ether, ALICE);

        // Lower debtFactor from 2e18 to 1e18 → new debtCap = 1_000 ether
        // minDebtFactor = 1e36 / 1e18 = 1e18,  1e18 >= 1e18 ✔
        localPolend.setLeveragedDebtFactor(1e18);
        assertEq(localPolend.getLeveragedDebtInfo(verseId).debtCap, 1_000 ether, "lowered cap");

        // New leveragedGenesis of 1 ether interest → previewDebt = 1_501 > 1_000 → DebtCapExceeded
        uAsset.mint(ALICE, 1 ether);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        localPolend.leveragedGenesis(verseId, 1 ether, ALICE);

        // New market registered after lowering uses the new factor
        uint256 newVerseId = 201;
        launcher.setVerseUAsset(newVerseId, address(uAsset));
        launcher.setGenesisFunds(newVerseId, 1_000 ether);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(newVerseId);
        assertEq(localPolend.getLeveragedDebtInfo(newVerseId).debtCap, 1_000 ether, "new market uses lowered factor");
    }

    function testSetMaxSettlementDustReserve_OnlyOwnerAndEmits() external {
        BurnableMockERC20 extraUAsset = new BurnableMockERC20("EXTRA", "EXTRA");

        vm.expectEmit(true, false, false, true);
        emit SettlementDustReserveConfigured(address(extraUAsset), 0, uint128(MAX_SETTLEMENT_DUST));
        polend.setMaxSettlementDustReserve(address(extraUAsset), uint128(MAX_SETTLEMENT_DUST));

        (, uint128 maxReserve) = polend.settlementDustStates(address(extraUAsset));
        assertEq(maxReserve, uint128(MAX_SETTLEMENT_DUST), "max reserve");

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("OwnableUnauthorizedAccount(address)")), ALICE));
        polend.setMaxSettlementDustReserve(address(extraUAsset), 1);
    }

    function testSetMaxSettlementDustReserve_RevertsForZeroUAsset() external {
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.setMaxSettlementDustReserve(address(0), uint128(MAX_SETTLEMENT_DUST));
    }

    function testSetMaxSettlementDustReserve_RevertsForZeroDust() external {
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.setMaxSettlementDustReserve(address(uAsset), 0);
    }

    function testPauseUnpause_CallableThroughIPOLendInterface() external {
        IPOLend polendInterface = IPOLend(address(polend));

        polendInterface.pause();
        assertTrue(polend.paused(), "paused");

        polendInterface.unpause();
        assertFalse(polend.paused(), "unpaused");
    }

    /// @notice Test leveragedGenesis reverts when paused.
    function testLeveragedGenesis_RevertsWhenPaused() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        polend.pause();

        vm.prank(ALICE);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);
    }

    function testDebtByUAssetTracksFinalizePreRedeemBackingAndSettlement() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
        assertEq(_getTotalDebtByUAsset(address(uAsset)), 100 ether, "finalized debt");
        assertEq(_getTotalDebtByUAsset(address(otherUAsset)), 0, "other asset debt");

        setLockedStateForTest(address(polend), VERSE_ID, 0);
        vm.prank(address(launcher));
        polend.preRedeemPTFee(VERSE_ID, 25 ether, BOB);
        assertEq(_getTotalDebtByUAsset(address(uAsset)), 125 ether, "preRedeem debt");

        uAsset.mint(address(splitter), 25 ether);
        vm.prank(address(splitter));
        polend.burnPreRedeemedBacking(VERSE_ID, 25 ether);
        assertEq(_getTotalDebtByUAsset(address(uAsset)), 100 ether, "backing repaid");

        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether);
        uAsset.mint(address(polend), 100 ether);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);
        assertEq(_getTotalDebtByUAsset(address(uAsset)), 0, "settlement repaid");

        _expectLowLevelRevert(
            abi.encodeWithSignature("getTotalDebtByUAsset(address)", address(0)), IPOLend.ZeroInput.selector
        );
    }

    function testGetLeveragedDebtInfo_CoversGenesisCapAndClosedStates() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        IPOLend.LeveragedDebtInfo memory info = _getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.totalLeveragedInterest, 0, "none interest");
        assertEq(info.totalRealLeveragedInterest, 0, "none real interest");
        assertEq(info.totalCreditInterest, 0, "none credit interest");
        assertEq(info.totalLeveragedDebt, 0, "none debt");
        assertEq(info.interestRate, 1e17, "rate");
        assertEq(info.debtCap, 10_000 ether, "none cap");
        assertEq(info.remainingAdditionalInterest, 1_000 ether, "none remaining");
        assertEq(info.creditDebtCap, 10_000 ether, "none credit cap");
        assertEq(info.remainingAdditionalCreditInterest, 1_000 ether, "none remaining credit");

        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        info = _getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.totalLeveragedInterest, 10 ether, "genesis interest");
        assertEq(info.totalRealLeveragedInterest, 10 ether, "genesis real interest");
        assertEq(info.totalCreditInterest, 0, "genesis credit interest");
        assertEq(info.totalLeveragedDebt, 100 ether, "genesis debt");
        assertEq(info.interestRate, 1e17, "genesis rate");
        assertEq(info.debtCap, 10_000 ether, "genesis cap");
        assertEq(info.remainingAdditionalInterest, 990 ether, "genesis remaining");
        assertEq(info.creditDebtCap, 10_000 ether, "genesis credit cap");
        assertEq(info.remainingAdditionalCreditInterest, 990 ether, "genesis remaining credit");

        setLockedStateForTest(address(polend), VERSE_ID, 0);
        info = _getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.debtCap, 0, "locked cap");
        assertEq(info.remainingAdditionalInterest, 0, "locked remaining");
        assertEq(info.creditDebtCap, 0, "locked credit cap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "locked remaining credit");

        setRefundStateForTest(address(polend), VERSE_ID);
        info = _getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.debtCap, 0, "refund cap");
        assertEq(info.remainingAdditionalInterest, 0, "refund remaining");
        assertEq(info.creditDebtCap, 0, "refund credit cap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "refund remaining credit");

        _expectLowLevelRevert(
            abi.encodeWithSignature("getLeveragedDebtInfo(uint256)", 999), IPOLend.InvalidState.selector
        );
    }

    function testGetUserLeveragedDebt_RevertsForUnregisteredOrZeroUser() external {
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.getUserLeveragedDebt(999, ALICE);

        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.getUserLeveragedDebt(VERSE_ID, address(0));
    }

    function testFundSettlementDustReserve_ManualFundingCreditsReserveAndEmitsZeroExcess() external {
        polend.pause();

        uAsset.mint(ALICE, MAX_SETTLEMENT_DUST);
        vm.prank(ALICE);
        uAsset.approve(address(polend), MAX_SETTLEMENT_DUST);

        vm.expectEmit(true, true, false, true);
        emit SettlementDustReserveFunded(address(uAsset), ALICE, MAX_SETTLEMENT_DUST, MAX_SETTLEMENT_DUST, 0);
        vm.prank(ALICE);
        polend.fundSettlementDustReserve(address(uAsset), MAX_SETTLEMENT_DUST);

        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserve, uint128(MAX_SETTLEMENT_DUST), "reserve");
        assertEq(uAsset.balanceOf(address(polend)), MAX_SETTLEMENT_DUST, "balance");
        assertEq(polend.totalInterestPaid(VERSE_ID, ALICE), 0, "no interest claim");
        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, 0, "no residual uasset claim");
        assertEq(residualMemecoin, 0, "no residual memecoin claim");
    }

    function testFundSettlementDustReserve_ManualFundingOverCapacityRevertsBeforeTransfer() external {
        uint256 amount = MAX_SETTLEMENT_DUST + 1;
        uAsset.mint(ALICE, amount);
        vm.prank(ALICE);
        uAsset.approve(address(polend), amount);

        vm.expectRevert(
            abi.encodeWithSelector(IPOLend.SettlementDustReserveExceeded.selector, amount, MAX_SETTLEMENT_DUST)
        );
        vm.prank(ALICE);
        polend.fundSettlementDustReserve(address(uAsset), amount);

        assertEq(uAsset.balanceOf(ALICE), amount, "no transfer");
        assertEq(uAsset.balanceOf(address(polend)), 0, "polend unchanged");
    }

    function testFundSettlementDustReserve_LauncherExcessGoesToTreasury() external {
        uint256 amount = MAX_SETTLEMENT_DUST + 7;
        uAsset.mint(address(launcher), amount);
        vm.prank(address(launcher));
        uAsset.approve(address(polend), amount);
        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        vm.expectEmit(true, true, false, true);
        emit SettlementDustReserveFunded(address(uAsset), address(launcher), amount, MAX_SETTLEMENT_DUST, 7);
        vm.prank(address(launcher));
        polend.fundSettlementDustReserve(address(uAsset), amount);

        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserve, uint128(MAX_SETTLEMENT_DUST), "reserve");
        assertEq(uAsset.balanceOf(address(this)), treasuryBefore + 7, "treasury excess");
    }

    function testFundSettlementDustReserve_RevertsForUnconfiguredOrZeroAmount() external {
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.fundSettlementDustReserve(address(uAsset), 0);

        BurnableMockERC20 extraUAsset = new BurnableMockERC20("EXTRA", "EXTRA");
        extraUAsset.mint(ALICE, 1);
        vm.prank(ALICE);
        extraUAsset.approve(address(polend), 1);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.fundSettlementDustReserve(address(extraUAsset), 1);
    }

    function testExecuteGlobalSettlement_RepaysDebtAndLeavesOnlyRecoveredResidual() external {
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 150 ether);

        uAsset.mint(address(polend), 150 ether);

        vm.expectEmit(true, true, false, true);
        emit GlobalSettlementExecuted(VERSE_ID, address(uAsset), 100 ether, 150 ether, 0, 0, 50 ether, 0);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(uAsset.repaidAmount(), 100 ether, "debt repaid");
        assertEq(uAsset.lastRepayAccount(), address(polend), "repay account");
        assertEq(uAsset.burnedAmount(), 0, "burn not used");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt cleared");
        assertEq(residualUAsset, 50 ether, "residual uasset");
        assertEq(residualMemecoin, 0, "residual memecoin");
        assertEq(uAsset.balanceOf(address(polend)), 50 ether, "only recovered residual kept");
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.Settled), "state settled");
    }

    function testExecuteGlobalSettlement_RevertsWithoutDebtStateChangeWhenRepayFails() external {
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 150 ether);
        uAsset.mint(address(polend), 150 ether);
        uAsset.setRevertRepay(true);

        vm.prank(address(launcher));
        vm.expectRevert(bytes("repay failed"));
        polend.executeGlobalSettlement(VERSE_ID);

        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 100 ether, "global debt unchanged");
        assertEq(uAsset.repaidAmount(), 0, "repay reverted");
        assertEq(uAsset.burnedAmount(), 0, "burn not used");
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Locked), "state unchanged");
    }

    function testExecuteGlobalSettlement_ConsumesReserveForBoundedDustDeficit() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether - 1);
        uAsset.mint(address(polend), 100 ether - 1 + MAX_SETTLEMENT_DUST);
        seedSettlementDustStateForTest(
            address(polend), address(uAsset), uint128(MAX_SETTLEMENT_DUST), uint128(MAX_SETTLEMENT_DUST)
        );
        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        vm.expectEmit(true, true, false, true);
        emit SettlementDustReserveConsumed(VERSE_ID, address(uAsset), 1, MAX_SETTLEMENT_DUST - 1);
        vm.expectEmit(true, true, false, true);
        emit GlobalSettlementExecuted(
            VERSE_ID, address(uAsset), 100 ether, 100 ether - 1, 1, MAX_SETTLEMENT_DUST - 1, 0, 0
        );
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt");
        assertEq(reserve, uint128(MAX_SETTLEMENT_DUST - 1), "remaining reserve");
        assertEq(uAsset.repaidAmount(), 100 ether, "full debt repaid");
        assertEq(residualUAsset, 0, "no uasset residual");
        assertEq(residualMemecoin, 0, "memecoin residual");
        assertEq(uAsset.balanceOf(address(this)), treasuryBefore, "unused reserve not swept");
    }

    /// @notice Exercises the `ptAmount != 0` branch of executeGlobalSettlement that invokes the
    ///         splitter `redeemPT` callback, folding the redeemed PT uAsset into the recovered total.
    /// @dev `polAmount` is set to 0 so `_burnSettledPol` takes its zero-POL early-return path; this
    ///      avoids the mock launcher's `redeemMemecoinLiquidity`, which deliberately reverts ("unused").
    ///      The non-zero POL recovery path through `_burnSettledPol` is therefore integration-only by
    ///      mock design (see MockLauncherForPOLend.redeemMemecoinLiquidity).
    function testExecuteGlobalSettlement_RedeemsPTWhenPtAmountNonZero() external {
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);

        // recoveredUAsset = lpUAsset + burnedPolUAsset(0) + redeemedPtUAsset.
        uint256 lpUAsset = 70 ether;
        uint256 redeemedPtUAsset = 40 ether;
        uint256 totalRecovered = lpUAsset + redeemedPtUAsset;
        // polAmount = 0 avoids the POL-burn path; ptAmount > 0 exercises the redeemPT callback.
        launcher.setSettlementResult(VERSE_ID, 0, 30 ether, lpUAsset);
        splitter.setRedeemPTAmount(redeemedPtUAsset);
        uAsset.mint(address(polend), totalRecovered);

        vm.expectEmit(true, true, false, true);
        emit GlobalSettlementExecuted(
            VERSE_ID, address(uAsset), 100 ether, totalRecovered, 0, 0, totalRecovered - 100 ether, 0
        );
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        // Debt (100) fully covered by recovered (110) => 10 residual, no dust consumed.
        (uint256 residualUAsset,) = polend.residualStates(VERSE_ID);
        assertEq(residualUAsset, totalRecovered - 100 ether, "residual = recovered - debt");
        assertEq(uAsset.repaidAmount(), 100 ether, "full debt repaid");
    }

    function testExecuteGlobalSettlement_ConsumesPubliclyFundedDustReserve() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether - 2);
        uAsset.mint(address(polend), 100 ether - 2);

        uAsset.mint(ALICE, 2);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 2);
        vm.prank(ALICE);
        polend.fundSettlementDustReserve(address(uAsset), 2);

        vm.expectEmit(true, true, false, true);
        emit GlobalSettlementExecuted(VERSE_ID, address(uAsset), 100 ether, 100 ether - 2, 2, 0, 0, 0);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt");
        assertEq(reserve, 0, "reserve consumed");
        assertEq(uAsset.repaidAmount(), 100 ether, "full debt repaid");
        assertEq(residualUAsset, 0, "no uasset residual");
        assertEq(residualMemecoin, 0, "memecoin residual");
        assertEq(uAsset.balanceOf(address(polend)), 0, "no polend uasset residual");
    }

    function testExecuteGlobalSettlement_RevertsWhenDeficitExceedsGlobalReserve() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether - MAX_SETTLEMENT_DUST - 1);
        uAsset.mint(address(polend), 100 ether);
        seedSettlementDustStateForTest(
            address(polend), address(uAsset), uint128(MAX_SETTLEMENT_DUST), uint128(MAX_SETTLEMENT_DUST)
        );

        vm.prank(address(launcher));
        vm.expectRevert(
            abi.encodeWithSelector(
                IPOLend.SettlementDustInsufficient.selector, MAX_SETTLEMENT_DUST + 1, MAX_SETTLEMENT_DUST
            )
        );
        polend.executeGlobalSettlement(VERSE_ID);
    }

    function testExecuteGlobalSettlement_RevertsWhenReserveIsUnderfunded() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether - 2);
        uAsset.mint(address(polend), 100 ether);
        seedSettlementDustStateForTest(address(polend), address(uAsset), 1, uint128(MAX_SETTLEMENT_DUST));

        vm.prank(address(launcher));
        vm.expectRevert(abi.encodeWithSelector(IPOLend.SettlementDustInsufficient.selector, 2, 1));
        polend.executeGlobalSettlement(VERSE_ID);
    }

    function testExecuteGlobalSettlement_RevertsWhenReserveUnfunded() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 100 ether);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 100 ether - 1);
        uAsset.mint(address(polend), 100 ether);
        seedSettlementDustStateForTest(address(polend), address(uAsset), 0, uint128(MAX_SETTLEMENT_DUST));

        vm.prank(address(launcher));
        vm.expectRevert(abi.encodeWithSelector(IPOLend.SettlementDustInsufficient.selector, 1, 0));
        polend.executeGlobalSettlement(VERSE_ID);
    }

    function testPreRedeemPTFee_MintsToTargetAndIncreasesGlobalDebt() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        splitter.setPreRedeemBacking(10 ether);

        vm.prank(address(launcher));
        (bool success,) = address(polend)
            .call(abi.encodeWithSignature("preRedeemPTFee(uint256,uint256,address)", VERSE_ID, 25 ether, BOB));

        assertTrue(success, "preRedeemPTFee");
        assertEq(splitter.preRedeemCallCount(), 1, "splitter preRedeem called");
        assertEq(splitter.lastPreRedeemVerseId(), VERSE_ID, "verse id");
        assertEq(splitter.lastPreRedeemPTAmount(), 25 ether, "pt amount");
        assertEq(uAsset.balanceOf(BOB), 10 ether, "minted uAsset");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 10 ether, "global debt increased");
    }

    function testPreRedeemPTFee_EmitsPreRedeemPTFee() external {
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        splitter.setPreRedeemBacking(10 ether);

        vm.expectEmit(true, true, false, true);
        emit PreRedeemPTFee(VERSE_ID, address(uAsset), 25 ether, 10 ether, BOB);
        vm.prank(address(launcher));
        polend.preRedeemPTFee(VERSE_ID, 25 ether, BOB);
    }

    function testPreRedeemPTFee_MintHookObservesDebtAlreadyIncreased() external {
        HookedBurnableMockERC20 hookedUAsset = new HookedBurnableMockERC20("HOOK", "HOOK");
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedMarketUAssetForTest(address(polend), VERSE_ID, address(hookedUAsset));
        splitter.setPreRedeemBacking(10 ether);
        hookedUAsset.expectMintDebt(address(polend), 10 ether);

        vm.prank(address(launcher));
        polend.preRedeemPTFee(VERSE_ID, 25 ether, BOB);

        assertEq(hookedUAsset.balanceOf(BOB), 10 ether, "minted uAsset");
        assertEq(polend.getTotalDebtByUAsset(address(hookedUAsset)), 10 ether, "global debt");
    }

    function testBurnPreRedeemedBacking_RepaysSplitterBackingAndReducesGlobalDebt() external {
        seedGlobalDebtForTest(address(polend), address(uAsset), 40 ether);
        uAsset.mint(address(splitter), 40 ether);

        vm.prank(address(splitter));
        (bool success,) =
            address(polend).call(abi.encodeWithSignature("burnPreRedeemedBacking(uint256,uint256)", VERSE_ID, 40 ether));

        assertTrue(success, "burnPreRedeemedBacking");
        assertEq(uAsset.repaidAmount(), 40 ether, "backing repaid");
        assertEq(uAsset.lastRepayAccount(), address(splitter), "repay account");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt reduced");
    }

    function testBurnPreRedeemedBacking_RepayHookObservesDebtAlreadyDecreased() external {
        HookedBurnableMockERC20 hookedUAsset = new HookedBurnableMockERC20("HOOK", "HOOK");
        seedMarketUAssetForTest(address(polend), VERSE_ID, address(hookedUAsset));
        seedGlobalDebtForTest(address(polend), address(hookedUAsset), 40 ether);
        hookedUAsset.mint(address(splitter), 40 ether);
        hookedUAsset.expectRepayDebt(address(polend), 0);

        vm.prank(address(splitter));
        polend.burnPreRedeemedBacking(VERSE_ID, 40 ether);

        assertEq(hookedUAsset.repaidAmount(), 40 ether, "backing repaid");
        assertEq(polend.getTotalDebtByUAsset(address(hookedUAsset)), 0, "global debt");
    }

    function testExecuteGlobalSettlement_DoesNotCountInterestTowardDebtCoverage() external {
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        launcher.setSettlementResult(VERSE_ID, 0, 0, 90 ether);

        uAsset.mint(address(polend), 100 ether);

        vm.prank(address(launcher));
        vm.expectRevert(abi.encodeWithSelector(IPOLend.SettlementDustInsufficient.selector, 10 ether, 0));
        polend.executeGlobalSettlement(VERSE_ID);
    }

    function testLeveragedGenesis_DifferentVersesUseTheirOwnUAsset() external {
        polend.setMaxSettlementDustReserve(address(otherUAsset), uint128(MAX_SETTLEMENT_DUST));
        otherUAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        otherUAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        polend.leveragedGenesis(OTHER_VERSE_ID, 10 ether, ALICE);

        assertEq(otherUAsset.balanceOf(address(polend)), 10 ether, "other verse interest escrowed in its own asset");
        assertEq(uAsset.balanceOf(address(polend)), 0, "default uAsset untouched");
    }

    function testMarkRefundable_OnlyMovesGenesisMarketToRefund() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        vm.expectEmit(true, false, false, true);
        emit MarketRefundable(VERSE_ID);
        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.Refund), "refund state");
        assertEq(uAsset.balanceOf(address(polend)), 10 ether, "interest remains refundable");
    }

    function testRecordLeveragedYT_RecordsOnceAfterFinalize() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);

        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);

        vm.expectEmit(true, true, false, true);
        emit LeveragedYTRecorded(VERSE_ID, address(yt), 100 ether);
        vm.prank(address(launcher));
        polend.recordLeveragedYT(VERSE_ID, address(yt), 100 ether);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(market.yt, address(yt), "yt");
        assertEq(market.totalLeveragedYT, 100 ether, "total yt");

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.recordLeveragedYT(VERSE_ID, address(yt), 100 ether);
    }

    function testClaimLeveragedYT_SucceedsInSettledStateAfterGlobalSettlement() external {
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        uAsset.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 10 ether, ALICE);

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
        vm.prank(address(launcher));
        polend.recordLeveragedYT(VERSE_ID, address(yt), 100 ether);

        launcher.setSettlementResult(VERSE_ID, 0, 0, 150 ether);
        uAsset.mint(address(polend), 150 ether);
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.Settled), "settled");

        yt.mint(address(polend), 100 ether);
        vm.prank(ALICE);
        assertEq(_claimLeveragedYT(VERSE_ID, CAROL), 100 ether, "settled yt claim");
        assertEq(yt.balanceOf(CAROL), 100 ether, "recipient");

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    function testClaimLeveragedYTAndClaimResidual_AreIndependentForSameUser() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 100 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 10 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);
        yt.mint(address(polend), 100 ether);

        vm.prank(ALICE);
        assertEq(_claimLeveragedYT(VERSE_ID, CAROL), 100 ether, "yt");
        assertEq(yt.balanceOf(CAROL), 100 ether, "yt recipient");

        vm.prank(ALICE);
        (uint256 uAssetAmount, uint256 memecoinAmount) = _claimResidual(VERSE_ID, CAROL);
        assertEq(uAssetAmount, 200 ether, "residual uAsset");
        assertEq(memecoinAmount, 100 ether, "residual memecoin");
        assertEq(uAsset.balanceOf(CAROL), 200 ether, "uAsset recipient");
        assertEq(memecoin.balanceOf(CAROL), 100 ether, "memecoin recipient");

        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimLeveragedYT(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
        vm.prank(ALICE);
        _expectLowLevelRevert(
            abi.encodeWithSignature("claimResidual(uint256,address)", VERSE_ID, BOB), IPOLend.InvalidClaim.selector
        );
    }

    /// @notice Non-launcher callers must be rejected by the `onlyLauncher` guard on all four
    ///         launcher-only entry points. The modifier fires before any body logic, so state does
    ///         not matter; a fresh unregistered verse is used for `registerLendMarket` to avoid any
    ///         future body change masking the revert.
    function testOnlyLauncher_GuardsRejectNonLauncherCallers() external {
        uint256 freshVerseId = OTHER_VERSE_ID + 100;

        // registerLendMarket: use a fresh, unregistered verse so the PermissionDenied modifier is
        // the only guard that can fire.
        vm.startPrank(ALICE);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.registerLendMarket(freshVerseId);

        // markRefundable: modifier fires before the Genesis-state check.
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.markRefundable(VERSE_ID);

        // recordLeveragedYT: modifier fires before the Locked-state / yt-zero check.
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.recordLeveragedYT(VERSE_ID, address(yt), 100 ether);

        // finalizeLeveragedGenesis: modifier fires before the Genesis-state / debt check.
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.finalizeLeveragedGenesis(VERSE_ID);
        vm.stopPrank();
    }

    /// @notice markRefundable is only valid for markets still in Genesis; a market left in the
    ///         None state (default setUp) must revert with InvalidState when called by the launcher.
    function testMarkRefundable_RevertsWhenMarketNotInGenesisState() external {
        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.None), "precondition: none state");

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.markRefundable(VERSE_ID);
    }

    /// @notice finalizeLeveragedGenesis is only valid for markets still in Genesis; a market left
    ///         in the None state (default setUp) must revert with InvalidState when called by the launcher.
    function testFinalizeLeveragedGenesis_RevertsWhenMarketNotInGenesisState() external {
        IPOLend.LendMarket memory market = polend.getLendMarket(VERSE_ID);
        assertEq(uint256(market.state), uint256(IPOLend.MarketState.None), "precondition: none state");

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.finalizeLeveragedGenesis(VERSE_ID);
    }

    /// @notice claimLeveragedYT emits ClaimLeveragedYT with all three address/verseId fields indexed.
    /// @dev Mirrors testClaimLeveragedYT_MarksCallerAndTransfersToRecipient amounts: ALICE holds
    ///      10/40 of total interest against 400 totalLeveragedYT => 100e18 YT.
    function testClaimLeveragedYT_EmitsClaimLeveragedYTEvent() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 30 ether);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 40 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 400 ether);
        yt.mint(address(polend), 400 ether);

        vm.expectEmit(true, true, true, true);
        emit ClaimLeveragedYT(VERSE_ID, ALICE, CAROL, 100 ether);
        vm.prank(ALICE);
        _claimLeveragedYT(VERSE_ID, CAROL);
    }

    /// @notice claimResidual emits ClaimResidual with verseId/user/to indexed plus both payout fields.
    /// @dev Mirrors testClaimResidual_MarksCallerAndTransfersToRecipient amounts: ALICE holds
    ///      10/40 of total interest against (200 uAsset, 100 memecoin) => 50e18 / 25e18.
    function testClaimResidual_EmitsClaimResidualEvent() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, BOB, 30 ether);
        seedResidualForTest(address(polend), VERSE_ID, 200 ether, 100 ether, 40 ether);
        uAsset.mint(address(polend), 200 ether);
        memecoin.mint(address(polend), 100 ether);

        vm.expectEmit(true, true, true, true);
        emit ClaimResidual(VERSE_ID, ALICE, CAROL, 50 ether, 25 ether);
        vm.prank(ALICE);
        _claimResidual(VERSE_ID, CAROL);
    }

    /// @notice The credit-funded genesis path is also gated by whenNotPaused.
    /// @dev Mirrors testLeveragedGenesis_RevertsWhenPaused but routes through the credit factory.
    function testLeveragedGenesisWithCredit_RevertsWhenPaused() external {
        _setupCreditPath(ALICE, 10 ether);

        polend.pause();

        vm.prank(ALICE);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
    }

    /// @notice When the launcher over-funds a reserve already at capacity, `capacity == 0` so
    ///         `credited == 0` and the skip-SSTORE branch leaves `reserve` unchanged; the full
    ///         `amount` spills to the treasury as excess. Only the launcher may over-fund.
    function testFundSettlementDustReserve_LauncherExcessSpillsFullyWhenReserveAtCap() external {
        // Precondition: reserve already saturated at the cap => capacity == 0.
        seedSettlementDustStateForTest(
            address(polend), address(uAsset), uint128(MAX_SETTLEMENT_DUST), uint128(MAX_SETTLEMENT_DUST)
        );

        uint256 amount = MAX_SETTLEMENT_DUST + 5;
        uAsset.mint(address(launcher), amount);
        vm.prank(address(launcher));
        uAsset.approve(address(polend), amount);
        // Treasury is address(this); record it before the excess spill to assert the delta.
        uint256 treasuryBefore = uAsset.balanceOf(address(this));

        // capacity = 0 => credited = min(amount, 0) = 0, excess = amount - 0 = amount.
        vm.expectEmit(true, true, false, true);
        emit SettlementDustReserveFunded(address(uAsset), address(launcher), amount, 0, amount);
        vm.prank(address(launcher));
        polend.fundSettlementDustReserve(address(uAsset), amount);

        // Skip-SSTORE branch: reserve must stay at the cap (unchanged).
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        assertEq(reserve, uint128(MAX_SETTLEMENT_DUST), "reserve unchanged at cap");
        // Full amount spilled to the treasury.
        assertEq(uAsset.balanceOf(address(this)) - treasuryBefore, amount, "full excess to treasury");
        assertEq(uAsset.balanceOf(address(launcher)), 0, "launcher fully debited");
    }

    function _claimLeveragedYT(uint256 verseId, address to) internal returns (uint256 amount) {
        (bool success, bytes memory data) =
            address(polend).call(abi.encodeWithSignature("claimLeveragedYT(uint256,address)", verseId, to));
        assertTrue(success, "claimLeveragedYT call");
        amount = abi.decode(data, (uint256));
    }

    function _claimRefund(uint256 verseId, address to) internal returns (uint256 amount) {
        (bool success, bytes memory data) =
            address(polend).call(abi.encodeWithSignature("claimRefund(uint256,address)", verseId, to));
        assertTrue(success, "claimRefund call");
        amount = abi.decode(data, (uint256));
    }

    function _claimResidual(uint256 verseId, address to)
        internal
        returns (uint256 uAssetAmount, uint256 memecoinAmount)
    {
        (bool success, bytes memory data) = address(polend)
            .call(abi.encodeWithSignature("claimResidual(uint256,address)", verseId, to));
        assertTrue(success, "claimResidual call");
        (uAssetAmount, memecoinAmount) = abi.decode(data, (uint256, uint256));
    }

    function _getTotalDebtByUAsset(address uAsset_) internal returns (uint256 amount) {
        (bool success, bytes memory data) =
            address(polend).call(abi.encodeWithSignature("getTotalDebtByUAsset(address)", uAsset_));
        assertTrue(success, "getTotalDebtByUAsset call");
        amount = abi.decode(data, (uint256));
    }

    function _getLeveragedDebtInfo(uint256 verseId) internal returns (IPOLend.LeveragedDebtInfo memory info) {
        (bool success, bytes memory data) =
            address(polend).call(abi.encodeWithSignature("getLeveragedDebtInfo(uint256)", verseId));
        assertTrue(success, "getLeveragedDebtInfo call");
        info = abi.decode(data, (IPOLend.LeveragedDebtInfo));
    }

    // --- Credit debt sub-cap & real leveraged interest views ---

    function testInitialize_CreditDebtCapRatioBounds() external {
        POLendUpgradeable zeroPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e17, 10e18, address(this), address(launcher), address(splitter), 0
        );
        assertEq(zeroPolend.creditDebtCapRatio(), 0, "ratio 0 allowed");

        POLendUpgradeable fullPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e17, 10e18, address(this), address(launcher), address(splitter), 10000
        );
        assertEq(fullPolend.creditDebtCapRatio(), 10000, "ratio 10000 allowed");

        POLendUpgradeable invalidImpl = new POLendUpgradeable();
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        _deployPOLendWithRatio(invalidImpl, 1e17, 10e18, address(this), address(launcher), address(splitter), 10001);
    }

    function testSetCreditDebtCapRatio_OnlyOwnerBoundsAndEvent() external {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("OwnableUnauthorizedAccount(address)")), ALICE));
        polend.setCreditDebtCapRatio(5000);

        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.setCreditDebtCapRatio(10001);

        vm.expectEmit(false, false, false, true);
        emit CreditDebtCapRatioChanged(10000, 5000);
        polend.setCreditDebtCapRatio(5000);
        assertEq(polend.creditDebtCapRatio(), 5000, "updated to 5000");

        vm.expectEmit(false, false, false, true);
        emit CreditDebtCapRatioChanged(5000, 0);
        polend.setCreditDebtCapRatio(0);
        assertEq(polend.creditDebtCapRatio(), 0, "updated to 0");

        vm.expectEmit(false, false, false, true);
        emit CreditDebtCapRatioChanged(0, 10000);
        polend.setCreditDebtCapRatio(10000);
        assertEq(polend.creditDebtCapRatio(), 10000, "raised back to 10000");
    }

    function testSetCreditDebtCapRatio_LoweringIsNonRetroactiveAndFinalizeProceeds() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 600 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 600 ether, ALICE);

        polend.setCreditDebtCapRatio(2000);
        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.creditDebtCap, 2_000 ether, "lowered credit cap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "no remaining credit");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, ALICE);

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
        assertEq(credit.burnedAmount(), 600 ether, "existing credit burned on finalize");
    }

    function testSetCreditDebtCapRatio_LoweringAndZeroRatioDoNotBlockClaimRefund() external {
        // Verse 1: ratio lowered below existing credit debt (2_000 ether < 6_000 ether).
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 600 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 600 ether, ALICE);

        polend.setCreditDebtCapRatio(2000);
        assertEq(polend.getLeveragedDebtInfo(VERSE_ID).remainingAdditionalCreditInterest, 0, "no remaining credit");

        vm.prank(address(launcher));
        polend.markRefundable(VERSE_ID);
        vm.prank(ALICE);
        assertEq(_claimRefund(VERSE_ID, CAROL), 0, "no real refund");
        assertEq(credit.balanceOf(ALICE), 600 ether, "full credit refunded to caller after lowering ratio");
        assertEq(credit.balanceOf(CAROL), 0, "no credit sent to recipient argument");
        assertEq(credit.balanceOf(address(polend)), 0, "escrow cleared for lowered ratio verse");

        // Verse 2: ratio set to 0 after credit is already escrowed.
        uint256 verseZero = 403;
        launcher.setVerseUAsset(verseZero, address(uAsset));
        launcher.setGenesisFunds(verseZero, 1_000 ether);
        vm.prank(address(launcher));
        polend.registerLendMarket(verseZero);

        polend.setCreditDebtCapRatio(10000);
        credit.mint(BOB, 250 ether);
        vm.prank(BOB);
        credit.approve(address(polend), 250 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(verseZero, 250 ether, BOB);

        polend.setCreditDebtCapRatio(0);
        vm.prank(address(launcher));
        polend.markRefundable(verseZero);
        vm.prank(BOB);
        assertEq(_claimRefund(verseZero, CAROL), 0, "no real refund at zero ratio");
        assertEq(credit.balanceOf(BOB), 250 ether, "full credit refunded to caller after ratio zeroed");
        assertEq(credit.balanceOf(ALICE), 600 ether, "first caller credit already returned");
        assertEq(credit.balanceOf(CAROL), 0, "no credit sent to recipient argument");
        assertEq(credit.balanceOf(address(polend)), 0, "escrow cleared for zero ratio verse");
    }

    function testCreditDebtCap_SaturatedRawDebtCapClampsToAggregateCap() external {
        // Choose minTotalFund > type(uint128).max + 2 with MAX_LEVERAGED_DEBT_FACTOR so
        // _mulDiv1e18Saturating returns type(uint256).max and aggregateDebtCap becomes the binding cap.
        uint256 verseId = 404;
        uint256 rate = 0.5 ether;
        uint256 ratio = 3333;
        uint256 normalFunds = 1_000 ether;
        uint256 minTotalFund = uint256(type(uint128).max) + 10;
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(),
            rate,
            MAX_LEVERAGED_DEBT_FACTOR,
            address(this),
            address(launcher),
            address(splitter),
            ratio
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, normalFunds);
        launcher.setFundMetaData(address(uAsset), minTotalFund, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        uint256 expectedAggregateCap = uint256(type(uint128).max) - normalFunds;
        uint256 expectedCreditCap = Math.mulDiv(expectedAggregateCap, ratio, 10000);
        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(info.debtCap, expectedAggregateCap, "clamped aggregate debt cap");
        assertEq(info.creditDebtCap, expectedCreditCap, "credit cap derived from clamped debt cap");

        credit.mint(ALICE, info.remainingAdditionalCreditInterest + 1);
        vm.prank(ALICE);
        credit.approve(address(localPolend), info.remainingAdditionalCreditInterest + 1);
        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, info.remainingAdditionalCreditInterest, ALICE);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);
    }

    function testCreditDebtCap_ZeroOrderDependencyAtZeroNormalFunds() external {
        launcher.setGenesisFunds(VERSE_ID, 0);
        polend.setCreditDebtCapRatio(5000);
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 501 ether);

        // debtCapBase = minTotalFund = 1000 ether, debtCap = 10000 ether, creditDebtCap = 5000 ether.
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 500 ether, ALICE);
        assertEq(credit.balanceOf(address(polend)), 500 ether, "credit accepted with zero normal funds");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, ALICE);
    }

    function testCreditDebtCap_ZeroRatioBlocksNewCreditOnly() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 20 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);

        polend.setCreditDebtCapRatio(0);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, ALICE);

        uAsset.mint(BOB, 10 ether);
        vm.prank(BOB);
        uAsset.approve(address(polend), 10 ether);
        vm.prank(BOB);
        assertEq(polend.leveragedGenesis(VERSE_ID, 10 ether, BOB), 100 ether, "real leverage still works");

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
        assertEq(credit.burnedAmount(), 10 ether, "existing credit finalized");
    }

    function testCreditDebtCap_CreditFullDoesNotBlockRealLeverage() external {
        polend.setCreditDebtCapRatio(5000);
        _setupCreditPath(ALICE, 501 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 500 ether, ALICE);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, ALICE);

        uAsset.mint(BOB, 501 ether);
        vm.prank(BOB);
        uAsset.approve(address(polend), 501 ether);
        vm.prank(BOB);
        assertEq(polend.leveragedGenesis(VERSE_ID, 500 ether, BOB), 5_000 ether, "real fills remaining cap");

        vm.prank(BOB);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        polend.leveragedGenesis(VERSE_ID, 1, BOB);
    }

    function testCreditDebtCap_ErrorPrecedence_InvalidConfigThenDebtCapThenCreditDebtCap() external {
        // Case 1: aggregate cap violated => InvalidConfig (even with ratio == 0).
        uint256 verseAgg = 401;
        POLendUpgradeable localAgg = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e18, 2e18, address(this), address(launcher), address(splitter), 0
        );
        launcher.setVerseUAsset(verseAgg, address(uAsset));
        launcher.setGenesisFunds(verseAgg, type(uint128).max);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localAgg.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localAgg.registerLendMarket(verseAgg);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localAgg.setCredit(address(uAsset), address(credit));
        credit.mint(ALICE, 200);
        vm.prank(ALICE);
        credit.approve(address(localAgg), 200);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localAgg.leveragedGenesisWithCredit(verseAgg, 1, ALICE);

        // Case 2: aggregate ok, total debt cap violated => DebtCapExceeded (even with ratio == 0).
        uint256 verseDebt = 402;
        launcher.setVerseUAsset(verseDebt, address(uAsset));
        launcher.setGenesisFunds(verseDebt, 0);
        launcher.setFundMetaData(address(uAsset), 100, 1);
        vm.prank(address(launcher));
        localAgg.registerLendMarket(verseDebt);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        localAgg.leveragedGenesisWithCredit(verseDebt, 201, ALICE);

        // Case 3: aggregate ok, total debt cap ok, credit sub-cap violated => CreditDebtCapExceeded.
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        localAgg.leveragedGenesisWithCredit(verseDebt, 1, ALICE);
    }

    function testGetTotalRealLeveragedInterest_UnregisteredAndMixed() external {
        assertEq(polend.getTotalRealLeveragedInterest(999), 0, "unregistered returns zero");

        uAsset.mint(ALICE, 12 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 12 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 12 ether, ALICE);

        _setupCreditPath(BOB, 7 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 7 ether, BOB);

        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 19 ether, "total interest");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 7 ether, "credit interest");
        assertEq(polend.getTotalRealLeveragedInterest(VERSE_ID), 12 ether, "real interest");
        assertEq(
            polend.getTotalRealLeveragedInterest(VERSE_ID),
            polend.getTotalLeveragedInterest(VERSE_ID) - polend.getTotalCreditInterest(VERSE_ID),
            "matches difference"
        );
    }

    function testGetLeveragedDebtInfo_StateMatrix() external {
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.getLeveragedDebtInfo(999);

        polend.setCreditDebtCapRatio(5000);
        // None with maxReserve == 0: totals/rate populated, capacity zeroed.
        seedSettlementDustStateForTest(address(polend), address(uAsset), 0, 0);
        IPOLend.LeveragedDebtInfo memory noneNoReserve = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(noneNoReserve.interestRate, 1e17, "none no-reserve rate");
        assertEq(noneNoReserve.totalLeveragedInterest, 0, "none no-reserve total interest");
        assertEq(noneNoReserve.totalRealLeveragedInterest, 0, "none no-reserve real interest");
        assertEq(noneNoReserve.totalCreditInterest, 0, "none no-reserve credit interest");
        assertEq(noneNoReserve.totalLeveragedDebt, 0, "none no-reserve debt");
        assertEq(noneNoReserve.debtCap, 0, "none no-reserve debtCap");
        assertEq(noneNoReserve.remainingAdditionalInterest, 0, "none no-reserve remaining");
        assertEq(noneNoReserve.creditDebtCap, 0, "none no-reserve creditDebtCap");
        assertEq(noneNoReserve.remainingAdditionalCreditInterest, 0, "none no-reserve remaining credit");

        // None with maxReserve > 0 and launcher stage != Genesis: all 4 capacity fields zero.
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Locked);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 0, 0, 0, 0);
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Genesis);

        // Populate mixed Genesis state.
        uAsset.mint(ALICE, 20 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 20 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 20 ether, ALICE);
        _setupCreditPath(BOB, 10 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, BOB);

        IPOLend.LeveragedDebtInfo memory genesisInfo = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(genesisInfo.totalLeveragedInterest, 30 ether, "genesis total");
        assertEq(genesisInfo.totalRealLeveragedInterest, 20 ether, "genesis real");
        assertEq(genesisInfo.totalCreditInterest, 10 ether, "genesis credit");
        assertEq(genesisInfo.totalLeveragedDebt, 300 ether, "genesis debt");
        assertEq(genesisInfo.debtCap, 10_000 ether, "genesis debtCap");
        assertEq(genesisInfo.remainingAdditionalInterest, 970 ether, "genesis remaining");
        assertEq(genesisInfo.creditDebtCap, 5_000 ether, "genesis creditDebtCap");
        assertEq(genesisInfo.remainingAdditionalCreditInterest, 490 ether, "genesis remaining credit");

        // Genesis with maxReserve > 0 and launcher stage != Genesis: all 4 capacity fields zero.
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Locked);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 30 ether, 20 ether, 10 ether, 300 ether);
        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Genesis);

        // Genesis with maxReserve > 0 and actualNormalFunds >= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS: zero capacity.
        launcher.setGenesisFunds(VERSE_ID, type(uint128).max);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 30 ether, 20 ether, 10 ether, 300 ether);
        launcher.setGenesisFunds(VERSE_ID, 1_000 ether);

        // Closed states with maxReserve > 0: totals/rate stay populated, 4 capacity fields zero.
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 30 ether, 20 ether, 10 ether, 300 ether);

        seedResidualForTest(address(polend), VERSE_ID, 0, 0, 30 ether);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 30 ether, 20 ether, 10 ether, 300 ether);

        setRefundStateForTest(address(polend), VERSE_ID);
        _assertClosedDebtInfo(polend.getLeveragedDebtInfo(VERSE_ID), 30 ether, 20 ether, 10 ether, 300 ether);
    }

    function _assertClosedDebtInfo(
        IPOLend.LeveragedDebtInfo memory info,
        uint256 totalInterest,
        uint256 realInterest,
        uint256 creditInterest,
        uint256 totalDebt
    ) internal pure {
        assertEq(info.totalLeveragedInterest, totalInterest, "closed total interest");
        assertEq(info.totalRealLeveragedInterest, realInterest, "closed real interest");
        assertEq(info.totalCreditInterest, creditInterest, "closed credit interest");
        assertEq(info.totalLeveragedDebt, totalDebt, "closed debt");
        assertEq(info.interestRate, 1e17, "closed rate");
        assertEq(info.debtCap, 0, "closed debtCap");
        assertEq(info.remainingAdditionalInterest, 0, "closed remaining");
        assertEq(info.creditDebtCap, 0, "closed creditDebtCap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "closed remaining credit");
    }

    function testFuzz_RemainingAdditionalCreditInterest_WeiExact(
        uint256 rateSeed,
        uint256 ratioSeed,
        uint256 normalFundsSeed,
        uint256 minTotalFundSeed,
        uint256 debtFactorSeed,
        uint256 realInterestSeed,
        uint256 creditInterestSeed,
        bool clampScenario
    ) external {
        uint256 rate = bound(rateSeed, 1, 1e18);
        uint256 ratio = bound(ratioSeed, 0, 10000);
        uint256 minDebtFactor = Math.mulDiv(1e36, 1, rate, Math.Rounding.Ceil);
        uint256 debtFactor = bound(debtFactorSeed, minDebtFactor, MAX_LEVERAGED_DEBT_FACTOR);

        uint256 normalFunds;
        uint256 minTotalFund;
        if (clampScenario) {
            normalFunds = bound(normalFundsSeed, 0, type(uint128).max);
            minTotalFund = uint256(type(uint128).max) + 1 + bound(minTotalFundSeed, 0, 1e30);
        } else {
            normalFunds = bound(normalFundsSeed, 0, 1_000_000 ether);
            minTotalFund = bound(minTotalFundSeed, 1, 1_000_000 ether);
        }

        uint256 verseId = 900;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), rate, debtFactor, address(this), address(launcher), address(localSplitter), ratio
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, normalFunds);
        launcher.setFundMetaData(address(uAsset), minTotalFund, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        IPOLend.LeveragedDebtInfo memory initInfo = localPolend.getLeveragedDebtInfo(verseId);
        uint256 existingReal = initInfo.remainingAdditionalInterest > 0
            ? bound(realInterestSeed, 0, initInfo.remainingAdditionalInterest)
            : 0;
        if (existingReal > 0) {
            uAsset.mint(BOB, existingReal);
            vm.prank(BOB);
            uAsset.approve(address(localPolend), existingReal);
            vm.prank(BOB);
            localPolend.leveragedGenesis(verseId, existingReal, BOB);
        }

        IPOLend.LeveragedDebtInfo memory afterReal = localPolend.getLeveragedDebtInfo(verseId);
        uint256 existingCredit = afterReal.remainingAdditionalCreditInterest > 0
            ? bound(creditInterestSeed, 0, afterReal.remainingAdditionalCreditInterest)
            : 0;
        if (existingCredit > 0) {
            credit.mint(ALICE, existingCredit);
            vm.prank(ALICE);
            credit.approve(address(localPolend), existingCredit);
            vm.prank(ALICE);
            localPolend.leveragedGenesisWithCredit(verseId, existingCredit, ALICE);
        }

        IPOLend.LeveragedDebtInfo memory info = localPolend.getLeveragedDebtInfo(verseId);
        uint256 expectedTotalInterest = existingReal + existingCredit;
        uint256 aggregateDebtCap = uint256(type(uint128).max) - normalFunds;
        uint256 rawDebtCap = _expectedRawDebtCap(debtFactor, normalFunds > minTotalFund ? normalFunds : minTotalFund);
        uint256 expectedDebtCap = Math.min(rawDebtCap, aggregateDebtCap);
        uint256 expectedCreditDebtCap = Math.mulDiv(expectedDebtCap, ratio, 10000);
        uint256 expectedRemainingTotal = _expectedMaxTotalInterest(expectedDebtCap, rate) > expectedTotalInterest
            ? _expectedMaxTotalInterest(expectedDebtCap, rate) - expectedTotalInterest
            : 0;
        uint256 expectedRemainingCreditSub = _expectedMaxTotalInterest(expectedCreditDebtCap, rate) > existingCredit
            ? _expectedMaxTotalInterest(expectedCreditDebtCap, rate) - existingCredit
            : 0;
        uint256 expectedRemainingCredit = Math.min(expectedRemainingTotal, expectedRemainingCreditSub);

        assertEq(info.totalLeveragedInterest, expectedTotalInterest, "total interest matches");
        assertEq(info.totalRealLeveragedInterest, existingReal, "real interest matches");
        assertEq(info.totalCreditInterest, existingCredit, "credit interest matches");
        assertEq(info.totalLeveragedDebt, Math.mulDiv(expectedTotalInterest, 1e18, rate), "total debt matches");
        assertEq(info.interestRate, rate, "interest rate matches");
        assertEq(info.debtCap, expectedDebtCap, "debtCap matches effective cap");
        assertEq(info.remainingAdditionalInterest, expectedRemainingTotal, "remaining total interest matches");
        assertEq(info.creditDebtCap, expectedCreditDebtCap, "creditDebtCap matches ratio");
        assertEq(info.remainingAdditionalCreditInterest, expectedRemainingCredit, "remaining credit interest matches");
        assertEq(localPolend.getTotalRealLeveragedInterest(verseId), existingReal, "real getter matches");

        // Independent forward-cap sanity checks on the inverse headroom formula.
        uint256 maxTotalInterest = expectedTotalInterest + expectedRemainingTotal;
        assertLe(Math.mulDiv(maxTotalInterest, 1e18, rate), expectedDebtCap, "remaining total stays within cap");
        assertGt(Math.mulDiv(maxTotalInterest + 1, 1e18, rate), expectedDebtCap, "remaining total + 1 exceeds cap");

        if (info.remainingAdditionalCreditInterest > 0) {
            credit.mint(ALICE, info.remainingAdditionalCreditInterest + 1);
            vm.prank(ALICE);
            credit.approve(address(localPolend), info.remainingAdditionalCreditInterest + 1);
            vm.prank(ALICE);
            localPolend.leveragedGenesisWithCredit(verseId, info.remainingAdditionalCreditInterest, ALICE);
            IPOLend.LeveragedDebtInfo memory exactFilled = localPolend.getLeveragedDebtInfo(verseId);
            assertEq(
                exactFilled.remainingAdditionalCreditInterest,
                0,
                "exact credit headroom deposit exhausts remaining credit interest"
            );
            assertEq(
                exactFilled.totalCreditInterest,
                existingCredit + info.remainingAdditionalCreditInterest,
                "exact fill credit total matches"
            );
            assertLe(
                Math.mulDiv(exactFilled.totalCreditInterest, 1e18, rate),
                exactFilled.creditDebtCap,
                "exact fill implied credit debt stays within creditDebtCap"
            );
        } else {
            credit.mint(ALICE, 1);
            vm.prank(ALICE);
            credit.approve(address(localPolend), 1);
        }

        // Exact +1 wei beyond remainingAdditionalCreditInterest must revert with the exact cap error
        // dictated by POLendUpgradeable's check precedence: aggregate cap -> raw debt cap -> credit sub-cap.
        uint256 nextTotalInterest = existingReal + existingCredit + info.remainingAdditionalCreditInterest + 1;
        uint256 nextCreditInterest = existingCredit + info.remainingAdditionalCreditInterest + 1;
        uint256 previewTotalDebt = Math.mulDiv(nextTotalInterest, 1e18, rate);
        uint256 previewCreditDebt = Math.mulDiv(nextCreditInterest, 1e18, rate);
        bytes4 expectedSel;
        if (previewTotalDebt > aggregateDebtCap) {
            expectedSel = IPOLend.InvalidConfig.selector;
        } else if (previewTotalDebt > rawDebtCap) {
            expectedSel = IPOLend.DebtCapExceeded.selector;
        } else if (previewCreditDebt > info.creditDebtCap) {
            expectedSel = IPOLend.CreditDebtCapExceeded.selector;
        } else {
            revert("expected cap revert");
        }

        vm.prank(ALICE);
        (bool ok, bytes memory ret) =
            address(localPolend).call(abi.encodeCall(IPOLend.leveragedGenesisWithCredit, (verseId, 1, ALICE)));
        assertFalse(ok, "remaining + 1 must revert");
        assertEq(bytes4(ret), expectedSel, "exact cap revert selector");
    }

    function _expectedMaxTotalInterest(uint256 cap, uint256 rate) internal pure returns (uint256) {
        return ((cap + 1) * rate - 1) / 1e18;
    }

    function _expectedRawDebtCap(uint256 a, uint256 b) internal pure returns (uint256) {
        // Independent saturation check: floor(a*b / 1e18) saturates to type(uint256).max iff
        // a*b >= type(uint256).max * 1e18, compared in 512-bit space via Math.mul512.
        (uint256 prod1, uint256 prod0) = Math.mul512(a, b);
        (uint256 max1, uint256 max0) = Math.mul512(type(uint256).max, 1e18);
        if (prod1 > max1 || (prod1 == max1 && prod0 >= max0)) return type(uint256).max;
        return Math.mulDiv(a, b, 1e18);
    }

    function testSetLeveragedDebtFactor_LoweringMidGenesisZeroesRemainingCreditCapacity() external {
        uint256 verseId = 901;
        MockSplitterForPOLend localSplitter = new MockSplitterForPOLend();
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e17, 20e18, address(this), address(launcher), address(localSplitter), 5000
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        uint256 realInterest = 600 ether;
        uAsset.mint(BOB, realInterest);
        vm.prank(BOB);
        uAsset.approve(address(localPolend), realInterest);
        vm.prank(BOB);
        localPolend.leveragedGenesis(verseId, realInterest, BOB);

        uint256 creditInterest = 500 ether;
        credit.mint(ALICE, creditInterest + 1);
        vm.prank(ALICE);
        credit.approve(address(localPolend), creditInterest + 1);
        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, creditInterest, ALICE);

        IPOLend.LeveragedDebtInfo memory beforeLower = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(beforeLower.debtCap, 20_000 ether, "factor 20x debt cap");
        assertEq(beforeLower.creditDebtCap, 10_000 ether, "factor 20x credit cap");
        assertGt(beforeLower.remainingAdditionalCreditInterest, 0, "credit headroom before lowering");

        // Lower from 20x to 10x (still valid: 10e18 * 1e17 == 1e36).
        localPolend.setLeveragedDebtFactor(10e18);

        IPOLend.LeveragedDebtInfo memory afterLower = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(afterLower.debtCap, 10_000 ether, "factor 10x debt cap");
        assertEq(afterLower.creditDebtCap, 5_000 ether, "factor 10x credit cap");
        assertEq(afterLower.totalLeveragedInterest, 1_100 ether, "existing total interest untouched");
        assertEq(afterLower.remainingAdditionalInterest, 0, "total headroom zeroed by lowering");
        assertEq(afterLower.remainingAdditionalCreditInterest, 0, "credit headroom zeroed by lowering");

        // Subsequent credit entry must revert with DebtCapExceeded (total cap precedes sub-cap).
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.DebtCapExceeded.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);

        // Lowering the debt factor is non-retroactive for finalize: existing credit still burns.
        vm.prank(address(launcher));
        localPolend.finalizeLeveragedGenesis(verseId);
        assertEq(
            uint256(localPolend.getLendMarket(verseId).state),
            uint256(IPOLend.MarketState.Locked),
            "lowered factor still finalizes"
        );
        assertEq(localPolend.getTotalLeveragedDebt(verseId), 11_000 ether, "aggregate debt preserved");
        assertEq(credit.balanceOf(address(localPolend)), 0, "credit escrow burned at finalize");
        assertEq(credit.burnedAmount(), creditInterest, "exact credit burned at finalize");
    }

    function testCreditDebtCap_ActualNormalFundsAboveAggregateMax_RevertsInvalidConfig() external {
        launcher.setGenesisFunds(VERSE_ID, uint256(type(uint128).max) + 1);
        _setupCreditPath(ALICE, 10);
        uAsset.mint(ALICE, 1);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 1);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.leveragedGenesis(VERSE_ID, 1, ALICE);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, ALICE);

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.debtCap, 0, "overflowed normal funds zero capacity");
        assertEq(info.creditDebtCap, 0, "overflowed normal funds zero credit capacity");
        assertEq(info.remainingAdditionalInterest, 0, "no total headroom");
        assertEq(info.remainingAdditionalCreditInterest, 0, "no credit headroom");
        assertEq(info.totalLeveragedInterest, 0, "no interest accrued");
    }

    function testCreditDebtCap_ErrorPrecedence_AggregateOutranksRawDebtCapWhenBothExceeded() external {
        uint256 verseId = 405;
        uint256 normalFunds = uint256(type(uint128).max) - 10;
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e18, 2e18, address(this), address(launcher), address(splitter), 10000
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, normalFunds);
        launcher.setFundMetaData(address(uAsset), 1, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        // rawDebtCap = 2 * (MAX - 10), aggregateDebtCap = 10; amount exceeds both.
        uint256 amount = 2 * uint256(type(uint128).max);
        credit.mint(ALICE, amount);
        vm.prank(ALICE);
        credit.approve(address(localPolend), amount);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesisWithCredit(verseId, amount, ALICE);

        uAsset.mint(ALICE, amount);
        vm.prank(ALICE);
        uAsset.approve(address(localPolend), amount);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidConfig.selector);
        localPolend.leveragedGenesis(verseId, amount, ALICE);
    }

    function test_FinalizeLeveragedGenesis_RevertsNoCreditForUAssetWhenCachedCreditTokenMissing() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
        seedMarketCreditTokenForTest(address(polend), VERSE_ID, address(0));

        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.NoCreditForUAsset.selector);
        polend.finalizeLeveragedGenesis(VERSE_ID);
        assertEq(credit.balanceOf(address(polend)), 10 ether, "credit escrow untouched on revert");
    }

    function test_ClaimRefund_RevertsNoCreditForUAssetWhenCachedCreditTokenMissing() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 10 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
        setRefundStateForTest(address(polend), VERSE_ID);
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "cache zero seeded");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.NoCreditForUAsset.selector);
        polend.claimRefund(VERSE_ID, CAROL);
        assertEq(credit.balanceOf(address(polend)), 10 ether, "credit escrow untouched on revert");
        assertEq(credit.balanceOf(CAROL), 0, "no credit paid");
    }

    function test_SetCreditDebtCapRatio_RaisingMidGenesisReopensCreditHeadroom() external {
        uint256 verseId = 902;
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e17, 10e18, address(this), address(launcher), address(splitter), 0
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 1_001 ether);
        vm.prank(ALICE);
        credit.approve(address(localPolend), 1_001 ether);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1 ether, ALICE);

        IPOLend.LeveragedDebtInfo memory zeroInfo = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(zeroInfo.debtCap, 10_000 ether, "debtCap at zero ratio");
        assertEq(zeroInfo.creditDebtCap, 0, "credit cap zero");
        assertEq(zeroInfo.remainingAdditionalCreditInterest, 0, "no credit headroom at zero ratio");

        localPolend.setCreditDebtCapRatio(5000);
        IPOLend.LeveragedDebtInfo memory halfInfo = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(halfInfo.creditDebtCap, 5_000 ether, "credit cap at 5000");
        assertEq(halfInfo.remainingAdditionalCreditInterest, 500 ether, "credit headroom reopened at 5000");

        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 500 ether, ALICE);
        IPOLend.LeveragedDebtInfo memory filled = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(filled.remainingAdditionalCreditInterest, 0, "headroom exhausted");
        assertEq(filled.remainingAdditionalInterest, 500 ether, "total headroom remains");
        assertEq(credit.balanceOf(address(localPolend)), 500 ether, "exact credit accepted");

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        localPolend.leveragedGenesisWithCredit(verseId, 1, ALICE);

        localPolend.setCreditDebtCapRatio(10000);
        IPOLend.LeveragedDebtInfo memory fullInfo = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(fullInfo.creditDebtCap, 10_000 ether, "credit cap at 10000");
        assertEq(fullInfo.totalCreditInterest, 500 ether, "existing credit unchanged");
        assertEq(fullInfo.totalLeveragedInterest, 500 ether, "existing total unchanged");
        assertEq(fullInfo.remainingAdditionalInterest, 500 ether, "total headroom 500");
        assertEq(fullInfo.remainingAdditionalCreditInterest, 500 ether, "credit headroom reopened to total bound");

        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 500 ether, ALICE);
        IPOLend.LeveragedDebtInfo memory fullFilled = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(fullFilled.totalCreditInterest, 1_000 ether, "full credit cap filled");
        assertEq(fullFilled.remainingAdditionalInterest, 0, "total cap exhausted");
        assertEq(fullFilled.remainingAdditionalCreditInterest, 0, "credit cap exhausted");
        assertEq(credit.balanceOf(address(localPolend)), 1_000 ether, "credit escrow counts");
    }

    function test_SetLeveragedDebtFactor_RaisingMidGenesisExpandsCreditHeadroom() external {
        uint256 verseId = 903;
        POLendUpgradeable localPolend = _deployPOLendWithRatio(
            new POLendUpgradeable(), 1e17, 10e18, address(this), address(launcher), address(splitter), 5000
        );
        launcher.setVerseUAsset(verseId, address(uAsset));
        launcher.setGenesisFunds(verseId, 0);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        localPolend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        localPolend.registerLendMarket(verseId);
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        localPolend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 1_001 ether);
        vm.prank(ALICE);
        credit.approve(address(localPolend), 1_001 ether);
        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 500 ether, ALICE);

        IPOLend.LeveragedDebtInfo memory beforeRaise = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(beforeRaise.debtCap, 10_000 ether, "10x debtCap");
        assertEq(beforeRaise.creditDebtCap, 5_000 ether, "10x creditDebtCap");
        assertEq(beforeRaise.remainingAdditionalCreditInterest, 0, "credit headroom filled at 10x");

        localPolend.setLeveragedDebtFactor(20e18);
        IPOLend.LeveragedDebtInfo memory afterRaise = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(afterRaise.debtCap, 20_000 ether, "20x debtCap");
        assertEq(afterRaise.creditDebtCap, 10_000 ether, "20x creditDebtCap");
        assertEq(afterRaise.totalLeveragedInterest, 500 ether, "existing total unchanged");
        assertEq(afterRaise.totalCreditInterest, 500 ether, "existing credit unchanged");
        assertEq(afterRaise.remainingAdditionalInterest, 1_500 ether, "total headroom expanded");
        assertEq(afterRaise.remainingAdditionalCreditInterest, 500 ether, "credit headroom expanded");

        vm.prank(ALICE);
        localPolend.leveragedGenesisWithCredit(verseId, 500 ether, ALICE);
        IPOLend.LeveragedDebtInfo memory filled = localPolend.getLeveragedDebtInfo(verseId);
        assertEq(filled.totalCreditInterest, 1_000 ether, "credit cap filled at 20x");
        assertEq(filled.remainingAdditionalCreditInterest, 0, "credit headroom exhausted at 20x");
        assertEq(filled.remainingAdditionalInterest, 1_000 ether, "total headroom remains at 20x");
    }

    function test_LeveragedDebtInfo_PositionalAbiMatchesNineFieldLayout() external {
        polend.setCreditDebtCapRatio(5000);
        uAsset.mint(ALICE, 20 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 20 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 20 ether, ALICE);
        _setupCreditPath(BOB, 10 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, BOB);

        (bool ok, bytes memory raw) =
            address(polend).staticcall(abi.encodeWithSignature("getLeveragedDebtInfo(uint256)", VERSE_ID));
        assertTrue(ok, "staticcall getLeveragedDebtInfo");
        uint256[9] memory words = abi.decode(raw, (uint256[9]));
        assertEq(words[0], 30 ether, "word0 totalLeveragedInterest");
        assertEq(words[1], 20 ether, "word1 totalRealLeveragedInterest");
        assertEq(words[2], 10 ether, "word2 totalCreditInterest");
        assertEq(words[3], 300 ether, "word3 totalLeveragedDebt");
        assertEq(words[4], 1e17, "word4 interestRate");
        assertEq(words[5], 10_000 ether, "word5 debtCap");
        assertEq(words[6], 970 ether, "word6 remainingAdditionalInterest");
        assertEq(words[7], 5_000 ether, "word7 creditDebtCap");
        assertEq(words[8], 490 ether, "word8 remainingAdditionalCreditInterest");
        IPOLend.LeveragedDebtInfo memory typed = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(raw, abi.encode(typed), "typed struct encoding matches raw tuple");
    }

    function test_SetCreditUnbindAfterCache_UsesCacheForWarmEntryFinalizeAndRefund() external {
        BurnableMockERC20 credit = _setupCreditPath(ALICE, 20 ether);
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);

        BurnableMockERC20 credit2 = new MockGenesisCredit("CREDIT2", "CREDIT2");
        polend.setCredit(address(otherUAsset), address(credit2));
        credit2.mint(BOB, 5 ether);
        vm.prank(BOB);
        credit2.approve(address(polend), 5 ether);
        vm.prank(BOB);
        polend.leveragedGenesisWithCredit(OTHER_VERSE_ID, 5 ether, BOB);

        polend.setCredit(address(uAsset), address(0));
        polend.setCredit(address(otherUAsset), address(0));
        assertEq(polend.creditOf(address(uAsset)), address(0), "uAsset mapping unbound");
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(credit), "uAsset market cache retained");
        assertEq(polend.getLendMarket(OTHER_VERSE_ID).creditToken, address(credit2), "other market cache retained");

        // Warm entry uses the cached credit token and never consults the now-unbound mapping.
        vm.prank(ALICE);
        polend.leveragedGenesisWithCredit(VERSE_ID, 10 ether, ALICE);
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 20 ether, "warm entry bypasses unbound mapping");
        assertEq(credit.balanceOf(address(polend)), 20 ether, "cached credit escrowed");

        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_ID);
        assertEq(credit.burnedAmount(), 20 ether, "finalize burned via cached credit token");

        vm.prank(address(launcher));
        polend.markRefundable(OTHER_VERSE_ID);
        vm.prank(BOB);
        uint256 refunded = polend.claimRefund(OTHER_VERSE_ID, CAROL);
        assertEq(refunded, 0, "credit-only refund returns no real uAsset");
        assertEq(credit2.balanceOf(BOB), 5 ether, "refund paid to caller via cached credit token");
        assertEq(credit2.balanceOf(CAROL), 0, "no credit sent to recipient argument");
        assertEq(credit2.balanceOf(address(polend)), 0, "escrow drained");
    }

    function _expectLowLevelRevert(bytes memory callData, bytes4 selector) internal {
        (bool success, bytes memory revertData) = address(polend).call(callData);
        assertFalse(success, "call reverted");
        if (selector != bytes4(0)) {
            assertGe(revertData.length, 4, "revert selector length");
            assertEq(bytes4(revertData), selector, "revert selector");
        }
    }
}

/// @notice Minimal credit-token stand-in whose decimals can change after the binding probe passes.
contract MutableDecimalsGenesisCredit {
    uint8 internal currentDecimals = 18;
    mapping(address minter => uint256 cap) public mintCap;
    mapping(address minter => uint256 amount) public minted;

    function setDecimals(uint8 newDecimals) external {
        currentDecimals = newDecimals;
    }

    function decimals() external view returns (uint8) {
        return currentDecimals;
    }

    function remainingMintCap(address minter) external view returns (uint256) {
        uint256 cap = mintCap[minter];
        uint256 used = minted[minter];
        return cap > used ? cap - used : 0;
    }
}
