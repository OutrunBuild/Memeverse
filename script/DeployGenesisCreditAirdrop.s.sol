// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {BaseScript} from "./BaseScript.s.sol";
import {IOutrunDeployer} from "./deployment/interfaces/IOutrunDeployer.sol";
import {GenesisCredit} from "../src/credit/GenesisCredit.sol";
import {GenesisCreditDistributor} from "../src/credit/GenesisCreditDistributor.sol";
import {IGenesisCredit} from "../src/credit/interfaces/IGenesisCredit.sol";
import {IGenesisCreditDistributor} from "../src/credit/interfaces/IGenesisCreditDistributor.sol";
import {console} from "forge-std/console.sol";

/// @title GenesisCreditAirdropBase
/// @notice Shared, product-independent deployment logic for the Season 1 `crUUSD` airdrop.
/// @dev This base depends only on the CREATE3 deployer, the owner, the local LayerZero endpoint,
///      and the peer endpoint id. It never references or reads product contracts such as UUSD,
///      POLend, or a credit registry, so the credit token and distributor can launch before any
///      product contracts exist. Product wiring is a separate one-way step after launch.
abstract contract GenesisCreditAirdropBase is BaseScript {
    /// @notice CREATE3 salt name for the Season 1 `crUUSD` token (nonce appended).
    string internal constant SALT_AIRDROP_CREDIT_UUSD = "GenesisCredit:crUUSD";
    /// @notice CREATE3 salt name for the per-chain credit distributor (nonce appended).
    string internal constant SALT_GENESIS_CREDIT_DISTRIBUTOR = "GenesisCreditDistributor";
    /// @notice Ethereum Sepolia chain id.
    uint256 internal constant SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID = 11155111;
    /// @notice Base Sepolia chain id.
    uint256 internal constant SEASON1_BASE_SEPOLIA_CHAIN_ID = 84532;

    /// @dev CREATE3 deployer used by this airdrop deployment.
    function _airdropOutrunDeployer() internal view virtual returns (address);

    /// @dev Owner and LayerZero delegate for the deployed credit token and distributor.
    function _airdropOwner() internal view virtual returns (address);

    /// @dev Local LayerZero endpoint for the current chain.
    function _airdropLocalEndpoint() internal view virtual returns (address);

    /// @dev Configured LayerZero endpoint id for `chainId`.
    function _airdropEndpointId(uint256 chainId) internal view virtual returns (uint32);

    /// @dev Season 1 Merkle root, shared across both enabled chains.
    function _season1MerkleRoot() internal view virtual returns (bytes32) {
        return vm.envBytes32("SEASON1_MERKLE_ROOT");
    }

    /// @dev EIP-712 signer for Channel A Merkle claims.
    function _season1EvmSigner() internal view virtual returns (address) {
        return vm.envAddress("SEASON1_EVM_SIGNER");
    }

    /// @dev EIP-712 signer for Channel B voucher claims (Ethereum Sepolia only).
    function _season1VoucherSigner() internal view virtual returns (address) {
        return vm.envAddress("SEASON1_VOUCHER_SIGNER");
    }

    /// @dev Campaign/pool start timestamp; zero leaves the window unbounded.
    function _season1StartTime() internal view virtual returns (uint64) {
        return uint64(vm.envOr("SEASON1_START_TIME", uint256(0)));
    }

    /// @dev Campaign/pool end timestamp; zero leaves the window unbounded.
    function _season1EndTime() internal view virtual returns (uint64) {
        return uint64(vm.envOr("SEASON1_END_TIME", uint256(0)));
    }

    /// @dev Mint-on-claim cap for the current enabled chain.
    function _season1MintCap() internal view virtual returns (uint256) {
        if (block.chainid == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            return vm.envOr("SEASON1_ETHEREUM_MINT_CAP", uint256(185 ether));
        }
        return vm.envOr("SEASON1_BASE_MINT_CAP", uint256(160 ether));
    }

    /// @dev Optional explicit remote peer credit address; zero defaults to the local CREATE3 credit address.
    function _season1PeerCredit() internal view virtual returns (address) {
        return vm.envOr("SEASON1_PEER_CREDIT", address(0));
    }

    /// @dev ERC20 token name for the Season 1 `crUUSD` deployment; empty falls back to the default.
    function _season1CreditName() internal view virtual returns (string memory) {
        string memory configured = vm.envOr("SEASON1_CREDIT_NAME", string(""));
        return bytes(configured).length == 0 ? "Outrun Credit UUSD" : configured;
    }

    /// @dev Each enabled chain's Merkle cap covers the full EVM allocation (worst-case all choose it).
    function _season1CampaignCap() internal view virtual returns (uint256) {
        if (block.chainid == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            return vm.envOr("SEASON1_ETHEREUM_CAMPAIGN_CAP", uint256(160 ether));
        }
        return vm.envOr("SEASON1_BASE_CAMPAIGN_CAP", uint256(160 ether));
    }

    /// @dev Ethereum Sepolia-only voucher pool cap.
    function _season1PoolCap() internal view virtual returns (uint256) {
        return vm.envOr("SEASON1_VOUCHER_POOL_CAP", uint256(25 ether));
    }

    /// @dev Ethereum Sepolia-only per-voucher claim ceiling.
    function _season1MaxClaim() internal view virtual returns (uint256) {
        return vm.envOr("SEASON1_VOUCHER_MAX_CLAIM", uint256(300 ether));
    }

    /// @dev Explicit positive deployment generation for the airdrop; never defaults.
    function _requirePositiveDeploymentNonce() internal view returns (uint256 nonce) {
        require(vm.envExists("DEPLOYMENT_NONCE"), "CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        string memory raw = vm.envString("DEPLOYMENT_NONCE");
        require(bytes(raw).length > 0, "CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        nonce = vm.parseUint(raw);
        require(nonce > 0, "CLAIM_DEPLOYMENT_NONCE_REQUIRED");
    }

    /// @dev CREATE3 deploy caller namespace: broadcaster in production, this contract in tests.
    function _airdropDeployCaller() internal view returns (address) {
        return deployer != address(0) ? deployer : address(this);
    }

    /// @dev Idempotent CREATE3 deploy keyed by the airdrop salt name and nonce.
    function _airdropDeployOnce(bytes32 salt, bytes memory creationCode) internal returns (address deployed) {
        address outrunDeployer = _airdropOutrunDeployer();
        address deployCaller = _airdropDeployCaller();
        address expected = IOutrunDeployer(outrunDeployer).getDeployed(deployCaller, salt);
        if (expected != address(0) && expected.code.length != 0) return expected;
        return IOutrunDeployer(outrunDeployer).deploy(salt, creationCode);
    }

    /// @dev Staticcall read of a zero-argument address getter.
    function _airdropReadAddress(address target, string memory signature) internal view returns (address value) {
        (bool success, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature));
        require(success && data.length >= 32, "STATICCALL_ADDRESS_FAILED");
        value = abi.decode(data, (address));
    }

    /// @dev Staticcall read of a one-address-argument address getter (LayerZero `delegates`).
    function _airdropReadAddressWithArg(address target, string memory signature, address arg)
        internal
        view
        returns (address value)
    {
        (bool success, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature, arg));
        require(success && data.length >= 32, "STATICCALL_ADDRESS_FAILED");
        value = abi.decode(data, (address));
    }

    /// @notice Deploys and configures the standalone Season 1 `crUUSD` airdrop on the current chain.
    /// @dev Enabled chains only: Ethereum Sepolia (11155111) and Base Sepolia (84532). Every
    ///      required input is validated before any CREATE3 deployment, and the owner must be the
    ///      deploy caller. The script is idempotent per nonce: re-runs verify immutable
    ///      configuration without overwriting campaign roots, signer rotations, caps, or pause
    ///      state, and never registers any product sink. A live deployment (campaign exists or the
    ///      distributor has minted) fails closed on any mintCap/peer drift, including a zeroed
    ///      value, rather than restoring it.
    /// @param nonce Explicit positive deployment generation mixed into both CREATE3 salts.
    function _deployStandaloneSeason1Airdrop(uint256 nonce) internal {
        uint256 chainId = block.chainid;
        require(
            chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID || chainId == SEASON1_BASE_SEPOLIA_CHAIN_ID,
            "SEASON1_UNSUPPORTED_CHAIN"
        );
        address outrunDeployer = _airdropOutrunDeployer();
        address owner_ = _airdropOwner();
        address localEndpoint = _airdropLocalEndpoint();
        require(outrunDeployer != address(0), "ZERO_OUTRUN_DEPLOYER");
        require(owner_ != address(0), "ZERO_OWNER");
        require(owner_ == _airdropDeployCaller(), "CLAIM_OWNER_NOT_SIGNER");
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");

        uint32 peerChainId = chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID
            ? uint32(SEASON1_BASE_SEPOLIA_CHAIN_ID)
            : uint32(SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID);
        uint32 peerEid = _airdropEndpointId(peerChainId);
        require(peerEid != 0, "CLAIM_PEER_EID_MISSING");

        bytes32 merkleRoot = _season1MerkleRoot();
        require(merkleRoot != bytes32(0), "CLAIM_ZERO_MERKLE_ROOT");
        address evmSigner = _season1EvmSigner();
        require(evmSigner != address(0), "ZERO_EVM_SIGNER");
        address voucherSigner = address(0);
        if (chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            voucherSigner = _season1VoucherSigner();
            require(voucherSigner != address(0), "ZERO_VOUCHER_SIGNER");
            require(voucherSigner != evmSigner, "CLAIM_SIGNERS_MUST_DIFFER");
        }
        uint64 startTime = _season1StartTime();
        uint64 endTime = _season1EndTime();
        uint256 campaignCap = _season1CampaignCap();
        uint256 poolCap = chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID ? _season1PoolCap() : 0;
        uint256 maxClaimAmount = chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID ? _season1MaxClaim() : 0;
        uint256 mintCap = _season1MintCap();
        require(mintCap >= campaignCap + poolCap, "CLAIM_MINT_CAP_TOO_LOW");

        string memory creditName = _season1CreditName();
        address credit = _airdropDeployOnce(
            keccak256(abi.encodePacked(SALT_AIRDROP_CREDIT_UUSD, nonce)),
            abi.encodePacked(type(GenesisCredit).creationCode, abi.encode(creditName, "crUUSD", localEndpoint, owner_))
        );
        require(credit != address(0), "CLAIM_CREDIT_MISSING");
        address distributor = _airdropDeployOnce(
            keccak256(abi.encodePacked(SALT_GENESIS_CREDIT_DISTRIBUTOR, nonce)),
            abi.encodePacked(type(GenesisCreditDistributor).creationCode, abi.encode(owner_))
        );
        require(distributor != address(0), "CLAIM_DISTRIBUTOR_MISSING");

        require(
            keccak256(bytes(IERC20Metadata(credit).name())) == keccak256(bytes(creditName)),
            "CLAIM_CREDIT_NAME_MISMATCH"
        );
        require(
            keccak256(bytes(IERC20Metadata(credit).symbol())) == keccak256(bytes("crUUSD")),
            "CLAIM_CREDIT_SYMBOL_MISMATCH"
        );
        uint8 creditDecimals = IERC20Metadata(credit).decimals();
        require(creditDecimals == 18, "CLAIM_CREDIT_DECIMALS_MISMATCH");
        address creditOwner = _airdropReadAddress(credit, "owner()");
        require(creditOwner == owner_, "CLAIM_CREDIT_OWNER_MISMATCH");
        address lzDelegate = _airdropReadAddressWithArg(localEndpoint, "delegates(address)", credit);
        require(lzDelegate == owner_, "CLAIM_LZ_DELEGATE_MISMATCH");
        address distributorOwner = _airdropReadAddress(distributor, "owner()");
        require(distributorOwner == owner_, "CREDIT_DISTRIBUTOR_OWNER_MISMATCH");

        // Read live markers before any mintCap/peer write: once the campaign exists or the
        // distributor has minted, a zeroed or drifted cap/peer must fail closed rather than be
        // silently restored or overwritten.
        GenesisCreditDistributor distributorContract = GenesisCreditDistributor(distributor);
        IGenesisCreditDistributor.MerkleCampaign memory existingCampaign = distributorContract.getMerkleCampaign(1);
        bool campaignExisted = existingCampaign.credit != address(0);
        bool alreadyLive = campaignExisted || IGenesisCredit(credit).minted(distributor) != 0;

        uint256 currentMintCap = IGenesisCredit(credit).mintCap(distributor);
        if (!alreadyLive && currentMintCap == 0) {
            IGenesisCredit(credit).setMintCap(distributor, mintCap);
        } else {
            require(currentMintCap == mintCap, "CLAIM_MINT_CAP_MISMATCH");
        }
        require(IGenesisCredit(credit).mintCap(distributor) == mintCap, "CLAIM_MINT_CAP_MISMATCH");

        address peerCreditOverride = _season1PeerCredit();
        address peerCredit = peerCreditOverride != address(0) ? peerCreditOverride : credit;
        bytes32 peerBytes32 = bytes32(abi.encode(peerCredit));
        bytes32 currentPeer = IOAppCore(credit).peers(peerEid);
        if (!alreadyLive && currentPeer == bytes32(0)) {
            IOAppCore(credit).setPeer(peerEid, peerBytes32);
        } else {
            require(currentPeer == peerBytes32, "CLAIM_PEER_MISMATCH");
        }
        require(IOAppCore(credit).peers(peerEid) == peerBytes32, "CLAIM_PEER_NOT_SET");

        bool campaignWasPaused = existingCampaign.paused;
        if (!campaignExisted) {
            distributorContract.createMerkleCampaign(
                1, credit, merkleRoot, true, evmSigner, startTime, endTime, campaignCap
            );
        } else {
            require(existingCampaign.credit == credit, "CLAIM_CAMPAIGN_CREDIT_MISMATCH");
            require(existingCampaign.requireSigner, "CLAIM_CAMPAIGN_SIGNER_REQUIRED");
            require(existingCampaign.merkleRoot == merkleRoot, "CLAIM_CAMPAIGN_ROOT_IMMUTABLE");
            require(existingCampaign.signer == evmSigner, "CLAIM_CAMPAIGN_SIGNER_MISMATCH");
            require(
                existingCampaign.startTime == startTime && existingCampaign.endTime == endTime,
                "CLAIM_CAMPAIGN_WINDOW_MISMATCH"
            );
            require(existingCampaign.cap == campaignCap, "CLAIM_CAMPAIGN_CAP_MISMATCH");
        }
        IGenesisCreditDistributor.MerkleCampaign memory campaign = distributorContract.getMerkleCampaign(1);
        require(campaign.credit == credit, "CLAIM_CAMPAIGN_READBACK_CREDIT");
        require(campaign.requireSigner, "CLAIM_CAMPAIGN_READBACK_REQUIRE_SIGNER");
        require(campaign.signer == evmSigner, "CLAIM_CAMPAIGN_READBACK_SIGNER");
        require(campaign.merkleRoot == merkleRoot, "CLAIM_CAMPAIGN_READBACK_ROOT");
        require(campaign.startTime == startTime && campaign.endTime == endTime, "CLAIM_CAMPAIGN_READBACK_WINDOW");
        require(campaign.cap == campaignCap, "CLAIM_CAMPAIGN_READBACK_CAP");
        if (campaignExisted) {
            require(campaign.paused == campaignWasPaused, "CLAIM_CAMPAIGN_PAUSE_MUTATED");
        } else {
            require(campaign.paused == false, "CLAIM_CAMPAIGN_PAUSED");
        }

        bool poolPaused = false;
        if (chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            IGenesisCreditDistributor.VoucherPool memory existingPool = distributorContract.getVoucherPool(1);
            bool poolExisted = existingPool.credit != address(0);
            bool poolWasPaused = existingPool.paused;
            if (!poolExisted) {
                distributorContract.createVoucherPool(
                    1, credit, voucherSigner, startTime, endTime, poolCap, maxClaimAmount
                );
            } else {
                require(existingPool.credit == credit, "CLAIM_POOL_CREDIT_MISMATCH");
                require(existingPool.signer == voucherSigner, "CLAIM_POOL_SIGNER_MISMATCH");
                require(
                    existingPool.startTime == startTime && existingPool.endTime == endTime, "CLAIM_POOL_WINDOW_MISMATCH"
                );
                require(existingPool.cap == poolCap, "CLAIM_POOL_CAP_MISMATCH");
                require(existingPool.maxClaimAmount == maxClaimAmount, "CLAIM_POOL_MAX_CLAIM_MISMATCH");
            }
            IGenesisCreditDistributor.VoucherPool memory pool = distributorContract.getVoucherPool(1);
            require(pool.credit == credit, "CLAIM_POOL_READBACK_CREDIT");
            require(pool.signer == voucherSigner, "CLAIM_POOL_READBACK_SIGNER");
            require(pool.startTime == startTime && pool.endTime == endTime, "CLAIM_POOL_READBACK_WINDOW");
            require(pool.cap == poolCap, "CLAIM_POOL_READBACK_CAP");
            require(pool.maxClaimAmount == maxClaimAmount, "CLAIM_POOL_READBACK_MAX_CLAIM");
            if (poolExisted) {
                require(pool.paused == poolWasPaused, "CLAIM_POOL_PAUSE_MUTATED");
            } else {
                require(pool.paused == false, "CLAIM_POOL_PAUSED");
            }
            require(pool.signer != campaign.signer, "CLAIM_POOL_SIGNER_EQUALS_CAMPAIGN");
            poolPaused = pool.paused;
        } else {
            require(distributorContract.getVoucherPool(1).credit == address(0), "CLAIM_POOL_FORBIDDEN_ON_CHAIN");
        }

        console.log("SEASON1_CHAIN_ID=%s", chainId);
        console.log("SEASON1_CREDIT=%s", credit);
        console.log("SEASON1_GENESIS_CREDIT_DISTRIBUTOR=%s", distributor);
        console.log("SEASON1_MERKLE_ROOT=%s", vm.toString(merkleRoot));
        console.log("SEASON1_EVM_SIGNER=%s", evmSigner);
        console.log("SEASON1_CAMPAIGN_CAP=%s", campaignCap);
        console.log("SEASON1_MINT_CAP=%s", mintCap);
        console.log("SEASON1_VOUCHER_POOL_CAP=%s", poolCap);
        console.log("SEASON1_DECIMALS=%s", vm.toString(uint256(creditDecimals)));
        console.log("SEASON1_CREDIT_OWNER=%s", creditOwner);
        console.log("SEASON1_LZ_DELEGATE=%s", lzDelegate);
        console.log("SEASON1_PEER_EID=%s", vm.toString(uint256(peerEid)));
        console.log("SEASON1_PEER_BYTES32=%s", vm.toString(peerBytes32));
        console.log("SEASON1_START_TIME=%s", vm.toString(uint256(startTime)));
        console.log("SEASON1_END_TIME=%s", vm.toString(uint256(endTime)));
        console.log("SEASON1_CAMPAIGN_PAUSED=%s", vm.toString(campaign.paused));
        if (chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            console.log("SEASON1_VOUCHER_SIGNER=%s", voucherSigner);
            console.log("SEASON1_VOUCHER_MAX_CLAIM=%s", maxClaimAmount);
            console.log("SEASON1_POOL_PAUSED=%s", vm.toString(poolPaused));
        }
    }
}

/// @title DeployGenesisCreditAirdrop
/// @notice Standalone Season 1 `crUUSD` airdrop deployment script.
/// @dev Requires only `DEPLOYMENT_NONCE`, `OUTRUN_DEPLOYER`, `OWNER`, the two enabled chains'
///      LayerZero endpoint addresses/eids, and the Season 1 campaign/pool configuration. `OWNER`
///      must equal the broadcaster address; ownership and the LayerZero delegate can be handed to
///      a multisig after deployment. No product contract (UUSD, POLend, registry) is read or
///      required; product integration is a separate one-way wiring after the airdrop is live.
contract DeployGenesisCreditAirdrop is GenesisCreditAirdropBase {
    /// @notice Runs the standalone airdrop deployment for the explicitly configured nonce.
    function run() public broadcaster {
        uint256 nonce = _requirePositiveDeploymentNonce();
        _deployStandaloneSeason1Airdrop(nonce);
    }

    function _airdropOutrunDeployer() internal view virtual override returns (address) {
        return vm.envAddress("OUTRUN_DEPLOYER");
    }

    function _airdropOwner() internal view virtual override returns (address) {
        return vm.envAddress("OWNER");
    }

    function _airdropLocalEndpoint() internal view virtual override returns (address) {
        if (block.chainid == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            return vm.envAddress("ETHEREUM_SEPOLIA_ENDPOINT");
        }
        if (block.chainid == SEASON1_BASE_SEPOLIA_CHAIN_ID) {
            return vm.envAddress("BASE_SEPOLIA_ENDPOINT");
        }
        return address(0);
    }

    function _airdropEndpointId(uint256 chainId) internal view virtual override returns (uint32) {
        if (chainId == SEASON1_ETHEREUM_SEPOLIA_CHAIN_ID) {
            return uint32(vm.envUint("ETHEREUM_SEPOLIA_EID"));
        }
        if (chainId == SEASON1_BASE_SEPOLIA_CHAIN_ID) {
            return uint32(vm.envUint("BASE_SEPOLIA_EID"));
        }
        return 0;
    }
}
