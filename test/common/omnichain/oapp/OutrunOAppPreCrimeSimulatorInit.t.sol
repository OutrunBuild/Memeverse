// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppReceiver.sol";
import {IOAppPreCrimeSimulator} from "@layerzerolabs/oapp-evm/contracts/precrime/interfaces/IOAppPreCrimeSimulator.sol";

import {OutrunOwnable} from "../../../../src/common/access/OutrunOwnable.sol";
import {OAppPreCrimeSimulatorHarness} from "../../../mocks/infrastructure/OAppPreCrimeSimulatorHarness.sol";
import {MockPreCrimeCaller} from "../../../mocks/common/PreCrimeMocks.sol";

/// @title OutrunOAppPreCrimeSimulatorInitTest
/// @notice Coverage for the PreCrime simulator adapter. The simulator's pure logic (peer-skip, OnlySelf guard,
///         SimulationResult revert) is verbatim from LayerZero's `OAppPreCrimeSimulator`; this suite targets the
///         adapter-divergence surface unique to this repo — ERC-7201 storage reads/writes, `OutrunOwnableInit`-
///         based `onlyOwner`, and the init hook — plus thin regression on the inherited branches now wired into
///         the production OFT inheritance chain.
contract OutrunOAppPreCrimeSimulatorInitTest is Test {
    using Clones for address;

    address internal constant OWNER = address(0xABCD);
    address internal constant NON_OWNER = address(0xDEAD);
    uint32 internal constant SRC_EID = 101;
    bytes32 internal constant PEER = bytes32(uint256(uint160(address(0xBEEF))));

    OAppPreCrimeSimulatorHarness internal implementation;
    OAppPreCrimeSimulatorHarness internal harness;
    MockPreCrimeCaller internal preCrimeCaller;

    /// @notice Set up: clone the harness (exercises the minimal-proxy init path the production OFT uses) and a
    ///         mock verifier used as the preCrime address.
    function setUp() external {
        implementation = new OAppPreCrimeSimulatorHarness();
        harness = OAppPreCrimeSimulatorHarness(address(implementation).clone());
        harness.initialize(OWNER);
        preCrimeCaller = new MockPreCrimeCaller(bytes("sim-result"));
    }

    // ----------------------------------------------------------------------------------------------
    // Adapter-divergence surface (high value: repo-specific ERC-7201 storage + OutrunOwnableInit wiring)
    // ----------------------------------------------------------------------------------------------

    /// @notice `preCrime()` reads the simulator's dedicated storage slot, so it must return address(0) before
    ///         any set. Guards against a slot-collision or init bug silently seeding a non-zero value.
    function testPreCrimeReadsZeroBeforeSet() external {
        assertEq(harness.preCrime(), address(0));
    }

    /// @notice `oApp()` returns the clone's own address. The adapter inherits this verbatim, but it is the
    ///         value the PreCrime implementation uses as the simulation target, so a proxy-storage bug here
    ///         would misroute simulation.
    function testOAppReturnsSelfAddress() external {
        assertEq(harness.oApp(), address(harness));
    }

    /// @notice `setPreCrime` is `onlyOwner` resolved through `OutrunOwnableInit` (not OZ Ownable). A non-owner
    ///         must revert with the ownable error; this confirms the adapter's owner check is wired to the
    ///         initialized owner, not a stale/zero owner.
    function testSetPreCrimeRevertsForNonOwner() external {
        vm.prank(NON_OWNER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, NON_OWNER));
        harness.setPreCrime(address(preCrimeCaller));
    }

    /// @notice Owner sets the preCrime address: storage-slot write + `PreCrimeSet` event + getter reflects it.
    ///         This is the core adapter write path — the slot must be the simulator's dedicated location, not a
    ///         collided one.
    function testOwnerSetPreCrimeWritesSlotAndEmits() external {
        vm.prank(OWNER);
        vm.expectEmit(true, true, true, true);
        emit IOAppPreCrimeSimulator.PreCrimeSet(address(preCrimeCaller));
        harness.setPreCrime(address(preCrimeCaller));

        assertEq(harness.preCrime(), address(preCrimeCaller));
    }

    /// @notice Owner can re-set (incl. to address(0)); confirms the slot write is idempotent and not locked to
    ///         a one-shot init.
    function testOwnerCanResetPreCrimeToZero() external {
        vm.startPrank(OWNER);
        harness.setPreCrime(address(preCrimeCaller));
        harness.setPreCrime(address(0));
        vm.stopPrank();

        assertEq(harness.preCrime(), address(0));
    }

    // ----------------------------------------------------------------------------------------------
    // Inherited-branch regression (thin: pure logic is verbatim upstream; here it is first wired into the
    // production OFT inheritance chain, so we assert the branches behave as documented)
    // ----------------------------------------------------------------------------------------------

    /// @notice `lzReceiveSimulate` rejects any caller that is not `address(this)`. The guard is inherited from
    ///         upstream; this asserts it survives the adapter's storage/init reshape.
    function testLzReceiveSimulateRevertsWhenCallerIsNotSelf() external {
        Origin memory origin = _origin(PEER);
        vm.expectRevert(IOAppPreCrimeSimulator.OnlySelf.selector);
        harness.lzReceiveSimulate(origin, bytes32("guid"), bytes("msg"), address(0), "");
    }

    // ----------------------------------------------------------------------------------------------
    // Helpers
    // ----------------------------------------------------------------------------------------------

    function _origin(bytes32 sender) internal pure returns (Origin memory) {
        return Origin({srcEid: SRC_EID, sender: sender, nonce: 1});
    }
}
