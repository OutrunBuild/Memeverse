// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";

import {IMemeverseUniswapHookLens} from "./IMemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHook} from "./IMemeverseUniswapHook.sol";

/// @title IMemeverseSwapRouter
/// @notice User-facing interface for the Memeverse swap router.
/// @dev Exposes the router's quote, swap, liquidity, and fee-claim entrypoints and custom errors.
interface IMemeverseSwapRouter {
    /// @notice Permit2 parameters for a single ERC20 pull.
    struct Permit2SingleParams {
        ISignatureTransfer.PermitTransferFrom permit;
        ISignatureTransfer.SignatureTransferDetails transferDetails;
        bytes signature;
    }

    /// @notice Permit2 parameters for one or more ERC20 pulls in a batch.
    struct Permit2BatchParams {
        ISignatureTransfer.PermitBatchTransferFrom permit;
        ISignatureTransfer.SignatureTransferDetails[] transferDetails;
        bytes signature;
    }

    /// @notice Reverts when the pool key does not use the configured Memeverse hook.
    error InvalidHook();

    error ExpiredPastDeadline();

    error SwapAmountCannotBeZero();

    /// @notice Reverts when an exact-output swap omits `amountInMaximum`.
    error AmountInMaximumRequired();

    error InputAmountExceedsMaximum(uint256 actualInputAmount, uint256 amountInMaximum);

    error OutputAmountBelowMinimum(uint256 actualOutputAmount, uint256 amountOutMinimum);

    /// @notice Reverts when the Peg Stability Module bound to a reserve redemption is the zero address.
    /// @param psm The zero-address PSM that was rejected.
    error InvalidPsm(address psm);

    /// @notice Reverts when the PSM's uAsset matches neither pool side of the swap key, so no swap
    ///         direction can deliver the asset the PSM redeems.
    /// @param expected The derived pool output side (the uAsset leg the swap would deliver).
    /// @param actual The uAsset reported by the PSM.
    error PsmUAssetMismatch(address expected, address actual);

    /// @notice Reverts when the PSM's reserve token differs from the caller-supplied one.
    /// @param expected The reserve token the caller expects the PSM to pay out.
    /// @param actual The reserve token reported by the PSM.
    error PsmReserveMismatch(address expected, address actual);

    /// @notice Reverts when the PSM redemption pays out less reserve token than the caller's floor.
    /// @param actual The reserve amount returned by the PSM redemption.
    /// @param minimum The minimum reserve amount the caller is willing to accept.
    error ReserveOutBelowMinimum(uint256 actual, uint256 minimum);

    /// @notice Reverts when bootstrap uses identical token addresses.
    error InvalidTokenPair();

    /// @notice Reverts when Permit2 batch arrays do not match the expected ERC20 funding leg count.
    error InvalidPermit2Length();

    /// @notice Reverts when a Permit2 entry does not match the expected token (a batch entry, or the single-token path with index 0).
    error InvalidPermit2Token(uint256 index, address expectedToken, address actualToken);

    /// @notice Reverts when a Permit2 transfer targets a recipient other than the router.
    /// @param index The batch index of the mismatched entry (0 for single-token paths).
    error InvalidPermit2Target(uint256 index);

    /// @notice Reverts when a Permit2 transfer amount does not match the expected budget.
    /// @param index The batch index of the mismatched entry (0 for single-token paths).
    /// @param expectedAmount The budget the router requires.
    /// @param actualAmount The requested amount in the Permit2 payload.
    error InvalidPermit2Amount(uint256 index, uint256 expectedAmount, uint256 actualAmount);

    /// @notice Reverts when a launcher-only bootstrap function is called by any other account.
    error UnauthorizedLauncher();

    /// @notice Reverts when a token pull specifies a payer other than the caller.
    /// @dev Relayed or contract-mediated permit2 pulls (owner != msg.sender) are unsupported by design;
    /// smart-contract wallets remain supported since they are msg.sender.
    /// @param from The payer that was rejected.
    /// @param caller The actual `msg.sender`.
    error TransferFromNotCaller(address from, address caller);

    /// @notice Reverts when a swap output recipient is the zero address.
    /// @param recipient The zero-address recipient that was rejected.
    error InvalidRecipient(address recipient);

    /// @notice Reverts when the constructor is deployed with a zero-address `_manager`, `_hook`, or `_permit2`.
    error ZeroAddress();

    /// @notice Reverts when the constructor is deployed with a `_manager` that has no deployed code.
    /// @dev `_manager` is already bound as the `SafeCallback`/`ImmutableState` immutable `poolManager` before the
    ///      constructor body runs; this check cannot prevent that binding, but it prevents the misconfigured
    ///      deployment from succeeding and surfacing later as an opaque revert at the first PoolManager call.
    error PoolManagerCodeNotReady(address poolManager);

    /// @notice Reverts when the constructor is deployed with a `_hook` that has no deployed code.
    /// @dev A no-code hook would otherwise first fail as an opaque ABI-decode revert at runtime calls such as
    ///      `launcher()` or `addLiquidityCore`.
    error HookCodeNotReady(address hook);

    /// @notice Reverts when the constructor is deployed with a `_permit2` that has no deployed code.
    /// @dev A no-code Permit2 would otherwise first fail as an opaque ABI-decode revert at the runtime
    ///      `permitWitnessTransferFrom` call on the Permit2 funding paths.
    error Permit2CodeNotReady(address permit2);

    /// @notice Exposes the Memeverse hook wired into this router.
    /// @dev Integrations can use this to confirm they are quoting and routing against the expected deployment.
    /// @return memeverseHook Hook that owns fee logic and LP accounting.
    function hook() external view returns (IMemeverseUniswapHook memeverseHook);

    /// @notice Exposes the Permit2 contract used for signature-based ERC20 funding.
    /// @dev Exposed so frontends can build signatures against the exact Permit2 deployment the router expects.
    /// @return permit2Contract Permit2 entrypoint used by this router.
    function permit2() external view returns (IPermit2 permit2Contract);

    /// @notice Exposes the read-only hook lens used by quote and preview APIs.
    /// @return lens Current lens contract.
    function hookLens() external view returns (IMemeverseUniswapHookLens lens);

    /// @notice Request the hook's current swap quote so integrations can preview fees, side, and expected flows.
    /// @dev This router-first facade keeps quote logic centralized while reusing the hook's internal math.
    ///      The configured Lens uses `STATICCALL` so EIP-214 read-only enforcement reaches the delegated facet.
    /// @param key Pool key being quoted.
    /// @param params Swap parameters that define direction, amount, and slippage posture.
    /// @param trader Address whose per-address batch state determines the adverse fee component.
    /// @return quote A projected swap quote describing fees, estimated user input/output, and protocol split.
    function quoteSwap(PoolKey calldata key, SwapParams calldata params, address trader)
        external
        view
        returns (IMemeverseUniswapHook.SwapQuote memory quote);

    /// @notice Derive the hook-managed pool key that corresponds to a given token pair.
    /// @dev Sorts the tokens canonically and attaches the router's hook configuration before delegating to the hook.
    /// @param tokenA One side of the pair.
    /// @param tokenB The other side of the pair.
    /// @return key Canonical hook pool key for the pair.
    function getHookPoolKey(address tokenA, address tokenB) external view returns (PoolKey memory key);

    /// @notice Preview how much LP fee an owner can claim for a token pair.
    /// @dev Resolves the hook pool key before delegating fee math to the hook.
    /// @param tokenA One side of the pair.
    /// @param tokenB The other side of the pair.
    /// @param owner LP owner whose pending fees are being inspected.
    /// @return fee0 Preview claimable amount in currency0.
    /// @return fee1 Preview claimable amount in currency1.
    function previewClaimableFees(address tokenA, address tokenB, address owner)
        external
        view
        returns (uint256 fee0, uint256 fee1);

    /// @notice Return the LP token contract for the hook-managed pair formed by two tokens.
    /// @dev Handy when integrations know the ERC20 addresses but need the minted LP token contract.
    /// @param tokenA One side of the pair.
    /// @param tokenB The other side of the pair.
    /// @return liquidityToken LP token contract for the pair.
    function lpToken(address tokenA, address tokenB) external view returns (address liquidityToken);

    /// @notice Quote how much of each pool token the router would spend to mint a desired liquidity amount.
    /// @dev Mirrors the math that the router and hook apply when adding full-range liquidity.
    /// @param tokenA One side of the pair.
    /// @param tokenB The other side of the pair.
    /// @param liquidityDesired Target LP liquidity to mint.
    /// @return amountARequired Required amount of `tokenA`.
    /// @return amountBRequired Required amount of `tokenB`.
    function quoteAmountsForLiquidity(address tokenA, address tokenB, uint128 liquidityDesired)
        external
        view
        returns (uint256 amountARequired, uint256 amountBRequired);

    /// @notice Quote the exact-path token amounts the router will use for an exact-liquidity mint at current slot0.
    /// @dev Unlike `quoteAmountsForLiquidity(...)`, this method may return the unpadded floor amounts when they already
    /// mint the requested liquidity, so exact-liquidity callers are not forced to over-budget against conservative padding.
    /// @param tokenA One side of the pair.
    /// @param tokenB The other side of the pair.
    /// @param liquidityDesired Target LP liquidity to mint.
    /// @return amountARequired Exact-path amount of `tokenA`.
    /// @return amountBRequired Exact-path amount of `tokenB`.
    function quoteExactAmountsForLiquidity(address tokenA, address tokenB, uint128 liquidityDesired)
        external
        view
        returns (uint256 amountARequired, uint256 amountBRequired);

    /// @notice Execute a swap through the Memeverse hook with router-managed slippage and caller-directed refunds.
    /// @dev Swaps always settle or revert; the caller must cover slippage via `amountOutMinimum` or `amountInMaximum`.
    /// @param key Pool key to swap against.
    /// @param params Swap parameters shaping direction, amounts, and price impact.
    /// @param recipient Address that should receive the swap output.
    /// @param deadline Timestamp by which the call must execute.
    /// @param amountOutMinimum Minimum net output the caller is willing to accept.
    /// @param amountInMaximum Maximum input the caller allows for exact-output swaps.
    /// @param hookData Opaque hook data forwarded to `poolManager.swap`.
    /// @return delta Balance delta describing the net token movement settled by the swap.
    function swap(
        PoolKey calldata key,
        SwapParams calldata params,
        address recipient,
        uint256 deadline,
        uint256 amountOutMinimum,
        uint256 amountInMaximum,
        bytes calldata hookData
    ) external returns (BalanceDelta delta);

    /// @notice Execute a swap after funding the router via Permit2 signature transfer.
    /// @dev Behaves identically to `swap(...)` once the Permit2 pull completes.
    /// @custom:security Callers must sign Permit2 data that matches the intended input budget and token.
    /// @param permitParams Permit2 single-transfer parameters and signature for the routed input.
    /// @param key The pool key to swap against.
    /// @param params The swap parameters.
    /// @param recipient The address receiving any swap output.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @param amountOutMinimum The minimum net output the caller is willing to receive.
    /// @param amountInMaximum The maximum input the caller is willing to pay.
    /// @param hookData Opaque hook data forwarded to `poolManager.swap`.
    /// @return delta The final swap delta.
    function swapWithPermit2(
        Permit2SingleParams calldata permitParams,
        PoolKey calldata key,
        SwapParams calldata params,
        address recipient,
        uint256 deadline,
        uint256 amountOutMinimum,
        uint256 amountInMaximum,
        bytes calldata hookData
    ) external returns (BalanceDelta delta);

    /// @notice Swap an exact memecoin input into the pool's uAsset side, then redeem that uAsset through an
    ///         external Peg Stability Module into its reserve token for `recipient`, in one transaction.
    /// @dev The swap leg is exact-in: the full `amountIn` is pulled and consumed. The swap direction is derived
    ///      from the pool key and `psm.uAsset()` — the pool side equal to the PSM's uAsset is the output leg
    ///      and the memecoin flows in on the other side. The router itself receives the uAsset output and
    ///      redeems exactly this-transaction's balance delta, so pre-existing router-held uAsset dust is never
    ///      sent to the PSM. Slippage is carried only by the two floors; the swap's price limit is pinned to
    ///      the v4 full tick-range bound.
    /// @custom:security The PSM is an external contract: the router approves it for exactly the redeemed amount
    ///      (never a standing approval) and reverts unless `psm.reserveToken()` equals `reserveToken`.
    ///      `minReserveOut` is enforced on the PSM's returned amountOut, so the floor's guarantee is only as
    ///      trustworthy as the caller-selected PSM; PSM address selection is the integrator's trust decision.
    /// @param key Pool key of the memecoin/uAsset pool wired to the router's hook.
    /// @param amountIn Exact memecoin amount pulled from `msg.sender` and swapped.
    /// @param minUAssetOut Minimum uAsset the swap leg must deliver for the call to proceed to redemption.
    /// @param psm External Peg Stability Module that redeems the uAsset into the reserve token.
    /// @param reserveToken Reserve token the caller expects the PSM to pay out.
    /// @param minReserveOut Minimum reserve tokens `recipient` must receive.
    /// @param recipient Recipient of the PSM reserve-token payout.
    /// @param deadline Timestamp by which the call must execute.
    /// @param hookData Opaque hook data forwarded to `poolManager.swap`.
    /// @return reserveOut Amount of reserve tokens the PSM delivered to `recipient`.
    function swapExactInToReserve(
        PoolKey calldata key,
        uint256 amountIn,
        uint256 minUAssetOut,
        address psm,
        address reserveToken,
        uint256 minReserveOut,
        address recipient,
        uint256 deadline,
        bytes calldata hookData
    ) external returns (uint256 reserveOut);

    /// @notice Add liquidity via the hook core while the router finalizes exact spend, enforces minimums, and refunds leftovers.
    /// @dev The router pulls desired budgets, resolves actual full-range spend at the current price, and forwards only what the hook needs.
    /// @custom:security Callers must approve ERC20 inputs to the router before calling and set min amounts that match their slippage tolerance.
    /// @param currency0 Pool currency0.
    /// @param currency1 Pool currency1.
    /// @param amount0Desired Desired currency0 budget.
    /// @param amount1Desired Desired currency1 budget.
    /// @param amount0Min Minimum currency0 spend accepted after routing to the hook.
    /// @param amount1Min Minimum currency1 spend accepted after routing to the hook.
    /// @param to Recipient of minted LP shares.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @return liquidity The LP liquidity minted to `to`.
    function addLiquidity(
        Currency currency0,
        Currency currency1,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (uint128 liquidity);

    /// @notice Add liquidity and return both minted LP liquidity and the actual token spend.
    /// @dev The router normalizes pool ordering internally and returns the actual spend in the same argument order
    /// supplied by the caller, bounded by the desired budgets.
    /// @custom:security Callers must approve ERC20 inputs to the router before calling and set min amounts that match their slippage tolerance.
    /// @param currency0 First currency supplied by the caller.
    /// @param currency1 Second currency supplied by the caller.
    /// @param amount0Desired Maximum budget for `currency0`.
    /// @param amount1Desired Maximum budget for `currency1`.
    /// @param amount0Min Minimum spend accepted for `currency0`.
    /// @param amount1Min Minimum spend accepted for `currency1`.
    /// @param to Recipient of minted LP shares.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @return liquidity The LP liquidity minted to `to`.
    /// @return amount0Used Actual amount spent for `currency0`.
    /// @return amount1Used Actual amount spent for `currency1`.
    function addLiquidityDetailed(
        Currency currency0,
        Currency currency1,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (uint128 liquidity, uint256 amount0Used, uint256 amount1Used);

    /// @notice Add liquidity after covering the ERC20 sides through a Permit2 signature transfer.
    /// @dev Once Permit2 funding succeeds, execution follows the same path as `addLiquidity(...)`.
    /// @custom:security The batch Permit2 payload must align with the ERC20 side(s) of this call.
    /// @param permitParams Permit2 batch-transfer parameters and signature that fund the ERC20 legs.
    /// @param currency0 Pool currency0.
    /// @param currency1 Pool currency1.
    /// @param amount0Desired Desired currency0 budget.
    /// @param amount1Desired Desired currency1 budget.
    /// @param amount0Min Minimum currency0 spend accepted.
    /// @param amount1Min Minimum currency1 spend accepted.
    /// @param to Recipient of minted LP shares.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @return liquidity The LP liquidity minted to `to`.
    function addLiquidityWithPermit2(
        Permit2BatchParams calldata permitParams,
        Currency currency0,
        Currency currency1,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (uint128 liquidity);

    /// @notice Remove liquidity through the hook while the router enforces min outputs and sends the underlying assets forward.
    /// @dev The router pulls LP shares, burns them, and forwards the hook's balance delta after validating slippage.
    /// @custom:security Callers must approve LP shares to the router and set output minimums to enforce slippage.
    /// @param currency0 Pool currency0.
    /// @param currency1 Pool currency1.
    /// @param liquidity LP liquidity to burn.
    /// @param amount0Min Minimum currency0 output accepted.
    /// @param amount1Min Minimum currency1 output accepted.
    /// @param to Recipient of withdrawn assets.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @return delta The balance delta returned by the hook core.
    function removeLiquidity(
        Currency currency0,
        Currency currency1,
        uint128 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (BalanceDelta delta);

    /// @notice Remove liquidity after funding the LP side via Permit2 signature transfer.
    /// @dev After Permit2 funding succeeds, execution follows the same path as `removeLiquidity(...)`.
    /// @custom:security The Permit2 payload must authorize the hook LP token transfer required by this call.
    /// @param permitParams Permit2 single-transfer parameters and signature covering the LP token.
    /// @param currency0 Pool currency0.
    /// @param currency1 Pool currency1.
    /// @param liquidity LP liquidity to burn.
    /// @param amount0Min Minimum currency0 output accepted.
    /// @param amount1Min Minimum currency1 output accepted.
    /// @param to Recipient of withdrawn assets.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @return delta The balance delta returned by the hook core.
    function removeLiquidityWithPermit2(
        Permit2SingleParams calldata permitParams,
        Currency currency0,
        Currency currency1,
        uint128 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (BalanceDelta delta);

    /// @notice Initialize a hook-managed pool and seed its first full-range liquidity position.
    /// @dev Launcher-only. The router sorts the token pair, initializes the pool at `startPrice`, adds liquidity,
    /// and refunds unused input.
    /// @custom:security Token addresses must be distinct.
    /// @param tokenA One side of the pool pair.
    /// @param tokenB The other side of the pool pair.
    /// @param amountADesired Desired budget for `tokenA`.
    /// @param amountBDesired Desired budget for `tokenB`.
    /// @param startPrice The initial `sqrtPriceX96` passed to the pool manager.
    /// @param recipient Recipient of minted LP shares.
    /// @param deadline The latest timestamp at which the call is valid.
    /// @param disableDynamicFee Whether the new pool is created with dynamic-fee components disabled
    ///        (static base-fee mode); the choice is immutable once the pool exists.
    /// @return liquidity The minted LP liquidity.
    /// @return poolKey The initialized pool key.
    /// @return amountAUsed Actual spend for `tokenA`.
    /// @return amountBUsed Actual spend for `tokenB`.
    function createPoolAndAddLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint160 startPrice,
        address recipient,
        uint256 deadline,
        bool disableDynamicFee
    ) external returns (uint128 liquidity, PoolKey memory poolKey, uint256 amountAUsed, uint256 amountBUsed);
}
