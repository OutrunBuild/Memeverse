// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MemePol} from "../../src/token/MemePol.sol";
import {YieldDispatcherUpgradeable} from "../../src/verse/YieldDispatcherUpgradeable.sol";
import {OutrunOwnable} from "../../src/common/access/OutrunOwnable.sol";
import {MockOAppCoreEndpoint} from "../mocks/common/CommonMocks.sol";

/// @title MemePolBurnAllowanceTest
/// @notice Pins the allowance dimension of the third-party POL burn.
/// @dev `MemePol.burn(address,uint256)` is permissionless: any caller may burn another holder's POL, and
///      `_spendAllowance` is the only thing standing between that entry point and an arbitrary holder's
///      balance. The launcher relies on this exact path when it burns a holder's POL during
///      `redeemMemecoinLiquidity` (the proxy is the spender under delegatecall), so a regression that drops
///      the allowance spend would let anyone destroy any holder's POL.
contract MemePolBurnAllowanceTest is Test {
    using Clones for address;

    address internal constant MEMECOIN = address(0xABCD);
    address internal constant LAUNCHER = address(0xBEEF);
    address internal constant DELEGATE = address(0xCAFE);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    MemePol internal memePol;

    function setUp() external {
        MockOAppCoreEndpoint endpoint = new MockOAppCoreEndpoint();
        MemePol implementation = new MemePol(address(endpoint));
        memePol = MemePol(address(implementation).clone());
        memePol.initialize("POL-MEME", "POLM", MEMECOIN, LAUNCHER, DELEGATE);

        vm.prank(LAUNCHER);
        memePol.mint(ALICE, 10 ether);
    }

    /// @notice A third party with no allowance cannot burn the holder's POL.
    /// @dev Without the allowance spend this call would succeed and destroy 5 POL owned by ALICE. The
    ///      revert is the whole assertion: any state change is rolled back with it.
    function testBurnFrom_RevertsWithoutAllowance() external {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, BOB, 0, 5 ether));
        memePol.burn(ALICE, 5 ether);
    }

    /// @notice An allowance smaller than the burn amount is rejected instead of partially spending it.
    /// @dev The exact shortfall is pinned so an unrelated guard cannot mask a regression here. The error
    ///      itself names spender, current allowance, and required amount, so the revert's cause is
    ///      self-evident; the happy-path spend is covered by `MemePol.t.sol`'s approved-spender test.
    function testBurnFrom_RevertsWhenAllowanceIsInsufficient() external {
        vm.prank(ALICE);
        memePol.approve(BOB, 3 ether);

        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, BOB, 3 ether, 5 ether));
        memePol.burn(ALICE, 5 ether);
    }

    /// @notice A self-burn through the two-argument overload skips the allowance check entirely.
    /// @dev Distinct from `MemePol.t.sol`'s single-argument `burn(uint256)` self-burn (a different function
    ///      that never reaches `_spendAllowance`): this pins the `msg.sender == account` skip branch inside
    ///      `burn(address,uint256)`, which the launcher's settlement self-burns rely on to need no
    ///      self-allowance.
    function testBurnFrom_SelfBurnNeedsNoAllowance() external {
        assertEq(memePol.allowance(ALICE, ALICE), 0, "precondition: no self allowance");

        vm.prank(ALICE);
        memePol.burn(ALICE, 4 ether);

        assertEq(memePol.balanceOf(ALICE), 6 ether, "self burn applied");
    }
}

/// @title YieldDispatcherGasDustTest
/// @notice Covers the dispatcher's native-dust recovery path.
/// @dev `lzCompose` is payable so the LayerZero endpoint can deliver a native drop with a compose message.
///      That value lands in the dispatcher, which has no other way to move ETH: `removeGasDust` is the sole
///      recovery path. The launcher and registration center both have tests for their equivalent function;
///      the dispatcher had none, so a broken sweep would strand every compose native drop permanently.
contract YieldDispatcherGasDustTest is Test {
    address internal constant OWNER = address(0xABCD);
    address internal constant LOCAL_ENDPOINT = address(0xE11D);
    address internal constant LAUNCHER = address(0x2222);
    address internal constant TREASURY = address(0x7EAE);
    address internal constant RECEIVER = address(0xBEEF);
    address internal constant OUTSIDER = address(0xBAD);

    YieldDispatcherUpgradeable internal dispatcher;

    function setUp() external {
        YieldDispatcherUpgradeable impl = new YieldDispatcherUpgradeable();
        dispatcher = YieldDispatcherUpgradeable(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeCall(YieldDispatcherUpgradeable.initialize, (OWNER, LOCAL_ENDPOINT, LAUNCHER, TREASURY))
                )
            )
        );
    }

    /// @notice Only the owner may sweep native dust.
    /// @dev With no access control, anyone could front-run the intended sweep and take the stranded ETH.
    function testRemoveGasDust_RevertsForNonOwner() external {
        vm.deal(address(dispatcher), 1 ether);

        vm.prank(OUTSIDER);
        vm.expectRevert(abi.encodeWithSelector(OutrunOwnable.OwnableUnauthorizedAccount.selector, OUTSIDER));
        dispatcher.removeGasDust(RECEIVER);
    }

    /// @notice ETH delivered with a compose message is fully recoverable by the owner.
    /// @dev Simulates the endpoint's native drop by dealing ETH to the dispatcher (its only ETH source), then
    ///      asserts the sweep moves the entire balance and leaves nothing behind.
    function testRemoveGasDust_SweepsComposeNativeDropToReceiver() external {
        uint256 dust = 0.75 ether;
        vm.deal(address(dispatcher), dust);

        vm.prank(OWNER);
        dispatcher.removeGasDust(RECEIVER);

        assertEq(RECEIVER.balance, dust, "receiver got the full dust");
        assertEq(address(dispatcher).balance, 0, "dispatcher drained");
    }

    /// @notice A zero balance sweep performs no transfer at all rather than a zero-value call.
    /// @dev The receiver rejects any zero-value call, so this only passes if `TokenHelper._transferOut`
    ///      short-circuits on `amount == 0` before making the call. A plain EOA receiver could not
    ///      distinguish that short-circuit from a successful zero-value transfer.
    function testRemoveGasDust_ZeroBalanceSkipsTransferEntirely() external {
        assertEq(address(dispatcher).balance, 0, "precondition: empty");
        ZeroValueRejectingReceiver receiver = new ZeroValueRejectingReceiver();

        vm.prank(OWNER);
        dispatcher.removeGasDust(address(receiver));

        assertEq(receiver.callCount(), 0, "no call reached the receiver");
    }
}

/// @notice Receiver that reverts on any zero-value call, making the `amount == 0` short-circuit observable.
contract ZeroValueRejectingReceiver {
    error ZeroValueCall();

    uint256 public callCount;

    receive() external payable {
        if (msg.value == 0) revert ZeroValueCall();
        callCount++;
    }
}
