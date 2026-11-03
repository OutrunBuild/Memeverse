// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {
    MessagingFee,
    MessagingParams,
    MessagingReceipt
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {OAppReceiver} from "@layerzerolabs/oapp-evm/contracts/oapp/OAppReceiver.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";

import {
    MemeverseRegistrarOmnichainUpgradeable
} from "../../../src/verse/registration/MemeverseRegistrarOmnichainUpgradeable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutrunOAppUpgradeable} from "../../../src/common/omnichain/oapp/OutrunOAppUpgradeable.sol";
import {ICrossChainSendErrors} from "../../../src/common/types/ICrossChainSendErrors.sol";
import {IMemeverseRegistrar} from "../../../src/verse/interfaces/IMemeverseRegistrar.sol";
import {IMemeverseRegistrarAtLocal} from "../../../src/verse/interfaces/IMemeverseRegistrarAtLocal.sol";
import {IMemeverseRegistrarOmnichain} from "../../../src/verse/interfaces/IMemeverseRegistrarOmnichain.sol";
import {IMemeverseRegistrationCenter} from "../../../src/verse/interfaces/IMemeverseRegistrationCenter.sol";
import {IMemeverseLauncher} from "../../../src/verse/interfaces/IMemeverseLauncher.sol";

contract MockOmnichainLauncher {
    /// @dev Unknown-to-the-protocol custom error used to prove the spoke's default absorption of any
    ///      selector outside the routing tables.
    error UnknownMockFailure();

    uint256 public lastRegisteredUniqueId;
    address public lastRegisteredUAsset;
    bool public lastRegisteredFlashGenesis;
    uint256 public lastExternalInfoUniqueId;
    string public lastUri;
    /// @dev Raw revert data armed for `registerMemeverse` (applies only while `registerMemeverseReverts`
    ///      is true, so a bare empty-payload revert() can be armed without colliding with "not armed").
    bool public registerMemeverseReverts;
    bytes public registerMemeverseRevertData;

    /// @notice Arm or disarm a raw revert inside register memeverse.
    /// @dev Lets tests surface any downstream error selector (launcher pause/config errors, bare
    ///      revert(), Panic payloads) through the registration call, the way a real launcher bubbles
    ///      failures back into the spoke's execution call.
    /// @param revertData Raw revert bytes to surface (may be empty — a bare revert()).
    /// @param enabled Whether the injection is active.
    function setRegisterMemeverseRevertData(bytes memory revertData, bool enabled) external {
        registerMemeverseReverts = enabled;
        registerMemeverseRevertData = revertData;
    }

    /// @notice Register memeverse.
    /// @param name See implementation.
    /// @param symbol See implementation.
    /// @param uniqueId See implementation.
    /// @param endTime See implementation.
    /// @param unlockTime See implementation.
    /// @param omnichainIds See implementation.
    /// @param uAsset See implementation.
    /// @param flashGenesis See implementation.
    function registerMemeverse(
        string memory name,
        string memory symbol,
        uint256 uniqueId,
        uint128 endTime,
        uint128 unlockTime,
        uint32[] memory omnichainIds,
        address uAsset,
        bool flashGenesis
    ) external {
        if (registerMemeverseReverts) {
            bytes memory revertData = registerMemeverseRevertData;
            assembly {
                revert(add(revertData, 32), mload(revertData))
            }
        }
        // Mirrors the real launcher's stale-delivery gate so `RegistrationExpired` has a natural
        // (non-injected) trigger: a delivery whose fundraising window is already closed must fail.
        require(endTime > block.timestamp, IMemeverseLauncher.RegistrationExpired());
        name;
        symbol;
        endTime;
        unlockTime;
        omnichainIds;
        lastRegisteredUniqueId = uniqueId;
        lastRegisteredUAsset = uAsset;
        lastRegisteredFlashGenesis = flashGenesis;
    }

    /// @notice Set external info.
    /// @param uniqueId See implementation.
    /// @param uri See implementation.
    function setExternalInfo(uint256 uniqueId, string memory uri, string memory, string[] memory) external {
        lastExternalInfoUniqueId = uniqueId;
        lastUri = uri;
    }
}

contract MockRegistrarOmnichainEndpoint {
    error InvalidQuotedNativeFee(uint256 expectedNativeFee, uint256 msgValue);

    address public delegate;
    uint256 public quotedNativeFee;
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
        delegate = delegate_;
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

    /// @notice Quote.
    /// @param params See implementation.
    /// @param sender See implementation.
    /// @return fee See implementation.
    function quote(MessagingParams calldata params, address sender) external view returns (MessagingFee memory fee) {
        params;
        sender;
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
        if (msg.value < quotedNativeFee) {
            revert InvalidQuotedNativeFee(quotedNativeFee, msg.value);
        }

        lastDstEid = params.dstEid;
        lastReceiver = params.receiver;
        lastMessage = params.message;
        lastOptions = params.options;
        lastPayInLzToken = params.payInLzToken;
        lastRefundAddress = refundAddress;
        lastSendValue = msg.value;
        lastRefundedNative = msg.value - quotedNativeFee;
        if (lastRefundedNative > 0) {
            (bool success,) = payable(refundAddress).call{value: lastRefundedNative}("");
            require(success, "refund failed");
        }
        receipt = MessagingReceipt({
            guid: sendGuid, nonce: sendNonce, fee: MessagingFee({nativeFee: quotedNativeFee, lzTokenFee: 0})
        });
    }
}

/// @dev Probe shell with deployed code but no `endpoint()` getter at all: the `_authorizeUpgrade`
///      endpoint probe's catch branch must fold this honest-failure class into the named
///      `UpgradeEndpointUnreadable` instead of a bare revert.
contract RegistrarEndpointGetterMissingShell {
    /// @notice Unrelated placeholder whose only job is to give the shell deployed code.
    /// @return Fixed marker value.
    function marker() external pure returns (uint256) {
        return 1;
    }
}

/// @dev Probe shell exposing a MATCHING `endpoint()` getter but none of the registrar's immutable
///      trio getters, so the endpoint probe passes and the immutable probe's catch branch
///      (`UpgradeImmutablesUnreadable`) is the branch under test.
contract RegistrarImmutableGettersMissingShell {
    address private immutable _endpoint;

    constructor(address endpoint_) {
        _endpoint = endpoint_;
    }

    /// @notice Endpoint getter matching the current implementation's burned endpoint.
    /// @return The endpoint baked by the constructor.
    function endpoint() external view returns (address) {
        return _endpoint;
    }
}

contract MemeverseRegistrarOmnichainTest is Test {
    using OptionsBuilder for bytes;

    address internal constant OWNER = address(0xABCD);
    address internal constant OTHER = address(0xCAFE);
    uint32 internal constant CENTER_EID = 301;
    uint32 internal constant CENTER_CHAIN_ID = 101;

    MockRegistrarOmnichainEndpoint internal endpoint;
    MockOmnichainLauncher internal launcher;
    MemeverseRegistrarOmnichainUpgradeable internal registrar;

    receive() external payable {}

    /// @notice Set up.
    /// @dev UUPS deployment shape: implementation (immutable quartet burned in) + ERC1967Proxy with
    ///      `initialize(owner)` in the constructor data, then the gas schedule via the owner setter —
    ///      mirroring the deploy script's spoke-registrar branch. Gas values 100/10/20 match the former
    ///      constructor-arg harness so existing option-encoding assertions stay unchanged.
    function setUp() external {
        endpoint = new MockRegistrarOmnichainEndpoint();
        launcher = new MockOmnichainLauncher();
        MemeverseRegistrarOmnichainUpgradeable implementation = new MemeverseRegistrarOmnichainUpgradeable(
            address(endpoint), address(launcher), CENTER_EID, CENTER_CHAIN_ID
        );
        registrar = MemeverseRegistrarOmnichainUpgradeable(
            payable(address(
                    new ERC1967Proxy(
                        address(implementation),
                        abi.encodeCall(MemeverseRegistrarOmnichainUpgradeable.initialize, (OWNER))
                    )
                ))
        );

        vm.startPrank(OWNER);
        registrar.setRegistrationGasLimit(
            IMemeverseRegistrarOmnichain.RegistrationGasLimit({
                baseRegistrationGasLimit: 100, localRegistrationGasLimit: 10, omnichainRegistrationGasLimit: 20
            })
        );
        registrar.setPeer(CENTER_EID, bytes32(uint256(uint160(address(0xBEEF)))));
        vm.stopPrank();
    }

    /// @notice Test quote register builds center message and uses endpoint quote.
    function testQuoteRegisterBuildsCenterMessageAndUsesEndpointQuote() external {
        endpoint.setQuotedNativeFee(0.75 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        bytes memory expectedOptions = OptionsBuilder.newOptions().addExecutorLzReceiveOption(150, 77);

        vm.expectCall(
            address(endpoint),
            abi.encodeWithSelector(
                MockRegistrarOmnichainEndpoint.quote.selector,
                MessagingParams({
                    dstEid: CENTER_EID,
                    receiver: bytes32(uint256(uint160(address(0xBEEF)))),
                    message: abi.encode(address(this), param),
                    options: expectedOptions,
                    payInLzToken: false
                }),
                address(registrar)
            )
        );

        uint256 quotedFee = registrar.quoteRegister(param, 77);

        assertEq(quotedFee, 0.75 ether);
    }

    /// @notice Test register at center requires enough fee and sends message through endpoint.
    function testRegisterAtCenterRequiresEnoughFeeAndSendsMessageThroughEndpoint() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        uint256 quotedFee = registrar.quoteRegister(param, 33);

        vm.expectRevert(IMemeverseRegistrarOmnichain.InsufficientLzFee.selector);
        registrar.registerAtCenter(param, 33);

        registrar.registerAtCenter{value: quotedFee}(param, 33);

        bytes memory expectedOptions = OptionsBuilder.newOptions().addExecutorLzReceiveOption(150, 33);
        assertEq(endpoint.lastDstEid(), CENTER_EID);
        assertEq(endpoint.lastRefundAddress(), address(this));
        assertEq(endpoint.lastSendValue(), quotedFee);
        assertEq(endpoint.lastMessage(), abi.encode(address(this), param));
        assertEq(endpoint.lastOptions(), expectedOptions);
        assertFalse(endpoint.lastPayInLzToken());
    }

    /// @notice Test register at center prefixes the caller address word onto the cross-chain message.
    /// @dev The center-chain hub decodes `abi.encode(sender, RegistrationParam)` so a failed remote
    ///      registration can refund the original registrar caller; the sender must therefore travel in
    ///      the message itself as its first 32-byte word.
    function testRegisterAtCenterSendsSenderWrappedMessage() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        vm.deal(OTHER, 1 ether);

        vm.prank(OTHER);
        registrar.registerAtCenter{value: 0.5 ether}(param, 33);

        bytes memory message = endpoint.lastMessage();
        assertEq(_firstWord(message), bytes32(uint256(uint160(OTHER))));
    }

    /// @notice Test quote and send build the exact same sender-wrapped message for one caller.
    /// @dev Both paths share `_registrationGasOptions`: `msg.sender` in `quoteRegister`'s view context
    ///      is the quoting user, i.e. the later sender, so the quoted fee always prices the message
    ///      that `registerAtCenter` actually sends. The endpoint `quote` call is matched against the
    ///      message captured at send time.
    function testQuoteRegisterPricesSenderWrappedMessage() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        vm.deal(OTHER, 1 ether);

        vm.startPrank(OTHER);
        registrar.registerAtCenter{value: 0.5 ether}(param, 33);
        bytes memory sendMessage = endpoint.lastMessage();

        vm.expectCall(
            address(endpoint),
            abi.encodeWithSelector(
                MockRegistrarOmnichainEndpoint.quote.selector,
                MessagingParams({
                    dstEid: CENTER_EID,
                    receiver: bytes32(uint256(uint160(address(0xBEEF)))),
                    message: sendMessage,
                    options: endpoint.lastOptions(),
                    payInLzToken: false
                }),
                address(registrar)
            )
        );
        registrar.quoteRegister(param, 33);
        vm.stopPrank();
    }

    /// @notice Test register at center accepts overpayment and refunds the excess back to the caller.
    function testRegisterAtCenterAcceptsOverpaymentAndRefundsExcess() external {
        endpoint.setQuotedNativeFee(0.5 ether);
        IMemeverseRegistrationCenter.RegistrationParam memory param = _registrationParam();
        uint256 quotedFee = registrar.quoteRegister(param, 44);
        uint256 overpayment = quotedFee + 0.2 ether;

        vm.deal(address(this), 2 ether);
        uint256 balanceBefore = address(this).balance;

        registrar.registerAtCenter{value: overpayment}(param, 44);

        assertEq(endpoint.lastRefundAddress(), address(this));
        assertEq(endpoint.lastSendValue(), overpayment);
        assertEq(endpoint.lastRefundedNative(), overpayment - quotedFee);
        assertEq(address(this).balance, balanceBefore - quotedFee);
    }

    /// @notice Test set registration gas limit only owner.
    function testSetRegistrationGasLimitOnlyOwner() external {
        IMemeverseRegistrarOmnichain.RegistrationGasLimit memory gasLimit =
            IMemeverseRegistrarOmnichain.RegistrationGasLimit({
                baseRegistrationGasLimit: 1, localRegistrationGasLimit: 2, omnichainRegistrationGasLimit: 3
            });

        vm.prank(OTHER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OTHER));
        registrar.setRegistrationGasLimit(gasLimit);

        vm.prank(OWNER);
        registrar.setRegistrationGasLimit(gasLimit);

        (uint80 base, uint80 local, uint80 omnichain) = registrar.registrationGasLimit();
        assertEq(base, 1);
        assertEq(local, 2);
        assertEq(omnichain, 3);
    }

    /// @notice Test lz receive from endpoint and peer forwards registration to launcher.
    function testLzReceiveFromEndpointAndPeerForwardsRegistrationToLauncher() external {
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
        Origin memory origin =
            Origin({srcEid: CENTER_EID, sender: bytes32(uint256(uint160(address(0xBEEF)))), nonce: 1});

        vm.prank(address(endpoint));
        registrar.lzReceive(origin, bytes32("guid"), abi.encode(param), address(0), "");

        assertEq(launcher.lastRegisteredUniqueId(), param.uniqueId);
        assertEq(launcher.lastRegisteredUAsset(), param.uAsset);
        assertEq(launcher.lastRegisteredFlashGenesis(), param.flashGenesis);
        assertEq(launcher.lastExternalInfoUniqueId(), param.uniqueId);
        assertEq(launcher.lastUri(), param.uri);
    }

    /// @notice Test lz receive rejects non-endpoint callers.
    function testLzReceiveRejectsNonEndpointCaller() external {
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
        Origin memory origin =
            Origin({srcEid: CENTER_EID, sender: bytes32(uint256(uint160(address(0xBEEF)))), nonce: 1});

        vm.prank(OTHER);
        vm.expectRevert(abi.encodeWithSelector(OAppReceiver.OnlyEndpoint.selector, OTHER));
        registrar.lzReceive(origin, bytes32("guid"), abi.encode(param), address(0), "");
    }

    /// @notice Test lz receive rejects unexpected peers even from the endpoint.
    function testLzReceiveRejectsUnexpectedPeer() external {
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
        Origin memory origin = Origin({srcEid: CENTER_EID, sender: bytes32(uint256(uint160(OTHER))), nonce: 1});

        vm.prank(address(endpoint));
        vm.expectRevert(
            abi.encodeWithSelector(IOAppCore.OnlyPeer.selector, CENTER_EID, bytes32(uint256(uint160(OTHER))))
        );
        registrar.lzReceive(origin, bytes32("guid"), abi.encode(param), address(0), "");
    }

    /// @notice Test a stale replication delivery (past endTime) is absorbed as an event-only failure.
    /// @dev The spoke fan-out carries no native value, so unlike the hub's absorb there is no refund to
    ///      assert — the deterministic `RegistrationExpired` failure must simply not revert the delivery,
    ///      emit `MemeverseReplicationFailed` with the raw reason and the param symbol, and leave the
    ///      launcher's registration path untouched.
    function testSpokeRegistrationExpiredAbsorbed() external {
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
        // Stale fundraising window: the replication lands after the verse's genesis already ended.
        param.endTime = uint64(block.timestamp - 1);
        uint256 registeredIdBefore = launcher.lastRegisteredUniqueId();
        uint256 externalInfoIdBefore = launcher.lastExternalInfoUniqueId();

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrarOmnichain.MemeverseReplicationFailed(
            bytes32("guid"), abi.encodeWithSelector(IMemeverseLauncher.RegistrationExpired.selector), param.symbol
        );
        registrar.lzReceive(_centerOrigin(1), bytes32("guid"), abi.encode(param), address(0), "");

        assertEq(
            launcher.lastRegisteredUniqueId(), registeredIdBefore, "an absorbed stale delivery must never register"
        );
        assertEq(
            launcher.lastExternalInfoUniqueId(),
            externalInfoIdBefore,
            "the external-info call must not run after a failed registration"
        );
    }

    /// @notice Test the retryable set: transient spoke failures rethrow verbatim, the packet stays deliverable.
    /// @dev Table-driven over all five spoke retryable selectors. Each row injects the bare selector as the
    ///      launcher's revert data so the failure surfaces inside the execution call; the delivery must revert
    ///      with the SAME selector byte-for-byte (raw low-level call pins the full revert data) and must not
    ///      emit `MemeverseReplicationFailed` (recorded-logs scan) — the packet stays in LayerZero's retry
    ///      loop instead of being silently absorbed. Clearing the injection and re-delivering the same
    ///      message must then register, proving a retry actually succeeds once the transient condition is
    ///      gone. Unlike the hub list, `InvalidOmnichainId` rethrows here (registry wiring is fixable) while
    ///      `InsufficientLzFee` is absent (the spoke receive path pays no LayerZero fee).
    function testSpokeRetryableRethrows() external {
        bytes4[] memory retryableSelectors = new bytes4[](5);
        retryableSelectors[0] = PausableUpgradeable.EnforcedPause.selector;
        retryableSelectors[1] = IMemeverseLauncher.LaunchImplNotSet.selector;
        retryableSelectors[2] = IMemeverseRegistrationCenter.PermissionDenied.selector;
        retryableSelectors[3] = IMemeverseLauncher.ZeroInput.selector;
        retryableSelectors[4] = IMemeverseLauncher.InvalidOmnichainId.selector;

        for (uint256 i = 0; i < retryableSelectors.length; ++i) {
            bytes4 selector = retryableSelectors[i];
            IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
            bytes memory message = abi.encode(param);
            uint256 registeredIdBefore = launcher.lastRegisteredUniqueId();

            launcher.setRegisterMemeverseRevertData(abi.encodePacked(selector), true);
            vm.recordLogs();
            vm.prank(address(endpoint));
            (bool ok, bytes memory ret) = address(registrar)
                .call(
                    abi.encodeCall(
                        registrar.lzReceive, (_centerOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), "")
                    )
                );

            assertFalse(ok, "a retryable member must rethrow (the delivery reverts)");
            assertEq(ret, abi.encodePacked(selector), "the rethrown reason must carry the member selector verbatim");
            assertFalse(
                _logsContainReplicationFailed(vm.getRecordedLogs()),
                "the rethrow path must not emit MemeverseReplicationFailed"
            );
            assertEq(
                launcher.lastRegisteredUniqueId(),
                registeredIdBefore,
                "no registration may run while the failure rethrows"
            );

            // Same packet, transient condition cleared: the retry registers.
            launcher.setRegisterMemeverseRevertData("", false);
            vm.prank(address(endpoint));
            registrar.lzReceive(_centerOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), "");
            assertEq(
                launcher.lastRegisteredUniqueId(), param.uniqueId, "the cleared packet must register on re-delivery"
            );
        }
    }

    /// @notice Test selector routing: every custom error of the center, launcher, and registrar interfaces
    ///         routes to the direction the spoke retryable list prescribes.
    /// @dev Selector-collision regression, same table-driven method as the hub's routing map: names shared
    ///      across interfaces (`InvalidLength`, `ZeroInput`, `PermissionDenied`, `InvalidOmnichainId`) route
    ///      by selector, not by declaring interface, so the table pins each side explicitly. The spoke list
    ///      intentionally differs from the hub's in both directions: `InvalidOmnichainId` rethrows here
    ///      (the hub absorbs it) and `InsufficientLzFee` is absorbed here (the hub retries it — the spoke
    ///      receive path has no value pipe to top up). Each row injects the bare selector as the launcher's
    ///      revert data; routing reads bytes4(reason) only, so argless 4-byte payloads cover the
    ///      arg-carrying errors too.
    function testSpokeSelectorRoutingMap() external {
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();
        bytes memory message = abi.encode(param);

        bytes4[] memory rethrowSelectors = new bytes4[](9);
        rethrowSelectors[0] = PausableUpgradeable.EnforcedPause.selector; // launcher's OZ pausing base
        rethrowSelectors[1] = IMemeverseLauncher.LaunchImplNotSet.selector;
        rethrowSelectors[2] = IMemeverseRegistrationCenter.PermissionDenied.selector;
        rethrowSelectors[3] = IMemeverseLauncher.PermissionDenied.selector; // same selector, launcher side
        rethrowSelectors[4] = IMemeverseRegistrarAtLocal.PermissionDenied.selector; // ditto, registrar side
        rethrowSelectors[5] = IMemeverseLauncher.ZeroInput.selector;
        rethrowSelectors[6] = IMemeverseRegistrationCenter.ZeroInput.selector; // same selector, center side
        rethrowSelectors[7] = IMemeverseLauncher.InvalidOmnichainId.selector; // spoke rethrows; hub absorbs
        rethrowSelectors[8] = IMemeverseRegistrationCenter.InvalidOmnichainId.selector; // ditto, center side

        for (uint256 i = 0; i < rethrowSelectors.length; ++i) {
            launcher.setRegisterMemeverseRevertData(abi.encodePacked(rethrowSelectors[i]), true);
            vm.prank(address(endpoint));
            vm.expectRevert(rethrowSelectors[i]);
            registrar.lzReceive(_centerOrigin(uint64(i + 1)), bytes32("guid"), message, address(0), "");
        }

        bytes4[] memory absorbSelectors = new bytes4[](33);
        absorbSelectors[0] = IMemeverseRegistrarOmnichain.InsufficientLzFee.selector; // hub retries; spoke absorbs
        absorbSelectors[1] = IMemeverseRegistrationCenter.InvalidUAsset.selector;
        absorbSelectors[2] = IMemeverseRegistrationCenter.InvalidInput.selector;
        absorbSelectors[3] = IMemeverseRegistrationCenter.InvalidLength.selector;
        absorbSelectors[4] = IMemeverseRegistrationCenter.InvalidDurationDays.selector;
        absorbSelectors[5] = IMemeverseRegistrationCenter.SymbolNotUnlock.selector;
        absorbSelectors[6] = IMemeverseRegistrationCenter.UpgradeEndpointMismatch.selector;
        absorbSelectors[7] = IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector;
        absorbSelectors[8] = IMemeverseRegistrationCenter.UpgradeTargetCodeNotReady.selector;
        absorbSelectors[9] = IMemeverseLauncher.InvalidLength.selector; // same selector as the center's, still absorbed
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
        absorbSelectors[25] = IMemeverseLauncher.FundBasedAmountTooHigh.selector;
        absorbSelectors[26] = IMemeverseLauncher.TotalGenesisFundsTooHigh.selector;
        absorbSelectors[27] = IMemeverseLauncher.VirtualAssetsTooLow.selector;
        absorbSelectors[28] = IMemeverseLauncher.SettlementImplNotSet.selector;
        absorbSelectors[29] = IMemeverseLauncher.LiquidityImplNotSet.selector;
        absorbSelectors[30] = IMemeverseLauncher.RegistrationExpired.selector; // the spoke's natural absorb
        absorbSelectors[31] = ICrossChainSendErrors.DustAmount.selector; // launcher's cross-chain send guard
        absorbSelectors[32] = IMemeverseRegistrarAtLocal.ZeroAddress.selector;

        for (uint256 i = 0; i < absorbSelectors.length; ++i) {
            bytes memory reason = abi.encodePacked(absorbSelectors[i]);
            launcher.setRegisterMemeverseRevertData(reason, true);
            vm.prank(address(endpoint));
            vm.expectEmit(true, false, false, true);
            emit IMemeverseRegistrarOmnichain.MemeverseReplicationFailed(bytes32("guid"), reason, param.symbol);
            registrar.lzReceive(
                _centerOrigin(uint64(rethrowSelectors.length + i + 1)), bytes32("guid"), message, address(0), ""
            );
            assertEq(
                launcher.lastRegisteredUniqueId(), 0, "an absorbed selector must never reach the registration path"
            );
        }
    }

    /// @notice Test an empty revert reason is never absorbed: a bare revert() rethrows the delivery.
    /// @dev A reason shorter than 4 bytes carries no selector to route on — absorbing it would silently
    ///      eat unknown failure classes, so the default flips to rethrow and the packet stays in the
    ///      LayerZero retry loop.
    function testSpokeEmptyReasonRethrows() external {
        launcher.setRegisterMemeverseRevertData(bytes(""), true);
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();

        vm.recordLogs();
        vm.prank(address(endpoint));
        (bool ok, bytes memory ret) = address(registrar)
            .call(
                abi.encodeCall(
                    registrar.lzReceive, (_centerOrigin(1), bytes32("guid"), abi.encode(param), address(0), "")
                )
            );

        assertFalse(ok, "an empty reason must rethrow (the delivery reverts)");
        assertEq(ret, bytes(""), "the rethrown reason must stay empty");
        assertFalse(
            _logsContainReplicationFailed(vm.getRecordedLogs()),
            "the rethrow path must not emit MemeverseReplicationFailed"
        );
        assertEq(launcher.lastRegisteredUniqueId(), 0, "no registration may run while the failure rethrows");
    }

    /// @notice Test an unknown custom error is absorbed with the event only (default direction).
    /// @dev `UnknownMockFailure` is declared nowhere in the protocol, so the routing tables cannot match
    ///      it: the spoke's default direction must absorb — deliver without reverting, emit
    ///      `MemeverseReplicationFailed` carrying the raw reason and the param symbol, and never reach the
    ///      registration path.
    function testSpokeUnknownAbsorbed() external {
        launcher.setRegisterMemeverseRevertData(
            abi.encodeWithSelector(MockOmnichainLauncher.UnknownMockFailure.selector), true
        );
        IMemeverseRegistrar.MemeverseParam memory param = _memeverseParam();

        vm.prank(address(endpoint));
        vm.expectEmit(true, false, false, true);
        emit IMemeverseRegistrarOmnichain.MemeverseReplicationFailed(
            bytes32("guid"), abi.encodeWithSelector(MockOmnichainLauncher.UnknownMockFailure.selector), param.symbol
        );
        registrar.lzReceive(_centerOrigin(1), bytes32("guid"), abi.encode(param), address(0), "");

        assertEq(launcher.lastRegisteredUniqueId(), 0, "an absorbed unknown failure must never register");
    }

    /// @notice Test renounceOwnership is permanently disabled (never-renounceable repo invariant).
    /// @dev The error is declared on the shared `OutrunOAppUpgradeable` base the registrar inherits
    ///      (single declaration — re-declaring it elsewhere alongside the inherited base copy is
    ///      compile Error 9097); qualified error lookup resolves on the declaring contract, hence
    ///      the base-qualified selector.
    function testRenounceOwnershipIsDisabled() external {
        vm.prank(OWNER);
        vm.expectRevert(OutrunOAppUpgradeable.OwnershipRenounceDisabled.selector);
        registrar.renounceOwnership();
    }

    /// @notice Test initialize cannot be re-run on the proxy (initializer guard).
    function testInitializeCannotBeRerun() external {
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        registrar.initialize(OWNER);
    }

    /// @notice Test the UUPS path: owner-gated, constructor-burned immutables drift-guarded, storage
    ///         and behavior preserved across a valid upgrade.
    /// @dev Four immutables are shared by every upgrade (endpoint, launcher, center eid, center chain
    ///      id); an implementation built with any of them different is rejected fail-closed with its
    ///      named guard. Unreadable/unready targets are likewise rejected with the probe's named
    ///      errors (codeless -> `UpgradeTargetCodeNotReady`, endpoint getter missing ->
    ///      `UpgradeEndpointUnreadable`, immutable getters missing -> `UpgradeImmutablesUnreadable`),
    ///      mirroring the center's upgrade tests. A same-quartet implementation upgrades cleanly and
    ///      the ERC-7201 gas schedule plus the quote path survive.
    function testUpgradePathOwnerGatedAndImmutablesDriftGuarded() external {
        MemeverseRegistrarOmnichainUpgradeable validImpl2 = new MemeverseRegistrarOmnichainUpgradeable(
            address(endpoint), address(launcher), CENTER_EID, CENTER_CHAIN_ID
        );
        MemeverseRegistrarOmnichainUpgradeable driftedEndpoint =
            new MemeverseRegistrarOmnichainUpgradeable(address(0xBAD1), address(launcher), CENTER_EID, CENTER_CHAIN_ID);
        MemeverseRegistrarOmnichainUpgradeable driftedLauncher =
            new MemeverseRegistrarOmnichainUpgradeable(address(endpoint), address(0xBAD2), CENTER_EID, CENTER_CHAIN_ID);
        MemeverseRegistrarOmnichainUpgradeable driftedEid = new MemeverseRegistrarOmnichainUpgradeable(
            address(endpoint), address(launcher), CENTER_EID + 1, CENTER_CHAIN_ID
        );
        MemeverseRegistrarOmnichainUpgradeable driftedChainId = new MemeverseRegistrarOmnichainUpgradeable(
            address(endpoint), address(launcher), CENTER_EID, CENTER_CHAIN_ID + 1
        );

        // Non-owner upgrade fails at the owner gate.
        address attacker = address(0x999);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("OwnableUnauthorizedAccount(address)")), attacker));
        registrar.upgradeToAndCall(address(validImpl2), "");

        // Drifted constructor-burned immutables are rejected with their named guards.
        vm.startPrank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseRegistrationCenter.UpgradeEndpointMismatch.selector, address(endpoint), address(0xBAD1)
            )
        );
        registrar.upgradeToAndCall(address(driftedEndpoint), "");
        vm.expectRevert(
            abi.encodeWithSelector(
                MemeverseRegistrarOmnichainUpgradeable.UpgradeLauncherMismatch.selector, address(launcher)
            )
        );
        registrar.upgradeToAndCall(address(driftedLauncher), "");
        vm.expectRevert(
            abi.encodeWithSelector(MemeverseRegistrarOmnichainUpgradeable.UpgradeCenterEidMismatch.selector, CENTER_EID)
        );
        registrar.upgradeToAndCall(address(driftedEid), "");
        vm.expectRevert(
            abi.encodeWithSelector(
                MemeverseRegistrarOmnichainUpgradeable.UpgradeCenterChainIdMismatch.selector, CENTER_CHAIN_ID
            )
        );
        registrar.upgradeToAndCall(address(driftedChainId), "");

        // Probe branches: codeless / endpoint-unreadable / immutable-unreadable targets each fail
        // closed with their named error, never a bare revert.
        address codelessTarget = address(0xDEAD);
        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseRegistrationCenter.UpgradeTargetCodeNotReady.selector, codelessTarget)
        );
        registrar.upgradeToAndCall(codelessTarget, "");

        RegistrarEndpointGetterMissingShell endpointMissing = new RegistrarEndpointGetterMissingShell();
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseRegistrationCenter.UpgradeEndpointUnreadable.selector, address(endpointMissing)
            )
        );
        registrar.upgradeToAndCall(address(endpointMissing), "");

        RegistrarImmutableGettersMissingShell immutablesMissing =
            new RegistrarImmutableGettersMissingShell(address(endpoint));
        vm.expectRevert(
            abi.encodeWithSelector(
                MemeverseRegistrarOmnichainUpgradeable.UpgradeImmutablesUnreadable.selector, address(immutablesMissing)
            )
        );
        registrar.upgradeToAndCall(address(immutablesMissing), "");

        // Same-quartet implementation upgrades cleanly; ERC-7201 storage and quote behavior survive.
        registrar.upgradeToAndCall(address(validImpl2), "");
        vm.stopPrank();

        (uint80 base, uint80 local, uint80 omnichain) = registrar.registrationGasLimit();
        assertEq(base, 100, "gas schedule must survive the upgrade");
        assertEq(local, 10, "gas schedule must survive the upgrade");
        assertEq(omnichain, 20, "gas schedule must survive the upgrade");

        endpoint.setQuotedNativeFee(0.5 ether);
        assertEq(registrar.quoteRegister(_registrationParam(), 1), 0.5 ether, "quote path must survive the upgrade");
    }

    /// @dev Reads the first 32-byte word of a `bytes memory` blob. Memory slices are unsupported in
    ///      Solidity, so a direct word load stands in: `bytes` layout is [length][data], so skipping
    ///      one word reaches the data start.
    function _firstWord(bytes memory data) internal pure returns (bytes32 word) {
        assembly {
            word := mload(add(data, 32))
        }
    }

    /// @notice Inbound origin shaped like a center-sourced replication packet.
    /// @dev `0xBEEF` is the peer address configured for `CENTER_EID` in `setUp`.
    /// @param nonce Distinguishes deliveries so each one mirrors a distinct LayerZero packet.
    function _centerOrigin(uint64 nonce) internal pure returns (Origin memory) {
        return Origin({srcEid: CENTER_EID, sender: bytes32(uint256(uint160(address(0xBEEF)))), nonce: nonce});
    }

    /// @notice Whether the recorded logs contain any `MemeverseReplicationFailed` emission by the registrar.
    /// @dev Negative-space pin for rethrow rows: cheatcode-recorded logs survive the delivery revert, so
    ///      an empty scan proves the rethrow branch never emitted the absorb event before reverting.
    function _logsContainReplicationFailed(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (
                logs[i].topics.length != 0 && logs[i].emitter == address(registrar)
                    && logs[i].topics[0] == IMemeverseRegistrarOmnichain.MemeverseReplicationFailed.selector
            ) {
                return true;
            }
        }
        return false;
    }

    function _registrationParam() internal view returns (IMemeverseRegistrationCenter.RegistrationParam memory param) {
        param.name = "Memeverse";
        param.symbol = "OMEME";
        param.uri = "ipfs://omemeverse";
        param.desc = "Omnichain Memeverse";
        param.communities = new string[](1);
        param.communities[0] = "https://omemeverse.example";
        param.durationDays = 3;
        param.omnichainIds = new uint32[](3);
        param.omnichainIds[0] = CENTER_CHAIN_ID;
        param.omnichainIds[1] = uint32(block.chainid);
        param.omnichainIds[2] = 202;
        param.uAsset = address(0x7777);
        param.flashGenesis = true;
    }

    function _memeverseParam() internal view returns (IMemeverseRegistrar.MemeverseParam memory param) {
        IMemeverseRegistrationCenter.RegistrationParam memory registrationParam = _registrationParam();
        param.name = registrationParam.name;
        param.symbol = registrationParam.symbol;
        param.uri = registrationParam.uri;
        param.desc = registrationParam.desc;
        param.communities = registrationParam.communities;
        param.uniqueId = 5678;
        param.endTime = uint64(block.timestamp + 3 days);
        param.unlockTime = uint64(block.timestamp + 8 days);
        param.omnichainIds = registrationParam.omnichainIds;
        param.uAsset = registrationParam.uAsset;
        param.flashGenesis = registrationParam.flashGenesis;
    }
}
