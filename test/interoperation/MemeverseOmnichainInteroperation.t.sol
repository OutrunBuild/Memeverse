// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";

import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {ICrossChainSendErrors} from "../../src/common/types/ICrossChainSendErrors.sol";
import {
    IMemeverseOmnichainInteroperation
} from "../../src/interoperation/interfaces/IMemeverseOmnichainInteroperation.sol";
import {MemeverseOmnichainInteroperation} from "../../src/interoperation/MemeverseOmnichainInteroperation.sol";
import {NeverRenounceable} from "../../src/common/access/NeverRenounceable.sol";
import {
    MockInteroperationLauncher,
    MockInteroperationYieldVault,
    MockInteroperationOFT
} from "../mocks/interoperation/InteroperationMocks.sol";
import {LzEndpointRegistryMock} from "../mocks/common/LzEndpointRegistryMock.sol";

contract MemeverseOmnichainInteroperationTest is Test {
    using OptionsBuilder for bytes;

    address internal constant OWNER = address(0xABCD);
    address internal constant RECEIVER = address(0xBEEF);
    address internal constant OMNICHAIN_STAKER = address(0xCAFE);
    uint32 internal constant REMOTE_CHAIN_ID = 202;
    uint32 internal constant REMOTE_EID = 302;
    uint128 internal constant DELEGATION_COMPOSE_GAS_LIMIT = 300_000;
    // Delegation signature parameters: the signer key is arbitrary (the router does not verify — the governance-chain
    // staker does); only the shape checks run here.
    uint256 internal constant DELEGATION_PK = uint256(keccak256("delegation-signer-key"));
    address internal constant DELEGATEE = address(0xDADA);
    uint256 internal constant DELEGATION_NONCE = 7;
    uint256 internal constant DELEGATION_EXPIRY_OFFSET = 1 hours;

    MockInteroperationLauncher internal launcher;
    LzEndpointRegistryMock internal registry;
    MockInteroperationYieldVault internal yieldVault;
    MockInteroperationOFT internal memecoin;
    MemeverseOmnichainInteroperation internal interoperation;

    /// @notice Set up.
    function setUp() external {
        launcher = new MockInteroperationLauncher();
        registry = new LzEndpointRegistryMock();
        yieldVault = new MockInteroperationYieldVault();
        memecoin = new MockInteroperationOFT();
        interoperation = new MemeverseOmnichainInteroperation(
            OWNER,
            address(registry),
            address(launcher),
            OMNICHAIN_STAKER,
            115_000,
            135_000,
            DELEGATION_COMPOSE_GAS_LIMIT
        );
    }

    /// @notice Test constructor rejects zero omnichain memecoin staker.
    function testConstructorRejectsZeroOmnichainMemecoinStaker() external {
        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroAddress.selector);
        new MemeverseOmnichainInteroperation(
            OWNER, address(registry), address(launcher), address(0), 115_000, 135_000, DELEGATION_COMPOSE_GAS_LIMIT
        );
    }

    /// @notice Test quote memecoin staking rejects zero input.
    function testQuoteMemecoinStakingRejectsZeroInput() external {
        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.quoteMemecoinStaking(address(0), RECEIVER, 1 ether);
    }

    /// @notice Test quote memecoin staking rejects unregistered memecoin.
    function testQuoteMemecoinStakingRejectsUnregisteredMemecoin() external {
        _setLocalVerse(address(yieldVault));

        vm.expectRevert(IMemeverseLauncher.InvalidVerseId.selector);
        interoperation.quoteMemecoinStaking(address(0x9999), RECEIVER, 1 ether);
    }

    /// @notice Test quote memecoin staking returns zero for local governance chain.
    function testQuoteMemecoinStakingReturnsZeroForLocalGovernanceChain() external {
        _setLocalVerse(address(yieldVault));

        uint256 fee = interoperation.quoteMemecoinStaking(address(memecoin), RECEIVER, 1 ether);
        assertEq(fee, 0);
    }

    /// @notice Test quote memecoin staking builds remote send param.
    function testQuoteMemecoinStakingBuildsRemoteSendParam() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.25 ether);

        bytes memory expectedOptions = OptionsBuilder.newOptions()
            .addExecutorLzReceiveOption(115_000, 0)
            .addExecutorLzComposeOption(0, 135_000, 0);

        vm.expectCall(
            address(memecoin),
            abi.encodeWithSelector(
                IOFT.quoteSend.selector,
                SendParam({
                    dstEid: REMOTE_EID,
                    to: bytes32(uint256(uint160(OMNICHAIN_STAKER))),
                    amountLD: 2 ether,
                    minAmountLD: 0,
                    extraOptions: expectedOptions,
                    composeMsg: abi.encode(RECEIVER, address(yieldVault)),
                    oftCmd: abi.encode()
                }),
                false
            )
        );

        uint256 fee = interoperation.quoteMemecoinStaking(address(memecoin), RECEIVER, 2 ether);
        assertEq(fee, 0.25 ether);
    }

    /// @notice Test memecoin staking local path rejects empty vault and deposits to yield vault.
    function testMemecoinStakingLocalPathRejectsEmptyVaultAndDepositsToYieldVault() external {
        _setLocalVerse(address(0));
        memecoin.mint(address(this), 3 ether);
        memecoin.approve(address(interoperation), type(uint256).max);

        vm.expectRevert(IMemeverseOmnichainInteroperation.EmptyYieldVault.selector);
        interoperation.memecoinStaking(address(memecoin), RECEIVER, 3 ether);

        _setLocalVerse(address(yieldVault));
        interoperation.memecoinStaking(address(memecoin), RECEIVER, 3 ether);

        assertEq(yieldVault.lastDepositAmount(), 3 ether);
        assertEq(yieldVault.lastDepositReceiver(), RECEIVER);
    }

    /// @notice Test memecoin staking remote path checks fee and sends oft.
    function testMemecoinStakingRemotePathChecksFeeAndSendsOFT() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        memecoin.mint(address(this), 5 ether);
        memecoin.approve(address(interoperation), type(uint256).max);
        uint256 quotedFee = interoperation.quoteMemecoinStaking(address(memecoin), RECEIVER, 5 ether);

        vm.expectRevert(abi.encodeWithSelector(IMemeverseOmnichainInteroperation.InvalidLzFee.selector, quotedFee, 0));
        interoperation.memecoinStaking(address(memecoin), RECEIVER, 5 ether);

        interoperation.memecoinStaking{value: quotedFee}(address(memecoin), RECEIVER, 5 ether);

        assertEq(memecoin.lastRefundAddress(), address(this));
        assertEq(memecoin.lastSendValue(), quotedFee);
        assertEq(memecoin.lastSendNativeFee(), quotedFee);
        assertEq(memecoin.lastSendDstEid(), REMOTE_EID);
        assertEq(memecoin.lastSendTo(), bytes32(uint256(uint160(OMNICHAIN_STAKER))));
        assertEq(memecoin.lastSendComposeMsg(), abi.encode(RECEIVER, address(yieldVault)));
    }

    /// @notice Verifies remote staking rejects overpayment instead of trapping extra ETH in the interoperation contract.
    /// @dev Requires callers to provide the exact quoted LayerZero fee.
    function testMemecoinStakingRemotePathRevertsWhenLzFeeIsNotExact() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        memecoin.mint(address(this), 5 ether);
        memecoin.approve(address(interoperation), type(uint256).max);

        vm.expectRevert(
            abi.encodeWithSelector(IMemeverseOmnichainInteroperation.InvalidLzFee.selector, 0.4 ether, 0.41 ether)
        );
        interoperation.memecoinStaking{value: 0.41 ether}(address(memecoin), RECEIVER, 5 ether);
    }

    /// @notice Verifies local staking rejects accidental native value.
    /// @dev Prevents same-chain staking calls from trapping ETH in the interoperation contract.
    function testMemecoinStakingLocalPathRevertsWhenMsgValueProvided() external {
        _setLocalVerse(address(yieldVault));
        memecoin.mint(address(this), 3 ether);
        memecoin.approve(address(interoperation), type(uint256).max);

        vm.expectRevert(abi.encodeWithSelector(IMemeverseOmnichainInteroperation.InvalidLzFee.selector, 0, 1));
        interoperation.memecoinStaking{value: 1}(address(memecoin), RECEIVER, 3 ether);
    }

    /// @notice Test memecoin staking rejects unregistered memecoin.
    function testMemecoinStakingRejectsUnregisteredMemecoin() external {
        _setLocalVerse(address(yieldVault));

        vm.expectRevert(IMemeverseLauncher.InvalidVerseId.selector);
        interoperation.memecoinStaking(address(0x9999), RECEIVER, 1 ether);
    }

    /// @notice Test set gas limits only owner and rejects zero.
    function testSetGasLimitsOnlyOwnerAndRejectsZero() external {
        vm.prank(address(0x1234));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0x1234)));
        interoperation.setGasLimits(1, 1);

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.setGasLimits(0, 1);

        vm.expectEmit(false, false, false, true);
        emit IMemeverseOmnichainInteroperation.SetGasLimits(1, 2);
        vm.prank(OWNER);
        interoperation.setGasLimits(1, 2);
        assertEq(interoperation.oftReceiveGasLimit(), 1);
        assertEq(interoperation.omnichainStakingGasLimit(), 2);
    }

    /// @notice Fuzzes that every valid gas-limit update persists both configured values.
    function testFuzz_SetGasLimitsStoresPositiveValues(uint128 oftReceiveGasLimit, uint128 stakingGasLimit) external {
        oftReceiveGasLimit = uint128(bound(oftReceiveGasLimit, 1, type(uint128).max));
        stakingGasLimit = uint128(bound(stakingGasLimit, 1, type(uint128).max));

        vm.prank(OWNER);
        interoperation.setGasLimits(oftReceiveGasLimit, stakingGasLimit);

        assertEq(interoperation.oftReceiveGasLimit(), oftReceiveGasLimit);
        assertEq(interoperation.omnichainStakingGasLimit(), stakingGasLimit);
    }

    /// @notice Regression guard for the sub-`decimalConversionRate` truncation.
    /// @dev `_removeDust` truncates `amountLD / rate * rate`; for an 18-decimal memecoin (rate = 1e12) any
    ///      `0 < amount < 1e12` collapses to `amountReceivedLD = 0`. Before the fix this would silently pull the
    ///      dust into the router, send a zero-amount compose (zero position, full LZ fee), and strand the dust.
    ///      The router now rejects it with `DustAmount` BEFORE `_transferIn`, so the caller's balance is untouched.
    function testMemecoinStakingRemotePathRejectsSubConversionRateAmount() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 subRate = 1e12 - 1; // strictly below decimalConversionRate -> truncates to 0
        memecoin.mint(address(this), subRate);
        memecoin.approve(address(interoperation), type(uint256).max);

        vm.expectRevert(ICrossChainSendErrors.DustAmount.selector);
        interoperation.memecoinStaking{value: 0.4 ether}(address(memecoin), RECEIVER, subRate);

        // Guard fires BEFORE _transferIn: the caller still holds the full dust (no stranding).
        assertEq(memecoin.balanceOf(address(this)), subRate);
        assertEq(memecoin.balanceOf(address(interoperation)), 0);
    }

    /// @notice Quote path mirrors the send guard: a sub-rate amount reverts at quote time too.
    function testQuoteMemecoinStakingRejectsSubConversionRateAmount() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.25 ether);

        vm.expectRevert(ICrossChainSendErrors.DustAmount.selector);
        interoperation.quoteMemecoinStaking(address(memecoin), RECEIVER, 1e12 - 1);
    }

    /// @notice Boundary counterpart: an amount that is an exact multiple of `decimalConversionRate` passes the guard.
    /// @dev `amount == rate` (`1e12`) is an exact multiple (`_removeDust(1e12) == 1e12`, `amountSentLD == amountLD`),
    ///      so the guard accepts it. Pins the upper edge so a guard that wrongly rejected rate-sized amounts is caught.
    function testMemecoinStakingRemotePathAcceptsConversionRateAmount() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 rate = 1e12; // exactly the conversion rate -> an exact multiple, no truncation
        memecoin.mint(address(this), rate);
        memecoin.approve(address(interoperation), type(uint256).max);

        interoperation.memecoinStaking{value: 0.4 ether}(address(memecoin), RECEIVER, rate);

        // The full rate-sized amount was pulled and burned by the OFT send (no stranding).
        assertEq(memecoin.balanceOf(address(this)), 0);
        assertEq(memecoin.balanceOf(address(interoperation)), 0);
        assertEq(memecoin.lastSendDstEid(), REMOTE_EID);
    }

    /// @notice A non-exact-multiple amount above the rate does NOT revert — the un-burnt remainder is refunded to the
    ///         caller on the source chain, so nothing strands. Pins the refund behavior (vs the alternative of
    ///         reverting, which would force the caller to round to an exact multiple).
    /// @dev `amount = rate + 1` truncates to `amountSentLD = rate` (1 wei remainder). The send proceeds, then
    ///      `memecoinStaking` refunds the 1-wei remainder to `msg.sender`. The caller ends with 1 wei back; the
    ///      contract holds nothing.
    function testMemecoinStakingRemotePathRefundsNonExactMultipleRemainder() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 nonMultiple = 1e12 + 1; // above rate, not an exact multiple -> truncates to 1e12, 1 wei remainder
        memecoin.mint(address(this), nonMultiple);
        memecoin.approve(address(interoperation), type(uint256).max);

        // The mock reuses `nextGuid` (never incremented) as the send guid, so its current value is the emitted guid.
        vm.expectEmit(true, true, true, true);
        emit IMemeverseOmnichainInteroperation.OmnichainMemecoinStaking(
            memecoin.nextGuid(), address(this), RECEIVER, address(memecoin), nonMultiple, 1e12, 1
        );
        interoperation.memecoinStaking{value: 0.4 ether}(address(memecoin), RECEIVER, nonMultiple);

        // The 1-wei remainder was refunded to the caller; the contract holds nothing (no stranding).
        assertEq(memecoin.balanceOf(address(this)), 1, "remainder refunded");
        assertEq(memecoin.balanceOf(address(interoperation)), 0, "contract holds no dust");
        assertEq(memecoin.lastSendDstEid(), REMOTE_EID);
    }

    /// @notice A large whole-ether amount (an exact 1e12-multiple) sends the full amount with zero remainder — no
    ///         refund, nothing strands. Guards against a regression where the refund path or guard would wrongly
    ///         affect normal staking.
    /// @dev `1.5 ether == 1.5e18 == 1.5e6 * 1e12`, an exact multiple, so `_removeDust` leaves it unchanged and the
    ///      remainder is 0 (no refund transfer).
    function testMemecoinStakingRemotePathAcceptsWholeEtherAmount() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 wholeEther = 1.5 ether; // 1.5e18 = 1.5e6 * 1e12, an exact multiple
        memecoin.mint(address(this), wholeEther);
        memecoin.approve(address(interoperation), type(uint256).max);

        interoperation.memecoinStaking{value: 0.4 ether}(address(memecoin), RECEIVER, wholeEther);

        assertEq(memecoin.balanceOf(address(this)), 0);
        assertEq(memecoin.balanceOf(address(interoperation)), 0);
    }

    /// @notice Test renounceOwnership is permanently disabled (never-renounceable repo invariant).
    function testRenounceOwnershipIsDisabled() external {
        vm.prank(OWNER);
        vm.expectRevert(NeverRenounceable.OwnershipRenounceDisabled.selector);
        interoperation.renounceOwnership();
    }

    function _setLocalVerse(address yieldVaultAddress) internal {
        launcher.setMemeverse(address(memecoin), _verse(uint32(block.chainid), yieldVaultAddress));
    }

    function _setRemoteVerse(address yieldVaultAddress) internal {
        registry.setEndpoint(REMOTE_CHAIN_ID, REMOTE_EID);
        launcher.setMemeverse(address(memecoin), _verse(REMOTE_CHAIN_ID, yieldVaultAddress));
    }

    function _verse(uint32 govChainId, address yieldVaultAddress)
        internal
        pure
        returns (IMemeverseLauncher.Memeverse memory verse)
    {
        verse.yieldVault = yieldVaultAddress;
        verse.omnichainIds = new uint32[](1);
        verse.omnichainIds[0] = govChainId;
    }

    // -------------------------------------------------------------------------------------------
    // Delegation entry (`memecoinStakingWithDelegation` / `quoteMemecoinStakingWithDelegation`)
    // -------------------------------------------------------------------------------------------

    /// @notice Builds the 65-byte (r, s, v) delegation signature over an arbitrary digest — the router only checks
    ///         the shape (65 bytes, v ∈ {27, 28}); the governance-chain staker performs the EIP-712 recovery.
    function _delegationSignature(bytes32 digest) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DELEGATION_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @notice A well-formed 65-byte signature for the happy-path calls.
    function _validDelegationSignature() internal view returns (bytes memory) {
        return _delegationSignature(keccak256("delegation-digest"));
    }

    /// @notice The delegation expiry used by the happy-path calls (strictly in the future).
    function _delegationExpiry() internal view returns (uint256) {
        return block.timestamp + DELEGATION_EXPIRY_OFFSET;
    }

    /// @notice Delegation send: the OFT carries exactly the 256-byte frame `(receiver, vault, delegatee, nonce,
    ///         expiry, v, r, s)`, the event/redeem-address/refund contract mirrors the legacy remote path, and the
    ///         non-exact-multiple remainder (1 wei) is refunded to the caller in the same transaction.
    /// @dev `amount = 1e12 + 1` truncates to `amountSentLD = 1e12` (1 wei remainder), exercising both the frame
    ///      byte-equality and the refund path in one send.
    function testMemecoinStakingWithDelegationSends256ByteFrameAndRefundsRemainder() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 amount = 1e12 + 1;
        memecoin.mint(address(this), amount);
        memecoin.approve(address(interoperation), type(uint256).max);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DELEGATION_PK, keccak256("delegation-digest"));

        vm.expectEmit(true, true, true, true);
        emit IMemeverseOmnichainInteroperation.OmnichainMemecoinStaking(
            memecoin.nextGuid(), address(this), RECEIVER, address(memecoin), amount, 1e12, 1
        );
        interoperation.memecoinStakingWithDelegation{value: 0.4 ether}(
            address(memecoin),
            RECEIVER,
            amount,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            abi.encodePacked(r, s, v)
        );

        bytes memory expectedFrame =
            abi.encode(RECEIVER, address(yieldVault), DELEGATEE, DELEGATION_NONCE, _delegationExpiry(), v, r, s);
        assertEq(memecoin.lastSendComposeMsg().length, 256, "delegation frame must be exactly 256 bytes");
        assertEq(memecoin.lastSendComposeMsg(), expectedFrame, "frame bytes must match the encoded delegation");
        assertEq(memecoin.lastRefundAddress(), address(this), "remainder refunds the caller");
        assertEq(memecoin.lastSendValue(), 0.4 ether);
        // 1-wei remainder refunded to the caller; the contract holds nothing.
        assertEq(memecoin.balanceOf(address(this)), 1, "remainder refunded");
        assertEq(memecoin.balanceOf(address(interoperation)), 0, "contract holds no dust");
    }

    /// @notice Delegation send pins the exact SendParam handed to `IOFT.quoteSend`: the compose options
    ///         use the delegation gas budget (not the legacy 135k), and the compose payload is the 256-byte frame.
    /// @dev `vm.expectCall` byte-matches the quoteSend calldata; the subsequent `IOFT.send` receives the same struct
    ///      because the router passes it through unchanged. (`_requireNonZeroRemoteDelivery` goes through
    ///      `quoteOFT`, a different selector, so it does not collide with this expectation.)
    function testMemecoinStakingWithDelegationPinsSendParamOptions() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.4 ether);
        uint256 amount = 2 ether;
        memecoin.mint(address(this), amount);
        memecoin.approve(address(interoperation), type(uint256).max);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DELEGATION_PK, keccak256("delegation-digest"));
        bytes memory expectedOptions = OptionsBuilder.newOptions()
            .addExecutorLzReceiveOption(115_000, 0)
            .addExecutorLzComposeOption(0, DELEGATION_COMPOSE_GAS_LIMIT, 0);
        SendParam memory expectedSendParam = SendParam({
            dstEid: REMOTE_EID,
            to: bytes32(uint256(uint160(OMNICHAIN_STAKER))),
            amountLD: amount,
            minAmountLD: 0,
            extraOptions: expectedOptions,
            composeMsg: abi.encode(
                RECEIVER, address(yieldVault), DELEGATEE, DELEGATION_NONCE, _delegationExpiry(), v, r, s
            ),
            oftCmd: abi.encode()
        });

        vm.expectCall(address(memecoin), abi.encodeWithSelector(IOFT.quoteSend.selector, expectedSendParam, false));
        interoperation.memecoinStakingWithDelegation{value: 0.4 ether}(
            address(memecoin),
            RECEIVER,
            amount,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            abi.encodePacked(r, s, v)
        );
    }

    /// @notice Delegation quote pins its exact SendParam: 256-byte frame with zeroed delegation words (the fee
    ///         depends on payload size and options only) and the delegation compose gas budget; the mock quote is
    ///         returned verbatim.
    function testQuoteMemecoinStakingWithDelegationPinsQuoteSendCall() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.3 ether);

        bytes memory expectedOptions = OptionsBuilder.newOptions()
            .addExecutorLzReceiveOption(115_000, 0)
            .addExecutorLzComposeOption(0, DELEGATION_COMPOSE_GAS_LIMIT, 0);
        SendParam memory expectedSendParam = SendParam({
            dstEid: REMOTE_EID,
            to: bytes32(uint256(uint160(OMNICHAIN_STAKER))),
            amountLD: 2 ether,
            minAmountLD: 0,
            extraOptions: expectedOptions,
            composeMsg: abi.encode(
                RECEIVER, address(yieldVault), address(0), uint256(0), uint256(0), uint8(0), bytes32(0), bytes32(0)
            ),
            oftCmd: abi.encode()
        });

        vm.expectCall(address(memecoin), abi.encodeWithSelector(IOFT.quoteSend.selector, expectedSendParam, false));
        uint256 fee = interoperation.quoteMemecoinStakingWithDelegation(address(memecoin), RECEIVER, 2 ether);
        assertEq(fee, 0.3 ether);
    }

    /// @notice With a payload-length-priced fee model, the 256-byte delegation quote prices strictly above the
    ///         64-byte legacy quote, and a delegation send paid with the legacy quote reverts `InvalidLzFee` with
    ///         (delegation quote, legacy quote) — the caller's ETH is untouched by the failed call.
    function testDelegationQuoteExceedsLegacyQuoteAndSendRejectsLegacyFee() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.setQuoteFee(0.25 ether);
        memecoin.setComposeLengthFeePerByte(1);
        uint256 amount = 5 ether;
        memecoin.mint(address(this), amount);
        memecoin.approve(address(interoperation), type(uint256).max);

        uint256 legacyQuote = interoperation.quoteMemecoinStaking(address(memecoin), RECEIVER, amount);
        uint256 delegationQuote = interoperation.quoteMemecoinStakingWithDelegation(address(memecoin), RECEIVER, amount);
        assertGt(delegationQuote, legacyQuote, "256-byte frame must price above the 64-byte legacy frame");
        assertEq(legacyQuote, 0.25 ether + 64, "legacy surcharge: 64 payload bytes");
        assertEq(delegationQuote, 0.25 ether + 256, "delegation surcharge: 256 payload bytes");

        uint256 ethBefore = address(this).balance;
        vm.expectRevert(
            abi.encodeWithSelector(
                IMemeverseOmnichainInteroperation.InvalidLzFee.selector, delegationQuote, legacyQuote
            )
        );
        interoperation.memecoinStakingWithDelegation{value: legacyQuote}(
            address(memecoin),
            RECEIVER,
            amount,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );
        assertEq(address(this).balance, ethBefore, "failed exact-fee check must not move ETH");
    }

    /// @notice A local governance route has no delegated cross-chain send: both the quote and the send revert
    ///         `DelegationRequiresRemoteRoute` (unlike the legacy quote, which returns 0), and no token moves.
    function testDelegationRevertsOnLocalRoute() external {
        _setLocalVerse(address(yieldVault));
        memecoin.mint(address(this), 3 ether);
        memecoin.approve(address(interoperation), type(uint256).max);

        vm.expectRevert(IMemeverseOmnichainInteroperation.DelegationRequiresRemoteRoute.selector);
        interoperation.quoteMemecoinStakingWithDelegation(address(memecoin), RECEIVER, 3 ether);

        uint256 tokenBefore = memecoin.balanceOf(address(this));
        vm.expectRevert(IMemeverseOmnichainInteroperation.DelegationRequiresRemoteRoute.selector);
        interoperation.memecoinStakingWithDelegation{value: 0.4 ether}(
            address(memecoin),
            RECEIVER,
            3 ether,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );
        assertEq(memecoin.balanceOf(address(this)), tokenBefore, "failed route check must not move tokens");
    }

    /// @notice Signature shape fail-fast runs BEFORE the route lookup: an unregistered memecoin paired with a
    ///         malformed signature reverts `InvalidSignatureLength` (not the launcher's `InvalidVerseId`).
    function test_RevertWhen_DelegationSignatureLengthIsNot65() external {
        _setLocalVerse(address(yieldVault));
        bytes memory sig65 = _validDelegationSignature();

        vm.expectRevert(IMemeverseOmnichainInteroperation.InvalidSignatureLength.selector);
        interoperation.memecoinStakingWithDelegation(
            address(0x9999), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, _delegationExpiry(), new bytes(0)
        );

        vm.expectRevert(IMemeverseOmnichainInteroperation.InvalidSignatureLength.selector);
        interoperation.memecoinStakingWithDelegation(
            address(0x9999),
            RECEIVER,
            1 ether,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            abi.encodePacked(sig65, hex"ff") // 66 bytes
        );

        // 64 bytes: the r/s pair without the trailing v byte.
        vm.expectRevert(IMemeverseOmnichainInteroperation.InvalidSignatureLength.selector);
        interoperation.memecoinStakingWithDelegation(
            address(0x9999),
            RECEIVER,
            1 ether,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            abi.encodePacked(bytes32(uint256(0x11)), bytes32(uint256(0x22)))
        );
    }

    /// @notice A recovery id outside {27, 28} reverts `InvalidSignatureV` for the boundary values 0, 1, 26, 29 and
    ///         255; the failure fires before any token movement.
    function test_RevertWhen_DelegationSignatureVIsNot27Or28() external {
        _setLocalVerse(address(yieldVault));
        memecoin.mint(address(this), 1 ether);
        memecoin.approve(address(interoperation), type(uint256).max);
        uint256 tokenBefore = memecoin.balanceOf(address(this));

        uint8[5] memory badV = [uint8(0), 1, 26, 29, 255];
        for (uint256 i = 0; i < badV.length; i++) {
            bytes memory sig = abi.encodePacked(bytes32(uint256(0x11)), bytes32(uint256(0x22)), bytes1(badV[i]));
            vm.expectRevert(IMemeverseOmnichainInteroperation.InvalidSignatureV.selector);
            interoperation.memecoinStakingWithDelegation(
                address(memecoin), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, _delegationExpiry(), sig
            );
        }
        assertEq(memecoin.balanceOf(address(this)), tokenBefore, "v checks must fail before any token moves");
    }

    /// @notice An expiry at or before the current block timestamp reverts `DelegationExpired`; an expiry strictly in
    ///         the future passes the check (execution continues into the route lookup — local route then reverts
    ///         `DelegationRequiresRemoteRoute`). All expiry failures fire before any token movement.
    function test_RevertWhen_DelegationExpiryIsNotStrictlyFuture() external {
        _setLocalVerse(address(yieldVault));
        memecoin.mint(address(this), 1 ether);
        memecoin.approve(address(interoperation), type(uint256).max);
        bytes memory sig = _validDelegationSignature();

        vm.expectRevert(IMemeverseOmnichainInteroperation.DelegationExpired.selector);
        interoperation.memecoinStakingWithDelegation(
            address(memecoin), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, block.timestamp - 1, sig
        );
        assertEq(memecoin.balanceOf(address(this)), 1 ether, "past-expiry failure must fire before any token moves");

        // Boundary: expiry == block.timestamp is NOT strictly future — still expired.
        vm.expectRevert(IMemeverseOmnichainInteroperation.DelegationExpired.selector);
        interoperation.memecoinStakingWithDelegation(
            address(memecoin), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, block.timestamp, sig
        );

        // expiry = block.timestamp + 1 passes the expiry check and proceeds into the route lookup (local route
        // -> DelegationRequiresRemoteRoute), pinning the check order (expiry gate, then route).
        vm.expectRevert(IMemeverseOmnichainInteroperation.DelegationRequiresRemoteRoute.selector);
        interoperation.memecoinStakingWithDelegation(
            address(memecoin), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, block.timestamp + 1, sig
        );
    }

    /// @notice Zero-input fail-fast mirrors the legacy entry: zero memecoin, receiver, or amount each revert
    ///         `ZeroInput`.
    function test_RevertWhen_DelegationInputIsZero() external {
        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.memecoinStakingWithDelegation(
            address(0), RECEIVER, 1 ether, DELEGATEE, DELEGATION_NONCE, _delegationExpiry(), _validDelegationSignature()
        );

        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.memecoinStakingWithDelegation(
            address(memecoin),
            address(0),
            1 ether,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );

        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.memecoinStakingWithDelegation(
            address(memecoin),
            RECEIVER,
            0,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );
    }

    /// @notice The dust guard covers the delegation path: an amount below `decimalConversionRate` reverts
    ///         `DustAmount` at send time (before any token moves) and at quote time.
    function test_RevertWhen_DelegationAmountCollapsesToDust() external {
        _setRemoteVerse(address(yieldVault));
        memecoin.mint(address(this), 1e12 - 1);
        memecoin.approve(address(interoperation), type(uint256).max);
        uint256 tokenBefore = memecoin.balanceOf(address(this));

        vm.expectRevert(ICrossChainSendErrors.DustAmount.selector);
        interoperation.memecoinStakingWithDelegation{value: 0.4 ether}(
            address(memecoin),
            RECEIVER,
            1e12 - 1,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );
        assertEq(memecoin.balanceOf(address(this)), tokenBefore, "dust guard must fire before any token moves");

        vm.expectRevert(ICrossChainSendErrors.DustAmount.selector);
        interoperation.quoteMemecoinStakingWithDelegation(address(memecoin), RECEIVER, 1e12 - 1);
    }

    /// @notice An unregistered memecoin with a fully valid delegation signature reaches the launcher route lookup
    ///         and reverts its `InvalidVerseId` (signature checks pass first).
    function test_RevertWhen_DelegationMemecoinIsUnregistered() external {
        vm.expectRevert(IMemeverseLauncher.InvalidVerseId.selector);
        interoperation.memecoinStakingWithDelegation(
            address(0x9999),
            RECEIVER,
            1 ether,
            DELEGATEE,
            DELEGATION_NONCE,
            _delegationExpiry(),
            _validDelegationSignature()
        );
    }

    /// @notice Only the owner may adjust the delegation compose gas budget, zero is rejected, and a successful set
    ///         emits `SetDelegationGasLimit` and updates only the delegation getter (legacy getters unchanged).
    function testSetDelegationGasLimitOnlyOwnerAndRejectsZero() external {
        vm.prank(address(0x1234));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0x1234)));
        interoperation.setDelegationGasLimit(1);

        vm.prank(OWNER);
        vm.expectRevert(IMemeverseOmnichainInteroperation.ZeroInput.selector);
        interoperation.setDelegationGasLimit(0);

        vm.expectEmit(false, false, false, true);
        emit IMemeverseOmnichainInteroperation.SetDelegationGasLimit(400_000);
        vm.prank(OWNER);
        interoperation.setDelegationGasLimit(400_000);
        assertEq(interoperation.omnichainStakingDelegationGasLimit(), 400_000);
        // The legacy pair is untouched by the delegation setter.
        assertEq(interoperation.oftReceiveGasLimit(), 115_000);
        assertEq(interoperation.omnichainStakingGasLimit(), 135_000);
    }

    /// @notice Fuzzes that every positive delegation gas-limit update persists.
    function testFuzz_SetDelegationGasLimitStoresPositiveValues(uint128 delegationGasLimit) external {
        delegationGasLimit = uint128(bound(delegationGasLimit, 1, type(uint128).max));

        vm.prank(OWNER);
        interoperation.setDelegationGasLimit(delegationGasLimit);

        assertEq(interoperation.omnichainStakingDelegationGasLimit(), delegationGasLimit);
    }
}
