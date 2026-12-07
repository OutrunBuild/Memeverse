// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {
    IOFT,
    OFTReceipt,
    SendParam,
    MessagingFee,
    MessagingReceipt
} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";

import {TokenHelper} from "../common/token/TokenHelper.sol";
import {IMemeverseLauncher} from "../verse/interfaces/IMemeverseLauncher.sol";
import {IMemecoinYieldVault} from "../yield/interfaces/IMemecoinYieldVault.sol";
import {ILzEndpointRegistry} from "../common/omnichain/interfaces/ILzEndpointRegistry.sol";
import {IMemeverseOmnichainInteroperation} from "./interfaces/IMemeverseOmnichainInteroperation.sol";
import {NeverRenounceable} from "../common/access/NeverRenounceable.sol";

/**
 * @title Memeverse Omnichain Interoperation
 */
contract MemeverseOmnichainInteroperation is IMemeverseOmnichainInteroperation, TokenHelper, NeverRenounceable {
    using OptionsBuilder for bytes;

    address public immutable LZ_ENDPOINT_REGISTRY;
    address public immutable MEMEVERSE_LAUNCHER;
    address public immutable OMNICHAIN_MEMECOIN_STAKER;

    uint128 public oftReceiveGasLimit;
    uint128 public omnichainStakingGasLimit;
    uint128 public omnichainStakingDelegationGasLimit;

    constructor(
        address _owner,
        address _lzEndpointRegistry,
        address _memeverseLauncher,
        address _omnichainMemecoinStaker,
        uint128 _oftReceiveGasLimit,
        uint128 _omnichainStakingGasLimit,
        uint128 _omnichainStakingDelegationGasLimit
    ) NeverRenounceable(_owner) {
        require(_omnichainMemecoinStaker != address(0), ZeroAddress());
        require(_lzEndpointRegistry != address(0), ZeroAddress());
        require(_memeverseLauncher != address(0), ZeroAddress());
        LZ_ENDPOINT_REGISTRY = _lzEndpointRegistry;
        MEMEVERSE_LAUNCHER = _memeverseLauncher;
        OMNICHAIN_MEMECOIN_STAKER = _omnichainMemecoinStaker;
        oftReceiveGasLimit = _oftReceiveGasLimit;
        omnichainStakingGasLimit = _omnichainStakingGasLimit;
        omnichainStakingDelegationGasLimit = _omnichainStakingDelegationGasLimit;
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Governance chain is the verse's first omnichain id (`omnichainIds[0]`, returned by
    ///      `getStakingRouteByMemecoin`). Same-chain routes return a zero fee but still need a deployed yield vault
    ///      for the actual staking call; remote routes quote the exact LayerZero fee.
    function quoteMemecoinStaking(address memecoin, address receiver, uint256 amount)
        external
        view
        override
        returns (uint256 lzFee)
    {
        require(memecoin != address(0) && receiver != address(0) && amount != 0, ZeroInput());

        (uint32 govChainId, address yieldVault) =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getStakingRouteByMemecoin(memecoin);
        if (govChainId == block.chainid) return 0;

        SendParam memory sendParam =
            _buildStakingSendParam(govChainId, amount, abi.encode(receiver, yieldVault), omnichainStakingGasLimit);
        _requireNonZeroRemoteDelivery(memecoin, sendParam);
        lzFee = IOFT(memecoin).quoteSend(sendParam, false).nativeFee;
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Governance chain is the verse's first omnichain id (`omnichainIds[0]`, returned by
    ///      `getStakingRouteByMemecoin`). Same-chain: native fee must be 0, reverts `EmptyYieldVault` if the vault is
    ///      missing. Remote: quotes and sends with the exact native fee; a successful source send may still leave
    ///      destination `lzReceive`/`lzCompose` failures for LayerZero to retry.
    /// @dev Remote sends reject zero-collapsed dust amounts before `_transferIn` moves any token — full truncation
    ///      analysis: see `_requireNonZeroRemoteDelivery`'s dev note (authoritative).
    /// @dev Non-zero-remainder truncation (`amount >= decimalConversionRate` but not a clean multiple) is NOT
    ///      rejected: the caller meant to stake, so the un-burnt remainder (`amount - amountSentLD`) is refunded to
    ///      `msg.sender` on the source chain in the same tx right after the OFT send — nothing strands.
    function memecoinStaking(address memecoin, address receiver, uint256 amount) external payable override {
        require(memecoin != address(0) && receiver != address(0) && amount != 0, ZeroInput());

        (uint32 govChainId, address yieldVault) =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getStakingRouteByMemecoin(memecoin);

        SendParam memory sendParam;
        bool isRemote = govChainId != block.chainid;
        if (isRemote) {
            sendParam =
                _buildStakingSendParam(govChainId, amount, abi.encode(receiver, yieldVault), omnichainStakingGasLimit);
            _requireNonZeroRemoteDelivery(memecoin, sendParam);
        }

        _transferIn(memecoin, msg.sender, amount);
        if (!isRemote) {
            if (msg.value != 0) revert InvalidLzFee(0, msg.value);
            require(yieldVault.code.length != 0, EmptyYieldVault());
            _safeApprove(memecoin, yieldVault, amount);
            IMemecoinYieldVault(yieldVault).deposit(amount, receiver);
            return;
        }

        _remoteStake(memecoin, msg.sender, receiver, amount, sendParam);
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Remote-only mirror of `memecoinStaking`: same route lookup, exact-fee rule, dust guard, remainder refund
    ///      and event; only the compose payload differs (256-byte delegation frame, delegation compose gas budget).
    ///      The fail-fast order is load-bearing: shape checks (zero input / 65-byte signature / v ∈ {27, 28} /
    ///      unexpired) run before the launcher route lookup, and every check runs before `_transferIn` moves any
    ///      token — a malformed delegation input must never pull funds. The staker on the governance chain re-verifies
    ///      the signature against the frame's receiver (fail-soft), so this entry's checks are UX-level fail-fast,
    ///      not trust assumptions.
    function memecoinStakingWithDelegation(
        address memecoin,
        address receiver,
        uint256 amount,
        address delegatee,
        uint256 nonce,
        uint256 expiry,
        bytes calldata signature
    ) external payable override {
        require(memecoin != address(0) && receiver != address(0) && amount != 0, ZeroInput());
        require(signature.length == 65, InvalidSignatureLength());
        uint8 v = uint8(signature[64]);
        require(v == 27 || v == 28, InvalidSignatureV());
        // The expiry gate is intentionally timestamp-based: delegation signatures expire by wall clock, the same
        // semantics the governance vault's own `delegateBySig` enforces (validator-delay risk is bounded by the
        // signer-chosen expiry, not eliminated).
        // forge-lint: disable-next-line(block-timestamp)
        require(expiry > block.timestamp, DelegationExpired());

        (uint32 govChainId, address yieldVault) =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getStakingRouteByMemecoin(memecoin);
        require(govChainId != block.chainid, DelegationRequiresRemoteRoute());

        SendParam memory sendParam = _buildStakingSendParam(
            govChainId,
            amount,
            // Exactly 256 bytes: the staker reads the signature words at fixed offsets (delegation frame).
            abi.encode(
                receiver, yieldVault, delegatee, nonce, expiry, v, bytes32(signature[0:32]), bytes32(signature[32:64])
            ),
            omnichainStakingDelegationGasLimit
        );
        _requireNonZeroRemoteDelivery(memecoin, sendParam);

        _transferIn(memecoin, msg.sender, amount);
        _remoteStake(memecoin, msg.sender, receiver, amount, sendParam);
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Prices the sendable delegation payload: the 256-byte frame with zeroed delegation words (the LayerZero
    ///      fee depends on payload size and options, not on word values), carrying the delegation compose gas budget.
    ///      Unlike `quoteMemecoinStaking`, a local governance route reverts instead of returning zero — a delegated
    ///      stake can only be initiated remotely, so a local route has no priceable send.
    function quoteMemecoinStakingWithDelegation(address memecoin, address receiver, uint256 amount)
        external
        view
        override
        returns (uint256 lzFee)
    {
        require(memecoin != address(0) && receiver != address(0) && amount != 0, ZeroInput());

        (uint32 govChainId, address yieldVault) =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getStakingRouteByMemecoin(memecoin);
        if (govChainId == block.chainid) revert DelegationRequiresRemoteRoute();

        SendParam memory sendParam = _buildStakingSendParam(
            govChainId,
            amount,
            abi.encode(receiver, yieldVault, address(0), uint256(0), uint256(0), uint8(0), bytes32(0), bytes32(0)),
            omnichainStakingDelegationGasLimit
        );
        _requireNonZeroRemoteDelivery(memecoin, sendParam);
        lzFee = IOFT(memecoin).quoteSend(sendParam, false).nativeFee;
    }

    /// @dev Pre-send guard for the remote path. OFT `_debitView`/`_removeDust` truncates `amount` to
    ///      `(amount / decimalConversionRate) * decimalConversionRate` before burning/encoding. An amount below
    ///      `decimalConversionRate` (e.g. < 1e12 for an 18-decimal memecoin with 6 shared decimals) truncates to zero:
    ///      no-op `_burn`, amountSD = 0 on the wire, destination mints 0 and fires a zero-amount compose, yet
    ///      `_transferIn` already pulled the full amount into this contract (no sweep/withdraw/receive/fallback) — the
    ///      caller pays the full LayerZero fee for a zero-position result with no revert/refund signal. `quoteOFT`
    ///      re-runs the same truncation, so `amountReceivedLD != 0` is the precise zero-collapse test. Non-zero-
    ///      remainder truncation is NOT rejected here — it is refunded after the send inside the shared `_remoteStake`
    ///      tail, which both remote entries use.
    function _requireNonZeroRemoteDelivery(address memecoin, SendParam memory sendParam) internal view {
        (,, OFTReceipt memory receipt) = IOFT(memecoin).quoteOFT(sendParam);
        require(receipt.amountReceivedLD != 0, DustAmount());
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Only callable by the owner. Both values are validated only for `> 0`: the too-low failure mode of each
    ///      limit (receive-side delivery stall, compose-side stall recoverable via `settlePendingCompose`) is
    ///      documented on `IMemeverseOmnichainInteroperation.setGasLimits`. When adjusting, keep
    ///      `_omnichainStakingGasLimit` at or above the benchmarked compose-side gas budget, and keep
    ///      `_oftReceiveGasLimit` at or above a receive-side budget benchmarked by the same methodology.
    function setGasLimits(uint128 _oftReceiveGasLimit, uint128 _omnichainStakingGasLimit) external override onlyOwner {
        require(_oftReceiveGasLimit > 0 && _omnichainStakingGasLimit > 0, ZeroInput());

        oftReceiveGasLimit = _oftReceiveGasLimit;
        omnichainStakingGasLimit = _omnichainStakingGasLimit;

        emit SetGasLimits(_oftReceiveGasLimit, _omnichainStakingGasLimit);
    }

    /// @inheritdoc IMemeverseOmnichainInteroperation
    /// @dev Only callable by the owner; validated only for `> 0`, mirroring `setGasLimits` (the constructor accepts
    ///      any value for the same reason). Two failure regimes: a budget below what the compose body itself needs
    ///      OOGs the whole callback at the executor, so nothing settles and the endpoint queue pins (identical to a
    ///      too-low `omnichainStakingGasLimit`); a budget that covers the body but starves only the bounded delegation
    ///      call is fail-soft — the deposit settles and the gap is reported by event.
    function setDelegationGasLimit(uint128 _omnichainStakingDelegationGasLimit) external override onlyOwner {
        require(_omnichainStakingDelegationGasLimit > 0, ZeroInput());

        omnichainStakingDelegationGasLimit = _omnichainStakingDelegationGasLimit;

        emit SetDelegationGasLimit(_omnichainStakingDelegationGasLimit);
    }

    /// @dev Shared remote-path tail for both staking entries: quote, exact-fee enforcement, the OFT send, and the
    ///      same-transaction remainder refund. Exists once so the fee/refund/event logic cannot drift between the
    ///      legacy and delegation entries.
    /// @param memecoin Memecoin address to stake.
    /// @param sender Caller (refund recipient for the un-burnt remainder).
    /// @param receiver Final staking beneficiary (event field).
    /// @param amount Original input amount requested by the caller.
    /// @param sendParam Pre-built send parameters carrying the entry-specific compose payload and gas budget.
    function _remoteStake(
        address memecoin,
        address sender,
        address receiver,
        uint256 amount,
        SendParam memory sendParam
    ) internal {
        MessagingFee memory messagingFee = IOFT(memecoin).quoteSend(sendParam, false);
        if (msg.value != messagingFee.nativeFee) revert InvalidLzFee(messagingFee.nativeFee, msg.value);

        // solhint-disable check-send-result
        // Range form: the forge-lint directive owns the line directly above the send, and both linters anchor
        // `disable-next-line` to exactly the next line.
        (
            MessagingReceipt memory rec,
            OFTReceipt memory oftReceipt
            // The send destination is the launcher-route memecoin's own OFT (not an arbitrary address), the value is
            // the exact quoted fee, and the refund address is the caller — the protocol staking shape.
            // forge-lint: disable-next-line(arbitrary-send-eth)
        ) = IOFT(memecoin).send{value: messagingFee.nativeFee}(sendParam, messagingFee, sender);
        // solhint-enable check-send-result

        // `_debit` burnt the truncated `amountSentLD`; the remainder (`amount - amountSentLD`, the part `_removeDust`
        // dropped) was pulled in by `_transferIn` but never burnt, so refund it here — nothing strands. The refund uses
        // `amountSentLD` (burnt), not `amountReceivedLD`, by router-balance conservation. For the default memecoin OFT
        // the two are equal (`OutrunOFTCoreInit._debitView`); a future fee-taking override would need this re-examined.
        // The event below carries `amountSentLD` and `remainder`, so indexers can verify `amountSentLD + remainder == amount`.
        uint256 remainder = amount - oftReceipt.amountSentLD;
        if (remainder != 0) _transferOut(memecoin, sender, remainder);

        // The event records the send's terminal receipt (guid + burnt/refunded split), so it must follow the send;
        // settlement is atomic above it.
        // forge-lint: disable-next-line(reentrancy-events)
        emit OmnichainMemecoinStaking(rec.guid, sender, receiver, memecoin, amount, oftReceipt.amountSentLD, remainder);
    }

    /// @dev Maps the selected governance chain to its LayerZero endpoint and encodes the destination staker options
    ///      with the caller-supplied compose payload and compose gas budget. Quote and send use these exact
    ///      parameters; the legacy and delegation entries differ only in the last two arguments.
    /// @param govChainId Governance chain ID.
    /// @param amount Token amount to stake (kept verbatim as `amountLD`; dust truncation is handled by the OFT).
    /// @param composeMsg Destination compose payload (64-byte legacy tuple or 256-byte delegation tuple).
    /// @param composeGasLimit Compose gas budget declared in the executor options.
    /// @return sendParam LayerZero OFT send parameters.
    function _buildStakingSendParam(uint32 govChainId, uint256 amount, bytes memory composeMsg, uint128 composeGasLimit)
        internal
        view
        returns (SendParam memory sendParam)
    {
        bytes memory omnichainStakingOptions = OptionsBuilder.newOptions()
            .addExecutorLzReceiveOption(oftReceiveGasLimit, 0)
            .addExecutorLzComposeOption(0, composeGasLimit, 0);
        sendParam = SendParam({
            dstEid: ILzEndpointRegistry(LZ_ENDPOINT_REGISTRY).lzEndpointIdOfChain(govChainId),
            to: bytes32(uint256(uint160(OMNICHAIN_MEMECOIN_STAKER))),
            amountLD: amount,
            minAmountLD: 0,
            extraOptions: omnichainStakingOptions,
            composeMsg: composeMsg,
            oftCmd: abi.encode()
        });
    }
}
