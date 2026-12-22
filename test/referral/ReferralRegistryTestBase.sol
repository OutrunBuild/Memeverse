// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";

import {ReferralHookMock} from "../mocks/referral/ReferralHookMock.sol";
import {ReferralRegistrarMock} from "../mocks/referral/ReferralRegistrarMock.sol";

/// @title ReferralRegistryTestBase
/// @notice Shared Registry test plumbing: the Registry under test, its hook and registrar doubles,
///         the preview answer struct, the attribution rule read-out and the preview call helpers.
/// @dev The Registry fixture and the invariant handler both read the Registry this way, so "the
///      swap's referrer" and the preview answers are computed by one copy of the rule.
abstract contract ReferralRegistryTestBase is Test {
    /// @notice Answer of the two Registry previews.
    struct Preview {
        uint8 tier;
        uint256 rebate;
        uint256 discount;
        bool eligible;
    }

    IMemeverseReferralRegistry internal registry;
    ReferralHookMock internal hook;
    ReferralRegistrarMock internal registrar;

    /// @notice Whether `referrerHint` is a usable referrer for `referee`: non-zero and not the referee.
    function _isValidReferrer(address referee, address referrerHint) internal pure returns (bool) {
        return referrerHint != address(0) && referrerHint != referee;
    }

    /// @notice The referrer of one swap under the attribution rule: the hint when valid, otherwise the
    ///         referee's bound referrer.
    function _swapReferrer(address referee, address referrerHint) internal view returns (address) {
        return _isValidReferrer(referee, referrerHint) ? referrerHint : registry.referrerOf(referee);
    }

    /// @notice Runs `previewReferral` without an address and reads it as a struct.
    function _previewReferral(address referee, address currency, uint256 protocolFee)
        internal
        view
        returns (Preview memory preview)
    {
        return _previewReferralWithHint(referee, address(0), currency, protocolFee);
    }

    /// @notice Runs `previewReferral` with the swap's own address and reads it as a struct.
    function _previewReferralWithHint(address referee, address referrerHint, address currency, uint256 protocolFee)
        internal
        view
        returns (Preview memory preview)
    {
        (preview.tier, preview.rebate, preview.discount, preview.eligible) =
            registry.previewReferral(referee, referrerHint, currency, protocolFee);
    }

    /// @notice Runs `previewFirstSwap` and reads it as a struct.
    function _previewFirstSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
        internal
        view
        returns (Preview memory preview)
    {
        (preview.tier, preview.rebate, preview.discount, preview.eligible) =
            registry.previewFirstSwap(referee, referrerHint, currency, protocolFee);
    }
}
