// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {RealisticSwapManagerHarness} from "../swap/helpers/RealisticSwapManagerHarness.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";
import {MemeverseLauncherUpgradeable} from "../../src/verse/MemeverseLauncherUpgradeable.sol";
import {MemeverseLaunchImpl} from "../../src/verse/MemeverseLaunchImpl.sol";
import {MemeverseSettlementImpl} from "../../src/verse/MemeverseSettlementImpl.sol";
import {MemeverseFeePreviewReader} from "../../src/verse/MemeverseFeePreviewReader.sol";
import {MemeverseLiquidityImpl} from "../../src/verse/MemeverseLiquidityImpl.sol";
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {POLSplitterUpgradeable} from "../../src/polend/POLSplitterUpgradeable.sol";
import {IPOLend} from "../../src/polend/interfaces/IPOLend.sol";
import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {GenesisCreditRegistry} from "../../src/credit/GenesisCreditRegistry.sol";

import {MemeverseLauncherTestHelper} from "../mocks/verse/MemeverseLauncherTestHelper.sol";
import {MockOFTDispatcher} from "../mocks/verse/LauncherLifecycleMocks.sol";
import {LzEndpointRegistryMock} from "../mocks/common/LzEndpointRegistryMock.sol";
import {MockLauncherSwapIntegrationProxyDeployer} from "../mocks/verse/LauncherSwapIntegrationMocks.sol";
import {UniversalAssetForPOLendSettlementInvariant} from "../mocks/verse/LauncherSettlementMocks.sol";
import {GenesisCreditEndpointStub} from "../mocks/credit/GenesisCreditEndpointStub.sol";

/// @notice Minimal OutStake router surface consumed by the external integration fixture.
interface IOutstakeRouterCreditCombo {
    function setPolend(address polend_) external;

    function polend() external view returns (address);

    function memeverseLauncher() external view returns (address);

    function leveragedGenesisWithCreditAndPreorderByUAsset(
        uint256 verseId,
        uint256 creditAmount,
        uint256 preorderAmount
    ) external;

    function leveragedGenesisWithCreditAndPreorderByPSM(
        uint256 verseId,
        uint256 creditAmount,
        address reserveToken,
        uint256 amountIn
    ) external payable;
}

/// @notice Real-stack launch-gate integration tests exercising `MemeverseLauncherUpgradeable` +
///         `MemeverseLaunchImpl` + `POLendUpgradeable` + `POLSplitterUpgradeable` + `GenesisCredit`
///         + the real Uniswap v4 swap stack. Verifies that GenesisCredit never satisfies
///         `minTotalFund` while still participating in refund and finalize flows.
contract MemeverseLauncherCreditLaunchGateTest is Test, MemeverseLauncherTestHelper, HookStorageHelper {
    uint256 internal constant VERSE_ID = 1;
    uint256 internal constant MIN_TOTAL_FUND = 1 ether;
    bytes32 internal constant LEVERAGED_GENESIS_WITH_CREDIT_TOPIC =
        keccak256("LeveragedGenesisWithCredit(uint256,address,address,uint256)");
    bytes32 internal constant PREORDER_TOPIC = keccak256("Preorder(uint256,address,address,uint256)");

    address internal constant REGISTRAR = address(0xBEEF);
    address internal constant NORMAL_USER = address(0xAAA1);
    address internal constant REAL_USER = address(0x1E4);
    address internal constant MIXED_USER = address(0x1E5);
    address internal constant CREDIT_USER = address(0xC2ED);
    address internal constant REAL_REC = address(0x1E40);
    address internal constant MIXED_REC = address(0x1E50);
    address internal constant CREDIT_REC = address(0xC2E0);
    address internal constant TREASURY = address(0x7EA5);

    RealisticSwapManagerHarness internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseSwapRouter internal router;
    MemeverseLauncherUpgradeable internal launcher;
    address internal launcherProxy;
    POLendUpgradeable internal polend;
    POLSplitterUpgradeable internal splitter;
    GenesisCreditRegistry internal creditRegistry;
    GenesisCredit internal credit;
    UniversalAssetForPOLendSettlementInvariant internal uAsset;
    uint128 internal endTime;

    function setUp() external {
        manager = new RealisticSwapManagerHarness();
        MockLauncherSwapIntegrationProxyDeployer proxyDeployer =
            new MockLauncherSwapIntegrationProxyDeployer(address(0xCAFE), address(0xF00D));
        LzEndpointRegistryMock lzRegistry = new LzEndpointRegistryMock();
        MockOFTDispatcher dispatcher = new MockOFTDispatcher();
        uAsset = new UniversalAssetForPOLendSettlementInvariant();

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
                        address(lzRegistry),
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

        address hookProxy =
            deployHookAtFlagAddress(IPoolManager(address(manager)), address(this), TREASURY, address(launcher));
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            new MemeverseUniswapHookLens(IPoolManager(address(manager))),
            IPermit2(address(new MockPermit2ForRouterTest()))
        );

        POLSplitterUpgradeable splitterImpl = new POLSplitterUpgradeable();
        splitter = POLSplitterUpgradeable(
            address(
                new ERC1967Proxy(
                    address(splitterImpl),
                    abi.encodeCall(POLSplitterUpgradeable.initialize, (address(this), launcherProxy))
                )
            )
        );

        GenesisCreditEndpointStub endpoint = new GenesisCreditEndpointStub();
        creditRegistry = new GenesisCreditRegistry(address(endpoint), address(this));
        credit = GenesisCredit(creditRegistry.deployCredit(address(uAsset), "GenesisCredit", "GCR", address(this)));
        credit.setMintCap(address(this), type(uint256).max);

        // interestRate = 0.1e18, leveragedDebtFactor = 10e18, creditDebtCapRatio = 10000:
        // at zero normal funds, debtCap = creditDebtCap = 10 * MIN_TOTAL_FUND = 10 ether,
        // filled completely by 1 ether of GenesisCredit interest.
        POLendUpgradeable polendImpl = new POLendUpgradeable();
        polend = POLendUpgradeable(
            address(
                new ERC1967Proxy(
                    address(polendImpl),
                    abi.encodeCall(
                        POLendUpgradeable.initialize,
                        (
                            address(this),
                            0.1 ether,
                            10 ether,
                            TREASURY,
                            launcherProxy,
                            address(splitter),
                            address(creditRegistry),
                            10000
                        )
                    )
                )
            )
        );

        // POLend is the credit sink: escrow and refund legs move credit through it.
        credit.setCreditSink(address(polend), true);

        setPolendForTest(launcherProxy, address(polend));
        setPolSplitterForTest(launcherProxy, address(splitter));
        polend.setMaxSettlementDustReserve(address(uAsset), type(uint128).max);

        hook.setPoolInitializer(address(router));
        launcher.setMemeverseUniswapHook(address(hook));
        launcher.setMemeverseSwapRouter(address(router));
        launcher.setLaunchImpl(address(new MemeverseLaunchImpl()));
        launcher.setSettlementImpl(address(new MemeverseSettlementImpl()));
        launcher.setFeePreviewReader(address(new MemeverseFeePreviewReader(address(launcher))));
        launcher.setLiquidityImpl(address(new MemeverseLiquidityImpl()));
        launcher.setMemeverseProxyDeployer(address(proxyDeployer));
        launcher.setYieldDispatcher(address(dispatcher));
        launcher.setFundMetaData(address(uAsset), MIN_TOTAL_FUND, 1);

        endTime = uint128(block.timestamp + 1 days);
        uint32[] memory omnichainIds = new uint32[](1);
        omnichainIds[0] = uint32(block.chainid);
        vm.prank(REGISTRAR);
        launcher.registerMemeverse(
            "CreditGate",
            "CGATE",
            VERSE_ID,
            endTime,
            uint128(block.timestamp + 2 days),
            omnichainIds,
            address(uAsset),
            true
        );

        IMemeverseLauncher.Memeverse memory verse = launcher.getMemeverseByVerseId(VERSE_ID);
        hook.setProtocolFeeCurrency(Currency.wrap(address(uAsset)), true);
        hook.setProtocolFeeCurrency(Currency.wrap(verse.memecoin), true);
        hook.setProtocolFeeCurrency(Currency.wrap(verse.pol), true);
    }

    function _enterNormalGenesis(address user, uint256 amount) internal {
        uAsset.mint(user, amount);
        vm.startPrank(user);
        uAsset.approve(launcherProxy, amount);
        launcher.genesis(VERSE_ID, amount, user);
        vm.stopPrank();
    }

    function _enterRealInterest(address user, uint256 amount) internal {
        uAsset.mint(user, amount);
        vm.startPrank(user);
        uAsset.approve(address(polend), amount);
        polend.leveragedGenesis(VERSE_ID, amount, user);
        vm.stopPrank();
    }

    function _claimAndEnterCredit(address user, uint256 amount) internal {
        credit.mint(user, amount);
        vm.startPrank(user);
        credit.approve(address(polend), amount);
        polend.leveragedGenesisWithCredit(VERSE_ID, amount, user);
        vm.stopPrank();
    }

    function _deployOutstakeRouter() internal returns (address combo) {
        bytes memory initcode = vm.envOr("OUTSTAKE_ROUTER_INITCODE", bytes(""));
        if (initcode.length == 0) {
            vm.skip(true);
            return address(0);
        }
        bytes memory creationCode = abi.encodePacked(initcode, abi.encode(address(this), launcherProxy));
        address deployed;
        assembly {
            deployed := create(0, add(creationCode, 0x20), mload(creationCode))
        }
        require(deployed != address(0), "OutStake router deployment failed");
        return deployed;
    }

    function _assertCreditComboEvents(Vm.Log[] memory logs, address combo, uint256 creditAmount, uint256 preorderAmount)
        internal
        view
    {
        uint256 creditIndex = type(uint256).max;
        uint256 preorderIndex = type(uint256).max;
        bytes32 userTopic = bytes32(uint256(uint160(CREDIT_USER)));

        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(polend) && logs[i].topics[0] == LEVERAGED_GENESIS_WITH_CREDIT_TOPIC) {
                assertEq(creditIndex, type(uint256).max, "one credit event");
                creditIndex = i;
                assertEq(logs[i].topics[1], bytes32(VERSE_ID), "credit event verse");
                assertEq(logs[i].topics[2], userTopic, "credit event payer");
                assertEq(logs[i].topics[3], userTopic, "credit event user");
                assertEq(abi.decode(logs[i].data, (uint256)), creditAmount, "credit event amount");
            }
            if (logs[i].emitter == launcherProxy && logs[i].topics[0] == PREORDER_TOPIC) {
                assertEq(preorderIndex, type(uint256).max, "one preorder event");
                preorderIndex = i;
                assertEq(logs[i].topics[1], bytes32(VERSE_ID), "preorder event verse");
                assertEq(logs[i].topics[2], bytes32(uint256(uint160(combo))), "preorder caller is the router");
                assertEq(logs[i].topics[3], userTopic, "preorder event user");
                assertEq(abi.decode(logs[i].data, (uint256)), preorderAmount, "preorder event amount");
            }
        }
        assertTrue(creditIndex != type(uint256).max, "credit event emitted");
        assertTrue(preorderIndex != type(uint256).max, "preorder event emitted");
        assertLt(creditIndex, preorderIndex, "credit event precedes preorder event");
    }

    function test_CreditE2E_ExactCapacityAndRefund() external {
        address combo = _deployOutstakeRouter();
        if (combo == address(0)) return;

        assertEq(polend.creditRouter(), address(0), "routed credit entry starts disabled");
        assertTrue(credit.isCreditSink(address(polend)), "POLend is the Credit sink");
        assertFalse(credit.isCreditSink(combo), "router is never a Credit sink");

        IOutstakeRouterCreditCombo(combo).setPolend(address(polend));
        assertEq(IOutstakeRouterCreditCombo(combo).polend(), address(polend), "router POLend binding");
        assertEq(IOutstakeRouterCreditCombo(combo).memeverseLauncher(), launcherProxy, "router launcher binding");
        assertEq(polend.launcher(), launcherProxy, "POLend launcher binding");

        credit.mint(CREDIT_USER, 1 ether);
        uAsset.mint(CREDIT_USER, 1.75 ether);
        vm.startPrank(CREDIT_USER);
        credit.approve(address(polend), 1 ether);
        uAsset.approve(combo, 1.75 ether);
        vm.stopPrank();

        vm.prank(CREDIT_USER);
        vm.expectRevert(IPOLend.PermissionDenied.selector);
        IOutstakeRouterCreditCombo(combo).leveragedGenesisWithCreditAndPreorderByUAsset(VERSE_ID, 1 ether, 1.75 ether);
        assertEq(credit.balanceOf(CREDIT_USER), 1 ether, "unbound router moves no Credit");
        assertEq(uAsset.balanceOf(CREDIT_USER), 1.75 ether, "unbound router moves no uAsset");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 0, "unbound router books no debt");
        (uint256 paidBefore,,) = launcher.userPreorderData(VERSE_ID, CREDIT_USER);
        assertEq(paidBefore, 0, "unbound router books no preorder");

        polend.setCreditRouter(combo);
        assertEq(polend.creditRouter(), combo, "POLend trusts the router");
        assertEq(launcher.previewPreorderCapacity(VERSE_ID), 0, "no preorder capacity before credit");

        vm.recordLogs();
        vm.prank(CREDIT_USER);
        IOutstakeRouterCreditCombo(combo).leveragedGenesisWithCreditAndPreorderByUAsset(VERSE_ID, 1 ether, 1.75 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertCreditComboEvents(logs, combo, 1 ether, 1.75 ether);

        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 10 ether, "credit interest books 10x debt");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 1 ether, "credit interest ledger");
        assertEq(polend.totalInterestPaid(VERSE_ID, CREDIT_USER), 1 ether, "user interest ledger");
        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(credit), "market caches Credit");
        (uint256 paid,,) = launcher.userPreorderData(VERSE_ID, CREDIT_USER);
        assertEq(paid, 1.75 ether, "preorder recorded at exact capacity");
        assertEq(launcher.previewPreorderCapacity(VERSE_ID), 0, "capacity exhausted");
        assertEq(credit.balanceOf(address(polend)), 1 ether, "POLend escrows the Credit");
        assertEq(credit.balanceOf(CREDIT_USER), 0, "user paid the Credit");
        assertEq(credit.balanceOf(combo), 0, "router never holds Credit");
        assertEq(credit.allowance(CREDIT_USER, address(polend)), 0, "POLend consumed exact Credit allowance");
        assertEq(credit.allowance(CREDIT_USER, combo), 0, "router has no Credit allowance");
        assertEq(uAsset.balanceOf(CREDIT_USER), 0, "user paid the preorder uAsset");
        assertEq(uAsset.balanceOf(combo), 0, "router holds no uAsset residual");
        assertEq(uAsset.balanceOf(launcherProxy), 1.75 ether, "launcher holds the preorder uAsset");

        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "credit-only verse refunds"
        );

        vm.startPrank(CREDIT_USER);
        assertEq(launcher.refundPreorder(VERSE_ID), 1.75 ether, "preorder refunded in full");
        assertEq(polend.claimRefund(VERSE_ID, CREDIT_REC), 0, "credit-only verse returns no real uAsset");
        vm.stopPrank();

        assertEq(uAsset.balanceOf(CREDIT_USER), 1.75 ether, "preorder uAsset returned");
        assertEq(credit.balanceOf(CREDIT_USER), 1 ether, "Credit returned to the caller");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "no Credit sent to recipient argument");
        assertEq(credit.balanceOf(address(polend)), 0, "POLend Credit escrow drained");
        assertEq(launcher.getGenesisLaunchProgress(VERSE_ID).totalRealFunds, 0, "Credit did not fill real funds");
        assertFalse(
            launcher.getGenesisLaunchProgress(VERSE_ID).meetMinTotalFund,
            "preorder and Credit do not satisfy the launch gate"
        );
    }

    function test_CreditE2E_OneWeiOverRollsBack() external {
        address combo = _deployOutstakeRouter();
        if (combo == address(0)) return;

        IOutstakeRouterCreditCombo(combo).setPolend(address(polend));
        polend.setCreditRouter(combo);

        credit.mint(CREDIT_USER, 1 ether);
        uAsset.mint(CREDIT_USER, 1.75 ether + 1);
        vm.startPrank(CREDIT_USER);
        credit.approve(address(polend), 1 ether);
        uAsset.approve(combo, 1.75 ether + 1);
        vm.stopPrank();

        vm.prank(CREDIT_USER);
        vm.expectRevert(IMemeverseLauncher.InvalidLength.selector);
        IOutstakeRouterCreditCombo(combo)
            .leveragedGenesisWithCreditAndPreorderByUAsset(VERSE_ID, 1 ether, 1.75 ether + 1);

        assertEq(polend.getLendMarket(VERSE_ID).creditToken, address(0), "reverted call leaves cache unset");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0, "reverted call leaves credit ledger empty");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 0, "reverted call leaves debt empty");
        assertEq(polend.totalInterestPaid(VERSE_ID, CREDIT_USER), 0, "reverted call leaves user interest empty");
        assertEq(credit.allowance(CREDIT_USER, address(polend)), 1 ether, "Credit allowance restored");
        assertEq(credit.balanceOf(CREDIT_USER), 1 ether, "Credit balance restored");
        assertEq(credit.balanceOf(address(polend)), 0, "POLend Credit escrow empty");
        assertEq(uAsset.balanceOf(CREDIT_USER), 1.75 ether + 1, "uAsset balance restored");
        assertEq(uAsset.allowance(CREDIT_USER, combo), 1.75 ether + 1, "uAsset allowance restored");
        assertEq(uAsset.balanceOf(combo), 0, "router uAsset balance empty");
        assertEq(uAsset.balanceOf(launcherProxy), 0, "launcher uAsset balance empty");
        assertEq(launcher.previewPreorderCapacity(VERSE_ID), 0, "preorder capacity unchanged");
        (uint256 paid,,) = launcher.userPreorderData(VERSE_ID, CREDIT_USER);
        assertEq(paid, 0, "preorder record unchanged");
    }

    function test_PureCreditFullDebtCap_CannotLaunchRefundsAndReturnsCredit() external {
        _claimAndEnterCredit(CREDIT_USER, 1 ether);

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.totalLeveragedDebt, info.debtCap, "credit fills entire debt cap");

        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalNormalFunds, 0, "no normal funds");
        assertEq(progress.totalRealLeveragedInterest, 0, "no real leveraged interest");
        assertEq(progress.totalRealFunds, 0, "zero real funds");
        assertEq(progress.minTotalFund, MIN_TOTAL_FUND, "min total fund");
        assertFalse(progress.meetMinTotalFund, "pure credit does not meet min");

        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(endTime)));
        launcher.changeStage(VERSE_ID);

        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "pure credit transitions to Refund"
        );
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Refund), "market Refund");

        vm.prank(CREDIT_USER);
        uint256 realRefund = polend.claimRefund(VERSE_ID, CREDIT_REC);
        assertEq(realRefund, 0, "no real uAsset refunded");
        assertEq(uAsset.balanceOf(CREDIT_REC), 0, "no uAsset transferred");
        assertEq(credit.balanceOf(CREDIT_USER), 1 ether, "full credit refunded to caller");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "no credit sent to recipient argument");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow drained");
    }

    function test_MixedShortfall_NormalPlusRealBelowMin_RefundsRealAndCredit() external {
        _enterNormalGenesis(NORMAL_USER, 0.4 ether);
        _enterRealInterest(REAL_USER, 0.5 ether);
        _claimAndEnterCredit(CREDIT_USER, 0.2 ether);

        // Nominal sum 0.4 + 0.7 = 1.1 >= 1.0, yet real sum 0.4 + 0.5 = 0.9 < 1.0.
        assertGe(
            launcher.totalNormalFunds(VERSE_ID) + polend.getTotalLeveragedInterest(VERSE_ID),
            MIN_TOTAL_FUND,
            "aggregate clears min"
        );
        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalNormalFunds, 0.4 ether, "normal funds");
        assertEq(progress.totalRealLeveragedInterest, 0.5 ether, "real interest excludes credit");
        assertEq(progress.totalRealFunds, 0.9 ether, "real funds total");
        assertFalse(progress.meetMinTotalFund, "shortfall cannot launch");

        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(endTime)));
        launcher.changeStage(VERSE_ID);

        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "mixed shortfall transitions to Refund"
        );
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Refund), "market Refund");

        vm.prank(REAL_USER);
        uint256 realRefund = polend.claimRefund(VERSE_ID, REAL_REC);
        assertEq(realRefund, 0.5 ether, "real refund return value");
        assertEq(uAsset.balanceOf(REAL_REC), 0.5 ether, "real interest refunded");
        assertEq(credit.balanceOf(REAL_REC), 0, "no credit sent to real user");

        vm.prank(CREDIT_USER);
        uint256 creditUserRealRefund = polend.claimRefund(VERSE_ID, CREDIT_REC);
        assertEq(creditUserRealRefund, 0, "credit user real refund is zero");
        assertEq(credit.balanceOf(CREDIT_USER), 0.2 ether, "credit refunded to caller");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "no credit sent to recipient argument");
        assertEq(uAsset.balanceOf(CREDIT_REC), 0, "no uAsset sent to credit user");

        assertEq(uAsset.balanceOf(address(polend)), 0, "real escrow drained");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow drained");
    }

    function test_MixedRealMeetsMinWithCredit_LocksSweepsRealAndBurnsCredit() external {
        _enterNormalGenesis(NORMAL_USER, 0.4 ether);
        _enterRealInterest(REAL_USER, 0.6 ether);
        _claimAndEnterCredit(CREDIT_USER, 0.2 ether);

        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalNormalFunds, 0.4 ether, "normal funds");
        assertEq(progress.totalRealLeveragedInterest, 0.6 ether, "real interest excludes credit");
        assertEq(progress.totalRealFunds, MIN_TOTAL_FUND, "real funds meet min");
        assertTrue(progress.meetMinTotalFund, "real funds satisfy launch gate");

        assertEq(credit.balanceOf(address(polend)), 0.2 ether, "credit escrowed pre-launch");
        assertEq(credit.totalSupply(), 0.2 ether, "credit supply pre-launch");

        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Locked),
            "flashGenesis locks when real funds meet min"
        );
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Locked), "market Locked");
        assertEq(uAsset.balanceOf(TREASURY), 0.6 ether, "real interest swept to treasury");
        assertEq(credit.balanceOf(address(polend)), 0, "escrowed credit burned");
        assertEq(credit.totalSupply(), 0, "credit supply burned to zero");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 8 ether, "aggregate debt preserved");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0.2 ether, "credit tally preserved");
    }

    function test_Ratio5000_NormalMeetsMin_PureCreditLeverageLocksSweepsAndBurns() external {
        polend.setCreditDebtCapRatio(5000);
        _enterNormalGenesis(NORMAL_USER, MIN_TOTAL_FUND);
        _claimAndEnterCredit(CREDIT_USER, 0.3 ether);

        IPOLend.LeveragedDebtInfo memory info = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(info.debtCap, 10 ether, "debtCap at minTotalFund base");
        assertEq(info.creditDebtCap, 5 ether, "credit sub-cap at 5000 bps");
        assertEq(info.totalLeveragedDebt, 3 ether, "credit-only leverage debt");

        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalNormalFunds, MIN_TOTAL_FUND, "normal funds meet min");
        assertEq(progress.totalRealLeveragedInterest, 0, "no real leveraged interest");
        assertEq(progress.totalRealFunds, MIN_TOTAL_FUND, "real funds meet min");
        assertTrue(progress.meetMinTotalFund, "normal genesis alone satisfies launch gate");

        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Locked),
            "normal-funded verse with credit-only leverage locks"
        );
        assertEq(uAsset.balanceOf(TREASURY), 0, "no real leveraged interest swept to treasury");
        assertEq(credit.balanceOf(address(polend)), 0, "escrowed credit burned");
        assertEq(credit.totalSupply(), 0, "credit supply burned to zero");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0.3 ether, "credit interest tally preserved");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 3 ether, "credit-backed debt minted");
    }

    function test_RealFundsOneWeiBelowMin_CannotLaunchAndRefunds() external {
        _enterNormalGenesis(NORMAL_USER, MIN_TOTAL_FUND - 1);

        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalRealFunds, MIN_TOTAL_FUND - 1, "one wei below min");
        assertFalse(progress.meetMinTotalFund, "one wei below min cannot launch");

        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(endTime)));
        launcher.changeStage(VERSE_ID);

        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "one wei below min enters Refund"
        );
    }

    function test_RealFundsExactMin_Launches() external {
        _enterNormalGenesis(NORMAL_USER, MIN_TOTAL_FUND);

        assertTrue(launcher.getGenesisLaunchProgress(VERSE_ID).meetMinTotalFund, "exact min meets launch gate");
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Locked), "exact min launches"
        );
    }

    function test_PureCreditPause_BlocksFinalizeUntilUnpause_ThenLaunchesAndBurns() external {
        _enterNormalGenesis(NORMAL_USER, MIN_TOTAL_FUND);
        _claimAndEnterCredit(CREDIT_USER, 0.2 ether);

        assertTrue(launcher.getGenesisLaunchProgress(VERSE_ID).meetMinTotalFund, "real funds meet min");
        uint256 launcherBalanceBefore = uAsset.balanceOf(launcherProxy);
        assertEq(launcherBalanceBefore, MIN_TOTAL_FUND, "normal funds held in launcher");

        credit.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        launcher.changeStage(VERSE_ID);

        assertEq(
            uint256(launcher.getStageByVerseId(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Genesis),
            "stage stays Genesis while credit is paused"
        );
        assertEq(
            uint256(polend.getLendMarket(VERSE_ID).state),
            uint256(IPOLend.MarketState.Genesis),
            "market stays Genesis while credit is paused"
        );
        assertEq(uAsset.balanceOf(launcherProxy), launcherBalanceBefore, "launcher normal funds untouched");

        credit.unpause();

        assertEq(
            uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Locked), "unpause allows launch"
        );
        assertEq(uAsset.balanceOf(TREASURY), 0, "no real leveraged interest swept to treasury");
        assertEq(credit.balanceOf(address(polend)), 0, "escrowed credit burned after unpause");
        assertEq(credit.totalSupply(), 0, "credit supply burned to zero");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 2 ether, "credit-backed debt minted");
    }

    function test_NoFlashGenesis_RequiresStrictTimeAfterEndTime() external {
        uint256 noFlashVerse = 2;
        uint128 noFlashEnd = uint128(block.timestamp + 2 days);
        uint32[] memory omnichainIds = new uint32[](1);
        omnichainIds[0] = uint32(block.chainid);

        vm.prank(REGISTRAR);
        launcher.registerMemeverse(
            "NoFlash",
            "NFL",
            noFlashVerse,
            noFlashEnd,
            uint128(block.timestamp + 3 days),
            omnichainIds,
            address(uAsset),
            false
        );
        IMemeverseLauncher.Memeverse memory v2 = launcher.getMemeverseByVerseId(noFlashVerse);
        hook.setProtocolFeeCurrency(Currency.wrap(v2.memecoin), true);
        hook.setProtocolFeeCurrency(Currency.wrap(v2.pol), true);

        uAsset.mint(NORMAL_USER, MIN_TOTAL_FUND);
        vm.startPrank(NORMAL_USER);
        uAsset.approve(launcherProxy, MIN_TOTAL_FUND);
        launcher.genesis(noFlashVerse, MIN_TOTAL_FUND, NORMAL_USER);
        vm.stopPrank();

        assertTrue(launcher.getGenesisLaunchProgress(noFlashVerse).meetMinTotalFund, "funding meets min before endTime");

        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(noFlashEnd)));
        launcher.changeStage(noFlashVerse);

        vm.warp(uint256(noFlashEnd));
        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(noFlashEnd)));
        launcher.changeStage(noFlashVerse);

        vm.warp(uint256(noFlashEnd) + 1);
        assertEq(
            uint256(launcher.changeStage(noFlashVerse)), uint256(IMemeverseLauncher.Stage.Locked), "locks after endTime"
        );
        assertEq(
            uint256(polend.getLendMarket(noFlashVerse).state),
            uint256(IPOLend.MarketState.None),
            "pure-normal Locked verse keeps POLend market None"
        );
    }

    function test_LiveMinTotalFundChange_UpdatesProgressAndGate() external {
        _enterNormalGenesis(NORMAL_USER, 0.5 ether);
        assertFalse(launcher.getGenesisLaunchProgress(VERSE_ID).meetMinTotalFund, "below 1 ether min");

        launcher.setFundMetaData(address(uAsset), 0.5 ether, 1);
        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.minTotalFund, 0.5 ether, "live minTotalFund reflected");
        assertTrue(progress.meetMinTotalFund, "meets lowered live minTotalFund");

        assertEq(
            uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Locked), "locks under live min"
        );
    }

    function test_PreorderCapTracksCreditDebtAndRefundsOnFailure() external {
        _claimAndEnterCredit(CREDIT_USER, 1 ether);
        // Credit interest 1 ether at 10% rate -> debt 10 ether; preorder cap ratio 2500 bps => 1.75 ether.
        assertEq(
            launcher.previewPreorderCapacity(VERSE_ID), 1.75 ether, "preorder capacity includes credit-derived debt"
        );

        uAsset.mint(NORMAL_USER, 1.75 ether);
        vm.startPrank(NORMAL_USER);
        uAsset.approve(launcherProxy, 1.75 ether);
        launcher.preorder(VERSE_ID, 1.75 ether, NORMAL_USER);
        vm.stopPrank();
        assertEq(launcher.previewPreorderCapacity(VERSE_ID), 0, "preorder capacity exhausted");

        vm.prank(NORMAL_USER);
        vm.expectRevert(IMemeverseLauncher.InvalidLength.selector);
        launcher.preorder(VERSE_ID, 1, NORMAL_USER);

        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "credit-only verse refunds"
        );

        uint256 beforeBalance = uAsset.balanceOf(NORMAL_USER);
        vm.prank(NORMAL_USER);
        uint256 refunded = launcher.refundPreorder(VERSE_ID);
        assertEq(refunded, 1.75 ether, "preorder refunded in full");
        assertEq(uAsset.balanceOf(NORMAL_USER), beforeBalance + 1.75 ether, "preorder uAsset returned");

        vm.prank(CREDIT_USER);
        uint256 creditOnlyRefund = polend.claimRefund(VERSE_ID, CREDIT_REC);
        assertEq(creditOnlyRefund, 0, "credit-only refund returns no real uAsset");
        assertEq(credit.balanceOf(CREDIT_USER), 1 ether, "credit participant refunded in full to caller");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "no credit sent to recipient argument");
        assertEq(uAsset.balanceOf(address(launcherProxy)), 0, "launcher preorder escrow drained");
        assertEq(uAsset.balanceOf(address(polend)), 0, "polend real escrow empty");
        assertEq(credit.balanceOf(address(polend)), 0, "polend credit escrow drained");
    }

    function test_SetFundMetaDataMidGenesis_LiveUpdatesProgressDebtCapsAndGate() external {
        polend.setCreditDebtCapRatio(5000);
        _enterNormalGenesis(NORMAL_USER, 0.4 ether);
        _enterRealInterest(REAL_USER, 0.2 ether);
        _claimAndEnterCredit(CREDIT_USER, 0.1 ether);

        IMemeverseLauncher.GenesisLaunchProgress memory progress = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(progress.totalNormalFunds, 0.4 ether, "normal funds");
        assertEq(progress.totalRealLeveragedInterest, 0.2 ether, "real leveraged interest");
        assertEq(progress.totalRealFunds, 0.6 ether, "real funds");
        assertEq(progress.minTotalFund, MIN_TOTAL_FUND, "initial min");
        assertFalse(progress.meetMinTotalFund, "real funds below initial min");

        IPOLend.LeveragedDebtInfo memory beforeLower = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(beforeLower.debtCap, 10 ether, "debtCap at 1 ether base");
        assertEq(beforeLower.creditDebtCap, 5 ether, "creditDebtCap at 1 ether base");
        assertEq(beforeLower.remainingAdditionalInterest, 0.7 ether, "total headroom at 1 ether base");
        assertEq(beforeLower.remainingAdditionalCreditInterest, 0.4 ether, "credit headroom at 1 ether base");

        // Raise live min to 2 ether: progress gate false, debt caps expand from new base 2 ether.
        launcher.setFundMetaData(address(uAsset), 2 ether, 1);
        IMemeverseLauncher.GenesisLaunchProgress memory raised = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(raised.minTotalFund, 2 ether, "live raised min");
        assertEq(raised.totalRealFunds, 0.6 ether, "unchanged real funds");
        assertFalse(raised.meetMinTotalFund, "raised min fails gate");

        IPOLend.LeveragedDebtInfo memory afterRaise = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(afterRaise.debtCap, 20 ether, "debtCap at 2 ether base");
        assertEq(afterRaise.creditDebtCap, 10 ether, "creditDebtCap at 2 ether base");
        assertEq(afterRaise.remainingAdditionalInterest, 1.7 ether, "total headroom at 2 ether base");
        assertEq(afterRaise.remainingAdditionalCreditInterest, 0.9 ether, "credit headroom at 2 ether base");

        // Lower live min to 0.5 ether: flashGenesis gate now passes; caps shrink to the 0.5 base.
        launcher.setFundMetaData(address(uAsset), 0.5 ether, 1);
        IMemeverseLauncher.GenesisLaunchProgress memory lowered = launcher.getGenesisLaunchProgress(VERSE_ID);
        assertEq(lowered.minTotalFund, 0.5 ether, "live lowered min");
        assertTrue(lowered.meetMinTotalFund, "lowered min passes gate");

        IPOLend.LeveragedDebtInfo memory afterLower = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(afterLower.debtCap, 5 ether, "debtCap at 0.5 ether base");
        assertEq(afterLower.creditDebtCap, 2.5 ether, "creditDebtCap at 0.5 ether base");
        assertEq(afterLower.remainingAdditionalInterest, 0.2 ether, "total headroom at 0.5 ether base");
        assertEq(afterLower.remainingAdditionalCreditInterest, 0.15 ether, "credit headroom at 0.5 ether base");

        // Fill exact live credit headroom, then +1 wei trips CreditDebtCapExceeded.
        _claimAndEnterCredit(CREDIT_USER, 0.15 ether);
        IPOLend.LeveragedDebtInfo memory filled = polend.getLeveragedDebtInfo(VERSE_ID);
        assertEq(filled.remainingAdditionalCreditInterest, 0, "credit headroom filled under live min");
        assertEq(filled.totalCreditInterest, 0.25 ether, "credit total updated");

        credit.mint(CREDIT_USER, 1);
        vm.startPrank(CREDIT_USER);
        credit.approve(address(polend), 1);
        vm.expectRevert(IPOLend.CreditDebtCapExceeded.selector);
        polend.leveragedGenesisWithCredit(VERSE_ID, 1, CREDIT_USER);
        vm.stopPrank();

        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Locked),
            "live lowered min allows flashGenesis launch"
        );
        assertEq(uAsset.balanceOf(TREASURY), 0.2 ether, "real leveraged interest swept to treasury");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow burned");
        assertEq(credit.balanceOf(CREDIT_USER), 1, "rejected +1 wei credit remains with payer");
        assertEq(credit.totalSupply(), 1, "escrowed credit burned and unspent rejected credit remains");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 4.5 ether, "debt minted for real + credit interest");
    }

    function test_NoFlashGenesis_BelowMinAtExactEndTimeRevertsThenRefundsAfterExpiry() external {
        uint256 noFlashVerse = 3;
        uint128 noFlashEnd = uint128(block.timestamp + 2 days);
        uint32[] memory omnichainIds = new uint32[](1);
        omnichainIds[0] = uint32(block.chainid);

        vm.prank(REGISTRAR);
        launcher.registerMemeverse(
            "NoFlashShort",
            "NFS",
            noFlashVerse,
            noFlashEnd,
            uint128(block.timestamp + 3 days),
            omnichainIds,
            address(uAsset),
            false
        );
        IMemeverseLauncher.Memeverse memory v3 = launcher.getMemeverseByVerseId(noFlashVerse);
        hook.setProtocolFeeCurrency(Currency.wrap(v3.memecoin), true);
        hook.setProtocolFeeCurrency(Currency.wrap(v3.pol), true);

        uAsset.mint(NORMAL_USER, 0.5 ether);
        vm.startPrank(NORMAL_USER);
        uAsset.approve(launcherProxy, 0.5 ether);
        launcher.genesis(noFlashVerse, 0.5 ether, NORMAL_USER);
        vm.stopPrank();

        assertFalse(launcher.getGenesisLaunchProgress(noFlashVerse).meetMinTotalFund, "below min before expiry");

        vm.warp(uint256(noFlashEnd));
        vm.expectRevert(abi.encodeWithSelector(IMemeverseLauncher.StillInGenesisStage.selector, uint256(noFlashEnd)));
        launcher.changeStage(noFlashVerse);

        vm.warp(uint256(noFlashEnd) + 1);
        assertEq(
            uint256(launcher.changeStage(noFlashVerse)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "below-min no-flash verse refunds after expiry"
        );
    }

    function test_PauseOnRefundBranch_NormalRealOnlyClaimMixedAndCreditBlockedUntilUnpause() external {
        _enterNormalGenesis(NORMAL_USER, 0.2 ether);
        _enterRealInterest(REAL_USER, 0.2 ether);
        _enterRealInterest(MIXED_USER, 0.1 ether);
        _claimAndEnterCredit(MIXED_USER, 0.1 ether);
        _claimAndEnterCredit(CREDIT_USER, 0.2 ether);

        // Real funds = 0.2 normal + 0.3 real interest = 0.5 ether < MIN_TOTAL_FUND -> Refund branch.
        assertEq(
            launcher.getGenesisLaunchProgress(VERSE_ID).totalRealFunds, 0.5 ether, "real funds below launch minimum"
        );

        credit.pause();
        vm.warp(uint256(endTime) + 1);
        assertEq(
            uint256(launcher.changeStage(VERSE_ID)),
            uint256(IMemeverseLauncher.Stage.Refund),
            "refund branch marks market without touching paused credit token"
        );
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Refund), "market Refund");

        // Normal genesis refund goes through the launcher and never touches GenesisCredit.
        vm.prank(NORMAL_USER);
        uint256 normalRefund = launcher.refund(VERSE_ID);
        assertEq(normalRefund, 0.2 ether, "normal genesis refunded while credit paused");
        assertEq(uAsset.balanceOf(NORMAL_USER), 0.2 ether, "normal uAsset returned while credit paused");

        vm.prank(NORMAL_USER);
        vm.expectRevert(IMemeverseLauncher.InvalidClaim.selector);
        launcher.refund(VERSE_ID);

        vm.prank(NORMAL_USER);
        vm.expectRevert(IPOLend.InvalidClaim.selector);
        polend.claimRefund(VERSE_ID, NORMAL_USER);

        // Real-only leveraged participant claims while GenesisCredit is paused.
        vm.prank(REAL_USER);
        uint256 realOnlyRefund = polend.claimRefund(VERSE_ID, REAL_REC);
        assertEq(realOnlyRefund, 0.2 ether, "real-only leveraged refund returned");
        assertEq(uAsset.balanceOf(REAL_REC), 0.2 ether, "real-only uAsset received");
        assertEq(credit.balanceOf(REAL_REC), 0, "real-only receives no credit");

        // Mixed participant while paused: the real leg pays normally and only the credit leg
        // defers (stays escrowed for a retry) instead of rolling the whole call back.
        vm.prank(MIXED_USER);
        uint256 mixedRealRefund = polend.claimRefund(VERSE_ID, MIXED_REC);
        assertEq(mixedRealRefund, 0.1 ether, "mixed real leg paid while credit paused");
        assertEq(uAsset.balanceOf(MIXED_REC), 0.1 ether, "mixed uAsset received while paused");
        assertEq(credit.balanceOf(MIXED_USER), 0, "mixed credit leg deferred while paused");
        assertEq(credit.balanceOf(MIXED_REC), 0, "no mixed credit sent to recipient argument while paused");
        assertEq(uAsset.balanceOf(address(polend)), 0, "mixed real escrow drained while paused");
        assertEq(credit.balanceOf(address(polend)), 0.3 ether, "credit escrow intact while paused");

        // Pure-credit participant while paused: the call defers the credit leg and returns zero.
        vm.prank(CREDIT_USER);
        uint256 creditOnlyPausedRefund = polend.claimRefund(VERSE_ID, CREDIT_REC);
        assertEq(creditOnlyPausedRefund, 0, "credit-only defers while paused, real return zero");
        assertEq(credit.balanceOf(CREDIT_USER), 0, "credit-only leg deferred while paused");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "credit-only rolled back while paused");
        assertEq(credit.balanceOf(address(polend)), 0.3 ether, "credit escrow still intact while paused");

        // Unpause: retries pay the deferred credit legs only; one-shot flags remain intact.
        credit.unpause();
        vm.prank(MIXED_USER);
        uint256 mixedRetryRefund = polend.claimRefund(VERSE_ID, MIXED_REC);
        assertEq(mixedRetryRefund, 0, "mixed retry refunds no further real amount");
        assertEq(uAsset.balanceOf(MIXED_REC), 0.1 ether, "mixed uAsset not paid twice");
        assertEq(credit.balanceOf(MIXED_USER), 0.1 ether, "mixed credit received by caller on retry");
        assertEq(credit.balanceOf(MIXED_REC), 0, "no mixed credit sent to recipient argument");

        vm.prank(CREDIT_USER);
        uint256 creditOnlyRealRefund = polend.claimRefund(VERSE_ID, CREDIT_REC);
        assertEq(creditOnlyRealRefund, 0, "credit-only real return zero");
        assertEq(credit.balanceOf(CREDIT_USER), 0.2 ether, "credit-only refund after unpause");
        assertEq(credit.balanceOf(CREDIT_REC), 0, "no credit-only credit sent to recipient argument");

        assertEq(uAsset.balanceOf(address(polend)), 0, "uAsset refund escrow drained");
        assertEq(credit.balanceOf(address(polend)), 0, "credit refund escrow drained");

        vm.prank(MIXED_USER);
        vm.expectRevert(IPOLend.InvalidClaim.selector);
        polend.claimRefund(VERSE_ID, MIXED_REC);
    }

    function test_MixedCreditLock_SettlesAndCreditParticipantClaimsProRataYTAndResidual() external {
        polend.setCreditDebtCapRatio(5000);
        _enterNormalGenesis(NORMAL_USER, 0.5 ether);
        _enterRealInterest(REAL_USER, 0.5 ether);
        _claimAndEnterCredit(CREDIT_USER, 0.2 ether);

        assertEq(uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Locked), "locks");
        assertEq(polend.getTotalLeveragedInterest(VERSE_ID), 0.7 ether, "aggregate interest");
        assertEq(polend.getTotalRealLeveragedInterest(VERSE_ID), 0.5 ether, "real interest");
        assertEq(polend.getTotalCreditInterest(VERSE_ID), 0.2 ether, "credit interest");
        assertEq(polend.getTotalLeveragedDebt(VERSE_ID), 7 ether, "aggregate debt minted");
        assertEq(credit.balanceOf(address(polend)), 0, "credit escrow burned");
        assertEq(credit.totalSupply(), 0, "credit supply burned");

        // Prime the dust reserve so v4 rounding cannot block settlement.
        uAsset.mint(address(this), 1e6);
        uAsset.approve(address(polend), 1e6);
        polend.fundSettlementDustReserve(address(uAsset), 1e6);

        IPOLend.LendMarket memory marketBefore = polend.getLendMarket(VERSE_ID);
        uint256 totalYT = marketBefore.totalLeveragedYT;
        assertGt(totalYT, 0, "leveraged YT recorded at lock");
        assertTrue(marketBefore.yt != address(0), "YT token recorded");

        IMemeverseLauncher.Memeverse memory verse = launcher.getMemeverseByVerseId(VERSE_ID);
        vm.warp(uint256(verse.unlockTime) + 1);
        assertEq(uint256(launcher.changeStage(VERSE_ID)), uint256(IMemeverseLauncher.Stage.Unlocked), "unlocks");
        assertEq(uint256(polend.getLendMarket(VERSE_ID).state), uint256(IPOLend.MarketState.Settled), "market settled");
        assertEq(polend.getTotalDebtByUAsset(address(uAsset)), 0, "global debt cleared");

        uint256 expectedRealYT = Math.mulDiv(totalYT, 0.5 ether, 0.7 ether);
        uint256 expectedCreditYT = Math.mulDiv(totalYT, 0.2 ether, 0.7 ether);
        vm.prank(REAL_USER);
        uint256 realYT = polend.claimLeveragedYT(VERSE_ID, REAL_REC);
        assertEq(realYT, expectedRealYT, "real pro-rata YT");
        assertEq(IERC20(marketBefore.yt).balanceOf(REAL_REC), expectedRealYT, "real YT received");
        vm.prank(CREDIT_USER);
        uint256 creditYT = polend.claimLeveragedYT(VERSE_ID, CREDIT_REC);
        assertEq(creditYT, expectedCreditYT, "credit pro-rata YT");
        assertEq(IERC20(marketBefore.yt).balanceOf(CREDIT_REC), expectedCreditYT, "credit YT received");

        (uint256 residualUAsset, uint256 residualMemecoin) = polend.residualStates(VERSE_ID);
        vm.prank(REAL_USER);
        (uint256 realResU, uint256 realResM) = polend.claimResidual(VERSE_ID, REAL_REC);
        assertEq(realResU, Math.mulDiv(residualUAsset, 0.5 ether, 0.7 ether), "real residual uAsset");
        assertEq(realResM, Math.mulDiv(residualMemecoin, 0.5 ether, 0.7 ether), "real residual memecoin");

        vm.prank(CREDIT_USER);
        (uint256 creditResU, uint256 creditResM) = polend.claimResidual(VERSE_ID, CREDIT_REC);
        assertEq(creditResU, Math.mulDiv(residualUAsset, 0.2 ether, 0.7 ether), "credit residual uAsset");
        assertEq(creditResM, Math.mulDiv(residualMemecoin, 0.2 ether, 0.7 ether), "credit residual memecoin");
        if (creditResU != 0) assertEq(uAsset.balanceOf(CREDIT_REC), creditResU, "credit residual uAsset received");
        if (creditResM != 0) {
            assertEq(IERC20(verse.memecoin).balanceOf(CREDIT_REC), creditResM, "credit residual memecoin received");
        }
    }
}
