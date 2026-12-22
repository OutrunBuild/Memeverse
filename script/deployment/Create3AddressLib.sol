// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Bytes32AddressLib} from "solmate/utils/Bytes32AddressLib.sol";

import {IOutrunDeployer} from "./interfaces/IOutrunDeployer.sol";

/// @title Create3AddressLib
/// @notice Shared CREATE3 address derivation for the deployment scripts: the proxy slot that OutrunDeployer
///         deploys through and the bytecode hash of that proxy.
library Create3AddressLib {
    using Bytes32AddressLib for bytes32;

    /// @notice Creation codehash of the solmate CREATE3 proxy through which OutrunDeployer deploys.
    bytes32 internal constant CREATE3_PROXY_BYTECODE_HASH = keccak256(hex"67363d3d37363d34f03d5260086018f3");

    /// @dev Address of the minimal proxy that OutrunDeployer deploys through (solmate CREATE3): a CREATE2 of
    ///      a fixed 15-byte runtime, keyed by the sender-namespaced salt. The artifact then lands at the
    ///      address derived from this proxy's first transaction.
    function create3ProxyAddress(IOutrunDeployer outrunDeployer, address deployerNamespace, bytes32 salt)
        internal
        pure
        returns (address create3Proxy)
    {
        bytes32 hashedSalt = keccak256(abi.encodePacked(deployerNamespace, salt));
        create3Proxy = keccak256(
                abi.encodePacked(bytes1(0xFF), address(outrunDeployer), hashedSalt, CREATE3_PROXY_BYTECODE_HASH)
            )
            .fromLast20Bytes();
    }
}
