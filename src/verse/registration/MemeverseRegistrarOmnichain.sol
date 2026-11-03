// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {OApp, Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {MessagingFee} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import {MemeverseRegistrarAbstract} from "./MemeverseRegistrarAbstract.sol";
import {NeverRenounceable} from "../../common/access/NeverRenounceable.sol";
import {IMemeverseLauncher} from "../interfaces/IMemeverseLauncher.sol";
import {IMemeverseRegistrationCenter} from "../interfaces/IMemeverseRegistrar.sol";
import {IMemeverseRegistrarOmnichain} from "../interfaces/IMemeverseRegistrarOmnichain.sol";

/**
 * @title Omnichain MemeverseRegistrar for deploying memecoin and registering memeverse
 */
contract MemeverseRegistrarOmnichain is IMemeverseRegistrarOmnichain, MemeverseRegistrarAbstract, OApp {
    using OptionsBuilder for bytes;

    uint32 public immutable REGISTRATION_CENTER_EID;
    uint32 public immutable REGISTRATION_CENTER_CHAINID;

    RegistrationGasLimit public registrationGasLimit;

    constructor(
        address _owner,
        address _localEndpoint,
        address _memeverseLauncher,
        uint32 _registrationCenterEid,
        uint32 _registrationCenterChainid,
        uint80 _baseRegistrationGasLimit,
        uint80 _localRegistrationGasLimit,
        uint80 _omnichainRegistrationGasLimit
    ) MemeverseRegistrarAbstract(_owner, _memeverseLauncher) OApp(_localEndpoint, _owner) {
        REGISTRATION_CENTER_EID = _registrationCenterEid;
        REGISTRATION_CENTER_CHAINID = _registrationCenterChainid;

        registrationGasLimit = RegistrationGasLimit({
            baseRegistrationGasLimit: _baseRegistrationGasLimit,
            localRegistrationGasLimit: _localRegistrationGasLimit,
            omnichainRegistrationGasLimit: _omnichainRegistrationGasLimit
        });
    }

    /// @notice Ownership renunciation is permanently disabled.
    /// @dev Shared-`Ownable` diamond: one path `MemeverseRegistrarAbstract` -> `NeverRenounceable`,
    ///      the other `OApp` -> `OAppCore` -> `Ownable`, so Solidity forces this leaf-level
    ///      merge-override. It reverts with the single `OwnershipRenounceDisabled` error declared
    ///      once in `NeverRenounceable`, not an independent encoding, keeping the repo-wide
    ///      never-renounceable ownership invariant.
    function renounceOwnership() public override(NeverRenounceable, Ownable) {
        revert OwnershipRenounceDisabled();
    }

    /// @notice Quotes the LayerZero fee for sending a registration request to the center chain.
    /// @dev `value` is encoded into the executor receive option so the center-chain receive path can forward native
    /// value when it fans the registration back out to other chains.
    /// @param param Registration request to send to the center chain.
    /// @param value Native-drop value encoded into the center-chain receive options.
    /// @return lzFee Native LayerZero fee for the registrar-to-center send.
    function quoteRegister(IMemeverseRegistrationCenter.RegistrationParam calldata param, uint128 value)
        external
        view
        override
        returns (uint256 lzFee)
    {
        (,, lzFee) = _registrationGasOptions(param, value);
    }

    /// @notice Sends a registration request from a remote chain to the center chain.
    /// @dev The supplied `value` must match the value used during quoting because it is part of the LayerZero receive
    ///      options for the center-chain execution. `msg.sender` is encoded into the message and becomes the
    ///      refundee whenever the center-chain receive path absorbs a failed registration.
    /// @param param Registration request to send.
    /// @param value Native-drop value encoded into the center-chain receive options.
    function registerAtCenter(IMemeverseRegistrationCenter.RegistrationParam calldata param, uint128 value)
        external
        payable
        override
    {
        (bytes memory message, bytes memory options, uint256 lzFee) = _registrationGasOptions(param, value);
        require(msg.value >= lzFee, InsufficientLzFee());

        _lzSend(
            REGISTRATION_CENTER_EID, message, options, MessagingFee({nativeFee: msg.value, lzTokenFee: 0}), msg.sender
        );
    }

    /// @notice Registers the memeverse carried by an inbound replication message.
    /// @dev Only the registrar itself may call this (`lzSend`-style onlySelf convention): the external
    ///      self-call framing is what lets `_lzReceive`'s try/catch observe execution failures, and it
    ///      also guarantees a revert rolls back every partial write `_registerMemeverse` made before
    ///      failing.
    /// @param param Inbound replication payload decoded from the LayerZero message.
    function registerMemeverseFromLz(MemeverseParam calldata param) external {
        require(msg.sender == address(this), IMemeverseRegistrationCenter.PermissionDenied());

        _registerMemeverse(param);
    }

    /// @notice Updates the gas schedule used to quote and send registration messages.
    /// @dev Only callable by the owner.
    /// @param _registrationGasLimit New per-hop gas schedule for registrar-to-center registration sends.
    function setRegistrationGasLimit(RegistrationGasLimit calldata _registrationGasLimit) external override onlyOwner {
        registrationGasLimit = _registrationGasLimit;

        emit SetRegistrationGasLimit(_registrationGasLimit);
    }

    /// @dev Inbound replication handling runs behind an external self-call so execution failures are
    ///      catchable: an external frame is the only call shape whose reverts Solidity try/catch can
    ///      observe, and the framing also guarantees a revert rolls back every partial write
    ///      `_registerMemeverse` made before failing. Failure routing mirrors the center's receive path,
    ///      minus the value pipe (the replication fan-out carries no native value, so absorption is
    ///      event-only): a reason with no readable selector (< 4 bytes) or a spoke-retryable selector
    ///      rethrows byte-identically (assembly passthrough of the raw revert data) so the packet stays
    ///      in LayerZero's retry loop; every other failure is deterministic, so absorbing it as a
    ///      `MemeverseReplicationFailed` event avoids burning retry gas forever on a doomed packet.
    function _lzReceive(
        Origin calldata,
        /*_origin*/
        bytes32 _guid,
        bytes calldata _message,
        address,
        /*_executor*/
        bytes calldata /*_extraData*/
    )
        internal
        virtual
        override
    {
        MemeverseParam memory param = abi.decode(_message, (MemeverseParam));
        try this.registerMemeverseFromLz(param) {
        // Success: semantics identical to the former direct `_registerMemeverse(param)` call.
        }
        catch (bytes memory reason) {
            if (reason.length < 4 || _isRetryableSpoke(bytes4(reason))) {
                assembly {
                    revert(add(reason, 32), mload(reason))
                }
            }
            emit MemeverseReplicationFailed(_guid, reason, param.symbol);
        }
    }

    /// @dev Selector allow-list of spoke-side replication failures worth a LayerZero retry: transient or
    ///      operator-fixable conditions (launcher paused, launch implementation unset, permission
    ///      misconfiguration, zero-valued config input, omnichain id pending registry wiring) —
    ///      re-delivering the same packet after the fix succeeds. Every other named error, including the
    ///      stale-delivery `RegistrationExpired`, is deterministic and absorbed by `_lzReceive`'s
    ///      event-only default instead (unlike the center's list: `InsufficientLzFee` is absent because
    ///      the spoke receive path pays no LayerZero fee, while `InvalidOmnichainId` rethrows here
    ///      because a missing registry entry is operator-fixable). Routing reads the selector only;
    ///      error arguments never influence the decision. Same-name errors across interfaces share one
    ///      selector, so the routing is per-name regardless of the declaring interface: `EnforcedPause`
    ///      is declared on the launcher's OZ pausing base (`PausableUpgradeable`), `LaunchImplNotSet`,
    ///      `ZeroInput` and `InvalidOmnichainId` on `IMemeverseLauncher`, and `PermissionDenied` on the
    ///      registration-center interface.
    function _isRetryableSpoke(bytes4 errorSelector) internal pure returns (bool) {
        return errorSelector == PausableUpgradeable.EnforcedPause.selector
            || errorSelector == IMemeverseLauncher.LaunchImplNotSet.selector
            || errorSelector == IMemeverseRegistrationCenter.PermissionDenied.selector
            || errorSelector == IMemeverseLauncher.ZeroInput.selector
            || errorSelector == IMemeverseLauncher.InvalidOmnichainId.selector;
    }

    /// @dev Builds the registrar-to-center message/options and quotes the native LayerZero fee. Single source
    ///      shared by `quoteRegister` (pre-quote) and `registerAtCenter` (execute) so the fee told to the caller
    ///      and the fee enforced at send always derive from one definition. `value` is the native-drop amount
    ///      encoded into the receive options; `msg.value` (used by the caller to fund the send) is handled by
    ///      `registerAtCenter`, not here.
    function _registrationGasOptions(IMemeverseRegistrationCenter.RegistrationParam calldata param, uint128 value)
        private
        view
        returns (bytes memory message, bytes memory options, uint256 lzFee)
    {
        // Sender-wrapped wire format, matching the center's `abi.decode(message, (address,
        // RegistrationParam))`: the remote sender is not recoverable from the LayerZero origin (that
        // word is the registrar itself), so the payer travels in the message to be refundable there.
        // Because both callers reach this line, `msg.sender` is the quoting user in `quoteRegister`'s
        // view context and the sender in `registerAtCenter`, so quote and send build one message.
        message = abi.encode(msg.sender, param);
        uint256 length = param.omnichainIds.length;
        RegistrationGasLimit memory _registrationGasLimit = registrationGasLimit;
        uint80 gasLimit = _registrationGasLimit.baseRegistrationGasLimit;
        for (uint256 i = 0; i < length;) {
            if (param.omnichainIds[i] == REGISTRATION_CENTER_CHAINID) {
                gasLimit += _registrationGasLimit.localRegistrationGasLimit;
            } else {
                gasLimit += _registrationGasLimit.omnichainRegistrationGasLimit;
            }
            unchecked {
                ++i;
            }
        }

        options = OptionsBuilder.newOptions().addExecutorLzReceiveOption(gasLimit, value);
        lzFee = _quote(REGISTRATION_CENTER_EID, message, options, false).nativeFee;
    }
}
