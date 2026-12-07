// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

/// @notice LZ cross-chain delivery smoke (phase 13 component): sends the smallest shareable
///         credit unit (1 SD = 1e12 LD; OFT sharedDecimals=6, so 1 wei LD converts to 0 SD and
///         cannot be sent) from the credit home chain to the first peered remote chain, proving
///         the end-to-end path: peers -> source burn -> LZ packet -> destination lzReceive -> mint.
///         Delivery is asynchronous; the orchestrator polls for arrival (this script only sends
///         and logs destEid/fee). Tops up the broadcaster via faucet.claimHeld when short (the
///         credit home chain faucet holds the pot). Run on the credit home chain only:
///         `bash script/deploy.sh <home-alias> lzsmoke`.
///         NOTE: GenesisCredit uses the canonical OFT ABI (quoteSend/send), not the OutrunOFT
///         `quote` interface; options MUST be built via OptionsBuilder (0x0003 layout) — a
///         hand-rolled 0x0001 prefix is rejected by the executor.
import {Script} from "forge-std/Script.sol";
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

contract LzCreditSmoke is Script {
    using OptionsBuilder for bytes;

    /// Candidate testnet eids, same set as OutstakeScript._sharedOmnichainIds
    uint32[4] internal ALL_EIDS = [uint32(40102), uint32(40245), uint32(40231), uint32(40161)];

    function run() external {
        address owner = vm.envAddress("OWNER");
        address registry = vm.envAddress("CREDIT_FACTORY_PROXY");
        address ueth = vm.envAddress("UETH");
        address faucet = vm.envAddress("FAUCET");
        uint32 homeEid = uint32(vm.envUint("GENESIS_CREDIT_HOME_EID"));

        address credit = IRegistryLite(registry).creditOf(ueth);
        require(credit != address(0), "CREDIT_MISSING");
        uint32 localEid = ILzEndpointLite(IOAppCoreLite(credit).endpoint()).eid();
        require(localEid == homeEid, "MUST_RUN_ON_CREDIT_HOME");

        // Destination: LZ_SMOKE_DST_EID when set (orchestrator smokes every non-home chain),
        // otherwise the first non-home eid with a configured peer (same-address cross-chain,
        // so the peer is the credit's own address)
        uint32 destEid = uint32(vm.envOr("LZ_SMOKE_DST_EID", uint256(0)));
        if (destEid == 0) {
            for (uint256 i; i < 4; ++i) {
                if (ALL_EIDS[i] == homeEid) continue;
                if (IOAppCoreLite(credit).peers(ALL_EIDS[i]) != bytes32(0)) {
                    destEid = ALL_EIDS[i];
                    break;
                }
            }
        }
        require(destEid != 0 && IOAppCoreLite(credit).peers(destEid) != bytes32(0), "NO_PEER_CONFIGURED");

        uint256 amount = 1e12; // 1 SD: sharedDecimals=6 -> conversion rate 10^(18-6)=1e12;
        // 1e6 LD converts to 0 SD (proven by the first run's SlippageExceeded)
        bool needClaim = IERC20Lite(credit).balanceOf(owner) < amount;
        vm.startBroadcast();
        // claimHeld must run INSIDE the broadcast block: pre-broadcast calls in a forge script
        // are simulations only and never land (first-run lesson)
        if (needClaim) {
            IFaucetLite(faucet).claimHeld(credit);
        }
        require(IERC20Lite(credit).balanceOf(owner) >= amount, "INSUFFICIENT_CREDIT");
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
        // solhint-disable-next-line check-send-result
        (MessagingReceipt memory receipt,) = IOFT(credit).send{value: fee.nativeFee}(sp, fee, owner);
        vm.stopBroadcast();
        console2.log("LZ_SMOKE_SENT credit=%s destEid=%d to=%s", credit, destEid, owner);
        console2.log("LZ_SMOKE_SENT amount=%d nativeFee=%d", amount, fee.nativeFee);
        console2.log("LZ_SMOKE_SENT guid=%s", vm.toString(receipt.guid));
    }
}
