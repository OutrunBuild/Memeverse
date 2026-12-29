// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";

import {RealisticSwapManagerHarness} from "../mocks/swap/RealisticSwapMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";

/// @title MemeverseSwapRouterRecipientAndPermit2Test
/// @notice Covers the router surface that the existing suites sample only on their happy path:
///         third-party output recipients.
/// @dev Every swap test in `MemeverseSwapRouter*.t.sol` uses `recipient == msg.sender`, so the split
///      between "output goes to recipient" and "unused budget refunds to payer" is never exercised.
contract MemeverseSwapRouterRecipientAndPermit2Test is Test, HookStorageHelper {
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 internal constant ALICE_PK = 0xA11CE;

    RealisticSwapManagerHarness internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseSwapRouter internal router;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal treasury;
    address internal alice;
    address internal recipient;
    PoolKey internal key;

    function setUp() public {
        manager = new RealisticSwapManagerHarness();
        treasury = makeAddr("treasury");
        alice = vm.addr(ALICE_PK);
        recipient = makeAddr("thirdPartyRecipient");

        MockERC20 tokenA = new MockERC20("Token0", "TK0", 18);
        MockERC20 tokenB = new MockERC20("Token1", "TK1", 18);
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(alice, 1_000_000 ether);
        token1.mint(alice, 1_000_000 ether);
        // The setup itself seeds liquidity as this test contract, so it needs a budget too.
        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);

        address hookProxy = deployHookAtFlagAddress(IPoolManager(address(manager)), address(this), treasury);
        hook = MemeverseUniswapHookUpgradeable(hookProxy);
        MemeverseUniswapHookLens lens = new MemeverseUniswapHookLens(IPoolManager(address(manager)));

        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            lens,
            IPermit2(address(new MockPermit2ForRouterTest()))
        );

        vm.startPrank(alice);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();

        // The setup adds liquidity as this test contract; the hook pulls the settle leg, so it needs the
        // hook allowance in addition to the router allowance the swap paths use.
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 0x800000,
            tickSpacing: 200,
            hooks: IHooks(address(hook))
        });

        hook.setPoolInitializer(address(this));
        hook.authorizePoolInitialization(key, SQRT_PRICE_1_1, false);
        manager.initialize(key, SQRT_PRICE_1_1);
        // Real liquidity is required: the swap path rejects a pool with no active v4 liquidity, and the
        // cached-supply seed alone only satisfies the per-share fee accounting.
        _addLiquidity();
        vm.warp(block.timestamp + 900);
    }

    // ------------------------------------------------------------------
    // Third-party recipient
    // ------------------------------------------------------------------

    /// @notice Swap output goes to `recipient`, while the input is paid by the caller.
    /// @dev Pins the payer/recipient split: the router pulls from `msg.sender` but takes output to
    ///      `recipient`. No existing test distinguishes the two addresses, so a regression that routes
    ///      output to the caller would pass everywhere else.
    function testSwap_ThirdPartyRecipientReceivesOutputAndCallerPays() external {
        uint256 caller0Before = token0.balanceOf(alice);
        uint256 caller1Before = token1.balanceOf(alice);
        uint256 recipient1Before = token1.balanceOf(recipient);

        hook.beginAccountSession();
        vm.prank(alice);
        BalanceDelta delta = router.swap(
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            recipient,
            block.timestamp,
            0,
            100 ether,
            ""
        );
        hook.endAccountSession();
        uint256 output = uint256(uint128(delta.amount1()));
        assertGt(output, 0, "swap produced output");
        assertEq(token1.balanceOf(recipient) - recipient1Before, output, "recipient received the output");
        assertEq(token1.balanceOf(alice), caller1Before, "caller received no output");
        assertGt(caller0Before - token0.balanceOf(alice), 0, "caller paid the input");
    }

    /// @notice The unused input budget refunds to the payer, not to the third-party recipient.
    /// @dev An exact-output swap pulls `amountInMaximum` up front (`_swapInputContext` uses the max for
    ///      positive `amountSpecified`) and refunds the difference. Routing that refund to `recipient`
    ///      would silently donate the caller's budget to a third party.
    function testSwap_UnusedBudgetRefundsToPayerNotRecipient() external {
        uint256 caller0Before = token0.balanceOf(alice);
        uint256 recipient0Before = token0.balanceOf(recipient);
        uint256 budget = 500 ether;

        hook.beginAccountSession();
        vm.prank(alice);
        BalanceDelta delta = router.swap(
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: 10 ether, sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            recipient,
            block.timestamp,
            0,
            budget,
            ""
        );
        hook.endAccountSession();

        // Exact-output pulls the full 500 ether budget, then refunds everything beyond the actual input.
        uint256 actualInput = uint256(uint128(-delta.amount0()));
        uint256 callerSpent = caller0Before - token0.balanceOf(alice);
        assertEq(callerSpent, actualInput, "payer spent exactly the actual input");
        assertLt(callerSpent, budget, "refund actually happened");
        assertEq(token0.balanceOf(recipient), recipient0Before, "recipient got no refund");
        assertEq(token0.balanceOf(address(router)), 0, "router retains nothing");
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _addLiquidity() internal {
        (uint128 liquidity,) = hook.addLiquidityCore(
            IMemeverseUniswapHook.AddLiquidityCoreParams({
                currency0: key.currency0,
                currency1: key.currency1,
                amount0Desired: 100 ether,
                amount1Desired: 100 ether,
                to: address(this)
            })
        );
        assertGt(liquidity, 0, "liquidity seeded");
    }

    function _validExecutionPriceLimit(bool zeroForOne) internal pure returns (uint160) {
        return zeroForOne ? 4_310_618_292 : 1_456_195_216_270_955_103_206_513_029_158_776_779_468_408_838_535;
    }
}
