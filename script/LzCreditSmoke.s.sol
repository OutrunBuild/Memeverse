// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

/// @notice LZ cross-chain delivery smoke (phase 13 component): sends the smallest shareable
///         credit unit (1 SD = 1e12 LD; OFT sharedDecimals=6, so 1 wei LD converts to 0 SD and
///         cannot be sent) from the local chain to the first peered remote chain, proving the
///         end-to-end path: peers -> source burn -> LZ packet -> destination lzReceive -> mint.
///         Delivery is asynchronous; the orchestrator polls for arrival (this script only sends
///         and logs destEid/fee). Tops up the broadcaster via faucet.claimHeld when short. Run on
///         any peered chain with `bash script/deploy.sh <chain-alias> lzsmoke`.
///         NOTE: GenesisCredit uses the canonical OFT ABI (quoteSend/send), not the OutrunOFT
///         `quote` interface; options MUST be built via OptionsBuilder (0x0003 layout) — a
///         hand-rolled 0x0001 prefix is rejected by the executor.
import {BaseScript} from "./BaseScript.s.sol";
import {console2} from "forge-std/console2.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT, SendParam, MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingFee} from "@layerzerolabs/oapp-evm/contracts/oapp/OAppSender.sol";

interface IERC20Lite {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IRegistryLite {
    function creditOf(address) external view returns (address);
}

interface IFaucetLite {
    function claimHeld(address) external;
}

interface IOAppCoreLite {
    function endpoint() external view returns (address);
    function peers(uint32) external view returns (bytes32);
}

interface ILzEndpointLite {
    function eid() external view returns (uint32);
}

contract LzCreditSmoke is BaseScript {
    using OptionsBuilder for bytes;

    /// Candidate testnet eids, same set as OutstakeScript._sharedOmnichainIds
    uint32[4] internal ALL_EIDS = [uint32(40102), uint32(40245), uint32(40231), uint32(40161)];

    function run() external {
        address owner = vm.envAddress("OWNER");
        // deploy.sh broadcasts with `--private-key PRIVATE_KEY`, so `deployer` (resolved from
        // PRIVATE_KEY in BaseScript.setUp) is the account that signs and pays. OFT.send burns from
        // msg.sender, so balance checks, faucet top-up, and approval must target the broadcaster,
        // while `OWNER` is only the destination recipient and may differ from the broadcaster.
        address broadcaster = deployer;
        address registry = vm.envAddress("CREDIT_FACTORY_PROXY");
        address ueth = vm.envAddress("UETH");

        address credit = IRegistryLite(registry).creditOf(ueth);
        require(credit != address(0), "CREDIT_MISSING");
        uint32 localEid = ILzEndpointLite(IOAppCoreLite(credit).endpoint()).eid();

        // Destination: LZ_SMOKE_DST_EID when set, otherwise the first non-local eid with a
        // configured peer.
        uint32 destEid = uint32(vm.envOr("LZ_SMOKE_DST_EID", uint256(0)));
        if (destEid == 0) {
            for (uint256 i; i < 4; ++i) {
                if (ALL_EIDS[i] == localEid) continue;
                if (IOAppCoreLite(credit).peers(ALL_EIDS[i]) != bytes32(0)) {
                    destEid = ALL_EIDS[i];
                    break;
                }
            }
        }
        require(destEid != localEid, "DST_EID_IS_LOCAL");
        require(destEid != 0 && IOAppCoreLite(credit).peers(destEid) != bytes32(0), "NO_PEER_CONFIGURED");

        uint256 amount = 1e12; // 1 SD: sharedDecimals=6 -> conversion rate 10^(18-6)=1e12;
        bool needClaim = IERC20Lite(credit).balanceOf(broadcaster) < amount;
        address faucet = needClaim ? vm.envAddress("FAUCET") : address(0);
        vm.startBroadcast(broadcaster);
        // claimHeld must run INSIDE the broadcast block: pre-broadcast calls in a forge script
        // are simulations only and never land.
        if (needClaim) {
            IFaucetLite(faucet).claimHeld(credit);
        }
        require(IERC20Lite(credit).balanceOf(broadcaster) >= amount, "INSUFFICIENT_CREDIT");
        IERC20Lite(credit).approve(credit, amount);
        SendParam memory sp = SendParam({
            dstEid: destEid,
            to: bytes32(uint256(uint160(owner))),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: OptionsBuilder.newOptions().addExecutorLzReceiveOption(300000, 0),
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = IOFT(credit).quoteSend(sp, false);
        // The guid is the operator's only handle for polling this async delivery; the send result is the
        // MessagingReceipt (not a bool), so capturing it is the real result check.
        // Refund any excess native fee to the broadcaster, who paid it.
        // solhint-disable-next-line check-send-result
        (MessagingReceipt memory receipt,) = IOFT(credit).send{value: fee.nativeFee}(sp, fee, broadcaster);
        vm.stopBroadcast();
        console2.log("LZ_SMOKE_SENT credit=%s destEid=%d to=%s", credit, destEid, owner);
        console2.log("LZ_SMOKE_SENT amount=%d nativeFee=%d", amount, fee.nativeFee);
        console2.log("LZ_SMOKE_SENT guid=%s", vm.toString(receipt.guid));
    }
}
