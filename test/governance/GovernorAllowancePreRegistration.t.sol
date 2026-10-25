// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {IVotes} from "@openzeppelin/contracts/governance/utils/IVotes.sol";

import {MemecoinDaoGovernorUpgradeable} from "../../src/governance/MemecoinDaoGovernorUpgradeable.sol";
import {GovernanceCycleIncentivizerUpgradeable} from "../../src/governance/GovernanceCycleIncentivizerUpgradeable.sol";
import {MockGovernorVotesToken} from "../mocks/governance/GovernanceMocks.sol";

/// @title GovernorAllowancePreRegistrationTest
/// @notice Characterizes the cross-proposal allowance sequence the treasury guard cannot see.
/// @dev `_enforceTreasuryAllowanceGuard` inspects only the approve operations inside the *current*
///      execution and only for tokens registered *at that moment*. `recordTreasuryTokenRegistration`
///      stores no registration state and `_registerTreasuryToken` only seeds a balance snapshot.
///      Therefore: an approve to an arbitrary spender executed while the token is unregistered survives
///      registration, and no later guard revisits it. That allowance can then be spent by the spender
///      outside any governance execution, which bypasses the per-execution balance-ratio cap.
///
///      These tests pin the current behaviour so a future change to the registration seeding or the
///      guard's scan scope has a regression witness. They do not assert the behaviour is desirable.
contract GovernorAllowancePreRegistrationTest is Test {
    address internal constant ALICE = address(0xA11CE);
    address internal constant ATTACKER = address(0xBAD);

    MemecoinDaoGovernorUpgradeable internal governor;
    GovernanceCycleIncentivizerUpgradeable internal incentivizer;
    MockGovernorVotesToken internal votesToken;

    function setUp() external {
        votesToken = new MockGovernorVotesToken();
        votesToken.setVotes(ALICE, 100 ether);

        incentivizer = GovernanceCycleIncentivizerUpgradeable(
            address(new UnsafeUninitializedProxy(address(new GovernanceCycleIncentivizerUpgradeable()), bytes("")))
        );

        governor = MemecoinDaoGovernorUpgradeable(
            payable(address(
                    new ERC1967Proxy(
                        address(new MemecoinDaoGovernorUpgradeable()),
                        abi.encodeCall(
                            MemecoinDaoGovernorUpgradeable.initialize,
                            (
                                "Memecoin DAO",
                                IVotes(address(votesToken)),
                                0,
                                5,
                                1 ether,
                                10,
                                address(incentivizer),
                                0,
                                0,
                                1000,
                                6000
                            )
                        )
                    )
                ))
        );

        incentivizer.initialize(address(governor), new address[](0));
    }

    /// @notice An approve executed before the token is registered survives the later registration, and the
    ///         spender can drain the governor's balance outside governance.
    /// @dev This is the end-to-end witness: approve (unregistered) -> register (standalone proposal) ->
    ///      spender calls transferFrom directly, with no governor execution involved. The per-execution
    ///      spend-ratio cap never runs on that transferFrom, so the documented cap does not bound it.
    function testApprovalGrantedBeforeRegistrationSurvivesAndIsSpendable() external {
        MockERC20 token = new MockERC20("Late Token", "LATE", 18);
        token.mint(address(governor), 1000 ether);

        // Step 1: while unregistered, grant the attacker an unlimited allowance.
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _singleCall(address(token), abi.encodeCall(IERC20.approve, (ATTACKER, 1000 ether)));
        _proposePassAndExecute(targets, values, calldatas, "pre-registration-approve");

        assertEq(token.allowance(address(governor), ATTACKER), 1000 ether, "allowance created while unregistered");

        // Step 2: register the same token through a standalone governance execution.
        (targets, values, calldatas) = _singleCall(
            address(incentivizer),
            abi.encodeCall(GovernanceCycleIncentivizerUpgradeable.registerTreasuryToken, (address(token)))
        );
        _proposePassAndExecute(targets, values, calldatas, "register-late-token");

        assertTrue(incentivizer.isTreasuryToken(1, address(token)), "token is now registered");
        assertEq(
            token.allowance(address(governor), ATTACKER),
            1000 ether,
            "registration does not clear the pre-existing allowance"
        );

        // Step 3: the spender drains the treasury with a plain ERC20 transferFrom — no execution, no cap.
        vm.prank(ATTACKER);
        token.transferFrom(address(governor), ATTACKER, 1000 ether);

        assertEq(token.balanceOf(ATTACKER), 1000 ether, "attacker drained the full treasury balance");
        assertEq(token.balanceOf(address(governor)), 0, "governor treasury emptied");
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _proposeAndPass(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description
    ) internal returns (uint256 proposalId) {
        vm.prank(ALICE);
        proposalId = governor.propose(targets, values, calldatas, description);
        vm.warp(block.timestamp + 1);
        vm.prank(ALICE);
        governor.castVote(proposalId, 1);
        vm.warp(block.timestamp + governor.votingPeriod() + 1);
    }

    function _proposePassAndExecute(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description
    ) internal {
        _proposeAndPass(targets, values, calldatas, description);
        governor.execute(targets, values, calldatas, keccak256(bytes(description)));
    }

    function _singleCall(address target, bytes memory data)
        internal
        pure
        returns (address[] memory targets, uint256[] memory values, bytes[] memory calldatas)
    {
        targets = new address[](1);
        values = new uint256[](1);
        calldatas = new bytes[](1);
        targets[0] = target;
        calldatas[0] = data;
    }
}

/// @title UnsafeUninitializedProxy
/// @notice Test-only ERC1967Proxy deployable without an initializer call: the incentivizer and governor
///         each reference the other's address at initialize time, so one proxy must be deployed first.
contract UnsafeUninitializedProxy is ERC1967Proxy {
    constructor(address implementation, bytes memory data) ERC1967Proxy(implementation, data) {}

    function _unsafeAllowUninitialized() internal pure override returns (bool) {
        return true;
    }
}
