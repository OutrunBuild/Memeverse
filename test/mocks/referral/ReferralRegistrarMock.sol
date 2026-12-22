// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IMemeverseReferralRegistry} from "../../../src/referral/interfaces/IMemeverseReferralRegistry.sol";

/**
 * @title ReferralRegistrarMock
 * @notice Stand-in for an external registrar contract: the only thing it does is bind referrals on the
 *         Registry, the way a campaign contract would inside its own flow.
 * @dev Gives the tests a caller with contract code that reaches `bindReferral` through a plain external
 *      call, and keeps the last answer so a test can also assert what the Registry returned to the
 *      registrar. Inherits no production contract.
 */
contract ReferralRegistrarMock {
    /// @notice Registry the mock binds on.
    IMemeverseReferralRegistry public immutable registry;

    /// @notice How many bindings the mock attempted.
    uint256 public bindCallCount;

    /// @notice Whether the last `bind` call reported a bound referee, and to whom.
    bool public lastBound;
    address public lastReferee;
    address public lastReferrer;

    /// @param registry_ Registry proxy address.
    constructor(address registry_) {
        registry = IMemeverseReferralRegistry(registry_);
    }

    /// @notice Binds `referrer` to `referee` on the Registry.
    /// @param referee Referee to bind.
    /// @param referrer Referrer to bind.
    /// @return bound The Registry's answer: true unless the referee is already bound locally or has
    ///      already traded.
    function bind(address referee, address referrer) external returns (bool bound) {
        bindCallCount += 1;
        lastReferee = referee;
        lastReferrer = referrer;
        bound = registry.bindReferral(referee, referrer);
        lastBound = bound;
    }
}
