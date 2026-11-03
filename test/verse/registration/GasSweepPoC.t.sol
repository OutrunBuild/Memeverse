// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {
    MemeverseRegistrationCenterUpgradeable
} from "../../../src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol";
import {IMemeverseRegistrationCenter} from "../../../src/verse/interfaces/IMemeverseRegistrationCenter.sol";
import {LzEndpointRegistry} from "../../../src/common/omnichain/LzEndpointRegistry.sol";
import {MockCenterEndpoint, MockCenterRegistrar} from "./MemeverseRegistrationCenter.t.sol";

/// @notice Gas-sweep disproof of the "calibrated low-gas delivery clears a healthy packet via the
///         stage-2 catch" attack claim. Delivers a VALID sender-wrapped registration message to the
///         real center via low-level `lzReceive` calls across the entire gas range (far below decode
///         cost through full success) and asserts the outcome is ALWAYS one of exactly two classes:
///         whole-call revert (packet stays deliverable) or full registration success. The claimed
///         third outcome — call succeeds with `RegistrationFailed` (absorb) and no registration —
///         must never appear: to starve the internal decode call the EVM 63/64 rule leaves the caller
///         frame less than 1/64 of the decode budget, which is below the catch body's own cost, so a
///         starved decode takes the whole delivery down with it instead of being absorbed.
/// @dev Permanent regression test: pins the property that a low-gas delivery can never absorb (and
///      thereby clear) a healthy packet, covering stage-2/stage-3 gas-boundary behavior. Measured
///      anchor (mock-calibrated): 1,121 sweep steps, 0 absorbs, revert-to-success transition
///      between gas 230,000 and 230,500.
interface ILzReceiveFace {
    function lzReceive(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address executor,
        bytes calldata extraData
    ) external;
}

contract GasSweepPoCTest is Test {
    address internal constant OWNER = address(0xABCD);
    address internal constant REMOTE_SENDER = address(0xFEED);
    uint32 internal constant SOURCE_EID = 401;

    MockCenterEndpoint internal endpoint;
    MockCenterRegistrar internal registrar;
    MemeverseRegistrationCenterUpgradeable internal center;

    bytes32 internal regTopic;
    bytes32 internal regFailedTopic;

    function setUp() external {
        endpoint = new MockCenterEndpoint();
        registrar = new MockCenterRegistrar();
        LzEndpointRegistry registry = new LzEndpointRegistry(OWNER);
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

        vm.startPrank(OWNER);
        center.setSupportedUAsset(address(0x7777), true);
        center.setDurationDaysRange(1, 10);
        center.setRegisterGasLimit(150);
        center.setPeer(SOURCE_EID, bytes32(uint256(uint160(address(registrar)))));
        vm.stopPrank();

        regTopic =
            keccak256("Registration(uint256,(string,string,string,string,string[],uint256,uint32[],address,bool))");
        regFailedTopic = keccak256("RegistrationFailed(bytes32,address,uint256,bytes,string)");

        vm.deal(address(endpoint), 1_000 ether);
    }

    function testGasSweepNeverAbsorbsAHealthyPacket() external {
        uint256 reverts;
        uint256 successes;
        uint256 absorbs; // claimed attack outcome: ok == true, RegistrationFailed emitted, no Registration
        uint256 firstSuccessGas;
        uint256 lastRevertGas;
        uint256 absorbWithZeroRefund;

        Origin memory origin =
            Origin({srcEid: SOURCE_EID, sender: bytes32(uint256(uint160(address(registrar)))), nonce: 1});

        vm.startPrank(address(endpoint));
        for (uint256 g = 40_000; g <= 600_000; g += 500) {
            // Unique symbol per iteration keeps every delivery a fresh, fully valid registration.
            IMemeverseRegistrationCenter.RegistrationParam memory param;
            param.name = "PoC";
            param.symbol = string(abi.encodePacked("S", vm.toString(g)));
            param.uri = "u";
            param.desc = "d";
            param.durationDays = 1;
            uint32[] memory ids = new uint32[](1);
            ids[0] = uint32(block.chainid); // local-only target: no remote fees, registrar mock branch
            param.omnichainIds = ids;
            param.uAsset = address(0x7777);
            param.flashGenesis = false;

            bytes memory message = abi.encode(REMOTE_SENDER, param);
            bytes memory data =
                abi.encodeCall(ILzReceiveFace.lzReceive, (origin, bytes32("guid"), message, address(0), ""));

            vm.recordLogs();
            (bool ok,) = address(center).call{gas: g, value: 0.05 ether}(data);
            Vm.Log[] memory logs = vm.getRecordedLogs();

            bool sawRegistration;
            bool sawAbsorb;
            uint256 refundAmount;
            for (uint256 i = 0; i < logs.length; i++) {
                if (logs[i].topics[0] == regTopic) {
                    sawRegistration = true;
                } else if (logs[i].topics[0] == regFailedTopic) {
                    sawAbsorb = true;
                    (, refundAmount,,) = abi.decode(logs[i].data, (address, uint256, bytes, string));
                }
            }

            if (ok && sawAbsorb && !sawRegistration) {
                absorbs++;
                if (refundAmount == 0) absorbWithZeroRefund++;
                console2.log("ATTACK WINDOW FOUND at gas:", g, "refundAmount:", refundAmount);
            } else if (ok && sawRegistration) {
                successes++;
                if (firstSuccessGas == 0) firstSuccessGas = g;
            } else if (!ok) {
                reverts++;
                lastRevertGas = g;
            } else {
                // Theoretically unreachable: ok == true with neither matched event. Reaching this
                // branch means the sweep found an unknown outcome class — the bump makes it fail.
                absorbs += 1000; // force assertion failure
            }
        }
        vm.stopPrank();

        uint256 iterations = ((600_000 - 40_000) / 500) + 1;
        console2.log("iterations  :", iterations);
        console2.log("reverts     :", reverts, "(packet stays alive)");
        console2.log("successes   :", successes);
        console2.log("absorbs     :", absorbs, "(claimed attack outcome)");
        console2.log("lastRevert  :", lastRevertGas);
        console2.log("firstSuccess:", firstSuccessGas);

        assertEq(absorbs, 0, "healthy packet was absorbed at some gas value - attack real");
        assertEq(absorbWithZeroRefund, 0, "zero-refund absorb observed");
        assertGt(successes, 0, "sweep never reached the success region - sweep invalid");
        // The revert and success regions must partition the sweep: every gas value is one or the other.
        assertEq(reverts + successes, iterations, "unclassified outcomes present");
    }
}
