// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseUniswapHookLens} from "../../src/swap/interfaces/IMemeverseUniswapHookLens.sol";
import {IMemeverseSwapRouter} from "../../src/swap/interfaces/IMemeverseSwapRouter.sol";

import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPoolManagerForRouterTest} from "../mocks/swap/SwapRouterMocks.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";
import {FeeOnTransferUAsset, MockPsmReserve, ReentrantReserveToken} from "../mocks/swap/PsmReserveMocks.sol";

/// @dev Test boundary:
/// - These cases lock router-side reserve-redemption behavior under the local manager mock and the
///   standalone PSM mocks (deterministic deltas, scripted PSM failures, scripted reentrancy).
/// - They do not establish real market execution economics or the external PSM's production guarantees;
///   those live outside this harness.
contract MemeverseSwapRouterPsmReserveTest is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 internal constant SWAP_AMOUNT = 100 ether;

    MockPoolManagerForRouterTest internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseUniswapHookLens internal lens;
    MockPermit2ForRouterTest internal mockPermit2;
    MemeverseSwapRouter internal router;
    MockERC20 internal memecoin;
    MockERC20 internal uAsset;
    MockERC20 internal reserveToken;
    MockPsmReserve internal psm;
    address internal treasury;
    address internal alice;
    PoolKey internal key;
    PoolId internal poolId;

    /// @dev Outcome flags for the armed-PSM cross-function re-entry probe (see
    ///      `probeReenterSwapAndRemoveLiquidity`).
    bool public probeSwapSucceeded;
    bool public probeRemoveLiquiditySucceeded;

    /// @notice Deploys the mock manager, hook, router, memecoin/uAsset pool, and a funded PSM.
    /// @dev Mirrors the MemeverseSwapRouterTest setUp: real hook behind a flag-address proxy, seeded LP
    ///      shares, and the protocol fee registered on the memecoin leg so the uAsset output stays untaxed.
    function setUp() public {
        manager = new MockPoolManagerForRouterTest();
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        hook = _deployHookProxyForManager(IPoolManager(address(manager)), address(this), treasury);
        lens = new MemeverseUniswapHookLens(IPoolManager(address(manager)));
        mockPermit2 = new MockPermit2ForRouterTest();
        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            IMemeverseUniswapHookLens(address(lens)),
            IPermit2(address(mockPermit2))
        );

        memecoin = new MockERC20("Memecoin", "MEME", 18);
        uAsset = new MockERC20("UAsset", "UAS", 18);
        // Pool order is Uniswap currency order; the entry derives memecoin -> uAsset from the PSM binding.
        MockERC20 token0 = memecoin;
        MockERC20 token1 = uAsset;
        if (address(token1) < address(token0)) {
            (token0, token1) = (token1, token0);
        }
        memecoin.mint(address(this), 1_000_000 ether);
        uAsset.mint(address(this), 1_000_000 ether);
        memecoin.mint(address(manager), 1_000_000 ether);
        uAsset.mint(address(manager), 1_000_000 ether);
        memecoin.approve(address(router), type(uint256).max);
        uAsset.approve(address(router), type(uint256).max);

        key = _dynamicPoolKey(Currency.wrap(address(token0)), Currency.wrap(address(token1)));
        poolId = key.toId();
        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, SQRT_PRICE_1_1, false);
        manager.initialize(key, SQRT_PRICE_1_1);
        hook.setPoolInitializer(address(router));
        seedActiveLiquiditySharesForTest(address(hook), poolId, address(this), 1e18);
        hook.setProtocolFeeCurrency(Currency.wrap(address(memecoin)), true);

        reserveToken = new MockERC20("USD Coin", "USDC", 18);
        psm = new MockPsmReserve(IERC20(address(uAsset)), IERC20(address(reserveToken)));
        reserveToken.mint(address(psm), 1_000_000 ether);
    }

    // -----------------------------------------------------------------
    // 1. Happy path
    // -----------------------------------------------------------------

    /// @notice Verifies the exact-in reserve entry swaps memecoin to uAsset and redeems it 1:1 through the
    ///         PSM for the recipient, leaving the router with no uAsset and no standing allowance.
    function test_SwapExactInToReserve_RedeemsBalanceDeltaIntoReserveForRecipient() external {
        _matureLaunchWindow();
        uint256 aliceReserveBefore = reserveToken.balanceOf(alice);

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        uint256 uAssetOut = psm.lastRedeemAmountIn();
        assertGt(uAssetOut, 0, "swap leg produced uAsset");
        assertEq(reserveOut, psm.quoteRedeem(uAssetOut), "reserveOut matches PSM quote");
        assertEq(reserveToken.balanceOf(alice) - aliceReserveBefore, reserveOut, "recipient reserve delta");
        assertEq(uAsset.balanceOf(address(router)), 0, "router holds no uAsset after redeem");
        assertEq(uAsset.allowance(address(router), address(psm)), 0, "exact allowance fully consumed");
        assertEq(memecoin.balanceOf(address(router)), 0, "router holds no memecoin");
    }

    /// @notice Verifies an under-pulling PSM (pulls less than approved yet returns a passing payout) leaves
    ///         no standing router-to-PSM uAsset allowance after the call completes.
    function test_PartialPsmPull_LeavesNoStandingAllowanceAfterRedemption() external {
        _matureLaunchWindow();
        uint256 uAssetOut = _observeUAssetOut(key, psm);
        uint256 expectedReserveOut = psm.quoteRedeem(uAssetOut);
        uint256 shortfall = 0.1 ether;
        psm.setPullShortfall(shortfall);
        uint256 aliceReserveBefore = reserveToken.balanceOf(alice);

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), expectedReserveOut, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertEq(reserveOut, expectedReserveOut, "under-pulled redeem still returns the full quote");
        assertEq(reserveToken.balanceOf(alice) - aliceReserveBefore, reserveOut, "outer flow completed and paid");
        assertEq(psm.lastRedeemPulled(), uAssetOut - shortfall, "mock under-pulled as scripted");
        assertEq(uAsset.allowance(address(router), address(psm)), 0, "no standing allowance after the call");
        assertEq(uAsset.balanceOf(address(router)), shortfall, "under-pulled remainder stays in the router");
    }

    /// @notice Verifies the derived one-for-zero direction: when the uAsset contract sorts BEFORE the
    ///         memecoin (uAsset is currency0), the entry still routes memecoin in on currency1 and delivers
    ///         the uAsset output to the PSM.
    function test_SwapExactInToReserve_UAssetSortingFirstDerivesOneForZeroDirection() external {
        _matureLaunchWindow();
        // CREATE addresses are hash-derived, not nonce-monotonic, so mine token pairs until the uAsset
        // sorts below the memecoin (bounded loop; failure probability 2^-32 fails the assert loudly).
        MockERC20 lowUAsset;
        MockERC20 highMemecoin;
        for (uint256 i = 0; i < 32; i++) {
            MockERC20 candidateUAsset = new MockERC20("LowUAsset", "LUA", 18);
            MockERC20 candidateMemecoin = new MockERC20("HighMemecoin", "HMC", 18);
            if (address(candidateUAsset) < address(candidateMemecoin)) {
                lowUAsset = candidateUAsset;
                highMemecoin = candidateMemecoin;
                break;
            }
        }
        assertTrue(
            address(lowUAsset) != address(0) && address(lowUAsset) < address(highMemecoin),
            "uAsset must sort before the memecoin"
        );
        (PoolKey memory reversedKey, MockPsmReserve reversedPsm) = _bootstrapReservePool(highMemecoin, lowUAsset);
        assertEq(Currency.unwrap(reversedKey.currency0), address(lowUAsset), "uAsset is currency0");

        uint256 psmUAssetBefore = lowUAsset.balanceOf(address(reversedPsm));
        uint256 aliceReserveBefore = reserveToken.balanceOf(alice);
        uint256 memecoinBefore = highMemecoin.balanceOf(address(this));

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            reversedKey, SWAP_AMOUNT, 0, address(reversedPsm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        uint256 uAssetOut = reversedPsm.lastRedeemAmountIn();
        assertGt(uAssetOut, 0, "swap leg produced uAsset");
        assertEq(lowUAsset.balanceOf(address(reversedPsm)) - psmUAssetBefore, uAssetOut, "PSM received the exact delta");
        assertEq(reserveOut, reversedPsm.quoteRedeem(uAssetOut), "recipient reserve matches quote");
        assertEq(reserveToken.balanceOf(alice) - aliceReserveBefore, reserveOut, "recipient reserve delta");
        assertEq(lowUAsset.balanceOf(address(router)), 0, "router holds no uAsset after redeem");
        assertLt(highMemecoin.balanceOf(address(this)), memecoinBefore, "memecoin spent on the currency1 leg");
    }

    // -----------------------------------------------------------------
    // 2. Swap-leg floor (minUAssetOut)
    // -----------------------------------------------------------------

    /// @notice Verifies a `minUAssetOut` above the swap leg's output reverts with the shared swap-leg
    ///         floor before any redemption runs.
    function test_RevertWhen_MinUAssetOutExceedsSwapLegOutput() external {
        _matureLaunchWindow();
        uint256 uAssetOut = _observeUAssetOut(key, psm);

        hook.beginAccountSession();
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseSwapRouter.OutputAmountBelowMinimum.selector, uAssetOut, uAssetOut + 1)
        );
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, uAssetOut + 1, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();
    }

    /// @notice Verifies the second, balance-delta uAsset floor: with a fee-on-transfer uAsset the received
    ///         balance is below the swap delta, the swap-leg floor passes, and the balance floor reverts
    ///         with the actually received amount.
    function test_RevertWhen_MinUAssetOutExceedsReceivedBalanceDelta() external {
        _matureLaunchWindow();
        FeeOnTransferUAsset fotUAsset = new FeeOnTransferUAsset();
        (PoolKey memory fotKey, MockPsmReserve fotPsm) = _bootstrapReservePool(memecoin, fotUAsset);
        uint256 received = _observeUAssetOut(fotKey, fotPsm);
        assertTrue(received > 0, "fee-on-transfer leg still delivers output");

        hook.beginAccountSession();
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseSwapRouter.OutputAmountBelowMinimum.selector, received, received + 1)
        );
        router.swapExactInToReserve(
            fotKey, SWAP_AMOUNT, received + 1, address(fotPsm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();
    }

    // -----------------------------------------------------------------
    // 3. Redemption floor (minReserveOut)
    // -----------------------------------------------------------------

    /// @notice Verifies a `minReserveOut` above the PSM payout reverts after the redeem returned.
    function test_RevertWhen_MinReserveOutExceedsPsmRedemption() external {
        _matureLaunchWindow();
        uint256 uAssetOut = _observeUAssetOut(key, psm);
        uint256 expectedReserveOut = psm.quoteRedeem(uAssetOut);

        hook.beginAccountSession();
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseSwapRouter.ReserveOutBelowMinimum.selector, expectedReserveOut, expectedReserveOut + 1
            )
        );
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), expectedReserveOut + 1, alice, block.timestamp, ""
        );
        hook.endAccountSession();
    }

    // -----------------------------------------------------------------
    // 4. PSM binding mismatches
    // -----------------------------------------------------------------

    /// @notice Verifies the entry reverts when the PSM's uAsset matches neither pool side.
    function test_RevertWhen_PsmUAssetMatchesNeitherPoolSide() external {
        MockERC20 unrelated = new MockERC20("Unrelated", "UNR", 18);
        MockPsmReserve wrongPsm = new MockPsmReserve(IERC20(address(unrelated)), IERC20(address(reserveToken)));
        // The unrelated uAsset is not currency1, so the derived output side falls back to currency0.
        address expectedOutputSide = Currency.unwrap(key.currency0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseSwapRouter.PsmUAssetMismatch.selector, expectedOutputSide, address(unrelated)
            )
        );
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(wrongPsm), address(reserveToken), 0, alice, block.timestamp, ""
        );
    }

    /// @notice Verifies the entry reverts when the caller's reserve token differs from the PSM's.
    function test_RevertWhen_PsmReserveTokenDiffersFromParameter() external {
        MockERC20 otherReserve = new MockERC20("OtherReserve", "ORR", 18);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseSwapRouter.PsmReserveMismatch.selector, address(otherReserve), address(reserveToken)
            )
        );
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(otherReserve), 0, alice, block.timestamp, ""
        );
    }

    // -----------------------------------------------------------------
    // 5-8. PSM failure modes
    // -----------------------------------------------------------------

    /// @notice Verifies an exhausted stock cap reverts the whole transaction and leaves the caller's
    ///         memecoin balance untouched (the input pull rolls back with the swap).
    function test_RevertWhen_PsmStockCapExhausted() external {
        _matureLaunchWindow();
        uint256 uAssetOut = _observeUAssetOut(key, psm);
        psm.setStockCap(1);
        uint256 memecoinBefore = memecoin.balanceOf(address(this));

        hook.beginAccountSession();
        vm.expectRevert(abi.encodeWithSelector(MockPsmReserve.StockCapExceeded.selector, uAssetOut, 1));
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertEq(memecoin.balanceOf(address(this)), memecoinBefore, "user memecoin unchanged after atomic revert");
    }

    /// @notice Verifies an underfunded PSM reverts when the payout exceeds its reserve balance.
    function test_RevertWhen_PsmReserveBalanceInsufficient() external {
        _matureLaunchWindow();
        uint256 uAssetOut = _observeUAssetOut(key, psm);
        MockPsmReserve poorPsm = new MockPsmReserve(IERC20(address(uAsset)), IERC20(address(reserveToken)));

        hook.beginAccountSession();
        vm.expectRevert(abi.encodeWithSelector(MockPsmReserve.InsufficientReserve.selector, uAssetOut, 0));
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(poorPsm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();
    }

    /// @notice Verifies a dust-sized uAsset output whose rate-rounded redeem quote floors to zero makes the
    ///         PSM's zero-output guard propagate through the router.
    function test_RevertWhen_RedeemQuoteFloorsToZeroOnDustUAssetOut() external {
        _matureLaunchWindow();
        // Small input keeps the swap output in the dust range; the 1:10000 rate rounds the quote to zero.
        psm.setRedeemRate(1, 10_000);

        hook.beginAccountSession();
        vm.expectRevert(MockPsmReserve.ZeroInput.selector);
        router.swapExactInToReserve(key, 100, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, "");
        hook.endAccountSession();
    }

    /// @notice Verifies a paused PSM makes the whole entry revert.
    function test_RevertWhen_PsmIsPaused() external {
        _matureLaunchWindow();
        psm.setPaused(true);

        hook.beginAccountSession();
        vm.expectRevert(MockPsmReserve.PsmPaused.selector);
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();
    }

    // -----------------------------------------------------------------
    // 9. Reentrancy lock
    // -----------------------------------------------------------------

    /// @notice Verifies a PSM that re-enters `swapExactInToReserve` mid-redeem hits the transient lock
    ///         (`ReentrancyGuardReentrantCall`) while the outer redemption still completes correctly.
    function test_PsmReentryDuringRedeem_BlockedAndOuterFlowCompletes() external {
        _matureLaunchWindow();
        psm.setReenterOnRedeem(
            address(router),
            abi.encodeCall(
                IMemeverseSwapRouter.swapExactInToReserve,
                (key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, "")
            )
        );
        uint256 aliceReserveBefore = reserveToken.balanceOf(alice);

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertFalse(psm.lastReenterCallSuccess(), "mid-flight re-entry must revert");
        assertEq(
            bytes4(psm.lastReenterCallReturnData()),
            ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector,
            "guard selector"
        );
        assertGt(reserveOut, 0, "outer redemption still paid out");
        assertEq(reserveToken.balanceOf(alice) - aliceReserveBefore, reserveOut, "outer payout unaffected");
    }

    /// @notice Verifies cross-function re-entry from an armed PSM: mid-redeem calls into `router.swap` and
    ///         `router.removeLiquidity` are legitimate standalone operations, yet neither can divert the
    ///         in-flight uAsset — the outer redemption still settles exactly.
    /// @dev Caller-funded pulls (every probe pull comes from this contract, not the router) and the exact
    ///      allowance bound are the properties under lock here.
    function test_ArmedPsmCrossFunctionReentry_CannotDivertMidFlightRedemption() external {
        _matureLaunchWindow();
        (address lpToken,,) = hook.poolInfo(poolId);
        IERC20(lpToken).approve(address(router), type(uint256).max);
        psm.setReenterOnRedeem(
            address(this), abi.encodeCall(this.probeReenterSwapAndRemoveLiquidity, (key, uint128(1e15)))
        );
        uint256 psmUAssetBefore = uAsset.balanceOf(address(psm));
        uint256 aliceReserveBefore = reserveToken.balanceOf(alice);

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertTrue(probeSwapSucceeded, "probe swap executed");
        assertTrue(probeRemoveLiquiditySucceeded, "probe removeLiquidity executed");
        uint256 uAssetOut = psm.lastRedeemAmountIn();
        assertEq(uAsset.balanceOf(address(psm)) - psmUAssetBefore, uAssetOut, "PSM received exactly the outer delta");
        assertEq(reserveOut, psm.quoteRedeem(uAssetOut), "outer settlement matches quote");
        assertEq(reserveToken.balanceOf(alice) - aliceReserveBefore, reserveOut, "recipient paid in full");
        assertEq(uAsset.allowance(address(router), address(psm)), 0, "no residual allowance after settlement");
    }

    /// @notice Verifies an ERC777-style reserve token that re-enters during the payout makes the whole
    ///         transaction revert atomically with the guard selector, moving no funds.
    function test_RevertWhen_ReserveTokenReentersDuringPayout() external {
        _matureLaunchWindow();
        ReentrantReserveToken evilReserve = new ReentrantReserveToken();
        MockPsmReserve evilPsm = new MockPsmReserve(IERC20(address(uAsset)), IERC20(address(evilReserve)));
        evilReserve.mint(address(evilPsm), 1_000_000 ether);
        evilReserve.setReenter(
            address(router),
            abi.encodeCall(
                IMemeverseSwapRouter.swapExactInToReserve,
                (key, SWAP_AMOUNT, 0, address(evilPsm), address(evilReserve), 0, alice, block.timestamp, "")
            )
        );

        hook.beginAccountSession();
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(evilPsm), address(evilReserve), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertEq(evilReserve.balanceOf(alice), 0, "no reserve moved");
        assertEq(uAsset.balanceOf(address(router)), 0, "router holds no uAsset");
        assertEq(memecoin.balanceOf(address(router)), 0, "router holds no memecoin");
    }

    // -----------------------------------------------------------------
    // 10. Balance isolation from pre-existing dust
    // -----------------------------------------------------------------

    /// @notice Verifies pre-existing router-held uAsset dust is excluded from the redemption: the PSM
    ///         receives exactly this-transaction's balance delta and the dust stays in the router.
    function test_PreExistingRouterUAssetDust_ExcludedFromRedemption() external {
        _matureLaunchWindow();
        uint256 dust = 0.5 ether;
        uAsset.mint(address(router), dust);
        uint256 psmUAssetBefore = uAsset.balanceOf(address(psm));

        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        uint256 uAssetOut = psm.lastRedeemAmountIn();
        assertEq(uAsset.balanceOf(address(psm)) - psmUAssetBefore, uAssetOut, "PSM received exactly the balance delta");
        assertEq(reserveOut, psm.quoteRedeem(uAssetOut), "reserve matches quote on the delta only");
        assertEq(uAsset.balanceOf(address(router)), dust, "dust stays in the router");
    }

    // -----------------------------------------------------------------
    // 11. Account-session link
    // -----------------------------------------------------------------

    /// @notice Verifies the entry runs inside a begin/end account session and leaves no pending hook
    ///         context behind, so `endAccountSession` succeeds.
    function test_SessionLifecycle_CompletesAroundReserveRedemption() external {
        _matureLaunchWindow();
        hook.beginAccountSession();
        uint256 reserveOut = router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();

        assertGt(reserveOut, 0, "redemption executed");
        assertEq(hook.activeAccountSessionPrincipal(), address(0), "session closed cleanly");
    }

    /// @notice Verifies the entry is rejected by the hook when no account session is active, exactly like
    ///         the ordinary swap entries.
    function test_RevertIf_ReserveRedemptionRunsOutsideAccountSession() external {
        _matureLaunchWindow();
        vm.expectRevert(IMemeverseUniswapHook.AccountSessionNotActive.selector);
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, ""
        );
    }

    // -----------------------------------------------------------------
    // Entry argument guards
    // -----------------------------------------------------------------

    /// @notice Verifies the upfront argument guards fire before any fund movement.
    function test_RevertWhen_EntryArgumentsAreInvalid() external {
        vm.expectRevert(abi.encodeWithSelector(IMemeverseSwapRouter.InvalidPsm.selector, address(0)));
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(0), address(reserveToken), 0, alice, block.timestamp, ""
        );

        vm.expectRevert(abi.encodeWithSelector(IMemeverseSwapRouter.InvalidRecipient.selector, address(0)));
        router.swapExactInToReserve(
            key, SWAP_AMOUNT, 0, address(psm), address(reserveToken), 0, address(0), block.timestamp, ""
        );

        vm.expectRevert(IMemeverseSwapRouter.SwapAmountCannotBeZero.selector);
        router.swapExactInToReserve(key, 0, 0, address(psm), address(reserveToken), 0, alice, block.timestamp, "");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Cross-function re-entry probe fired by the armed PSM mid-redeem.
    /// @dev Both probe calls are legitimate standalone operations funded by this contract (caller-funded
    ///      pulls), so neither touches router-held funds; the flags record that both actually executed.
    /// @param probeKey Pool key the probe swaps and removes liquidity against.
    /// @param probeLiquidity LP liquidity the probe removes.
    function probeReenterSwapAndRemoveLiquidity(PoolKey calldata probeKey, uint128 probeLiquidity) external {
        require(msg.sender == address(psm), "probe caller must be the PSM");
        (bool swapOk,) = address(router)
            .call(
                abi.encodeCall(
                    IMemeverseSwapRouter.swap,
                    (
                        probeKey,
                        SwapParams({
                            zeroForOne: true,
                            amountSpecified: -int256(1 ether),
                            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                        }),
                        address(this),
                        block.timestamp,
                        0,
                        1 ether,
                        ""
                    )
                )
            );
        probeSwapSucceeded = swapOk;
        (bool removeOk,) = address(router)
            .call(
                abi.encodeCall(
                    IMemeverseSwapRouter.removeLiquidity,
                    (probeKey.currency0, probeKey.currency1, probeLiquidity, 0, 0, address(this), block.timestamp)
                )
            );
        probeRemoveLiquiditySucceeded = removeOk;
    }

    /// @notice Runs one completing redemption on a state snapshot and reverts it, returning the uAsset
    ///         balance delta the swap leg delivered.
    /// @dev The replayed state is identical, so the observed value is exact for follow-up floor assertions
    ///      in the same test (same pattern as the reversed removeLiquidity quote in the router suite).
    function _observeUAssetOut(PoolKey memory poolKey, MockPsmReserve targetPsm) internal returns (uint256 uAssetOut) {
        uint256 snapshot = vm.snapshotState();
        hook.beginAccountSession();
        router.swapExactInToReserve(
            poolKey, SWAP_AMOUNT, 0, address(targetPsm), address(reserveToken), 0, alice, block.timestamp, ""
        );
        hook.endAccountSession();
        uAssetOut = targetPsm.lastRedeemAmountIn();
        vm.revertToState(snapshot);
    }

    /// @notice Bootstraps a memecoin/uAsset pool from caller-supplied tokens (either address order), plus a
    ///         funded PSM bound to that uAsset and the shared reserve token.
    /// @dev Used by the fee-on-transfer and uAsset-sorts-first pools; the entry derives the direction from
    ///      the PSM binding, so both address orders must bootstrap identically.
    function _bootstrapReservePool(MockERC20 poolMemecoin, MockERC20 poolUAsset)
        internal
        returns (PoolKey memory poolKey, MockPsmReserve poolPsm)
    {
        MockERC20 token0 = poolMemecoin;
        MockERC20 token1 = poolUAsset;
        if (address(token1) < address(token0)) {
            (token0, token1) = (token1, token0);
        }
        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);
        token0.mint(address(manager), 1_000_000 ether);
        token1.mint(address(manager), 1_000_000 ether);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);

        poolKey = _dynamicPoolKey(Currency.wrap(address(token0)), Currency.wrap(address(token1)));
        _initializePoolDirect(poolKey, SQRT_PRICE_1_1);
        seedActiveLiquiditySharesForTest(address(hook), poolKey.toId(), address(this), 1e18);

        poolPsm = new MockPsmReserve(IERC20(address(poolUAsset)), IERC20(address(reserveToken)));
        reserveToken.mint(address(poolPsm), 1_000_000 ether);
    }

    /// @notice Progresses the block timestamp past the launch window.
    function _matureLaunchWindow() internal {
        vm.warp(block.timestamp + 900);
    }

    /// @notice Initializes a pool directly under the test contract's initializer role.
    function _initializePoolDirect(PoolKey memory targetKey, uint160 sqrtPriceX96) internal {
        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(targetKey, sqrtPriceX96, false);
        manager.initialize(targetKey, sqrtPriceX96);
        hook.setPoolInitializer(address(router));
    }

    /// @notice Builds a normalized dynamic-fee pool key wired to the test hook.
    function _dynamicPoolKey(Currency currency0, Currency currency1) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: currency0, currency1: currency1, fee: 0x800000, tickSpacing: 200, hooks: IHooks(address(hook))
        });
    }

    /// @notice Deploys the real hook behind a CREATE2-mined flag-address proxy.
    function _deployHookProxyForManager(IPoolManager manager_, address owner_, address treasury_)
        internal
        returns (MemeverseUniswapHookUpgradeable deployed)
    {
        address hookProxy = deployHookAtFlagAddress(manager_, owner_, treasury_);
        deployed = MemeverseUniswapHookUpgradeable(hookProxy);
    }

    /// @notice Accepts native refunds delivered during router tests.
    receive() external payable {}
}
