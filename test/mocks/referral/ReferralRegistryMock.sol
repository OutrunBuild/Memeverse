// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {IMemeverseReferralRegistry} from "../../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {IMemeverseUniswapHook} from "../../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {FeeMath} from "../../../src/swap/libraries/FeeMath.sol";

/// @title ReferralRegistryMock
/// @notice Test double for the referral Registry, bound by every hook fixture at `initialize`.
/// @dev Implements the whole Registry interface, but only the hook-facing surface is modeled:
///      - `onFirstSwap` mirrors the binding rule the hook relies on (a valid hint binds an unbound referee,
///        and the trade clock starts once) and records every call;
///      - `onReferredSwap` records every call and returns the configured split, `(0, 0)` by default;
///      - a re-entry probe lets the `payRebate` guard tests call back into the hook from inside a token
///        transfer, and two one-shot re-entry hooks let a swap run from inside `onFirstSwap` /
///        `onReferredSwap` (for the hook's swap-lifecycle lock tests).
///      Everything else is plain storage behind the interface getters/setters, or an explicit stub: no
///      tiers, epochs, expiry windows, or claims. Inherits no production contract.
contract ReferralRegistryMock is IMemeverseReferralRegistry {
    using StateLibrary for IPoolManager;

    /// @notice One `onFirstSwap` call as the mock received it.
    struct FirstSwapCall {
        address referee;
        address referrerHint;
        /// @notice Referrer the mock answered with.
        address referrer;
        uint64 firstTradeAt;
        /// @notice Pool price when the call arrived; 0 when no pool observer is set.
        uint160 sqrtPriceX96;
        /// @notice Shared arrival counter across both call kinds, to compare their order.
        uint256 sequence;
    }

    /// @notice One `onReferredSwap` call as the mock received it.
    struct ReferredSwapCall {
        address referee;
        address referrerHint;
        address currency;
        uint256 protocolFee;
        uint256 rebate;
        uint256 discount;
        /// @notice Pool price when the call arrived; 0 when no pool observer is set.
        uint160 sqrtPriceX96;
        /// @notice Shared arrival counter across both call kinds, to compare their order.
        uint256 sequence;
    }

    // -----------------------------------------------------------------
    // Recorded calls
    // -----------------------------------------------------------------

    FirstSwapCall[] internal _firstSwapCalls;
    ReferredSwapCall[] internal _referredSwapCalls;
    uint256 public callSequence;

    // -----------------------------------------------------------------
    // Configurable `onReferredSwap` answer
    // -----------------------------------------------------------------

    /// @notice Share of P (in bps out of the 3500 protocol share) added to the returned rebate.
    uint256 public rebateBps;
    /// @notice Share of P (in bps out of the 3500 protocol share) added to the returned discount.
    uint256 public discountBps;
    /// @notice Flat amount added to the returned rebate.
    uint256 public fixedRebate;
    /// @notice Flat amount added to the returned discount.
    uint256 public fixedDiscount;

    // -----------------------------------------------------------------
    // Configurable `onFirstSwap` answer
    // -----------------------------------------------------------------

    /// @notice True while `onFirstSwap` answers the forced pair below instead of its modeled state.
    bool public firstSwapAnswerForced;
    address internal _forcedFirstSwapReferrer;
    uint64 internal _forcedFirstSwapFirstTradeAt;

    // -----------------------------------------------------------------
    // Optional production-like read-only surface and event log
    // -----------------------------------------------------------------

    /// @notice True while the read-only surface and the event log follow the modeled state the way the
    ///         production Registry does. Off by default: previews answer zeros and nothing is logged.
    bool public registrySurfacesMirrored;

    // -----------------------------------------------------------------
    // Optional pool observer (call-timing witness)
    // -----------------------------------------------------------------

    IPoolManager public observedPoolManager;
    PoolId public observedPoolId;

    // -----------------------------------------------------------------
    // Binding state modeled for `onFirstSwap`
    // -----------------------------------------------------------------

    mapping(address referee => Binding) internal _binding;
    mapping(address referee => uint64) internal _firstTradeAt;

    // -----------------------------------------------------------------
    // Plain storage behind the remaining interface getters
    // -----------------------------------------------------------------

    address public override owner;
    address public override hook;
    uint64 public override epochStart;
    mapping(address registrar => bool) public override isRegistrar;
    mapping(address currency => uint256) public override activityThreshold;
    mapping(address referrer => uint16 discountBps) public override referralSettings;
    mapping(address referrer => mapping(address currency => uint256 amount)) public override pendingRebate;
    mapping(address referrer => mapping(uint64 epoch => uint32 count)) public override activeCount;

    // -----------------------------------------------------------------
    // Re-entry probe for the hook's `payRebate` guards
    // -----------------------------------------------------------------

    Currency internal _reentryCurrency;
    address internal _reentryRecipient;
    uint256 internal _reentryAmount;
    /// @notice Hook custody of the probed currency as read from inside the token transfer (0 = no probe ran).
    uint256 public custodySeenDuringTransfer;
    /// @notice Revert data of the nested `payRebate` attempted from inside the transfer (empty = none failed).
    bytes public nestedPayRebateRevert;

    // -----------------------------------------------------------------
    // Optional re-entry from inside the hook-facing calls
    // -----------------------------------------------------------------

    /// @notice Called once from inside `onFirstSwap` when armed; zero when disarmed.
    address public firstSwapReentryTarget;
    bytes public firstSwapReentryCalldata;
    /// @notice Called once from inside `onReferredSwap` when armed; zero when disarmed.
    address public referredSwapReentryTarget;
    bytes public referredSwapReentryCalldata;

    // -----------------------------------------------------------------
    // Test configuration
    // -----------------------------------------------------------------

    /// @notice Makes `onReferredSwap` return a share of P: `mulDiv(P, bps, 3500)` for each component.
    function setSplitBps(uint256 rebateBps_, uint256 discountBps_) external {
        rebateBps = rebateBps_;
        discountBps = discountBps_;
    }

    /// @notice Makes `onReferredSwap` add flat amounts to the returned split.
    function setFixedSplit(uint256 rebate_, uint256 discount_) external {
        fixedRebate = rebate_;
        fixedDiscount = discount_;
    }

    /// @notice Makes `onFirstSwap` answer exactly `(referrer, firstTradeAt)` instead of its modeled state.
    /// @dev For the hook's handling of abnormal Registry answers, such as a pair without a trade clock or
    ///      one that names the referee as its own referrer. The call is still recorded and the modeled
    ///      binding state is still written as on any call; only the answer is replaced.
    function forceFirstSwapAnswer(address referrer, uint64 firstTradeAt) external {
        firstSwapAnswerForced = true;
        _forcedFirstSwapReferrer = referrer;
        _forcedFirstSwapFirstTradeAt = firstTradeAt;
    }

    /// @notice Makes `onFirstSwap` answer its modeled state again.
    function answerFirstSwapAsModeled() external {
        firstSwapAnswerForced = false;
    }

    /// @notice Makes the read-only surface and the event log follow the modeled state like the production
    ///         Registry.
    /// @dev Off by default, so the previews keep answering zeros and `onReferredSwap` logs nothing. On:
    ///      `bindingOf` reports the trade clock, both previews answer the split `onReferredSwap` returns
    ///      under the referrer of the previewed swap (its hint when valid, otherwise the referee's binding),
    ///      and `onReferredSwap` logs the rebate and discount events of every non-zero amount. A
    ///      consumer that previews before it settles, such as the Lens, then sees what the swap will settle.
    function setRegistrySurfacesMirrored(bool enabled) external {
        registrySurfacesMirrored = enabled;
    }

    /// @notice Makes the mock record the pool's current price on every hook-facing call.
    /// @dev Call-timing witness: beforeSwap runs before the core swap moves the price, afterSwap after it.
    function observePool(IPoolManager poolManager, PoolId poolId) external {
        observedPoolManager = poolManager;
        observedPoolId = poolId;
    }

    /// @notice Arms the probe fired from inside a token transfer (see `onTokenTransferReenter`).
    function armReentry(Currency currency, address recipient, uint256 amount) external {
        _reentryCurrency = currency;
        _reentryRecipient = recipient;
        _reentryAmount = amount;
    }

    /// @notice Entry point a callback token fires from inside a token transfer.
    /// @dev Callback-token mocks call `onTokenTransferReenter(mode)` right after a transfer. The probe
    ///      always records the hook's custody of the armed currency at that moment. With `mode == 1` it also
    ///      re-enters `payRebate`: this mock is the hook's Registry, so the nested call passes the hook's
    ///      caller check. The nested revert data is kept instead of bubbling, so the outer transfer finishes
    ///      and the test can inspect both.
    function onTokenTransferReenter(uint8 mode) external {
        custodySeenDuringTransfer = IMemeverseUniswapHook(hook).rebateCustodyOf(_reentryCurrency);
        if (mode != 1) return;
        try IMemeverseUniswapHook(hook).payRebate(_reentryCurrency, _reentryRecipient, _reentryAmount) {
            nestedPayRebateRevert = bytes("");
        } catch (bytes memory reason) {
            nestedPayRebateRevert = reason;
        }
    }

    /// @notice Makes the next `onFirstSwap` call `target` with `callData`, after the call is recorded.
    /// @dev One-shot: the mock disarms itself before calling, so a `target` that leads back to this mock
    ///      cannot recurse. A revert of `target` bubbles up unchanged and fails the swap in progress.
    function armFirstSwapReentry(address target, bytes calldata callData) external {
        firstSwapReentryTarget = target;
        firstSwapReentryCalldata = callData;
    }

    /// @notice Makes the next `onReferredSwap` call `target` with `callData`, after the call is recorded.
    function armReferredSwapReentry(address target, bytes calldata callData) external {
        referredSwapReentryTarget = target;
        referredSwapReentryCalldata = callData;
    }

    // -----------------------------------------------------------------
    // Recorded-call accessors
    // -----------------------------------------------------------------

    function firstSwapCallCount() external view returns (uint256) {
        return _firstSwapCalls.length;
    }

    function referredSwapCallCount() external view returns (uint256) {
        return _referredSwapCalls.length;
    }

    function firstSwapCall(uint256 index) external view returns (FirstSwapCall memory) {
        return _firstSwapCalls[index];
    }

    /// @notice Most recent `onReferredSwap` call.
    function lastReferredSwapCall() external view returns (ReferredSwapCall memory) {
        return _referredSwapCalls[_referredSwapCalls.length - 1];
    }

    // -----------------------------------------------------------------
    // Hook-facing surface
    // -----------------------------------------------------------------

    /// @notice Binds a valid hint into an empty slot and starts the trade clock once per referee.
    /// @dev Mirrors the production rule the hook depends on: the hint is honored only when it is non-zero,
    ///      differs from the referee, and the referee is not bound yet. An already-started clock is answered
    ///      idempotently without writing. While an answer is forced (`forceFirstSwapAnswer`), the pair
    ///      computed here is replaced by the forced one.
    function onFirstSwap(address referee, address referrerHint)
        external
        returns (address referrer, uint64 firstTradeAt)
    {
        if (_firstTradeAt[referee] == 0) {
            _firstTradeAt[referee] = uint64(block.timestamp);
            Binding storage current = _binding[referee];
            if (current.referrer == address(0) && referrerHint != address(0) && referrerHint != referee) {
                current.referrer = referrerHint;
                current.boundAt = uint64(block.timestamp);
            }
        }
        referrer = _binding[referee].referrer;
        firstTradeAt = _firstTradeAt[referee];
        if (firstSwapAnswerForced) {
            referrer = _forcedFirstSwapReferrer;
            firstTradeAt = _forcedFirstSwapFirstTradeAt;
        }
        _firstSwapCalls.push(
            FirstSwapCall({
                referee: referee,
                referrerHint: referrerHint,
                referrer: referrer,
                firstTradeAt: firstTradeAt,
                sqrtPriceX96: _observedPrice(),
                sequence: ++callSequence
            })
        );
        address reentryTarget = firstSwapReentryTarget;
        bytes memory reentryCalldata = firstSwapReentryCalldata;
        delete firstSwapReentryTarget;
        delete firstSwapReentryCalldata;
        _reenter(reentryTarget, reentryCalldata);
    }

    /// @notice Returns the configured split of `protocolFee` for the swap's referrer and records the call.
    function onReferredSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        external
        returns (uint256 rebate, uint256 discount)
    {
        (rebate, discount) = _splitOf(protocolFee);
        _referredSwapCalls.push(
            ReferredSwapCall({
                referee: referee,
                referrerHint: referrerHint,
                currency: currency,
                protocolFee: protocolFee,
                rebate: rebate,
                discount: discount,
                sqrtPriceX96: _observedPrice(),
                sequence: ++callSequence
            })
        );
        if (registrySurfacesMirrored) {
            // Like the production Registry: the rebate is credited to the ledger of the swap's referrer and
            // one event per non-zero amount is logged, under that same referrer, before any re-entry.
            address referrer = _swapReferrer(referee, referrerHint);
            if (rebate > 0) {
                pendingRebate[referrer][currency] += rebate;
                emit ReferralRebateAccrued(referee, referrer, currency, rebate);
            }
            if (discount > 0) emit RefereeDiscountApplied(referee, referrer, currency, discount, 0);
        }
        address reentryTarget = referredSwapReentryTarget;
        bytes memory reentryCalldata = referredSwapReentryCalldata;
        delete referredSwapReentryTarget;
        delete referredSwapReentryCalldata;
        _reenter(reentryTarget, reentryCalldata);
    }

    // -----------------------------------------------------------------
    // Binding views
    // -----------------------------------------------------------------

    function referrerOf(address referee) external view returns (address referrer) {
        referrer = _binding[referee].referrer;
    }

    /// @dev The modeled clock lives in its own mapping; only the mirrored surface reports it on the binding,
    ///      where the production Registry keeps it.
    function bindingOf(address referee) external view returns (Binding memory) {
        Binding memory binding = _binding[referee];
        if (registrySurfacesMirrored) binding.firstTradeAt = _firstTradeAt[referee];
        return binding;
    }

    function hasTraded(address referee) external view returns (bool) {
        return _firstTradeAt[referee] != 0;
    }

    // -----------------------------------------------------------------
    // Stubs and plain setters for the rest of the interface (not modeled)
    // -----------------------------------------------------------------

    function bindReferral(address referee, address referrer) external returns (bool) {
        _binding[referee].referrer = referrer;
        return true;
    }

    function claimRebate(address, address) external pure returns (uint256) {
        return 0;
    }

    function setRegistrar(address registrar, bool allowed) external {
        isRegistrar[registrar] = allowed;
    }

    function setHook(address hook_) external {
        hook = hook_;
        epochStart = uint64(block.timestamp);
    }

    function setActivityThreshold(address currency, uint256 amount) external {
        activityThreshold[currency] = amount;
    }

    function setReferrerDiscountBps(uint16 discountBps_) external {
        referralSettings[msg.sender] = discountBps_;
    }

    function referrerTier(address) external pure returns (uint8) {
        return 0;
    }

    function referrerExpiresAt(address) external pure returns (uint64) {
        return 0;
    }

    function discountExpiresAt(address) external pure returns (uint64) {
        return 0;
    }

    /// @dev Zeros unless the surface is mirrored: then the split `onReferredSwap` returns for a referee who
    ///      traded, the way the production Registry previews it, under the referrer of the previewed swap.
    ///      No tier is modeled.
    function previewReferral(address referee, address referrerHint, address, uint256 protocolFee)
        external
        view
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible)
    {
        if (!registrySurfacesMirrored) return (0, 0, 0, false);
        address referrer = _swapReferrer(referee, referrerHint);
        if (_firstTradeAt[referee] == 0 || referrer == address(0)) return (0, 0, 0, false);
        (rebate, discount) = _splitOf(protocolFee);
        eligible = true;
    }

    /// @dev Zeros unless the surface is mirrored: then the split of the referrer a first swap would be
    ///      attributed to, the way the production Registry previews it. Like the production Registry, a
    ///      referee who already traded is answered with zeros.
    function previewFirstSwap(address referee, address referrerHint, address, uint256 protocolFee)
        external
        view
        returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible)
    {
        if (!registrySurfacesMirrored) return (0, 0, 0, false);
        if (_firstTradeAt[referee] != 0) return (0, 0, 0, false);
        address referrer = _swapReferrer(referee, referrerHint);
        if (referrer == address(0)) return (0, 0, 0, false);
        (rebate, discount) = _splitOf(protocolFee);
        eligible = true;
    }

    /// @dev The referrer of one swap, as the production Registry resolves it: the hint when it is valid
    ///      (non-zero and not the referee itself), otherwise the referee's binding.
    function _swapReferrer(address referee, address referrerHint) private view returns (address referrer) {
        referrer = _binding[referee].referrer;
        if (referrerHint != address(0) && referrerHint != referee) {
            referrer = referrerHint;
        }
    }

    /// @dev The configured split of a gross protocol fee, shared by `onReferredSwap` and the mirrored previews.
    function _splitOf(uint256 protocolFee) private view returns (uint256 rebate, uint256 discount) {
        rebate = fixedRebate + FullMath.mulDiv(protocolFee, rebateBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
        discount = fixedDiscount + FullMath.mulDiv(protocolFee, discountBps, FeeMath.PROTOCOL_FEE_SHARE_BPS);
    }

    /// @dev Fires a one-shot re-entry and bubbles the revert data of `target` verbatim.
    function _reenter(address target, bytes memory callData) private {
        if (target == address(0)) return;
        (bool ok, bytes memory result) = target.call(callData);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
    }

    /// @dev Price witness read through `extsload`, so it works on the real PoolManager and on the mocks that
    ///      implement it. Zero when no observer is configured.
    function _observedPrice() internal view returns (uint160 sqrtPriceX96) {
        if (address(observedPoolManager) == address(0)) return 0;
        (sqrtPriceX96,,,) = observedPoolManager.getSlot0(observedPoolId);
    }
}
