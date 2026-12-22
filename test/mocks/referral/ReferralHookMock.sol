// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @notice Observer notified from inside the hook mock's `payRebate`.
/// @dev A test implements it to read the Registry while a payout is in flight, which is how the claim
///      tests observe that the pending balance is already zeroed when the hook is paid.
interface IReferralPayObserver {
    /// @param currency Currency being paid.
    /// @param recipient Payout destination.
    /// @param amount Amount being paid.
    function onRebatePaid(address currency, address recipient, uint256 amount) external;
}

/**
 * @title ReferralHookMock
 * @notice Stand-in for the hook on the Registry side of the referral integration. Models the two hook
 *         functions the Registry deals with: `payRebate` and the `referralRegistry()` pointer that
 *         `setHook` verifies.
 * @dev Like the real hook, it answers only to its Registry, keeps a rebate custody counter per currency,
 *         and refuses a payout larger than that custody. The Registry tests drive the swap accounting
 *         directly, so the counter is fed by `recordRebate`, the step the hook performs at settlement.
 *         Payout behavior is configurable: transfer the currency token, revert on demand, and notify an
 *         observer. It also mirrors the hook's protocol-fee currency registry, which deployment tooling
 *         asserts before the Registry is bound to the hook. Inherits no production contract.
 */
contract ReferralHookMock {
    error NotRegistry();
    error InsufficientRebateCustody(address currency, uint256 available, uint256 required);
    error PayRebateFailed();

    /// @notice Address `referralRegistry()` returns, and the only caller allowed to pay.
    address public registry;

    /// @notice Rebate custody per currency: what the hook took possession of and has not paid out yet.
    mapping(address currency => uint256 amount) public rebateCustody;

    /// @notice Currencies registered as protocol-fee currencies, keyed by their plain address.
    mapping(address currency => bool supported) public supportedProtocolFeeCurrencies;

    /// @notice Registers or removes a protocol-fee currency, as the hook owner does with
    ///         `setProtocolFeeCurrency`.
    /// @param currency Currency to register or remove.
    /// @param supported Whether `supportedProtocolFeeCurrencies` answers true for it.
    function setProtocolFeeCurrency(Currency currency, bool supported) external {
        supportedProtocolFeeCurrencies[Currency.unwrap(currency)] = supported;
    }

    // ----- `payRebate` record and behavior switches -----

    uint256 public payRebateCallCount;
    address public lastPayCurrency;
    address public lastPayRecipient;
    uint256 public lastPayAmount;
    /// @notice Makes every `payRebate` revert.
    bool public payReverts;
    /// @notice Makes `payRebate` transfer the currency token to the recipient (off by default).
    bool public transferOnPay;
    /// @notice Observer notified at the start of every `payRebate`; zero disables the notification.
    address public payObserver;

    /// @notice Sets the address `referralRegistry()` returns.
    /// @dev Call it with the Registry proxy address before `setHook`.
    /// @param registry_ Registry proxy address.
    function setReferralRegistry(address registry_) external {
        registry = registry_;
    }

    /// @notice The Registry pointer the real hook reads from its storage.
    /// @return registry_ The configured Registry address.
    function referralRegistry() external view returns (address registry_) {
        registry_ = registry;
    }

    /// @notice Credits rebate custody, as the hook does when a swap takes the rebate.
    /// @param currency Rebate currency.
    /// @param amount Rebate taken into custody.
    function recordRebate(address currency, uint256 amount) external {
        rebateCustody[currency] += amount;
    }

    /// @notice Arms or disarms the payout revert.
    /// @param revert_ Whether `payRebate` reverts.
    function setPayRevert(bool revert_) external {
        payReverts = revert_;
    }

    /// @notice Switches the token transfer on payout on or off.
    /// @param enabled Whether `payRebate` transfers the currency token.
    function setTransferOnPay(bool enabled) external {
        transferOnPay = enabled;
    }

    /// @notice Sets the observer notified from inside `payRebate`.
    /// @param observer Observer address, or zero to disable.
    function setPayObserver(address observer) external {
        payObserver = observer;
    }

    /// @notice Pays rebate custody in `currency` to `recipient`, as the hook does for a claim.
    /// @dev Only the Registry may call. The custody counter is checked and decremented before any
    ///      transfer, and the transfer result is enforced. The observer, when set, is notified before
    ///      anything else so it sees the Registry mid-payout.
    /// @param currency Rebate currency to pay.
    /// @param recipient Payout destination.
    /// @param amount Amount to pay.
    function payRebate(Currency currency, address recipient, uint256 amount) external {
        if (msg.sender != registry) revert NotRegistry();
        address token = Currency.unwrap(currency);
        uint256 available = rebateCustody[token];
        if (available < amount) revert InsufficientRebateCustody(token, available, amount);
        if (payObserver != address(0)) {
            IReferralPayObserver(payObserver).onRebatePaid(token, recipient, amount);
        }
        rebateCustody[token] = available - amount;
        payRebateCallCount += 1;
        lastPayCurrency = token;
        lastPayRecipient = recipient;
        lastPayAmount = amount;
        if (payReverts) revert PayRebateFailed();
        if (transferOnPay && !IERC20(token).transfer(recipient, amount)) {
            revert PayRebateFailed();
        }
    }
}
