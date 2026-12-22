// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";

import {IReferralPayObserver, ReferralHookMock} from "../mocks/referral/ReferralHookMock.sol";
import {ReferralRegistryFixture} from "./ReferralRegistry.t.sol";

/// @title ReferralRegistryClaimTest
/// @notice Claiming accrued rebates: checks-effects-interactions against the hook payout, the
///         reentrancy guard, the zero and invalid cases, claimability after expiry, and the event shape.
/// @dev The test contract is the hook mock's payout observer, so it can read the Registry from inside
///      the payout and try to re-enter it.
contract ReferralRegistryClaimTest is ReferralRegistryFixture, IReferralPayObserver {
    /// @dev Default tier 1 rebate rate, in bps of the total swap fee.
    uint256 internal constant T1_REBATE_BPS = 500;

    /// @dev A protocol fee whose shares are all exact.
    uint256 internal constant SWAP_FEE = 70e6;

    /// @notice Token paid out by the hook when token transfers are switched on.
    MockERC20 internal payoutToken;

    // ----- Seen from inside the hook's payout -----

    /// @notice Pending balance of the referrer while the hook is being paid.
    uint256 public pendingSeenDuringPay;
    /// @notice Hook custody of the currency while the hook is being paid.
    uint256 public custodySeenDuringPay;
    /// @notice How many payouts the observer was called for.
    uint256 public observedPayouts;
    /// @notice Makes the observer call `claimRebate` again from inside the payout.
    bool public reenterClaim;
    /// @notice Revert data of the nested claim (empty when it did not revert).
    bytes public nestedClaimRevert;

    /// @notice Adds an ERC20 as an eligible currency, so payouts can transfer a real token.
    function setUp() public override {
        super.setUp();
        payoutToken = new MockERC20("Payout Token", "PAYOUT", 18);
        hook.setProtocolFeeCurrency(Currency.wrap(address(payoutToken)), true);
        vm.prank(OWNER);
        registry.setActivityThreshold(address(payoutToken), 1);
    }

    /// @notice Observer entry: records what the Registry and the hook look like mid-payout.
    function onRebatePaid(address currency, address recipient, uint256) external override {
        assertEq(msg.sender, address(hook), "only the hook notifies the observer");
        observedPayouts += 1;
        pendingSeenDuringPay = registry.pendingRebate(REFERRER, currency);
        custodySeenDuringPay = hook.rebateCustody(currency);
        if (reenterClaim) {
            try registry.claimRebate(currency, recipient) {
                nestedClaimRevert = bytes("");
            } catch (bytes memory reason) {
                nestedClaimRevert = reason;
            }
        }
    }

    // -----------------------------------------------------------------
    // Happy path and checks-effects-interactions
    // -----------------------------------------------------------------

    /// @notice A claim pays the whole pending balance, clears it, releases the custody and announces it.
    function test_Claim_PaysPendingAndClearsIt() public {
        uint256 accrued = _accrue(UUSD, 3);
        assertEq(accrued, 3 * _share(SWAP_FEE, T1_REBATE_BPS));
        assertEq(hook.rebateCustody(UUSD), accrued, "custody backs the ledger before the claim");

        vm.expectEmit(true, true, true, true, registryProxy);
        emit IMemeverseReferralRegistry.ReferralRebateClaimed(REFERRER, UUSD, STRANGER, accrued);
        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, accrued, "returned amount");
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0, "pending cleared");
        assertEq(hook.payRebateCallCount(), 1, "the hook was asked to pay once");
        assertEq(hook.lastPayCurrency(), UUSD, "currency handed to the hook");
        assertEq(hook.lastPayRecipient(), STRANGER, "recipient handed to the hook");
        assertEq(hook.lastPayAmount(), accrued, "amount handed to the hook");
        assertEq(hook.rebateCustody(UUSD), 0, "custody released");
    }

    /// @notice The event lists the referrer, the currency, the recipient and the amount, in that order.
    function test_Claim_EventListsReferrerCurrencyRecipientAmount() public {
        uint256 accrued = _accrue(UUSD, 1);
        vm.recordLogs();

        vm.prank(REFERRER);
        registry.claimRebate(UUSD, STRANGER);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].emitter, registryProxy, "emitted by the Registry");
        assertEq(logs[0].topics.length, 4, "three indexed addresses");
        assertEq(logs[0].topics[0], IMemeverseReferralRegistry.ReferralRebateClaimed.selector);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(REFERRER))), "referrer");
        assertEq(logs[0].topics[2], bytes32(uint256(uint160(UUSD))), "currency");
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(STRANGER))), "recipient");
        assertEq(abi.decode(logs[0].data, (uint256)), accrued, "amount");
    }

    /// @notice Checks-effects-interactions: the pending balance is already zero and the claim already
    ///         announced when the hook is paid, while the hook custody is still untouched.
    function test_Claim_ZeroesPendingAndAnnouncesBeforeTheHookIsPaid() public {
        uint256 accrued = _accrue(UUSD, 2);
        hook.setPayObserver(address(this));

        vm.expectEmit(true, true, true, true, registryProxy);
        emit IMemeverseReferralRegistry.ReferralRebateClaimed(REFERRER, UUSD, STRANGER, accrued);
        vm.prank(REFERRER);
        registry.claimRebate(UUSD, STRANGER);

        assertEq(observedPayouts, 1, "the observer ran inside the payout");
        assertEq(pendingSeenDuringPay, 0, "pending is zero while the hook is paid");
        assertEq(custodySeenDuringPay, accrued, "the hook has not released its custody yet");
    }

    /// @notice The hook really transfers the currency token to the recipient out of its custody.
    function test_Claim_HookTransfersTheTokenToTheRecipient() public {
        uint256 accrued = _accrue(address(payoutToken), 2);
        payoutToken.mint(address(hook), accrued);
        hook.setTransferOnPay(true);

        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(address(payoutToken), STRANGER);

        assertEq(amount, accrued);
        assertEq(payoutToken.balanceOf(STRANGER), accrued, "recipient paid in kind");
        assertEq(payoutToken.balanceOf(address(hook)), 0, "custody emptied");
    }

    // -----------------------------------------------------------------
    // Reverts and rollbacks
    // -----------------------------------------------------------------

    /// @notice A hook payout that reverts rolls the whole claim back: the pending balance stays.
    function test_RevertIf_HookPayoutFails_WholeClaimRollsBack() public {
        uint256 accrued = _accrue(UUSD, 2);
        hook.setPayRevert(true);

        vm.prank(REFERRER);
        vm.expectRevert(ReferralHookMock.PayRebateFailed.selector);
        registry.claimRebate(UUSD, STRANGER);

        assertEq(registry.pendingRebate(REFERRER, UUSD), accrued, "pending restored");
        assertEq(hook.rebateCustody(UUSD), accrued, "custody untouched");
        assertEq(hook.payRebateCallCount(), 0, "the reverted payout left no trace in the hook");
    }

    /// @notice A hook whose custody is short refuses the payout, and the claim rolls back with it.
    function test_RevertIf_HookCustodyIsShort_WholeClaimRollsBack() public {
        // A hook that never took the rebate into custody: the swap is accounted without the custody step.
        address referee = _refereeAt(REFERRER, 0);
        _bindAndTrade(referee, REFERRER);
        vm.prank(address(hook));
        (uint256 accrued,) = registry.onReferredSwap(referee, address(0), UUSD, SWAP_FEE);
        assertEq(hook.rebateCustody(UUSD), 0, "no custody for this ledger");

        vm.prank(REFERRER);
        vm.expectRevert(
            abi.encodeWithSelector(ReferralHookMock.InsufficientRebateCustody.selector, UUSD, uint256(0), accrued)
        );
        registry.claimRebate(UUSD, STRANGER);

        assertEq(registry.pendingRebate(REFERRER, UUSD), accrued, "pending restored");
    }

    /// @notice `claimRebate` is non-reentrant: a second claim from inside the payout is refused.
    function test_Claim_IsNonReentrant() public {
        uint256 accrued = _accrue(UUSD, 2);
        hook.setPayObserver(address(this));
        reenterClaim = true;

        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, accrued, "the outer claim completes");
        assertEq(observedPayouts, 1, "the nested claim never reached the hook");
        assertEq(
            bytes4(nestedClaimRevert),
            ReentrancyGuard.ReentrancyGuardReentrantCall.selector,
            "the nested claim hit the reentrancy guard"
        );
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0);
    }

    /// @notice A zero recipient is refused before anything is read, even with nothing pending.
    function test_RevertIf_RecipientIsZero() public {
        _accrue(UUSD, 1);
        vm.prank(REFERRER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidRecipient.selector);
        registry.claimRebate(UUSD, address(0));

        vm.prank(STRANGER);
        vm.expectRevert(IMemeverseReferralRegistry.InvalidRecipient.selector);
        registry.claimRebate(UUSD, address(0));
        assertEq(hook.payRebateCallCount(), 0, "the hook was never asked to pay");
    }

    // -----------------------------------------------------------------
    // Zero pending, ownership of the ledger, expiry
    // -----------------------------------------------------------------

    /// @notice Nothing pending returns zero without reverting, paying or announcing anything.
    function test_Claim_ZeroPending_ReturnsZeroWithoutEventOrPayout() public {
        vm.recordLogs();

        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, 0);
        assertEq(hook.payRebateCallCount(), 0, "the hook was not asked to pay");
        assertEq(_recordedLogCount(), 0, "no event");
    }

    /// @notice Pending balances belong to their referrer: nobody claims on their behalf.
    function test_Claim_OnlyTheReferrerClaimsTheirOwnPending() public {
        uint256 accrued = _accrue(UUSD, 2);

        vm.prank(OTHER_REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, 0, "the other referrer has nothing pending");
        assertEq(hook.payRebateCallCount(), 0, "no payout happened");
        assertEq(registry.pendingRebate(REFERRER, UUSD), accrued, "the owner's balance is intact");

        // The owner may still direct the payout to any recipient.
        vm.prank(REFERRER);
        assertEq(registry.claimRebate(UUSD, address(hook)), accrued, "recipient may be any address");
    }

    /// @notice Ledgers are per currency: claiming one leaves the others untouched.
    function test_Claim_LedgersArePerCurrency() public {
        uint256 inUusd = _accrue(UUSD, 1);
        uint256 inToken = _accrue(address(payoutToken), 2);

        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, inUusd);
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0);
        assertEq(registry.pendingRebate(REFERRER, address(payoutToken)), inToken, "other ledger intact");
        assertEq(hook.rebateCustody(UUSD), 0);
        assertEq(hook.rebateCustody(address(payoutToken)), inToken);
    }

    /// @notice Rebates credited before the windows lapsed stay claimable after them.
    function test_Claim_PendingStaysClaimableAfterExpiry() public {
        address referee = _refereeAt(REFERRER, 0);
        uint64 firstTradeAt = _bindAndTrade(referee, REFERRER);
        uint256 accrued = _accrue(UUSD, 2);

        vm.warp(firstTradeAt + 800 days);
        (uint256 rebate, uint256 discount) = _referredSwap(referee, UUSD, SWAP_FEE);
        assertEq(rebate, 0, "nothing new accrues after 730 days");
        assertEq(discount, 0);

        vm.prank(REFERRER);
        uint256 amount = registry.claimRebate(UUSD, STRANGER);

        assertEq(amount, accrued, "the old balance is paid in full");
        assertEq(registry.pendingRebate(REFERRER, UUSD), 0);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Accrues `swaps` tier 1 rebates for `REFERRER` in `currency` through one bound referee.
    function _accrue(address currency, uint256 swaps) internal returns (uint256 accrued) {
        address referee = _refereeAt(REFERRER, 0);
        if (!registry.hasTraded(referee)) {
            _bindAndTrade(referee, REFERRER);
        }
        for (uint256 i = 0; i < swaps; i++) {
            (uint256 rebate,) = _referredSwap(referee, currency, SWAP_FEE);
            accrued += rebate;
        }
    }
}
