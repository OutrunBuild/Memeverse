// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

/// @notice LZ cross-chain delivery smoke (phase 13 component): sends the smallest shareable
///         credit unit (1 SD = 1e12 LD; OFT sharedDecimals=6, so 1 wei LD converts to 0 SD and
///         cannot be sent) from the local chain to the first peered remote chain, proving the
///         end-to-end path: peers -> source burn -> LZ packet -> destination lzReceive -> mint.
///         Delivery is asynchronous; the orchestrator polls for arrival (this script only sends
///         and logs destEid/fee). The asset is selected by `LZ_SMOKE_UASSET_KEY` (default `UUSD`).
///         Credit address selection prefers `LZ_SMOKE_CREDIT` (standalone airdrop deployments need
///         no POLend), falling back to `POLend.creditOf(uAsset)` via `POLEND`.
///         Tops up the broadcaster via faucet.claimHeld when short and the faucet is configured
///         for the token; a Mint-on-claim credit with no pre-funded balance fails closed with
///         `SMOKE_INSUFFICIENT_CREDIT_BALANCE` (hold a balance before sending). Run on any peered
///         chain with `bash script/deploy.sh <chain-alias> lzsmoke`.
///         NOTE: GenesisCredit uses the canonical OFT ABI (quoteSend/send), not the OutrunOFT
///         `quote` interface; options MUST be built via OptionsBuilder (0x0003 layout) — a
///         hand-rolled 0x0001 prefix is rejected by the executor.
///         Precondition: the bridge recipient is always the broadcasting account itself
///         (self-recipient sends only). A credit sink is not required for minting or inbound
///         bridging during the standalone airdrop period; a faucet top-up through claimHeld still
///         requires a sink on either the faucet or the broadcaster.
import {BaseScript} from "./BaseScript.s.sol";
import {console2} from "forge-std/console2.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT, SendParam, MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingFee} from "@layerzerolabs/oapp-evm/contracts/oapp/OAppSender.sol";

interface IERC20Lite {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IPOLendLite {
    function creditOf(address) external view returns (address);
}

interface IFaucetLite {
    function claimHeld(address) external;
    function heldTokenInfos(address) external view returns (uint256 dailyLimit);
}

interface IGenesisCreditLite {
    function isCreditSink(address) external view returns (bool);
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
        // deploy.sh broadcasts with `--private-key PRIVATE_KEY`, so `deployer` (resolved from
        // PRIVATE_KEY in BaseScript.setUp) is the account that signs and pays. OFT.send burns from
        // msg.sender and the credit token only allows self-recipient sends, so the broadcaster is
        // also the bridge recipient; balance checks, faucet top-up, and approval target it.
        address broadcaster = deployer;
        string memory uAssetKey = vm.envOr("LZ_SMOKE_UASSET_KEY", string("UUSD"));
        address credit = vm.envOr("LZ_SMOKE_CREDIT", address(0));
        if (credit == address(0)) {
            address polend = vm.envOr("POLEND", address(0));
            require(polend != address(0), "CREDIT_SOURCE_MISSING");
            credit = IPOLendLite(polend).creditOf(vm.envAddress(uAssetKey));
        }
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
        address faucet = address(0);
        // Preflight (staticcalls only, before broadcast): claimHeld transfers the faucet's held
        // balance, and the sink gate allows that move when either side is a registered sink —
        // the faucet itself or the broadcaster (the recipient). A Mint-on-claim credit generation
        // has no pre-funded faucet pot (heldTokenInfos.dailyLimit == 0) and only registers the
        // protocol sink, so a short broadcaster cannot be topped up here and must hold a balance
        // first. Fail closed with a specific error instead of reporting a sink configuration
        // problem. Destination sink state cannot be read from this chain (the peer credit lives
        // on the remote chain), so the header precondition applies there instead.
        if (needClaim) {
            faucet = vm.envOr("FAUCET", address(0));
            bool faucetCanDrip = faucet != address(0) && IFaucetLite(faucet).heldTokenInfos(credit) != 0
                && IERC20Lite(credit).balanceOf(faucet) >= amount
                && (IGenesisCreditLite(credit).isCreditSink(faucet)
                    || IGenesisCreditLite(credit).isCreditSink(broadcaster));
            require(faucetCanDrip, "SMOKE_INSUFFICIENT_CREDIT_BALANCE");
        }
        vm.startBroadcast(broadcaster);
        // claimHeld must run INSIDE the broadcast block: pre-broadcast calls in a forge script
        // are simulations only and never land.
        if (needClaim) {
            IFaucetLite(faucet).claimHeld(credit);
        }
        require(IERC20Lite(credit).balanceOf(broadcaster) >= amount, "SMOKE_INSUFFICIENT_CREDIT_BALANCE");
        IERC20Lite(credit).approve(credit, amount);
        SendParam memory sp = SendParam({
            dstEid: destEid,
            to: bytes32(uint256(uint160(broadcaster))),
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
        console2.log("LZ_SMOKE_SENT credit=%s destEid=%d to=%s", credit, destEid, broadcaster);
        console2.log("LZ_SMOKE_SENT amount=%d nativeFee=%d", amount, fee.nativeFee);
        console2.log("LZ_SMOKE_SENT guid=%s", vm.toString(receipt.guid));
    }
}
