// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/**
 * @title Memeverse Omnichain Registrar Interface
 */
interface IMemeverseRegistrarOmnichain {
    struct RegistrationGasLimit {
        uint80 baseRegistrationGasLimit;
        uint80 localRegistrationGasLimit;
        uint80 omnichainRegistrationGasLimit;
    }

    /// @notice Updates the LayerZero gas schedule used for omnichain registrations.
    /// @dev Expected to be restricted by the implementation's ownership checks.
    /// @param registrationGasLimit New gas schedule for the center-chain registration receive path.
    function setRegistrationGasLimit(RegistrationGasLimit calldata registrationGasLimit) external;

    error InsufficientLzFee();

    event SetRegistrationGasLimit(RegistrationGasLimit registrationGasLimit);

    /// @notice Emitted when an inbound replication message fails on this spoke and is absorbed instead of
    ///         reverting.
    /// @dev Event-only absorb, the spoke counterpart of the hub's refundable `RegistrationFailed`: the
    ///      replication fan-out carries no native value, so there is nothing to refund. Emitted only for
    ///      deterministic, non-retryable failures; transient failures on the spoke's retryable allow-list
    ///      rethrow verbatim instead so the packet stays in LayerZero's retry loop.
    /// @param guid LayerZero guid of the failed inbound replication message.
    /// @param reason Raw revert data of the failed registration execution.
    /// @param symbol Symbol of the failed replication, decoded from the inbound param.
    event MemeverseReplicationFailed(bytes32 indexed guid, bytes reason, string symbol);
}
