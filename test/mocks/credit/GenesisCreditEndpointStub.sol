// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @notice Minimal LayerZero endpoint stub for GenesisCredit tests: supports `setDelegate`
///         (OFTCore constructor) and exposes `eid()` (auto-generated getter of the immutable).
contract GenesisCreditEndpointStub {
    address public delegate;
    uint32 public immutable eid;

    constructor(uint32 eid_) {
        eid = eid_;
    }

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }
}
