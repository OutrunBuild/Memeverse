// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {BurnableMockERC20} from "../mocks/polend/POLendMocks.sol";
import {MockGenesisCredit} from "../mocks/credit/MockGenesisCredit.sol";
import {MockLauncherForPOLend, MockSplitterForPOLend} from "../mocks/polend/POLendTestMocks.sol";
import {POLendStorageHelper} from "../mocks/polend/POLendStorageHelper.sol";
import {POLendUpgradeableV2} from "../mocks/upgrade/POLendUpgradeableV2.sol";
import {OutrunOwnable} from "../../src/common/access/OutrunOwnable.sol";

/// @title POLendUpgradeStorageTest
/// @notice Verifies a POLend UUPS upgrade preserves the ERC-7201 namespaced storage and that only the owner
///         may perform it.
/// @dev POLend custody of the escrowed leveraged interest and the per-uAsset global debt ledger makes an
///      upgrade-layout regression a direct fund-loss path: a shifted `LendMarket` or `globalDebtByUAsset`
///      offset silently reinterprets live balances. The sibling `OmnichainMemecoinStaker` has this test;
///      POLend had only the authorization half.
///
///      The V2 shell has no getters, so post-upgrade state is proven by raw `vm.load` on the V1
///      erc7201("outrun.storage.POLend") namespace. The pre-upgrade assertions double as a self-check of the
///      slot math: a wrong base slot or nested-mapping formula fails before the upgrade ever runs.
contract POLendUpgradeStorageTest is Test, POLendStorageHelper {
    uint256 internal constant VERSE_ID = 1;
    uint256 internal constant MAX_SETTLEMENT_DUST = 1e9;
    uint256 internal constant LEVERAGED_DEBT_FACTOR = 10e18;
    uint256 internal constant INTEREST_RATE = 1e17;
    uint256 internal constant CREDIT_DEBT_CAP_RATIO = 5000;

    address internal constant ALICE = address(0xA11CE);
    address internal constant OUTSIDER = address(0xBAD);
    address internal constant CREDIT_ROUTER = address(0xC01D);
    address internal constant TREASURY = address(0x7EAE);

    BurnableMockERC20 internal uAsset;
    MockLauncherForPOLend internal launcher;
    MockSplitterForPOLend internal splitter;
    POLendUpgradeable internal polend;

    function setUp() external {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        launcher = new MockLauncherForPOLend();
        splitter = new MockSplitterForPOLend();

        POLendUpgradeable implementation = new POLendUpgradeable();
        polend = POLendUpgradeable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        POLendUpgradeable.initialize,
                        (
                            address(this),
                            INTEREST_RATE,
                            LEVERAGED_DEBT_FACTOR,
                            TREASURY,
                            address(launcher),
                            address(splitter),
                            CREDIT_DEBT_CAP_RATIO
                        )
                    )
                )
            )
        );

        launcher.setVerseUAsset(VERSE_ID, address(uAsset));
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_ID);
    }

    /// @notice The upgrade preserves the config fields and both populated ledger words.
    /// @dev Seeds a leveraged position and a global-debt entry, anchors them through production getters,
    ///      captures the raw words, upgrades to the bare V2 shell, and compares. The getter anchors are what
    ///      make the raw-slot assertions non-circular: seed and load both go through the same helper slot
    ///      derivation, so without an independent read a shifted struct offset would be invisible.
    function testUpgradeToV2ShellPreservesNamespacedStorage() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 25 ether);
        seedGlobalDebtForTest(address(polend), address(uAsset), 250 ether);

        // Config fields live at fixed offsets inside the namespace.
        bytes32 interestRateSlot = bytes32(uint256(POLEND_SLOT) + 0);
        bytes32 debtFactorSlot = bytes32(uint256(POLEND_SLOT) + 1);
        bytes32 treasurySlot = bytes32(uint256(POLEND_SLOT) + 2);
        bytes32 launcherSlot = bytes32(uint256(POLEND_SLOT) + 3);
        bytes32 splitterSlot = bytes32(uint256(POLEND_SLOT) + 4);
        bytes32 creditDebtCapRatioSlot = bytes32(uint256(POLEND_SLOT) + 13);

        // Pre-upgrade assertions double as a self-check of every slot derivation used below.
        assertEq(vm.load(address(polend), interestRateSlot), bytes32(INTEREST_RATE), "pre: interest rate slot");
        assertEq(vm.load(address(polend), debtFactorSlot), bytes32(LEVERAGED_DEBT_FACTOR), "pre: debt factor slot");
        assertEq(vm.load(address(polend), treasurySlot), bytes32(uint256(uint160(TREASURY))), "pre: treasury slot");
        assertEq(
            vm.load(address(polend), launcherSlot), bytes32(uint256(uint160(address(launcher)))), "pre: launcher slot"
        );
        assertEq(
            vm.load(address(polend), splitterSlot), bytes32(uint256(uint160(address(splitter)))), "pre: splitter slot"
        );
        assertEq(polend.creditDebtCapRatio(), CREDIT_DEBT_CAP_RATIO, "pre: getter reads credit debt cap ratio");
        assertEq(
            vm.load(address(polend), creditDebtCapRatioSlot),
            bytes32(CREDIT_DEBT_CAP_RATIO),
            "pre: credit debt cap ratio slot"
        );

        bytes32 globalDebtSlot = _mappingAddrSlot(OFF_GLOBAL_DEBT_BY_UASSET, address(uAsset));
        bytes32 leveragedPositionSlot = _nestedMappingSlot(OFF_LEVERAGED_INTEREST_PAID, VERSE_ID, ALICE);

        // Anchor the seeded ledger words against production getters before trusting the raw slots.
        // Seed and load share the same helper derivation, so a wrong struct offset or a reversed
        // nested-mapping key order would write and read the same wrong slot and still compare equal.
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 250 ether, "pre: getter reads global debt");
        assertEq(polend.totalInterestPaid(VERSE_ID, ALICE), 25 ether, "pre: getter reads leveraged position");

        assertEq(vm.load(address(polend), globalDebtSlot), bytes32(uint256(250 ether)), "pre: global debt entry");
        assertEq(vm.load(address(polend), leveragedPositionSlot), bytes32(uint256(25 ether)), "pre: leveraged position");

        // Capture the observed words so the post-upgrade comparison reuses the same derivations.
        bytes32 interestRateBefore = vm.load(address(polend), interestRateSlot);
        bytes32 debtFactorBefore = vm.load(address(polend), debtFactorSlot);
        bytes32 treasuryBefore = vm.load(address(polend), treasurySlot);
        bytes32 launcherBefore = vm.load(address(polend), launcherSlot);
        bytes32 splitterBefore = vm.load(address(polend), splitterSlot);
        bytes32 creditDebtCapRatioBefore = vm.load(address(polend), creditDebtCapRatioSlot);
        bytes32 globalDebtBefore = vm.load(address(polend), globalDebtSlot);
        bytes32 leveragedPositionBefore = vm.load(address(polend), leveragedPositionSlot);

        // Owner (= this test contract) upgrades to the bare shell; V1's onlyOwner guard runs.
        POLendUpgradeableV2 shell = new POLendUpgradeableV2();
        polend.upgradeToAndCall(address(shell), "");

        assertEq(POLendUpgradeableV2(address(polend)).upgradeVersion(), 2, "shell code is live");

        assertEq(vm.load(address(polend), interestRateSlot), interestRateBefore, "interest rate preserved");
        assertEq(vm.load(address(polend), debtFactorSlot), debtFactorBefore, "debt factor preserved");
        assertEq(vm.load(address(polend), treasurySlot), treasuryBefore, "treasury preserved");
        assertEq(vm.load(address(polend), launcherSlot), launcherBefore, "launcher preserved");
        assertEq(vm.load(address(polend), splitterSlot), splitterBefore, "splitter preserved");
        assertEq(
            vm.load(address(polend), creditDebtCapRatioSlot),
            creditDebtCapRatioBefore,
            "credit debt cap ratio preserved"
        );
        assertEq(vm.load(address(polend), globalDebtSlot), globalDebtBefore, "global debt ledger preserved");
        assertEq(
            vm.load(address(polend), leveragedPositionSlot), leveragedPositionBefore, "leveraged position preserved"
        );
    }

    /// @notice The market record survives the upgrade, including its packed state/credit-token slot.
    /// @dev `LendMarket.state` and `creditToken` share one slot (state byte 0, creditToken bytes 1-20). Both
    ///      are seeded to non-zero values first: comparing a freshly registered market would compare 0 to 0
    ///      and pass even if the packing were completely different.
    function testUpgradeToV2ShellPreservesLendMarketPacking() external {
        address creditToken = address(0xC0DE);

        // Order matters: setRefundStateForTest overwrites the whole slot, then the credit-token seed does a
        // read-modify-write that preserves byte 0.
        setRefundStateForTest(address(polend), VERSE_ID);
        seedMarketCreditTokenForTest(address(polend), VERSE_ID, creditToken);

        bytes32 marketBase = _mappingSlot(OFF_LEND_MARKETS, VERSE_ID);
        bytes32 marketUAssetSlot = bytes32(uint256(marketBase) + OFF_LM_U_ASSET);
        bytes32 marketStateSlot = bytes32(uint256(marketBase) + OFF_LM_STATE);

        uint256 packedWord = uint256(uint8(IPOLend.MarketState.Refund)) | (uint256(uint160(creditToken)) << 8);

        // Anchor the packed word against the production getter before comparing raw slots: both halves must
        // read back through the real decoding, not just match the test's own slot math.
        IPOLend.LendMarket memory marketBefore = polend.getLendMarket(VERSE_ID);
        assertEq(marketBefore.uAsset, address(uAsset), "pre: market uAsset readable");
        assertEq(uint256(marketBefore.state), uint256(IPOLend.MarketState.Refund), "pre: state readable");
        assertEq(marketBefore.creditToken, creditToken, "pre: creditToken readable");

        assertEq(
            vm.load(address(polend), marketUAssetSlot),
            bytes32(uint256(uint160(address(uAsset)))),
            "pre: market uAsset slot"
        );
        assertEq(vm.load(address(polend), marketStateSlot), bytes32(packedWord), "pre: packed state/credit slot");

        bytes32 marketUAssetBefore = vm.load(address(polend), marketUAssetSlot);
        bytes32 marketStateBefore = vm.load(address(polend), marketStateSlot);

        POLendUpgradeableV2 shell = new POLendUpgradeableV2();
        polend.upgradeToAndCall(address(shell), "");

        assertEq(vm.load(address(polend), marketUAssetSlot), marketUAssetBefore, "market uAsset word preserved");
        assertEq(vm.load(address(polend), marketStateSlot), marketStateBefore, "packed state/credit word preserved");
        assertEq(vm.load(address(polend), marketStateSlot), bytes32(packedWord), "packed value still exact");
    }

    /// @notice Only the owner may upgrade; the guard runs on V1 before the shell is installed.
    /// @dev Kept alongside the storage tests so this file is self-contained on the upgrade surface.
    function testUpgradeToAndCall_RevertsForNonOwner() external {
        POLendUpgradeableV2 shell = new POLendUpgradeableV2();

        vm.prank(OUTSIDER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, OUTSIDER));
        polend.upgradeToAndCall(address(shell), "");
    }

    /// @notice A legacy proxy upgraded without initializing slot 13 reads `creditDebtCapRatio == 0`
    ///         and fails closed on new credit entries while real leveraged genesis remains usable.
    function testUpgradeZeroCreditDebtCapRatio_FailsClosedOnNewCreditButKeepsRealLeverage() external {
        bytes32 creditDebtCapRatioSlot = bytes32(uint256(POLEND_SLOT) + 13);
        vm.store(address(polend), creditDebtCapRatioSlot, bytes32(0));
        assertEq(polend.creditDebtCapRatio(), 0, "zeroed slot reads zero ratio");

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.creditDebtCap, 0, "zero ratio yields zero creditDebtCap");
        assertEq(info.remainingAdditionalCreditInterest, 0, "zero ratio yields zero credit headroom");

        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));

        credit.mint(ALICE, 1 ether);
        vm.prank(ALICE);
        credit.approve(address(polend), 1 ether);
        vm.prank(ALICE);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1 ether, ALICE);

        uAsset.mint(ALICE, 1 ether);
        vm.prank(ALICE);
        uAsset.approve(address(polend), 1 ether);
        vm.prank(ALICE);
        polend.leveragedGenesis(VERSE_ID, 1 ether, ALICE);
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 1 ether, "real leverage unaffected");
    }

    /// @notice The owner-managed uAsset -> credit mapping occupies relative slot 6 and survives an upgrade.
    function testUpgradeToV2ShellPreservesCreditTokenMapping() external {
        BurnableMockERC20 credit = new MockGenesisCredit("CREDIT", "CREDIT");
        polend.setCredit(address(uAsset), address(credit));
        bytes32 creditSlot = _mappingAddrSlot(OFF_CREDIT_TOKENS, address(uAsset));
        assertEq(polend.creditOf(address(uAsset)), address(credit), "pre: creditOf reads mapping");
        assertEq(
            vm.load(address(polend), creditSlot), bytes32(uint256(uint160(address(credit)))), "pre: credit mapping slot"
        );

        POLendUpgradeableV2 shell = new POLendUpgradeableV2();
        polend.upgradeToAndCall(address(shell), "");

        assertEq(vm.load(address(polend), creditSlot), bytes32(uint256(uint160(address(credit)))), "post: mapping word");
    }

    /// @notice `creditRouter` appends at relative slot 14, starts disabled on a legacy proxy,
    ///         and survives an upgrade without moving slots 0..13.
    function test_CreditRouter_UpgradeLayout() external {
        bytes32 creditRouterSlot = bytes32(uint256(POLEND_SLOT) + 14);
        assertEq(vm.load(address(polend), creditRouterSlot), bytes32(0), "pre: legacy proxy disables credit router");

        polend.setCreditRouter(CREDIT_ROUTER);
        assertEq(polend.creditRouter(), CREDIT_ROUTER, "getter reads appended field");
        assertEq(
            vm.load(address(polend), creditRouterSlot),
            bytes32(uint256(uint160(CREDIT_ROUTER))),
            "pre: credit router occupies slot 14"
        );
        assertEq(polend.creditDebtCapRatio(), CREDIT_DEBT_CAP_RATIO, "pre: slot 13 ratio remains intact");

        POLendUpgradeableV2 shell = new POLendUpgradeableV2();
        polend.upgradeToAndCall(address(shell), "");

        assertEq(
            vm.load(address(polend), creditRouterSlot),
            bytes32(uint256(uint160(CREDIT_ROUTER))),
            "post: credit router survives the upgrade"
        );
    }
}
