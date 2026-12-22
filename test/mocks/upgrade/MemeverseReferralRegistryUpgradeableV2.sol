// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {MemeverseReferralRegistryCore} from "../../../src/referral/MemeverseReferralRegistryUpgradeable.sol";

/**
 * @title Memeverse Referral Registry V2 (rebate-window extension upgrade target)
 * @notice Upgrade target used by the Registry upgrade tests to exercise a longer referrer rebate window:
 *         the production Registry logic with the rebate window taken from 730 to 1000 days and the
 *         discount window left at 365 days.
 * @dev Implements the two abstract window functions of the core and changes nothing else, which is the
 *     whole content of a window-extension upgrade. It binds the same ERC-7201 namespace as the deployed
 *     leaf, so a proxy keeps every relationship, ledger entry and setting across the jump. Like the
 *     deployed leaf it takes no constructor argument.
 *     The initializer is disabled like the deployed leaf's: only the proxy is ever initialized, and the
 *     upgrade call carries no data. Inherits the abstract production core on purpose (it is declared
 *     `abstract contract`) and no concrete production contract.
 */
contract MemeverseReferralRegistryUpgradeableV2 layout at erc7201("outrun.storage.MemeverseReferralRegistry")
    is
    MemeverseReferralRegistryCore
{
    /// @notice Rebate window installed by this implementation, in seconds.
    uint64 internal constant REBATE_WINDOW = 1000 days;

    /// @notice Discount window installed by this implementation, in seconds (unchanged).
    uint64 internal constant DISCOUNT_WINDOW = 365 days;

    /// @notice Rebate window installed by this implementation, in seconds.
    function rebateWindow() external pure returns (uint64) {
        return REBATE_WINDOW;
    }

    /// @notice Discount window installed by this implementation, in seconds.
    function discountWindow() external pure returns (uint64) {
        return DISCOUNT_WINDOW;
    }

    constructor() {
        _disableInitializers();
    }

    /// @notice Returns the upgrade-target version marker.
    function upgradeVersion() external pure returns (uint256) {
        return 2;
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _rebateWindow() internal pure override returns (uint64) {
        return REBATE_WINDOW;
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _discountWindow() internal pure override returns (uint64) {
        return DISCOUNT_WINDOW;
    }
}

/**
 * @title Memeverse Referral Registry V2, discount-window variant (upgrade target)
 * @notice Second upgrade target: the rebate window stays at 730 days and the discount window is taken
 *         from 365 to 500 days. Lets the upgrade tests prove that each window moves on its own.
 * @dev Same contract shape and rationale as `MemeverseReferralRegistryUpgradeableV2`.
 */
contract MemeverseReferralRegistryUpgradeableV2LongDiscount layout at erc7201(
        "outrun.storage.MemeverseReferralRegistry"
    )
    is
    MemeverseReferralRegistryCore
{
    /// @notice Rebate window installed by this implementation, in seconds (unchanged).
    uint64 internal constant REBATE_WINDOW = 730 days;

    /// @notice Discount window installed by this implementation, in seconds.
    uint64 internal constant DISCOUNT_WINDOW = 500 days;

    /// @notice Discount window installed by this implementation, in seconds.
    function discountWindow() external pure returns (uint64) {
        return DISCOUNT_WINDOW;
    }

    constructor() {
        _disableInitializers();
    }

    /// @notice Returns the upgrade-target version marker.
    function upgradeVersion() external pure returns (uint256) {
        return 3;
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _rebateWindow() internal pure override returns (uint64) {
        return REBATE_WINDOW;
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _discountWindow() internal pure override returns (uint64) {
        return DISCOUNT_WINDOW;
    }
}

/**
 * @title Memeverse Referral Registry, leaf without the storage namespace (negative sample)
 * @notice A leaf of the Registry core that deliberately leaves out the
 *         `layout at erc7201("outrun.storage.MemeverseReferralRegistry")` clause every real leaf carries.
 *         It compiles like any other leaf and passes the upgrade gate, but it addresses the Registry
 *         storage from slot zero instead of from the namespace.
 * @dev Exists only for the Registry upgrade tests, which use it to pin the rule that every leaf must
 *     repeat the namespace clause: behind a proxy this leaf reads none of the namespaced state and
 *     writes where no real leaf looks. It inherits the abstract production core on purpose (it is
 *     declared `abstract contract`) and no concrete production contract, and is never an upgrade
 *     target outside the tests.
 */
contract MemeverseReferralRegistryUpgradeableWithoutNamespace is MemeverseReferralRegistryCore {
    /// @notice Returns the upgrade-target version marker.
    function upgradeVersion() external pure returns (uint256) {
        return 4;
    }

    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _rebateWindow() internal pure override returns (uint64) {
        return 730 days;
    }

    /// @inheritdoc MemeverseReferralRegistryCore
    function _discountWindow() internal pure override returns (uint64) {
        return 365 days;
    }
}
