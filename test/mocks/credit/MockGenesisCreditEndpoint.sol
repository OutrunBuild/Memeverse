// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {
    MessagingFee,
    MessagingReceipt,
    MessagingParams
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/// @notice Minimal LayerZero endpoint stand-in supporting `setDelegate`, `quote`, and `send`.
contract MockGenesisCreditEndpoint {
    address public delegate;
    mapping(address oapp => address delegate_) internal _delegates;
    uint32 public lastDstEid;
    bytes32 public lastReceiver;
    bytes public lastMessage;
    bytes public lastOptions;
    address public lastRefundAddress;
    uint256 public lastNativeValue;
    uint256 public quoteNativeFee;
    bool public revertOnSetDelegate;

    function setRevertOnSetDelegate(bool revertOnSetDelegate_) external {
        revertOnSetDelegate = revertOnSetDelegate_;
    }

    function setDelegate(address delegate_) external {
        if (revertOnSetDelegate) revert("SET_DELEGATE_REVERTED");
        delegate = delegate_;
        _delegates[msg.sender] = delegate_;
    }

    /// @notice LayerZero EndpointV2 `delegates(address)` readback for an OApp.
    function delegates(address oapp) external view returns (address) {
        address registered = _delegates[oapp];
        return registered != address(0) ? registered : delegate;
    }

    function setQuoteNativeFee(uint256 nativeFee) external {
        quoteNativeFee = nativeFee;
    }

    function quote(MessagingParams calldata params, address sender) external view returns (MessagingFee memory fee) {
        params;
        sender;
        fee = MessagingFee({nativeFee: quoteNativeFee, lzTokenFee: 0});
    }

    function send(MessagingParams calldata params, address refundAddress)
        external
        payable
        returns (MessagingReceipt memory receipt)
    {
        lastDstEid = params.dstEid;
        lastReceiver = params.receiver;
        lastMessage = params.message;
        lastOptions = params.options;
        lastRefundAddress = refundAddress;
        lastNativeValue = msg.value;
        receipt = MessagingReceipt({
            guid: bytes32("send-guid"), nonce: 1, fee: MessagingFee({nativeFee: msg.value, lzTokenFee: 0})
        });
    }
}
