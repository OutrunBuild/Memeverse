// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {
    MessagingFee,
    MessagingParams,
    MessagingReceipt
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";

import {
    MemeverseRegistrationCenterUpgradeable
} from "../../../src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol";
import {IMemeverseRegistrar} from "../../../src/verse/interfaces/IMemeverseRegistrar.sol";
import {IMemeverseRegistrationCenter} from "../../../src/verse/interfaces/IMemeverseRegistrationCenter.sol";
import {IMemeverseRegistrarAtLocal} from "../../../src/verse/interfaces/IMemeverseRegistrarAtLocal.sol";
import {IMemeverseLauncher} from "../../../src/verse/interfaces/IMemeverseLauncher.sol";
import {ICrossChainSendErrors} from "../../../src/common/types/ICrossChainSendErrors.sol";
import {LzEndpointRegistry} from "../../../src/common/omnichain/LzEndpointRegistry.sol";
import {ILzEndpointRegistry} from "../../../src/common/omnichain/interfaces/ILzEndpointRegistry.sol";
import {OutrunOAppUpgradeable} from "../../../src/common/omnichain/oapp/OutrunOAppUpgradeable.sol";
import {
    MemeverseRegistrationCenterUpgradeableV2
} from "../../mocks/upgrade/MemeverseRegistrationCenterUpgradeableV2.sol";

contract MockCenterEndpoint {
    bool public quoteBlocked;
    bool public sendBlocked;
    /// @dev Keyed by the calling OApp, mirroring EndpointV2's own `delegates(address)` mapping, so tests can
    ///      prove which address the endpoint saw as the caller of `setDelegate`.
    mapping(address oapp => address delegate) public delegates;
    uint256 public quotedNativeFee;
    uint256 public actualNativeFee;
    address public lastRefundAddress;
    uint256 public lastSendValue;
    uint256 public lastRefundedNative;
    uint32 public lastDstEid;
    bytes32 public lastReceiver;
    bytes public lastMessage;
    bytes public lastOptions;
    bool public lastPayInLzToken;
    bytes32 public sendGuid = bytes32("guid");
    uint64 public sendNonce = 7;

    /// @notice Set delegate.
    /// @param delegate_ See implementation.
    function setDelegate(address delegate_) external {
        delegates[msg.sender] = delegate_;
    }

    /// @notice Lz token.
    /// @return See implementation.
    function lzToken() external pure returns (address) {
        return address(0);
    }

    /// @notice Set quoted native fee.
    /// @param fee See implementation.
    function setQuotedNativeFee(uint256 fee) external {
        quotedNativeFee = fee;
    }

    /// @notice Set actual native fee.
    /// @param fee See implementation.
    function setActualNativeFee(uint256 fee) external {
        actualNativeFee = fee;
    }

    /// @notice Block or unblock quote calls.
    /// @param blocked See implementation.
    function setQuoteBlocked(bool blocked) external {
        quoteBlocked = blocked;
    }

    /// @notice Block or unblock send calls.
    /// @param blocked See implementation.
    function setSendBlocked(bool blocked) external {
        sendBlocked = blocked;
    }

    /// @notice Quote.
    /// @param params See implementation.
    /// @param sender See implementation.
    /// @return fee See implementation.
    function quote(MessagingParams calldata params, address sender) external view returns (MessagingFee memory fee) {
        params;
        sender;
        require(!quoteBlocked, "quote blocked");
        fee = MessagingFee({nativeFee: quotedNativeFee, lzTokenFee: 0});
    }

    /// @notice Send.
    /// @param params See implementation.
    /// @param refundAddress See implementation.
    /// @return receipt See implementation.
    function send(MessagingParams calldata params, address refundAddress)
        external
        payable
        returns (MessagingReceipt memory receipt)
    {
        require(!sendBlocked, "send blocked");
        lastDstEid = params.dstEid;
        lastReceiver = params.receiver;
        lastMessage = params.message;
        lastOptions = params.options;
        lastPayInLzToken = params.payInLzToken;
        lastRefundAddress = refundAddress;
        lastSendValue = msg.value;
        uint256 retainedNativeFee = actualNativeFee == 0 ? quotedNativeFee : actualNativeFee;
        if (msg.value > retainedNativeFee) {
            lastRefundedNative = msg.value - retainedNativeFee;
            (bool success,) = payable(refundAddress).call{value: lastRefundedNative}("");
            require(success, "refund failed");
        } else {
            lastRefundedNative = 0;
        }
        receipt = MessagingReceipt({
            guid: sendGuid, nonce: sendNonce, fee: MessagingFee({nativeFee: quotedNativeFee, lzTokenFee: 0})
        });
    }
}

contract MockCenterRegistrar {
    uint256 public lastUniqueId;
    address public lastUAsset;
    bool public lastFlashGenesis;
    uint64 public lastEndTime;
    uint64 public lastUnlockTime;
    string public lastName;
    string public lastSymbol;
    /// @dev Raw revert data armed for `localRegistration` (applies only while `localRegistrationReverts`
    ///      is true, so a bare empty-payload revert() can be armed without colliding with "not armed").
    bool public localRegistrationReverts;
    bytes public localRegistrationRevertData;

    /// @notice Arm or disarm a raw revert inside local registration.
    /// @dev Lets tests surface any downstream error selector (launcher pause/config errors, bare
    ///      revert(), Panic payloads) through the registration fan-out, the way a real registrar
    ///      bubbles launcher-side failures back into the center's execution call.
    /// @param revertData Raw revert bytes to surface (may be empty — a bare revert()).
    /// @param enabled Whether the injection is active.
    function setLocalRegistrationRevertData(bytes memory revertData, bool enabled) external {
        localRegistrationReverts = enabled;
        localRegistrationRevertData = revertData;
    }

    /// @notice Local registration.
    /// @param param See implementation.
    function localRegistration(IMemeverseRegistrar.MemeverseParam calldata param) external {
        if (localRegistrationReverts) {
            bytes memory revertData = localRegistrationRevertData;
            assembly {
                revert(add(revertData, 32), mload(revertData))
            }
        }
        lastUniqueId = param.uniqueId;
        lastUAsset = param.uAsset;
        lastFlashGenesis = param.flashGenesis;
        lastEndTime = param.endTime;
        lastUnlockTime = param.unlockTime;
        lastName = param.name;
        lastSymbol = param.symbol;
    }
}

/// @notice Upgrade-target shell that deploys with code but exposes no `endpoint()` getter.
/// @dev The center's `_authorizeUpgrade` probes targets through `IOAppCore.endpoint()`; with no matching
///      selector and no fallback the probe call reverts into the probe's catch branch.
contract EndpointGetterMissingShell {
    /// @notice Unrelated placeholder whose only job is to give the shell deployed code.
    /// @return Fixed marker value.
    function marker() external pure returns (uint256) {
        return 1;
    }
}

/// @notice Upgrade-target shell whose `endpoint()` getter exists but always reverts.
contract EndpointGetterRevertingShell {
    error GetterReverted();

    /// @notice Getter-shaped probe target that fails on demand.
    function endpoint() external view {
        revert GetterReverted();
    }
}

/// @notice Upgrade-target shell whose `endpoint()` getter succeeds but returns empty returndata.
contract EndpointGetterEmptyReturnShell {
    /// @notice Getter-shaped probe target returning zero bytes of returndata.
    /// @dev A plain view function must return a declared value, so `return(0, 0)` in assembly is the only
    ///      way to make the STATICCALL succeed while returning nothing decodable into an address.
    function endpoint() external view {
        assembly {
            return(0, 0)
        }
    }
}

contract MemeverseRegistrationCenterTest is Test {
    using OptionsBuilder for bytes;

    address internal constant OWNER = address(0xABCD);
    // Source-chain user encoded as the leading word of the sender-wrapped registration message
    // (`abi.encode(sender, param)`); the hub's decode recovers it from word0's low 20 bytes to route refunds.
    address internal constant REMOTE_SENDER = address(0xFEED);
    uint32 internal constant REMOTE_CHAIN_ID = 202;
    uint32 internal constant REMOTE_EID = 302;
    uint32 internal constant SOURCE_EID = 401;
    // Local mock-path regression ceiling for the max-size registration: ceil(measured 3,472,222 x 1.15)
    // rounded up to the next 0.1M step. It deliberately sits above the deploy script's initial
    // `setRegisterGasLimit(2_000_000)` fan-out spoke-receive budget (set at the hub) because the 31-id
    // vector drives 30 mock remote sends (~78K gas each) that only exist on this local fan-out path;
    // see testMaxSizeRegistrationGasBudget.
    uint256 internal constant REGISTRATION_GAS_BUDGET = 4_000_000;

    MockCenterEndpoint internal endpoint;
    MockCenterRegistrar internal registrar;
    LzEndpointRegistry internal registry;
    MemeverseRegistrationCenterUpgradeable internal center;

    /// @notice Set up.
    /// @dev UUPS deployment shape: implementation + ERC1967Proxy with initialize in the constructor data,
    ///      mirroring the script's `_deployRegistrationCenter`.
    function setUp() external {
        endpoint = new MockCenterEndpoint();
        registrar = new MockCenterRegistrar();
        registry = new LzEndpointRegistry(OWNER);
        MemeverseRegistrationCenterUpgradeable implementation =
            new MemeverseRegistrationCenterUpgradeable(address(endpoint));
        center = MemeverseRegistrationCenterUpgradeable(
            payable(address(
                    new ERC1967Proxy(
                        address(implementation),
                        abi.encodeCall(
                            MemeverseRegistrationCenterUpgradeable.initialize,
                            (OWNER, address(registrar), address(registry))
                        )
                    )
                ))
        );

        vm.prank(OWNER);
        registry.setLzEndpointIds(_endpointPairs());

        vm.startPrank(OWNER);
        center.setSupportedUAsset(address(0x7777), true);
        center.setDurationDaysRange(1, 10);
        center.setRegisterGasLimit(150);
        center.setPeer(REMOTE_EID, bytes32(uint256(uint160(address(0xBEEF)))));
        center.setPeer(SOURCE_EID, bytes32(uint256(uint160(address(registrar)))));
        vm.stopPrank();
    }

    /// @notice Test config setters and preview registration.
    function testConfigSettersAndPreviewRegistration() external {
        vm.prank(OWNER);
        center.setSupportedUAsset(address(0x8888), true);
        vm.prank(OWNER);
        center.setDurationDaysRange(2, 12);
        vm.prank(OWNER);
        center.setRegisterGasLimit(321);

        assertTrue(center.previewRegistration("NEW"));
        string memory longSymbol = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef";
        assertFalse(center.previewRegistration(longSymbol));
        // An empty symbol always fails `registration`'s length gate (`InvalidLength`), so the preview
        // must not report it as registrable.
        assertFalse(center.previewRegistration(""));
        assertEq(center.minDurationDays(), 2);
        assertEq(center.maxDurationDays(), 12);
        assertEq(center.registerGasLimit(), 321);
    }

    /// @notice Test preview registration returns false while symbol is still locked.
    function testPreviewRegistrationReturnsFalseWhileSymbolIsStillLocked() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();

        center.registration{value: 0.5 ether}(param);

        assertFalse(center.previewRegistration(param.symbol));
    }

    /// @notice Test config setters reject invalid inputs.
    function testConfigSettersRejectInvalidInputs() external {
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        center.setSupportedUAsset(address(0), true);

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidInput.selector);
        center.setDurationDaysRange(0, 1);

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        center.setRegisterGasLimit(0);
    }

    /// @notice Test setRegisterGasLimit rejects values above the uint128 consumption ceiling.
    /// @dev Storage keeps the full uint256, but the LayerZero receive-options builder narrows the stored
    ///      limit to uint128 (`quoteSend` / `_omnichainSend`); a value above `type(uint128).max` would be
    ///      silently truncated there, so the setter must reject it with `InvalidInput`.
    function testSetRegisterGasLimitRejectsValuesAboveUint128() external {
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidInput.selector);
        center.setRegisterGasLimit(2 ** 128);
    }

    /// @notice Test setRegisterGasLimit accepts the exact uint128 ceiling losslessly.
    /// @dev `type(uint128).max` is the largest value whose uint128 narrowing cast in the options builder
    ///      is lossless, so the getter must read back the exact stored value.
    function testSetRegisterGasLimitAcceptsUint128Max() external {
        vm.prank(OWNER);
        center.setRegisterGasLimit(type(uint128).max);

        assertEq(center.registerGasLimit(), type(uint128).max);
    }

    /// @notice Test quote send skips local and quotes remote path.
    function testQuoteSendSkipsLocalAndQuotesRemotePath() external {
        endpoint.setQuotedNativeFee(0.4 ether);
        uint32[] memory omnichainIds = new uint32[](2);
        omnichainIds[0] = uint32(block.chainid);
        omnichainIds[1] = REMOTE_CHAIN_ID;
        bytes memory message = bytes("hello");
        bytes memory expectedOptions =
            OptionsBuilder.newOptions().addExecutorLzReceiveOption(uint128(center.registerGasLimit()), 0);

        vm.expectCall(
            address(endpoint),
            abi.encodeCall(
                MockCenterEndpoint.quote,
                (
                    MessagingParams({
                        dstEid: REMOTE_EID,
                        receiver: bytes32(uint256(uint160(address(0xBEEF)))),
                        message: message,
                        options: expectedOptions,
                        payInLzToken: false
                    }),
                    address(center)
                )
            )
        );

        (uint256 totalFee, uint256[] memory fees, uint32[] memory eids) = center.quoteSend(omnichainIds, message);

        assertEq(totalFee, 0.4 ether);
        assertEq(fees.length, 2);
        assertEq(fees[0], 0);
        assertEq(fees[1], 0.4 ether);
        assertEq(eids[0], 0);
        assertEq(eids[1], REMOTE_EID);
    }

    /// @notice Test quote send returns zero for all local targets.
    function testQuoteSendReturnsZeroForAllLocalTargets() external {
        endpoint.setQuoteBlocked(true);
        uint32[] memory omnichainIds = new uint32[](1);
        omnichainIds[0] = uint32(block.chainid);

        (uint256 totalFee, uint256[] memory fees, uint32[] memory eids) = center.quoteSend(omnichainIds, bytes("hello"));

        assertEq(totalFee, 0);
        assertEq(fees.length, 1);
        assertEq(fees[0], 0);
        assertEq(eids[0], 0);
    }

    /// @notice Test quote send reverts on invalid remote omnichain id.
    function testQuoteSendRevertsOnInvalidRemoteOmnichainId() external {
        uint32[] memory omnichainIds = new uint32[](1);
        omnichainIds[0] = 999;

        vm.expectRevert(abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidOmnichainId.selector, uint32(999)));
        center.quoteSend(omnichainIds, bytes("hello"));
    }

    /// @notice Test registration stores symbol registers local and sends remote.
    function testRegistrationStoresSymbolRegistersLocalAndSendsRemote() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        uint64 expectedEndTime = uint64(block.timestamp + param.durationDays * center.DAY());
        IMemeverseRegistrar.MemeverseParam memory expectedRemoteParam = IMemeverseRegistrar.MemeverseParam({
            name: param.name,
            symbol: param.symbol,
            uri: param.uri,
            desc: param.desc,
            communities: param.communities,
            uniqueId: uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset))),
            endTime: expectedEndTime,
            unlockTime: uint64(expectedEndTime + 365 days),
            omnichainIds: param.omnichainIds,
            uAsset: param.uAsset,
            flashGenesis: param.flashGenesis
        });
        bytes memory expectedOptions =
            OptionsBuilder.newOptions().addExecutorLzReceiveOption(uint128(center.registerGasLimit()), 0);

        vm.expectCall(
            address(endpoint),
            0.5 ether,
            abi.encodeCall(
                MockCenterEndpoint.send,
                (
                    MessagingParams({
                        dstEid: REMOTE_EID,
                        receiver: bytes32(uint256(uint160(address(0xBEEF)))),
                        message: abi.encode(expectedRemoteParam),
                        options: expectedOptions,
                        payInLzToken: false
                    }),
                    address(center)
                )
            )
        );

        center.registration{value: 0.5 ether}(param);

        uint256 expectedUniqueId = uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset)));
        (uint256 uniqueId, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(uniqueId, expectedUniqueId);
        assertEq(endTime, uint64(block.timestamp + param.durationDays * center.DAY()));
        assertEq(nonce, 1);

        assertEq(registrar.lastUniqueId(), expectedUniqueId);
        assertEq(registrar.lastUAsset(), param.uAsset);
        assertEq(registrar.lastFlashGenesis(), param.flashGenesis);
        assertEq(registrar.lastEndTime(), uint64(block.timestamp + param.durationDays * center.DAY()));
        assertEq(registrar.lastUnlockTime(), uint64(block.timestamp + param.durationDays * center.DAY() + 365 days));
        assertEq(endpoint.lastDstEid(), REMOTE_EID);
        assertEq(endpoint.lastRefundAddress(), address(center));
        assertEq(endpoint.lastSendValue(), 0.5 ether);
    }

    /// @notice Test local-only registration never hits remote quote/send paths.
    function testRegistrationSkipsRemoteQuoteAndSendForLocalOnlyTargets() external {
        endpoint.setQuoteBlocked(true);
        endpoint.setSendBlocked(true);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();

        center.registration(param);

        assertEq(registrar.lastUAsset(), param.uAsset);
        assertEq(registrar.lastName(), param.name);
        assertEq(registrar.lastSymbol(), param.symbol);
        assertEq(endpoint.lastDstEid(), 0);
        assertEq(endpoint.lastSendValue(), 0);
        assertEq(address(center).balance, 0);
    }

    /// @notice Test registration accepts native refunds sent back to the center contract.
    /// @dev Confirms remote endpoint refunds no longer revert when the center is the refund target.
    function testRegistrationAcceptsRemoteNativeRefundsAtCenter() external {
        endpoint.setQuotedNativeFee(0.4 ether);
        endpoint.setActualNativeFee(0.35 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();

        center.registration{value: 0.4 ether}(param);

        assertEq(endpoint.lastRefundAddress(), address(center));
        assertEq(endpoint.lastSendValue(), 0.4 ether);
        assertEq(endpoint.lastRefundedNative(), 0.05 ether);
        assertEq(address(center).balance, 0.05 ether);
    }

    /// @notice Test a direct plain-ETH send to the raw implementation reverts and bounces the funds back.
    /// @dev The implementation lives at a deterministic, publicly derivable address with a permanently
    ///      zero owner (`_disableInitializers`), so ETH landing there could never be swept via the
    ///      owner-only `removeGasDust`. The inherited `DelegatecallOnly.onlyDelegatecall` guard makes the
    ///      send revert instead of stranding the ETH.
    function testReceiveRevertsOnDirectPlainSendToTheImplementation() external {
        MemeverseRegistrationCenterUpgradeable implementation =
            new MemeverseRegistrationCenterUpgradeable(address(endpoint));
        vm.deal(address(this), 1 ether);

        (bool ok,) = address(implementation).call{value: 1 ether}("");

        assertFalse(ok);
        assertEq(address(this).balance, 1 ether, "misdirected ETH must bounce back to the sender");
        assertEq(address(implementation).balance, 0);
    }

    /// @notice Test a plain-ETH send to the proxy still lands (the LayerZero refund acceptance path).
    /// @dev Refunds arrive at the proxy as empty-calldata value calls; under the delegatecall
    ///      `address(this)` is the proxy (not the implementation's `_SELF`), so the `onlyDelegatecall`
    ///      guard passes and the refund acceptance pinned by
    ///      `testRegistrationAcceptsRemoteNativeRefundsAtCenter` is preserved.
    function testReceiveAcceptsPlainNativeSendAtTheProxy() external {
        vm.deal(address(this), 1 ether);

        (bool ok,) = address(center).call{value: 1 ether}("");

        assertTrue(ok);
        assertEq(address(center).balance, 1 ether);

        vm.prank(OWNER);
        center.removeGasDust(OWNER);
        assertEq(address(center).balance, 0);
    }

    /// @notice Test registration increments nonce and changes unique id on re-registration.
    function testRegistrationIncrementsNonceAndChangesUniqueIdOnReregistration() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();

        center.registration{value: 0.5 ether}(param);
        (uint256 firstUniqueId, uint64 firstEndTime, uint192 firstNonce) = center.symbolRegistry(param.symbol);

        assertEq(firstUniqueId, uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset))));
        assertEq(firstNonce, 1);

        vm.warp(firstEndTime + 1);
        center.registration{value: 0.5 ether}(param);

        (uint256 secondUniqueId,, uint192 secondNonce) = center.symbolRegistry(param.symbol);
        (uint256 historyUniqueId, uint64 historyEndTime, uint192 historyNonce) =
            center.symbolHistory(param.symbol, firstUniqueId);

        assertEq(secondUniqueId, uint256(keccak256(abi.encodePacked(param.symbol, uint192(2), param.uAsset))));
        assertTrue(secondUniqueId != firstUniqueId);
        assertEq(secondNonce, 2);
        assertEq(historyUniqueId, firstUniqueId);
        assertEq(historyEndTime, firstEndTime);
        assertEq(historyNonce, 1);
    }

    /// @notice Test registration rejects invalid params, then rejects reusing a symbol whose current
    ///         registration has not reached its unlock time yet.
    /// @dev The nonce/unique-id rotation and symbolHistory storage behind the double registration are
    ///      covered by testRegistrationIncrementsNonceAndChangesUniqueIdOnReregistration; here the second
    ///      term only prepares the still-locked state the early-unlock rejection below asserts against.
    function testRegistrationRejectsInvalidParamsAndEarlySymbolUnlock() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();

        param.durationDays = 11;
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidDurationDays.selector);
        center.registration(param);

        param = _registrationParam();
        param.uAsset = address(0x9999);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidUAsset.selector);
        center.registration(param);

        param = _registrationParam();
        param.name = "";
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration(param);

        param = _registrationParam();
        param.symbol = "";
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration(param);

        param = _registrationParam();
        param.uri = "";
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration(param);

        param = _registrationParam();
        param.desc = "";
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration(param);

        param = _registrationParam();
        param.omnichainIds = new uint32[](0);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration(param);

        param = _registrationParam();
        center.registration{value: 0.5 ether}(param);
        (, uint64 firstEndTime,) = center.symbolRegistry(param.symbol);

        vm.warp(firstEndTime + 1);
        center.registration{value: 0.5 ether}(param);

        (, uint64 currentEndTime,) = center.symbolRegistry(param.symbol);
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseRegistrationCenter.SymbolNotUnlock.selector, uint256(currentEndTime))
        );
        center.registration(param);
    }

    /// @notice Test registration rejects oversized uri and communities metadata with `InvalidLength`.
    /// @dev Each revert case exceeds exactly one cap by one unit: uri at 513 bytes (512 + 1),
    ///      communities at 7 entries (6 + 1), and a single community entry at 65 bytes (64 + 1).
    ///      The final input sits exactly at every cap (512B uri, 6 entries of 64B) and must
    ///      register normally, pinning the caps as inclusive bounds.
    function testRegistrationRejectsOversizedUriAndCommunities() external {
        endpoint.setQuotedNativeFee(0.5 ether);

        // uri one byte over the 512-byte cap.
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        param.uri = _stringOfLength(513);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration{value: 0.5 ether}(param);

        // One community entry too many (7 > 6).
        param = _registrationParam();
        param.communities = _communitiesOfLength(7, 64);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration{value: 0.5 ether}(param);

        // A single community entry one byte over the 64-byte per-entry cap.
        param = _registrationParam();
        param.communities = _communitiesOfLength(6, 65);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidLength.selector);
        center.registration{value: 0.5 ether}(param);

        // Boundary input exactly at every cap registers and emits Registration.
        param = _registrationParam();
        param.uri = _stringOfLength(512);
        param.communities = _communitiesOfLength(6, 64);
        uint256 expectedUniqueId = uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset)));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.Registration(expectedUniqueId, param);
        center.registration{value: 0.5 ether}(param);

        (, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(endTime, uint64(block.timestamp + param.durationDays * center.DAY()));
        assertEq(nonce, 1);
    }

    /// @notice Test registration rejects windows that would overflow uint64 when applying the fixed lockup.
    function testRegistrationRevertsWhenFixedUnlockTimeOverflowsUint64() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();

        vm.warp(type(uint64).max - 365 days - center.DAY() + 1);
        vm.expectRevert(IMemeverseRegistrationCenter.InvalidInput.selector);
        center.registration{value: 0.5 ether}(param);
    }

    /// @notice Test registration deduplicates omnichain ids and requires enough fee.
    function testRegistrationDeduplicatesOmnichainIdsAndRequiresEnoughFee() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        param.omnichainIds = new uint32[](3);
        param.omnichainIds[0] = uint32(block.chainid);
        param.omnichainIds[1] = REMOTE_CHAIN_ID;
        param.omnichainIds[2] = REMOTE_CHAIN_ID;

        vm.expectRevert(IMemeverseRegistrationCenter.InsufficientLzFee.selector);
        center.registration(param);

        center.registration{value: 0.5 ether}(param);
        assertEq(endpoint.lastDstEid(), REMOTE_EID);
    }

    /// @notice Test a max-size registration stays inside the local mock-path gas ceiling.
    /// @dev REGRESSION guard on the mock path, not an absolute budget proof: the mock registrar and
    ///      endpoint cost different gas than the real spoke-side receive chain (real launcher + POLend
    ///      market), so the absolute budget is only proven by the E2E spoke-receive measurement step
    ///      that finalizes the script's `setRegisterGasLimit` initial value. What this pins is that the
    ///      gas baseline does not drift: a change that pushes the capped-vector registration cost
    ///      measurably up eats the 0.9x headroom and fails here. REGISTRATION_GAS_BUDGET is sized from
    ///      THIS mock measurement by the same formula (measured x 1.15, rounded up to the next 0.1M),
    ///      which puts it above the script's initial budget because the vector's 30 remote sends are
    ///      mock fan-out cost the spoke-receive budget does not price this way. Max-size vector = every
    ///      field at its on-chain cap: name 31B, symbol 31B, desc 255B, uri 512B, communities 6 entries
    ///      of 64B, omnichainIds 31 after dedup (1 local + 30 remote, so the fan-out drives the remote
    ///      send loop 30 times over the max-size message).
    function testMaxSizeRegistrationGasBudget() external {
        // 30 extra remote endpoints (registry pairs + center peers) so every one of the 31 deduplicated
        // ids passes both quoteSend's registry lookup and the OApp send path's peer check (setUp wires
        // only REMOTE_CHAIN_ID/REMOTE_EID).
        ILzEndpointRegistry.LzEndpointIdPair[] memory pairs = new ILzEndpointRegistry.LzEndpointIdPair[](30);
        for (uint256 i = 0; i < 30; ++i) {
            pairs[i] = ILzEndpointRegistry.LzEndpointIdPair({
                chainId: REMOTE_CHAIN_ID + uint32(i) + 1, endpointId: REMOTE_EID + uint32(i) + 1
            });
        }
        vm.startPrank(OWNER);
        registry.setLzEndpointIds(pairs);
        for (uint256 i = 0; i < 30; ++i) {
            center.setPeer(REMOTE_EID + uint32(i) + 1, bytes32(uint256(uint160(address(0xBEEF)))));
        }
        vm.stopPrank();

        endpoint.setQuotedNativeFee(0.01 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        param.name = _stringOfLength(31);
        param.symbol = _stringOfLength(31);
        param.desc = _stringOfLength(255);
        param.uri = _stringOfLength(512);
        param.communities = _communitiesOfLength(6, 64);
        param.omnichainIds = new uint32[](31);
        param.omnichainIds[0] = uint32(block.chainid);
        for (uint256 i = 0; i < 30; ++i) {
            param.omnichainIds[i + 1] = REMOTE_CHAIN_ID + uint32(i) + 1;
        }

        vm.deal(address(this), 1 ether);
        uint256 gasBefore = gasleft();
        center.registration{value: 0.01 ether * 30}(param);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(registrar.lastSymbol(), param.symbol, "the local branch must run for the measurement to count");
        (,, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(nonce, 1);
        assertLe(
            gasUsed,
            REGISTRATION_GAS_BUDGET * 9 / 10,
            "max-size registration gas must stay inside 0.9x of the mock-path regression ceiling"
        );
    }

    /// @notice Test lz receive from registrar sender triggers registration.
    function testLzReceiveFromRegistrarSenderTriggersRegistration() external {
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        Origin memory origin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});

        vm.prank(address(endpoint));
        center.lzReceive(origin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        assertEq(registrar.lastUAsset(), param.uAsset);
        assertEq(registrar.lastName(), param.name);
        assertEq(registrar.lastSymbol(), param.symbol);
    }

    /// @notice Test lz receive decodes the sender-wrapped message and still emits Registration.
    /// @dev Inbound wire format is `abi.encode(sender, param)`: word0 carries the source-chain sender,
    ///      the param segment decodes atomically from the full message, and the happy path must be
    ///      indistinguishable from the old bare-param format apart from the wrapping.
    function testLzReceiveDecodesSenderWrappedMessage() external {
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        Origin memory origin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});
        uint256 expectedUniqueId = uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset)));

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.Registration(expectedUniqueId, param);
        center.lzReceive(origin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        assertEq(registrar.lastSymbol(), param.symbol);
        assertEq(registrar.lastUAsset(), param.uAsset);
        (, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(endTime, uint64(block.timestamp + param.durationDays * center.DAY()));
        assertEq(nonce, 1);
    }

    /// @notice Test a message shorter than the sender word is absorbed as an event-only failure.
    /// @dev Without a readable 32-byte sender word there is no refund destination, so the dropped native
    ///      value stays on the center and the failure surfaces only as `RegistrationFailed` with the
    ///      empty-contract fields: refundee zero, refund zero, empty reason and symbol.
    function testSenderDecodeFailureAbsorbsEventOnly() external {
        Origin memory origin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});
        vm.deal(address(endpoint), 1 ether);

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(bytes32("guid"), address(0), 0, "", "");
        center.lzReceive{value: 0.1 ether}(origin, bytes32("guid"), bytes("short"), address(0), "");

        assertEq(address(center).balance, 0.1 ether, "unrefundable dropped value must stay on the center");
        assertEq(address(endpoint).balance, 0.9 ether);
        assertEq(registrar.lastSymbol(), "", "no registration may run without a readable sender word");
    }

    /// @notice Test a garbled param segment refunds the dropped native value to the decoded sender.
    /// @dev word0 still carries a valid sender (recovered by byte-direct read, independent of ABI
    ///      decoding) while the remainder cannot decode as a RegistrationParam. The hub must emit
    ///      `RegistrationFailed` with refundee = sender and refundAmount = the transferred msg.value,
    ///      send that value back, and never reach `registration`. A raw `abi.decode` input failure
    ///      reverts with empty returndata, so the recorded reason is empty.
    function testParamDecodeFailureRefundsSender() external {
        Origin memory origin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});
        // word0 = sender; word1 = the 0x40 param offset a real encoding would carry; then a single
        // 32-byte tail, so decoding a RegistrationParam at that offset overruns on its first field read.
        bytes memory message =
            bytes.concat(bytes32(uint256(uint160(REMOTE_SENDER))), bytes32(uint256(0x40)), bytes32(uint256(0x20)));
        vm.deal(address(endpoint), 1 ether);

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(bytes32("guid"), REMOTE_SENDER, 0.1 ether, "", "");
        center.lzReceive{value: 0.1 ether}(origin, bytes32("guid"), message, address(0), "");

        assertEq(REMOTE_SENDER.balance, 0.1 ether, "param-decode failure must refund msg.value to the sender");
        assertEq(address(center).balance, 0);
        assertEq(address(endpoint).balance, 0.9 ether);
        assertEq(registrar.lastSymbol(), "", "no registration may run when the param segment is garbled");
    }

    /// @notice Test the absorb matrix: deterministic registration failures absorb, refund, and leave zero state.
    /// @dev One natural trigger per absorbed error (no mock injection): every case must deliver without
    ///      reverting, emit `RegistrationFailed` with refundee = wrapped sender, refundAmount = delivered
    ///      msg.value, reason = the raw revert data, and symbol = the param symbol, refund the sender, and
    ///      leave the symbol registry untouched — the external self-call framing reverts every partial
    ///      write inside `registration` before the hub catch runs. `SymbolNotUnlock` runs inline because
    ///      its residue contract is "the FIRST registration stays intact" rather than zero state.
    ///      `InvalidInput` (uint64 unlock overflow) runs last: its timestamp warp would poison the time
    ///      math of any later case.
    function testAbsorbSetClearsRefundsEmits() external {
        // InvalidLength: empty name fails the metadata length gate.
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        param.name = "";
        _assertAbsorbedWithRefund(param, abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidLength.selector));

        // InvalidDurationDays: 11 days sits above the configured max of 10.
        param = _localOnlyRegistrationParam();
        param.durationDays = 11;
        _assertAbsorbedWithRefund(
            param, abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidDurationDays.selector)
        );

        // InvalidUAsset: 0x9999 is not on the supported whitelist.
        param = _localOnlyRegistrationParam();
        param.uAsset = address(0x9999);
        _assertAbsorbedWithRefund(param, abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidUAsset.selector));

        // InvalidOmnichainId: unknown remote chain id dies inside quoteSend before any fan-out.
        param = _localOnlyRegistrationParam();
        param.omnichainIds = new uint32[](1);
        param.omnichainIds[0] = 999;
        _assertAbsorbedWithRefund(
            param, abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidOmnichainId.selector, uint32(999))
        );

        // SymbolNotUnlock: the symbol is already registered and still locked, so the inbound attempt is
        // absorbed with the first registration's state fully intact (nonce and uniqueId unchanged).
        param = _localOnlyRegistrationParam();
        param.symbol = "LOCKD";
        center.registration(param);
        (uint256 lockedUniqueId, uint64 lockedEndTime,) = center.symbolRegistry(param.symbol);
        vm.deal(address(endpoint), 1 ether);
        uint256 senderBalanceBefore = REMOTE_SENDER.balance;
        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(
            bytes32("guid"),
            REMOTE_SENDER,
            0.1 ether,
            abi.encodeWithSelector(IMemeverseRegistrationCenter.SymbolNotUnlock.selector, lockedEndTime),
            param.symbol
        );
        center.lzReceive{value: 0.1 ether}(
            _registrarOrigin(1), bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), ""
        );
        assertEq(
            REMOTE_SENDER.balance - senderBalanceBefore,
            0.1 ether,
            "locked-symbol absorb must refund the delivered value"
        );
        (uint256 uniqueIdAfter, uint64 endTimeAfter, uint192 nonceAfter) = center.symbolRegistry(param.symbol);
        assertEq(uniqueIdAfter, lockedUniqueId, "the first registration's uniqueId must stay untouched");
        assertEq(endTimeAfter, lockedEndTime);
        assertEq(nonceAfter, 1);

        // InvalidInput: warp so the fixed lockup pushes the registration past the uint64-safe end-time cap.
        vm.warp(type(uint64).max - 365 days - center.DAY() + 1);
        param = _localOnlyRegistrationParam();
        param.symbol = "OVFLW";
        _assertAbsorbedWithRefund(param, abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidInput.selector));
    }

    /// @notice Test the retryable set: transient failures rethrow verbatim and the packet stays deliverable.
    /// @dev Table-driven over all five hub retryable selectors. Each row injects the bare selector as the
    ///      registrar's revert data so the failure surfaces inside the execution call; the delivery must
    ///      revert with the SAME selector byte-for-byte (raw low-level call pins the full revert data) and
    ///      must not emit `RegistrationFailed` (recorded-logs scan) — the packet stays in LayerZero's
    ///      retry loop instead of being silently absorbed. Clearing the injection and re-delivering the
    ///      same message must then register, proving a retry actually succeeds once the transient
    ///      condition is gone. `InsufficientLzFee` additionally runs its real endogenous trigger (quote
    ///      raised above the delivered value) with the topped-up re-delivery succeeding, because only the
    ///      natural path can demonstrate the fee top-up recovery.
    function testRetryableSetRethrows() external {
        vm.deal(address(endpoint), 10 ether);
        bytes4[] memory retryableSelectors = new bytes4[](5);
        retryableSelectors[0] = IMemeverseRegistrationCenter.InsufficientLzFee.selector;
        retryableSelectors[1] = PausableUpgradeable.EnforcedPause.selector;
        retryableSelectors[2] = IMemeverseLauncher.LaunchImplNotSet.selector;
        retryableSelectors[3] = IMemeverseRegistrationCenter.PermissionDenied.selector;
        retryableSelectors[4] = IMemeverseRegistrationCenter.ZeroInput.selector;

        for (uint256 i = 0; i < retryableSelectors.length; ++i) {
            bytes4 selector = retryableSelectors[i];
            IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
            param.symbol = string.concat("RTRY", vm.toString(i));
            bytes memory message = abi.encode(REMOTE_SENDER, param);

            registrar.setLocalRegistrationRevertData(abi.encodePacked(selector), true);
            vm.recordLogs();
            vm.prank(address(endpoint));
            (bool ok, bytes memory ret) = address(center).call{value: 0.1 ether}(
                abi.encodeCall(
                    center.lzReceive, (_registrarOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), "")
                )
            );

            assertFalse(ok, "a retryable member must rethrow (the delivery reverts)");
            assertEq(ret, abi.encodePacked(selector), "the rethrown reason must carry the member selector verbatim");
            assertFalse(
                _logsContainRegistrationFailed(vm.getRecordedLogs()),
                "the rethrow path must not emit RegistrationFailed"
            );
            assertEq(REMOTE_SENDER.balance, 0, "no refund may leave on a rethrown delivery");

            // Same packet, transient condition cleared: the retry registers.
            registrar.setLocalRegistrationRevertData("", false);
            vm.prank(address(endpoint));
            center.lzReceive{value: 0.1 ether}(
                _registrarOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), ""
            );
            assertEq(registrar.lastSymbol(), param.symbol, "the cleared packet must register on re-delivery");
            (,, uint192 nonce) = center.symbolRegistry(param.symbol);
            assertEq(nonce, 1);
        }

        // Endogenous InsufficientLzFee: the quote is raised above the delivered value, the execution call
        // reverts inside `_omnichainSend`, and the hub rethrows it verbatim; topping the value up and
        // re-delivering the SAME message then registers.
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        bytes memory message = abi.encode(REMOTE_SENDER, param);
        string memory symbolBeforeTopUp = registrar.lastSymbol();

        vm.recordLogs();
        vm.prank(address(endpoint));
        (bool topUpOk, bytes memory topUpRet) = address(center)
            .call(abi.encodeCall(center.lzReceive, (_registrarOrigin(100), bytes32("guid"), message, address(0), "")));
        assertFalse(topUpOk, "an insufficient lz fee must rethrow (the delivery reverts)");
        assertEq(
            topUpRet,
            abi.encodeWithSelector(IMemeverseRegistrationCenter.InsufficientLzFee.selector),
            "the rethrown reason must be the exact InsufficientLzFee payload"
        );
        assertFalse(
            _logsContainRegistrationFailed(vm.getRecordedLogs()), "the rethrow path must not emit RegistrationFailed"
        );
        assertEq(registrar.lastSymbol(), symbolBeforeTopUp, "no registration may run while the lz fee is insufficient");

        vm.prank(address(endpoint));
        center.lzReceive{value: 0.5 ether}(_registrarOrigin(100), bytes32("guid"), message, address(0), "");
        assertEq(registrar.lastSymbol(), param.symbol, "the topped-up re-delivery must register");
        (,, uint192 toppedNonce) = center.symbolRegistry(param.symbol);
        assertEq(toppedNonce, 1);
    }

    /// @notice Test selector routing: every custom error of the center, launcher, and registrar interfaces
    ///         routes to the direction the hub retryable list prescribes.
    /// @dev Selector-collision regression: names shared across interfaces (`InvalidLength`, `ZeroInput`,
    ///      `PermissionDenied`, `InvalidOmnichainId`) route by selector, not by declaring interface, so
    ///      the table pins each side explicitly. `InvalidOmnichainId` is hub-absorbed while the spoke-side
    ///      list rethrows it — the two lists intentionally differ. Each row injects the bare selector as
    ///      the registrar's revert data; routing reads bytes4(reason) only, so argless 4-byte payloads
    ///      cover the arg-carrying errors too.
    function testSelectorRoutingMap() external {
        vm.deal(address(endpoint), 20 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        bytes memory message = abi.encode(REMOTE_SENDER, param);

        bytes4[] memory rethrowSelectors = new bytes4[](8);
        rethrowSelectors[0] = IMemeverseRegistrationCenter.InsufficientLzFee.selector;
        rethrowSelectors[1] = PausableUpgradeable.EnforcedPause.selector; // launcher's OZ pausing base
        rethrowSelectors[2] = IMemeverseLauncher.LaunchImplNotSet.selector;
        rethrowSelectors[3] = IMemeverseRegistrationCenter.PermissionDenied.selector;
        rethrowSelectors[4] = IMemeverseLauncher.PermissionDenied.selector; // same selector, launcher side
        rethrowSelectors[5] = IMemeverseRegistrarAtLocal.PermissionDenied.selector; // ditto, registrar side
        rethrowSelectors[6] = IMemeverseRegistrationCenter.ZeroInput.selector;
        rethrowSelectors[7] = IMemeverseLauncher.ZeroInput.selector; // same selector, launcher side

        for (uint256 i = 0; i < rethrowSelectors.length; ++i) {
            registrar.setLocalRegistrationRevertData(abi.encodePacked(rethrowSelectors[i]), true);
            vm.prank(address(endpoint));
            vm.expectRevert(rethrowSelectors[i]);
            center.lzReceive{value: 0.1 ether}(
                _registrarOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), ""
            );
        }

        bytes4[] memory absorbSelectors = new bytes4[](34);
        absorbSelectors[0] = IMemeverseRegistrationCenter.InvalidUAsset.selector;
        absorbSelectors[1] = IMemeverseRegistrationCenter.InvalidInput.selector;
        absorbSelectors[2] = IMemeverseRegistrationCenter.InvalidLength.selector;
        absorbSelectors[3] = IMemeverseRegistrationCenter.InvalidDurationDays.selector;
        absorbSelectors[4] = IMemeverseRegistrationCenter.SymbolNotUnlock.selector;
        absorbSelectors[5] = IMemeverseRegistrationCenter.InvalidOmnichainId.selector; // hub absorbs; spoke rethrows
        absorbSelectors[6] = IMemeverseRegistrationCenter.UpgradeEndpointMismatch.selector;
        absorbSelectors[7] = IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector;
        absorbSelectors[8] = IMemeverseRegistrationCenter.UpgradeTargetCodeNotReady.selector;
        absorbSelectors[9] = IMemeverseLauncher.InvalidLength.selector; // same selector as the hub's, still absorbed
        absorbSelectors[10] = IMemeverseLauncher.InvalidClaim.selector;
        absorbSelectors[11] = IMemeverseLauncher.NoPOLAvailable.selector;
        absorbSelectors[12] = IMemeverseLauncher.InvalidPreorderSettlementConfig.selector;
        absorbSelectors[13] = IMemeverseLauncher.HookAlreadyConfigured.selector;
        absorbSelectors[14] = IMemeverseLauncher.NotRefundStage.selector;
        absorbSelectors[15] = IMemeverseLauncher.InvalidVerseId.selector;
        absorbSelectors[16] = IMemeverseLauncher.NotGenesisStage.selector;
        absorbSelectors[17] = IMemeverseLauncher.FeeRateOverFlow.selector;
        absorbSelectors[18] = IMemeverseLauncher.NotUnlockedStage.selector;
        absorbSelectors[19] = IMemeverseLauncher.InvalidLzFee.selector;
        absorbSelectors[20] = IMemeverseLauncher.ReachedFinalStage.selector;
        absorbSelectors[21] = IMemeverseLauncher.InsufficientLPBalance.selector;
        absorbSelectors[22] = IMemeverseLauncher.SlippageProtectionRequired.selector;
        absorbSelectors[23] = IMemeverseLauncher.NotReachedLockedStage.selector;
        absorbSelectors[24] = IMemeverseLauncher.StillInGenesisStage.selector;
        absorbSelectors[25] = IMemeverseLauncher.InvalidOmnichainId.selector; // same selector as the hub's
        absorbSelectors[26] = IMemeverseLauncher.FundBasedAmountTooHigh.selector;
        absorbSelectors[27] = IMemeverseLauncher.TotalGenesisFundsTooHigh.selector;
        absorbSelectors[28] = IMemeverseLauncher.VirtualAssetsTooLow.selector;
        absorbSelectors[29] = IMemeverseLauncher.SettlementImplNotSet.selector;
        absorbSelectors[30] = IMemeverseLauncher.LiquidityImplNotSet.selector;
        absorbSelectors[31] = IMemeverseLauncher.RegistrationExpired.selector;
        absorbSelectors[32] = ICrossChainSendErrors.DustAmount.selector; // launcher's cross-chain send guard
        absorbSelectors[33] = IMemeverseRegistrarAtLocal.ZeroAddress.selector;

        uint256 refundedTotal = 0;
        for (uint256 i = 0; i < absorbSelectors.length; ++i) {
            bytes memory reason = abi.encodePacked(absorbSelectors[i]);
            registrar.setLocalRegistrationRevertData(reason, true);
            vm.prank(address(endpoint));
            vm.expectEmit(true, false, false, true);
            emit IMemeverseRegistrationCenter.RegistrationFailed(
                bytes32("guid"), REMOTE_SENDER, 0.1 ether, reason, param.symbol
            );
            center.lzReceive{value: 0.1 ether}(
                _registrarOrigin(uint64(rethrowSelectors.length + i + 1)), bytes32("guid"), message, address(0), ""
            );
            refundedTotal += 0.1 ether;
            assertEq(REMOTE_SENDER.balance, refundedTotal, "an absorbed selector must refund the delivered value");
        }

        registrar.setLocalRegistrationRevertData("", false);
        assertEq(address(center).balance, 0, "no absorbed delivery may leave value stranded on the center");
    }

    /// @notice Test an empty revert reason is never absorbed: a bare revert() rethrows the delivery.
    /// @dev A reason shorter than 4 bytes carries no selector to route on — absorbing it would silently
    ///      eat unknown failure classes, so the default flips to rethrow and the packet stays in the
    ///      LayerZero retry loop.
    function testEmptyReasonRethrows() external {
        vm.deal(address(endpoint), 1 ether);
        registrar.setLocalRegistrationRevertData(bytes(""), true);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();

        vm.recordLogs();
        vm.prank(address(endpoint));
        (bool ok, bytes memory ret) = address(center).call{value: 0.1 ether}(
            abi.encodeCall(
                center.lzReceive,
                (_registrarOrigin(1), bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "")
            )
        );

        assertFalse(ok, "an empty reason must rethrow (the delivery reverts)");
        assertEq(ret, bytes(""), "the rethrown reason must stay empty");
        assertFalse(
            _logsContainRegistrationFailed(vm.getRecordedLogs()), "the rethrow path must not emit RegistrationFailed"
        );
        assertEq(REMOTE_SENDER.balance, 0, "no refund may leave on a rethrown delivery");
        assertEq(address(center).balance, 0);
    }

    /// @notice Test a Panic (0x11 arithmetic overflow) from the execution call is absorbed with a full refund.
    /// @dev A Panic payload carries the well-known 0x4e487b71 selector, which is not on the retryable
    ///      list, so a crashing downstream dependency must not wedge the packet in the retry loop:
    ///      absorb, refund, leave zero registration state. The injected bytes equal a real Panic(0x11)
    ///      revert payload exactly.
    function testPanicAbsorbedWithCleanState() external {
        vm.deal(address(endpoint), 1 ether);
        registrar.setLocalRegistrationRevertData(abi.encodeWithSignature("Panic(uint256)", 0x11), true);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(
            bytes32("guid"), REMOTE_SENDER, 0.1 ether, abi.encodeWithSignature("Panic(uint256)", 0x11), param.symbol
        );
        center.lzReceive{value: 0.1 ether}(
            _registrarOrigin(1), bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), ""
        );

        assertEq(REMOTE_SENDER.balance, 0.1 ether, "a Panic absorb must refund the delivered value");
        assertEq(address(center).balance, 0);
        (uint256 uniqueId, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(uniqueId, 0, "a Panic absorb must leave zero registration state");
        assertEq(endTime, 0);
        assertEq(nonce, 0);
    }

    /// @notice Test an absorbed failure refunds only the value this delivery actually carried.
    /// @dev A doomed packet (513-byte uri) re-executed with zero value must still be absorbed — the event
    ///      reports refundAmount = 0, no transfer runs, and the delivery does not revert, so the packet is
    ///      cleared instead of looping through LayerZero retry.
    function testAbsorbRefundsOnlyDeliveredValue() external {
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        param.uri = _stringOfLength(513);

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(
            bytes32("guid"),
            REMOTE_SENDER,
            0,
            abi.encodeWithSelector(IMemeverseRegistrationCenter.InvalidLength.selector),
            param.symbol
        );
        center.lzReceive(_registrarOrigin(1), bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        assertEq(REMOTE_SENDER.balance, 0, "a zero-value delivery must refund nothing");
        assertEq(address(center).balance, 0);
        assertEq(registrar.lastSymbol(), "", "no registration may run for a doomed packet");
        (,, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(nonce, 0, "a zero-value absorb must leave zero registration state");
    }

    /// @notice Test lz receive rejects unexpected sender and lz send is self only.
    function testLzReceiveRejectsUnexpectedSenderAndLzSendIsSelfOnly() external {
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        vm.prank(OWNER);
        center.setPeer(SOURCE_EID, bytes32(uint256(uint160(address(0x1234)))));
        Origin memory badOrigin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(0x1234)))), nonce: 1});

        vm.prank(address(endpoint));
        vm.expectRevert(IMemeverseRegistrationCenter.PermissionDenied.selector);
        center.lzReceive(badOrigin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        vm.expectRevert(IMemeverseRegistrationCenter.PermissionDenied.selector);
        center.lzSend(
            REMOTE_EID, bytes("msg"), bytes("opts"), MessagingFee({nativeFee: 0, lzTokenFee: 0}), address(this)
        );
    }

    /// @notice Test remove gas dust owner path transfers balance.
    function testRemoveGasDustOwnerPathTransfersBalance() external {
        vm.deal(address(center), 1 ether);
        uint256 before = OWNER.balance;

        vm.prank(OWNER);
        center.removeGasDust(OWNER);

        assertEq(OWNER.balance - before, 1 ether);
        assertEq(address(center).balance, 0);
    }

    /// @notice Test initialize rejects zero registrar or zero registry pointers.
    /// @dev initialize runs inside the ERC1967Proxy constructor, so the reverting initializer fails the
    ///      proxy deploy itself.
    function testInitializeRejectsZeroRegistrarAndRegistry() external {
        MemeverseRegistrationCenterUpgradeable implementation =
            new MemeverseRegistrationCenterUpgradeable(address(endpoint));

        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(MemeverseRegistrationCenterUpgradeable.initialize, (OWNER, address(0), address(registry)))
        );

        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(MemeverseRegistrationCenterUpgradeable.initialize, (OWNER, address(registrar), address(0)))
        );
    }

    /// @notice Test the implementation constructor rejects a zero endpoint with the named error.
    /// @dev OAppCoreUpgradeable's own constructor does not zero-check; without this guard a zero endpoint
    ///      would only surface at initialize's setDelegate CALL with an opaque revert.
    function testConstructorRejectsZeroEndpoint() external {
        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        new MemeverseRegistrationCenterUpgradeable(address(0));
    }

    /// @notice Test initialize cannot run twice on the proxy (OZ initializer guard).
    function testInitializeCannotBeReRunOnTheProxy() external {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        center.initialize(OWNER, address(registrar), address(registry));
    }

    /// @notice Test initialize registers the owner as the endpoint delegate keyed by the proxy address.
    /// @dev Adjudication: initialize runs inside the ERC1967Proxy constructor delegatecall, so
    ///      `__OApp_init`'s `endpoint.setDelegate(_owner)` CALL executes with msg.sender == the proxy
    ///      (address(this) of the delegatecall frame), not the implementation or any deploy factory. The
    ///      mock keys `delegates` by caller, so this assertion fails under any other keying.
    function testInitializeRegistersOwnerAsEndpointDelegate() external {
        assertEq(endpoint.delegates(address(center)), OWNER, "delegate must be keyed by the proxy address");
    }

    /// @notice Test owner-upgraded V2 shell keeps every namespaced storage slot intact.
    /// @dev The V2 shell (test/mocks/upgrade) has no getters, so post-upgrade state is proven by raw
    ///      `vm.load` reads on the erc7201("outrun.storage.MemeverseRegistrationCenter") namespace. The
    ///      pre-upgrade `vm.load` assertions double as a self-check of the slot math: a wrong base slot or
    ///      mapping-key formula would fail them before the upgrade ever runs.
    function testUpgradeToV2ShellPreservesNamespacedStorage() external {
        // Known state: one local-only registration plus the setUp config vars.
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        center.registration(param);
        uint256 expectedUniqueId = uint256(keccak256(abi.encodePacked(param.symbol, uint192(1), param.uAsset)));
        (uint256 uniqueId, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(uniqueId, expectedUniqueId);
        assertEq(nonce, 1);

        // ERC-7201 base slot: keccak256(abi.encode(uint256(keccak256(ns)) - 1)) & ~bytes32(uint256(0xff)).
        bytes32 baseSlot = _centerStorageBaseSlot();
        // Scalar fields: memeverseRegistrar(+0), lzEndpointRegistry(+1), min/maxDurationDays packed(+2),
        // registerGasLimit(+3).
        assertEq(vm.load(address(center), baseSlot), bytes32(uint256(uint160(address(registrar)))));
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 1)), bytes32(uint256(uint160(address(registry)))));
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 2)), bytes32(uint256(1) | (uint256(10) << 128)));
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 3)), bytes32(uint256(150)));
        // symbolRegistry lives at +4; a string key hashes via its unpadded bytes (Solidity storage layout),
        // and the SymbolRegistration struct packs endTime (low 8 bytes) with nonce (high 24 bytes) one slot
        // past uniqueId.
        bytes32 symbolSlot = keccak256(abi.encodePacked(bytes(param.symbol), bytes32(uint256(baseSlot) + 4)));
        assertEq(vm.load(address(center), symbolSlot), bytes32(expectedUniqueId));
        assertEq(
            vm.load(address(center), bytes32(uint256(symbolSlot) + 1)),
            bytes32(uint256(endTime) | (uint256(uint192(1)) << 64))
        );

        // Capture the six observed words: post-upgrade assertions compare against these captures, so the
        // config literals above stay maintained exactly once, in the pre-upgrade block.
        bytes32 registrarSlotValue = vm.load(address(center), baseSlot);
        bytes32 registrySlotValue = vm.load(address(center), bytes32(uint256(baseSlot) + 1));
        bytes32 durationLimitsSlotValue = vm.load(address(center), bytes32(uint256(baseSlot) + 2));
        bytes32 registerGasLimitSlotValue = vm.load(address(center), bytes32(uint256(baseSlot) + 3));
        bytes32 uniqueIdSlotValue = vm.load(address(center), symbolSlot);
        bytes32 endTimeNonceSlotValue = vm.load(address(center), bytes32(uint256(symbolSlot) + 1));

        // Owner upgrades to the shell constructed with the SAME endpoint; the V1 guard runs during the jump.
        MemeverseRegistrationCenterUpgradeableV2 shell = new MemeverseRegistrationCenterUpgradeableV2(address(endpoint));
        vm.prank(OWNER);
        center.upgradeToAndCall(address(shell), "");

        assertEq(MemeverseRegistrationCenterUpgradeableV2(address(center)).upgradeVersion(), 2);
        // Storage preserved: post-upgrade slots equal the captured pre-upgrade words.
        assertEq(vm.load(address(center), baseSlot), registrarSlotValue);
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 1)), registrySlotValue);
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 2)), durationLimitsSlotValue);
        assertEq(vm.load(address(center), bytes32(uint256(baseSlot) + 3)), registerGasLimitSlotValue);
        assertEq(vm.load(address(center), symbolSlot), uniqueIdSlotValue);
        assertEq(vm.load(address(center), bytes32(uint256(symbolSlot) + 1)), endTimeNonceSlotValue);
    }

    /// @notice Test upgradeToAndCall reverts for a non-owner.
    function testUpgradeToAndCallRevertsForNonOwner() external {
        MemeverseRegistrationCenterUpgradeableV2 shell = new MemeverseRegistrationCenterUpgradeableV2(address(endpoint));
        address attacker = address(0xBAD);

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        center.upgradeToAndCall(address(shell), "");
    }

    /// @notice Test upgradeToAndCall reverts on a no-code target with the named guard error.
    function testUpgradeToAndCallRevertsOnNoCodeTarget() external {
        address codeless = makeAddr("codeless-upgrade-target");
        assertTrue(codeless.code.length == 0);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseRegistrationCenter.UpgradeTargetCodeNotReady.selector, codeless)
        );
        center.upgradeToAndCall(codeless, "");
    }

    /// @notice Test upgradeToAndCall reverts when the shell was constructed with a different endpoint.
    function testUpgradeToAndCallRevertsOnEndpointMismatch() external {
        MockCenterEndpoint otherEndpoint = new MockCenterEndpoint();
        MemeverseRegistrationCenterUpgradeableV2 wrongShell =
            new MemeverseRegistrationCenterUpgradeableV2(address(otherEndpoint));

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseRegistrationCenter.UpgradeEndpointMismatch.selector, address(endpoint), address(otherEndpoint)
            )
        );
        center.upgradeToAndCall(address(wrongShell), "");
    }

    /// @notice Test upgradeToAndCall reverts with the named guard error when the target has code but no
    ///         `endpoint()` getter at all.
    /// @dev Coverage: the `_authorizeUpgrade` probe's catch branch must fold this honest-failure
    ///      class into `UpgradeEndpointUnreadable` so the upgrade still fails closed with a greppable
    ///      label instead of a bare revert.
    function testUpgradeRevertsWhenEndpointGetterMissing() external {
        EndpointGetterMissingShell shell = new EndpointGetterMissingShell();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector, address(shell))
        );
        center.upgradeToAndCall(address(shell), "");
    }

    /// @notice Test upgradeToAndCall reverts with the named guard error when the target's `endpoint()`
    ///         getter exists but reverts.
    /// @dev Coverage: second catch-branch input — a reverting getter must fail closed through the
    ///      same `UpgradeEndpointUnreadable` label, not surface the getter's own error.
    function testUpgradeRevertsWhenEndpointGetterReverts() external {
        EndpointGetterRevertingShell shell = new EndpointGetterRevertingShell();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector, address(shell))
        );
        center.upgradeToAndCall(address(shell), "");
    }

    /// @notice Test upgradeToAndCall still fails closed when the target's `endpoint()` getter succeeds but
    ///         returns undecodable (empty) data.
    /// @dev Semantic boundary of the catch branch, pinned as an executable negative-space assertion: the
    ///      raw low-level call must revert while its revert selector must NOT equal
    ///      `UpgradeEndpointUnreadable` — Solidity try/catch does not catch "call succeeded but return
    ///      data cannot be ABI-decoded", so that class bubbles up as the raw decode revert instead of the
    ///      named error; the upgrade is still rejected (fail-closed holds, only the label differs; see
    ///      `_authorizeUpgrade`'s dev note and the `UpgradeEndpointUnreadable` doc comment on the
    ///      interface). If the probe is ever rewritten as a manual staticcall that folds decode failure
    ///      into the named error, this test fails and flags those two docs (plus this comment) as stale.
    ///      A bare `vm.expectRevert()` matches any revert, so it cannot distinguish the two labels.
    ///      `bytes4(ret)` zero-pads returndata shorter than 4 bytes, keeping the selector comparison
    ///      safe for any revert payload shape.
    function testUpgradeRevertsWhenEndpointGetterReturnsUndecodableData() external {
        EndpointGetterEmptyReturnShell shell = new EndpointGetterEmptyReturnShell();

        // Owner prank is load-bearing: without it the call dies at `onlyOwner` before the probe and the
        // negative-space assertion below would pass vacuously.
        vm.prank(OWNER);
        (bool ok, bytes memory ret) =
            address(center).call(abi.encodeCall(center.upgradeToAndCall, (address(shell), "")));

        assertFalse(ok, "undecodable getter returndata must still reject the upgrade (fail-closed)");
        assertFalse(
            bytes4(ret) == IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector,
            "decode failure must bubble up as the raw decode revert, not fold into the named error"
        );
    }

    /// @notice Test renounceOwnership is permanently disabled (never-renounceable repo invariant).
    /// @dev The error is declared on the shared `OutrunOAppUpgradeable` base (single declaration —
    ///      re-declaring it on the interface alongside the inherited base copy is compile Error 9097);
    ///      qualified error lookup resolves on the declaring contract, hence the base-qualified selector.
    function testRenounceOwnershipIsDisabled() external {
        vm.prank(OWNER);
        vm.expectRevert(OutrunOAppUpgradeable.OwnershipRenounceDisabled.selector);
        center.renounceOwnership();
    }

    /// @notice Test registrar-pointer replacement unlocks the local path immediately and pairs with
    ///         `setPeer` for inbound (deadlock unlock).
    /// @dev The local-chain `localRegistration` callback follows the storage pointer alone; inbound
    ///      `_lzReceive` additionally passes the OApp base's peer check first, so re-pointing inbound
    ///      traffic requires the paired `setPeer`. The intermediate state (pointer moved, peer still old)
    ///      must fail closed on BOTH origins.
    function testSetMemeverseRegistrarUnlocksLocalPathAndPairsWithSetPeerForInbound() external {
        MockCenterRegistrar newRegistrar = new MockCenterRegistrar();

        // Zero address and non-owner calls are rejected.
        vm.prank(OWNER);
        vm.expectRevert(IMemeverseRegistrationCenter.ZeroInput.selector);
        center.setMemeverseRegistrar(address(0));

        address attacker = address(0xBAD);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        center.setMemeverseRegistrar(address(newRegistrar));

        // The setter emits old + new pointers.
        vm.prank(OWNER);
        vm.expectEmit(true, true, true, true);
        emit IMemeverseRegistrationCenter.SetMemeverseRegistrar(address(registrar), address(newRegistrar));
        center.setMemeverseRegistrar(address(newRegistrar));

        // Local-chain path: a local-only registration now records on the NEW registrar mock; the old mock
        // was never called (setUp only wires it, no registration ran against it).
        IMemeverseRegistrationCenter.RegistrationParam memory param = _localOnlyRegistrationParam();
        center.registration(param);
        assertEq(newRegistrar.lastSymbol(), param.symbol);
        assertEq(newRegistrar.lastUAsset(), param.uAsset);
        assertEq(registrar.lastSymbol(), "");

        // Intermediate fail-closed state, side 1: inbound from the OLD origin passes the peer check (the
        // peer is still the old registrar) but dies at `_lzReceive`'s storage-pointer check.
        Origin memory oldOrigin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});
        vm.prank(address(endpoint));
        vm.expectRevert(IMemeverseRegistrationCenter.PermissionDenied.selector);
        center.lzReceive(oldOrigin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        // Intermediate fail-closed state, side 2: inbound from the NEW origin dies at the OApp base's
        // peer check — the pointer moved but the peer did not.
        Origin memory newOrigin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(newRegistrar)))), nonce: 2});
        vm.prank(address(endpoint));
        vm.expectRevert(abi.encodeWithSelector(IOAppCore.OnlyPeer.selector, SOURCE_EID, newOrigin.sender));
        center.lzReceive(newOrigin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        // Paired setPeer completes the runbook: inbound from the NEW origin now registers (fresh symbol,
        // since the local-path registration above locked the previous one).
        vm.prank(OWNER);
        center.setPeer(SOURCE_EID, bytes32(uint256(uint160(address(newRegistrar)))));
        param.symbol = "INBOUND";
        vm.prank(address(endpoint));
        center.lzReceive(newOrigin, bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), "");

        assertEq(newRegistrar.lastSymbol(), "INBOUND");
        assertEq(newRegistrar.lastUAsset(), param.uAsset);
    }

    /// @notice ERC-7201 base slot of the center's namespaced storage.
    function _centerStorageBaseSlot() internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256("outrun.storage.MemeverseRegistrationCenter")) - 1))
            & ~bytes32(uint256(0xff));
    }

    /// @notice Inbound origin shaped like a registrar-sourced packet.
    /// @param nonce Distinguishes deliveries so each one mirrors a distinct LayerZero packet.
    function _registrarOrigin(uint64 nonce) internal view returns (Origin memory) {
        return Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: nonce});
    }

    /// @notice Delivers a doomed registration message and asserts the full absorb contract.
    /// @dev Shared body of the absorb matrix: expects the `RegistrationFailed` event with the exact reason
    ///      and symbol, then asserts the delivery did not revert, the delivered value was refunded to the
    ///      wrapped sender, the local callback never ran, and the symbol carries zero registration state.
    function _assertAbsorbedWithRefund(
        IMemeverseRegistrationCenter.RegistrationParam memory param,
        bytes memory expectedReason
    ) internal {
        vm.deal(address(endpoint), 1 ether);
        uint256 senderBalanceBefore = REMOTE_SENDER.balance;
        string memory registrarSymbolBefore = registrar.lastSymbol();

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrationCenter.RegistrationFailed(
            bytes32("guid"), REMOTE_SENDER, 0.1 ether, expectedReason, param.symbol
        );
        center.lzReceive{value: 0.1 ether}(
            _registrarOrigin(1), bytes32("guid"), abi.encode(REMOTE_SENDER, param), address(0), ""
        );

        assertEq(
            REMOTE_SENDER.balance - senderBalanceBefore,
            0.1 ether,
            "an absorbed failure must refund the delivered value"
        );
        assertEq(address(center).balance, 0);
        assertEq(
            registrar.lastSymbol(), registrarSymbolBefore, "an absorbed failure must never reach the local callback"
        );
        (uint256 uniqueId, uint64 endTime, uint192 nonce) = center.symbolRegistry(param.symbol);
        assertEq(uniqueId, 0, "an absorbed failure must leave zero registration state");
        assertEq(endTime, 0);
        assertEq(nonce, 0);
    }

    /// @notice Whether the recorded logs contain any `RegistrationFailed` emission by the center.
    /// @dev Negative-space pin for rethrow rows: cheatcode-recorded logs survive the delivery revert, so
    ///      an empty scan proves the rethrow branch never emitted the absorb event before reverting.
    function _logsContainRegistrationFailed(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (
                logs[i].topics.length != 0 && logs[i].emitter == address(center)
                    && logs[i].topics[0] == IMemeverseRegistrationCenter.RegistrationFailed.selector
            ) {
                return true;
            }
        }
        return false;
    }

    function _registrationParam() internal view returns (IMemeverseRegistrationCenter.RegistrationParam memory param) {
        param.name = "CenterVerse";
        param.symbol = "CNTR";
        param.uri = "ipfs://center";
        param.desc = "Center desc";
        param.communities = new string[](1);
        param.communities[0] = "https://center.example";
        param.durationDays = 3;
        param.omnichainIds = new uint32[](2);
        param.omnichainIds[0] = uint32(block.chainid);
        param.omnichainIds[1] = REMOTE_CHAIN_ID;
        param.uAsset = address(0x7777);
        param.flashGenesis = true;
    }

    function _localOnlyRegistrationParam()
        internal
        view
        returns (IMemeverseRegistrationCenter.RegistrationParam memory param)
    {
        param = _registrationParam();
        param.symbol = "LCL";
        param.omnichainIds = new uint32[](1);
        param.omnichainIds[0] = uint32(block.chainid);
    }

    /// @notice Builds a byte string of an exact length for metadata size-cap boundary tests.
    /// @dev Zero-filled (`new bytes`) — the caps under test check byte length only, not content.
    function _stringOfLength(uint256 length) internal pure returns (string memory) {
        return string(new bytes(length));
    }

    /// @notice Builds a communities array of `count` entries, each exactly `entryLength` bytes.
    /// @param count Number of community entries.
    /// @param entryLength Exact byte length of every entry.
    function _communitiesOfLength(uint256 count, uint256 entryLength)
        internal
        pure
        returns (string[] memory communities)
    {
        communities = new string[](count);
        for (uint256 i = 0; i < count; ++i) {
            communities[i] = _stringOfLength(entryLength);
        }
    }

    function _endpointPairs() internal pure returns (ILzEndpointRegistry.LzEndpointIdPair[] memory pairs) {
        pairs = new ILzEndpointRegistry.LzEndpointIdPair[](1);
        pairs[0] = ILzEndpointRegistry.LzEndpointIdPair({chainId: REMOTE_CHAIN_ID, endpointId: REMOTE_EID});
    }
}
