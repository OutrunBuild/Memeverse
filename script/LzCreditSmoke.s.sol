// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Script, console2} from "forge-std/Script.sol";

interface IOFTSmoke {
    struct SendParam {
        uint32 dstEid;
        bytes32 to;
        uint256 amountLD;
        uint256 minAmountLD;
        bytes extraOptions;
        bytes composeMsg;
        bytes oftCmd;
    }

    struct MessagingFee {
        uint256 nativeFee;
        uint256 lzTokenFee;
    }
    function quote(SendParam calldata _sendParam, bool _payInLzToken)
        external
        view
        returns (MessagingFee memory, IOFTSmoke.OFTReceiptView memory);

    struct OFTReceiptView {
        uint256 amountSentLD;
        uint256 amountReceivedLD;
    }
    function send(SendParam calldata _sendParam, MessagingFee calldata _fee, address _refundAddress)
        external
        payable
        returns (MessagingFee memory, OFTReceiptView memory);
}

contract LzCreditSmoke is Script {
    function run() external {
        address token = vm.envAddress("SMOKE_TOKEN");
        uint32 dstEid = uint32(vm.envUint("SMOKE_DST_EID"));
        uint256 amount = vm.envUint("SMOKE_AMOUNT");
        address sender = vm.envAddress("SMOKE_SENDER");
        vm.startBroadcast(sender);
        IOFTSmoke.SendParam memory p = IOFTSmoke.SendParam({
            dstEid: dstEid,
            to: bytes32(uint256(uint160(sender))),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: bytes.concat(bytes2(uint16(1)), bytes32(uint256(500000))),
            composeMsg: "",
            oftCmd: ""
        });
        if (vm.envUint("SMOKE_DO_SEND") == 1) {
            IOFTSmoke.MessagingFee memory fee = IOFTSmoke.MessagingFee({nativeFee: 5 ether / 100, lzTokenFee: 0});
            IOFTSmoke(token).send{value: 5 ether / 100}(p, fee, sender);
            console2.log("sent ok");
        }
        vm.stopBroadcast();
    }
}
