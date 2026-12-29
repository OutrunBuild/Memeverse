// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {ERC20Harness} from "../../mocks/infrastructure/ERC20Harness.sol";

contract OutrunERC20InitTest is Test {
    using Clones for address;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    ERC20Harness internal implementation;
    ERC20Harness internal token;

    /// @notice Set up.
    function setUp() external {
        implementation = new ERC20Harness();
        token = ERC20Harness(address(implementation).clone());
        token.initialize("Base Token", "BASE");
    }

    /// @notice Test infinite allowance is not decremented by transferFrom.
    function testInfiniteAllowanceNotDecrementedByTransferFrom() external {
        token.mintTest(ALICE, 100 ether);

        vm.prank(ALICE);
        token.approve(BOB, type(uint256).max);
        assertEq(token.allowance(ALICE, BOB), type(uint256).max);

        vm.prank(BOB);
        _assertTransferFrom(token, ALICE, BOB, 50 ether);
        assertEq(token.allowance(ALICE, BOB), type(uint256).max);
        assertEq(token.balanceOf(ALICE), 50 ether);
        assertEq(token.balanceOf(BOB), 50 ether);
    }

    /// @notice Test burn reduces supply.
    function testBurnReducesSupply() external {
        token.mintTest(ALICE, 4 ether);
        token.burnTest(ALICE, 1 ether);

        assertEq(token.totalSupply(), 3 ether);
        assertEq(token.balanceOf(ALICE), 3 ether);
    }

    /// @notice Assert transfer from.
    /// @param erc20 See implementation.
    /// @param from See implementation.
    /// @param to See implementation.
    /// @param amount See implementation.
    function _assertTransferFrom(ERC20Harness erc20, address from, address to, uint256 amount) internal {
        assertTrue(erc20.transferFrom(from, to, amount));
    }
}
