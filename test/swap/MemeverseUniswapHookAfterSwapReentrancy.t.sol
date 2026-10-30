// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";

import {RealisticSwapManagerHarness} from "../mocks/swap/RealisticSwapMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {BeforeSwapReenterer} from "../mocks/swap/BeforeSwapReenterer.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";

/// @title MemeverseUniswapHookAfterSwapReentrancyTest
/// @notice Covers the afterSwap fee-take reentrancy window, the one lifecycle window without dedicated tests.
/// @dev Rationale for the window: `SwapFacet.afterSwapLogic` releases the per-pool lifecycle lock only
///      *after* `_afterSwapLifecycleLogic` returns (SwapFacet.sol:187-192), and that body performs
///      `poolManager.take` inside `_collectLpFee` / `_collectProtocolFee`. A take executes the fee
///      currency's token code, so a callback token that is also the pool's fee currency can reenter
///      there. The other four windows (beforeSwap, settle, transferFrom, addLiquidity) each have a
///      dedicated suite; this one did not.
///
///      This is a lock-ordering regression test: the per-pool lock already covers the attack, and the value
///      is pinning that `beforeSwap` still observes the lock held during the afterSwap take. If a future
///      change moved the release above the take, the reentrant swap would get through.
///
///      Swaps are driven through `router.swap` so the production unlock/settle path runs end to end; driving
///      the manager by hand leaves the hook's own delta unaccounted and fails with `CurrencyNotSettled`.
contract MemeverseUniswapHookAfterSwapReentrancyTest is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    RealisticSwapManagerHarness internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseSwapRouter internal router;
    BeforeSwapReenterer internal callbackToken;
    MockERC20 internal otherToken;
    address internal treasury;
    PoolKey internal key;
    PoolId internal poolId;
    bool internal zeroForOne;

    function setUp() public {
        manager = new RealisticSwapManagerHarness();
        treasury = makeAddr("treasury");
        callbackToken = new BeforeSwapReenterer();
        otherToken = new MockERC20("Other", "OTH", 18);

        address hookProxy = deployHookAtFlagAddress(IPoolManager(address(manager)), address(this), treasury);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            new MemeverseUniswapHookLens(IPoolManager(address(manager))),
            IPermit2(address(new MockPermit2ForRouterTest()))
        );

        (address c0, address c1) = address(callbackToken) < address(otherToken)
            ? (address(callbackToken), address(otherToken))
            : (address(otherToken), address(callbackToken));
        zeroForOne = c0 == address(callbackToken);

        key = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 200,
            hooks: IHooks(address(hook))
        });
        poolId = key.toId();

        callbackToken.mint(address(this), 1_000_000 ether);
        otherToken.mint(address(this), 1_000_000 ether);
        callbackToken.mint(address(manager), 1_000_000 ether);
        otherToken.mint(address(manager), 1_000_000 ether);

        callbackToken.approve(address(hook), type(uint256).max);
        otherToken.approve(address(hook), type(uint256).max);
        callbackToken.approve(address(router), type(uint256).max);
        otherToken.approve(address(router), type(uint256).max);

        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, SQRT_PRICE_1_1, false);
        manager.initialize(key, SQRT_PRICE_1_1);

        hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: key.currency0,
                currency1: key.currency1,
                amount0Desired: 100 ether,
                amount1Desired: 100 ether,
                to: address(this)
            })
        );

        // Protocol fee on the callback token keeps an afterSwap take on that leg for the swap direction used.
        hook.setProtocolFeeCurrency(Currency.wrap(address(callbackToken)), true);

        vm.warp(block.timestamp + 900);
    }

    /// @notice A callback token reentering the same pool from the afterSwap fee take trips the lifecycle lock.
    /// @dev Exact-output is used because that is the branch where `_collectLpFee` runs inside afterSwap. The
    ///      reentrant swap runs as the token contract, so v4 takes the public `beforeSwap` path and sees the
    ///      lock still held by the outer swap.
    function test_RevertIf_SamePoolAfterSwapCallbackTokenReentry() external {
        callbackToken.arm(
            IPoolManager(address(manager)),
            key,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -int256(0.01 ether), sqrtPriceLimitX96: _priceLimit(zeroForOne)
            }),
            address(hook)
        );

        hook.beginAccountSession();
        vm.expectRevert(IMemeverseUniswapHook.SwapLifecycleReentrant.selector);
        router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: int256(10 ether), sqrtPriceLimitX96: _priceLimit(zeroForOne)
            }),
            address(this),
            block.timestamp,
            0,
            100 ether,
            ""
        );
        hook.endAccountSession();
    }

    /// @notice The same swap without an armed callback token succeeds, proving the lock trip is caused by the
    ///         reentry and not by the exact-output swap shape.
    function test_ExactOutputSwapSucceedsWithoutReentry() external {
        hook.beginAccountSession();
        router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: int256(10 ether), sqrtPriceLimitX96: _priceLimit(zeroForOne)
            }),
            address(this),
            block.timestamp,
            0,
            100 ether,
            ""
        );
        hook.endAccountSession();
    }

    function _priceLimit(bool zeroForOne_) internal pure returns (uint160) {
        return zeroForOne_ ? 4_310_618_292 : 1_456_195_216_270_955_103_206_513_029_158_776_779_468_408_838_535;
    }
}
