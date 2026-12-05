// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {ICrossChainSendErrors} from "../../common/types/ICrossChainSendErrors.sol";

/**
 * @title Memeverse Omnichain Interoperation Interface
 */
interface IMemeverseOmnichainInteroperation is ICrossChainSendErrors {
    /// @notice Quotes the LayerZero fee required to stake a memecoin on the governance chain.
    /// @dev Returns zero when the memecoin already belongs to the local governance chain.
    /// @param memecoin Memecoin address to stake.
    /// @param receiver Final staking beneficiary on the governance chain.
    /// @param amount Token amount to stake.
    /// @return lzFee Native LayerZero fee required for the remote staking path.
    function quoteMemecoinStaking(address memecoin, address receiver, uint256 amount)
        external
        view
        returns (uint256 lzFee);

    /// @notice Stakes memecoin either locally or through the omnichain staker.
    /// @dev Local paths require `msg.value == 0`; remote paths require the exact quoted LayerZero fee.
    /// @param memecoin Memecoin address to stake.
    /// @param receiver Final staking beneficiary.
    /// @param amount Token amount to stake.
    function memecoinStaking(address memecoin, address receiver, uint256 amount) external payable;

    /// @notice Quotes the LayerZero fee required to stake a memecoin remotely WITH a signed governance delegation.
    /// @dev Prices the actual sendable payload: the 256-byte delegation frame with zeroed delegation words (the fee
    ///      depends on payload size and compose options, not on word values), using the delegation compose gas budget.
    ///      Reverts `DelegationRequiresRemoteRoute` when the memecoin's route is the local governance chain —
    ///      unlike `quoteMemecoinStaking`, which returns zero for that case (delegation only exists on the remote
    ///      path, so quoting a locally executable call would price a send that can never be initiated).
    /// @param memecoin Memecoin address to stake.
    /// @param receiver Final staking beneficiary on the governance chain.
    /// @param amount Token amount to stake.
    /// @return lzFee Native LayerZero fee required for the remote delegated staking path.
    function quoteMemecoinStakingWithDelegation(address memecoin, address receiver, uint256 amount)
        external
        view
        returns (uint256 lzFee);

    /// @notice Stakes memecoin remotely and attaches a signed governance delegation executed by the staker after the
    ///         vault deposit lands on the governance chain.
    /// @dev Remote-only entry with the exact-fee and refund semantics of `memecoinStaking`; the signature must be the
    ///      65-byte `r[0:32] || s[32:64] || v[64]` of the receiver's EIP-712 `Delegation(address,uint256,uint256)`
    ///      authorization against
    ///      the yield vault's domain. Fail-fast checks (signature length, v range, expiry, remote route, non-zero
    ///      delivery) all run before any token moves. Delegation itself is fail-soft on the governance chain: a
    ///      failing delegation never reverts the staked deposit there.
    /// @param memecoin Memecoin address to stake.
    /// @param receiver Final staking beneficiary, and the required signature signer.
    /// @param amount Token amount to stake.
    /// @param delegatee Governance address receiving the vault voting power.
    /// @param nonce Expected signer nonce in the vault (shared with its permit nonce space).
    /// @param expiry Signature expiration timestamp (must be strictly in the future at call time).
    /// @param signature 65-byte (r, s, v) signature by `receiver` over the vault's Delegation struct.
    function memecoinStakingWithDelegation(
        address memecoin,
        address receiver,
        uint256 amount,
        address delegatee,
        uint256 nonce,
        uint256 expiry,
        bytes calldata signature
    ) external payable;

    /// @notice Updates the delegation compose gas budget used by `memecoinStakingWithDelegation` sends.
    /// @dev Expected to be restricted by the implementation's ownership checks. Only `> 0` is validated, so two
    ///      failure regimes exist. A budget that covers the compose body but starves only the bounded delegation call
    ///      is fail-soft: the deposit still settles and the gap is reported via
    ///      `OmnichainMemecoinDelegationFailed`. A budget below what the compose body itself needs OOGs the whole
    ///      callback at the executor — nothing settles and the endpoint queue pins, the same regime as a too-low
    ///      `omnichainStakingGasLimit` above.
    /// @param omnichainStakingDelegationGasLimit Gas allocated to the compose staking callback's delegation segment.
    function setDelegationGasLimit(uint128 omnichainStakingDelegationGasLimit) external;

    /// @notice Updates the gas limits used by remote staking sends.
    /// @dev Expected to be restricted by the implementation's ownership checks. Only `> 0` is validated: a
    ///      `oftReceiveGasLimit` below the destination execution budget stalls the message (executor delivery always
    ///      runs out of gas; no protocol-internal settle for the receive side — recovery is a permissionless
    ///      `EndpointV2.lzReceive` re-delivery on the destination chain); a too-low `omnichainStakingGasLimit` is
    ///      recoverable via `settlePendingCompose` (bare-token release).
    /// @param oftReceiveGasLimit Gas allocated to the governance-chain OFT receive hook.
    /// @param omnichainStakingGasLimit Gas allocated to the compose staking callback.
    function setGasLimits(uint128 oftReceiveGasLimit, uint128 omnichainStakingGasLimit) external;

    event SetGasLimits(uint128 oftReceiveGasLimit, uint128 omnichainStakingGasLimit);

    /// @notice Emitted after the owner updates the delegation compose gas budget.
    /// @param omnichainStakingDelegationGasLimit New delegation compose gas budget.
    event SetDelegationGasLimit(uint128 omnichainStakingDelegationGasLimit);

    /// @notice Emitted for a remote-path staking send, with the OFT-truncated amounts.
    /// @dev For a non-exact-multiple `amount`, the OFT send burns only `amountSentLD` (truncated to the shared-decimal
    ///      rate) and the un-burnt `remainder` (`amount - amountSentLD`) is refunded to `sender` in the same
    ///      transaction, so `amountSentLD + remainder == amount`. `remainder` is zero for exact multiples.
    /// @param guid LayerZero send guid.
    /// @param sender Caller of `memecoinStaking`.
    /// @param receiver Final staking beneficiary on the governance chain.
    /// @param memecoin Memecoin staked.
    /// @param amount Original input amount requested by the caller.
    /// @param amountSentLD Amount actually burned/staked after OFT truncation.
    /// @param remainder Un-burnt remainder refunded to `sender` in the same transaction.
    event OmnichainMemecoinStaking(
        bytes32 indexed guid,
        address indexed sender,
        address receiver,
        address indexed memecoin,
        uint256 amount,
        uint256 amountSentLD,
        uint256 remainder
    );

    error ZeroInput();

    error EmptyYieldVault();

    error InvalidLzFee(uint256 expected, uint256 actual);

    error ZeroAddress();

    /// @dev The attached delegation signature is not the canonical 65-byte (r, s, v) shape.
    error InvalidSignatureLength();

    /// @dev The signature's recovery id is neither 27 nor 28, so no ECDSA signer can be recovered from it.
    error InvalidSignatureV();

    /// @dev The delegation signature is already expired (or expires exactly now) at call time.
    error DelegationExpired();

    /// @dev Delegation staking targets the memecoin's local governance chain; same-chain holders delegate by calling
    ///      the vault's `delegate` directly, so no signed cross-chain delegation send exists to price or initiate.
    error DelegationRequiresRemoteRoute();
}
