// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {
    MessagingFee,
    MessagingReceipt,
    MessagingParams,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {IGenesisCredit} from "../../src/credit/interfaces/IGenesisCredit.sol";

/// @notice Minimal LayerZero endpoint stand-in supporting `setDelegate`, `quote`, and `send`.
contract MockGenesisCreditEndpoint {
    address public delegate;
    uint32 public lastDstEid;
    bytes32 public lastReceiver;
    bytes public lastMessage;
    bytes public lastOptions;
    address public lastRefundAddress;
    uint256 public lastNativeValue;
    uint256 public quoteNativeFee;
    bool public revertOnSetDelegate;

    function setRevertOnSetDelegate(bool revertOnSetDelegate_) external {
        revertOnSetDelegate = revertOnSetDelegate_;
    }

    function setDelegate(address delegate_) external {
        if (revertOnSetDelegate) revert("SET_DELEGATE_REVERTED");
        delegate = delegate_;
    }

    function setQuoteNativeFee(uint256 nativeFee) external {
        quoteNativeFee = nativeFee;
    }

    function quote(MessagingParams calldata params, address sender) external view returns (MessagingFee memory fee) {
        params;
        sender;
        fee = MessagingFee({nativeFee: quoteNativeFee, lzTokenFee: 0});
    }

    function send(MessagingParams calldata params, address refundAddress)
        external
        payable
        returns (MessagingReceipt memory receipt)
    {
        lastDstEid = params.dstEid;
        lastReceiver = params.receiver;
        lastMessage = params.message;
        lastOptions = params.options;
        lastRefundAddress = refundAddress;
        lastNativeValue = msg.value;
        receipt = MessagingReceipt({
            guid: bytes32("send-guid"), nonce: 1, fee: MessagingFee({nativeFee: msg.value, lzTokenFee: 0})
        });
    }
}

contract GenesisCreditTest is Test {
    /// @dev Selector of OZ Ownable.OwnableUnauthorizedAccount(address), inherited from OFTCore via OAppCore.
    bytes4 internal constant OwnableUnauthorizedAccountSelector = bytes4(0x118cdaa7);

    uint32 internal constant LOCAL_EID = 30_111;
    uint32 internal constant REMOTE_EID = 40_111;
    address internal constant DELEGATE = address(0xCAFE);
    address internal constant MINTER = address(0xD157);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    MockGenesisCreditEndpoint internal localEndpoint;
    MockGenesisCreditEndpoint internal remoteEndpoint;
    GenesisCredit internal credit;

    function setUp() external {
        localEndpoint = new MockGenesisCreditEndpoint();
        remoteEndpoint = new MockGenesisCreditEndpoint();
        credit = new GenesisCredit("Credit UUSD", "crUUSD", address(localEndpoint), DELEGATE);

        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, 1_000 ether);
    }

    // ===== Mint Cap & Minting =====

    function test_SetMintCap_EmitsAndUpdatesCap() external {
        vm.expectEmit(true, false, false, true);
        emit IGenesisCredit.MintCapUpdated(MINTER, 1_000 ether, 2_500 ether);

        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, 2_500 ether);

        assertEq(credit.mintCap(MINTER), 2_500 ether);
        assertEq(credit.remainingMintCap(MINTER), 2_500 ether);
    }

    function test_RevertWhen_SetMintCapByNonOwner() external {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(ALICE)));
        credit.setMintCap(MINTER, 1 ether);
    }

    function test_RevertWhen_SetMintCapZeroMinter() external {
        vm.prank(DELEGATE);
        vm.expectRevert(IGenesisCredit.ZeroAddress.selector);
        credit.setMintCap(address(0), 1 ether);
    }

    function test_Mint_MintsWithinCapAndUpdatesAccounting() external {
        vm.expectEmit(true, true, false, true);
        emit IGenesisCredit.Minted(MINTER, ALICE, 250 ether);

        vm.prank(MINTER);
        credit.mint(ALICE, 250 ether);

        assertEq(credit.balanceOf(ALICE), 250 ether);
        assertEq(credit.totalSupply(), 250 ether);
        assertEq(credit.minted(MINTER), 250 ether);
        assertEq(credit.remainingMintCap(MINTER), 750 ether);
    }

    function test_Mint_TeamAdHocMintByOwnerMinter() external {
        // Owner can grant itself a precise operational mint cap and mint without an unbounded backdoor.
        vm.startPrank(DELEGATE);
        credit.setMintCap(DELEGATE, 50 ether);
        credit.mint(ALICE, 50 ether);
        vm.stopPrank();

        assertEq(credit.balanceOf(ALICE), 50 ether);
        assertEq(credit.remainingMintCap(DELEGATE), 0);

        vm.prank(DELEGATE);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, DELEGATE, 1, 0));
        credit.mint(ALICE, 1);
    }

    function test_RevertWhen_MintZeroTo() external {
        vm.prank(MINTER);
        vm.expectRevert(IGenesisCredit.ZeroAddress.selector);
        credit.mint(address(0), 1 ether);
    }

    function test_RevertWhen_MintZeroAmount() external {
        vm.prank(MINTER);
        vm.expectRevert(IGenesisCredit.ZeroInput.selector);
        credit.mint(ALICE, 0);
    }

    function test_RevertWhen_MintUnauthorizedOrExceedsCap() external {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, ALICE, 1 ether, 0));
        credit.mint(ALICE, 1 ether);

        vm.prank(MINTER);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, 1_001 ether, 1_000 ether)
        );
        credit.mint(ALICE, 1_001 ether);
    }

    function test_RevertWhen_MintExtremeAmountDoesNotOverflow() external {
        vm.prank(MINTER);
        credit.mint(ALICE, 100 ether);

        vm.prank(MINTER);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, type(uint256).max, 900 ether)
        );
        credit.mint(ALICE, type(uint256).max);
    }

    function test_TwoMintersIndependentCaps() external {
        address secondMinter = makeAddr("secondMinter");
        vm.startPrank(DELEGATE);
        credit.setMintCap(MINTER, 1_000 ether);
        credit.setMintCap(secondMinter, 500 ether);
        vm.stopPrank();

        vm.prank(MINTER);
        credit.mint(ALICE, 400 ether);
        vm.prank(secondMinter);
        credit.mint(BOB, 300 ether);

        assertEq(credit.minted(MINTER), 400 ether);
        assertEq(credit.remainingMintCap(MINTER), 600 ether);
        assertEq(credit.minted(secondMinter), 300 ether);
        assertEq(credit.remainingMintCap(secondMinter), 200 ether);

        // Exhausting secondMinter's cap leaves MINTER's remaining allowance untouched.
        vm.prank(secondMinter);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, secondMinter, 201 ether, 200 ether)
        );
        credit.mint(BOB, 201 ether);

        vm.prank(MINTER);
        credit.mint(ALICE, 600 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);
        assertEq(credit.minted(secondMinter), 300 ether);

        // Burns and OFT sends reduce supply/balances without crossing either minter's accounting.
        vm.prank(ALICE);
        credit.burn(100 ether);
        assertEq(credit.minted(MINTER), 1_000 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);
        assertEq(credit.minted(secondMinter), 300 ether);
        assertEq(credit.remainingMintCap(secondMinter), 200 ether);

        _deployPairedRemote();
        SendParam memory sendParam = _bobSendParam(50 ether);
        MessagingFee memory fee = MessagingFee({nativeFee: 0.01 ether, lzTokenFee: 0});
        localEndpoint.setQuoteNativeFee(fee.nativeFee);
        vm.deal(ALICE, fee.nativeFee);
        vm.prank(ALICE);
        credit.send{value: fee.nativeFee}(sendParam, fee, ALICE);

        assertEq(credit.balanceOf(ALICE), 850 ether);
        assertEq(credit.minted(MINTER), 1_000 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);
        assertEq(credit.minted(secondMinter), 300 ether);
        assertEq(credit.remainingMintCap(secondMinter), 200 ether);
    }

    function test_LowerMintCapBelowMinted_SealsWithoutUnderflow() external {
        vm.prank(MINTER);
        credit.mint(ALICE, 400 ether);

        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, 200 ether);

        assertEq(credit.mintCap(MINTER), 200 ether);
        assertEq(credit.minted(MINTER), 400 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);

        vm.prank(MINTER);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, 1, 0));
        credit.mint(ALICE, 1);

        // Raising cap above monotonic `minted` re-opens exactly `newCap - minted`.
        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, 550 ether);
        assertEq(credit.remainingMintCap(MINTER), 150 ether);

        vm.prank(MINTER);
        credit.mint(BOB, 150 ether);
        assertEq(credit.balanceOf(BOB), 150 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);
    }

    // ===== Burn =====

    function test_Burn_ReducesSupplyWithoutRestoringMintCap() external {
        vm.prank(MINTER);
        credit.mint(ALICE, 1_000 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);

        vm.prank(ALICE);
        credit.burn(600 ether);

        assertEq(credit.balanceOf(ALICE), 400 ether);
        assertEq(credit.totalSupply(), 400 ether);
        // Monotonic `minted` never decreases on burn.
        assertEq(credit.minted(MINTER), 1_000 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);

        vm.prank(MINTER);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, 1, 0));
        credit.mint(ALICE, 1);
    }

    function test_RevertWhen_BurnZeroAmount() external {
        vm.prank(ALICE);
        vm.expectRevert(IGenesisCredit.ZeroInput.selector);
        credit.burn(0);
    }

    // ===== OFT Bridging Does Not Consume Mint Cap =====

    function test_OFTSendAndReceive_DoesNotConsumeMintCap() external {
        vm.prank(MINTER);
        credit.mint(ALICE, 100 ether);

        uint256 bridgeAmount = 40 ether;
        SendParam memory sendParam = _bobSendParam(bridgeAmount);
        GenesisCredit remoteCredit = _deployPairedRemote();

        // Remote chain has zero mintCap configured for every minter, yet OFT receive still succeeds.
        assertEq(remoteCredit.mintCap(MINTER), 0);
        assertEq(remoteCredit.mintCap(address(remoteEndpoint)), 0);

        MessagingFee memory fee = MessagingFee({nativeFee: 0.01 ether, lzTokenFee: 0});
        localEndpoint.setQuoteNativeFee(fee.nativeFee);
        assertEq(credit.quoteSend(sendParam, false).nativeFee, fee.nativeFee);

        vm.deal(ALICE, fee.nativeFee);
        vm.prank(ALICE);
        credit.send{value: fee.nativeFee}(sendParam, fee, ALICE);

        // Source burn does not restore MINTER's minted counter.
        assertEq(credit.balanceOf(ALICE), 60 ether);
        assertEq(credit.minted(MINTER), 100 ether);
        assertEq(credit.remainingMintCap(MINTER), 900 ether);

        // Deliver packet to remote chain.
        bytes memory message = localEndpoint.lastMessage();
        Origin memory origin = Origin({srcEid: LOCAL_EID, sender: bytes32(uint256(uint160(address(credit)))), nonce: 1});
        vm.prank(address(remoteEndpoint));
        remoteCredit.lzReceive(origin, bytes32("guid-1"), message, address(0), bytes(""));

        assertEq(remoteCredit.balanceOf(BOB), bridgeAmount);
        assertEq(remoteCredit.totalSupply(), bridgeAmount);
        assertEq(remoteCredit.minted(address(remoteEndpoint)), 0);
        assertEq(remoteCredit.minted(MINTER), 0);
    }

    // ===== Pause (INV-27) =====

    function test_Pause_BlocksAllTokenStateChangesAndAllowsSetMintCap() external {
        vm.prank(MINTER);
        credit.mint(ALICE, 100 ether);
        vm.prank(ALICE);
        credit.approve(BOB, 50 ether);

        GenesisCredit remoteCredit = _deployPairedRemote();
        SendParam memory sendParam = _bobSendParam(10 ether);
        MessagingFee memory fee = MessagingFee({nativeFee: 0.01 ether, lzTokenFee: 0});
        localEndpoint.setQuoteNativeFee(fee.nativeFee);
        vm.deal(ALICE, fee.nativeFee);

        vm.expectEmit(false, false, false, true);
        emit Pausable.Paused(DELEGATE);
        vm.prank(DELEGATE);
        credit.pause();
        assertTrue(credit.paused());

        // Mint blocked.
        vm.prank(MINTER);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.mint(ALICE, 1 ether);

        // Transfer blocked.
        vm.prank(ALICE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.transfer(BOB, 1 ether);

        // TransferFrom blocked.
        vm.prank(BOB);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.transferFrom(ALICE, BOB, 1 ether);

        // Burn blocked.
        vm.prank(ALICE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.burn(1 ether);

        // OFT send blocked.
        vm.prank(ALICE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.send{value: fee.nativeFee}(sendParam, fee, ALICE);

        // Owner CAN still tighten/revoke mintCap while paused.
        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, 100 ether);
        assertEq(credit.remainingMintCap(MINTER), 0);

        // OFT lzReceive blocked when destination is paused.
        vm.prank(DELEGATE);
        credit.unpause();
        vm.prank(ALICE);
        credit.send{value: fee.nativeFee}(sendParam, fee, ALICE);

        vm.prank(DELEGATE);
        remoteCredit.pause();
        bytes memory message = localEndpoint.lastMessage();
        Origin memory origin = Origin({srcEid: LOCAL_EID, sender: bytes32(uint256(uint160(address(credit)))), nonce: 1});
        vm.prank(address(remoteEndpoint));
        vm.expectRevert(Pausable.EnforcedPause.selector);
        remoteCredit.lzReceive(origin, bytes32("guid-2"), message, address(0), bytes(""));

        // Unpause restores delivery.
        vm.expectEmit(false, false, false, true);
        emit Pausable.Unpaused(DELEGATE);
        vm.prank(DELEGATE);
        remoteCredit.unpause();
        vm.prank(address(remoteEndpoint));
        remoteCredit.lzReceive(origin, bytes32("guid-2"), message, address(0), bytes(""));
        assertEq(remoteCredit.balanceOf(BOB), 10 ether);
    }

    function test_Pause_DirectionErrorsAndAccessControl() external {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(ALICE)));
        credit.pause();

        vm.prank(DELEGATE);
        vm.expectRevert(Pausable.ExpectedPause.selector);
        credit.unpause();

        vm.prank(DELEGATE);
        credit.pause();

        vm.prank(DELEGATE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.pause();

        vm.prank(ALICE);
        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(ALICE)));
        credit.unpause();
    }

    // ===== Ownership =====

    function test_TransferOwnership_RotatesOwnerAndLayerZeroDelegate() external {
        address newOwner = makeAddr("newOwner");
        assertEq(credit.owner(), DELEGATE);
        assertEq(localEndpoint.delegate(), DELEGATE);

        vm.prank(DELEGATE);
        credit.transferOwnership(newOwner);

        assertEq(credit.owner(), newOwner);
        assertEq(localEndpoint.delegate(), newOwner);

        // Non-owner cannot transfer ownership or rotate the endpoint delegate.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, ALICE));
        credit.transferOwnership(ALICE);
        assertEq(credit.owner(), newOwner);
        assertEq(localEndpoint.delegate(), newOwner);

        // Zero newOwner reverts before endpoint delegate rotation.
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        credit.transferOwnership(address(0));
        assertEq(credit.owner(), newOwner);
        assertEq(localEndpoint.delegate(), newOwner);

        // New owner controls owner-gated admin after rotation.
        vm.prank(newOwner);
        credit.setMintCap(MINTER, 2_000 ether);
        assertEq(credit.mintCap(MINTER), 2_000 ether);
    }

    function test_RevertWhen_RenounceOwnership() external {
        vm.prank(DELEGATE);
        vm.expectRevert(GenesisCredit.OwnershipRenounceDisabled.selector);
        credit.renounceOwnership();
    }

    function test_RevertWhen_TransferOwnershipEndpointSetDelegateReverts() external {
        address newOwner = makeAddr("newOwner");
        localEndpoint.setRevertOnSetDelegate(true);

        vm.prank(DELEGATE);
        vm.expectRevert("SET_DELEGATE_REVERTED");
        credit.transferOwnership(newOwner);

        // Atomic: endpoint failure rolls back the owner update too.
        assertEq(credit.owner(), DELEGATE);
        assertEq(localEndpoint.delegate(), DELEGATE);

        // Disabling the endpoint fault lets the same transfer complete end to end.
        localEndpoint.setRevertOnSetDelegate(false);
        vm.prank(DELEGATE);
        credit.transferOwnership(newOwner);
        assertEq(credit.owner(), newOwner);
        assertEq(localEndpoint.delegate(), newOwner);
    }

    // ===== Fuzz =====

    function testFuzz_MintCapMonotonicity(uint128 cap1, uint128 mint1, uint128 cap2, uint128 mint2) external {
        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, cap1);

        uint256 expectedMinted;
        if (mint1 > 0 && mint1 <= cap1) {
            vm.prank(MINTER);
            credit.mint(ALICE, mint1);
            expectedMinted += mint1;
        } else if (mint1 > cap1) {
            vm.prank(MINTER);
            vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, mint1, cap1));
            credit.mint(ALICE, mint1);
        }

        vm.prank(DELEGATE);
        credit.setMintCap(MINTER, cap2);

        uint256 expectedRemaining = cap2 > expectedMinted ? cap2 - expectedMinted : 0;
        assertEq(credit.remainingMintCap(MINTER), expectedRemaining);

        if (mint2 > 0 && mint2 <= expectedRemaining) {
            vm.prank(MINTER);
            credit.mint(BOB, mint2);
            expectedMinted += mint2;
        } else if (mint2 > expectedRemaining) {
            vm.prank(MINTER);
            vm.expectRevert(
                abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, MINTER, mint2, expectedRemaining)
            );
            credit.mint(BOB, mint2);
        }

        assertEq(credit.minted(MINTER), expectedMinted);
        assertEq(credit.totalSupply(), expectedMinted);
    }

    // ===== Helpers =====

    function _deployPairedRemote() internal returns (GenesisCredit remoteCredit) {
        remoteCredit = new GenesisCredit("Credit UUSD", "crUUSD", address(remoteEndpoint), DELEGATE);
        vm.prank(DELEGATE);
        credit.setPeer(REMOTE_EID, bytes32(uint256(uint160(address(remoteCredit)))));
        vm.prank(DELEGATE);
        remoteCredit.setPeer(LOCAL_EID, bytes32(uint256(uint160(address(credit)))));
    }

    function _bobSendParam(uint256 amount) internal pure returns (SendParam memory) {
        return SendParam({
            dstEid: REMOTE_EID,
            to: bytes32(uint256(uint160(BOB))),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: bytes(""),
            composeMsg: bytes(""),
            oftCmd: bytes("")
        });
    }
}
