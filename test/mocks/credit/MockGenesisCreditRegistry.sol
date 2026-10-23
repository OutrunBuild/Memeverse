// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IGenesisCreditRegistry} from "../../../src/credit/interfaces/IGenesisCreditRegistry.sol";

/// @title MockGenesisCreditRegistry
/// @notice Minimal `IGenesisCreditRegistry` stub for POLendUpgradeable unit tests. Test code wires
///         (uAsset -> credit) pairs directly via `setCreditOf`, avoiding any reliance on the
///         real factory/clone deployment path (those are exercised in dedicated factory tests).
contract MockGenesisCreditRegistry is IGenesisCreditRegistry {
    mapping(address => address) internal _credits;

    /// @notice Register a credit token for the given uAsset.
    /// @dev Tests-only setter; bypasses the deterministic clone deployment used in production.
    function setCreditOf(address uAsset, address credit) external {
        _credits[uAsset] = credit;
    }

    /// @inheritdoc IGenesisCreditRegistry
    function creditOf(address uAsset) external view returns (address) {
        return _credits[uAsset];
    }

    /// @inheritdoc IGenesisCreditRegistry
    function predictCredit(address uAsset) external view returns (address) {
        return _credits[uAsset];
    }

    /// @inheritdoc IGenesisCreditRegistry
    function deployCredit(address, string calldata, string calldata, address) external pure returns (address) {
        revert("not implemented");
    }
}
