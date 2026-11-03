// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.35;

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Origin} from "@layerzerolabs/oapp-evm-upgradeable/contracts/oapp/OAppUpgradeable.sol";
import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {
    ILayerZeroEndpointV2,
    MessagingFee
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import {OutrunOAppUpgradeable} from "../../common/omnichain/oapp/OutrunOAppUpgradeable.sol";
import {IMemeverseLauncher} from "../interfaces/IMemeverseLauncher.sol";
import {IMemeverseRegistrar} from "../interfaces/IMemeverseRegistrar.sol";
import {IMemeverseRegistrationCenter} from "../interfaces/IMemeverseRegistrar.sol";
import {IMemeverseRegistrarOmnichain} from "../interfaces/IMemeverseRegistrarOmnichain.sol";

/**
 * @title Omnichain MemeverseRegistrar for deploying memecoin and registering memeverse (UUPS form)
 * @dev UUPS form of the former constructor-deployed `MemeverseRegistrarOmnichain`: identical business
 *      logic, deployed behind an ERC1967Proxy so spoke-side logic defects and evolutions are repairable
 *      in place. The registrar address is the cross-chain same-address family value consumed by the
 *      center's single `memeverseRegistrar` pointer and the launchers' ACL, so upgrade-in-place (rather
 *      than redeploy-plus-repoint) is what keeps that family stable across logic changes.
 *
 *      Immutable trio (`REGISTRATION_CENTER_EID` / `REGISTRATION_CENTER_CHAINID` /
 *      `MEMEVERSE_LAUNCHER`) is burned into the implementation constructor and shared by every
 *      upgrade, mirroring the center's endpoint handling; `_authorizeUpgrade` guards against drift of
 *      all four constructor-burned values. Owner-only upgrade gate, never-renounceable via the shared
 *      `OutrunOAppUpgradeable` base (repo invariant).
 */
contract MemeverseRegistrarOmnichainUpgradeable layout at erc7201("outrun.storage.MemeverseRegistrarOmnichain")
    is
    IMemeverseRegistrar,
    IMemeverseRegistrarOmnichain,
    OutrunOAppUpgradeable,
    UUPSUpgradeable
{
    using OptionsBuilder for bytes;

    uint32 public immutable REGISTRATION_CENTER_EID;
    uint32 public immutable REGISTRATION_CENTER_CHAINID;
    address public immutable MEMEVERSE_LAUNCHER;

    /// @notice Storage layout for the MemeverseRegistrarOmnichainUpgradeable ERC-7201 namespace.
    ///         Append-only layout — new fields append at the end, never reorder or repack.
    /// @custom:storage-location erc7201:outrun.storage.MemeverseRegistrarOmnichain
    struct OmnichainRegistrarStorage {
        RegistrationGasLimit registrationGasLimit;
    }

    /// @dev Namespaced storage. The header's `layout at erc7201(...)` binds this struct to the
    ///      ERC-7201 base slot of "outrun.storage.MemeverseRegistrarOmnichain".
    OmnichainRegistrarStorage private omnichainRegistrarStorage;

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @notice This is the UUPS implementation contract. Do not call directly.
    ///         Use the proxy contract for all interactions.
    /// @param _lzEndpoint Local LayerZero endpoint, burned into the implementation as an immutable
    ///        shared by every upgrade. A zero endpoint is rejected here as `ZeroInput` — it would
    ///        otherwise only surface at initialize's `endpoint.setDelegate` CALL as an opaque revert.
    /// @param _memeverseLauncher Local memeverse launcher, burned in as an immutable (its address is
    ///        stable per deployment family; launcher logic itself evolves via its own UUPS upgrades).
    /// @param _registrationCenterEid Center-chain LayerZero endpoint id, burned in as an immutable.
    /// @param _registrationCenterChainid Center-chain omnichain id, burned in as an immutable.
    constructor(
        address _lzEndpoint,
        address _memeverseLauncher,
        uint32 _registrationCenterEid,
        uint32 _registrationCenterChainid
    ) OutrunOAppUpgradeable(_lzEndpoint) {
        // Named zero-check on the endpoint, mirroring the center's constructor guard: the OApp base's
        // constructor accepts a zero endpoint silently, so without this clause the mistake would only
        // surface at initialize's `endpoint.setDelegate` CALL with an opaque revert (the endpoint is
        // baked immutably here, initialize can no longer catch it).
        require(
            _lzEndpoint != address(0) && _memeverseLauncher != address(0) && _registrationCenterEid != 0
                && _registrationCenterChainid != 0,
            IMemeverseRegistrationCenter.ZeroInput()
        );
        MEMEVERSE_LAUNCHER = _memeverseLauncher;
        REGISTRATION_CENTER_EID = _registrationCenterEid;
        REGISTRATION_CENTER_CHAINID = _registrationCenterChainid;

        _disableInitializers();
    }

    /// @notice One-time proxy initializer. Binds the owner and performs the endpoint delegate wiring.
    /// @dev `__OApp_init(initialOwner)` also performs `endpoint.setDelegate(initialOwner)` on the
    ///      proxy. The gas schedule starts zeroed and is set immediately post-deploy via the existing
    ///      owner-only `setRegistrationGasLimit` (same flow as the center's `setRegisterGasLimit`).
    /// @param initialOwner Address that becomes the initial owner.
    function initialize(address initialOwner) external initializer {
        require(initialOwner != address(0), IMemeverseRegistrationCenter.ZeroInput());

        __Ownable_init(initialOwner);
        __OApp_init(initialOwner);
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
    /// options for the center-chain execution. `msg.sender` is encoded into the message and becomes the
    /// refundee whenever the center-chain receive path absorbs a failed registration.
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
    function registerMemeverseFromLz(IMemeverseRegistrar.MemeverseParam calldata param) external {
        require(msg.sender == address(this), IMemeverseRegistrationCenter.PermissionDenied());

        _registerMemeverse(param);
    }

    /// @notice Updates the gas schedule used to quote and send registration messages.
    /// @dev Only callable by the owner.
    /// @param _registrationGasLimit New per-hop gas schedule for registrar-to-center registration sends.
    function setRegistrationGasLimit(RegistrationGasLimit calldata _registrationGasLimit) external override onlyOwner {
        omnichainRegistrarStorage.registrationGasLimit = _registrationGasLimit;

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
        IMemeverseRegistrar.MemeverseParam memory param = abi.decode(_message, (IMemeverseRegistrar.MemeverseParam));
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
        RegistrationGasLimit memory _registrationGasLimit = omnichainRegistrarStorage.registrationGasLimit;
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

    /// @dev Registers a memeverse with the local launcher. Inlined from the former
    ///      `MemeverseRegistrarAbstract` (whose constructor chain bakes a non-upgradeable `Ownable`
    ///      owner into storage that a proxy never sees); `MemeverseRegistrarAtLocal` keeps using the
    ///      abstract, so the two leaf shapes no longer share a base contract.
    function _registerMemeverse(IMemeverseRegistrar.MemeverseParam memory param) internal {
        IMemeverseLauncher(MEMEVERSE_LAUNCHER)
            .registerMemeverse(
                param.name,
                param.symbol,
                param.uniqueId,
                param.endTime,
                param.unlockTime,
                param.omnichainIds,
                param.uAsset,
                param.flashGenesis
            );
        IMemeverseLauncher(MEMEVERSE_LAUNCHER).setExternalInfo(param.uniqueId, param.uri, param.desc, param.communities);
    }

    /// @notice Reads a UUPS upgrade target's constructor-burned immutable trio in one external frame.
    /// @dev Probe face for `_authorizeUpgrade`: Solidity try/catch observes the reverts of a single
    ///      external call, and all three getter reads must collapse into one catch, so they are wrapped
    ///      in this self-callable reader (same external-frame reasoning as `registerMemeverseFromLz`).
    ///      Side-effect free — reads only the target's public getters.
    /// @param newImplementation Upgrade target whose burned immutable trio is probed.
    /// @return probedLauncher Target's launcher immutable.
    /// @return probedCenterEid Target's center eid immutable.
    /// @return probedCenterChainid Target's center chain id immutable.
    function readUpgradeTargetImmutables(address newImplementation)
        external
        view
        returns (address probedLauncher, uint32 probedCenterEid, uint32 probedCenterChainid)
    {
        probedLauncher = MemeverseRegistrarOmnichainUpgradeable(newImplementation).MEMEVERSE_LAUNCHER();
        probedCenterEid = MemeverseRegistrarOmnichainUpgradeable(newImplementation).REGISTRATION_CENTER_EID();
        probedCenterChainid = MemeverseRegistrarOmnichainUpgradeable(newImplementation).REGISTRATION_CENTER_CHAINID();
    }

    /// @inheritdoc UUPSUpgradeable
    /// @dev UUPS upgrade gate, restricted to the owner. Guards against constructor-burned immutable
    ///      drift across the four values every upgrade shares: a new implementation built with a
    ///      different endpoint / launcher / center eid / center chain id would silently re-point the
    ///      registrar at a different center or launcher, so each is compared against this
    ///      implementation's own immutables (public getters read them cross-contract, the immutable
    ///      trio through one `readUpgradeTargetImmutables` external frame so an unreadable target —
    ///      any getter missing or reverting — folds into the named `UpgradeImmutablesUnreadable`
    ///      instead of a bare revert). These are operational guardrails against honest construction
    ///      mistakes, not security boundaries — a malicious owner could ship a fake getter; the
    ///      upgrade is rejected fail-closed either way, only the error label differs (same probe
    ///      semantics as the center's `_authorizeUpgrade`).
    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        if (newImplementation.code.length == 0) {
            revert IMemeverseRegistrationCenter.UpgradeTargetCodeNotReady(newImplementation);
        }
        try IOAppCore(newImplementation).endpoint() returns (ILayerZeroEndpointV2 newEndpoint) {
            if (address(newEndpoint) != address(endpoint)) {
                revert IMemeverseRegistrationCenter.UpgradeEndpointMismatch(address(endpoint), address(newEndpoint));
            }
        } catch {
            revert IMemeverseRegistrationCenter.UpgradeEndpointUnreadable(newImplementation);
        }
        try this.readUpgradeTargetImmutables(newImplementation) returns (
            address probedLauncher, uint32 probedCenterEid, uint32 probedCenterChainid
        ) {
            if (probedLauncher != MEMEVERSE_LAUNCHER) {
                revert UpgradeLauncherMismatch(MEMEVERSE_LAUNCHER);
            }
            if (probedCenterEid != REGISTRATION_CENTER_EID) {
                revert UpgradeCenterEidMismatch(REGISTRATION_CENTER_EID);
            }
            if (probedCenterChainid != REGISTRATION_CENTER_CHAINID) {
                revert UpgradeCenterChainIdMismatch(REGISTRATION_CENTER_CHAINID);
            }
        } catch {
            // The target has code but any of the three immutable getters is missing or reverts —
            // fold that failure class into the named `UpgradeImmutablesUnreadable` (same class as the
            // endpoint probe's `UpgradeEndpointUnreadable` above), never a bare revert.
            revert UpgradeImmutablesUnreadable(newImplementation);
        }
    }

    /// @notice Reverts when a UUPS upgrade target was built with a different launcher immutable.
    error UpgradeLauncherMismatch(address expected);

    /// @notice Reverts when a UUPS upgrade target was built with a different center eid immutable.
    error UpgradeCenterEidMismatch(uint32 expected);

    /// @notice Reverts when a UUPS upgrade target was built with a different center chain id immutable.
    error UpgradeCenterChainIdMismatch(uint32 expected);

    /// @notice Reverts when a UUPS upgrade target's immutable getters cannot be read.
    /// @dev The target has code but any of the three immutable getters (`MEMEVERSE_LAUNCHER` /
    ///      `REGISTRATION_CENTER_EID` / `REGISTRATION_CENTER_CHAINID`) is missing or reverts; the
    ///      probe folds that class into this named failure — same class as the endpoint probe's
    ///      `UpgradeEndpointUnreadable`.
    error UpgradeImmutablesUnreadable(address newImplementation);

    // --- View functions (replacing auto-generated public getters) ---

    /// @notice Current per-hop gas schedule for registrar-to-center registration sends.
    /// @dev Returns the flattened triple, byte-identical to the former public-state-var getter's ABI.
    /// @return baseRegistrationGasLimit Base receive gas for the center-bound send.
    /// @return localRegistrationGasLimit Added when the target set includes the center chain.
    /// @return omnichainRegistrationGasLimit Added per non-center target.
    function registrationGasLimit()
        external
        view
        returns (
            uint80 baseRegistrationGasLimit,
            uint80 localRegistrationGasLimit,
            uint80 omnichainRegistrationGasLimit
        )
    {
        RegistrationGasLimit memory schedule = omnichainRegistrarStorage.registrationGasLimit;
        return
            (
                schedule.baseRegistrationGasLimit,
                schedule.localRegistrationGasLimit,
                schedule.omnichainRegistrationGasLimit
            );
    }
}
