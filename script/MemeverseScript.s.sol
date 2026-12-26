// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {BaseScript} from "./BaseScript.s.sol";
import {console} from "forge-std/console.sol";
import {Memecoin} from "../src/token/Memecoin.sol";
import {IOutrunDeployer} from "./deployment/interfaces/IOutrunDeployer.sol";
import {MemePol} from "../src/token/MemePol.sol";
import {MemecoinYieldVault} from "../src/yield/MemecoinYieldVault.sol";
import {MemeverseProxyDeployer} from "../src/verse/deployment/MemeverseProxyDeployer.sol";
import {YieldDispatcherUpgradeable} from "../src/verse/YieldDispatcherUpgradeable.sol";
import {MemeverseRegistrarAtLocal} from "../src/verse/registration/MemeverseRegistrarAtLocal.sol";
import {
    MemeverseRegistrationCenterUpgradeable
} from "../src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol";
import {
    MemeverseRegistrarOmnichainUpgradeable
} from "../src/verse/registration/MemeverseRegistrarOmnichainUpgradeable.sol";
import {MemeverseLauncherUpgradeable, IMemeverseLauncher} from "../src/verse/MemeverseLauncherUpgradeable.sol";
import {MemeverseLaunchImpl} from "../src/verse/MemeverseLaunchImpl.sol";
import {MemeverseSettlementImpl} from "../src/verse/MemeverseSettlementImpl.sol";
import {MemeverseFeePreviewReader} from "../src/verse/MemeverseFeePreviewReader.sol";
import {MemeverseLiquidityImpl} from "../src/verse/MemeverseLiquidityImpl.sol";
import {POLendUpgradeable} from "../src/polend/POLendUpgradeable.sol";
import {POLSplitterUpgradeable} from "../src/polend/POLSplitterUpgradeable.sol";
import {GenesisCreditRegistry} from "../src/credit/GenesisCreditRegistry.sol";
import {GenesisCreditDistributor} from "../src/credit/GenesisCreditDistributor.sol";
import {IGenesisCredit} from "../src/credit/interfaces/IGenesisCredit.sol";
import {OmnichainMemecoinStakerUpgradeable} from "../src/interoperation/OmnichainMemecoinStakerUpgradeable.sol";
import {LzEndpointRegistry} from "../src/common/omnichain/LzEndpointRegistry.sol";
import {ILzEndpointRegistry} from "../src/common/omnichain/interfaces/ILzEndpointRegistry.sol";
import {MemecoinDaoGovernorUpgradeable} from "../src/governance/MemecoinDaoGovernorUpgradeable.sol";
import {IMemeverseRegistrationCenter} from "../src/verse/interfaces/IMemeverseRegistrationCenter.sol";
import {IMemeverseRegistrarOmnichain} from "../src/verse/interfaces/IMemeverseRegistrarOmnichain.sol";
import {MemeverseOmnichainInteroperation} from "../src/interoperation/MemeverseOmnichainInteroperation.sol";
import {GovernanceCycleIncentivizerUpgradeable} from "../src/governance/GovernanceCycleIncentivizerUpgradeable.sol";
import {MemeverseSwapRouter} from "../src/swap/MemeverseSwapRouter.sol";
import {MemeverseYTFlashSwapRouter} from "../src/swap/MemeverseYTFlashSwapRouter.sol";
import {MemeverseUniswapHookLens} from "../src/swap/MemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHookLens} from "../src/swap/interfaces/IMemeverseUniswapHookLens.sol";
import {IMemeverseUniswapHook} from "../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {RealV4PoolManagerBytecode} from "./RealV4PoolManagerBytecode.sol";

contract MemeverseScript is BaseScript {
    using OptionsBuilder for bytes;

    uint256 public constant DAY = 24 * 3600;
    uint160 internal constant MEMEVERSE_HOOK_FLAGS = 0x28cc;
    uint160 internal constant UNISWAP_V4_HOOK_FLAG_MASK = 0x3fff;

    // CREATE3 artifact salt names — single source of truth shared by _getDeployed* and _deploy*.
    // Each artifact address is keccak256(abi.encodePacked(SALT_NAME, nonce)); renaming a constant
    // updates every get/deploy site atomically so the two sides cannot drift apart silently.
    string internal constant SALT_MEMECOIN_IMPLEMENTATION = "MemecoinImplementation";
    string internal constant SALT_MEMECOIN_POL_IMPLEMENTATION = "MemecoinPOLImplementation";
    string internal constant SALT_MEMECOIN_YIELD_VAULT_IMPLEMENTATION = "MemecoinYieldVaultImplementation";
    string internal constant SALT_MEMECOIN_GOVERNOR_IMPLEMENTATION = "MemecoinDaoGovernorImplementation";
    string internal constant SALT_CYCLE_INCENTIVIZER_IMPLEMENTATION = "GovernanceCycleIncentivizerImplementation";
    string internal constant SALT_MEMEVERSE_REGISTRATION_CENTER = "MemeverseRegistrationCenter";
    string internal constant SALT_MEMEVERSE_REGISTRATION_CENTER_IMPLEMENTATION =
        "MemeverseRegistrationCenterImplementation";
    string internal constant SALT_LZ_ENDPOINT_REGISTRY = "LzEndpointRegistry";
    string internal constant SALT_MEMEVERSE_REGISTRAR = "MemeverseRegistrar";
    string internal constant SALT_MEMEVERSE_REGISTRAR_IMPLEMENTATION = "MemeverseRegistrarImplementation";
    string internal constant SALT_MEMEVERSE_PROXY_DEPLOYER = "MemeverseProxyDeployer";
    string internal constant SALT_MEMEVERSE_LAUNCHER = "MemeverseLauncher";
    string internal constant SALT_MEMEVERSE_LAUNCHER_IMPLEMENTATION = "MemeverseLauncherImplementation";
    string internal constant SALT_YIELD_DISPATCHER = "YieldDispatcher";
    string internal constant SALT_YIELD_DISPATCHER_IMPLEMENTATION = "YieldDispatcherImplementation";
    string internal constant SALT_MEMEVERSE_OMNICHAIN_INTEROPERATION = "MemeverseOmnichainInteroperation";
    string internal constant SALT_OMNICHAIN_MEMECOIN_STAKER = "OmnichainMemecoinStaker";
    string internal constant SALT_OMNICHAIN_MEMECOIN_STAKER_IMPLEMENTATION = "OmnichainMemecoinStakerImplementation";
    string internal constant SALT_POLEND = "POLend";
    string internal constant SALT_POLEND_IMPLEMENTATION = "POLendImplementation";
    string internal constant SALT_POLSPLITTER = "POLSplitter";
    string internal constant SALT_POLSPLITTER_IMPLEMENTATION = "POLSplitterImplementation";
    // Salt value frozen pre-rename ("GenesisCreditFactory") so the CREATE3 registry address stays at 0x32b847cBB95aB9337aF0a99290f04f7ffc3d2005.
    string internal constant SALT_GENESIS_CREDIT_REGISTRY = "GenesisCreditFactory";
    string internal constant SALT_GENESIS_CREDIT_DISTRIBUTOR = "GenesisCreditDistributor";
    string internal constant SALT_MEMEVERSE_UNISWAP_HOOK_LENS = "MemeverseUniswapHookLens";
    string internal constant SALT_MEMEVERSE_SWAP_ROUTER = "MemeverseSwapRouter";
    string internal constant SALT_MEMEVERSE_YT_FLASH_SWAP_ROUTER = "MemeverseYTFlashSwapRouter";
    string internal constant SALT_UNISWAP_V4_POOL_MANAGER = "UniswapV4PoolManager";

    // LayerZero executor gas budgets for the two cross-chain compose routes (independent holders —
    // adjust each pair together, never share one constant across routes). Staking route: interop
    // writes receive+compose options targeting OmnichainMemecoinStaker — receive side (memecoin mint
    // + sendCompose) benchmarks at ~410k on the upgraded testnets (pre-upgrade 115k OOG'd the
    // executor), compose side (vault first deposit) benchmarks at ~1.25M (pre-upgrade 135k, 500k
    // still insufficient). Fee sweep route: launcher settlement targets YieldDispatcher, same failure
    // mode; values kept generous pending a real redeem-flow benchmark.
    uint128 internal constant STAKING_LZ_RECEIVE_GAS_LIMIT = 450000;
    uint128 internal constant STAKING_LZ_COMPOSE_GAS_LIMIT = 1250000;
    uint128 internal constant DISPATCH_LZ_RECEIVE_GAS_LIMIT = 500000;
    uint128 internal constant DISPATCH_LZ_COMPOSE_GAS_LIMIT = 500000;

    // Delegation staking route: a third independent holder for `memecoinStakingWithDelegation` sends —
    // same receive side as the legacy staking route above (shared `STAKING_LZ_RECEIVE_GAS_LIMIT`),
    // but its own compose budget because the compose body adds the delegation segment (self EIP-712
    // verification + bounded `delegateBySig`). Cold-state benchmark (fresh vault clone, first deposit,
    // first nonce/checkpoint writes): the deposit+delegation `lzCompose` body measured
    // 371,197 gas (Ethereum Sepolia fork); 1500000 = that footprint headroom + executor prologue + the
    // EIP-150 63/64 forwarding loss on the capped `delegateBySig` call (staker-side cap 200000).
    uint128 internal constant STAKING_DELEGATION_COMPOSE_GAS_LIMIT = 1500000;

    // Mirrored deploy salt seeds of DeployMemeverseHookProxy.s.sol (hook stack artifacts). Kept in
    // byte-exact sync so the predict batch can compute the hook-stack addresses up front; the hook
    // PROXY itself is intentionally absent — its address encodes Uniswap v4 hook permission bits,
    // so it is chosen by an on-chain-validity salt search at deploy time, not by a fixed salt.
    bytes internal constant HOOK_IMPL_SALT_SEED_MIRROR =
        hex"4d656d657665727365556e6973776170486f6f6b496d706c656d656e746174696f6e";
    bytes internal constant LP_TOKEN_IMPL_SALT_SEED_MIRROR =
        hex"4d656d657665727365556e69737761704c50546f6b656e496d706c656d656e746174696f6e";
    bytes internal constant SWAP_FACET_SALT_SEED_MIRROR = hex"4d656d657665727365537761704661636574";
    bytes internal constant DYNAMIC_FEE_FACET_SALT_SEED_MIRROR = hex"4d656d65766572736544796e616d69634665654661636574";
    bytes internal constant SETTLEMENT_FACET_SALT_SEED_MIRROR = hex"4d656d657665727365536574746c656d656e744661636574";

    // Canonical Uniswap Permit2 deployment (same address on every chain); overridable via env PERMIT2.
    address internal constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    address internal owner;

    address internal UUSD;
    address internal UETH;
    address internal OUTRUN_DEPLOYER;

    address internal MEMECOIN_IMPLEMENTATION;
    address internal POL_IMPLEMENTATION;
    address internal MEMECOIN_VAULT_IMPLEMENTATION;
    address internal MEMECOIN_GOVERNOR_IMPLEMENTATION;
    address internal CYCLE_INCENTIVIZER_IMPLEMENTATION;

    address internal MEMEVERSE_REGISTRATION_CENTER;
    address internal LZ_ENDPOINT_REGISTRY;
    address internal MEMEVERSE_REGISTRAR;
    address internal MEMEVERSE_PROXY_DEPLOYER;
    address internal MEMEVERSE_LAUNCHER;
    address internal MEMEVERSE_YIELD_DISPATCHER;
    address internal OMNICHAIN_MEMECOIN_STAKER;
    address internal MEMEVERSE_OMNICHAIN_INTEROPERATION;
    address internal POLEND;
    address internal POLSPLITTER;
    address internal CREDIT_FACTORY;
    address internal MEMEVERSE_SWAP_ROUTER;

    // Expected registration DAY for the target network; set from the EXPECTED_DAY env var in
    // _loadReadinessEnv (defaults to the production DAY). Testnet deployments set EXPECTED_DAY=180
    // for the fast-window; mainnet leaves it unset, so a mainnet deploy that forgot to flip the
    // center's DAY constant is blocked (fail-closed toward production).
    uint256 internal expectedRegistrationDay = DAY;

    uint256 internal POLEND_INTEREST_RATE;
    uint256 internal POLEND_LEVERAGED_DEBT_FACTOR;
    uint256 internal POLEND_CREDIT_DEBT_CAP_RATIO;
    address internal POLEND_TREASURY;
    address internal PROTOCOL_TREASURY;
    address internal MEMEVERSE_UNISWAP_HOOK;

    uint32[] public omnichainIds;
    mapping(uint32 chainId => address) public endpoints;
    mapping(uint32 chainId => uint32) public endpointIds;

    /// @notice Executes run.
    /// @dev See the implementation for behavior details.
    function run() public broadcaster {
        // Batch dispatch, no comment toggling: BATCH=<name> selects the call sites, DEPLOYMENT_NONCE
        // (default 1) is the deployment generation — bump it to redeploy every CREATE3 artifact at
        // fresh addresses (then rerun the "predict" batch and refresh the .env pins).
        //
        // Batches in dependency order (optimizer tier per forge invocation, see script/deploy.sh):
        //   predict   — log every CREATE3 predicted address (run once per generation, any tier,
        //               no broadcast needed); operator or deploy-all.sh writes them into .env
        //   core      — tier 100000: GenesisCreditRegistry + GenesisCreditDistributor (every chain —
        //               the per-chain credit path reads creditOf from the local registry and mints
        //               on demand via the local distributor) + POLend (impl+proxy)
        //   launcher  — tier 25000: Launcher impl+proxy + 4 siblings + fundMetaData(UETH/UUSD)
        //   splitter  — tier 15000: POLSplitter impl+proxy
        //   governor  — tier 500: Governor implementation template (exceeds EIP-170 at 5000+)
        //   impls     — tier 100000: MemePol + Memecoin/YieldVault/Incentivizer implementation
        //               templates (must precede "infra": ProxyDeployer burns these pointers)
        //   infra     — tier 100000: LzEndpointRegistry → Registrar (variant auto-selected per
        //               chain, remote chains setPeer back to the center pin) → ProxyDeployer →
        //               YieldDispatcher → OmnichainInteroperation → OmnichainMemecoinStaker
        //   center    — tier 100000: RegistrationCenter (registration-center chain only) +
        //               peer/gas/duration wiring
        //   poolmanager — one-time v4 PoolManager self-deploy (instance nonce 1, idempotent skip;
        //               unaffected by DEPLOYMENT_NONCE generations)
        //   open      — readiness-gated setSupportedUAsset(UETH/UUSD, true) as the final step;
        //               requires MEMEVERSE_SWAP_ROUTER + MEMEVERSE_UNISWAP_HOOK wired on Launcher
        _loadScriptEnv();

        _chainsInit();

        uint256 nonce = vm.envOr("DEPLOYMENT_NONCE", uint256(1));
        bytes32 batch = keccak256(bytes(vm.envOr("BATCH", string(""))));
        // "Center chain" = the chain hosting MemeverseRegistrationCenter (+ AtLocal Registrar).
        // Fixed deployment infrastructure, not the per-registration
        // omnichainIds the registrant chooses. Configurable via CENTER_CHAIN_ID (chainid, not
        // eid); unset/0 falls back to BSC Testnet — the historical center — so manual
        // single-chain runs without the key keep the previous behavior.
        bool centerChain = block.chainid == _centerChainId();

        if (batch == keccak256(bytes("predict"))) {
            _getDeployedImplementation(nonce);
            _getDeployedRegistrationCenter(nonce);
            _getDeployedLzEndpointRegistry(nonce);
            _getDeployedMemeverseRegistrar(nonce);
            _getDeployedMemeverseProxyDeployer(nonce);
            _getDeployedYieldDispatcher(nonce);
            _getDeployedMemeverseOmnichainInteroperation(nonce);
            _getDeployedOmnichainMemecoinStaker(nonce);
            _getDeployedMemeverseLauncher(nonce);
            _getDeployedGenesisCreditRegistry(nonce);
            _getDeployedGenesisCreditDistributor(nonce);
            _getDeployedPOLend(nonce);
            _getDeployedPOLSplitter(nonce);
            _getDeployedSwapStack(nonce);
        } else if (batch == keccak256(bytes("core"))) {
            // Every chain, not center-only: each chain hosts its own credit registry and
            // multi-credit distributor before POLend binds the registry pointer.
            _deployGenesisCreditRegistry(nonce);
            _deployGenesisCreditDistributor(nonce);
            _deployPOLend(nonce);
        } else if (batch == keccak256(bytes("launcher"))) {
            _deployMemeverseLauncher(nonce);
        } else if (batch == keccak256(bytes("splitter"))) {
            _deployPOLSplitter(nonce);
        } else if (batch == keccak256(bytes("governor"))) {
            _deployMemecoinGovernorImplementation(nonce);
        } else if (batch == keccak256(bytes("impls"))) {
            _deployMemecoinPOLImplementation(nonce);
            _deployImplementation(nonce);
        } else if (batch == keccak256(bytes("infra"))) {
            _deployLzEndpointRegistry(nonce);
            _deployMemeverseRegistrar(nonce);
            _deployMemeverseProxyDeployer(nonce);
            _deployYieldDispatcher(nonce);
            _deployMemeverseOmnichainInteroperation(nonce);
            _deployOmnichainMemecoinStaker(nonce);
        } else if (batch == keccak256(bytes("center"))) {
            if (!centerChain) {
                console.log("RegistrationCenter skipped on non-center chain %s", block.chainid);
            } else {
                _deployRegistrationCenter(nonce);
            }
        } else if (batch == keccak256(bytes("poolmanager"))) {
            // One-time infrastructure bootstrap: Uniswap v4 PoolManager via CREATE3, instance
            // nonce pinned at 1 (never rotates with DEPLOYMENT_NONCE generations — bumping the
            // generation redeploys Outrun contracts but never the PoolManager). Idempotent:
            // skips with a log when the expected address already has code.
            _deployUniswapV4PoolManager();
        } else if (batch == keccak256(bytes("swaprouter"))) {
            // tier 100000; requires the hook batch already run (MEMEVERSE_UNISWAP_HOOK pin) and
            // HOOK_OWNER == OWNER so the broadcaster can drive the write-once launcher wiring.
            _deployMemeverseSwapRouterAndWireLauncher(nonce);
            _deployMemeverseYTFlashSwapRouter(nonce);
        } else if (batch == keccak256(bytes("open"))) {
            _openSupportedUAssetsAfterReadiness(
                MEMEVERSE_REGISTRATION_CENTER, MEMEVERSE_SWAP_ROUTER, MEMEVERSE_UNISWAP_HOOK
            );
        } else {
            revert(
                string.concat(
                    "UnknownBatch: '",
                    vm.envOr("BATCH", string("<unset>")),
                    "' (expected one of: predict core launcher splitter governor impls infra center open)"
                )
            );
        }
    }

    function _loadScriptEnv() internal {
        OUTRUN_DEPLOYER = vm.envAddress("OUTRUN_DEPLOYER");

        // owner / LZ_ENDPOINT_REGISTRY / MEMEVERSE_REGISTRAR / MEMEVERSE_PROXY_DEPLOYER /
        // MEMEVERSE_YIELD_DISPATCHER / MEMECOIN_IMPLEMENTATION / POL_IMPLEMENTATION /
        // MEMECOIN_VAULT_IMPLEMENTATION / MEMECOIN_GOVERNOR_IMPLEMENTATION /
        // CYCLE_INCENTIVIZER_IMPLEMENTATION / MEMEVERSE_SWAP_ROUTER / MEMEVERSE_UNISWAP_HOOK are
        // loaded solely by the tail _loadReadinessEnv() call below: this function performs no
        // reads between its own assignments and that tail call, so loading them here too would
        // only duplicate the identical env read.
        MEMEVERSE_REGISTRATION_CENTER = vm.envAddress("MEMEVERSE_REGISTRATION_CENTER");
        POLEND_INTEREST_RATE = vm.envUint("POLEND_INTEREST_RATE");
        POLEND_LEVERAGED_DEBT_FACTOR = vm.envUint("POLEND_LEVERAGED_DEBT_FACTOR");
        POLEND_CREDIT_DEBT_CAP_RATIO = vm.envUint("POLEND_CREDIT_DEBT_CAP_RATIO");
        POLEND_TREASURY = vm.envAddress("POLEND_TREASURY");
        PROTOCOL_TREASURY = vm.envAddress("PROTOCOL_TREASURY");
        _loadReadinessEnv();
    }

    // POLEND/POLSPLITTER use optional loading: during deployment the deploy functions set them
    // directly; for standalone readiness checks (openSupportedUAssetsAfterReadiness) the env vars
    // must be set to the deployed addresses. OMNICHAIN_MEMECOIN_STAKER is a REQUIRED env var here:
    // _requireDeploymentReady reads localEndpoint() at it, so the standalone readiness entry must
    // load it from env just like _loadScriptEnv does; a missing/zero staker fails that localEndpoint
    // readback (STATICCALL_ADDRESS_FAILED). LZ_ENDPOINT_REGISTRY is likewise a REQUIRED env var:
    // _requireDeploymentReady reads the launcher's lzEndpointRegistry back and compares it against
    // this pin (LAUNCHER_REGISTRY_NOT_READY), so the standalone readiness entry must load it from
    // env too. MEMEVERSE_OMNICHAIN_INTEROPERATION uses the POLEND/POLSPLITTER optional pattern
    // instead: run() deploys it and _deployMemeverseOmnichainInteroperation writes the address back,
    // so the single-session deploy flow never needs an env pre-fill; a standalone readiness run must
    // provide the env, and a missing var fails readiness with STATICCALL_ADDRESS_FAILED when the
    // LZ_ENDPOINT_REGISTRY() readback is probed at address(0). The five
    // implementation vars (MEMECOIN_IMPLEMENTATION, POL_IMPLEMENTATION, MEMECOIN_VAULT_IMPLEMENTATION,
    // MEMECOIN_GOVERNOR_IMPLEMENTATION, CYCLE_INCENTIVIZER_IMPLEMENTATION) are REQUIRED here too:
    // _requireDeploymentReady reads the pointers burned into MemeverseProxyDeployer's constructor
    // back, checks code at them, and compares them against these pins, so the standalone readiness
    // entry must load them from env; run() gets them from this same loader via _loadScriptEnv's
    // _loadReadinessEnv tail call.
    function _loadReadinessEnv() internal {
        owner = vm.envAddress("OWNER");
        UUSD = vm.envAddress("UUSD");
        UETH = vm.envAddress("UETH");
        MEMEVERSE_LAUNCHER = vm.envAddress("MEMEVERSE_LAUNCHER");
        MEMEVERSE_REGISTRAR = vm.envAddress("MEMEVERSE_REGISTRAR");
        MEMEVERSE_PROXY_DEPLOYER = vm.envAddress("MEMEVERSE_PROXY_DEPLOYER");
        MEMEVERSE_YIELD_DISPATCHER = vm.envAddress("MEMEVERSE_YIELD_DISPATCHER");
        LZ_ENDPOINT_REGISTRY = vm.envAddress("LZ_ENDPOINT_REGISTRY");
        OMNICHAIN_MEMECOIN_STAKER = vm.envAddress("OMNICHAIN_MEMECOIN_STAKER");
        MEMECOIN_IMPLEMENTATION = vm.envAddress("MEMECOIN_IMPLEMENTATION");
        POL_IMPLEMENTATION = vm.envAddress("POL_IMPLEMENTATION");
        MEMECOIN_VAULT_IMPLEMENTATION = vm.envAddress("MEMECOIN_VAULT_IMPLEMENTATION");
        MEMECOIN_GOVERNOR_IMPLEMENTATION = vm.envAddress("MEMECOIN_GOVERNOR_IMPLEMENTATION");
        CYCLE_INCENTIVIZER_IMPLEMENTATION = vm.envAddress("CYCLE_INCENTIVIZER_IMPLEMENTATION");
        MEMEVERSE_OMNICHAIN_INTEROPERATION = _optionalEnvAddress("MEMEVERSE_OMNICHAIN_INTEROPERATION");
        expectedRegistrationDay = vm.envOr("EXPECTED_DAY", DAY);
        POLEND = _optionalEnvAddress("POLEND");
        POLSPLITTER = _optionalEnvAddress("POLSPLITTER");
        // The open path args and onboard swap-readiness gate need these pins; absent env values
        // load as address(0) and fail closed in _requireSwapReady.
        MEMEVERSE_SWAP_ROUTER = _optionalEnvAddress("MEMEVERSE_SWAP_ROUTER");
        MEMEVERSE_UNISWAP_HOOK = _optionalEnvAddress("MEMEVERSE_UNISWAP_HOOK");
        // Credit factory pin: optional like POLEND; onboard step 3 and the per-chain readiness
        // sink probe read the storage pin (absent env leaves the readiness probe skipped).
        CREDIT_FACTORY = _optionalEnvAddress("CREDIT_FACTORY_PROXY");
    }

    /// @dev Center chain id: CENTER_CHAIN_ID env (chainid, NOT eid), falling back to BSC Testnet
    ///      when unset/0 so manual single-chain runs keep the historical center. The orchestrator
    ///      upserts CENTER_CHAIN_ID from its CENTER_CHAIN alias into .env during preflight, so
    ///      .env always reflects the last orchestrated generation's center. Fail-closed on an
    ///      unknown chainid (no eid mapping) instead of silently peering to a zero endpoint.
    function _centerChainId() internal view returns (uint256) {
        uint256 id = vm.envOr("CENTER_CHAIN_ID", uint256(0));
        if (id == 0) id = vm.envUint("BSC_TESTNET_CHAINID");
        require(endpointIds[uint32(id)] != 0, "UNKNOWN_CENTER_CHAIN");
        return id;
    }

    function _chainsInit() internal {
        // The chain list lives here — not in run() — so every path reaching _requireDeploymentReady
        // (run() AND the standalone openSupportedUAssetsAfterReadiness entry, which both call
        // _chainsInit) has a non-empty omnichainIds for the registry content probe. run()-only
        // assignment left the standalone entry probing an empty list, i.e. passing vacuously.
        omnichainIds = [97, 84532, 11155111, 421614];

        endpoints[97] = vm.envAddress("BSC_TESTNET_ENDPOINT");
        endpoints[84532] = vm.envAddress("BASE_SEPOLIA_ENDPOINT");
        endpoints[11155111] = vm.envAddress("ETHEREUM_SEPOLIA_ENDPOINT");
        endpoints[421614] = vm.envAddress("ARBITRUM_SEPOLIA_ENDPOINT");

        endpointIds[97] = uint32(vm.envUint("BSC_TESTNET_EID"));
        endpointIds[84532] = uint32(vm.envUint("BASE_SEPOLIA_EID"));
        endpointIds[11155111] = uint32(vm.envUint("ETHEREUM_SEPOLIA_EID"));
        endpointIds[421614] = uint32(vm.envUint("ARBITRUM_SEPOLIA_EID"));
    }

    /// @dev Single CREATE3 salt derivation shared by _getDeployed* and _deploy*. `saltName` is one
    ///      of the SALT_* constants above; `nonce` is the deployment nonce. Centralizing this keeps
    ///      both sides byte-identical for the same artifact so a rename cannot desynchronize them.
    function _saltFrom(string memory saltName, uint256 nonce) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(saltName, nonce));
    }

    /// @dev Idempotent CREATE3 deploy: when the predicted address already holds code, it is ours
    ///      from a prior same-nonce run — return it unchanged so a re-run of a half-failed batch
    ///      resumes to completion instead of colliding on the consumed salt (DEPLOYMENT_FAILED).
    ///      Downstream pin requires still hold on the skip path: prediction and deployment share
    ///      the same (OutrunDeployer, broadcaster, salt) address recipe.
    function _deployOnce(bytes32 salt, bytes memory creationCode) internal returns (address deployed) {
        address expected = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(_memeverseLauncherDeployCaller(), salt);
        // The zero guard is test-environment armor: a real CREATE3 prediction is never zero, but a
        // mock deployer predicting address(0) must not trip the skip on mocked-zero-address code.
        if (expected != address(0) && expected.code.length != 0) return expected;
        return IOutrunDeployer(OUTRUN_DEPLOYER).deploy(salt, creationCode);
    }

    /// @dev Logs the predicted CREATE3 address of one artifact. `deployCaller` is the account that will
    ///      call IOutrunDeployer.deploy — always `_memeverseLauncherDeployCaller()` (the broadcaster
    ///      deployer, or address(this) in tests), since OutrunDeployer namespaces each salt by msg.sender.
    function _getDeployed(string memory saltName, address deployCaller, uint256 nonce) internal view {
        address deployed = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, _saltFrom(saltName, nonce));
        console.log("%s deployed on %s", saltName, deployed);
    }

    function _getDeployedImplementation(uint256 nonce) internal view {
        _getDeployed(SALT_MEMECOIN_IMPLEMENTATION, _memeverseLauncherDeployCaller(), nonce);
        _getDeployed(SALT_MEMECOIN_POL_IMPLEMENTATION, _memeverseLauncherDeployCaller(), nonce);
        _getDeployed(SALT_MEMECOIN_YIELD_VAULT_IMPLEMENTATION, _memeverseLauncherDeployCaller(), nonce);
        _getDeployed(SALT_MEMECOIN_GOVERNOR_IMPLEMENTATION, _memeverseLauncherDeployCaller(), nonce);
        _getDeployed(SALT_CYCLE_INCENTIVIZER_IMPLEMENTATION, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedRegistrationCenter(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_REGISTRATION_CENTER, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedLzEndpointRegistry(uint256 nonce) internal view {
        _getDeployed(SALT_LZ_ENDPOINT_REGISTRY, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedMemeverseRegistrar(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_REGISTRAR, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedMemeverseProxyDeployer(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_PROXY_DEPLOYER, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedMemeverseLauncher(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_LAUNCHER, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedYieldDispatcher(uint256 nonce) internal view {
        _getDeployed(SALT_YIELD_DISPATCHER, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedMemeverseOmnichainInteroperation(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_OMNICHAIN_INTEROPERATION, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedOmnichainMemecoinStaker(uint256 nonce) internal view {
        _getDeployed(SALT_OMNICHAIN_MEMECOIN_STAKER, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedGenesisCreditRegistry(uint256 nonce) internal view {
        _getDeployed(SALT_GENESIS_CREDIT_REGISTRY, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedGenesisCreditDistributor(uint256 nonce) internal view {
        _getDeployed(SALT_GENESIS_CREDIT_DISTRIBUTOR, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedPOLend(uint256 nonce) internal view {
        _getDeployed(SALT_POLEND, _memeverseLauncherDeployCaller(), nonce);
    }

    function _getDeployedPOLSplitter(uint256 nonce) internal view {
        _getDeployed(SALT_POLSPLITTER, _memeverseLauncherDeployCaller(), nonce);
    }

    /// @dev Predicts every statically-computable swap-stack address up front: HookLens + SwapRouter
    ///      (this script's salts) and the hook-stack artifacts (DeployMemeverseHookProxy's mirrored
    ///      seeds). The hook PROXY is the one deliberate exception — its address carries Uniswap v4
    ///      hook permission bits and is selected by an on-chain-validity salt search at deploy time.
    function _getDeployedSwapStack(uint256 nonce) internal view {
        _getDeployed(SALT_MEMEVERSE_UNISWAP_HOOK_LENS, _memeverseLauncherDeployCaller(), nonce);
        _getDeployed(SALT_MEMEVERSE_SWAP_ROUTER, _memeverseLauncherDeployCaller(), nonce);
        _getDeployedBySeed("MemeverseUniswapHookImplementation", HOOK_IMPL_SALT_SEED_MIRROR, nonce);
        _getDeployedBySeed("UniswapLPImplementation", LP_TOKEN_IMPL_SALT_SEED_MIRROR, nonce);
        _getDeployedBySeed("SwapFacet", SWAP_FACET_SALT_SEED_MIRROR, nonce);
        _getDeployedBySeed("DynamicFeeFacet", DYNAMIC_FEE_FACET_SALT_SEED_MIRROR, nonce);
        _getDeployedBySeed("SettlementFacet", SETTLEMENT_FACET_SALT_SEED_MIRROR, nonce);
    }

    /// @dev Mirrors DeployMemeverseHookProxy._computeArtifact: salt = keccak256(seed || nonce).
    function _getDeployedBySeed(string memory label, bytes memory seed, uint256 nonce) internal view {
        bytes32 salt = keccak256(abi.encodePacked(seed, nonce));
        address deployed = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(_memeverseLauncherDeployCaller(), salt);
        console.log("%s deployed on %s", label, deployed);
    }

    /// @dev Shared two-step UUPS deploy behind `_deployYieldDispatcher` / `_deployRegistrationCenter` /
    ///      `_deployOmnichainMemecoinStaker`: CREATE3 the implementation under `implementationSaltName`,
    ///      then CREATE3 an ERC1967Proxy wrapping (implementation, initializeData) under `proxySaltName`,
    ///      and return the proxy address. Two invariants live here: (1) the CREATE3 prediction passed to
    ///      getDeployed MUST use the deploy caller `_memeverseLauncherDeployCaller()`, NOT `owner`:
    ///      OutrunDeployer hashes msg.sender into each salt and the deploys below run as the broadcaster,
    ///      while `owner` is only initialize's initialOwner (a distinct role under the documented
    ///      dual-role deployment); (2) the predict-vs-actual assert is fail-closed and must never be
    ///      dropped: it turns a salt or caller drift into a loud revert instead of a silently orphaned
    ///      proxy. The CREATE3 address is f(factory, caller, salt) — independent of creationCode — so
    ///      each proxy still lands at the same address its old single-step constructor deploy did,
    ///      preserving the cross-chain same-address property (same OutrunDeployer + same deploy caller
    ///      + same saltName + nonce). Value guards, creationCode / initializeData construction, and
    ///      post-deploy wiring stay at each call site.
    function _deployUupsProxyViaCreate3(
        uint256 nonce,
        string memory implementationSaltName,
        bytes memory implementationCreationCode,
        string memory proxySaltName,
        bytes memory initializeData,
        string memory proxyMismatchError
    ) internal returns (address proxy) {
        address implementation = _deployOnce(_saltFrom(implementationSaltName, nonce), implementationCreationCode);

        bytes memory creationCode =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, initializeData));

        bytes32 salt = _saltFrom(proxySaltName, nonce);
        address predictedProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(_memeverseLauncherDeployCaller(), salt);
        proxy = _deployOnce(salt, creationCode);
        require(proxy == predictedProxy, proxyMismatchError);
    }

    function _deployImplementation(uint256 nonce) internal {
        bytes32 memecoinSalt = _saltFrom(SALT_MEMECOIN_IMPLEMENTATION, nonce);
        bytes32 memecoinYieldVaultSalt = _saltFrom(SALT_MEMECOIN_YIELD_VAULT_IMPLEMENTATION, nonce);
        bytes32 incentivizerSalt = _saltFrom(SALT_CYCLE_INCENTIVIZER_IMPLEMENTATION, nonce);

        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");

        bytes memory memecoinCreationCode = abi.encodePacked(type(Memecoin).creationCode, abi.encode(localEndpoint));

        address memecoinImplementation = _deployOnce(memecoinSalt, memecoinCreationCode);
        address memecoinYieldVaultImplementation =
            _deployOnce(memecoinYieldVaultSalt, type(MemecoinYieldVault).creationCode);
        address cycleIncentivizerImplementation =
            _deployOnce(incentivizerSalt, type(GovernanceCycleIncentivizerUpgradeable).creationCode);

        // These pins are burned into MemeverseProxyDeployer's constructor args and cloned per verse;
        // an actual address that diverges from its pin means the env was not pre-filled for the
        // current nonce — fail fast so clones cannot derive from a stale or codeless implementation.
        require(memecoinImplementation == MEMECOIN_IMPLEMENTATION, "MEMECOIN_IMPLEMENTATION_DEPLOY_MISMATCH");
        require(
            memecoinYieldVaultImplementation == MEMECOIN_VAULT_IMPLEMENTATION,
            "MEMECOIN_VAULT_IMPLEMENTATION_DEPLOY_MISMATCH"
        );
        require(
            cycleIncentivizerImplementation == CYCLE_INCENTIVIZER_IMPLEMENTATION,
            "CYCLE_INCENTIVIZER_IMPLEMENTATION_DEPLOY_MISMATCH"
        );

        console.log("MemecoinImplementation deployed on %s", memecoinImplementation);
        console.log("MemecoinYieldVaultImplementation deployed on %s", memecoinYieldVaultImplementation);
        console.log("GovernanceCycleIncentivizerImplementation deployed on %s", cycleIncentivizerImplementation);
    }

    function _deployMemecoinPOLImplementation(uint256 nonce) internal {
        bytes32 memecoinPOLSalt = _saltFrom(SALT_MEMECOIN_POL_IMPLEMENTATION, nonce);
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        bytes memory memecoinPOLCreationCode = abi.encodePacked(type(MemePol).creationCode, abi.encode(localEndpoint));
        address memecoinPOLImplementation = _deployOnce(memecoinPOLSalt, memecoinPOLCreationCode);
        require(memecoinPOLImplementation == POL_IMPLEMENTATION, "POL_IMPLEMENTATION_DEPLOY_MISMATCH");

        console.log("MemecoinPOLImplementation deployed on %s", memecoinPOLImplementation);
    }

    function _deployMemecoinGovernorImplementation(uint256 nonce) internal {
        bytes32 governorSalt = _saltFrom(SALT_MEMECOIN_GOVERNOR_IMPLEMENTATION, nonce);
        address memecoinDaoGovernorImplementation =
            _deployOnce(governorSalt, type(MemecoinDaoGovernorUpgradeable).creationCode);
        require(
            memecoinDaoGovernorImplementation == MEMECOIN_GOVERNOR_IMPLEMENTATION,
            "MEMECOIN_GOVERNOR_IMPLEMENTATION_DEPLOY_MISMATCH"
        );

        console.log("MemecoinDaoGovernorImplementation deployed on %s", memecoinDaoGovernorImplementation);
    }

    function _deployRegistrationCenter(uint256 nonce) internal {
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");

        // Unlike the parameterless composer implementations, this implementation constructor TAKES the
        // local endpoint (burned in as an immutable shared by every upgrade), so its creationCode
        // appends abi.encode(localEndpoint). Deploy mechanics and address stability live in
        // _deployUupsProxyViaCreate3.
        bytes memory implementationCreationCode =
            abi.encodePacked(type(MemeverseRegistrationCenterUpgradeable).creationCode, abi.encode(localEndpoint));

        // initialize sets the owner (and performs endpoint.setDelegate on the proxy), so the broadcaster
        // of the owner-only wiring below must be the owner — same flow as _deployYieldDispatcher.
        bytes memory initializeData = abi.encodeCall(
            MemeverseRegistrationCenterUpgradeable.initialize, (owner, MEMEVERSE_REGISTRAR, LZ_ENDPOINT_REGISTRY)
        );

        address centerAddr = _deployUupsProxyViaCreate3(
            nonce,
            SALT_MEMEVERSE_REGISTRATION_CENTER_IMPLEMENTATION,
            implementationCreationCode,
            SALT_MEMEVERSE_REGISTRATION_CENTER,
            initializeData,
            "REGISTRATION_CENTER_PROXY_MISMATCH"
        );

        uint256 chainCount = omnichainIds.length;
        for (uint32 i = 0; i < chainCount; i++) {
            uint32 chainId = omnichainIds[i];
            uint32 endpointId = endpointIds[chainId];
            if (block.chainid == chainId) continue;

            IOAppCore(centerAddr).setPeer(endpointId, bytes32(abi.encode(MEMEVERSE_REGISTRAR)));
        }

        // registerGasLimit = ceil(measured max-size cost x 1.15), rounded up to the next 0.1M step.
        // Max-size vector = every registration field at its on-chain cap: name 31B, symbol 31B,
        // desc 255B, uri 512B, communities 6 entries x 64B, omnichainIds 31 after dedup.
        // 2,000,000 is the pre-measurement initial value: measuring the spoke-side receive cost of
        // that max-size vector in the testnet E2E is its own finalization step (apply the formula
        // above, then set the result here).
        // Historical baseline: ~1.12M receive-side gas measured on Base/Arb (incl. lzReceive wrapper +
        // registerMemeverse + setExternalInfo + POLend market) with pre-cap metadata, which priced the
        // previous 1.3M via the same formula.
        IMemeverseRegistrationCenter(centerAddr).setRegisterGasLimit(2000000);
        IMemeverseRegistrationCenter(centerAddr).setDurationDaysRange(1, 3);

        console.log("MemeverseRegistrationCenter deployed on %s", centerAddr);
    }

    function _deployLzEndpointRegistry(uint256 nonce) internal {
        bytes memory creationCode = abi.encodePacked(type(LzEndpointRegistry).creationCode, abi.encode(owner));
        bytes32 salt = _saltFrom(SALT_LZ_ENDPOINT_REGISTRY, nonce);
        address lzEndpointRegistryAddr = _deployOnce(salt, creationCode);
        // LZ_ENDPOINT_REGISTRY is a required env pin consumed by downstream constructor args (center/
        // interoperation) and readiness probes; a CREATE3 actual address that diverges from it
        // means the env was not pre-filled for the current nonce — fail fast so the fresh deploy cannot
        // be orphaned while the whole system wires itself to the env address.
        require(lzEndpointRegistryAddr == LZ_ENDPOINT_REGISTRY, "REGISTRY_DEPLOY_MISMATCH");

        uint256 length = omnichainIds.length;
        ILzEndpointRegistry.LzEndpointIdPair[] memory lzEndpointPairs =
            new ILzEndpointRegistry.LzEndpointIdPair[](length);
        for (uint32 i = 0; i < length; i++) {
            uint32 chainId = omnichainIds[i];
            uint32 endpointId = endpointIds[chainId];
            lzEndpointPairs[i] = ILzEndpointRegistry.LzEndpointIdPair({chainId: chainId, endpointId: endpointId});
        }
        ILzEndpointRegistry(lzEndpointRegistryAddr).setLzEndpointIds(lzEndpointPairs);

        console.log("LzEndpointRegistry deployed on %s", lzEndpointRegistryAddr);
    }

    function _deployMemeverseRegistrar(uint256 nonce) internal {
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        address memeverseRegistrarAddr;
        if (block.chainid == _centerChainId()) {
            bytes memory creationCode = abi.encodePacked(
                type(MemeverseRegistrarAtLocal).creationCode,
                abi.encode(owner, MEMEVERSE_REGISTRATION_CENTER, MEMEVERSE_LAUNCHER)
            );
            bytes32 salt = _saltFrom(SALT_MEMEVERSE_REGISTRAR, nonce);
            memeverseRegistrarAddr = _deployOnce(salt, creationCode);
        } else {
            // UUPS two-step deploy (same mechanics and address-stability guarantees as
            // `_deployRegistrationCenter`): implementation burns the immutable quartet (endpoint,
            // launcher, center eid, center chain id), proxy carries `initialize(owner)` and lands on
            // the SALT_MEMEVERSE_REGISTRAR family address — the value the center's registrar pointer
            // and every launcher's ACL consume — so future logic upgrades happen in place and the
            // same-address family never has to move again.
            bytes memory implementationCreationCode = abi.encodePacked(
                type(MemeverseRegistrarOmnichainUpgradeable).creationCode,
                abi.encode(
                    localEndpoint, MEMEVERSE_LAUNCHER, endpointIds[uint32(_centerChainId())], uint32(_centerChainId())
                )
            );
            bytes memory initializeData = abi.encodeCall(MemeverseRegistrarOmnichainUpgradeable.initialize, (owner));

            memeverseRegistrarAddr = _deployUupsProxyViaCreate3(
                nonce,
                SALT_MEMEVERSE_REGISTRAR_IMPLEMENTATION,
                implementationCreationCode,
                SALT_MEMEVERSE_REGISTRAR,
                initializeData,
                "MEMEVERSE_REGISTRAR_PROXY_MISMATCH"
            );

            // Center receive executes the full registration: local verse deploy plus one
            // outbound lzSend per remote destination. Gas schedule is calibrated for the
            // Glamsterdam-era hub (Ethereum Sepolia): state-creating opcodes (CREATE code
            // deposit, new accounts, new slots) cost multiples of the classic schedule, and
            // the pre-Glamsterdam values proved too low for the center-side lzReceive.
            // base 1M + local 5M + omnichain 250k/dest.
            MemeverseRegistrarOmnichainUpgradeable(memeverseRegistrarAddr)
                .setRegistrationGasLimit(
                    IMemeverseRegistrarOmnichain.RegistrationGasLimit({
                        baseRegistrationGasLimit: 1000000,
                        localRegistrationGasLimit: 5000000,
                        omnichainRegistrationGasLimit: 250000
                    })
                );
        }
        console.log("MemeverseRegistrar deployed on %s", memeverseRegistrarAddr);

        if (block.chainid != _centerChainId()) {
            uint32 centerEndpointId = endpointIds[uint32(_centerChainId())];
            IOAppCore(memeverseRegistrarAddr)
                .setPeer(centerEndpointId, bytes32(abi.encode(MEMEVERSE_REGISTRATION_CENTER)));
        }
    }

    function _deployMemeverseProxyDeployer(uint256 nonce) internal {
        bytes memory creationCode = abi.encodePacked(
            type(MemeverseProxyDeployer).creationCode,
            abi.encode(
                owner,
                MEMEVERSE_LAUNCHER,
                MEMECOIN_IMPLEMENTATION,
                POL_IMPLEMENTATION,
                MEMECOIN_VAULT_IMPLEMENTATION,
                MEMECOIN_GOVERNOR_IMPLEMENTATION,
                CYCLE_INCENTIVIZER_IMPLEMENTATION,
                50,
                10,
                7 days,
                1000,
                6000
            )
        );

        bytes32 salt = _saltFrom(SALT_MEMEVERSE_PROXY_DEPLOYER, nonce);
        address memeverseProxyDeployer = _deployOnce(salt, creationCode);
        // MEMEVERSE_PROXY_DEPLOYER is a required env pin burned into the launcher's initialize args;
        // a CREATE3 actual address that diverges from it means the env was not pre-filled for the
        // current nonce — fail fast in simulation, before broadcast, so the fresh deploy cannot be
        // orphaned while the launcher initializes itself to the stale env address. Pre-fill the pin
        // via _getDeployedMemeverseProxyDeployer(nonce).
        require(memeverseProxyDeployer == MEMEVERSE_PROXY_DEPLOYER, "MEMEVERSE_PROXY_DEPLOYER_DEPLOY_MISMATCH");

        console.log("MemeverseProxyDeployer deployed on %s", memeverseProxyDeployer);
    }

    function _deployMemeverseLauncher(uint256 nonce) internal {
        address deployCaller = _memeverseLauncherDeployCaller();
        address initialOwner = owner;
        address localEndpoint = endpoints[uint32(block.chainid)];

        // Predict POLendUpgradeable and POLSplitterUpgradeable proxy addresses via CREATE3 salt
        bytes32 polendSalt = _saltFrom(SALT_POLEND, nonce);
        address polendProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, polendSalt);
        bytes32 polSplitterSalt = _saltFrom(SALT_POLSPLITTER, nonce);
        address polSplitterProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, polSplitterSalt);

        bytes32 salt = _saltFrom(SALT_MEMEVERSE_LAUNCHER, nonce);
        address predictedLauncherProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, salt);
        bytes32 implementationSalt = _saltFrom(SALT_MEMEVERSE_LAUNCHER_IMPLEMENTATION, nonce);
        address implementation = _deployOnce(implementationSalt, type(MemeverseLauncherUpgradeable).creationCode);

        bytes memory creationCode = _buildMemeverseLauncherCreationCode(
            implementation, initialOwner, localEndpoint, predictedLauncherProxy, polendProxy, polSplitterProxy
        );
        address memeverseLauncherAddr = _deployOnce(salt, creationCode);
        require(memeverseLauncherAddr == predictedLauncherProxy, "LAUNCHER_PROXY_MISMATCH");

        IMemeverseLauncher launcher = IMemeverseLauncher(memeverseLauncherAddr);
        _beginMemeverseLauncherOwnerExecution(initialOwner);
        if (deployCaller == initialOwner) {
            _setMemeverseLauncherFundMetaData(launcher);
            // setLaunchImpl is onlyOwner, so the launch sibling can only be wired when the
            // broadcaster IS the owner. The launcher delegatecalls it from `registerMemeverse` /
            // `genesis` / `preorder` / `changeStage`; when deployer != owner the owner deploys and
            // wires it afterwards (see WARNING below).
            MemeverseLaunchImpl launchImpl = new MemeverseLaunchImpl();
            launcher.setLaunchImpl(address(launchImpl));
            // Wire the settlement/liquidity delegatecall siblings and the independent fee-preview reader
            // alongside the launch sibling. Reader is injected the proxy address so its view calls
            // read facade state through the proxy getters.
            MemeverseSettlementImpl settlementImpl = new MemeverseSettlementImpl();
            launcher.setSettlementImpl(address(settlementImpl));
            MemeverseFeePreviewReader feePreviewReader = new MemeverseFeePreviewReader(address(launcher));
            launcher.setFeePreviewReader(address(feePreviewReader));
            MemeverseLiquidityImpl liquidityImpl = new MemeverseLiquidityImpl();
            launcher.setLiquidityImpl(address(liquidityImpl));
        } else {
            console.log(
                "WARNING: deployCaller(%s) != initialOwner(%s) -- fund metadata, launchImpl, settlementImpl, feePreviewReader and liquidityImpl must be set by initialOwner",
                deployCaller,
                initialOwner
            );
        }
        _endMemeverseLauncherOwnerExecution();
        _checkMemeverseLauncherDeployment(
            launcher, initialOwner, localEndpoint, polendProxy, polSplitterProxy, deployCaller == initialOwner
        );

        MEMEVERSE_LAUNCHER = memeverseLauncherAddr;
        console.log("MemeverseLauncherUpgradeable deployed on %s", memeverseLauncherAddr);
    }

    function _deployPOLend(uint256 nonce) internal {
        address deployCaller = _memeverseLauncherDeployCaller();
        address initialOwner = owner;

        // Predict Launcher and POLSplitterUpgradeable proxy addresses (not yet deployed)
        bytes32 launcherSalt = _saltFrom(SALT_MEMEVERSE_LAUNCHER, nonce);
        address predictedLauncherProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, launcherSalt);
        bytes32 polSplitterSalt = _saltFrom(SALT_POLSPLITTER, nonce);
        address predictedPOLSplitterProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, polSplitterSalt);

        // Predict POLendUpgradeable proxy address and deploy implementation via CREATE3
        bytes32 polendSalt = _saltFrom(SALT_POLEND, nonce);
        address predictedPolendProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, polendSalt);
        bytes32 implementationSalt = _saltFrom(SALT_POLEND_IMPLEMENTATION, nonce);
        address implementation = _deployOnce(implementationSalt, type(POLendUpgradeable).creationCode);

        // Build proxy creation code with predicted dependency addresses
        bytes memory creationCode =
            _buildPOLendCreationCode(implementation, initialOwner, predictedLauncherProxy, predictedPOLSplitterProxy);

        // Deploy POLendUpgradeable proxy via CREATE3 and verify against cached prediction
        address polendAddr = _deployOnce(polendSalt, creationCode);
        require(polendAddr == predictedPolendProxy, "POLEND_PROXY_MISMATCH");

        // Verify local config (owner, treasury, credit debt cap ratio).
        // Cross-contract wiring (launcher, splitter) is verified after all three are deployed.
        _verifyPOLendDeploymentConfig(polendAddr, initialOwner);

        POLEND = polendAddr;
        console.log("POLendUpgradeable deployed on %s", polendAddr);
    }

    function _verifyPOLendDeploymentConfig(address polendAddr, address initialOwner) internal view {
        require(_readAddress(polendAddr, "owner()") == initialOwner, "POLEND_OWNER_MISMATCH");
        require(_readAddress(polendAddr, "treasury()") == POLEND_TREASURY, "POLEND_TREASURY_MISMATCH");
        require(
            POLendUpgradeable(polendAddr).creditDebtCapRatio() == POLEND_CREDIT_DEBT_CAP_RATIO,
            "POLEND_CREDIT_DEBT_CAP_RATIO_MISMATCH"
        );
    }

    function _deployPOLSplitter(uint256 nonce) internal {
        address deployCaller = _memeverseLauncherDeployCaller();
        address initialOwner = owner;
        // Launcher must already be deployed; POLSplitterUpgradeable.initialize reads launcher.polend()
        address launcherProxy = MEMEVERSE_LAUNCHER;
        require(launcherProxy != address(0), "ZERO_LAUNCHER_FOR_SPLITTER");

        // Predict POLSplitterUpgradeable proxy address
        bytes32 polSplitterSalt = _saltFrom(SALT_POLSPLITTER, nonce);
        address predictedPOLSplitterProxy = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(deployCaller, polSplitterSalt);

        // Deploy POLSplitterUpgradeable implementation via CREATE3
        bytes32 implementationSalt = _saltFrom(SALT_POLSPLITTER_IMPLEMENTATION, nonce);
        address implementation = _deployOnce(implementationSalt, type(POLSplitterUpgradeable).creationCode);

        // Build proxy creation code with actual Launcher address
        bytes memory creationCode = _buildPOLSplitterCreationCode(implementation, initialOwner, launcherProxy);

        // Deploy POLSplitterUpgradeable proxy via CREATE3
        address polSplitterAddr = _deployOnce(polSplitterSalt, creationCode);
        require(polSplitterAddr == predictedPOLSplitterProxy, "POLSPLITTER_PROXY_MISMATCH");

        // Verify wiring: polend() must match the already-deployed POLendUpgradeable proxy
        _checkPOLSplitterDeployment(polSplitterAddr, initialOwner, launcherProxy, POLEND);

        POLSPLITTER = polSplitterAddr;
        console.log("POLSplitterUpgradeable deployed on %s", polSplitterAddr);
    }

    /// @notice Deploys GenesisCreditRegistry with the local LayerZero endpoint and owner baked in.
    /// @dev Deploys via OutrunDeployer CREATE3; each per-uAsset GenesisCredit is later deployed on
    ///      demand by `GenesisCreditRegistry.deployCredit` with no home-chain restriction.
    function _deployGenesisCreditRegistry(uint256 nonce) internal {
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");
        require(owner != address(0), "ZERO_OWNER");

        bytes32 salt = _saltFrom(SALT_GENESIS_CREDIT_REGISTRY, nonce);
        bytes memory code = abi.encodePacked(type(GenesisCreditRegistry).creationCode, abi.encode(localEndpoint, owner));
        address deployed = _deployOnce(salt, code);

        require(_readAddress(deployed, "lzEndpoint()") == localEndpoint, "CREDIT_REGISTRY_ENDPOINT_MISMATCH");
        require(_readAddress(deployed, "owner()") == owner, "CREDIT_REGISTRY_OWNER_MISMATCH");

        console.log("GenesisCreditRegistry deployed on %s", deployed);
        CREDIT_FACTORY = deployed;
    }

    /// @notice Deploys the per-chain multi-credit GenesisCreditDistributor via OutrunDeployer CREATE3.
    /// @dev Plain constructor-deployed contract with no deploy-time wiring to GenesisCreditRegistry or
    ///      POLend; campaigns/pools and `GenesisCredit.setMintCap` are configured post-deploy.
    function _deployGenesisCreditDistributor(uint256 nonce) internal {
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");
        require(owner != address(0), "ZERO_OWNER");

        bytes32 salt = _saltFrom(SALT_GENESIS_CREDIT_DISTRIBUTOR, nonce);
        bytes memory code = abi.encodePacked(type(GenesisCreditDistributor).creationCode, abi.encode(owner));
        address deployed = _deployOnce(salt, code);

        require(_readAddress(deployed, "owner()") == owner, "CREDIT_DISTRIBUTOR_OWNER_MISMATCH");

        console.log("GenesisCreditDistributor deployed on %s", deployed);
    }

    /// @dev Per-chain PoolManager resolution: the chain-specific key (POOL_MANAGER_BSC_TESTNET /
    ///      _BASE_SEPOLIA / _ETHEREUM_SEPOLIA / _ARBITRUM_SEPOLIA) wins when set; the shared
    ///      POOL_MANAGER key is the fallback. Official Uniswap v4 testnet deployments differ per
    ///      chain, and BSC Testnet has none (self-deployed via the "poolmanager" batch).
    function _poolManager() internal view returns (address) {
        string memory key = "POOL_MANAGER";
        uint256 chainId = block.chainid;
        if (chainId == 97) {
            if (vm.envExists("POOL_MANAGER_BSC_TESTNET")) key = "POOL_MANAGER_BSC_TESTNET";
        } else if (chainId == 84532) {
            if (vm.envExists("POOL_MANAGER_BASE_SEPOLIA")) key = "POOL_MANAGER_BASE_SEPOLIA";
        } else if (chainId == 11155111) {
            if (vm.envExists("POOL_MANAGER_ETHEREUM_SEPOLIA")) key = "POOL_MANAGER_ETHEREUM_SEPOLIA";
        } else if (chainId == 421614) {
            if (vm.envExists("POOL_MANAGER_ARBITRUM_SEPOLIA")) key = "POOL_MANAGER_ARBITRUM_SEPOLIA";
        }
        return vm.envAddress(key);
    }

    /// @dev BATCH=poolmanager: self-deploy the v4 singleton on chains without an official one
    ///      (BSC Testnet). CREATE3 address = f(OutrunDeployer, broadcaster, salt) with the
    ///      instance nonce pinned at 1, so the address is stable and re-running after a
    ///      DEPLOYMENT_NONCE bump skips instead of redeploying. initialOwner = OWNER; the
    ///      protocol fee controller stays unset (protocol fees off — fine for a testnet).
    function _deployUniswapV4PoolManager() internal {
        bytes32 salt = _saltFrom(SALT_UNISWAP_V4_POOL_MANAGER, 1);
        address expected = IOutrunDeployer(OUTRUN_DEPLOYER).getDeployed(_memeverseLauncherDeployCaller(), salt);
        if (expected.code.length != 0) {
            console.log("UniswapV4PoolManager already deployed on %s", expected);
            return;
        }
        address poolManager =
            _deployOnce(salt, abi.encodePacked(RealV4PoolManagerBytecode.getCreationCode(), abi.encode(owner)));
        console.log("UniswapV4PoolManager deployed on %s", poolManager);
    }

    /// @dev BATCH=swaprouter: deploys MemeverseUniswapHookLens + MemeverseSwapRouter via CREATE3,
    ///      then completes the launcher's write-once settlement wiring in the only order that
    ///      satisfies the on-chain checks:
    ///        1. hook.setPoolInitializer(swapRouter)            (hook owner call)
    ///        2. launcher.setMemeverseUniswapHook(hook)         (swapRouter still unset on the
    ///           launcher, so only hook.launcher() == launcher is checked)
    ///        3. launcher.setMemeverseSwapRouter(swapRouter)    (full validateSettlementWiring:
    ///           router.hook() == hook && hook.launcher() == launcher && hook.poolInitializer() == router)
    ///      Requires the hook batch to have run first (MEMEVERSE_UNISWAP_HOOK pin) and
    ///      HOOK_OWNER == OWNER, since the hook-side and launcher-side owner calls all execute
    ///      from the broadcaster.
    function _deployMemeverseSwapRouterAndWireLauncher(uint256 nonce) internal {
        address poolManager = _poolManager();
        address hook = vm.envAddress("MEMEVERSE_UNISWAP_HOOK");
        address permit2 = vm.envOr("PERMIT2", CANONICAL_PERMIT2);
        require(vm.envAddress("HOOK_OWNER") == owner, "SWAPROUTER_BATCH_REQUIRES_HOOK_OWNER_EQ_OWNER");
        // Lens<->PoolManager diagonal check, relocated from the SwapRouter constructor
        // (constructor-time chain-state reads broke source-verification replay).

        bytes32 lensSalt = _saltFrom(SALT_MEMEVERSE_UNISWAP_HOOK_LENS, nonce);
        address hookLens = _deployOnce(
            lensSalt, abi.encodePacked(type(MemeverseUniswapHookLens).creationCode, abi.encode(poolManager))
        );
        console.log("MemeverseUniswapHookLens deployed on %s", hookLens);

        // Lens check runs against the just-deployed (or same-nonce-reused) lens so a mismatched
        // lens reverts BEFORE the router salt is spent.
        require(
            address(IMemeverseUniswapHookLens(address(hookLens)).poolManager()) == address(poolManager),
            "HOOK_LENS_POOL_MANAGER_MISMATCH"
        );

        bytes32 routerSalt = _saltFrom(SALT_MEMEVERSE_SWAP_ROUTER, nonce);
        address swapRouter = _deployOnce(
            routerSalt,
            abi.encodePacked(type(MemeverseSwapRouter).creationCode, abi.encode(poolManager, hook, hookLens, permit2))
        );
        console.log("MemeverseSwapRouter deployed on %s", swapRouter);

        // Resume guards: launcher.setMemeverseUniswapHook is write-once (HookAlreadyConfigured),
        // so it runs only while the launcher's hook slot is still zero. On the resume path the
        // remaining two calls are safe to repeat — setPoolInitializer is a plain setter, and
        // setMemeverseSwapRouter re-validates the full wiring and rewrites the same value.
        (address wiredHook,) = IMemeverseLauncher(MEMEVERSE_LAUNCHER).getCanonicalSwapDependencies();
        if (wiredHook == address(0)) {
            IMemeverseUniswapHook(hook).setPoolInitializer(swapRouter);
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).setMemeverseUniswapHook(hook);
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).setMemeverseSwapRouter(swapRouter);
        } else {
            require(wiredHook == hook, "WIRED_HOOK_MISMATCH");
            if (IMemeverseUniswapHook(hook).poolInitializer() != swapRouter) {
                IMemeverseUniswapHook(hook).setPoolInitializer(swapRouter);
            }
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).setMemeverseSwapRouter(swapRouter);
        }
    }

    /// @dev Staticcall peer of `_readAddress`, for uint32 return values (e.g. endpoint `eid()`).
    function _readUint32(address target, string memory signature) internal view returns (uint32 value) {
        (bool success, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature));
        require(success && data.length >= 32, "STATICCALL_UINT32_FAILED");
        value = uint32(uint256(bytes32(data)));
    }

    /// @dev Staticcall read of the registry pin's chain->eid mapping. Deliberately NOT the typed
    ///      `ILzEndpointRegistry(...).lzEndpointIdOfChain(...)` call: a pin with code but no such
    ///      selector (and no fallback) would bubble a nameless empty revert, while every sibling
    ///      probe in the readiness gate fails with a named error (STATICCALL_*_FAILED family).
    function _readLzEndpointIdOfChain(uint32 chainId) internal view returns (uint32 endpointId) {
        (bool success, bytes memory data) =
            LZ_ENDPOINT_REGISTRY.staticcall(abi.encodeWithSignature("lzEndpointIdOfChain(uint32)", chainId));
        require(success && data.length >= 32, "REGISTRY_PROBE_CALL_FAILED");
        endpointId = uint32(uint256(bytes32(data)));
    }

    function _beginMemeverseLauncherOwnerExecution(address initialOwner) internal virtual {
        // Hook point for subclasses. The default implementation does nothing —
        // fund metadata is set inline when deployCaller == initialOwner, or
        // skipped with a warning when they differ (handled in _deployMemeverseLauncher).
        initialOwner; // silence unused parameter warning
    }

    function _endMemeverseLauncherOwnerExecution() internal virtual {}

    function _setMemeverseLauncherFundMetaData(IMemeverseLauncher launcher) internal {
        launcher.setFundMetaData(UETH, 1e19, 1000000);
        launcher.setFundMetaData(UUSD, 20000 * 1e18, 100000);
    }

    function _memeverseLauncherDeployCaller() internal view returns (address) {
        // OutrunDeployer hashes msg.sender into each CREATE3 salt; tests call through this harness without broadcast.
        if (deployer != address(0)) return deployer;
        return address(this);
    }

    function _buildMemeverseLauncherCreationCode(
        address implementation,
        address initialOwner,
        address localEndpoint,
        address launcherProxy,
        address polendProxy,
        address polSplitterProxy
    ) internal view returns (bytes memory) {
        require(implementation != address(0), "ZERO_LAUNCHER_IMPLEMENTATION");
        require(initialOwner != address(0), "ZERO_INITIAL_OWNER");
        require(launcherProxy != address(0), "ZERO_LAUNCHER_PROXY");
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        require(MEMEVERSE_REGISTRAR != address(0), "ZERO_MEMEVERSE_REGISTRAR");
        require(MEMEVERSE_PROXY_DEPLOYER != address(0), "ZERO_MEMEVERSE_PROXY_DEPLOYER");
        require(MEMEVERSE_YIELD_DISPATCHER != address(0), "ZERO_MEMEVERSE_YIELD_DISPATCHER");
        require(LZ_ENDPOINT_REGISTRY != address(0), "ZERO_LZ_ENDPOINT_REGISTRY");
        require(polendProxy != address(0), "ZERO_POLEND_PROXY");
        require(polSplitterProxy != address(0), "ZERO_POLSPLITTER_PROXY");
        require(UETH != address(0), "ZERO_UETH");
        require(UUSD != address(0), "ZERO_UUSD");

        bytes memory initializeData = abi.encodeCall(
            MemeverseLauncherUpgradeable.initialize,
            (
                initialOwner,
                localEndpoint,
                MEMEVERSE_REGISTRAR,
                MEMEVERSE_PROXY_DEPLOYER,
                MEMEVERSE_YIELD_DISPATCHER,
                LZ_ENDPOINT_REGISTRY,
                // These are canonical dependency proxy addresses, not the launcher proxy.
                polendProxy,
                polSplitterProxy,
                25,
                DISPATCH_LZ_RECEIVE_GAS_LIMIT,
                DISPATCH_LZ_COMPOSE_GAS_LIMIT,
                2500,
                7 days
            )
        );
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, initializeData));
    }

    function _buildPOLendCreationCode(
        address implementation,
        address initialOwner,
        address launcherProxy,
        address polSplitterProxy
    ) internal view returns (bytes memory) {
        require(implementation != address(0), "ZERO_POLEND_IMPLEMENTATION");
        require(initialOwner != address(0), "ZERO_INITIAL_OWNER");
        require(launcherProxy != address(0), "ZERO_LAUNCHER_PROXY");
        require(polSplitterProxy != address(0), "ZERO_POLSPLITTER_PROXY");
        require(POLEND_TREASURY != address(0), "ZERO_POLEND_TREASURY");
        require(POLEND_INTEREST_RATE > 0, "ZERO_POLEND_INTEREST_RATE");
        require(POLEND_INTEREST_RATE <= 1e18, "POLEND_INTEREST_RATE_OVERFLOW");
        require(POLEND_LEVERAGED_DEBT_FACTOR > 0, "ZERO_POLEND_LEVERAGED_DEBT_FACTOR");
        require(
            POLEND_LEVERAGED_DEBT_FACTOR <= uint256(type(uint128).max) * 1e18, "POLEND_LEVERAGED_DEBT_FACTOR_OVERFLOW"
        );
        require(POLEND_CREDIT_DEBT_CAP_RATIO <= 10000, "POLEND_CREDIT_DEBT_CAP_RATIO_OVERFLOW");

        // Wire the GenesisCreditRegistry into POLendUpgradeable at initialize time. Prefer the registry
        // deployed earlier in this script run (`_deployGenesisCreditRegistry` sets CREDIT_FACTORY);
        // fall back to the CREDIT_FACTORY_PROXY env var for a standalone POLendUpgradeable deploy where the
        // registry was deployed in a prior run. The deploy-owner fallback remains only so a
        // standalone POLendUpgradeable deploy with no registry still passes initialize's zero-check;
        // setCreditFactory is then the post-deploy remediation path that swaps in the real registry.
        address creditFactoryProxy =
            CREDIT_FACTORY != address(0) ? CREDIT_FACTORY : vm.envOr("CREDIT_FACTORY_PROXY", initialOwner);
        require(creditFactoryProxy != address(0), "ZERO_CREDIT_FACTORY_PROXY");

        bytes memory initializeData = abi.encodeCall(
            POLendUpgradeable.initialize,
            (
                initialOwner,
                POLEND_INTEREST_RATE,
                POLEND_LEVERAGED_DEBT_FACTOR,
                POLEND_TREASURY,
                launcherProxy,
                polSplitterProxy,
                creditFactoryProxy,
                POLEND_CREDIT_DEBT_CAP_RATIO
            )
        );
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, initializeData));
    }

    function _buildPOLSplitterCreationCode(address implementation, address initialOwner, address launcherProxy)
        internal
        pure
        returns (bytes memory)
    {
        require(implementation != address(0), "ZERO_POLSPLITTER_IMPLEMENTATION");
        require(initialOwner != address(0), "ZERO_INITIAL_OWNER");
        require(launcherProxy != address(0), "ZERO_LAUNCHER_PROXY");

        bytes memory initializeData = abi.encodeCall(POLSplitterUpgradeable.initialize, (initialOwner, launcherProxy));
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, initializeData));
    }

    function _checkPOLSplitterDeployment(
        address polSplitterProxy,
        address initialOwner,
        address launcherProxy,
        address polendProxy
    ) internal view {
        require(_readAddress(polSplitterProxy, "owner()") == initialOwner, "SPLITTER_OWNER_MISMATCH");
        require(_readAddress(polSplitterProxy, "launcher()") == launcherProxy, "SPLITTER_LAUNCHER_MISMATCH");
        require(_readAddress(polSplitterProxy, "polend()") == polendProxy, "SPLITTER_POLEND_MISMATCH");
    }

    function _checkMemeverseLauncherDeployment(
        IMemeverseLauncher launcher,
        address initialOwner,
        address localEndpoint,
        address polendProxy,
        address polSplitterProxy,
        bool checkFundMetaData
    ) internal view {
        require(MemeverseLauncherUpgradeable(address(launcher)).owner() == initialOwner, "LAUNCHER_OWNER_MISMATCH");
        require(
            MemeverseLauncherUpgradeable(address(launcher)).getLauncherContracts().localLzEndpoint == localEndpoint,
            "LAUNCHER_ENDPOINT_MISMATCH"
        );
        require(MemeverseLauncherUpgradeable(address(launcher)).polend() == polendProxy, "LAUNCHER_POLEND_MISMATCH");
        require(
            MemeverseLauncherUpgradeable(address(launcher)).getLauncherContracts().polSplitter == polSplitterProxy,
            "LAUNCHER_SPLITTER_MISMATCH"
        );

        if (checkFundMetaData) {
            (uint256 uethMinTotalFund, uint256 uethFundBasedAmount) = launcher.fundMetaDatas(UETH);
            (uint256 uusdMinTotalFund, uint256 uusdFundBasedAmount) = launcher.fundMetaDatas(UUSD);
            require(uethMinTotalFund == 1e19 && uethFundBasedAmount == 1000000, "LAUNCHER_UETH_META_MISMATCH");
            require(uusdMinTotalFund == 20000 * 1e18 && uusdFundBasedAmount == 100000, "LAUNCHER_UUSD_META_MISMATCH");
        }
    }

    function _optionalEnvAddress(string memory name) internal view returns (address) {
        if (!vm.envExists(name)) return address(0);
        return vm.envAddress(name);
    }

    /// @dev Runs inside the swaprouter batch, after _deployMemeverseSwapRouterAndWireLauncher: the
    ///      YT Flash Swap Router's immutables (PoolManager / Hook / POLSplitter) are all same-nonce
    ///      CREATE3 artifacts of this batch family — the hook pin is backfilled by the hook batch and
    ///      the splitter pin by the splitter batch, so both are live by the time this runs. The
    ///      contract's own constructor enforces the zero-address guard and the diagonal PoolManager
    ///      invariant (a codeless hook fails closed at its `poolManager()` read; a codeless `manager_`
    ///      or `splitter_` fails closed at its first runtime call).
    function _deployMemeverseYTFlashSwapRouter(uint256 nonce) internal {
        address poolManager = _poolManager();
        address hook = vm.envAddress("MEMEVERSE_UNISWAP_HOOK");
        address splitter = vm.envAddress("POLSPLITTER");
        bytes32 salt = _saltFrom(SALT_MEMEVERSE_YT_FLASH_SWAP_ROUTER, nonce);
        address ytFlashSwapRouter = _deployOnce(
            salt,
            abi.encodePacked(type(MemeverseYTFlashSwapRouter).creationCode, abi.encode(poolManager, hook, splitter))
        );
        console.log("MemeverseYTFlashSwapRouter deployed on %s", ytFlashSwapRouter);
    }

    function _openSupportedUAssetsAfterReadiness(address registrationCenter, address swapRouter, address hook)
        internal
    {
        _requireRegistrationCenterReady(registrationCenter);
        _ensureCanonicalPairReserve();
        _requireDeploymentReady(swapRouter, hook);

        IMemeverseRegistrationCenter(registrationCenter).setSupportedUAsset(UETH, true);
        IMemeverseRegistrationCenter(registrationCenter).setSupportedUAsset(UUSD, true);
    }

    /// @dev The initial UETH/UUSD settlement-dust reserve has no dedicated deploy batch — the
    ///      open phase is its canonical wiring point (mirrors onboardUAsset step 2: the readiness
    ///      gate below reverts UETH/UUSD_RESERVE_NOT_READY until the cap is configured).
    ///      Idempotent: writes only when the current cap is zero, so re-runs and manually
    ///      configured reserves are untouched. UASSET_MAX_SETTLEMENT_DUST_RESERVE overrides the
    ///      default (1e9 — the value the POLend test suites use as the dust cap).
    function _ensureCanonicalPairReserve() internal {
        uint256 cap = vm.envOr("UASSET_MAX_SETTLEMENT_DUST_RESERVE", uint256(1e9));
        require(cap <= type(uint128).max, "MAX_SETTLEMENT_DUST_RESERVE_TOO_BIG");
        (, uint128 uethMax) = _readSettlementDustState(UETH);
        if (uethMax == 0) POLendUpgradeable(POLEND).setMaxSettlementDustReserve(UETH, uint128(cap));
        (, uint128 uusdMax) = _readSettlementDustState(UUSD);
        if (uusdMax == 0) POLendUpgradeable(POLEND).setMaxSettlementDustReserve(UUSD, uint128(cap));
    }

    function openSupportedUAssetsAfterReadiness(address registrationCenter, address swapRouter, address hook)
        public
        broadcaster
    {
        _loadReadinessEnv();
        // _requireDeploymentReady compares the dispatcher's localEndpoint() against
        // endpoints[block.chainid], which is only filled by _chainsInit — the standalone entry must
        // fill it like run() does (readiness env + chain endpoints). Missing chain env vars revert.
        _chainsInit();
        _openSupportedUAssetsAfterReadiness(registrationCenter, swapRouter, hook);
    }

    /// @notice One-call onboarding of a new uAsset across the four registration surfaces: launcher
    ///      fund metadata, POLendUpgradeable settlement-dust reserve, optional GenesisCredit, and the
    ///      RegistrationCenter whitelist. Generalizes the canonical UETH/UUSD readiness gates
    ///      (_requireFundMetaDataReady / _requireReserveReady) to an arbitrary uAsset so a
    ///      forgotten surface fails here at onboarding time instead of in a user-facing
    ///      registerMemeverse revert. Runs the swap-readiness gate before any onboarding writes so a
    ///      new uAsset cannot be onboarded while swaps are inoperable.
    /// @dev Fail-closed ordering: the whitelist is written LAST as the completion marker, so no
    ///      registration for this uAsset can be accepted before every other surface is in place.
    ///      Each step reads its surface back and asserts readiness before moving on; the call is
    ///      owner-only via the broadcaster modifier, so a mid-way failure leaves the uAsset fully
    ///      unregistered (whitelist never set). Standalone runs must provide every env var
    ///      hard-loaded by `_loadReadinessEnv` (the single authority for the standalone readiness
    ///      surface), plus the onboard-specific MEMEVERSE_REGISTRATION_CENTER and, when withCredit
    ///      is true, CREDIT_FACTORY_PROXY (optional otherwise). Standalone runs load
    ///      MEMEVERSE_SWAP_ROUTER/MEMEVERSE_UNISWAP_HOOK via `_loadReadinessEnv` and fail closed in
    ///      `_requireSwapReady` if absent. All envs hard-loaded by
    ///      _loadReadinessEnv are required on every standalone entry that calls it (including
    ///      onboardUAsset), regardless of whether that entry's own checks consume them.
    /// @param registrationCenter RegistrationCenter holding the whitelist (completion marker).
    /// @param uAsset The new uAsset to onboard (cannot be zero).
    /// @param minTotalFund Launcher minimum total fund for the uAsset.
    /// @param fundBasedAmount Launcher fund-based amount for the uAsset.
    /// @param maxReserve POLendUpgradeable settlement-dust max reserve cap for the uAsset.
    /// @param withCredit Whether to deploy a GenesisCredit for the credit path.
    /// @param creditName GenesisCredit name (ignored unless withCredit).
    /// @param creditSymbol GenesisCredit symbol (ignored unless withCredit).
    /// @param creditDelegate GenesisCredit delegate (ignored unless withCredit; must be non-zero).
    function onboardUAsset(
        address registrationCenter,
        address uAsset,
        uint256 minTotalFund,
        uint256 fundBasedAmount,
        uint128 maxReserve,
        bool withCredit,
        string calldata creditName,
        string calldata creditSymbol,
        address creditDelegate
    ) public broadcaster {
        _loadReadinessEnv();
        require(deployer == owner, "SIGNER_NOT_OWNER");
        require(uAsset != address(0), "ZERO_UASSET");
        require(registrationCenter != address(0), "ZERO_REGISTRATION_CENTER");
        _requireRegistrationCenterReady(registrationCenter);
        // _loadScriptEnv hard-requires this var, so the canonical pin cannot be skipped.
        address canonicalCenter = vm.envAddress("MEMEVERSE_REGISTRATION_CENTER");
        require(registrationCenter == canonicalCenter, "REGISTRATION_CENTER_MISMATCH");
        require(_readAddress(MEMEVERSE_LAUNCHER, "owner()") == owner, "LAUNCHER_OWNER_NOT_READY");
        // The whitelist must not open while the router/hook/facets/lens/pool managers or the
        // Referral Registry binding are not ready (same gate as the open path), so a new uAsset
        // cannot be onboarded into a swap-revoking or inoperable system.
        _requireSwapReady(MEMEVERSE_SWAP_ROUTER, MEMEVERSE_UNISWAP_HOOK);
        // Bind the POLEND env pin to the launcher's wired POLend before any onboarding writes:
        // step 2 and the step-3 sink registration act on the pin, so a stale pin would write a
        // reserve cap and sink privilege into a contract the launcher never routes to.
        require(_readAddress(MEMEVERSE_LAUNCHER, "polend()") == POLEND, "LAUNCHER_POLEND_NOT_READY");
        require(_readAddress(POLEND, "launcher()") == MEMEVERSE_LAUNCHER, "POLEND_LAUNCHER_NOT_READY");

        // 1) Launcher fund metadata — registration reverts ZeroInput until this is set.
        IMemeverseLauncher(MEMEVERSE_LAUNCHER).setFundMetaData(uAsset, minTotalFund, fundBasedAmount);
        _requireFundMetaDataReady(uAsset, "FUND_METADATA_NOT_READY");

        // 2) POLendUpgradeable settlement-dust reserve — registerLendMarket reverts InvalidConfig (same
        //    registration tx, after token deploy) until this is set.
        POLendUpgradeable(POLEND).setMaxSettlementDustReserve(uAsset, maxReserve);
        _requireReserveReady(uAsset, "RESERVE_NOT_READY");

        // 3) Optional GenesisCredit for the credit path (deployCredit is owner-only; per-uAsset
        //    CREATE3 salt makes repeat deploys revert, so only deploy when absent).
        if (withCredit) {
            require(creditDelegate != address(0), "ZERO_CREDIT_DELEGATE");
            address creditFactory =
                CREDIT_FACTORY != address(0) ? CREDIT_FACTORY : vm.envOr("CREDIT_FACTORY_PROXY", address(0));
            require(_readAddress(creditFactory, "owner()") == owner, "CREDIT_FACTORY_OWNER_NOT_READY");
            require(_readAddress(POLEND, "creditFactory()") == creditFactory, "POLEND_CREDIT_FACTORY_NOT_READY");
            if (_readCreditOf(creditFactory, uAsset) == address(0)) {
                GenesisCreditRegistry(creditFactory).deployCredit(uAsset, creditName, creditSymbol, creditDelegate);
            }
            address credit = _readCreditOf(creditFactory, uAsset);
            require(credit != address(0), "CREDIT_NOT_READY");
            // Register POLend as the credit sink before the whitelist opens: minting is impossible
            // until a sink exists, and user-to-user moves require a sink on either side. Skipped
            // when already registered so a manually registered credit (owner != script owner) can
            // still complete onboarding on re-run; the owner readback stays fail-closed otherwise.
            if (!IGenesisCredit(credit).isCreditSink(POLEND)) {
                require(_readAddress(credit, "owner()") == owner, "CREDIT_SINK_OWNER_NOT_READY");
                IGenesisCredit(credit).setCreditSink(POLEND, true);
            }
            require(IGenesisCredit(credit).isCreditSink(POLEND), "CREDIT_SINK_NOT_READY");
        }

        // 4) RegistrationCenter whitelist LAST — completion marker; every surface above must
        //    already be in place before registrations for this uAsset can be accepted.
        IMemeverseRegistrationCenter(registrationCenter).setSupportedUAsset(uAsset, true);
        require(_readSupportedUAsset(registrationCenter, uAsset), "SUPPORTED_UASSET_NOT_READY");
    }

    /// @notice Read-only per-chain registration readiness gate, runnable standalone on ANY fan-out
    ///         target chain — including remote chains where the registration-center-based entries
    ///         (`openSupportedUAssetsAfterReadiness` / `onboardUAsset`) cannot run, because the center
    ///         contract only exists on the center chain.
    /// @dev Asserts, on THIS chain's own contracts, that the union of the canonical UETH/UUSD pair and
    ///      `uAssets` has a non-zero settlement-dust reserve cap (POLendUpgradeable refuses market
    ///      registration until the cap is configured) and usable launcher fund metadata; that the
    ///      endpoint registry's chain pairs match this run's pins; that the five implementation
    ///      pointers baked into MemeverseProxyDeployer's constructor carry code and match this run's
    ///      env pins; that the launcher's full wiring identity (registrar, proxyDeployer,
    ///      yieldDispatcher, polend, polSplitter, lzEndpointRegistry) matches this run's env pins via
    ///      the shared `_requireLauncherWiringReady` helper — the launcher resolves registration ACL,
    ///      clone derivation, dst eids and POLend routing through its own baked pointers, never
    ///      through the env pins. The shared helpers (`_requireRegistryPairsReady`,
    ///      `_requireBakedImplementationPointersReady`, `_requireCanonicalPairReady`,
    ///      `_requireLauncherWiringReady`) mirror their `_requireDeploymentReady` counterparts; the
    ///      per-chain gate additionally retains the registrar presence check
    ///      (`REGISTRAR_CODE_NOT_READY`). Deployment-gate-only probes not run per-chain include
    ///      staker/dispatcher `localEndpoint()` readbacks, launcher `owner()` readback,
    ///      interoperation `LZ_ENDPOINT_REGISTRY()` readback, registrar/proxyDeployer/yieldDispatcher
    ///      launcher back-references, POLEND/POLSPLITTER back-references, endpoint-capability probes,
    ///      and swap readiness.
    ///      Ordering contract: every remote fan-out target
    ///      chain must pass this gate before the supported-uAsset whitelist opens at the center.
    ///      Read-only — no broadcast, no state writes; loads env via `_loadReadinessEnv` and the
    ///      chain list via `_chainsInit`, so a standalone run must provide every required readiness
    ///      env.
    function checkPerChainRegistrationReadiness(address[] calldata uAssets) public {
        _loadReadinessEnv();
        _chainsInit();
        _checkPerChainRegistrationReadiness(uAssets);
    }

    /// @dev Gate body behind `checkPerChainRegistrationReadiness` (the public entry loads the env
    ///      and chain pins first). Asserts the per-chain registration surface — the union of the
    ///      canonical UETH/UUSD pair and `uAssets` must have a configured settlement-dust reserve
    ///      cap and usable launcher fund metadata, and — when a credit factory pin is configured
    ///      in this scope and a credit is deployed for the uAsset — a registered POLend credit
    ///      sink (`_requireCreditSinkReady`) — plus the deployment-shared probes this chain's
    ///      own contracts must still satisfy: registry chain-pair content, the deployer's five
    ///      baked implementation pointers (code + identity against this run's pins), the launcher's
    ///      full wiring identity (the six registrar/proxyDeployer/yieldDispatcher/polend/polSplitter/
    ///      lzEndpointRegistry readbacks of the shared `_requireLauncherWiringReady` helper, same
    ///      pointers and error strings as `_requireDeploymentReady`). The shared helpers
    ///      (`_requireRegistryPairsReady`, `_requireBakedImplementationPointersReady`,
    ///      `_requireCanonicalPairReady`, `_requireLauncherWiringReady`) mirror their
    ///      `_requireDeploymentReady` counterparts; this per-chain gate additionally retains the
    ///      registrar presence check (`REGISTRAR_CODE_NOT_READY`). Deployment-gate-only probes not
    ///      run per-chain include staker/dispatcher `localEndpoint()` readbacks, launcher `owner()`
    ///      readback, interoperation `LZ_ENDPOINT_REGISTRY()` readback,
    ///      registrar/proxyDeployer/yieldDispatcher launcher back-references, POLEND/POLSPLITTER
    ///      back-references, endpoint-capability probes, and swap readiness.
    function _checkPerChainRegistrationReadiness(address[] calldata uAssets) internal view {
        // Registrar code check (retained only on this per-chain gate): the registrar is a payable
        // registration entrypoint (`MemeverseRegistrarOmnichainUpgradeable.registerAtCenter`) and the
        // launcher consumes the registrar address as the registration ACL. This per-chain path has no
        // later registrar staticcall readback, so a codeless registrar shared by launcher wiring and
        // the env pin would pass all equality probes; direct payable registration against that codeless
        // address would then succeed silently with no registration and stranded msg.value. The
        // deployment gate omits a duplicate presence check because its later registrar
        // `MEMEVERSE_LAUNCHER()` readback fails closed on codeless code.
        _requireContractCode(MEMEVERSE_REGISTRAR, "REGISTRAR_CODE_NOT_READY");
        _requireRegistryPairsReady();
        // Same five baked-pointer readbacks as _requireDeploymentReady: a codeless or drifted
        // pointer must block this chain's registration gate too, not only the deployment gate.
        _requireBakedImplementationPointersReady();
        _requireCanonicalPairReady();
        IMemeverseLauncher.LauncherContracts memory launcherContracts =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getLauncherContracts();
        _requireLauncherWiringReady(launcherContracts);
        // Credit-sink probes (canonical pair here, listed uAssets in the loop below): the factory
        // is resolved from POLendUpgradeable's own pointer (the registry runtime resolution uses)
        // and any configured env pin must agree with it; probing a stale or absent pin could
        // report green while the real registry maps a credit with no POLend sink.
        address creditFactory = _readCreditFactory();
        if (creditFactory != address(0)) {
            _requireCreditSinkReady(creditFactory, UETH);
            _requireCreditSinkReady(creditFactory, UUSD);
        }
        for (uint256 i = 0; i < uAssets.length; ++i) {
            address uAsset = uAssets[i];
            require(uAsset != address(0), "ZERO_UASSET");
            _requireReserveReady(uAsset, "RESERVE_NOT_READY");
            _requireFundMetaDataReady(uAsset, "FUND_METADATA_NOT_READY");
            if (creditFactory != address(0)) {
                _requireCreditSinkReady(creditFactory, uAsset);
            }
        }
    }

    /// @dev Resolves the credit factory from POLendUpgradeable's own `creditFactory()` pointer —
    ///      the source runtime resolution actually uses — and requires any configured env pin to
    ///      agree with it. A stale or absent environment pin would otherwise make the sink probes
    ///      inspect the wrong registry and report green while the real credit has no POLend sink.
    function _readCreditFactory() internal view returns (address creditFactory) {
        creditFactory = _readAddress(POLEND, "creditFactory()");
        require(CREDIT_FACTORY == address(0) || CREDIT_FACTORY == creditFactory, "POLEND_CREDIT_FACTORY_NOT_READY");
    }

    /// @dev Credit-sink probe shared by the readiness gates: when a credit is deployed for
    ///      `uAsset` on the factory resolved via `_readCreditFactory`, the POLEND pin must be a
    ///      registered credit sink, otherwise credit minting and bridging for that uAsset revert
    ///      at runtime (onboarding registers the sink; see onboardUAsset step 3). Skipped when no
    ///      credit is deployed (credit path is optional pre-onboard); callers skip it entirely when
    ///      POLendUpgradeable reports no credit factory (zero pointer).
    function _requireCreditSinkReady(address creditFactory, address uAsset) internal view {
        address credit = _readCreditOf(creditFactory, uAsset);
        if (credit != address(0)) {
            require(IGenesisCredit(credit).isCreditSink(POLEND), "CREDIT_SINK_NOT_READY");
        }
    }

    /// @dev Registration-center readiness gate: the center's DAY() must equal the network's expected
    ///      registration day (`expectedRegistrationDay`, loaded from EXPECTED_DAY env), and its
    ///      lzEndpointRegistry() storage pointer must match the script pin — the center consumes that
    ///      pointer in quoteSend/registration to resolve omnichain eids, and there is no setter, so a
    ///      mismatch is only fixable by deploying a fresh proxy. A codeless center fails closed at the
    ///      direct DAY() call. Read lzEndpointRegistry via _readAddress because the interface only
    ///      declares DAY() (the selector now matches the center's explicit view getter). After that
    ///      registry equality check, a direct functional probe (`_readLzEndpointIdOfChain`) proves the
    ///      pinned registry is callable: codeless, reverting, or missing-selector registries fail
    ///      closed with the existing `REGISTRY_PROBE_CALL_FAILED` error string (no code-length precheck,
    ///      no new error). The probe therefore runs before `_ensureCanonicalPairReserve()` writes on the
    ///      open path and before any onboarding writes in `onboardUAsset`.
    function _requireRegistrationCenterReady(address registrationCenter) internal view {
        require(
            IMemeverseRegistrationCenter(registrationCenter).DAY() == expectedRegistrationDay,
            "REGISTRATION_DAY_NOT_READY"
        );
        require(
            _readAddress(registrationCenter, "lzEndpointRegistry()") == LZ_ENDPOINT_REGISTRY,
            "REGISTRATION_CENTER_REGISTRY_NOT_READY"
        );
        _readLzEndpointIdOfChain(uint32(block.chainid));
    }

    function _requireDeploymentReady(address swapRouter, address hook) internal view {
        require(
            _readAddress(OMNICHAIN_MEMECOIN_STAKER, "localEndpoint()") == endpoints[uint32(block.chainid)],
            "STAKER_ENDPOINT_NOT_READY"
        );
        require(
            _readAddress(MEMEVERSE_YIELD_DISPATCHER, "localEndpoint()") == endpoints[uint32(block.chainid)],
            "YIELD_DISPATCHER_ENDPOINT_NOT_READY"
        );
        // Endpoint capability check: the whole omnichain stack (OFT sendCompose/lzCompose, both
        // composers verifySettle composeQueue read) assumes endpoints[chainid] is a LayerZero
        // EndpointV2 exposing the MessagingComposer surface. The identity readbacks above cannot
        // catch a wrong env value — deploy functions bake the same endpoints[chainid] into the
        // constructor args, so both sides agree on a wrong address. Probe the surface directly;
        // a codeless endpoint fails closed on the probe's empty return.
        address localEndpoint = endpoints[uint32(block.chainid)];
        _requireComposeQueueReadable(localEndpoint, "ENDPOINT_COMPOSE_QUEUE_NOT_READY");

        require(_readAddress(MEMEVERSE_LAUNCHER, "owner()") == owner, "LAUNCHER_OWNER_NOT_READY");
        // Production exposes launcher wiring through the aggregate getter, not individual public getters.
        IMemeverseLauncher.LauncherContracts memory launcherContracts =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getLauncherContracts();
        _requireLauncherWiringReady(launcherContracts);
        // Same identity readback for the interoperation's own immutable: gov-chain sends resolve dst
        // eids through it, and like every constructor-baked pointer a mismatch is redeploy-only.
        require(
            _readAddress(MEMEVERSE_OMNICHAIN_INTEROPERATION, "LZ_ENDPOINT_REGISTRY()") == LZ_ENDPOINT_REGISTRY,
            "INTEROPERATION_REGISTRY_NOT_READY"
        );
        _requireRegistryPairsReady();
        require(
            _readAddress(MEMEVERSE_REGISTRAR, "MEMEVERSE_LAUNCHER()") == MEMEVERSE_LAUNCHER,
            "REGISTRAR_LAUNCHER_NOT_READY"
        );
        require(
            _readAddress(MEMEVERSE_PROXY_DEPLOYER, "memeverseLauncher()") == MEMEVERSE_LAUNCHER,
            "PROXY_DEPLOYER_LAUNCHER_NOT_READY"
        );
        // Implementation-pointer probes: rationale and epistemic limits live on the shared helper,
        // which both gate families call so the probe set cannot fork between chain classes.
        _requireBakedImplementationPointersReady();
        require(
            _readAddress(MEMEVERSE_YIELD_DISPATCHER, "memeverseLauncher()") == MEMEVERSE_LAUNCHER,
            "YIELD_DISPATCHER_LAUNCHER_NOT_READY"
        );
        require(_readAddress(POLEND, "launcher()") == MEMEVERSE_LAUNCHER, "POLEND_LAUNCHER_NOT_READY");
        require(_readAddress(POLEND, "splitter()") == POLSPLITTER, "POLEND_SPLITTER_NOT_READY");
        require(_readAddress(POLSPLITTER, "launcher()") == MEMEVERSE_LAUNCHER, "POLSPLITTER_LAUNCHER_NOT_READY");
        require(_readPolSplitterPolend() == POLEND, "POLSPLITTER_POLEND_NOT_READY");

        _requireCanonicalPairReady();
        // Canonical credit-sink probe: a deployed UETH/UUSD credit whose POLend sink is missing
        // would let the whitelist open while every credit path reverts. The factory is read from
        // POLendUpgradeable itself (and any configured env pin must agree with it).
        address creditFactory = _readCreditFactory();
        if (creditFactory != address(0)) {
            _requireCreditSinkReady(creditFactory, UETH);
            _requireCreditSinkReady(creditFactory, UUSD);
        }
        _requireSwapReady(swapRouter, hook);
    }

    /// @dev Registry content probe shared by `_requireDeploymentReady` and
    ///      `checkPerChainRegistrationReadiness`: pins not just WHICH registry every consumer points
    ///      at but WHAT it maps — every dst-eid resolution goes through lzEndpointIdOfChain, so pairs
    ///      that drifted from this run's endpointIds silently misroute all omnichain sends. Also
    ///      anchors the local chain's slice against the endpoint's own eid() (the one chain with
    ///      in-place ground truth).
    function _requireRegistryPairsReady() internal view {
        // Epistemic limit: inside a single run() the probe is tautological (deploy writes the
        // registry pairs from the same env endpointIds came from); its value is the other paths — a
        // standalone readiness run whose EID env forked from the deploying session, the pin pointing
        // at a stale pre-nonce-bump registry instance, or an owner setLzEndpointIds re-point between
        // deploy and this gate. Post-open re-pointing is beyond the reach of any gate and stays an
        // operational invariant.
        uint256 chainCount = omnichainIds.length;
        for (uint32 i = 0; i < chainCount; i++) {
            uint32 chainId = omnichainIds[i];
            require(_readLzEndpointIdOfChain(chainId) == endpointIds[chainId], "REGISTRY_PAIR_NOT_READY");
        }
        // Env-independent local anchor: the local slice of the registry is compared against the
        // endpoint's own eid() read back on-chain — the one chain with in-place ground truth. This
        // kills the "registry and env share the same wrong value" blind spot for the local chain;
        // remote chains have no readable ground truth here, so their slice stays env-compared above.
        require(
            _readLzEndpointIdOfChain(uint32(block.chainid)) == _readUint32(endpoints[uint32(block.chainid)], "eid()"),
            "REGISTRY_LOCAL_EID_NOT_READY"
        );
    }

    /// @dev Canonical UETH/UUSD readiness shared by `_requireDeploymentReady` and
    ///      `checkPerChainRegistrationReadiness`: both entry families assert the same canonical-pair
    ///      reserve + fund-metadata semantics, so the gate cannot fork between chain classes.
    function _requireCanonicalPairReady() internal view {
        _requireReserveReady(UETH, "UETH_RESERVE_NOT_READY");
        _requireReserveReady(UUSD, "UUSD_RESERVE_NOT_READY");
        _requireFundMetaDataReady(UETH, "UETH_FUND_METADATA_NOT_READY");
        _requireFundMetaDataReady(UUSD, "UUSD_FUND_METADATA_NOT_READY");
    }

    /// @dev Five implementation-pointer readbacks shared by `_requireDeploymentReady` and
    ///      `checkPerChainRegistrationReadiness`: the pins are burned into the deployer's
    ///      constructor and cloned into every per-verse token, so a bad pointer cannot be
    ///      remediated at runtime and both gate families must probe the same pointers with the same
    ///      getters, pins, and error strings — a sixth pointer or renamed family becomes a
    ///      single-point edit here instead of two synchronized copies. Epistemic limit: inside a
    ///      single run() the identity readbacks are tautological (the constructor args and this
    ///      gate read the same env); their value is the other paths — a standalone readiness run
    ///      whose env drifted from the deploying session, or a pin pointing at a stale
    ///      pre-nonce-bump artifact. The code checks are not tautological: they catch a codeless
    ///      pin in any session. Each pointer runs the shared readback protocol in
    ///      `_requireBakedImplementationPointer`, in the deployer's constructor-arg order.
    function _requireBakedImplementationPointersReady() internal view {
        _requireBakedImplementationPointer(
            MEMEVERSE_PROXY_DEPLOYER,
            "memecoinImplementation()",
            MEMECOIN_IMPLEMENTATION,
            "MEMECOIN_IMPLEMENTATION_CODE_NOT_READY",
            "PROXY_DEPLOYER_MEMECOIN_IMPLEMENTATION_NOT_READY"
        );
        _requireBakedImplementationPointer(
            MEMEVERSE_PROXY_DEPLOYER,
            "polImplementation()",
            POL_IMPLEMENTATION,
            "POL_IMPLEMENTATION_CODE_NOT_READY",
            "PROXY_DEPLOYER_POL_IMPLEMENTATION_NOT_READY"
        );
        _requireBakedImplementationPointer(
            MEMEVERSE_PROXY_DEPLOYER,
            "vaultImplementation()",
            MEMECOIN_VAULT_IMPLEMENTATION,
            "VAULT_IMPLEMENTATION_CODE_NOT_READY",
            "PROXY_DEPLOYER_VAULT_IMPLEMENTATION_NOT_READY"
        );
        _requireBakedImplementationPointer(
            MEMEVERSE_PROXY_DEPLOYER,
            "governorImplementation()",
            MEMECOIN_GOVERNOR_IMPLEMENTATION,
            "GOVERNOR_IMPLEMENTATION_CODE_NOT_READY",
            "PROXY_DEPLOYER_GOVERNOR_IMPLEMENTATION_NOT_READY"
        );
        _requireBakedImplementationPointer(
            MEMEVERSE_PROXY_DEPLOYER,
            "incentivizerImplementation()",
            CYCLE_INCENTIVIZER_IMPLEMENTATION,
            "INCENTIVIZER_IMPLEMENTATION_CODE_NOT_READY",
            "PROXY_DEPLOYER_INCENTIVIZER_IMPLEMENTATION_NOT_READY"
        );
    }

    /// @dev Launcher wiring identity readbacks shared by `_requireDeploymentReady` and
    ///      `checkPerChainRegistrationReadiness`: five pointers come from the getLauncherContracts()
    ///      typed decode; polend is the one retained direct getter (it is not part of LauncherContracts).
    ///      Every pointer is consumed on its chain by the registration path (registrar ACL, polend's
    ///      registerLendMarket) or by launch-lifecycle wiring (clone derivation, post-Locked fee
    ///      distribution, launch setup, dst-eid resolution), so a launcher/pin cross-session drift must
    ///      fail closed here instead of misrouting live flows.
    function _requireLauncherWiringReady(IMemeverseLauncher.LauncherContracts memory launcherContracts) internal view {
        require(launcherContracts.memeverseRegistrar == MEMEVERSE_REGISTRAR, "LAUNCHER_REGISTRAR_NOT_READY");
        require(
            launcherContracts.memeverseProxyDeployer == MEMEVERSE_PROXY_DEPLOYER, "LAUNCHER_PROXY_DEPLOYER_NOT_READY"
        );
        require(launcherContracts.yieldDispatcher == MEMEVERSE_YIELD_DISPATCHER, "LAUNCHER_YIELD_DISPATCHER_NOT_READY");
        require(_readAddress(MEMEVERSE_LAUNCHER, "polend()") == POLEND, "LAUNCHER_POLEND_NOT_READY");
        require(launcherContracts.polSplitter == POLSPLITTER, "LAUNCHER_POLSPLITTER_NOT_READY");
        // The registry pointer is initialize-only on the launcher (setter removed), so a mismatch with
        // the script pin cannot be remediated in place — readiness must block (redeploy is the only fix).
        require(launcherContracts.lzEndpointRegistry == LZ_ENDPOINT_REGISTRY, "LAUNCHER_REGISTRY_NOT_READY");
    }

    function _requireSwapReady(address swapRouter, address hook) internal view {
        // Direct `_readAddress` getter probes below fail closed for codeless router/hook/facet/lens
        // targets (empty return); PoolManager and Permit2 are not validated by readiness.
        require(_hookFlags(hook) == MEMEVERSE_HOOK_FLAGS, "HOOK_FLAGS_NOT_READY");

        IMemeverseLauncher.LauncherContracts memory launcherContracts =
            IMemeverseLauncher(MEMEVERSE_LAUNCHER).getLauncherContracts();
        require(launcherContracts.memeverseSwapRouter == swapRouter, "LAUNCHER_ROUTER_NOT_READY");
        require(launcherContracts.memeverseUniswapHook == hook, "LAUNCHER_HOOK_NOT_READY");
        require(_readAddress(swapRouter, "hook()") == hook, "ROUTER_HOOK_NOT_READY");
        require(_readAddress(hook, "launcher()") == MEMEVERSE_LAUNCHER, "HOOK_LAUNCHER_NOT_READY");
        require(_readAddress(hook, "poolInitializer()") == swapRouter, "HOOK_POOL_INITIALIZER_NOT_READY");

        // Router and Hook each bind an immutable PoolManager at construction. The Router unlocks/initializes
        // on its own PoolManager, which then calls back into the Hook; the Hook's onlyPoolManager guard
        // compares msg.sender against the Hook's PoolManager. If the two differ, every swap and pool
        // initialization reverts with NotPoolManager, so the system must not open until they match.
        // (mirrors hook.initialize _requireFacetPoolManager, extended to the router<->hook diagonal).
        address hookPoolManager = _readAddress(hook, "poolManager()");
        address routerPoolManager = _readAddress(swapRouter, "poolManager()");
        require(routerPoolManager == hookPoolManager, "ROUTER_POOL_MANAGER_NOT_READY");

        // Diamond facets must share the hook's PoolManager (mirrors hook.initialize _requireFacetPoolManager);
        // each facet's poolManager() getter probe below fails closed for a codeless facet.
        address swapFacet = _readAddress(hook, "swapFacet()");
        address dynamicFeeFacet = _readAddress(hook, "dynamicFeeFacet()");
        address settlementFacet = _readAddress(hook, "settlementFacet()");
        require(_readAddress(swapFacet, "poolManager()") == hookPoolManager, "SWAP_FACET_POOL_MANAGER_NOT_READY");
        require(
            _readAddress(dynamicFeeFacet, "poolManager()") == hookPoolManager,
            "DYNAMIC_FEE_FACET_POOL_MANAGER_NOT_READY"
        );
        require(
            _readAddress(settlementFacet, "poolManager()") == hookPoolManager, "SETTLEMENT_FACET_POOL_MANAGER_NOT_READY"
        );
        // Facets deploy under distinct CREATE3 salts, so equal addresses would already fail the atomic
        // deploy. This mirrors that invariant so a future initialize/deploy registering a duplicate
        // facet is caught before the system opens (defense-in-depth, not a runtime check).
        require(
            swapFacet != dynamicFeeFacet && swapFacet != settlementFacet && dynamicFeeFacet != settlementFacet,
            "FACETS_NOT_DISTINCT"
        );

        // HookLens probe must read from the same PoolManager as the Router; a codeless lens fails
        // closed at the probe.
        address lens = _readAddress(swapRouter, "hookLens()");
        require(_readAddress(lens, "poolManager()") == routerPoolManager, "LENS_POOL_MANAGER_NOT_READY");

        // Referral binding: every public swap asks the Registry at the principal's first swap
        // (onFirstSwap is onlyHook). The hook's Registry pointer must be bound back to this hook;
        // otherwise setHook has not run and every public swap would revert NotHook, so the system
        // must not open. A codeless Registry fails closed at the `hook()` probe below.
        address referralRegistry = _readAddress(hook, "referralRegistry()");
        require(_readAddress(referralRegistry, "hook()") == hook, "REFERRAL_REGISTRY_HOOK_NOT_READY");
    }

    function _hookFlags(address hook) internal pure returns (uint160) {
        return uint160(hook) & UNISWAP_V4_HOOK_FLAG_MASK;
    }

    function _requireReserveReady(address uAsset, string memory errorMessage) internal view {
        (, uint128 maxReserve) = _readSettlementDustState(uAsset);
        // POLendUpgradeable refuses market registration until this cap is configured.
        require(maxReserve > 0, errorMessage);
    }

    function _requireFundMetaDataReady(address uAsset, string memory errorMessage) internal view {
        (uint256 minTotalFund, uint256 fundBasedAmount) = _readFundMetaData(uAsset);
        // Registration must stay closed until launcher funding thresholds are usable.
        require(minTotalFund > 0 && fundBasedAmount > 0, errorMessage);
        // Derived virtual buffer must be non-zero, mirroring setFundMetaData's guard: a zero V would
        // make MemecoinYieldVault.initialize revert and DoS governance-chain deploy.
        require(minTotalFund * fundBasedAmount * 7 / 1000 > 0, errorMessage);
    }

    function _requireContractCode(address target, string memory errorMessage) internal view {
        require(target.code.length > 0, errorMessage);
    }

    /// @dev Shared readback protocol for the five implementation pointers MemeverseProxyDeployer
    ///      bakes as constructor immutables (and clones into every per-verse token): staticcall the
    ///      getter, require code at the readback, then require identity with the env pin. One call
    ///      per pointer, in the deployer's constructor-arg order, so all five follow the same
    ///      ordering and revert behavior.
    function _requireBakedImplementationPointer(
        address proxyDeployer,
        string memory getter,
        address pin,
        string memory codeError,
        string memory identityError
    ) internal view {
        address implementation = _readAddress(proxyDeployer, getter);
        _requireContractCode(implementation, codeError);
        require(implementation == pin, identityError);
    }

    /// @dev Staticcall probe that the endpoint exposes a surface matching the MessagingComposer
    ///      composeQueue getter (the surface verifySettle and both composers lzCompose/OFT
    ///      sendCompose depend on). Placeholder args are fine: any (from, to, guid, index) key reads
    ///      back a 32-byte word (bytes32(0) for unset keys), so success && data.length >= 32 implies
    ///      a compatible getter surface exists on the target.
    function _requireComposeQueueReadable(address endpoint, string memory errorMessage) internal view {
        (bool success, bytes memory data) = endpoint.staticcall(
            abi.encodeWithSignature(
                "composeQueue(address,address,bytes32,uint16)", address(1), address(1), bytes32(0), uint16(0)
            )
        );
        require(success && data.length >= 32, errorMessage);
    }

    function _readAddress(address target, string memory signature) internal view returns (address value) {
        (bool success, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature));
        require(success && data.length >= 32, "STATICCALL_ADDRESS_FAILED");
        value = abi.decode(data, (address));
    }

    function _readPolSplitterPolend() internal view returns (address value) {
        return _readAddress(POLSPLITTER, "polend()");
    }

    function _readSettlementDustState(address uAsset) internal view returns (uint128 reserve, uint128 maxReserve) {
        (bool success, bytes memory data) =
            POLEND.staticcall(abi.encodeWithSignature("settlementDustStates(address)", uAsset));
        require(success && data.length >= 64, "SETTLEMENT_DUST_STATE_NOT_READY");
        return abi.decode(data, (uint128, uint128));
    }

    function _readFundMetaData(address uAsset) internal view returns (uint256 minTotalFund, uint256 fundBasedAmount) {
        (bool success, bytes memory data) =
            MEMEVERSE_LAUNCHER.staticcall(abi.encodeWithSignature("fundMetaDatas(address)", uAsset));
        require(success && data.length >= 64, "FUND_METADATA_NOT_READY");
        return abi.decode(data, (uint256, uint256));
    }

    function _readSupportedUAsset(address registrationCenter, address uAsset) internal view returns (bool supported) {
        (bool success, bytes memory data) =
            registrationCenter.staticcall(abi.encodeWithSignature("supportedUAssets(address)", uAsset));
        require(success && data.length >= 32, "SUPPORTED_UASSET_NOT_READY");
        supported = abi.decode(data, (bool));
    }

    function _readCreditOf(address creditFactory, address uAsset) internal view returns (address credit) {
        (bool success, bytes memory data) =
            creditFactory.staticcall(abi.encodeWithSignature("creditOf(address)", uAsset));
        require(success && data.length >= 32, "CREDIT_OF_NOT_READY");
        credit = abi.decode(data, (address));
    }

    function _deployYieldDispatcher(uint256 nonce) internal {
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        require(MEMEVERSE_LAUNCHER != address(0), "ZERO_MEMEVERSE_LAUNCHER");
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");
        require(PROTOCOL_TREASURY != address(0), "ZERO_PROTOCOL_TREASURY");

        // Parameterless implementation constructor (bare creationCode); all bindings go through
        // initialize below. Deploy mechanics and address stability live in _deployUupsProxyViaCreate3.
        bytes memory initializeData = abi.encodeCall(
            YieldDispatcherUpgradeable.initialize, (owner, localEndpoint, MEMEVERSE_LAUNCHER, PROTOCOL_TREASURY)
        );

        address memeverseOFTDispatcher = _deployUupsProxyViaCreate3(
            nonce,
            SALT_YIELD_DISPATCHER_IMPLEMENTATION,
            type(YieldDispatcherUpgradeable).creationCode,
            SALT_YIELD_DISPATCHER,
            initializeData,
            "YIELD_DISPATCHER_PROXY_MISMATCH"
        );
        // Same family contract as the registry/proxyDeployer deploy gates: the launcher's wiring and
        // the readiness gates consume this env pin, so an actual deploy diverging from it means the
        // env was not pre-filled for the current nonce — the fresh deploy would be orphaned while the
        // launcher wires itself to the stale env address. Fail fast in simulation before broadcast;
        // pre-fill via _getDeployedYieldDispatcher(nonce).
        require(memeverseOFTDispatcher == MEMEVERSE_YIELD_DISPATCHER, "YIELD_DISPATCHER_DEPLOY_MISMATCH");

        console.log("YieldDispatcherUpgradeable deployed on %s", memeverseOFTDispatcher);
    }

    function _deployMemeverseOmnichainInteroperation(uint256 nonce) internal {
        require(OMNICHAIN_MEMECOIN_STAKER != address(0), "ZERO_OMNICHAIN_MEMECOIN_STAKER");
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");
        bytes memory creationCode = abi.encodePacked(
            type(MemeverseOmnichainInteroperation).creationCode,
            abi.encode(
                owner,
                LZ_ENDPOINT_REGISTRY,
                MEMEVERSE_LAUNCHER,
                OMNICHAIN_MEMECOIN_STAKER,
                STAKING_LZ_RECEIVE_GAS_LIMIT,
                STAKING_LZ_COMPOSE_GAS_LIMIT,
                STAKING_DELEGATION_COMPOSE_GAS_LIMIT
            )
        );

        bytes32 salt = _saltFrom(SALT_MEMEVERSE_OMNICHAIN_INTEROPERATION, nonce);
        address interoperation = _deployOnce(salt, creationCode);

        // Cache the artifact so a same-run readiness gate (_requireDeploymentReady) reads the real
        // address instead of requiring the env pre-fill (mirrors the LAUNCHER/POLEND/POLSPLITTER
        // write-backs; standalone readiness runs load it from env via _loadReadinessEnv).
        MEMEVERSE_OMNICHAIN_INTEROPERATION = interoperation;
        console.log("MemeverseOmnichainInteroperation deployed on %s", interoperation);
    }

    function _deployOmnichainMemecoinStaker(uint256 nonce) internal {
        address localEndpoint = endpoints[uint32(block.chainid)];
        require(localEndpoint != address(0), "ZERO_LOCAL_ENDPOINT");
        require(OUTRUN_DEPLOYER != address(0), "ZERO_OUTRUN_DEPLOYER");

        // Parameterless implementation constructor (bare creationCode); initialize binds
        // owner + localEndpoint through the proxy. Deploy mechanics and address stability live in
        // _deployUupsProxyViaCreate3.
        bytes memory initializeData =
            abi.encodeCall(OmnichainMemecoinStakerUpgradeable.initialize, (owner, localEndpoint));

        address staker = _deployUupsProxyViaCreate3(
            nonce,
            SALT_OMNICHAIN_MEMECOIN_STAKER_IMPLEMENTATION,
            type(OmnichainMemecoinStakerUpgradeable).creationCode,
            SALT_OMNICHAIN_MEMECOIN_STAKER,
            initializeData,
            "OMNICHAIN_MEMECOIN_STAKER_PROXY_MISMATCH"
        );
        // Same family contract as the registry/proxyDeployer/yieldDispatcher deploy gates: interoperation
        // bakes this pin as a constructor immutable (no setter, no write-back here), so an actual deploy
        // diverging from the pin means the env was not pre-filled for the current nonce — the fresh
        // staker would be orphaned while interoperation irreversibly wires itself to the stale env
        // address, and a mixed-nonce cross-chain session could encode the stale address into remote OFT
        // send parameters. Fail fast in simulation before broadcast; pre-fill via
        // _getDeployedOmnichainMemecoinStaker(nonce).
        require(staker == OMNICHAIN_MEMECOIN_STAKER, "OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH");

        console.log("OmnichainMemecoinStaker deployed on %s", staker);
    }
}
