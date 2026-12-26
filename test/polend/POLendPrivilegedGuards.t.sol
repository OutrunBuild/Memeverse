// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {MintableToken, BurnableMockERC20} from "../mocks/polend/POLendMocks.sol";
import {MockPOL} from "../mocks/polend/MockPOL.sol";
import {POLendStorageHelper} from "../mocks/polend/POLendStorageHelper.sol";
import {MockLauncherForPOLend, MockSplitterForPOLend} from "../mocks/polend/POLendTestMocks.sol";

/// @title POLendPrivilegedGuardsTest
/// @notice Pins the negative side of POLend's privileged entry points and claim state machine.
/// @dev `POLend.t.sol` covers these entries only on their happy path. Each function below is a fund-moving
///      privileged surface, so losing its guard is a direct loss, not a cosmetic regression:
///      - `preRedeemPTFee` mints uAsset backing and inflates the per-uAsset global debt ledger.
///      - `burnPreRedeemedBacking` decrements the global debt ledger and repays from the splitter.
///      - `executeGlobalSettlement` consumes the settlement-dust reserve and pays the debt.
///      - `claimRefund` / `claimLeveragedYT` / `claimResidual` each release escrowed value, gated by the
///        market state that proves the corresponding lifecycle phase actually happened.
contract POLendPrivilegedGuardsTest is Test, POLendStorageHelper {
    uint256 internal constant VERSE_ID = 1;
    uint256 internal constant MAX_SETTLEMENT_DUST = 1e9;
    uint256 internal constant LEVERAGED_DEBT_FACTOR = 10e18;

    address internal constant ALICE = address(0xA11CE);
    address internal constant OUTSIDER = address(0xBAD);

    BurnableMockERC20 internal uAsset;
    MintableToken internal yt;
    MintableToken internal pt;
    MockERC20 internal memecoin;
    MockPOL internal pol;
    MockLauncherForPOLend internal launcher;
    MockSplitterForPOLend internal splitter;
    POLendUpgradeable internal polend;

    function setUp() external {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        yt = new MintableToken("YT", "YT");
        pt = new MintableToken("PT", "PT");
        memecoin = new MockERC20("MEME", "MEME", 18);
        pol = new MockPOL(address(memecoin));
        launcher = new MockLauncherForPOLend();
        splitter = new MockSplitterForPOLend();
        splitter.setTokens(address(pt), address(yt));
        splitter.setSplitInfo(address(pol), address(memecoin), address(uAsset));

        POLendUpgradeable implementation = new POLendUpgradeable();
        polend = POLendUpgradeable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        POLendUpgradeable.initialize,
                        (
                            address(this),
                            1e17,
                            LEVERAGED_DEBT_FACTOR,
                            address(this),
                            address(launcher),
                            address(splitter),
                            address(this),
                            10000
                        )
                    )
                )
            )
        );

        uAsset.mint(address(this), 10_000 ether);
        uAsset.approve(address(polend), type(uint256).max);

        launcher.setGenesisFunds(VERSE_ID, 1_000 ether);
        launcher.setVerseUAsset(VERSE_ID, address(uAsset));
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(MAX_SETTLEMENT_DUST));
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_ID);
    }

    // ------------------------------------------------------------------
    // preRedeemPTFee — onlyLauncher + ZeroInput + Locked-state gate
    // ------------------------------------------------------------------

    /// @notice A non-launcher cannot mint uAsset backing through the pre-redeem path.
    /// @dev `preRedeemPTFee` is the only entry that mints uAsset and simultaneously raises
    ///      `globalDebtByUAsset`, so an unauthorized caller would mint spendable backing against a debt
    ///      ledger it also owns.
    function testPreRedeemPTFee_RevertsForNonLauncher() external {
        vm.prank(OUTSIDER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.preRedeemPTFee(VERSE_ID, 1 ether, ALICE);
    }

    /// @notice Zero PT amount and zero mint recipient are rejected before any splitter or mint call.
    /// @dev Both are argument-shape guards on the same entry; the zero-amount case would otherwise mint a
    ///      zero backing amount and still emit the event.
    function testPreRedeemPTFee_RevertsOnZeroInputs() external {
        vm.startPrank(address(launcher));

        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.preRedeemPTFee(VERSE_ID, 0, ALICE);

        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.preRedeemPTFee(VERSE_ID, 1 ether, address(0));

        vm.stopPrank();
    }

    /// @notice Pre-redeem is only valid while the market is Locked; a market still in Genesis rejects it.
    /// @dev Default registration leaves the market in `None`, which is enough to prove the state guard is
    ///      checked after the caller guard but before the splitter call.
    function testPreRedeemPTFee_RevertsWhenMarketIsNotLocked() external {
        vm.prank(address(launcher));
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.preRedeemPTFee(VERSE_ID, 1 ether, ALICE);
    }

    // ------------------------------------------------------------------
    // burnPreRedeemedBacking — onlySplitter + ZeroInput
    // ------------------------------------------------------------------

    /// @notice A non-splitter cannot decrement the global debt ledger or trigger a uAsset repay.
    /// @dev The splitter-only guard is the sole authorization on a function that writes
    ///      `globalDebtByUAsset` downwards and pulls value out through the universal-asset repay hook.
    function testBurnPreRedeemedBacking_RevertsForNonSplitter() external {
        vm.prank(OUTSIDER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.burnPreRedeemedBacking(VERSE_ID, 1 ether);
    }

    /// @notice A zero burn amount is rejected instead of performing an empty debt write and repay.
    function testBurnPreRedeemedBacking_RevertsOnZeroAmount() external {
        vm.prank(address(splitter));
        vm.expectRevert(IPOLend.ZeroInput.selector);
        polend.burnPreRedeemedBacking(VERSE_ID, 0);
    }

    // ------------------------------------------------------------------
    // executeGlobalSettlement — onlyLauncher
    // ------------------------------------------------------------------

    /// @notice A non-launcher cannot run global settlement, which would consume the dust reserve and
    ///         settle the market.
    function testExecuteGlobalSettlement_RevertsForNonLauncher() external {
        vm.prank(OUTSIDER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        polend.executeGlobalSettlement(VERSE_ID);
    }

    // ------------------------------------------------------------------
    // Claim state machine
    // ------------------------------------------------------------------

    /// @notice `claimRefund` is only valid in the Refund state.
    /// @dev The market starts in `None`. Refund is only reachable after the verse demonstrably failed; letting
    ///      the claim run earlier would pay out escrowed interest before failure is established.
    function testClaimRefund_RevertsWhenMarketIsNotRefund() external {
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.claimRefund(VERSE_ID, ALICE);
    }

    /// @notice `claimLeveragedYT` is only valid in Locked or Settled, never in the Refund branch.
    /// @dev A Refund market returns interest through `claimRefund`; allowing the YT claim there would pay the
    ///      same position twice.
    function testClaimLeveragedYT_RevertsWhenMarketIsRefund() external {
        setRefundStateForTest(address(polend), VERSE_ID);
        seedMarketForTest(address(polend), VERSE_ID, address(yt), 100 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.claimLeveragedYT(VERSE_ID, ALICE);
    }

    /// @notice `claimResidual` is only valid in the Settled state.
    /// @dev Residual shares exist only after settlement computed them. A Locked market has not run the
    ///      recovery step, so a claim there would read a zero/partial residual while consuming the claim flag.
    function testClaimResidual_RevertsWhenMarketIsLocked() external {
        setLockedStateForTest(address(polend), VERSE_ID, 100 ether);
        seedLeveragedPositionForTest(address(polend), VERSE_ID, ALICE, 10 ether);

        vm.prank(ALICE);
        vm.expectRevert(IPOLend.InvalidState.selector);
        polend.claimResidual(VERSE_ID, ALICE);
    }
}
