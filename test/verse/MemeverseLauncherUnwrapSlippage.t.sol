// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {MemeverseLauncherUpgradeable} from "../../src/verse/MemeverseLauncherUpgradeable.sol";
import {MemeverseLiquidityImpl} from "../../src/verse/MemeverseLiquidityImpl.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {MemeverseLauncherTestHelper} from "../mocks/verse/MemeverseLauncherTestHelper.sol";
import {MockLiquidProof} from "../mocks/verse/LauncherLifecycleMocks.sol";

/// @notice Router stub that enforces the slippage and deadline arguments instead of discarding them.
/// @dev `MockSwapRouter` in the lifecycle suite ignores `amount0Min`/`amount1Min`/`deadline`, so it can only
///      prove that the launcher *calls* removeLiquidity, not that it forwards the caller's protection
///      parameters. This stub applies the real router's two failure modes and records the exact values it
///      received, so the tests below fail if the launcher ever drops or reorders the arguments.
contract SlippageEnforcingRouterStub {
    error ExpiredPastDeadline();
    error TooMuchSlippage();

    address internal immutable hookAddress;
    address public poolInitializer_;

    address public lpTokenAddress;
    uint256 public amount0Out;
    uint256 public amount1Out;

    uint256 public lastAmount0Min;
    uint256 public lastAmount1Min;
    uint256 public lastDeadline;
    uint128 public lastLiquidity;
    uint256 public removeLiquidityCallCount;

    constructor(address hook_) {
        hookAddress = hook_;
    }

    function setPoolInitializer(address initializer) external {
        poolInitializer_ = initializer;
    }

    function hook() external view returns (address) {
        return hookAddress;
    }

    function poolInitializer() external view returns (address) {
        return poolInitializer_;
    }

    function setLpToken(address token) external {
        lpTokenAddress = token;
    }

    function setPayout(uint256 amount0Out_, uint256 amount1Out_) external {
        amount0Out = amount0Out_;
        amount1Out = amount1Out_;
    }

    function lpToken(address, address) external view returns (address) {
        return lpTokenAddress;
    }

    /// @notice Mirrors `MemeverseSwapRouter._removeLiquidity`'s two guards, then pays out fixtures.
    /// @dev Guard order matches the real router: deadline first, then per-currency minimums.
    function removeLiquidity(
        Currency currency0,
        Currency currency1,
        uint128 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (BalanceDelta delta) {
        if (deadline < block.timestamp) revert ExpiredPastDeadline();

        lastLiquidity = liquidity;
        lastAmount0Min = amount0Min;
        lastAmount1Min = amount1Min;
        lastDeadline = deadline;
        removeLiquidityCallCount++;

        if (amount0Out < amount0Min || amount1Out < amount1Min) revert TooMuchSlippage();

        if (lpTokenAddress != address(0) && liquidity != 0) {
            MockERC20(lpTokenAddress).transferFrom(msg.sender, address(this), liquidity);
        }
        if (amount0Out != 0) MockERC20(Currency.unwrap(currency0)).mint(to, amount0Out);
        if (amount1Out != 0) MockERC20(Currency.unwrap(currency1)).mint(to, amount1Out);

        delta = toBalanceDelta(int128(uint128(amount0Out)), int128(uint128(amount1Out)));
    }
}

/// @notice Minimal hook stub that satisfies `validateSettlementWiring` for the launcher.
contract WiringHookStub {
    address internal immutable launcher_;
    address internal poolInitializer_;

    constructor(address launcherAddress) {
        launcher_ = launcherAddress;
    }

    function setPoolInitializer(address initializer) external {
        poolInitializer_ = initializer;
    }

    function launcher() external view returns (address) {
        return launcher_;
    }

    function poolInitializer() external view returns (address) {
        return poolInitializer_;
    }
}

/// @title MemeverseLauncherUnwrapSlippageTest
/// @notice Verifies the launcher forwards the caller's unwrap protection parameters to the router.
/// @dev The six-argument `redeemMemecoinLiquidity` overload exists solely to carry
///      `amount0Min`/`amount1Min`/`deadline` into `removeLiquidity`; an unwrap without them is sandwichable.
///      Every existing integration test passes `(0, 0, block.timestamp)`, which cannot distinguish correct
///      forwarding from silently dropping the arguments. These tests close that gap on the launcher side.
contract MemeverseLauncherUnwrapSlippageTest is Test, MemeverseLauncherTestHelper {
    uint256 internal constant VERSE_ID = 1;
    address internal constant ALICE = address(0xA11CE);

    IMemeverseLauncher internal launcher;
    address internal launcherProxy;
    WiringHookStub internal hookStub;
    SlippageEnforcingRouterStub internal routerStub;
    MockERC20 internal uAsset;
    MockERC20 internal memecoin;
    MockLiquidProof internal pol;
    MockERC20 internal lpToken;

    function setUp() external {
        uAsset = new MockERC20("UASSET", "UASSET", 18);
        memecoin = new MockERC20("MEME", "MEME", 18);
        pol = new MockLiquidProof();
        lpToken = new MockERC20("MEME-LP", "MEME-LP", 18);

        MemeverseLauncherUpgradeable implementation = new MemeverseLauncherUpgradeable();
        launcherProxy = address(
            new ERC1967Proxy(
                address(implementation),
                abi.encodeCall(
                    MemeverseLauncherUpgradeable.initialize,
                    (
                        address(this),
                        address(0x1),
                        address(0x2),
                        address(0x3),
                        address(0x4),
                        address(0x5),
                        address(0x6),
                        address(0x7),
                        25,
                        115_000,
                        135_000,
                        2_500,
                        7 days
                    )
                )
            )
        );
        launcher = IMemeverseLauncher(launcherProxy);

        hookStub = new WiringHookStub(launcherProxy);
        routerStub = new SlippageEnforcingRouterStub(address(hookStub));
        hookStub.setPoolInitializer(address(routerStub));

        launcher.setMemeverseUniswapHook(address(hookStub));
        launcher.setMemeverseSwapRouter(address(routerStub));
        launcher.setLiquidityImpl(address(new MemeverseLiquidityImpl()));

        routerStub.setLpToken(address(lpToken));

        // Seed an Unlocked verse whose pair is memecoin/uAsset, then fund launcher LP and ALICE POL.
        setMemeverseForTest(
            launcherProxy,
            VERSE_ID,
            address(uAsset),
            address(memecoin),
            address(pol),
            address(0xD00D),
            address(0xCAFE),
            address(0),
            0,
            0,
            IMemeverseLauncher.Stage.Unlocked,
            false
        );
        lpToken.mint(launcherProxy, 100 ether);
        pol.mint(ALICE, 100 ether);

        vm.prank(ALICE);
        pol.approve(launcherProxy, type(uint256).max);
    }

    /// @notice The caller's min-amount bounds reach the router unchanged.
    /// @dev Asserts exact passthrough of all three protection parameters plus the liquidity amount, so a
    ///      future refactor that drops or swaps any of them fails here rather than silently removing the
    ///      only sandwich protection on the unwrap path.
    function testRedeemMemecoinLiquidity_ForwardsProtectionParametersToRouter() external {
        routerStub.setPayout(3 ether, 5 ether);

        vm.prank(ALICE);
        launcher.redeemMemecoinLiquidity(VERSE_ID, 4 ether, true, 1 ether, 2 ether, block.timestamp + 100);

        assertEq(routerStub.removeLiquidityCallCount(), 1, "router removeLiquidity called once");
        assertEq(routerStub.lastLiquidity(), 4 ether, "liquidity forwarded");
        assertEq(routerStub.lastAmount0Min(), 1 ether, "amount0Min forwarded");
        assertEq(routerStub.lastAmount1Min(), 2 ether, "amount1Min forwarded");
        assertEq(routerStub.lastDeadline(), block.timestamp + 100, "deadline forwarded");
    }

    /// @notice An unsatisfiable min-amount causes the unwrap to revert, proving the bound is actually applied.
    /// @dev If the launcher discarded `amount0Min`/`amount1Min`, this call would succeed and hand the caller a
    ///      worse-than-accepted outcome. The revert originates in the router stub's minimum check, which is
    ///      only reachable because the launcher forwarded the caller's bounds.
    function testRedeemMemecoinLiquidity_RevertsWhenMinimumAmountNotMet() external {
        routerStub.setPayout(3 ether, 5 ether);

        vm.prank(ALICE);
        vm.expectRevert(SlippageEnforcingRouterStub.TooMuchSlippage.selector);
        launcher.redeemMemecoinLiquidity(VERSE_ID, 4 ether, true, 100 ether, 100 ether, block.timestamp + 100);
    }

    /// @notice An expired deadline causes the unwrap to revert instead of executing late.
    /// @dev The deadline is the only bound on how stale a signed/queued redemption may be; dropping it would
    ///      let a delayed transaction execute at an arbitrary later price.
    function testRedeemMemecoinLiquidity_RevertsWhenDeadlinePassed() external {
        routerStub.setPayout(3 ether, 5 ether);

        vm.prank(ALICE);
        vm.expectRevert(SlippageEnforcingRouterStub.ExpiredPastDeadline.selector);
        launcher.redeemMemecoinLiquidity(VERSE_ID, 4 ether, true, 0, 0, block.timestamp - 1);
    }

    /// @notice The LP-transfer branch is not price-sensitive, so zero bounds must still succeed.
    /// @dev Control group: `unwrap == false` bypasses removeLiquidity entirely. This proves the guards above
    ///      are exercised by the unwrap branch alone and the tests are not passing for an unrelated reason.
    function testRedeemMemecoinLiquidity_TransfersLpWithoutCallingRouter() external {
        vm.prank(ALICE);
        launcher.redeemMemecoinLiquidity(VERSE_ID, 4 ether, false, 0, 0, block.timestamp);

        assertEq(routerStub.removeLiquidityCallCount(), 0, "no removal on the LP-transfer branch");
        assertEq(lpToken.balanceOf(ALICE), 4 ether, "LP transferred to caller");
    }
}
