// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {ILayerZeroComposer} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroComposer.sol";

import {IComposeState} from "../../common/types/IComposeState.sol";

interface IOmnichainMemecoinStaker is IComposeState, ILayerZeroComposer {
    event OmnichainMemecoinStakingProcessed(
        bytes32 indexed guid, address indexed memecoin, address indexed yieldVault, address receiver, uint256 amount
    );

    /// @notice Emitted when a 256-byte delegation frame's vault deposit succeeded and the frame's signed delegation
    ///         was submitted to the vault (`delegateBySig`) successfully, activating the receiver's voting power for
    ///         `delegatee`. Always precedes the same frame's `OmnichainMemecoinStakingProcessed`.
    /// @param guid LayerZero compose guid.
    /// @param memecoin Bridged memecoin address.
    /// @param yieldVault Vault the deposit landed in and the delegation was submitted to.
    /// @param receiver Deposit beneficiary; the recovered signature signer (the only authorized delegator).
    /// @param delegatee Governance address that received the receiver's vault voting power.
    event OmnichainMemecoinDelegated(
        bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver, address delegatee
    );

    /// @notice Emitted when a 256-byte delegation frame's delegation segment failed for any reason (invalid or
    ///         expired signature, used nonce, recovered signer != receiver, malformed delegation word, vault
    ///         `DOMAIN_SEPARATOR()` read failure, or out-of-gas within the bounded delegation gas allowance) or when
    ///         the vault is absent (fallback bare-token release; `yieldVault` reported as `address(0)`). The staking
    ///         settlement itself is unaffected — fail-soft. Always precedes the same frame's
    ///         `OmnichainMemecoinStakingProcessed`.
    /// @param guid LayerZero compose guid.
    /// @param memecoin Bridged memecoin address.
    /// @param yieldVault Vault the delegation was attempted against (`address(0)` for the vault-absent fallback).
    /// @param receiver Deposit beneficiary the delegation would have been anchored to.
    event OmnichainMemecoinDelegationFailed(
        bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver
    );

    /// @notice Emitted when a stuck staking compose payload is settled because `lzCompose` never executed.
    event StakingComposeSettled(
        bytes32 indexed guid, address indexed memecoin, address indexed receiver, uint256 amount
    );

    /// @dev Shared compose errors (`NotDelivered` / `AlreadyExecuted` / `InvalidProof` /
    ///      `MalformedComposeMsg`) and the `ComposeRejected` event are declared once in `IComposeState`,
    ///      inherited by both composer interfaces.

    error PermissionDenied();

    /// @dev The compose guid has already been resolved (settled or released) and cannot be acted on again.
    error AlreadyResolved();

    /// @dev Only the beneficiary decoded from `message` may settle the stuck stake; this blocks a third party from
    ///      front-running the settle before `lzCompose` runs.
    error NotBeneficiary();

    /// @dev The compose payload carries a zero amount; nothing to release.
    error ZeroInput();

    /// @dev The message-named yieldVault's underlying asset does not equal the delivered memecoin, so a forged
    /// (token, vault) pairing is rejected before any fund movement.
    error TokenVaultMismatch();

    /// @dev An `initialize` argument is the zero address; the proxy would be permanently unusable. In the
    ///      UUPS form the check moved from the former constructor to `initialize(initialOwner, _localEndpoint)`.
    error ZeroAddress();

    /// @dev `MalformedComposeMsg` (declared in `IComposeState`) reverts on invalid schema shape. The two
    ///      entrypoints are intentionally asymmetric:
    ///      - `lzCompose` (the entry/staking path) must read both `receiver` and `yieldVault`, so it requires the
    ///        inner composeMsg to be exactly 64 bytes (legacy `(address, address)` frame) or 256 bytes (delegation
    ///        frame `abi.encode(receiver, yieldVault, delegatee, nonce, expiry, v, r, s)` — the trailing six words
    ///        carry the receiver's signed delegation authorization, read at fixed offsets) and reverts this error on
    ///        any other length. The length check bounds the shape only: a well-lengthed frame with dirty-high-bit
    ///        words does not revert this error — `lzCompose` consumes it with `ComposeRejected` (dirty receiver
    ///        word) or releases it via the vault-absent fallback (dirty vault word). Frames shorter than the 76-byte
    ///        compose header (`message.length < 76`) are also rejected with this error, by the header-integrity
    ///        guard — `lzCompose`'s own `message.length >= 76` check, and `verifySettle`'s identical guard on the
    ///        release path — before any codec slice can run; the inner length check above is the inner-schema guard
    ///        only.
    ///      - `settlePendingCompose` (the release path) only needs the beneficiary and always pushes via
    ///        `_transferOut`, never touching `yieldVault`, so it accepts any composeMsg of at least one 32-byte word
    ///        and reads only the first word as `receiver`, discarding trailing bytes. This lets the beneficiary
    ///        recover a self-stranded malformed (non-{64,256} but >=32 byte) payload rather than trap it permanently.
    ///        Releasing a stuck delegation frame therefore settles the tokens only: the delegation segment never runs,
    ///        so no `delegateBySig` is submitted and the signer's nonce is not consumed. The authorization stays
    ///        reusable, which is safe for the same (signer, delegatee) pair but means a settled delegation frame is
    ///        not the one-shot form of that signature.
    ///      Remaining revert cases on the release path: a frame shorter than the 76-byte compose header (rejected by
    ///      `verifySettle`'s header-integrity guard before the 32-byte check), composeMsg shorter than 32 bytes (no
    ///      receiver word to read), or a receiver word whose high 96 bits are non-zero (would truncate into a forged
    ///      address). A zero
    ///      receiver never reaches this error: it passes the shape check and falls through to `NotBeneficiary`, whose
    ///      `msg.sender == address(0)` test is permanently unsatisfiable.

    /// @notice Emitted when `removeGasDust` sweeps the full native balance to `receiver`.
    event RemoveGasDust(address indexed receiver, uint256 dust);

    /// @notice Sweeps native gas dust (e.g. LayerZero compose nativeDrop) to the receiver.
    /// @dev Owner-only counterpart to `MemeverseLauncherUpgradeable.removeGasDust` and
    ///      `MemeverseRegistrationCenterUpgradeable.removeGasDust` and
    ///      `YieldDispatcherUpgradeable.removeGasDust`; transfers the full native balance.
    /// @param receiver Recipient of the swept dust.
    function removeGasDust(address receiver) external;

    /// @notice Settles a stuck staking compose payload to the beneficiary encoded in `message` when `lzCompose` never ran.
    /// @dev Only the beneficiary (`msg.sender ==` the receiver read from `message`) may call, which blocks a third
    ///      party from front-running the settle before `lzCompose` runs; the beneficiary is bound to `message` via the
    ///      endpoint's `composeQueue` hash proof (immutable). Proves delivery against the endpoint's public
    ///      `composeQueue` mapping (three-state queue semantics: see `OFTComposeSettleVerify`'s dev note), which is the
    ///      canonical record of whether a compose was delivered and still pending.
    ///      The receiver here is the original staker (an EOA or a contract able to self-initiate this settle call — a
    ///      contract receiver without any callable path cannot satisfy the `msg.sender == receiver` check), released
    ///      via direct push since there is no separate accounting step (unlike a pull-based yield-vault release path).
    ///      Shape asymmetry with `lzCompose`: see `MalformedComposeMsg` above (authoritative).
    /// @param memecoin Bridged memecoin address that owns the compose payload.
    /// @param guid Compose guid used for replay protection.
    /// @param message Encoded compose payload proving the beneficiary and amount via the endpoint's composeQueue hash.
    /// @return amount Released memecoin amount in local decimals.
    function settlePendingCompose(address memecoin, bytes32 guid, bytes calldata message)
        external
        returns (uint256 amount);
}
