// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {IMemeverseUniswapHook} from "./IMemeverseUniswapHook.sol";

/// @title IMemeverseUniswapHookLens
/// @notice Read-only calculator for Memeverse hook quotes, fee previews, and dynamic fee state.
interface IMemeverseUniswapHookLens {
    /// @notice PoolManager whose pool state is used by this lens.
    /// @return manager Uniswap v4 PoolManager bound to the lens.
    function poolManager() external view returns (IPoolManager manager);

    /// @notice Quotes a swap using hook state and PoolManager state without mutating either.
    /// @dev Calls the non-view hook bridge with `STATICCALL`; EIP-214 propagates the static context through
    ///      the hook's `delegatecall`, so any attempted state write by the delegated facet reverts.
    ///      The referral preview carries no referrer address, so the quote is the one of the same swap
    ///      executed without one: a first swap without an address binds nobody and quotes without referral
    ///      economics, while a trader that is bound quotes with the bound referrer. It is not a conservative
    ///      view of a swap that does carry an address: that swap settles by the tier and discount setting of
    ///      the address it carries, which can give the trader less discount than this quote shows. Quote
    ///      such a swap with `quoteSwapWithReferrer`.
    /// @param hook Hook whose state namespace should be queried.
    /// @param key Pool key being quoted.
    /// @param params Swap parameters that define direction and amount.
    /// @param trader Address whose address-batch state participates in dynamic fee quotes.
    /// @return quote Projected fee side, post-discount user amounts, fee amounts, and referral amounts.
    function quoteSwap(IMemeverseUniswapHook hook, PoolKey calldata key, SwapParams calldata params, address trader)
        external
        view
        returns (IMemeverseUniswapHook.SwapQuote memory quote);

    /// @notice Quotes a swap as `quoteSwap` does, previewing the referral economics of its referrer hint.
    /// @dev `referrerHint` is the referrer address the swap's hook data would carry. The quote is the one of
    ///      the same swap executed with that address, whatever the trader's state: on a first swap the
    ///      address can bind, on any later swap it attributes that swap alone, whatever the trader's binding.
    ///      A quote matches what the swap will settle provided the hint is the one executed, the state is
    ///      unchanged, the price path of the swap stays inside one tick-bitmap word and the request does
    ///      not exactly fill the trader's price limit. Otherwise quote and swap differ by a few wei of
    ///      rounding: the quote replays the curve in one step, the pool core one step per word edge it
    ///      crosses. At a word edge a wei short of the one-step capacity the quote calls a request
    ///      executable whose swap reverts without a discount, so a caller must send a slippage limit
    ///      instead of the quoted amount.
    ///      Mirrors the conservation guard of execution: it reverts `ReferralAmountExceedsProtocolFee` when the
    ///      Registry preview answers a rebate plus discount above the gross protocol fee. A discount is quoted on
    ///      every request shape through the same shared settlement math the hook executes with, so the trader
    ///      amounts, the LP fee and the protocol fee of a discounted quote are what the swap settles under
    ///      those conditions.
    /// @param hook Hook whose state namespace should be queried.
    /// @param key Pool key being quoted.
    /// @param params Swap parameters that define direction and amount.
    /// @param trader Address whose address-batch state participates in dynamic fee quotes.
    /// @param referrerHint Referrer address the swap's hook data would carry; zero for none.
    /// @return quote Projected fee side, post-discount user amounts, fee amounts, and referral amounts.
    function quoteSwapWithReferrer(
        IMemeverseUniswapHook hook,
        PoolKey calldata key,
        SwapParams calldata params,
        address trader,
        address referrerHint
    ) external view returns (IMemeverseUniswapHook.SwapQuote memory quote);

    /// @notice Previews current claimable LP fees for one owner.
    /// @param hook Hook whose LP accounting is queried.
    /// @param key Pool key whose fee accounting is queried.
    /// @param owner LP owner being previewed.
    /// @return fee0Amount Claimable currency0 amount.
    /// @return fee1Amount Claimable currency1 amount.
    function claimableFees(IMemeverseUniswapHook hook, PoolKey calldata key, address owner)
        external
        view
        returns (uint256 fee0Amount, uint256 fee1Amount);

    /// @notice Reads the current dynamic fee state for a pool in the hook namespace.
    /// @dev `view` because the read path (`hook.dynamicFeeStateOf`) is itself a `view` direct read of the
    ///      hook's own ERC7201 storage. The 4-byte selector is unchanged (mutability is not part of the
    ///      signature); only the ABI mutability flips to `view`.
    /// @param hook Hook namespace whose dynamic-fee state is queried.
    /// @param poolId Pool being queried.
    /// @return weightedVolume0 Exponentially weighted token0 volume.
    /// @return weightedPriceVolume0 Exponentially weighted price-volume at 1e18 spot precision.
    /// @return ewVWAPX18 Exponentially weighted VWAP spot in X18 precision.
    /// @return volAnchorSqrtPriceX96 Anchor sqrt price used for reference-price deviation.
    /// @return volLastMoveTs Last timestamp when volatility observed a non-zero move.
    /// @return volDeviationAccumulator Accumulated reference-price deviation state.
    /// @return volCarryAccumulator Carried-over accumulator after filter/decay handling.
    /// @return shortImpactPpm Short-term cumulative impact accumulator.
    /// @return shortLastTs Last timestamp for short-term impact decay.
    function poolDynamicFeeState(IMemeverseUniswapHook hook, PoolId poolId)
        external
        view
        returns (
            uint256 weightedVolume0,
            uint256 weightedPriceVolume0,
            uint256 ewVWAPX18,
            uint160 volAnchorSqrtPriceX96,
            uint40 volLastMoveTs,
            uint24 volDeviationAccumulator,
            uint24 volCarryAccumulator,
            uint24 shortImpactPpm,
            uint40 shortLastTs
        );
}
