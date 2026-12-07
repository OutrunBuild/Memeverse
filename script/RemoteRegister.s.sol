// SPDX-License-Identifier: UNLICENSED
/* solhint-disable one-contract-per-file */
// solhint-disable no-console
pragma solidity ^0.8.35;

// The probe and both entrypoints share one byte-identical wire shape so the hub quote and the spoke
// send charge exactly the same fee; splitting the file would let the shapes drift apart.

import {Script, console2} from "forge-std/Script.sol";

import {IMemeverseRegistrar, IMemeverseRegistrationCenter} from "../src/verse/interfaces/IMemeverseRegistrar.sol";

/// @notice Shared probe shape: LayerZero prices bytes, not contents, so step 1 (quote on the hub)
///         and step 2 (send on the spoke) must build byte-identical shapes for the fee to be exact.
contract RemoteRegisterProbe {
    function _ids() internal pure returns (uint32[] memory ids) {
        ids = new uint32[](3);
        ids[0] = 84532;
        ids[1] = 11155111;
        ids[2] = 421614;
    }

    function _param(address uusd, string memory sym, uint256 durationDays)
        internal
        pure
        returns (IMemeverseRegistrationCenter.RegistrationParam memory param)
    {
        param = IMemeverseRegistrationCenter.RegistrationParam({
            name: "Remote Gas Verify",
            symbol: sym,
            uri: "urn:outrun:verse:rgas",
            desc: "remote-origin gas verification",
            communities: new string[](0),
            durationDays: durationDays,
            omnichainIds: _ids(),
            uAsset: uusd,
            flashGenesis: true
        });
    }
}

/// @notice Step 1: run on the HUB chain, prints the center's fan-out fee for the probe param.
///         uniqueId/endTime/unlockTime are hub-generated at execution; placeholders keep the
///         encoded length identical, so the quote matches what _omnichainSend will charge.
contract QuoteHubFanOutFee is Script, RemoteRegisterProbe {
    function run() external {
        address center = vm.envAddress("MEMEVERSE_REGISTRATION_CENTER");
        address uusd = vm.envAddress("UUSD");
        string memory sym = vm.envOr("VERSE_SYMBOL", string("RGAS"));
        uint256 durationDays = vm.envOr("VERSE_DURATION_DAYS", uint256(3));

        IMemeverseRegistrationCenter.RegistrationParam memory param = _param(uusd, sym, durationDays);
        IMemeverseRegistrar.MemeverseParam memory shape = IMemeverseRegistrar.MemeverseParam({
            name: param.name,
            symbol: param.symbol,
            uri: param.uri,
            desc: param.desc,
            communities: param.communities,
            uniqueId: 0, // placeholder — length-only pricing
            endTime: 0,
            unlockTime: 0,
            omnichainIds: param.omnichainIds,
            uAsset: param.uAsset,
            flashGenesis: param.flashGenesis
        });

        (uint256 totalFee,,) = IMemeverseRegistrationCenter(center).quoteSend(param.omnichainIds, abi.encode(shape));
        console2.log("HUB_FANOUT_FEE=%s", totalFee);
    }
}

/// @notice Step 2: run on the SPOKE chain, sends the remote-origin registration probe through the
///         Omni registrar's registerAtCenter (the same path the launch UI's cross-chain submit
///         takes).
///
///         Omnichain value semantics (mirrors the launch UI flow): the registrar's `value` is the
///         executor native-drop that lands on the hub as registration()'s msg.value, which the hub
///         spends on the per-remote-chain fan-out sends (InsufficientLzFee gate in
///         MemeverseRegistrationCenterUpgradeable._omnichainSend). Passing zero strands every
///         omnichain registration on the hub and sticks the inbound channel.
///
///         Usage:
///           forge script script/RemoteRegister.s.sol:QuoteHubFanOutFee --rpc-url <hub>
///           HUB_FANOUT_FEE=<step-1 output> forge script script/RemoteRegister.s.sol:RemoteRegister \
///               --rpc-url <spoke> --broadcast
contract RemoteRegister is Script, RemoteRegisterProbe {
    function run() external {
        address registrar = vm.envAddress("MEMEVERSE_REGISTRAR");
        address uusd = vm.envAddress("UUSD");
        string memory sym = vm.envOr("VERSE_SYMBOL", string("RGAS"));
        uint256 durationDays = vm.envOr("VERSE_DURATION_DAYS", uint256(3));

        IMemeverseRegistrationCenter.RegistrationParam memory param = _param(uusd, sym, durationDays);

        // Hub-side fan-out fee is fetched out-of-band (this script runs on the spoke; the center
        // lives on the hub). Step 1 quotes it with a byte-identical shape.
        uint256 hubFee = vm.envUint("HUB_FANOUT_FEE");
        // Native drop carried to the hub: fan-out fee + 10%, same 11/10 headroom as the launch UI.
        uint128 value = uint128(hubFee + hubFee / 10);

        // Total = spoke->hub send + the drop itself. Anything above the live quote at send time is
        // refunded to msg.sender via the endpoint refund path, so the extra 10% costs nothing.
        uint256 quoted = IMemeverseRegistrar(registrar).quoteRegister(param, value);
        uint256 withHeadroom = quoted + quoted / 10;

        vm.startBroadcast();
        IMemeverseRegistrar(registrar).registerAtCenter{value: withHeadroom}(param, value);
        vm.stopBroadcast();

        console2.log("REMOTE_REGISTER_SENT symbol=%s hubFee=%s drop=%s", sym, hubFee, value);
        console2.log("REMOTE_REGISTER_SENT quoted=%s sent=%s", quoted, withHeadroom);
    }
}
