// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {IMemeverseSwapRouter} from "../../src/swap/interfaces/IMemeverseSwapRouter.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";

import {RealisticSwapManagerHarness} from "../mocks/swap/RealisticSwapMocks.sol";
import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {MockPermit2ForRouterTest, SignatureVerifyingPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";

/// @title MemeverseSwapRouterRecipientAndPermit2Test
/// @notice Covers the two router surfaces that the existing suites sample only on their happy path:
///         third-party output recipients and Permit2's own failure semantics.
/// @dev Every swap test in `MemeverseSwapRouter*.t.sol` uses `recipient == msg.sender`, so the split
///      between "output goes to recipient" and "unused budget refunds to payer" is never exercised. The
///      Permit2 mock can already inject `SignatureExpired` / `InvalidNonce`, but no test ever triggers them.
contract MemeverseSwapRouterRecipientAndPermit2Test is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 internal constant ALICE_PK = 0xA11CE;

    bytes32 internal constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    string internal constant PERMIT_SINGLE_WITNESS_TYPEHASH_STUB =
        "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";
    string internal constant SWAP_WITNESS_TYPE_STRING =
        "MemeverseSwapWitness witness)MemeverseSwapWitness(bytes32 poolId,bool zeroForOne,int256 amountSpecified,uint160 sqrtPriceLimitX96,address recipient,uint256 deadline,uint256 amountOutMinimum,uint256 amountInMaximum,bytes32 hookDataHash)TokenPermissions(address token,uint256 amount)";
    bytes32 internal constant SWAP_WITNESS_TYPEHASH = keccak256(
        "MemeverseSwapWitness(bytes32 poolId,bool zeroForOne,int256 amountSpecified,uint160 sqrtPriceLimitX96,address recipient,uint256 deadline,uint256 amountOutMinimum,uint256 amountInMaximum,bytes32 hookDataHash)"
    );

    RealisticSwapManagerHarness internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    MemeverseSwapRouter internal router;
    MemeverseSwapRouter internal permit2Router;
    SignatureVerifyingPermit2ForRouterTest internal realPermit2;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal treasury;
    address internal alice;
    address internal recipient;
    PoolKey internal key;
    PoolId internal poolId;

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

        realPermit2 = new SignatureVerifyingPermit2ForRouterTest();
        router = new MemeverseSwapRouter(
            IPoolManager(address(manager)),
            IMemeverseUniswapHook(address(hook)),
            lens,
            IPermit2(address(new MockPermit2ForRouterTest()))
        );
        permit2Router = new MemeverseSwapRouter(
            IPoolManager(address(manager)), IMemeverseUniswapHook(address(hook)), lens, IPermit2(address(realPermit2))
        );

        vm.startPrank(alice);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(realPermit2), type(uint256).max);
        token1.approve(address(realPermit2), type(uint256).max);
        vm.stopPrank();

        // The setup adds liquidity as this test contract; the hook pulls the settle leg, so it needs the
        // hook allowance in addition to the router/permit2 allowances the swap paths use.
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 0x800000,
            tickSpacing: 200,
            hooks: IHooks(address(hook))
        });
        poolId = key.toId();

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
    // Permit2 failure propagation
    // ------------------------------------------------------------------

    /// @notice An expired Permit2 signature surfaces as `SignatureExpired` and the swap never runs.
    /// @dev The router must not swallow or reinterpret Permit2's own errors: a caller who signs a permit
    ///      for one deadline must not be able to execute after it. The witness binds the swap-level deadline
    ///      (a separate, later value) so the signature stays well-formed and the failing layer is
    ///      unambiguously Permit2's own deadline check.
    function testSwapWithPermit2_RevertsWhenPermitSignatureExpired() external {
        uint256 permitDeadline = block.timestamp + 1 hours;
        uint256 swapDeadline = block.timestamp + 3 hours;
        IMemeverseSwapRouter.Permit2SingleParams memory permitParams =
            _signedSinglePermit(address(token0), 100 ether, 1, permitDeadline, swapDeadline, 0);

        // Move past the signed permit deadline; the swap-level deadline stays valid.
        vm.warp(permitDeadline + 1);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(SignatureVerifyingPermit2ForRouterTest.SignatureExpired.selector, permitDeadline)
        );
        permit2Router.swapWithPermit2(
            permitParams,
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            alice,
            swapDeadline,
            0,
            100 ether,
            ""
        );
    }

    /// @notice Replaying the same Permit2 nonce is rejected, so a signed intent executes at most once.
    /// @dev Without nonce enforcement the same signed payload could be submitted repeatedly. The first call
    ///      consumes the nonce; the second must fail with Permit2's `InvalidNonce`.
    function testSwapWithPermit2_RevertsOnNonceReplay() external {
        uint256 nonce = 42;
        uint256 swapDeadline = block.timestamp + 1 hours;
        IMemeverseSwapRouter.Permit2SingleParams memory permitParams =
            _signedSinglePermit(address(token0), 100 ether, nonce, block.timestamp, swapDeadline, 0);

        hook.beginAccountSession();
        vm.prank(alice);
        permit2Router.swapWithPermit2(
            permitParams,
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            alice,
            swapDeadline,
            0,
            100 ether,
            ""
        );
        hook.endAccountSession();

        vm.prank(alice);
        vm.expectRevert(SignatureVerifyingPermit2ForRouterTest.InvalidNonce.selector);
        permit2Router.swapWithPermit2(
            permitParams,
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            alice,
            swapDeadline,
            0,
            100 ether,
            ""
        );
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

    function _signedSinglePermit(
        address token,
        uint256 amount,
        uint256 nonce,
        uint256 permitDeadline,
        uint256 swapDeadline,
        uint256 amountOutMinimum
    ) internal view returns (IMemeverseSwapRouter.Permit2SingleParams memory permitParams) {
        ISignatureTransfer.PermitTransferFrom memory permit =
            ISignatureTransfer.PermitTransferFrom({
                permitted: ISignatureTransfer.TokenPermissions({token: token, amount: amount}),
                nonce: nonce,
                deadline: permitDeadline
            });
        ISignatureTransfer.SignatureTransferDetails memory transferDetails =
            ISignatureTransfer.SignatureTransferDetails({to: address(permit2Router), requestedAmount: amount});

        // The witness binds the exact swap intent, so the signature stays valid only for this payload.
        bytes32 witness = keccak256(
            abi.encode(
                SWAP_WITNESS_TYPEHASH,
                poolId,
                true,
                int256(-100 ether),
                _validExecutionPriceLimit(true),
                alice,
                swapDeadline,
                amountOutMinimum,
                amount,
                keccak256(bytes(""))
            )
        );

        bytes32 typeHash = keccak256(abi.encodePacked(PERMIT_SINGLE_WITNESS_TYPEHASH_STUB, SWAP_WITNESS_TYPE_STRING));
        bytes32 tokenPermissionsHash = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, token, amount));
        bytes32 permitHash = keccak256(
            abi.encode(typeHash, tokenPermissionsHash, address(permit2Router), nonce, permitDeadline, witness)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", realPermit2.DOMAIN_SEPARATOR(), permitHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ALICE_PK, digest);

        permitParams = IMemeverseSwapRouter.Permit2SingleParams({
            permit: permit, transferDetails: transferDetails, signature: bytes.concat(r, s, bytes1(v))
        });
    }
}
