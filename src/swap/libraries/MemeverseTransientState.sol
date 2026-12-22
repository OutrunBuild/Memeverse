// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {SafeCast} from "./SafeCast.sol";

/// @title MemeverseTransientState
/// @notice Thin wrapper around transient storage used by Memeverse swap flows.
/// @dev Keeps raw `tstore` / `tload` isolated from hook business logic.
library MemeverseTransientState {
    using SafeCast for uint256;

    /// @dev Swap context carried between a `beforeSwap` push and its matching `afterSwap` consume. The
    ///      principal is the sole context-presence marker: a `SwapContext` with `principal == address(0)`
    ///      is treated as absent (wrong-pool OR never-written), and consuming it does NOT decrement depth.
    struct SwapContext {
        uint256 encodedFeeBps;
        uint160 preSqrtPriceX96;
        uint256 coreTarget;
        address principal;
        /// @notice Referral rebate of this swap, as returned by the Registry when the protocol fee is already
        ///          known in `beforeSwap`; zero when the principal is unbound or the fee is only known after
        ///          the core swap.
        uint256 rebate;
        /// @notice Referral discount of this swap, carried from `beforeSwap` the same way as `rebate`.
        uint256 discount;
    }

    // Swap-context words share one base slot per (poolId, depth); fields are deterministic offsets from it.
    // Mirrors Solidity's mapping-value struct layout: one keccak for collision resistance, offsets for sibling
    // words. Saves a keccak256 per field per swap vs per-field tagging. The five words are: offset 0 encoded
    // fee (fee bps plus the protocol-fee side flag, at the base itself), offset 1 preSqrtPriceX96, offset 2
    // coreTarget, offset 3 principal, and offset 4 packed referral word (high 128 bits = `rebate`, low 128
    // bits = `discount`). All five share the same base, so no separate collision-domain tag is needed for
    // offsets 1-4: `base = keccak(TAG, poolId, depth) - 1` is already uniform, and modular `add(base, n)`
    // preserves that uniformity (collision-equivalent to a distinct tag while removing one keccak per push
    // and one per consume).
    bytes32 private constant SWAP_CONTEXT_TAG = keccak256("mv.ts.swap.context");
    bytes32 private constant SWAP_CONTEXT_DEPTH_TAG = keccak256("mv.ts.swap.depth");
    // Active session principal. Single unkeyed slot: at most one session is active per hook per transaction.
    bytes32 private constant ACTIVE_PRINCIPAL_TAG = keccak256("mv.ts.activePrincipal");
    uint256 private constant OFFSET_PRICE = 1;
    uint256 private constant OFFSET_CORE_TARGET = 2;
    // Principal is the 4th field sharing the swap-context base; it is the sole context-presence marker.
    uint256 private constant OFFSET_PRINCIPAL = 3;
    // Packed referral word: high 128 bits = `rebate`, low 128 bits = `discount`. Both amounts are bounded by
    // the protocol-fee gate (<= int128.max on the paths known in `beforeSwap`; zero on the paths where
    // `beforeSwap` does not know them), so packing two 128-bit values into one word is lossless.
    uint256 private constant OFFSET_REFERRAL = 4;

    // Per-pool swap-lifecycle reentrancy lock. A single bit is enough (acquire is exclusive), so the raw
    // keccak slot is used directly — no offset arithmetic, hence no -1 base adjustment.
    bytes32 private constant SWAP_LIFECYCLE_LOCK_TAG = keccak256("mv.ts.swap.lifecycle.lock");

    /// @notice Pushes a swap context with zero referral amounts; delegates to `pushSwapContextWithReferral`
    ///         with `0, 0`.
    function pushSwapContext(
        PoolId poolId,
        address principal,
        uint256 feeBps,
        uint160 preSqrtPriceX96,
        uint256 coreTarget
    ) internal {
        pushSwapContextWithReferral(poolId, principal, feeBps, preSqrtPriceX96, coreTarget, 0, 0);
    }

    /// @notice Pushes a swap context that also carries the swap's referral `rebate` and `discount`.
    /// @dev Invariant: every push unconditionally writes offset 0 (encoded fee), offset 1 (pre-swap price),
    ///      offset 2 (transformed core target), principal at offset 3, AND the packed referral word at offset
    ///      4 of the SAME base slot, all at the same `(poolId, depth)` tuple — including the zero values
    ///      written by the 5-arg `pushSwapContext`, so a referral amount left by an earlier context at the
    ///      same tuple can never be read as this swap's. `depth` is a single global per-tx LIFO counter (push
    ///      +1 / consume -1), NOT per-pool; the base slot is `keccak(TAG, poolId, depth) - 1`, so it recurs
    ///      only when that exact (poolId, depth) tuple recurs (a different pool at the same depth hashes to a
    ///      different slot).
    ///      On a non-zero-principal match `consumeCurrentSwapContext` only decrements depth — it does NOT clear
    ///      any field. Leaving the five words written after a match is safe for three independent reasons:
    ///      (1) any later reuse of the same `(poolId, depth)` tuple is preceded by a push that unconditionally
    ///      overwrites all five words, so a stale value is never read out;
    ///      (2) a wrong-pool consume targets a different slot, because `_swapContextBaseSlot` mixes `poolId`
    ///      into the keccak — so it cannot read a foreign pool's leftover value at its own tuple;
    ///      (3) on the production path a consume miss is unreachable as a silent read: the only consumer
    ///      (`SwapFacet._loadAndValidateSwapContext`) reverts with `AccountSessionContextMissing` when principal
    ///      is absent, so no stale fee/price/core/referral value can leak past a match gate. Transient storage
    ///      also auto-clears at transaction end, so leftover values never persist across transactions.
    ///      The referral amounts are written by the push itself (never patched in afterwards), so a swap the
    ///      Registry was not asked about in `beforeSwap` stores zeros here, and the matching `afterSwap` reads
    ///      exactly what this swap's `beforeSwap` decided. Both amounts are narrowed to 128 bits with checked
    ///      casts, so a library caller passing a value above `type(uint128).max` reverts rather than being
    ///      silently truncated into the packed word.
    function pushSwapContextWithReferral(
        PoolId poolId,
        address principal,
        uint256 feeBps,
        uint160 preSqrtPriceX96,
        uint256 coreTarget,
        uint256 rebate,
        uint256 discount
    ) internal {
        // Checked narrowing runs before the transient depth write, so an out-of-range amount reverts first.
        uint256 packedReferral = (uint256(rebate.toUint128()) << 128) | uint256(discount.toUint128());
        uint256 depth = _incrementSwapContextDepth();
        bytes32 base = _swapContextBaseSlot(poolId, depth);
        assembly {
            tstore(base, feeBps)
            tstore(add(base, OFFSET_PRICE), preSqrtPriceX96)
            tstore(add(base, OFFSET_CORE_TARGET), coreTarget)
            tstore(add(base, OFFSET_PRINCIPAL), principal)
            tstore(add(base, OFFSET_REFERRAL), packedReferral)
        }
    }

    /// @dev Consumes the top-of-stack context for `expectedPoolId`. Returns a zero `SwapContext` (all
    ///      fields zero, principal == address(0)) and leaves depth unchanged when (a) depth is 0, or
    ///      (b) the `(expectedPoolId, depth)` tuple holds no principal (wrong-pool OR a zero-principal
    ///      push). Only when a non-zero principal is present does it decrement depth; it deliberately does
    ///      NOT clear the five words (see the push-invariant note above for why leaving them written is
    ///      safe: push overwrites on reuse, wrong-pool targets a distinct slot, and a miss reverts on the
    ///      production path). The principal presence check is the single context-match signal, so a
    ///      wrong-pool consume is indistinguishable from a missing one — by design, this prevents a stale
    ///      or foreign context from leaking fee/price/core/referral data into the matching afterSwap.
    function consumeCurrentSwapContext(PoolId expectedPoolId) internal returns (SwapContext memory context) {
        uint256 depth = _loadSwapContextDepth();
        if (depth == 0) return context;

        // Compute the base slot ONCE (mirrors `pushSwapContextWithReferral`) instead of recomputing a keccak
        // per word. Slot addresses are byte-identical to the push: `base` is offset 0 (encoded fee),
        // `base + OFFSET_PRICE` / `base + OFFSET_CORE_TARGET` / `base + OFFSET_PRINCIPAL` /
        // `base + OFFSET_REFERRAL` are the price / core-target / principal / packed-referral siblings sharing
        // the same base. The packed referral word is restored into `rebate` (high 128 bits) and `discount`
        // (low 128 bits); packing is lossless because both amounts are bounded to 128 bits at push time.
        bytes32 base = _swapContextBaseSlot(expectedPoolId, depth);
        address principal;
        uint256 encodedFeeBps;
        uint160 preSqrtPriceX96;
        uint256 coreTarget;
        uint256 packedReferral;
        assembly {
            principal := tload(add(base, OFFSET_PRINCIPAL))
        }
        // Sole context-match gate: no principal at this tuple ⇒ wrong pool OR never written. Do NOT clear,
        // do NOT decrement; return zero so the caller's own presence check surfaces the miss uniformly.
        if (principal == address(0)) return context;

        assembly {
            encodedFeeBps := tload(base)
            preSqrtPriceX96 := tload(add(base, OFFSET_PRICE))
            coreTarget := tload(add(base, OFFSET_CORE_TARGET))
            packedReferral := tload(add(base, OFFSET_REFERRAL))
        }
        context = SwapContext({
            encodedFeeBps: encodedFeeBps,
            preSqrtPriceX96: preSqrtPriceX96,
            coreTarget: coreTarget,
            principal: principal,
            rebate: packedReferral >> 128,
            discount: packedReferral & uint256(type(uint128).max)
        });
        _setSwapContextDepth(depth - 1);
    }

    /// @notice Returns the active session principal, or `address(0)` when no session is active.
    /// @dev `activePrincipal != address(0)` is the sole session-active marker (no separate flag word).
    function activePrincipal() internal view returns (address principal) {
        bytes32 slot = _activePrincipalSlot();
        assembly {
            principal := tload(slot)
        }
    }

    /// @notice Sets the active session principal. Called only by the hook's `beginAccountSession`.
    function setActivePrincipal(address principal) internal {
        bytes32 slot = _activePrincipalSlot();
        assembly ("memory-safe") {
            tstore(slot, principal)
        }
    }

    /// @notice Clears the active session principal. Called only by the hook's `endAccountSession`.
    function clearActivePrincipal() internal {
        bytes32 slot = _activePrincipalSlot();
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    /// @notice Returns the current swap-context stack depth (push +1 / consume-on-match -1).
    function swapContextDepth() internal view returns (uint256 depth) {
        return _loadSwapContextDepth();
    }

    /// @dev Acquires the per-pool swap-lifecycle reentrancy lock. Returns whether the lock was already held;
    ///      the caller decides the revert error (the library stays a pure logic shim). Acquired in three places:
    ///      `SwapFacet.beforeSwapLogic` (after `_revertIfPublicSwapBlocked`),
    ///      `SettlementFacet.executeSettlementLogic` (before the Phase 1 transferFrom), and
    ///      `MemeverseUniswapHookUpgradeable._addLiquidityCore` (before the recipient fee snapshot), and released in their
    ///      matching exit points (`SwapFacet.afterSwapLogic`, `SettlementFacet.executeSettlementLogic` tail,
    ///      `MemeverseUniswapHookUpgradeable._addLiquidityCore` after the LP mint and `cachedLpTotalSupply` update).
    ///      Blocks a callback token (ERC-777/1363) from reentering `poolManager.swap` on the SAME poolId
    ///      during the outer swap's lifecycle window, which would advance `dynamicFeeState` while the outer
    ///      swap still settles with the stale fee quoted at its start. On the liquidity-add window the same
    ///      block keeps per-share LP fee growth (`fee0PerShare`/`fee1PerShare`) frozen between the recipient
    ///      snapshot and the LP mint, so minted shares cannot crystallize fees accrued before they existed.
    ///      Returns a bool instead of reverting so the meaningful error (`SwapLifecycleReentrant`) can live on
    ///      the hook interface where errors are centralized.
    function acquireSwapLifecycleLock(PoolId poolId) internal returns (bool alreadyLocked) {
        bytes32 slot = _swapLifecycleLockSlot(poolId);
        assembly ("memory-safe") {
            alreadyLocked := tload(slot)
            if iszero(alreadyLocked) { tstore(slot, 1) }
        }
    }

    /// @dev Releases the per-pool lock acquired in beforeSwapLogic / executeSettlementLogic /
    ///      `MemeverseUniswapHookUpgradeable._addLiquidityCore`. Paired 1:1 with acquire. Transient storage auto-clears at
    ///      tx end, so a revert between acquire and release leaves no stale lock.
    function releaseSwapLifecycleLock(PoolId poolId) internal {
        bytes32 slot = _swapLifecycleLockSlot(poolId);
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    function _swapLifecycleLockSlot(PoolId poolId) private pure returns (bytes32 slot) {
        return keccak256(abi.encode(SWAP_LIFECYCLE_LOCK_TAG, PoolId.unwrap(poolId)));
    }

    function _activePrincipalSlot() private pure returns (bytes32) {
        return bytes32(uint256(ACTIVE_PRINCIPAL_TAG) - 1);
    }

    function _loadSwapContextDepth() private view returns (uint256 depth) {
        bytes32 depthSlot = _swapContextDepthSlot();
        assembly {
            depth := tload(depthSlot)
        }
    }

    function _setSwapContextDepth(uint256 depth) private {
        bytes32 depthSlot = _swapContextDepthSlot();
        assembly ("memory-safe") {
            tstore(depthSlot, depth)
        }
    }

    function _incrementSwapContextDepth() private returns (uint256 depth) {
        bytes32 depthSlot = _swapContextDepthSlot();
        assembly ("memory-safe") {
            depth := add(tload(depthSlot), 1)
            tstore(depthSlot, depth)
        }
    }

    function _swapContextDepthSlot() private pure returns (bytes32) {
        return bytes32(uint256(SWAP_CONTEXT_DEPTH_TAG) - 1);
    }

    function _swapContextBaseSlot(PoolId poolId, uint256 depth) private pure returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(SWAP_CONTEXT_TAG, PoolId.unwrap(poolId), depth))) - 1);
    }
}
