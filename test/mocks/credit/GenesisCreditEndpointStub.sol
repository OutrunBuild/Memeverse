// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @notice Minimal LayerZero endpoint stub for GenesisCredit tests: supports `setDelegate`
///         (OFTCore constructor).
contract GenesisCreditEndpointStub {
    address public delegate;

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }
}
