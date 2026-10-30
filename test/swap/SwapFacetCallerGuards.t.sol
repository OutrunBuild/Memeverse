// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";

import {RealisticSwapManagerHarness} from "../mocks/swap/RealisticSwapMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";

/// @notice Drives `PoolManager.modifyLiquidity` from inside an unlock callback so the test can choose
///         the exact `sender` identity the hook observes in `beforeAddLiquidity`.
/// @dev Production `addLiquidityCore`/`removeLiquidityCore` reach the PoolManager as the hook itself, so
///      v4 skips the modify-liquidity callbacks (`Hooks.noSelfCall`). Submitting the modification as an
///      arbitrary identity is the only way a third party can reach
///      `SwapFacet.beforeAddLiquidityLogic` on a production hook.
contract NonHookModifyLiquidityDriver is IUnlockCallback {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    RealisticSwapManagerHarness internal immutable manager;

    address internal pendingSender;
    PoolKey internal pendingKey;
    ModifyLiquidityParams internal pendingParams;

    constructor(RealisticSwapManagerHarness manager_) {
        manager = manager_;
    }

    function modifyLiquidity(address sender, PoolKey memory key_, ModifyLiquidityParams memory params_) external {
        pendingSender = sender;
        pendingKey = key_;
        pendingParams = params_;
        manager.unlock(bytes(""));
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        require(msg.sender == address(manager), "only manager");

        VM.prank(pendingSender);
        manager.modifyLiquidity(pendingKey, pendingParams, bytes(""));
        return bytes("");
    }
}

/// @title SwapFacetCallerGuardsTest
/// @notice Pins the caller-identity guards standing between an arbitrary PoolManager caller and the
///         hook's LP accounting surface.
/// @dev Covered production guards:
///      1. `SwapFacet.beforeAddLiquidityLogic` requires `sender == address(this)` (the hook). It is the
///         only barrier preventing a third party from adding v4 liquidity without minting UniswapLP
///         shares or updating the per-share fee accounting.
///      2. The hook's v4 callbacks require `msg.sender == poolManager`. `SwapFacet`/`SettlementFacet`
///         bodies rely on the hook layer for that check (delegatecall preserves `msg.sender`), so
///         dropping a modifier would expose facet logic to any caller.
contract SwapFacetCallerGuardsTest is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    int24 internal constant TICK_SPACING = 200;
    int24 internal constant MIN_USABLE_TICK = -887_200;
    int24 internal constant MAX_USABLE_TICK = 887_200;

    RealisticSwapManagerHarness internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseSwapRouter internal router;
    NonHookModifyLiquidityDriver internal driver;
    MockERC20 internal token0;
    MockERC20 internal token1;
    PoolKey internal key;
    PoolId internal poolId;

    function setUp() public {
        manager = new RealisticSwapManagerHarness();

        MockERC20 tokenA = new MockERC20("Token0", "TK0", 18);
        MockERC20 tokenB = new MockERC20("Token1", "TK1", 18);
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);

        address hookProxy = deployHookAtFlagAddress(IPoolManager(address(manager)), address(this), address(this));
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            new MemeverseUniswapHookLens(IPoolManager(address(manager))),
            IPermit2(address(new MockPermit2ForRouterTest()))
        );
        driver = new NonHookModifyLiquidityDriver(manager);

        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(hook))
        });
        poolId = key.toId();

        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, SQRT_PRICE_1_1, false);
        manager.initialize(key, SQRT_PRICE_1_1);
        hook.setPoolInitializer(address(router));
    }

    /// @notice A third party reaching the PoolManager directly must be rejected by the hook's self-call
    ///         gate instead of adding liquidity behind the LP token's back.
    /// @dev Production counterpart of the mock-only coverage in `ModifyLiquiditySelfCallSkip.t.sol`: the
    ///      same non-hook caller shape, but against the real hook flow so the revert origin is the
    ///      production facet. Mock boundary: `RealisticSwapManagerHarness` calls the hook directly, so the
    ///      error surfaces unwrapped; real v4 would wrap it in `WrappedError`. The selector is identical and
    ///      the guard is genuinely reached either way.
    function testBeforeAddLiquidity_RevertsWhenSenderIsNotHook() external {
        address attacker = address(0xBEEF);

        vm.expectRevert(IMemeverseUniswapHook.SenderMustBeHook.selector);
        driver.modifyLiquidity(
            attacker,
            key,
            ModifyLiquidityParams({
                tickLower: MIN_USABLE_TICK, tickUpper: MAX_USABLE_TICK, liquidityDelta: 1 ether, salt: bytes32(0)
            })
        );
    }

    /// @notice The allow branch of the self-call gate: a PoolManager-initiated callback whose `sender`
    ///         argument is the hook itself returns the canonical selector instead of reverting.
    /// @dev Simulated with a PoolManager prank because real v4 never delivers this shape through
    ///      `modifyLiquidity` (it skips the callback when `msg.sender == key.hooks`). This is the only way to
    ///      pin `sender == address(this)` on the passing side; without it a regression making the guard
    ///      revert unconditionally would still satisfy every other test in this file.
    function testBeforeAddLiquidity_AllowsSenderEqualToHook() external {
        vm.prank(address(manager));
        bytes4 selector = hook.beforeAddLiquidity(
            address(hook),
            key,
            ModifyLiquidityParams({
                tickLower: MIN_USABLE_TICK, tickUpper: MAX_USABLE_TICK, liquidityDelta: 1 ether, salt: bytes32(0)
            }),
            bytes("")
        );

        assertEq(selector, IHooks.beforeAddLiquidity.selector, "allow branch returns canonical selector");
    }

    /// @notice Every gated v4 callback must reject a caller that is not the bound PoolManager.
    /// @dev `beforeInitialize`, `beforeSwap`, `afterSwap`, `beforeAddLiquidity` and `unlockCallback` all
    ///      carry `onlyPoolManager`.
    function testV4Callbacks_RevertWhenCallerIsNotPoolManager() external {
        address attacker = address(0xBAD);

        vm.startPrank(attacker);

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeInitialize(attacker, key, SQRT_PRICE_1_1);

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeSwap(
            attacker, key, SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 0}), bytes("")
        );

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.afterSwap(
            attacker,
            key,
            SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 0}),
            BalanceDelta.wrap(0),
            bytes("")
        );

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeAddLiquidity(
            attacker,
            key,
            ModifyLiquidityParams({
                tickLower: MIN_USABLE_TICK, tickUpper: MAX_USABLE_TICK, liquidityDelta: 1 ether, salt: bytes32(0)
            }),
            bytes("")
        );

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.unlockCallback(bytes(""));

        vm.stopPrank();
    }

    /// @notice A non-negative (zero or exact-output) settlement request must be rejected before any fee or
    ///         transfer math runs.
    /// @dev `executeSettlementLogic` guards `amountSpecified >= 0`, keeping this entry exact-input-only.
    ///      Only the positive case is exercised: a zero request would also be caught later by the
    ///      `netInputAmount == 0` backstop at SettlementFacet.sol:125, so a zero-amount test could survive
    ///      the deletion of this guard and prove nothing. The positive case has no such backstop — without
    ///      the guard, `uint256(-int256(amountSpecified))` wraps it into an astronomically large input — so
    ///      this is the shape with real discriminating power.
    function testExecutePreorderSettlement_RevertsOnExactOutputAmountSpecified() external {
        vm.expectRevert(IMemeverseUniswapHook.ZeroValue.selector);
        hook.executePreorderSettlement(
            IMemeverseUniswapHook.PreorderSettlementParams({
                key: key,
                params: SwapParams({zeroForOne: true, amountSpecified: 1 ether, sqrtPriceLimitX96: 0}),
                recipient: address(this)
            })
        );
    }
}
