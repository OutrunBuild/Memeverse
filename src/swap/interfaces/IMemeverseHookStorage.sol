// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IDynamicFeeFacet} from "./IDynamicFeeFacet.sol";

/**
 * @title IMemeverseHookStorage
 * @notice Single source of truth for the Memeverse Uniswap v4 hook ERC-7201 storage structs.
 * @dev The hook Router (`MemeverseUniswapHookUpgradeable`) and its delegatecall facets
 *      (`SwapFacet`, `DynamicFeeFacet`, `SettlementFacet`) all bind the same
 *      `MemeverseUniswapHookStorage` struct to the same ERC-7201 namespace base via
 *      `layout at erc7201("outrun.storage.MemeverseUniswapHook")`. Solidity derives each
 *      storage slot from (namespace base, struct field declaration order), so any field
 *      drift between the four declarations would silently re-slot every mapping and lose
 *      realized swap state, rebate custody, and LP per-share accounting.
 *
 *      This interface provides the canonical struct declaration to each host contract. Interface
 *      inheritance propagates member visibility, so `MemeverseUniswapHookStorage` / `PoolInfo` /
 *      `UserFeeState` / `PoolInitializationAuth` / `ReferralCache` are referenced without an interface prefix.
 *
 *      Field order is FROZEN — see the `MemeverseUniswapHookStorage` struct below for the
 *      slot-derivation rationale, the append-only rule, and why a hook proxy on the former layout must not
 *      be upgraded to this one.
 *
 *      Nested value types (`LaunchFeeConfig`, `DynamicFeeState`, `AddressBatchState`) are
 *      members of `IDynamicFeeFacet`, so they are referenced via that interface rather
 *      than redeclared here.
 *
 * @custom:storage-location erc7201:outrun.storage.MemeverseUniswapHook
 */
interface IMemeverseHookStorage {
    /// @notice Pool information tracked by the hook.
    struct PoolInfo {
        /// @notice Custom ERC20 LP token address for this pool.
        address liquidityToken;
        /// @notice Accumulated LP fees for currency0 (per share, scaled by Q128 in the implementation).
        uint256 fee0PerShare;
        /// @notice Accumulated LP fees for currency1 (per share, scaled by Q128 in the implementation).
        uint256 fee1PerShare;
    }

    /// @notice Per-user fee accounting state for a pool.
    struct UserFeeState {
        /// @notice Snapshot offset of `fee0PerShare` at the last user update, in Q128 per-share units.
        uint256 fee0Offset;
        /// @notice Snapshot offset of `fee1PerShare` at the last user update, in Q128 per-share units.
        uint256 fee1Offset;
        /// @notice Earned but unclaimed currency0 fees.
        uint256 pendingFee0;
        /// @notice Earned but unclaimed currency1 fees.
        uint256 pendingFee1;
    }

    /// @notice One-time pool initialization authorization written by
    ///         `authorizePoolInitialization` and consumed by `swapFacet.beforeInitializeLogic`.
    struct PoolInitializationAuth {
        uint160 startPriceX96;
        bool active;
        /// @notice When true, the authorized pool is created in static base-fee mode with every
        ///         dynamic-fee component disabled for its whole lifetime.
        bool baseFeeOnly;
    }

    /// @notice Local mirror of one principal's referral state, kept by the hook so the swap path never has to
    ///         ask the Registry for a binding it already resolved.
    struct ReferralCache {
        /// @notice Referrer bound to the principal, mirroring the Registry's binding; zero when unbound. It
        ///         is the referrer of a swap only when that swap carries no valid address of its own.
        address referrer;
        /// @notice Timestamp of the principal's first public swap on this chain; start of both referral
        ///         windows. Expiry is never stored here: the Registry computes it with its current windows.
        uint64 firstTradeAt;
        /// @notice True once the Registry gave the hook a non-zero trade clock for this principal: the answer of
        ///         `onFirstSwap` on the principal's first public swap. False until then, which includes a
        ///         principal whose `onFirstSwap` was answered with a zero clock: nothing is cached for it, and
        ///         its next swap asks the Registry again.
        bool resolved;
    }

    /// @notice Storage layout for the MemeverseUniswapHookUpgradeable ERC-7201 namespace.
    /// @dev Field order is FROZEN. Solidity derives each storage slot from (namespace base, struct
    ///      field declaration order), so any reorder / rename / retype / insert would silently re-slot
    ///      every mapping and lose realized swap state, rebate custody, and LP per-share accounting.
    ///      Only append at the end, and append in lockstep with any downstream storage-layout consumers.
    ///
    ///      This struct is the initial layout of a fresh deployment. It replaced the former per-swap rebate
    ///      fields (`referrerRebateBps`, `pendingRebate`) and appended the referral fields at the tail in the
    ///      same change, which re-slotted every field that followed them: a hook proxy deployed on that
    ///      former layout MUST NOT be upgraded to it. From this deployment on the layout is frozen again
    ///      and append-only.
    struct MemeverseUniswapHookStorage {
        address treasury;
        address launcher;
        mapping(address => bool) supportedProtocolFeeCurrencies;
        mapping(PoolId => PoolInfo) poolInfo;
        mapping(PoolId => uint256) cachedLpTotalSupply;
        mapping(PoolId => uint40) poolLaunchTimestamp;
        mapping(PoolId => uint40) publicSwapResumeTime;
        mapping(PoolId => mapping(address => UserFeeState)) userFeeState;
        IDynamicFeeFacet.LaunchFeeConfig defaultLaunchFeeConfig;
        address poolInitializer;
        mapping(PoolId => PoolInitializationAuth) poolInitializationAuth;
        address lpTokenImplementation;
        // === Dynamic fee state ===
        mapping(PoolId => IDynamicFeeFacet.DynamicFeeState) dynamicFeeState;
        // Written by DynamicFeeFacet.updateAfterSwap; read by prepareSwapFee/quote (facet) and by the
        // Router via `dynamicFeeStateOf` (direct view, NOT delegatecall). The sibling `addressBatchState`
        // below is read the same way via `addressBatchStateOf`. A namespace relocation MUST update BOTH
        // Router getters in lockstep — a direct read does not auto-follow a storage move.
        mapping(address trader => mapping(PoolId => IDynamicFeeFacet.AddressBatchState)) addressBatchState;
        // === Facet pointers ===
        address swapFacet;
        address dynamicFeeFacet;
        address settlementFacet;
        // === Pool fee mode ===
        // Written once by SwapFacet.beforeInitializeLogic from PoolInitializationAuth.baseFeeOnly at pool
        // creation; no setter exists, so a pool's fee mode is immutable from its first swap.
        mapping(PoolId => bool) poolDynamicFeeDisabled;
        // === Referral state (tail) ===
        // Written by SwapFacet.beforeSwapLogic when the Registry answers `onFirstSwap` with a trade clock (a mirror
        // of that answer: a zero clock writes nothing, so the next swap asks again; a referrer equal to the
        // principal is stored as unbound, with a zero referrer); read on every public swap. Nothing else writes
        // it: an address carried by a later swap attributes that swap only. `resolved == false` means the hook
        // holds no trade clock for this principal yet.
        mapping(address principal => ReferralCache) referralCache;
        // Rebate tokens the hook has taken possession of on referred swaps and not yet paid out through
        // `payRebate`. Per-referrer ledgers live in the Registry; this counter is what backs them.
        mapping(Currency => uint256) rebateCustody;
        // Write-once pointer set by `initialize`. Kept in storage rather than as an immutable: a proxy
        // initializer cannot write immutables, and delegatecalled facets could not read them.
        address referralRegistry;
    }
}
