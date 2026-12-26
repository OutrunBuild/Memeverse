// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

// Pins the measurement contract behind the shared POL redemption helper: recovered uAsset/memecoin
// are measured by balance delta around the launcher's external redemption call, and two settlement
// consumers (POLendUpgradeable global settlement and POLSplitterUpgradeable settle) feed those
// measured amounts into claim pools. Three properties are proven here:
//   1. the memecoin being measured is the protocol-deployed Memecoin proxy with a locked
//      implementation and hook-free transfers (real launcher flow),
//   2. mid-window donations and reentry attempts during the measurement cannot diverge the
//      consumers' accounting from the assets actually delivered (mock-stack unit tests),
//   3. across arbitrary handler sequences, unclaimed residual claims plus the settlement dust
//      reserve never exceed the uAsset POLendUpgradeable actually holds (stateful fuzz).

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {Memecoin} from "../../src/token/Memecoin.sol";
import {MemePol} from "../../src/token/MemePol.sol";
import {MemeverseLaunchImpl} from "../../src/verse/MemeverseLaunchImpl.sol";
import {MemeverseLauncherUpgradeable} from "../../src/verse/MemeverseLauncherUpgradeable.sol";
import {MemeverseProxyDeployer} from "../../src/verse/deployment/MemeverseProxyDeployer.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {POLSplitterUpgradeable} from "../../src/polend/POLSplitterUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {IPOLSplitter} from "../../src/polend/interfaces/IPOLSplitter.sol";

import {BurnableMockERC20, MintableToken} from "../mocks/polend/POLendMocks.sol";
import {MockPOL} from "../mocks/polend/MockPOL.sol";
import {MockSplitterForPOLend} from "../mocks/polend/POLendTestMocks.sol";
import {SettlementResultLauncher} from "../mocks/polend/POLendReserveMocks.sol";
import {POLendStorageHelper} from "../mocks/polend/POLendStorageHelper.sol";
import {DonatingSettlementLauncher, NoCallbacksReceiver} from "../mocks/polend/POLRedeemDonationMocks.sol";
import {MockOAppCoreEndpoint} from "../mocks/common/CommonMocks.sol";
import {MemeverseLauncherTestHelper} from "../mocks/verse/MemeverseLauncherTestHelper.sol";

// ---------------------------------------------------------------------------
// 1. Memecoin implementation lock and hook-free transfers (real launcher flow).
// ---------------------------------------------------------------------------

/// @notice Launches a verse through the real launcher stack (facade proxy + MemeverseLaunchImpl +
///         real MemeverseProxyDeployer + real Memecoin/MemePol implementations) and pins the
///         memecoin-side preconditions of the shared balance-delta measurement.
/// @dev Invariant in domain terms: the memecoin a verse resolves to is always the protocol-deployed
///      Memecoin proxy, its delegate target is locked to the canonical Memecoin implementation, and
///      moving it never invokes receiver callbacks. A break on either leg would let a memecoin-side
///      hook or a swapped implementation perturb the balances measured around the launcher's
///      redemption call.
contract POLRedeemMemecoinLockTest is Test, MemeverseLauncherTestHelper {
    uint256 internal constant VERSE_ID = 1;
    address internal constant REGISTRAR = address(0xBEEF);
    address internal constant ALICE = address(0xA11CE);

    // EIP-1167 minimal-proxy runtime layout: fixed 10-byte head, 20-byte implementation address,
    // fixed 15-byte tail.
    bytes internal constant MINIMAL_PROXY_HEAD = hex"363d3d373d3d3d363d73";
    bytes internal constant MINIMAL_PROXY_TAIL = hex"5af43d82803e903d91602b57fd5bf3";

    MockOAppCoreEndpoint internal endpoint;
    Memecoin internal memecoinImplementation;
    MemePol internal polImplementation;
    MemeverseProxyDeployer internal proxyDeployer;
    MemeverseLauncherUpgradeable internal launcher;
    address internal launcherProxy;
    POLendUpgradeable internal polend;
    MintableToken internal uAsset;
    NoCallbacksReceiver internal noCallbacksReceiver;

    function setUp() external {
        endpoint = new MockOAppCoreEndpoint();
        memecoinImplementation = new Memecoin(address(endpoint));
        polImplementation = new MemePol(address(endpoint));
        uAsset = new MintableToken("UASSET", "UASSET");
        noCallbacksReceiver = new NoCallbacksReceiver();

        // Launcher facade behind a real ERC1967 proxy. The polend/splitter slots start as
        // placeholders (registration only needs them non-zero) and the real POLendUpgradeable is
        // injected below, mirroring the launcher POLend settlement integration fixture.
        MemeverseLauncherUpgradeable launcherImpl = new MemeverseLauncherUpgradeable();
        launcherProxy = address(
            new ERC1967Proxy(
                address(launcherImpl),
                abi.encodeCall(
                    MemeverseLauncherUpgradeable.initialize,
                    (
                        address(this),
                        address(0x1111),
                        REGISTRAR,
                        address(0x3333),
                        address(0x4444),
                        address(0x5555),
                        address(0x10),
                        address(0x11),
                        25,
                        115_000,
                        135_000,
                        2_500,
                        7 days
                    )
                )
            )
        );
        launcher = MemeverseLauncherUpgradeable(launcherProxy);

        // Real protocol deployer carrying the real Memecoin/MemePol implementations. The
        // vault/governor/incentivizer pointers are never exercised on the registration path
        // (registration deploys only the memecoin and POL), so code-carrying placeholders suffice.
        proxyDeployer = new MemeverseProxyDeployer(
            address(this),
            launcherProxy,
            address(memecoinImplementation),
            address(polImplementation),
            address(endpoint),
            address(endpoint),
            address(endpoint),
            25,
            4,
            7 days,
            5_000,
            6_000
        );

        POLendUpgradeable polendImpl = new POLendUpgradeable();
        polend = POLendUpgradeable(
            address(
                new ERC1967Proxy(
                    address(polendImpl),
                    abi.encodeCall(
                        POLendUpgradeable.initialize,
                        (address(this), 1e17, 10e18, address(this), launcherProxy, address(0xD12), address(this), 10000)
                    )
                )
            )
        );
        setPolendForTest(launcherProxy, address(polend));
        // registerMemeverse registers the verse's lend market on POLendUpgradeable, which requires
        // a configured (non-zero) settlement-dust cap for the verse uAsset.
        polend.setMaxSettlementDustReserve(address(uAsset), type(uint128).max);

        launcher.setLaunchImpl(address(new MemeverseLaunchImpl()));
        launcher.setMemeverseProxyDeployer(address(proxyDeployer));
        launcher.setFundMetaData(address(uAsset), 1 ether, 1);

        uint32[] memory omnichainIds = new uint32[](1);
        // Local-only omnichain id keeps the registration on the local path (no LayerZero peer wiring).
        omnichainIds[0] = uint32(block.chainid);
        vm.prank(REGISTRAR);
        launcher.registerMemeverse(
            "Memeverse",
            "MEME",
            VERSE_ID,
            uint128(block.timestamp + 1 days),
            uint128(block.timestamp + 2 days),
            omnichainIds,
            address(uAsset),
            true
        );
    }

    /// @notice The verse's memecoin is the protocol-deployed Memecoin proxy locked to the canonical
    ///         Memecoin implementation.
    /// @dev The memecoin address is resolved through the launcher's own verse getter (no storage
    ///      seeding). Production deploys verse memecoins as EIP-1167 minimal proxies whose delegate
    ///      target is embedded immutably in the runtime code, so the lock is pinned by reconstructing
    ///      the exact minimal-proxy runtime around the canonical implementation address and comparing
    ///      hashes: the embedded target cannot be swapped after deployment, which makes the lock at
    ///      least as strong as an ERC1967-slot implementation check. The canonical implementation
    ///      referenced here is the exact artifact wired into the real protocol deployer in this
    ///      fixture, so the pin covers the whole deployer-to-proxy chain.
    function test_LaunchedMemecoinIsLockedToCanonicalMemecoinImplementation() external {
        // (a) Resolve the verse memecoin through the launcher's view getter.
        address verseMemecoin = launcher.getMemeverseByVerseId(VERSE_ID).memecoin;
        assertFalse(verseMemecoin == address(0), "verse memecoin resolved through launcher getter");

        // (b) Implementation lock: the verse memecoin must be the minimal proxy around exactly the
        // canonical implementation the protocol deployer was constructed with. Any other delegate
        // target produces different runtime bytecode and fails this hash comparison.
        bytes memory expectedRuntime =
            abi.encodePacked(MINIMAL_PROXY_HEAD, abi.encodePacked(address(memecoinImplementation)), MINIMAL_PROXY_TAIL);
        assertEq(
            keccak256(verseMemecoin.code),
            keccak256(expectedRuntime),
            "verse memecoin proxies to the canonical Memecoin implementation"
        );
    }

    /// @notice Memecoin transfers fire no receiver callbacks: a transfer to a contract that reverts
    ///         on every callback entry point (tokensReceiver/onTokenTransfer/fallback) still succeeds.
    /// @dev Together with the implementation lock above, this pins the hook-free leg of the
    ///      measurement: a memecoin transfer can never invoke arbitrary receiver code, so it cannot
    ///      reenter or reshuffle balances mid-window. Supply is minted through the real launcher-only
    ///      mint path (the memecoin records the launcher proxy as its sole minter at initialize).
    function test_MemecoinTransferFiresNoReceiverCallbacks() external {
        address verseMemecoin = launcher.getMemeverseByVerseId(VERSE_ID).memecoin;

        vm.prank(launcherProxy);
        Memecoin(verseMemecoin).mint(ALICE, 1 ether);

        // Any receiver callback fired by the transfer would revert here through the receiver.
        vm.prank(ALICE);
        Memecoin(verseMemecoin).transfer(address(noCallbacksReceiver), 1);

        assertEq(Memecoin(verseMemecoin).balanceOf(address(noCallbacksReceiver)), 1, "hook-free transfer delivered");
    }
}

// ---------------------------------------------------------------------------
// 2. Mid-window donation/reentry cannot diverge accounting from assets (mock stack).
// ---------------------------------------------------------------------------

/// @notice POLendUpgradeable.executeGlobalSettlement under a launcher that donates extra tokens and
///         attempts reentry inside the measurement window.
contract POLendDonationSettlementTest is Test, POLendStorageHelper {
    uint256 internal constant VERSE_ID = 1;
    uint256 internal constant DEBT = 100 ether;

    // The legitimate redemption unwraps into these amounts; the donation legs land on top mid-window.
    uint256 internal constant LEGIT_UASSET = 120 ether;
    uint256 internal constant LEGIT_MEMECOIN = 7 ether;
    uint256 internal constant DONATION_UASSET = 3 ether;
    uint256 internal constant DONATION_MEMECOIN = 1 ether;
    uint256 internal constant POL_AMOUNT = 5 ether;

    bytes32 internal constant GLOBAL_SETTLEMENT_EXECUTED =
        keccak256("GlobalSettlementExecuted(uint256,address,uint256,uint256,uint256,uint256,uint256,uint256)");

    BurnableMockERC20 internal uAsset;
    MintableToken internal memecoin;
    MockPOL internal pol;
    DonatingSettlementLauncher internal launcher;
    MockSplitterForPOLend internal splitter;
    POLendUpgradeable internal polend;

    function setUp() external {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        memecoin = new MintableToken("MEME", "MEME");
        pol = new MockPOL(address(memecoin));
        launcher = new DonatingSettlementLauncher();
        launcher.setVerse(VERSE_ID, uAsset, memecoin, pol);

        // The splitter surface POLendUpgradeable reads at settlement: only the POL/memecoin pair
        // resolution matters here (ptAmount is zero, so no PT redemption happens).
        splitter = new MockSplitterForPOLend();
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
                            10e18,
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
        polend.setMaxSettlementDustReserve(address(uAsset), type(uint128).max);
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_ID);
    }

    /// @notice A donation pushed mid-window inflates the measured recovery and POLendUpgradeable's
    ///         physical balance by the same amount, so the recorded residual always equals the
    ///         uAsset/memecoin actually delivered, and the mid-window reentry into the settlement
    ///         entrypoint is rejected.
    /// @dev All recovery is delivered inside the redemption window (polAmount > 0 forces the POL
    ///      burn through the shared measurement helper; lp/pt legs are zero), so total recovered
    ///      uAsset is exactly legit + donation and the debt repay is the only other balance move.
    function test_MidWindowDonationKeepsResidualAccountingEqualToDeliveredAssets() external {
        // Storage-seed the market into Locked with a 10 ether interest / 100 ether debt position
        // (rate 0.1e18 derives debt = interest * 10).
        seedMarketForTest(address(polend), VERSE_ID, address(0), 10 ether);
        setLockedStateForTest(address(polend), VERSE_ID, 0);
        seedGlobalDebtForTest(address(polend), address(uAsset), DEBT);

        launcher.setSettlementResult(VERSE_ID, POL_AMOUNT, 0, 0);
        launcher.setRedemptionLegs(VERSE_ID, LEGIT_UASSET, LEGIT_MEMECOIN, DONATION_UASSET, DONATION_MEMECOIN);
        // POL the launcher pulls through the measurement helper's allowance.
        pol.mint(address(polend), POL_AMOUNT);
        launcher.armReentry(address(polend), abi.encodeCall(POLendUpgradeable.executeGlobalSettlement, (VERSE_ID)));

        uint256 uAssetBefore = uAsset.balanceOf(address(polend));
        uint256 memecoinBefore = memecoin.balanceOf(address(polend));

        vm.recordLogs();
        vm.prank(address(launcher));
        polend.executeGlobalSettlement(VERSE_ID);

        // Read the settlement's own accounting figures from the GlobalSettlementExecuted event.
        (uint256 eventRecoveredUAsset, uint256 eventResidualUAsset, uint256 eventResidualMemecoin) =
            _lastGlobalSettlementFigures();

        uint256 uAssetDelivered = uAsset.balanceOf(address(polend)) - uAssetBefore;
        uint256 memecoinDelivered = memecoin.balanceOf(address(polend)) - memecoinBefore;

        // The donation was measured into the recovery total, not lost: recovered = legit + donation.
        assertEq(eventRecoveredUAsset, LEGIT_UASSET + DONATION_UASSET, "donation measured into recovered uAsset");
        // Accounting == delivered assets: the residual (recovered - repaid debt) equals the actual
        // custody increase over the settlement call, so the donation inflated both sides equally.
        assertEq(eventResidualUAsset, uAssetDelivered, "residual accounting equals delivered uAsset");
        assertEq(eventResidualMemecoin, memecoinDelivered, "residual accounting equals delivered memecoin");

        // The stored residual state (what claimResidual distributes from) matches the same figures.
        (uint256 storedResidualUAsset, uint256 storedResidualMemecoin) = polend.residualStates(VERSE_ID);
        assertEq(storedResidualUAsset, uAssetDelivered, "stored residual equals delivered uAsset");
        assertEq(storedResidualMemecoin, memecoinDelivered, "stored residual equals delivered memecoin");

        assertEq(uAsset.repaidAmount(), DEBT, "full debt repaid");

        // The mid-window reentry attempt ran exactly once and was rejected by the reentrancy guard.
        assertEq(launcher.reentryAttempts(), 1, "reentry attempted once");
        assertFalse(launcher.lastReentrySucceeded(), "reentry rejected");
        assertEq(
            bytes4(launcher.lastReentryReturnData()),
            bytes4(keccak256("ReentrancyGuardReentrantCall()")),
            "reentry reverted on the reentrancy guard"
        );
    }

    /// @dev Decodes the most recent GlobalSettlementExecuted log into the figures asserted above.
    ///      Non-indexed data order: verseDebt, recoveredUAsset, consumedDust, reserveAfter,
    ///      residualUAsset, residualMemecoin.
    function _lastGlobalSettlementFigures()
        internal
        view
        returns (uint256 recoveredUAsset, uint256 residualUAsset, uint256 residualMemecoin)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.topics.length != 3 || log.topics[0] != GLOBAL_SETTLEMENT_EXECUTED) continue;
            (, uint256 recovered,,, uint256 residualU, uint256 residualM) =
                abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256));
            return (recovered, residualU, residualM);
        }
        revert("GlobalSettlementExecuted log not found");
    }
}

/// @notice POLSplitterUpgradeable.settle under a launcher that donates extra tokens and attempts
///         reentry inside the measurement window.
contract POLSplitterDonationSettleTest is Test {
    uint256 internal constant VERSE_ID = 1;
    address internal constant HOLDER = address(0xB0B);

    uint256 internal constant LEGIT_UASSET = 40 ether;
    uint256 internal constant LEGIT_MEMECOIN = 9 ether;
    uint256 internal constant DONATION_UASSET = 2 ether;
    uint256 internal constant DONATION_MEMECOIN = 2 ether;

    MockERC20 internal memecoin;
    MockERC20 internal uAsset;
    MockPOL internal pol;
    DonatingSettlementLauncher internal launcher;
    POLSplitterUpgradeable internal splitter;

    function setUp() external {
        memecoin = new MockERC20("MEME", "MEME", 18);
        uAsset = new MockERC20("UASSET", "UASSET", 18);
        pol = new MockPOL(address(memecoin));
        launcher = new DonatingSettlementLauncher();
        launcher.setVerse(VERSE_ID, uAsset, memecoin, pol);
        launcher.setPolend(address(this));

        POLSplitterUpgradeable implementation = new POLSplitterUpgradeable();
        splitter = POLSplitterUpgradeable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(POLSplitterUpgradeable.initialize, (address(this), address(launcher)))
                )
            )
        );

        vm.prank(address(launcher));
        splitter.initializeVerse(VERSE_ID, address(pol), address(memecoin), address(uAsset), "Verse", "VRS");
        // PT backing of one third of the POL amount: redemptions floor, so the drain below leaves
        // at most sub-wei rounding dust per redemption call.
        vm.prank(address(launcher));
        splitter.recordPTBackingRatio(VERSE_ID, 1, 3);
    }

    /// @notice A donation pushed mid-window inflates the splitter's settlement pools and its actual
    ///         balances equally, the settled pool still covers every outstanding PT at the recorded
    ///         backing ratio, and after redeeming ALL PT and ALL YT the contract retains only
    ///         rounding dust.
    function test_MidWindowDonationKeepsSettlementPoolsEqualToDeliveredAssets() external {
        // Split 100 POL as two tranches so the full PT redemption below happens in two floored calls.
        pol.mint(HOLDER, 100 ether);
        vm.startPrank(HOLDER);
        pol.approve(address(splitter), 100 ether);
        splitter.split(VERSE_ID, 61 ether);
        splitter.split(VERSE_ID, 39 ether);
        vm.stopPrank();

        launcher.setVerseStage(VERSE_ID, IMemeverseLauncher.Stage.Unlocked);
        launcher.setRedemptionLegs(VERSE_ID, LEGIT_UASSET, LEGIT_MEMECOIN, DONATION_UASSET, DONATION_MEMECOIN);
        launcher.armReentry(address(splitter), abi.encodeCall(POLSplitterUpgradeable.settle, (VERSE_ID)));

        uint256 uAssetBefore = uAsset.balanceOf(address(splitter));
        uint256 memecoinBefore = memecoin.balanceOf(address(splitter));

        vm.prank(address(launcher));
        (uint256 settlementUAsset, uint256 settlementMemecoin) = splitter.settle(VERSE_ID);

        // Accounting == delivered assets: the measured pools equal the splitter's actual balance
        // increases (the donation inflated both sides equally).
        assertEq(settlementUAsset, uAsset.balanceOf(address(splitter)) - uAssetBefore, "pools equal delivered uAsset");
        assertEq(
            settlementMemecoin, memecoin.balanceOf(address(splitter)) - memecoinBefore, "pools equal delivered memecoin"
        );
        (uint256 storedUAsset, uint256 storedMemecoin) = _settlementPools();
        assertEq(storedUAsset, settlementUAsset, "stored settlement uAsset matches measured pool");
        assertEq(storedMemecoin, settlementMemecoin, "stored settlement memecoin matches measured pool");

        // PT solvency: the settled pool must cover every outstanding PT at the recorded ratio.
        uint256 ptSupply = IERC20(splitter.getPT(VERSE_ID)).totalSupply();
        assertGe(settlementUAsset, Math.mulDiv(ptSupply, 1, 3), "PT reserve never exceeds settlement uAsset");

        // The mid-window reentry into settle was rejected by the settled flag written before the
        // external redemption call.
        assertEq(launcher.reentryAttempts(), 1, "reentry attempted once");
        assertFalse(launcher.lastReentrySucceeded(), "reentry rejected");
        assertEq(
            bytes4(launcher.lastReentryReturnData()), IPOLSplitter.AlreadySettled.selector, "reentry hit settled flag"
        );

        // Full drain: redeem ALL PT (two floored calls) and ALL YT (two floored calls). Each floored
        // redemption leaves less than 1 wei behind, so what remains is bounded by the call count.
        vm.startPrank(HOLDER);
        splitter.redeemPT(VERSE_ID, 61 ether, HOLDER);
        splitter.redeemPT(VERSE_ID, 39 ether, HOLDER);
        splitter.redeemYT(VERSE_ID, 61 ether, HOLDER);
        splitter.redeemYT(VERSE_ID, 39 ether, HOLDER);
        vm.stopPrank();

        assertEq(IERC20(splitter.getPT(VERSE_ID)).totalSupply(), 0, "all PT redeemed");
        assertEq(IERC20(splitter.getYT(VERSE_ID)).totalSupply(), 0, "all YT redeemed");

        (uint256 uAssetLeft, uint256 memecoinLeft) = _settlementPools();
        assertLe(uAssetLeft, 4, "uAsset dust bounded by floored redemption calls");
        assertLe(memecoinLeft, 2, "memecoin dust bounded by floored redemption calls");
        assertLe(uAsset.balanceOf(address(splitter)), 4, "physical uAsset dust bounded");
        assertLe(memecoin.balanceOf(address(splitter)), 2, "physical memecoin dust bounded");
    }

    /// @dev Live settlement pools (splitInfos slots 7/8 of 11).
    function _settlementPools() internal view returns (uint256 settlementUAsset, uint256 settlementMemecoin) {
        (,,,,,, uint256 su, uint256 sm,,,) = splitter.splitInfos(VERSE_ID);
        return (su, sm);
    }
}

// ---------------------------------------------------------------------------
// 3. Solvency invariant: unclaimed residual claims + dust reserve <= held uAsset (stateful fuzz).
// ---------------------------------------------------------------------------

/// @notice Stateful handler driving three verses that share one uAsset through the real POLendUpgradeable
///         lifecycle: leveraged-genesis funding, finalize, dust-reserve funding, settlement (surplus
///         or deficit), residual claims, and raw uAsset donations.
/// @dev Expected reverts are swallowed with try/catch so a skipped call never breaks the run; the
///      solvency invariant is re-asserted after every handler call regardless. The settlement
///      recovery source is the preset-result launcher mock, with the recovered uAsset minted to
///      POLendUpgradeable before each settlement call (the launcher figure and the physical
///      delivery must match, or the debt repay burn would underflow).
///      VERSE_C is pre-seeded to the Locked state in the constructor: verses A/B must walk the full
///      interest -> finalize -> settle chain to become settleable, so without a pre-seeded verse a
///      run where the fuzzer never lands that chain in order would execute zero settlements and the
///      non-vacuity canary would fail on an otherwise healthy sequence.
contract ResidualSolvencyHandler is Test {
    uint256 internal constant VERSE_A = 1;
    uint256 internal constant VERSE_B = 2;
    uint256 internal constant VERSE_C = 3;
    address internal constant ACTOR_A = address(0xA1);
    address internal constant ACTOR_B = address(0xB1);
    address internal constant ACTOR_C = address(0xC1);
    address internal constant REC_A = address(0xA2);
    address internal constant REC_B = address(0xB2);
    address internal constant REC_C = address(0xC2);
    address internal constant FUNDER = address(0xF00D);
    uint256 internal constant RESERVE_CAP = 1_000 ether;
    // Interest paid into VERSE_C by the constructor's pre-seed (10 ether -> 100 ether debt at 0.1e18).
    uint256 internal constant PRESEEDED_INTEREST = 10 ether;

    BurnableMockERC20 internal uAsset;
    SettlementResultLauncher internal launcher;
    POLendUpgradeable internal polend;

    // Ghost ledgers: successful settlements (non-vacuity) and cumulative claimed residual uAsset.
    uint256 public settlementsExecuted;
    uint256 public successfulResidualClaims;
    uint256 public totalResidualClaimedUAsset;

    constructor() {
        uAsset = new BurnableMockERC20("UASSET", "UASSET");
        launcher = new SettlementResultLauncher();

        // interestRate 0.1e18 => debt = interest * 10; leveragedDebtFactor 10e18 over a
        // minTotalFund-funded cap base.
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
                            10e18,
                            address(this),
                            address(launcher),
                            address(0xD12),
                            address(this),
                            10000
                        )
                    )
                )
            )
        );

        launcher.setVerseUAsset(VERSE_A, address(uAsset));
        launcher.setVerseUAsset(VERSE_B, address(uAsset));
        launcher.setVerseUAsset(VERSE_C, address(uAsset));
        launcher.setGenesisFunds(VERSE_A, 0);
        launcher.setGenesisFunds(VERSE_B, 0);
        launcher.setGenesisFunds(VERSE_C, 0);
        launcher.setFundMetaData(address(uAsset), 1_000 ether, 1);
        polend.setMaxSettlementDustReserve(address(uAsset), uint128(RESERVE_CAP));
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_A);
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_B);
        vm.prank(address(launcher));
        polend.registerLendMarket(VERSE_C);

        // Pre-seed VERSE_C into Locked through the real entrypoints (no storage seeding), so a
        // single settleVerse call on it executes a settlement and the non-vacuity canary cannot
        // fail a run that never walks the full interest -> finalize -> settle chain on A/B.
        uAsset.mint(ACTOR_C, PRESEEDED_INTEREST);
        vm.startPrank(ACTOR_C);
        uAsset.approve(address(polend), PRESEEDED_INTEREST);
        polend.leveragedGenesis(VERSE_C, PRESEEDED_INTEREST, ACTOR_C);
        vm.stopPrank();
        vm.prank(address(launcher));
        polend.finalizeLeveragedGenesis(VERSE_C);

        uAsset.mint(FUNDER, 1_000_000 ether);
        vm.prank(FUNDER);
        uAsset.approve(address(polend), type(uint256).max);
    }

    // --- Fuzzer entry points (called in random order) ---

    /// @dev Add real-uAsset leveraged interest to a fuzzed verse. POLendUpgradeable's own state
    ///      machine gates re-entry (None/Genesis accepted, everything else skipped — VERSE_C is
    ///      already Locked from the pre-seed, so it always skips here); try/catch absorbs debt-cap
    ///      reverts so the run continues.
    function addLeveragedInterest(uint256 verseSeed, uint256 amountSeed) external {
        uint256 verseId = verseSeed % 3 == 0 ? VERSE_A : verseSeed % 3 == 1 ? VERSE_B : VERSE_C;
        IPOLend.MarketState state = polend.getLendMarket(verseId).state;
        if (state != IPOLend.MarketState.None && state != IPOLend.MarketState.Genesis) return;
        address actor = verseId == VERSE_A ? ACTOR_A : verseId == VERSE_B ? ACTOR_B : ACTOR_C;
        uint256 amount = bound(amountSeed, 1, 50 ether);
        uAsset.mint(actor, amount);
        vm.prank(actor);
        uAsset.approve(address(polend), amount);
        vm.prank(actor);
        try polend.leveragedGenesis(verseId, amount, actor) {} catch {}
    }

    /// @dev Finalize a fuzzed verse (Genesis -> Locked). Skips unless in Genesis with accrued debt;
    ///      finalize mints the debt to the launcher and sweeps the escrowed real interest out.
    function finalizeVerse(uint256 verseSeed) external {
        uint256 verseId = verseSeed % 3 == 0 ? VERSE_A : verseSeed % 3 == 1 ? VERSE_B : VERSE_C;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Genesis) return;
        if (polend.getTotalLeveragedDebt(verseId) == 0) return;
        vm.prank(address(launcher));
        try polend.finalizeLeveragedGenesis(verseId) {} catch {}
    }

    /// @dev Fund the shared per-uAsset dust reserve within remaining capacity (the reserve tokens
    ///      must physically enter custody, or deficit settlements would burn more than held).
    function fundReserve(uint256 amountSeed) external {
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        uint256 capacity = RESERVE_CAP - reserve;
        if (capacity == 0) return;
        uint256 amount = bound(amountSeed, 1, capacity);
        vm.prank(FUNDER);
        try polend.fundSettlementDustReserve(address(uAsset), amount) {} catch {}
    }

    /// @dev Settle a fuzzed verse (Locked -> Settled). A coin flip chooses a surplus settlement
    ///      (recovered = debt + residual, residual left for claims) or a deficit settlement
    ///      (recovered = debt - deficit, deficit consumed from the funded reserve; reverts when
    ///      the reserve cannot cover it and the try/catch swallows the revert). The recovered
    ///      uAsset is minted to POLendUpgradeable before the call so the debt repay has tokens
    ///      to burn.
    function settleVerse(uint256 verseSeed, uint256 residualSeed, uint256 deficitSeed) external {
        uint256 verseId = verseSeed % 3 == 0 ? VERSE_A : verseSeed % 3 == 1 ? VERSE_B : VERSE_C;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Locked) return;
        uint256 debt = polend.getTotalLeveragedDebt(verseId);
        if (debt == 0) return;
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));

        uint256 recovered;
        if (deficitSeed % 2 == 0) {
            recovered = debt + bound(residualSeed, 0, 50 ether);
        } else {
            uint256 maxDeficit = uint256(reserve) < debt ? uint256(reserve) : debt;
            if (maxDeficit == 0) return;
            uint256 deficit = bound(residualSeed, 1, maxDeficit);
            recovered = debt - deficit;
        }

        launcher.setSettlementResult(verseId, recovered);
        uAsset.mint(address(polend), recovered);
        vm.prank(address(launcher));
        try polend.executeGlobalSettlement(verseId) {
            settlementsExecuted += 1;
        } catch {}
    }

    /// @dev Claim the residual on a fuzzed verse (Settled only) to the actor's recipient.
    ///      try/catch absorbs the one-shot claimFlag and zero-interest reverts; the per-actor flag
    ///      makes each claim succeed at most once per verse.
    function claimResidual(uint256 verseSeed) external {
        uint256 verseId = verseSeed % 3 == 0 ? VERSE_A : verseSeed % 3 == 1 ? VERSE_B : VERSE_C;
        if (polend.getLendMarket(verseId).state != IPOLend.MarketState.Settled) return;
        address actor = verseId == VERSE_A ? ACTOR_A : verseId == VERSE_B ? ACTOR_B : ACTOR_C;
        address recipient = verseId == VERSE_A ? REC_A : verseId == VERSE_B ? REC_B : REC_C;
        vm.prank(actor);
        try polend.claimResidual(verseId, recipient) returns (uint256 uAssetAmount, uint256) {
            successfulResidualClaims += 1;
            totalResidualClaimedUAsset += uAssetAmount;
        } catch {}
    }

    /// @dev Raw donation: mint uAsset straight into POLendUpgradeable custody. This only strengthens
    ///      the solvency bound (custody grows with no claim or reserve attached).
    function donateUAssetToPolend(uint256 amountSeed) external {
        uAsset.mint(address(polend), bound(amountSeed, 1, 100 ether));
    }

    // --- Invariant view helpers ---

    /// @dev Σ residual recorded at settlement over Settled verses (residualStates is written once
    ///      at settlement and never decremented by claims).
    function settledResidualUAssetSum() public view returns (uint256 sum) {
        if (polend.getLendMarket(VERSE_A).state == IPOLend.MarketState.Settled) {
            (uint256 residual,) = polend.residualStates(VERSE_A);
            sum += residual;
        }
        if (polend.getLendMarket(VERSE_B).state == IPOLend.MarketState.Settled) {
            (uint256 residual,) = polend.residualStates(VERSE_B);
            sum += residual;
        }
        if (polend.getLendMarket(VERSE_C).state == IPOLend.MarketState.Settled) {
            (uint256 residual,) = polend.residualStates(VERSE_C);
            sum += residual;
        }
    }

    /// @dev Unclaimed residual = recorded residual minus cumulative claims. Floor-rounded pro-rata
    ///      payouts and the one-shot claim flags keep Σ claimed <= Σ recorded, so this cannot
    ///      underflow.
    function outstandingResidualUAsset() public view returns (uint256) {
        return settledResidualUAssetSum() - totalResidualClaimedUAsset;
    }

    /// @dev Solvency pair asserted by the invariant: (unclaimed residual + funded dust reserve,
    ///      uAsset actually held).
    function residualSolvency() public view returns (uint256 required, uint256 held) {
        (uint128 reserve,) = polend.settlementDustStates(address(uAsset));
        required = outstandingResidualUAsset() + uint256(reserve);
        held = uAsset.balanceOf(address(polend));
    }
}

/// @notice Solvency invariant suite for the residual-claim pools fed by POLendUpgradeable settlement.
contract POLendResidualSolvencyInvariants is StdInvariant, Test {
    ResidualSolvencyHandler internal handler;

    function setUp() external {
        handler = new ResidualSolvencyHandler();
        targetContract(address(handler));
        // Restrict the fuzzer to the six state mutators: the ghost/view helpers and anything
        // inherited from the test base are not meant to be fuzz-driven entry points.
        bytes4[] memory mutators = new bytes4[](6);
        mutators[0] = ResidualSolvencyHandler.addLeveragedInterest.selector;
        mutators[1] = ResidualSolvencyHandler.finalizeVerse.selector;
        mutators[2] = ResidualSolvencyHandler.fundReserve.selector;
        mutators[3] = ResidualSolvencyHandler.settleVerse.selector;
        mutators[4] = ResidualSolvencyHandler.claimResidual.selector;
        mutators[5] = ResidualSolvencyHandler.donateUAssetToPolend.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: mutators}));
    }

    /// @notice Across any handler sequence, the sum of unclaimed residual claims over settled verses
    ///         plus the funded settlement dust reserve never exceeds the uAsset POLendUpgradeable
    ///         actually holds.
    /// @dev Every custody inflow (escrowed interest, reserve funding, settlement recovery,
    ///      donations) either backs a recorded liability (residual, reserve) or is swept out at
    ///      exactly the amount it contributed (finalize sweep, deficit repay). A break means
    ///      settlement recorded residual or consumed reserve without the assets behind it.
    function invariant_OutstandingResidualClaimsPlusDustReserveNeverExceedHeldUAsset() external view {
        (uint256 required, uint256 held) = handler.residualSolvency();
        assertLe(required, held, "unclaimed residual + dust reserve exceed held uAsset");
    }

    /// @notice Non-vacuity guard: at least one settlement must actually execute per run, otherwise
    ///         the solvency invariant would pass on a run where every settle early-returned.
    function afterInvariant() external view {
        assertGt(handler.settlementsExecuted(), 0, "no settlement executed in this run");
    }

    /// @notice Canary proving the full lifecycle is reachable through the handler: fund, finalize,
    ///         settle with a surplus, claim the residual. If this stops passing, the fuzz invariant
    ///         is asserting 0 <= 0.
    function test_SettlementLifecycleReachable() external {
        handler.addLeveragedInterest(0, 10 ether); // VERSE_A, ACTOR_A pays 10 real uAsset interest
        handler.finalizeVerse(0); // Genesis -> Locked, debt 100 ether
        handler.fundReserve(5 ether); // FUNDER credits 5 ether into the shared dust reserve
        handler.settleVerse(0, 5 ether, 0); // surplus settlement: residual 5 uAsset left for claims
        handler.claimResidual(0); // ACTOR_A claims the residual to REC_A

        assertGt(handler.settlementsExecuted(), 0, "settlement executed on happy path");
        assertGt(handler.successfulResidualClaims(), 0, "residual claim must succeed");
        assertGt(handler.totalResidualClaimedUAsset(), 0, "claim delivered uAsset");

        (uint256 required, uint256 held) = handler.residualSolvency();
        assertLe(required, held, "solvency bound holds on happy path");
        assertGt(held, 0, "non-trivial custody on happy path");
    }
}
