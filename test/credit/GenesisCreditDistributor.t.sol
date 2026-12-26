// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {IGenesisCredit} from "../../src/credit/interfaces/IGenesisCredit.sol";
import {GenesisCreditDistributor} from "../../src/credit/GenesisCreditDistributor.sol";
import {IGenesisCreditDistributor} from "../../src/credit/interfaces/IGenesisCreditDistributor.sol";
import {NeverRenounceable} from "../../src/common/access/NeverRenounceable.sol";

/// @notice Minimal endpoint stand-in for constructing real GenesisCredit instances in distributor tests.
contract MockDistributorEndpoint {
    address public delegate;

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }
}

/// @notice 18-decimal contract that lacks the GenesisCredit mint-cap interface.
contract MockEighteenDecimalNoCredit {
    function decimals() external pure returns (uint8) {
        return 18;
    }
}

/// @notice 18-decimal contract whose remaining cap contradicts `mintCap - minted`.
contract MockInconsistentCredit {
    function decimals() external pure returns (uint8) {
        return 18;
    }

    function mintCap(address) external pure returns (uint256) {
        return 100 ether;
    }

    function minted(address) external pure returns (uint256) {
        return 10 ether;
    }

    function remainingMintCap(address) external pure returns (uint256) {
        return 1 ether;
    }
}

/// @notice Credit stand-in that attempts to reenter the distributor from `mint`.
contract ReentrantCreditMock {
    GenesisCreditDistributor public immutable distributor;
    mapping(address => uint256) public mintCap;
    mapping(address => uint256) public minted;
    mapping(address => uint256) public balanceOf;

    bytes public reentryCallData;
    bool public reentryAttempted;
    bool public reentrySucceeded;
    bytes public reentryRevertData;

    constructor(GenesisCreditDistributor distributor_, uint256 cap_) {
        distributor = distributor_;
        mintCap[address(distributor_)] = cap_;
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function remainingMintCap(address account) external view returns (uint256) {
        uint256 cap = mintCap[account];
        uint256 used = minted[account];
        return cap > used ? cap - used : 0;
    }

    function armReentry(bytes calldata callData) external {
        reentryCallData = callData;
    }

    function clearReentryResult() external {
        reentryAttempted = false;
        reentrySucceeded = false;
        reentryRevertData = bytes("");
    }

    function mint(address to, uint256 amount) external {
        require(msg.sender == address(distributor), "ONLY_DISTRIBUTOR");
        minted[msg.sender] += amount;
        balanceOf[to] += amount;

        bytes memory callData = reentryCallData;
        if (callData.length != 0) {
            reentryAttempted = true;
            (bool ok, bytes memory ret) = address(distributor).call(callData);
            reentrySucceeded = ok;
            reentryRevertData = ret;
        }
    }
}

contract GenesisCreditDistributorTest is Test {
    bytes4 internal constant OwnableUnauthorizedAccountSelector = bytes4(0x118cdaa7);

    uint256 internal constant SIGNER_A_PK = 0xA11CE01;
    uint256 internal constant SIGNER_B_PK = 0xB0B02;
    uint256 internal constant NEW_SIGNER_PK = 0xC0DE03;
    uint256 internal constant ATTACKER_PK = 0xBAD04;

    // Canonical EIP-712 literals mirrored from off-chain signing expectations. Tests sign against these
    // local values instead of contract getters so a domain/typehash regression fails loudly.
    bytes32 internal constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant EIP712_DOMAIN_NAME_HASH = keccak256("GenesisCreditDistributor");
    bytes32 internal constant EIP712_DOMAIN_VERSION_HASH = keccak256("1");
    bytes32 internal constant MERKLE_CLAIM_TYPEHASH_LITERAL =
        keccak256("MerkleClaim(uint256 campaignId,address credit,address account,uint256 deadline)");
    bytes32 internal constant VOUCHER_CLAIM_TYPEHASH_LITERAL = keccak256(
        "VoucherClaim(uint256 poolId,bytes32 voucherId,address credit,address account,uint256 amount,uint256 deadline)"
    );
    /// @dev secp256k1 curve order used to derive a high-s malleable counterpart of a valid signature.
    uint256 internal constant SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    address internal constant DUMMY_SINK = address(0x516C);

    address internal owner = makeAddr("owner");
    address internal creditOwner = makeAddr("creditOwner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal recipient = makeAddr("recipient");

    address internal signerA;
    address internal signerB;
    address internal newSigner;

    MockDistributorEndpoint internal endpoint;
    GenesisCredit internal crUUSD;
    GenesisCredit internal crUETH;
    GenesisCreditDistributor internal distributor;

    bytes32 internal merkleRoot;
    bytes32[] internal aliceProof;
    bytes32[] internal bobProof;

    uint256 internal constant ALICE_ALLOC = 300 ether;
    uint256 internal constant BOB_ALLOC = 150 ether;

    function setUp() external {
        signerA = vm.addr(SIGNER_A_PK);
        signerB = vm.addr(SIGNER_B_PK);
        newSigner = vm.addr(NEW_SIGNER_PK);

        endpoint = new MockDistributorEndpoint();
        crUUSD = new GenesisCredit("Credit UUSD", "crUUSD", address(endpoint), creditOwner);
        crUETH = new GenesisCredit("Credit UETH", "crUETH", address(endpoint), creditOwner);
        distributor = new GenesisCreditDistributor(owner);

        vm.startPrank(creditOwner);
        crUUSD.setMintCap(address(distributor), 10_000 ether);
        crUETH.setMintCap(address(distributor), 100 ether);
        // Claims mint fresh credit, which requires only a non-empty sink set; register a dummy
        // sink (not the distributor itself, which would also enable user<->distributor transfers).
        crUUSD.setCreditSink(DUMMY_SINK, true);
        crUETH.setCreditSink(DUMMY_SINK, true);
        vm.stopPrank();

        // Build a 2-leaf sorted-pair StandardMerkleTree for (alice, 300e18) and (bob, 150e18).
        bytes32 leafAlice = _leaf(alice, ALICE_ALLOC);
        bytes32 leafBob = _leaf(bob, BOB_ALLOC);
        merkleRoot = _hashPair(leafAlice, leafBob);

        aliceProof = new bytes32[](1);
        aliceProof[0] = leafBob;

        bobProof = new bytes32[](1);
        bobProof[0] = leafAlice;
    }

    // ===== Ownership =====

    function test_RevertWhen_RenounceOwnership() external {
        vm.prank(owner);
        vm.expectRevert(NeverRenounceable.OwnershipRenounceDisabled.selector);
        distributor.renounceOwnership();
    }

    // ===== Channel A: MerkleCampaign Config & Mode Immutability =====

    function test_CreateMerkleCampaign_CallerSuppliedZeroIdAndZeroCap() external {
        vm.expectEmit(true, true, false, true);
        emit IGenesisCreditDistributor.MerkleCampaignCreated(0, address(crUUSD), bytes32(0), true, signerA, 0, 0, 0);

        vm.prank(owner);
        distributor.createMerkleCampaign(0, address(crUUSD), bytes32(0), true, signerA, 0, 0, 0);

        IGenesisCreditDistributor.MerkleCampaign memory c = distributor.getMerkleCampaign(0);
        assertEq(c.credit, address(crUUSD));
        assertTrue(c.requireSigner);
        assertEq(c.signer, signerA);
        assertEq(c.cap, 0);
        assertEq(distributor.remainingMerkleCampaignCap(0), 0);

        // Duplicate ID is rejected even for ID == 0.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignAlreadyExists.selector, 0));
        distributor.createMerkleCampaign(0, address(crUUSD), merkleRoot, true, signerA, 0, 0, 100 ether);
    }

    function test_RevertWhen_CreateMerkleCampaignInvalidInputs() external {
        vm.startPrank(owner);

        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.createMerkleCampaign(1, address(0), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, address(0), 0, 0, 100 ether);

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, signerA, 0, 0, 100 ether);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.InvalidTimeWindow.selector, 200, 100));
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 200, 100, 100 ether);

        vm.stopPrank();
    }

    function test_MerkleCampaign_RequireSignerIsImmutableOnUpdate() external {
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);
        distributor.createMerkleCampaign(2, address(crUUSD), merkleRoot, false, address(0), 0, 0, 1_000 ether);

        // Cannot silently downgrade a signed multi-chain campaign by zeroing signer.
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.setMerkleCampaignSigner(1, address(0));

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.updateMerkleCampaign(1, merkleRoot, address(0), 0, 0, 1_000 ether, false);

        // Cannot attach a signer to a creation-locked pure-Merkle campaign.
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.setMerkleCampaignSigner(2, signerA);

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.updateMerkleCampaign(2, merkleRoot, signerA, 0, 0, 1_000 ether, false);

        vm.stopPrank();
    }

    // ===== Channel A: Pure-Merkle Mode =====

    function test_ClaimMerkle_PureModeIgnoresDeadlineAndSignatureAndMintsToCaller() external {
        vm.prank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 0, 0, 1_000 ether);

        vm.expectEmit(true, true, true, true);
        emit IGenesisCreditDistributor.MerkleClaimed(1, address(crUUSD), alice, alice, ALICE_ALLOC);

        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));

        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC);
        assertEq(crUUSD.balanceOf(recipient), 0);
        assertEq(distributor.claimed(1, alice), ALICE_ALLOC);
        assertEq(distributor.remainingMerkleCampaignCap(1), 700 ether);

        // Double claim reverts even after root update.
        vm.prank(owner);
        distributor.setMerkleCampaignRoot(1, _leaf(alice, ALICE_ALLOC * 2));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.AlreadyClaimed.selector, 1, alice));
        distributor.claimMerkle(1, ALICE_ALLOC * 2, new bytes32[](0), alice, 0, bytes(""));
    }

    function test_RevertWhen_ClaimMerkleRecipientNotCaller() external {
        vm.prank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 0, 0, 1_000 ether);

        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.RecipientMismatch.selector, alice, recipient));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, recipient, 0, bytes(""));
        vm.stopPrank();

        assertEq(distributor.claimed(1, alice), 0);
        assertEq(crUUSD.balanceOf(alice), 0);
        assertEq(crUUSD.balanceOf(recipient), 0);
    }

    function test_RevertWhen_ClaimMerkleZeroRootOrBadProofOrNotFound() external {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 99));
        distributor.claimMerkle(99, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));

        vm.prank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), bytes32(0), false, address(0), 0, 0, 1_000 ether);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.MerkleRootNotSet.selector, 1));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));

        vm.prank(owner);
        distributor.setMerkleCampaignRoot(1, merkleRoot);

        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidProof.selector);
        distributor.claimMerkle(1, BOB_ALLOC, aliceProof, alice, 0, bytes(""));
    }

    // ===== Channel A: Signed Multi-Chain Mode =====

    function test_ClaimMerkle_SignedModeSuccessAndReplayDefenses() external {
        uint64 start = uint64(block.timestamp + 10);
        uint64 end = uint64(block.timestamp + 100);

        vm.prank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, start, end, 1_000 ether);

        // Before startTime reverts.
        bytes memory sigAlice = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, end);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotStarted.selector, 1, start));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, end, sigAlice);

        // Exactly at startTime succeeds.
        vm.warp(start);
        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, end, sigAlice);
        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC);

        // Wrong credit bound in signature reverts InvalidSignature (prevents cUUSD -> cUETH confusion).
        bytes memory wrongCreditSig = _signMerkle(SIGNER_A_PK, 1, address(crUETH), bob, end);
        vm.prank(bob);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, end, wrongCreditSig);

        // Wrong signer reverts InvalidSignature.
        bytes memory wrongSignerSig = _signMerkle(ATTACKER_PK, 1, address(crUUSD), bob, end);
        vm.prank(bob);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, end, wrongSignerSig);

        // Expired signature deadline reverts SignatureExpired.
        bytes memory expiredSig = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), bob, start - 1);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.SignatureExpired.selector, start - 1));
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, start - 1, expiredSig);

        // Signature from different chainId reverts InvalidSignature (compute the foreign domain separator
        // locally so the digest is independent of the contract's cached separator).
        bytes32 foreignDomainSeparator = _domainSeparator(address(distributor), block.chainid + 1);
        bytes32 bobStructHash =
            keccak256(abi.encode(MERKLE_CLAIM_TYPEHASH_LITERAL, uint256(1), address(crUUSD), bob, end));
        (uint8 vForeign, bytes32 rForeign, bytes32 sForeign) =
            vm.sign(SIGNER_A_PK, keccak256(abi.encodePacked("\x19\x01", foreignDomainSeparator, bobStructHash)));
        bytes memory wrongChainSig = abi.encodePacked(rForeign, sForeign, vForeign);
        vm.prank(bob);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, end, wrongChainSig);

        // Exactly at endTime succeeds; past endTime reverts CampaignEnded.
        vm.warp(end);
        bytes memory validBobSig = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), bob, end);
        vm.prank(bob);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, end, validBobSig);
        assertEq(crUUSD.balanceOf(bob), BOB_ALLOC);

        vm.warp(end + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignEnded.selector, 1, end));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, end + 10, sigAlice);
    }

    function test_RevertWhen_ClaimMerkleSignedModePerFieldTampering() external {
        uint64 start = uint64(block.timestamp);
        uint64 end = uint64(block.timestamp + 1 days);

        vm.prank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, start, end, 1_000 ether);

        uint256 deadline = block.timestamp + 1 hours;

        // Per-field tampering: a signature issued for `deadline` cannot be submitted with a longer
        // deadline even while `deadline + 1` stays inside the campaign window.
        bytes memory sigAlice = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline + 1, sigAlice);

        // Account binding: bob's valid proof cannot pair with a signature issued for alice.
        vm.prank(bob);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, deadline, sigAlice);

        assertEq(distributor.claimed(1, alice), 0);
        assertEq(distributor.claimed(1, bob), 0);
    }

    // ===== Channel B: VoucherPool =====

    function test_VoucherPool_CreateUpdateAndClaimMultiVoucher() external {
        vm.expectEmit(true, true, false, true);
        emit IGenesisCreditDistributor.VoucherPoolCreated(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);

        // Notice `cap == 0` with `maxClaimAmount > 0` is allowed at creation (`maxClaimAmount` independent of `cap`).
        vm.startPrank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);
        distributor.createVoucherPool(2, address(crUETH), signerB, 0, 0, 0, 10 ether);
        vm.stopPrank();

        // Deterministic Solana-style voucherId: keccak256(abi.encode(poolId, solanaPubkey)).
        bytes32 solanaPubkey1 = keccak256("solana-wallet-1");
        bytes32 solanaPubkey2 = keccak256("solana-wallet-2");
        bytes32 v1 = keccak256(abi.encode(uint256(1), solanaPubkey1));
        bytes32 v2 = keccak256(abi.encode(uint256(1), solanaPubkey2));
        uint256 deadline = block.timestamp + 1 hours;

        bytes memory sig1 = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 300 ether, deadline);
        vm.expectEmit(true, true, true, true);
        emit IGenesisCreditDistributor.VoucherClaimed(1, v1, address(crUUSD), alice, alice, 300 ether);

        vm.prank(alice);
        distributor.claimVoucher(1, v1, 300 ether, alice, deadline, sig1);

        assertEq(crUUSD.balanceOf(alice), 300 ether);
        assertEq(crUUSD.balanceOf(recipient), 0);
        assertTrue(distributor.usedVoucher(1, v1));
        assertEq(distributor.remainingVoucherPoolCap(1), 700 ether);

        // Same EVM user can claim a second distinct voucherId (e.g., second Solana address or referral batch).
        bytes memory sig2 = _signVoucher(SIGNER_B_PK, 1, v2, address(crUUSD), alice, 150 ether, deadline);
        vm.prank(alice);
        distributor.claimVoucher(1, v2, 150 ether, alice, deadline, sig2);
        assertEq(crUUSD.balanceOf(alice), 450 ether);

        // Replaying v1 reverts VoucherAlreadyUsed.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.VoucherAlreadyUsed.selector, 1, v1));
        distributor.claimVoucher(1, v1, 300 ether, alice, deadline, sig1);
    }

    function test_RevertWhen_ClaimVoucherRecipientNotCaller() external {
        vm.prank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);

        bytes32 v1 = keccak256("v1");
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig1 = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 300 ether, deadline);

        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.RecipientMismatch.selector, alice, recipient));
        distributor.claimVoucher(1, v1, 300 ether, recipient, deadline, sig1);
        vm.stopPrank();

        assertFalse(distributor.usedVoucher(1, v1));
        assertEq(crUUSD.balanceOf(alice), 0);
        assertEq(crUUSD.balanceOf(recipient), 0);
    }

    function test_RevertWhen_ClaimVoucherViolatesBoundsOrSignature() external {
        uint64 start = uint64(block.timestamp + 10);
        uint64 end = uint64(block.timestamp + 100);
        vm.prank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, start, end, 400 ether, 300 ether);

        bytes32 v1 = keccak256("v1");
        bytes memory sig = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 200 ether, end);

        // Before start.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotStarted.selector, 1, start));
        distributor.claimVoucher(1, v1, 200 ether, alice, end, sig);

        vm.warp(start);

        // Zero recipient / zero amount / zero voucherId.
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.claimVoucher(1, v1, 200 ether, address(0), end, sig);

        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.ZeroInput.selector);
        distributor.claimVoucher(1, v1, 0, alice, end, sig);

        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.ZeroInput.selector);
        distributor.claimVoucher(1, bytes32(0), 200 ether, alice, end, sig);

        // Exceeds maxClaimAmount.
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCreditDistributor.ClaimAmountExceedsMax.selector, 301 ether, 300 ether)
        );
        distributor.claimVoucher(1, v1, 301 ether, alice, end, sig);

        // Front-run attempt by bob using alice's signature fails InvalidSignature.
        vm.prank(bob);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 200 ether, bob, end, sig);

        // Wrong credit bound in signature fails InvalidSignature.
        bytes memory wrongCreditSig = _signVoucher(SIGNER_B_PK, 1, v1, address(crUETH), alice, 200 ether, end);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 200 ether, alice, end, wrongCreditSig);

        // Claim 250 ether, then cap has 150 ether remaining; claiming 200 ether reverts CapExceeded.
        bytes memory sig250 = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 250 ether, end);
        vm.prank(alice);
        distributor.claimVoucher(1, v1, 250 ether, alice, end, sig250);

        bytes32 v2 = keccak256("v2");
        bytes memory sig200 = _signVoucher(SIGNER_B_PK, 1, v2, address(crUUSD), alice, 200 ether, end);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, 200 ether, 150 ether));
        distributor.claimVoucher(1, v2, 200 ether, alice, end, sig200);

        // Lowering pool cap below minted seals pool without underflow.
        vm.prank(owner);
        distributor.setVoucherPoolCap(1, 100 ether);
        assertEq(distributor.remainingVoucherPoolCap(1), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, 1 ether, 0));
        distributor.claimVoucher(1, v2, 1 ether, alice, end, sig200);

        // Past endTime reverts PoolEnded.
        vm.warp(end + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolEnded.selector, 1, end));
        distributor.claimVoucher(1, v2, 1 ether, alice, end + 10, sig200);
    }

    function test_RevertWhen_ClaimVoucherPerFieldTamperingAndCrossContractReplay() external {
        uint64 end = uint64(block.timestamp + 1 days);

        vm.prank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, end, 1_000 ether, 300 ether);

        uint256 deadline = block.timestamp + 1 hours;
        bytes32 voucherIdA = keccak256("tamper-voucher-a");
        bytes32 voucherIdB = keccak256("tamper-voucher-b");

        // VoucherId substitution: a signature for voucherIdA cannot redeem unused voucherIdB.
        bytes memory sigVoucherA = _signVoucher(SIGNER_B_PK, 1, voucherIdA, address(crUUSD), alice, 100 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, voucherIdB, 100 ether, alice, deadline, sigVoucherA);
        assertFalse(distributor.usedVoucher(1, voucherIdA));
        assertFalse(distributor.usedVoucher(1, voucherIdB));

        // Deadline tampering: extending the submitted deadline invalidates the signature.
        bytes memory sigVoucherB = _signVoucher(SIGNER_B_PK, 1, voucherIdB, address(crUUSD), alice, 100 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, voucherIdB, 100 ether, alice, deadline + 1, sigVoucherB);
        assertFalse(distributor.usedVoucher(1, voucherIdB));

        // Cross-contract replay: a digest signed under another distributor instance's EIP-712 domain
        // is rejected by this distributor.
        GenesisCreditDistributor otherDistributor = new GenesisCreditDistributor(owner);
        bytes32 otherVoucherStruct = keccak256(
            abi.encode(
                VOUCHER_CLAIM_TYPEHASH_LITERAL,
                uint256(1),
                voucherIdB,
                address(crUUSD),
                alice,
                uint256(100 ether),
                deadline
            )
        );
        bytes32 otherDomainSeparator = _domainSeparator(address(otherDistributor), block.chainid);
        (uint8 vO, bytes32 rO, bytes32 sO) =
            vm.sign(SIGNER_B_PK, keccak256(abi.encodePacked("\x19\x01", otherDomainSeparator, otherVoucherStruct)));
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, voucherIdB, 100 ether, alice, deadline, abi.encodePacked(rO, sO, vO));
        assertFalse(distributor.usedVoucher(1, voucherIdB));
        assertEq(distributor.remainingVoucherPoolCap(1), 1_000 ether);
    }

    // ===== Two-Layer Cap & Two-Tier Pause Isolation =====

    function test_TwoLayerCap_TokenCapActsAsUltimateCircuitBreaker() external {
        vm.prank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 5_000 ether, 1_000 ether);

        // Tighten token-level cap below pool cap.
        vm.prank(creditOwner);
        crUUSD.setMintCap(address(distributor), 200 ether);

        bytes32 v1 = keccak256("exceed-token-cap");
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 250 ether, deadline);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCredit.MintCapExceeded.selector, address(distributor), 250 ether, 200 ether)
        );
        distributor.claimVoucher(1, v1, 250 ether, alice, deadline, sig);
        assertFalse(distributor.usedVoucher(1, v1));
    }

    function test_TwoTierPause_IsolatesClaimsAndAllowsSignerRotationWhilePaused() external {
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);
        vm.stopPrank();

        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sigAlice = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, sigAlice);

        // 1) Single-pool pause blocks only VoucherPool 1; MerkleCampaign 1 stays live.
        vm.prank(owner);
        distributor.setVoucherPoolPaused(1, true);

        bytes32 v1 = keccak256("v1");
        bytes memory sigV1 = _signVoucher(SIGNER_B_PK, 1, v1, address(crUUSD), alice, 100 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolPaused.selector, 1));
        distributor.claimVoucher(1, v1, 100 ether, alice, deadline, sigV1);

        bytes memory sigBob = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), bob, deadline);
        vm.prank(bob);
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, deadline, sigBob);
        assertEq(crUUSD.balanceOf(bob), BOB_ALLOC);

        // 2) Global distributor pause blocks claims, DOES NOT block circulating crUUSD burns
        //    (user-to-user transfers are always blocked by the sink gate),
        //    and DOES NOT block owner rotating compromised signer while paused.
        vm.prank(owner);
        distributor.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        distributor.claimVoucher(1, v1, 100 ether, alice, deadline, sigV1);

        // Circulating crUUSD remains burnable while distributor is paused.
        vm.prank(alice);
        crUUSD.burn(20 ether);
        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC - 20 ether);
        assertEq(crUUSD.balanceOf(recipient), 0);

        // Rotate compromised signerB -> newSigner AND unpause pool WHILE globally paused, then lift global pause.
        vm.startPrank(owner);
        distributor.setVoucherPoolSigner(1, newSigner);
        distributor.setVoucherPoolPaused(1, false);
        distributor.unpause();
        vm.stopPrank();

        // Pre-signed compromised voucher from old signerB is permanently invalidated.
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 100 ether, alice, deadline, sigV1);

        // Fresh signature from newSigner succeeds.
        bytes memory freshSig = _signVoucher(NEW_SIGNER_PK, 1, v1, address(crUUSD), alice, 100 ether, deadline);
        vm.prank(alice);
        distributor.claimVoucher(1, v1, 100 ether, alice, deadline, freshSig);
        assertEq(crUUSD.balanceOf(alice), 380 ether);

        // 3) Token-level pause (INV-27) still blocks distributor minting.
        vm.prank(creditOwner);
        crUUSD.pause();

        bytes32 v2 = keccak256("v2");
        bytes memory sigV2 = _signVoucher(NEW_SIGNER_PK, 1, v2, address(crUUSD), alice, 10 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        distributor.claimVoucher(1, v2, 10 ether, alice, deadline, sigV2);
    }

    function test_RevertWhen_AdminCalledByNonOwner() external {
        // Seed one campaign and one pool so per-ID owner setters reach onlyOwner, not not-found paths.
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 0, 0, 100 ether);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);
        vm.stopPrank();

        vm.startPrank(alice);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.updateMerkleCampaign(1, merkleRoot, address(0), 0, 0, 200 ether, true);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setMerkleCampaignPaused(1, true);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setMerkleCampaignCap(1, 200 ether);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setMerkleCampaignSigner(1, signerA);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setMerkleCampaignRoot(1, keccak256("new-root"));

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.updateVoucherPool(1, signerB, 0, 0, 200 ether, 20 ether, true);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setVoucherPoolPaused(1, true);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setVoucherPoolCap(1, 200 ether);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.setVoucherPoolSigner(1, signerA);

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.pause();

        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(alice)));
        distributor.unpause();

        vm.stopPrank();
    }

    function test_RevertWhen_AdminSetterUnknownIdOrZeroSigner() external {
        vm.startPrank(owner);

        // Every per-campaign setter rejects an unknown campaignId with CampaignNotFound.
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 999));
        distributor.setMerkleCampaignPaused(999, true);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 999));
        distributor.setMerkleCampaignCap(999, 1 ether);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 999));
        distributor.setMerkleCampaignSigner(999, newSigner);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 999));
        distributor.setMerkleCampaignRoot(999, merkleRoot);

        // Every per-pool setter rejects an unknown poolId with PoolNotFound.
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotFound.selector, 999));
        distributor.setVoucherPoolPaused(999, true);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotFound.selector, 999));
        distributor.setVoucherPoolCap(999, 1 ether);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotFound.selector, 999));
        distributor.setVoucherPoolSigner(999, newSigner);

        // setVoucherPoolSigner rejects zero signer on an existing pool.
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.setVoucherPoolSigner(1, address(0));

        vm.stopPrank();
    }

    function test_PauseDirectionErrorsAndCampaignPauseCapRotation() external {
        vm.startPrank(owner);
        vm.expectRevert(Pausable.ExpectedPause.selector);
        distributor.unpause();

        distributor.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        distributor.pause();
        distributor.unpause();

        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);
        distributor.createMerkleCampaign(2, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);

        // Update Merkle campaign happy path + event; credit & requireSigner remain immutable.
        vm.expectEmit(true, false, false, true);
        emit IGenesisCreditDistributor.MerkleCampaignUpdated(1, merkleRoot, newSigner, 0, 0, 350 ether, false);
        distributor.updateMerkleCampaign(1, merkleRoot, newSigner, 0, 0, 350 ether, false);

        IGenesisCreditDistributor.MerkleCampaign memory c = distributor.getMerkleCampaign(1);
        assertEq(c.credit, address(crUUSD));
        assertTrue(c.requireSigner);
        assertEq(c.signer, newSigner);
        assertEq(c.cap, 350 ether);

        // CampaignNotFound and InvalidTimeWindow on updateMerkleCampaign.
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignNotFound.selector, 999));
        distributor.updateMerkleCampaign(999, merkleRoot, newSigner, 0, 0, 100 ether, false);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.InvalidTimeWindow.selector, 200, 100));
        distributor.updateMerkleCampaign(1, merkleRoot, newSigner, 200, 100, 350 ether, false);

        // Single-campaign pause blocks only campaign 1.
        distributor.setMerkleCampaignPaused(1, true);
        vm.stopPrank();

        uint256 deadline = block.timestamp + 1 hours;
        bytes memory newSigAlice = _signMerkle(NEW_SIGNER_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CampaignPaused.selector, 1));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, newSigAlice);

        // Single-campaign pause does not block other campaigns: campaign 2 (signerA) stays live.
        bytes memory sigBobCampaign2 = _signMerkle(SIGNER_A_PK, 2, address(crUUSD), bob, deadline);
        vm.prank(bob);
        distributor.claimMerkle(2, BOB_ALLOC, bobProof, bob, deadline, sigBobCampaign2);
        assertEq(crUUSD.balanceOf(bob), BOB_ALLOC);

        // Unpause campaign 1 and verify old signerA signature is rejected while newSigner works.
        vm.prank(owner);
        distributor.setMerkleCampaignPaused(1, false);

        bytes memory oldSigAlice = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, oldSigAlice);

        // ZeroAddress & ZeroInput on claimMerkle.
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, address(0), deadline, newSigAlice);

        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.ZeroInput.selector);
        distributor.claimMerkle(1, 0, aliceProof, alice, deadline, newSigAlice);

        // Cross-campaign replay (signature for campaign 2 used on campaign 1) reverts InvalidSignature.
        bytes memory sigCampaign2 = _signMerkle(NEW_SIGNER_PK, 2, address(crUUSD), alice, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, sigCampaign2);

        // Cross-contract replay (signature from another distributor instance) reverts InvalidSignature.
        GenesisCreditDistributor otherDistributor = new GenesisCreditDistributor(owner);
        bytes32 otherStruct =
            keccak256(abi.encode(MERKLE_CLAIM_TYPEHASH_LITERAL, uint256(1), address(crUUSD), alice, deadline));
        bytes32 otherDomainSeparator = _domainSeparator(address(otherDistributor), block.chainid);
        (uint8 vO, bytes32 rO, bytes32 sO) =
            vm.sign(NEW_SIGNER_PK, keccak256(abi.encodePacked("\x19\x01", otherDomainSeparator, otherStruct)));
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, abi.encodePacked(rO, sO, vO));

        // Succeeds for alice (300 ether); only 50 ether left of 350 ether cap.
        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, newSigAlice);

        // CapExceeded for bob (150 ether > 50 ether remaining) and extreme amount without overflow.
        bytes memory newSigBob = _signMerkle(NEW_SIGNER_PK, 1, address(crUUSD), bob, deadline);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, BOB_ALLOC, 50 ether));
        distributor.claimMerkle(1, BOB_ALLOC, bobProof, bob, deadline, newSigBob);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, type(uint256).max, 50 ether)
        );
        distributor.claimMerkle(1, type(uint256).max, bobProof, bob, deadline, newSigBob);

        // Lowering campaign cap below minted seals remaining cap to 0 without underflow.
        vm.prank(owner);
        distributor.setMerkleCampaignCap(1, 100 ether);
        assertEq(distributor.remainingMerkleCampaignCap(1), 0);

        // Global pause blocks claimMerkle.
        vm.prank(owner);
        distributor.pause();
        vm.prank(bob);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        distributor.claimMerkle(2, BOB_ALLOC, bobProof, bob, deadline, newSigBob);
    }

    function test_VoucherPool_CreateUpdateRevertsAndCrossDomainReplays() external {
        vm.startPrank(owner);
        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.createVoucherPool(1, address(0), signerB, 0, 0, 100 ether, 10 ether);

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.createVoucherPool(1, address(crUUSD), address(0), 0, 0, 100 ether, 10 ether);

        vm.expectRevert(IGenesisCreditDistributor.ZeroInput.selector);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 0);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.InvalidTimeWindow.selector, 200, 100));
        distributor.createVoucherPool(1, address(crUUSD), signerB, 200, 100, 100 ether, 10 ether);

        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);
        distributor.createVoucherPool(2, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolAlreadyExists.selector, 1));
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 100 ether, 10 ether);

        // updateVoucherPool happy path + reverts.
        vm.expectEmit(true, false, false, true);
        emit IGenesisCreditDistributor.VoucherPoolUpdated(1, newSigner, 0, 0, 500 ether, 100 ether, false);
        distributor.updateVoucherPool(1, newSigner, 0, 0, 500 ether, 100 ether, false);
        assertEq(distributor.getVoucherPool(1).credit, address(crUUSD));

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotFound.selector, 999));
        distributor.updateVoucherPool(999, newSigner, 0, 0, 500 ether, 100 ether, false);

        vm.expectRevert(IGenesisCreditDistributor.InvalidSignerConfig.selector);
        distributor.updateVoucherPool(1, address(0), 0, 0, 500 ether, 100 ether, false);

        vm.expectRevert(IGenesisCreditDistributor.ZeroInput.selector);
        distributor.updateVoucherPool(1, newSigner, 0, 0, 500 ether, 0, false);

        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.InvalidTimeWindow.selector, 200, 100));
        distributor.updateVoucherPool(1, newSigner, 200, 100, 500 ether, 100 ether, false);
        vm.stopPrank();

        bytes32 v1 = keccak256("replay-v1");
        uint256 deadline = block.timestamp + 1 hours;

        // PoolNotFound on claimVoucher.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.PoolNotFound.selector, 999));
        distributor.claimVoucher(999, v1, 50 ether, alice, deadline, bytes(""));

        // SignatureExpired on claimVoucher.
        uint256 past = block.timestamp - 1;
        bytes memory expiredSig = _signVoucher(NEW_SIGNER_PK, 1, v1, address(crUUSD), alice, 50 ether, past);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.SignatureExpired.selector, past));
        distributor.claimVoucher(1, v1, 50 ether, alice, past, expiredSig);

        // Cross-pool replay (pool 2 signature used on pool 1) & amount tampering revert InvalidSignature.
        bytes memory sigPool2 = _signVoucher(NEW_SIGNER_PK, 2, v1, address(crUUSD), alice, 50 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 50 ether, alice, deadline, sigPool2);

        bytes memory sig50 = _signVoucher(NEW_SIGNER_PK, 1, v1, address(crUUSD), alice, 50 ether, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 60 ether, alice, deadline, sig50);

        // Cross-chain replay reverts InvalidSignature.
        bytes32 foreignDomain = _domainSeparator(address(distributor), block.chainid + 1);
        bytes32 voucherStruct = keccak256(
            abi.encode(
                VOUCHER_CLAIM_TYPEHASH_LITERAL, uint256(1), v1, address(crUUSD), alice, uint256(50 ether), deadline
            )
        );
        (uint8 vF, bytes32 rF, bytes32 sF) =
            vm.sign(NEW_SIGNER_PK, keccak256(abi.encodePacked("\x19\x01", foreignDomain, voucherStruct)));
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimVoucher(1, v1, 50 ether, alice, deadline, abi.encodePacked(rF, sF, vF));
    }

    // ===== EIP-712 Domain & Typehash Spec Literals =====

    function test_Eip712DomainAndTypehashesMatchSpecLiterals() external {
        assertEq(
            distributor.MERKLE_CLAIM_TYPEHASH(),
            keccak256("MerkleClaim(uint256 campaignId,address credit,address account,uint256 deadline)")
        );
        assertEq(
            distributor.VOUCHER_CLAIM_TYPEHASH(),
            keccak256(
                "VoucherClaim(uint256 poolId,bytes32 voucherId,address credit,address account,uint256 amount,uint256 deadline)"
            )
        );

        bytes32 expectedDomainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("GenesisCreditDistributor"),
                keccak256("1"),
                block.chainid,
                address(distributor)
            )
        );
        assertEq(distributor.domainSeparator(), expectedDomainSeparator);

        // Local signing fixtures must produce the same domain separator as the literal formula.
        assertEq(_domainSeparator(address(distributor), block.chainid), expectedDomainSeparator);

        (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        ) = distributor.eip712Domain();
        assertEq(uint8(fields), 0x0f);
        assertEq(name, "GenesisCreditDistributor");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(verifyingContract, address(distributor));
        assertEq(salt, bytes32(0));
        assertEq(extensions.length, 0);
    }

    // ===== Credit Compatibility Validation =====

    function test_RevertWhen_CreateWithInvalidCredit() external {
        vm.startPrank(owner);

        address codeless = makeAddr("codelessCredit");
        vm.expectRevert(bytes(""));
        distributor.createMerkleCampaign(1, codeless, merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(bytes(""));
        distributor.createVoucherPool(1, codeless, signerA, 0, 0, 100 ether, 10 ether);

        MockERC20 sixDecimalToken = new MockERC20("USDC", "USDC", 6);
        vm.expectRevert(IGenesisCreditDistributor.InvalidCredit.selector);
        distributor.createMerkleCampaign(1, address(sixDecimalToken), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(IGenesisCreditDistributor.InvalidCredit.selector);
        distributor.createVoucherPool(1, address(sixDecimalToken), signerA, 0, 0, 100 ether, 10 ether);

        MockEighteenDecimalNoCredit noCreditSurface = new MockEighteenDecimalNoCredit();
        vm.expectRevert(bytes(""));
        distributor.createMerkleCampaign(1, address(noCreditSurface), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(bytes(""));
        distributor.createVoucherPool(1, address(noCreditSurface), signerA, 0, 0, 100 ether, 10 ether);

        MockInconsistentCredit inconsistent = new MockInconsistentCredit();
        vm.expectRevert(IGenesisCreditDistributor.InvalidCredit.selector);
        distributor.createMerkleCampaign(1, address(inconsistent), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(IGenesisCreditDistributor.InvalidCredit.selector);
        distributor.createVoucherPool(1, address(inconsistent), signerA, 0, 0, 100 ether, 10 ether);

        // Zero credit keeps ZeroAddress revert precedence.
        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.createMerkleCampaign(1, address(0), merkleRoot, false, address(0), 0, 0, 100 ether);

        vm.expectRevert(IGenesisCreditDistributor.ZeroAddress.selector);
        distributor.createVoucherPool(1, address(0), signerA, 0, 0, 100 ether, 10 ether);

        // Valid real GenesisCredit still creates campaigns and pools.
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 100 ether);
        distributor.createVoucherPool(1, address(crUUSD), signerA, 0, 0, 100 ether, 10 ether);
        vm.stopPrank();

        assertEq(distributor.getMerkleCampaign(1).credit, address(crUUSD));
        assertEq(distributor.getVoucherPool(1).credit, address(crUUSD));
    }

    // ===== Admin Setters While Paused =====

    function test_PausedAdminSettersSucceed() external {
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);

        // Global pause blocks claims only; every owner setter stays callable.
        distributor.pause();

        // Per-campaign pause on top of the global pause; setters still succeed.
        distributor.setMerkleCampaignPaused(1, true);
        assertTrue(distributor.getMerkleCampaign(1).paused);

        distributor.setMerkleCampaignSigner(1, newSigner);
        assertEq(distributor.getMerkleCampaign(1).signer, newSigner);

        distributor.setMerkleCampaignCap(1, 800 ether);
        assertEq(distributor.getMerkleCampaign(1).cap, 800 ether);

        bytes32 rotatedRoot = keccak256("rotated-root");
        distributor.setMerkleCampaignRoot(1, rotatedRoot);
        assertEq(distributor.getMerkleCampaign(1).merkleRoot, rotatedRoot);

        distributor.updateMerkleCampaign(1, merkleRoot, newSigner, 0, 0, 1_000 ether, true);
        IGenesisCreditDistributor.MerkleCampaign memory updatedCampaign = distributor.getMerkleCampaign(1);
        assertEq(updatedCampaign.merkleRoot, merkleRoot);
        assertEq(updatedCampaign.signer, newSigner);
        assertEq(updatedCampaign.cap, 1_000 ether);
        assertTrue(updatedCampaign.paused);

        // Unpause the individual campaign (still globally paused) so post-unpause claims can run.
        distributor.setMerkleCampaignPaused(1, false);
        assertFalse(distributor.getMerkleCampaign(1).paused);

        // Per-pool pause on top of the global pause; setters still succeed.
        distributor.setVoucherPoolPaused(1, true);
        assertTrue(distributor.getVoucherPool(1).paused);

        distributor.setVoucherPoolSigner(1, signerA);
        assertEq(distributor.getVoucherPool(1).signer, signerA);

        distributor.setVoucherPoolCap(1, 800 ether);
        assertEq(distributor.getVoucherPool(1).cap, 800 ether);

        distributor.updateVoucherPool(1, signerB, 0, 0, 1_000 ether, 400 ether, true);
        IGenesisCreditDistributor.VoucherPool memory updatedPool = distributor.getVoucherPool(1);
        assertEq(updatedPool.signer, signerB);
        assertEq(updatedPool.cap, 1_000 ether);
        assertEq(updatedPool.maxClaimAmount, 400 ether);
        assertTrue(updatedPool.paused);

        distributor.setVoucherPoolPaused(1, false);
        assertFalse(distributor.getVoucherPool(1).paused);

        distributor.unpause();
        vm.stopPrank();

        assertFalse(distributor.paused());

        // Signer rotated while paused: old signer is invalid, new signer succeeds after unpause.
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory oldSignerSig = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        vm.expectRevert(IGenesisCreditDistributor.InvalidSignature.selector);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, oldSignerSig);

        bytes memory newSignerSig = _signMerkle(NEW_SIGNER_PK, 1, address(crUUSD), alice, deadline);
        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, newSignerSig);
        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC);
    }

    // ===== CEI Reentrancy Defense =====

    function test_ClaimMerkleAndClaimVoucher_ReentrancyCeiBlocked() external {
        ReentrantCreditMock reentrant = new ReentrantCreditMock(distributor, 10_000 ether);
        address reentrantAddr = address(reentrant);
        uint256 merkleAmount = 100 ether;

        bytes32 leaf = _leaf(reentrantAddr, merkleAmount);
        vm.prank(owner);
        distributor.createMerkleCampaign(12, reentrantAddr, leaf, false, address(0), 0, 0, 1_000 ether);

        bytes32[] memory emptyProof = new bytes32[](0);
        reentrant.armReentry(
            abi.encodeCall(
                GenesisCreditDistributor.claimMerkle,
                (uint256(12), merkleAmount, emptyProof, reentrantAddr, uint256(0), bytes(""))
            )
        );

        vm.prank(reentrantAddr);
        distributor.claimMerkle(12, merkleAmount, emptyProof, reentrantAddr, 0, bytes(""));

        assertEq(distributor.claimed(12, reentrantAddr), merkleAmount);
        assertEq(reentrant.balanceOf(reentrantAddr), merkleAmount);
        assertEq(reentrant.minted(address(distributor)), merkleAmount);
        assertEq(distributor.getMerkleCampaign(12).minted, merkleAmount);
        assertEq(distributor.remainingMerkleCampaignCap(12), 1_000 ether - merkleAmount);
        assertTrue(reentrant.reentryAttempted());
        assertFalse(reentrant.reentrySucceeded());
        assertEq(
            reentrant.reentryRevertData(),
            abi.encodeWithSelector(IGenesisCreditDistributor.AlreadyClaimed.selector, 12, reentrantAddr)
        );

        uint256 voucherAmount = 200 ether;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 voucherId = keccak256("reentrant-voucher");
        vm.prank(owner);
        distributor.createVoucherPool(12, reentrantAddr, signerB, 0, 0, 1_000 ether, 300 ether);

        bytes memory voucherSig =
            _signVoucher(SIGNER_B_PK, 12, voucherId, reentrantAddr, reentrantAddr, voucherAmount, deadline);
        reentrant.clearReentryResult();
        reentrant.armReentry(
            abi.encodeCall(
                GenesisCreditDistributor.claimVoucher,
                (uint256(12), voucherId, voucherAmount, reentrantAddr, deadline, voucherSig)
            )
        );

        vm.prank(reentrantAddr);
        distributor.claimVoucher(12, voucherId, voucherAmount, reentrantAddr, deadline, voucherSig);

        assertTrue(distributor.usedVoucher(12, voucherId));
        assertEq(reentrant.balanceOf(reentrantAddr), merkleAmount + voucherAmount);
        assertEq(reentrant.minted(address(distributor)), merkleAmount + voucherAmount);
        assertEq(distributor.getVoucherPool(12).minted, voucherAmount);
        assertEq(distributor.remainingVoucherPoolCap(12), 1_000 ether - voucherAmount);
        assertTrue(reentrant.reentryAttempted());
        assertFalse(reentrant.reentrySucceeded());
        assertEq(
            reentrant.reentryRevertData(),
            abi.encodeWithSelector(IGenesisCreditDistributor.VoucherAlreadyUsed.selector, 12, voucherId)
        );
    }

    // ===== Scoping Isolation =====

    function test_Scoping_SameVoucherIdAcrossPoolsAndSameAccountAcrossCampaigns() external {
        // Same account can claim in two distinct campaigns.
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, false, address(0), 0, 0, 1_000 ether);
        distributor.createMerkleCampaign(2, address(crUUSD), merkleRoot, false, address(0), 0, 0, 1_000 ether);
        vm.stopPrank();

        vm.prank(alice);
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));
        vm.prank(alice);
        distributor.claimMerkle(2, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));

        assertEq(distributor.claimed(1, alice), ALICE_ALLOC);
        assertEq(distributor.claimed(2, alice), ALICE_ALLOC);
        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC * 2);
        assertEq(crUUSD.minted(address(distributor)), ALICE_ALLOC * 2);

        // Same voucherId can be redeemed once per pool with valid per-pool signatures.
        vm.startPrank(owner);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);
        distributor.createVoucherPool(2, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);
        vm.stopPrank();

        bytes32 sharedVoucherId = keccak256("shared-voucher-id");
        uint256 deadline = block.timestamp + 1 hours;
        uint256 voucherAmount = 100 ether;
        bytes memory sigPool1 =
            _signVoucher(SIGNER_B_PK, 1, sharedVoucherId, address(crUUSD), alice, voucherAmount, deadline);
        bytes memory sigPool2 =
            _signVoucher(SIGNER_B_PK, 2, sharedVoucherId, address(crUUSD), alice, voucherAmount, deadline);

        vm.prank(alice);
        distributor.claimVoucher(1, sharedVoucherId, voucherAmount, alice, deadline, sigPool1);
        vm.prank(alice);
        distributor.claimVoucher(2, sharedVoucherId, voucherAmount, alice, deadline, sigPool2);

        assertTrue(distributor.usedVoucher(1, sharedVoucherId));
        assertTrue(distributor.usedVoucher(2, sharedVoucherId));
        assertEq(distributor.remainingVoucherPoolCap(1), 900 ether);
        assertEq(distributor.remainingVoucherPoolCap(2), 900 ether);
        assertEq(crUUSD.balanceOf(alice), ALICE_ALLOC * 2 + voucherAmount * 2);
        assertEq(crUUSD.minted(address(distributor)), ALICE_ALLOC * 2 + voucherAmount * 2);
    }

    // ===== Malformed ECDSA Signatures =====

    function test_RevertWhen_MalformedEcdsaSignatures() external {
        vm.startPrank(owner);
        distributor.createMerkleCampaign(1, address(crUUSD), merkleRoot, true, signerA, 0, 0, 1_000 ether);
        distributor.createVoucherPool(1, address(crUUSD), signerB, 0, 0, 1_000 ether, 300 ether);
        vm.stopPrank();

        uint256 deadline = block.timestamp + 1 hours;

        // Channel A: signed-required Merkle campaign.
        bytes memory validMerkleSig = _signMerkle(SIGNER_A_PK, 1, address(crUUSD), alice, deadline);
        (bytes32 rM, bytes32 sM, uint8 vM) = _splitSig(validMerkleSig);
        bytes32 highSM = bytes32(uint256(SECP256K1_N) - uint256(sM));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(0)));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, bytes(""));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(2)));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, hex"1234");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, highSM));
        distributor.claimMerkle(1, ALICE_ALLOC, aliceProof, alice, deadline, abi.encodePacked(rM, highSM, vM));

        vm.prank(alice);
        vm.expectRevert(ECDSA.ECDSAInvalidSignature.selector);
        distributor.claimMerkle(
            1, ALICE_ALLOC, aliceProof, alice, deadline, abi.encodePacked(bytes32(0), bytes32(0), uint8(27))
        );

        assertEq(distributor.claimed(1, alice), 0);
        assertEq(crUUSD.minted(address(distributor)), 0);
        assertEq(crUUSD.balanceOf(alice), 0);
        assertEq(distributor.remainingMerkleCampaignCap(1), 1_000 ether);

        // Channel B: voucher pool.
        bytes32 voucherId = keccak256("malformed-voucher");
        uint256 voucherAmount = 100 ether;
        bytes memory validVoucherSig =
            _signVoucher(SIGNER_B_PK, 1, voucherId, address(crUUSD), alice, voucherAmount, deadline);
        (bytes32 rV, bytes32 sV, uint8 vV) = _splitSig(validVoucherSig);
        bytes32 highSV = bytes32(uint256(SECP256K1_N) - uint256(sV));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(0)));
        distributor.claimVoucher(1, voucherId, voucherAmount, alice, deadline, bytes(""));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, uint256(2)));
        distributor.claimVoucher(1, voucherId, voucherAmount, alice, deadline, hex"1234");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, highSV));
        distributor.claimVoucher(1, voucherId, voucherAmount, alice, deadline, abi.encodePacked(rV, highSV, vV));

        vm.prank(alice);
        vm.expectRevert(ECDSA.ECDSAInvalidSignature.selector);
        distributor.claimVoucher(
            1, voucherId, voucherAmount, alice, deadline, abi.encodePacked(bytes32(0), bytes32(0), uint8(27))
        );

        assertFalse(distributor.usedVoucher(1, voucherId));
        assertEq(distributor.remainingVoucherPoolCap(1), 1_000 ether);
        assertEq(crUUSD.minted(address(distributor)), 0);
        assertEq(crUUSD.balanceOf(alice), 0);
    }

    // ===== Fuzz =====

    function testFuzz_MerkleCampaign_RespectsCapAndMonotonicLowering(uint96 initialCap, uint96 lowerCap) external {
        vm.prank(owner);
        distributor.createMerkleCampaign(11, address(crUUSD), merkleRoot, false, address(0), 0, 0, initialCap);

        vm.prank(creditOwner);
        crUUSD.setMintCap(address(distributor), type(uint128).max);

        uint256 mintedSoFar;
        uint256 expectedAliceBalance;
        uint256 expectedBobBalance;
        if (ALICE_ALLOC <= initialCap) {
            vm.prank(alice);
            distributor.claimMerkle(11, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));
            mintedSoFar += ALICE_ALLOC;
            expectedAliceBalance += ALICE_ALLOC;
        } else {
            vm.prank(alice);
            vm.expectRevert(
                abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, ALICE_ALLOC, initialCap)
            );
            distributor.claimMerkle(11, ALICE_ALLOC, aliceProof, alice, 0, bytes(""));
        }
        assertEq(crUUSD.balanceOf(alice), expectedAliceBalance);

        vm.prank(owner);
        distributor.setMerkleCampaignCap(11, lowerCap);

        uint256 remaining = lowerCap > mintedSoFar ? lowerCap - mintedSoFar : 0;
        assertEq(distributor.remainingMerkleCampaignCap(11), remaining);

        if (BOB_ALLOC <= remaining) {
            vm.prank(bob);
            distributor.claimMerkle(11, BOB_ALLOC, bobProof, bob, 0, bytes(""));
            mintedSoFar += BOB_ALLOC;
            expectedBobBalance += BOB_ALLOC;
        } else {
            vm.prank(bob);
            vm.expectRevert(
                abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, BOB_ALLOC, remaining)
            );
            distributor.claimMerkle(11, BOB_ALLOC, bobProof, bob, 0, bytes(""));
        }

        assertEq(distributor.getMerkleCampaign(11).minted, mintedSoFar);
        assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        assertEq(crUUSD.balanceOf(alice), expectedAliceBalance);
        assertEq(crUUSD.balanceOf(bob), expectedBobBalance);
        assertEq(crUUSD.totalSupply(), expectedAliceBalance + expectedBobBalance);
    }

    function testFuzz_VoucherPool_RespectsBothPoolCapAndMaxClaim(
        uint96 poolCap,
        uint96 maxClaim,
        uint96 amount1,
        uint96 amount2
    ) external {
        vm.assume(maxClaim > 0);

        vm.prank(owner);
        distributor.createVoucherPool(7, address(crUUSD), signerB, 0, 0, poolCap, maxClaim);

        vm.prank(creditOwner);
        crUUSD.setMintCap(address(distributor), type(uint128).max);

        uint256 deadline = block.timestamp + 1 days;
        bytes32 v1 = keccak256(abi.encode("v1", amount1));
        bytes32 v2 = keccak256(abi.encode("v2", amount2));

        uint256 mintedSoFar;
        uint256 expectedAliceBalance;
        uint256 expectedBobBalance;
        if (amount1 > 0 && amount1 <= maxClaim && amount1 <= poolCap) {
            bytes memory sig1 = _signVoucher(SIGNER_B_PK, 7, v1, address(crUUSD), alice, amount1, deadline);
            vm.prank(alice);
            distributor.claimVoucher(7, v1, amount1, alice, deadline, sig1);
            mintedSoFar += amount1;
            expectedAliceBalance += amount1;
        } else if (amount1 > maxClaim) {
            bytes memory sig1 = _signVoucher(SIGNER_B_PK, 7, v1, address(crUUSD), alice, amount1, deadline);
            vm.prank(alice);
            vm.expectRevert(
                abi.encodeWithSelector(IGenesisCreditDistributor.ClaimAmountExceedsMax.selector, amount1, maxClaim)
            );
            distributor.claimVoucher(7, v1, amount1, alice, deadline, sig1);
            assertEq(distributor.getVoucherPool(7).minted, mintedSoFar);
            assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        } else if (amount1 > poolCap) {
            bytes memory sig1 = _signVoucher(SIGNER_B_PK, 7, v1, address(crUUSD), alice, amount1, deadline);
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, amount1, poolCap));
            distributor.claimVoucher(7, v1, amount1, alice, deadline, sig1);
            assertEq(distributor.getVoucherPool(7).minted, mintedSoFar);
            assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        }
        assertEq(crUUSD.balanceOf(alice), expectedAliceBalance);

        uint256 remaining = poolCap > mintedSoFar ? poolCap - mintedSoFar : 0;
        assertEq(distributor.remainingVoucherPoolCap(7), remaining);

        if (amount2 > 0 && amount2 <= maxClaim && amount2 <= remaining) {
            bytes memory sig2 = _signVoucher(SIGNER_B_PK, 7, v2, address(crUUSD), bob, amount2, deadline);
            vm.prank(bob);
            distributor.claimVoucher(7, v2, amount2, bob, deadline, sig2);
            mintedSoFar += amount2;
            expectedBobBalance += amount2;
        } else if (amount2 > maxClaim) {
            bytes memory sig2 = _signVoucher(SIGNER_B_PK, 7, v2, address(crUUSD), bob, amount2, deadline);
            vm.prank(bob);
            vm.expectRevert(
                abi.encodeWithSelector(IGenesisCreditDistributor.ClaimAmountExceedsMax.selector, amount2, maxClaim)
            );
            distributor.claimVoucher(7, v2, amount2, bob, deadline, sig2);
            assertEq(distributor.getVoucherPool(7).minted, mintedSoFar);
            assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        } else if (amount2 > remaining) {
            bytes memory sig2 = _signVoucher(SIGNER_B_PK, 7, v2, address(crUUSD), bob, amount2, deadline);
            vm.prank(bob);
            vm.expectRevert(abi.encodeWithSelector(IGenesisCreditDistributor.CapExceeded.selector, amount2, remaining));
            distributor.claimVoucher(7, v2, amount2, bob, deadline, sig2);
            assertEq(distributor.getVoucherPool(7).minted, mintedSoFar);
            assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        }

        assertLe(mintedSoFar, poolCap);
        assertEq(crUUSD.minted(address(distributor)), mintedSoFar);
        assertEq(distributor.getVoucherPool(7).minted, mintedSoFar);
        assertEq(crUUSD.balanceOf(alice), expectedAliceBalance);
        assertEq(crUUSD.balanceOf(bob), expectedBobBalance);
        assertEq(crUUSD.totalSupply(), expectedAliceBalance + expectedBobBalance);
    }

    // ===== Helpers =====

    function _splitSig(bytes memory sig) internal pure returns (bytes32 r, bytes32 s, uint8 v) {
        require(sig.length == 65, "BAD_SIG_LEN");
        assembly {
            r := mload(add(sig, 0x20))
            s := mload(add(sig, 0x40))
            v := byte(0, mload(add(sig, 0x60)))
        }
    }

    function _leaf(address account, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, amount))));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _domainSeparator(address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH, EIP712_DOMAIN_NAME_HASH, EIP712_DOMAIN_VERSION_HASH, chainId, verifyingContract
            )
        );
    }

    function _signMerkle(uint256 pk, uint256 campaignId, address creditToken, address account, uint256 deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash =
            keccak256(abi.encode(MERKLE_CLAIM_TYPEHASH_LITERAL, campaignId, creditToken, account, deadline));
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", _domainSeparator(address(distributor), block.chainid), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signVoucher(
        uint256 pk,
        uint256 poolId,
        bytes32 voucherId,
        address creditToken,
        address account,
        uint256 amount,
        uint256 deadline
    ) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(VOUCHER_CLAIM_TYPEHASH_LITERAL, poolId, voucherId, creditToken, account, amount, deadline)
        );
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", _domainSeparator(address(distributor), block.chainid), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}
