// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {OutrunNoncesInit} from "../../../src/common/token/OutrunNoncesInit.sol";
import {NoncesHarness} from "../../mocks/infrastructure/NoncesHarness.sol";

contract OutrunNoncesInitTest is Test {
    using Clones for address;

    address internal constant ALICE = address(0xA11CE);

    NoncesHarness internal implementation;
    NoncesHarness internal harness;

    /// @notice Set up.
    function setUp() external {
        implementation = new NoncesHarness();
        harness = NoncesHarness(address(implementation).clone());
        harness.initialize();
    }

    /// @notice Test use checked nonce rejects unexpected nonce.
    function testUseCheckedNonceRejectsUnexpectedNonce() external {
        harness.useCheckedNonce(ALICE, 0);
        assertEq(harness.nonces(ALICE), 1);

        vm.expectRevert(abi.encodeWithSelector(OutrunNoncesInit.InvalidAccountNonce.selector, ALICE, 1));
        harness.useCheckedNonce(ALICE, 0);
    }
}
