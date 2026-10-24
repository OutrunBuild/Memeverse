// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Script, console2} from "forge-std/Script.sol";

interface IEndpointCfg {
    function setConfig(address _oapp, address _lib, SetConfigParam[] calldata _params) external;
}

struct SetConfigParam {
    uint32 eid;
    uint32 configType;
    bytes config;
}

struct UlnConfig {
    uint64 confirmations;
    uint8 requiredDVNCount;
    uint8 optionalDVNCount;
    uint8 optionalDVNThreshold;
    address[] requiredDVNs;
    address[] optionalDVNs;
}

/// @notice Sets the app-level ULN config of an OApp.
///         - Without CFG_DVN: resets to all-inherit (every field 0/empty), falling back
///           to the LayerZero default for that path.
///         - With CFG_DVN: overrides requiredDVNs to [CFG_DVN] (confirmations still
///           inherits the default). Used on the RECEIVE library to self-attest
///           packets on testnets where the default DVN infrastructure is dormant.
contract LzSetConfig is Script {
    function run() external {
        address oapp = vm.envAddress("CFG_OAPP");
        uint32 eid = uint32(vm.envUint("CFG_EID"));
        address lib = vm.envAddress("CFG_LIB"); // send OR receive ULN, explicit
        address ep = 0x6EDCE65403992e310A62460808c4b910D972f10f;
        vm.startBroadcast(vm.envAddress("CFG_SENDER"));
        UlnConfig memory cfg = UlnConfig({
            confirmations: 0,
            requiredDVNCount: 0,
            optionalDVNCount: 0,
            optionalDVNThreshold: 0,
            requiredDVNs: new address[](0),
            optionalDVNs: new address[](0)
        });
        if (vm.envOr("CFG_DVN", address(0)) != address(0)) {
            cfg.requiredDVNCount = 1;
            cfg.requiredDVNs = new address[](1);
            cfg.requiredDVNs[0] = vm.envAddress("CFG_DVN");
        }
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam({eid: eid, configType: 2, config: abi.encode(cfg)}); // CONFIG_TYPE_ULN = 2
        IEndpointCfg(ep).setConfig(oapp, lib, params);
        console2.log("ULN config set");
        vm.stopBroadcast();
    }
}
