// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IOAppCore} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {MemeverseScript} from "../../script/MemeverseScript.s.sol";
import {IOutrunDeployer} from "../../script/deployment/interfaces/IOutrunDeployer.sol";
import {OutrunDeployer} from "../../script/deployment/OutrunDeployer.sol";
import {YieldDispatcherUpgradeable} from "../../src/verse/YieldDispatcherUpgradeable.sol";
import {OmnichainMemecoinStakerUpgradeable} from "../../src/interoperation/OmnichainMemecoinStakerUpgradeable.sol";
import {MemeverseOmnichainInteroperation} from "../../src/interoperation/MemeverseOmnichainInteroperation.sol";
import {
    MemeverseRegistrationCenterUpgradeable
} from "../../src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol";
import {
    MemeverseRegistrarOmnichainUpgradeable
} from "../../src/verse/registration/MemeverseRegistrarOmnichainUpgradeable.sol";
import {IMemeverseRegistrationCenter} from "../../src/verse/interfaces/IMemeverseRegistrationCenter.sol";
import {LzEndpointRegistry} from "../../src/common/omnichain/LzEndpointRegistry.sol";
import {ILzEndpointRegistry} from "../../src/common/omnichain/interfaces/ILzEndpointRegistry.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {IGenesisCredit} from "../../src/credit/interfaces/IGenesisCredit.sol";
import {IGenesisCreditDistributor} from "../../src/credit/interfaces/IGenesisCreditDistributor.sol";
import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {MockGenesisCreditEndpoint} from "../mocks/credit/MockGenesisCreditEndpoint.sol";
import {GenesisCreditDistributor} from "../../src/credit/GenesisCreditDistributor.sol";
import {LauncherReadinessMockBase} from "../mocks/verse/LauncherReadinessMockBase.sol";
import {MockMessagingComposerEndpoint} from "../mocks/infrastructure/MockMessagingComposerEndpoint.sol";

contract MockScriptLauncher is LauncherReadinessMockBase {
    mapping(address => FundMetaData) internal metadata;

    struct FundMetaData {
        uint256 minTotalFund;
        uint256 fundBasedAmount;
    }

    function setLauncherDependencies(address registrar_, address proxyDeployer_, address yieldDispatcher_) external {
        memeverseRegistrar = registrar_;
        memeverseProxyDeployer = proxyDeployer_;
        yieldDispatcher = yieldDispatcher_;
    }

    function setPolend(address polend_) external {
        polend = polend_;
    }

    function setPolSplitter(address polSplitter_) external {
        polSplitter = polSplitter_;
    }

    function setFundMetaData(address uAsset, uint256 minTotalFund, uint256 fundBasedAmount) external {
        metadata[uAsset] = FundMetaData({minTotalFund: minTotalFund, fundBasedAmount: fundBasedAmount});
    }

    function fundMetaDatas(address uAsset) external view returns (uint256 minTotalFund, uint256 fundBasedAmount) {
        FundMetaData memory data = metadata[uAsset];
        return (data.minTotalFund, data.fundBasedAmount);
    }
}

contract MockScriptRegistrar {
    address public MEMEVERSE_LAUNCHER;

    constructor(address launcher_) {
        MEMEVERSE_LAUNCHER = launcher_;
    }
}

contract MockScriptProxyDeployer {
    address public memeverseLauncher;
    address public memecoinImplementation;
    address public polImplementation;
    address public vaultImplementation;
    address public governorImplementation;
    address public incentivizerImplementation;

    constructor(
        address launcher_,
        address memecoinImplementation_,
        address polImplementation_,
        address vaultImplementation_,
        address governorImplementation_,
        address incentivizerImplementation_
    ) {
        memeverseLauncher = launcher_;
        memecoinImplementation = memecoinImplementation_;
        polImplementation = polImplementation_;
        vaultImplementation = vaultImplementation_;
        governorImplementation = governorImplementation_;
        incentivizerImplementation = incentivizerImplementation_;
    }

    // Readiness models pointers that have no code at their targets (the codeless-pin attack path);
    // constructor baking alone cannot re-point one getter for a single test.
    function setMemecoinImplementation(address memecoinImplementation_) external {
        memecoinImplementation = memecoinImplementation_;
    }

    function setPolImplementation(address polImplementation_) external {
        polImplementation = polImplementation_;
    }

    function setVaultImplementation(address vaultImplementation_) external {
        vaultImplementation = vaultImplementation_;
    }

    function setGovernorImplementation(address governorImplementation_) external {
        governorImplementation = governorImplementation_;
    }

    function setIncentivizerImplementation(address incentivizerImplementation_) external {
        incentivizerImplementation = incentivizerImplementation_;
    }
}

// Captures the creationCode passed to OUTRUN_DEPLOYER so a test can execute the script's
// exact constructor-arg encoding and pin its order/count against the real YieldDispatcherUpgradeable.
contract MockScriptOutrunDeployer is IOutrunDeployer {
    struct DeployCall {
        bytes32 salt;
        bytes creationCode;
    }

    bytes public lastCreationCode;
    bytes32 public lastSalt;
    DeployCall[] public deployCalls;

    function deploy(bytes32 salt, bytes memory creationCode) external payable returns (address deployed) {
        lastSalt = salt;
        lastCreationCode = creationCode;
        deployCalls.push(DeployCall({salt: salt, creationCode: creationCode}));
        return address(0);
    }

    function getDeployed(address, bytes32) external view returns (address deployed) {
        return address(0);
    }
}

contract MockScriptYieldDispatcher {
    address public memeverseLauncher;
    address public localEndpoint;

    constructor(address launcher_) {
        memeverseLauncher = launcher_;
    }

    function setLocalEndpoint(address localEndpoint_) external {
        localEndpoint = localEndpoint_;
    }
}

contract MockScriptPOLend {
    address public owner;
    address public launcher;
    address public splitter;
    mapping(address uAsset => address credit) internal credits;
    mapping(address => DustState) internal dustStates;

    struct DustState {
        uint128 reserve;
        uint128 maxReserve;
    }

    constructor(address launcher_, address splitter_) {
        launcher = launcher_;
        splitter = splitter_;
    }

    function setOwner(address owner_) external {
        owner = owner_;
    }

    function setSplitter(address splitter_) external {
        splitter = splitter_;
    }

    function setCredit(address uAsset, address credit) external {
        credits[uAsset] = credit;
    }

    function creditOf(address uAsset) external view returns (address) {
        return credits[uAsset];
    }

    function setSettlementDustState(address uAsset, uint128 reserve, uint128 maxReserve) external {
        dustStates[uAsset] = DustState({reserve: reserve, maxReserve: maxReserve});
    }

    function settlementDustStates(address uAsset) external view returns (uint128 reserve, uint128 maxReserve) {
        DustState memory state = dustStates[uAsset];
        return (state.reserve, state.maxReserve);
    }

    function setMaxSettlementDustReserve(address uAsset, uint128 maxReserve) external {
        dustStates[uAsset].maxReserve = maxReserve;
    }
}

contract MockScriptPOLSplitter {
    address public launcher;
    address public polend;

    constructor(address launcher_, address polend_) {
        launcher = launcher_;
        polend = polend_;
    }

    function setPolend(address polend_) external {
        polend = polend_;
    }
}

contract MockScriptRouter {
    address public hook;
    address public hookLens;
    address public poolManager;

    constructor(address hook_, address hookLens_, address poolManager_) {
        hook = hook_;
        hookLens = hookLens_;
        poolManager = poolManager_;
    }
}

contract MockScriptRegistrationCenter {
    mapping(address => bool) public supportedUAssets;

    uint256 internal day = 24 * 3600;

    /// @dev Production-configured DAY so the script's DAY() == DAY readiness assertion passes;
    ///      overridable via setDay for the negative (REGISTRATION_DAY_NOT_READY) path.
    function DAY() external view returns (uint256) {
        return day;
    }

    // Defaulted to zero and must be pointed at the test's registry pin via setLzEndpointRegistry:
    // setUp deploys a real LzEndpointRegistry at a runtime address, so no fixed default can match
    // the pin (the script's identity readback REGISTRATION_CENTER_REGISTRY_NOT_READY fails loudly
    // on a forgotten setter).
    address internal registryPin;

    function lzEndpointRegistry() external view returns (address) {
        return registryPin;
    }

    function setDay(uint256 day_) external {
        day = day_;
    }

    function setLzEndpointRegistry(address lzEndpointRegistry_) external {
        registryPin = lzEndpointRegistry_;
    }

    function setSupportedUAsset(address uAsset, bool isSupported) external {
        supportedUAssets[uAsset] = isSupported;
    }
}

// Minimal stand-in for the readiness face of MemeverseOmnichainInteroperation: readiness reads back
// its constructor-baked LZ_ENDPOINT_REGISTRY immutable and compares it with the script pin.
contract MockScriptInteroperation {
    address public LZ_ENDPOINT_REGISTRY;

    constructor(address lzEndpointRegistry_) {
        LZ_ENDPOINT_REGISTRY = lzEndpointRegistry_;
    }

    function setLzEndpointRegistry(address lzEndpointRegistry_) external {
        LZ_ENDPOINT_REGISTRY = lzEndpointRegistry_;
    }
}

contract MemeverseScriptHarness is MemeverseScript {
    bool internal season1TestConfig;
    bytes32 internal season1TestMerkleRoot;
    address internal season1TestEvmSigner;
    address internal season1TestVoucherSigner;
    uint64 internal season1TestStartTime;
    uint64 internal season1TestEndTime;
    uint256 internal season1TestMintCap;
    uint256 internal season1TestCampaignCap;
    uint256 internal season1TestPoolCap;
    uint256 internal season1TestMaxClaim;
    address internal season1TestPeerCredit;
    string internal season1TestCreditName = "Outrun Credit UUSD";

    function setSeason1PeerCreditForTest(address peerCredit_) external {
        season1TestPeerCredit = peerCredit_;
    }

    function setSeason1ClaimConfigForTest(
        bytes32 merkleRoot_,
        address evmSigner_,
        address voucherSigner_,
        uint64 startTime_,
        uint64 endTime_,
        uint256 mintCap_,
        uint256 campaignCap_,
        uint256 poolCap_,
        uint256 maxClaim_
    ) external {
        season1TestConfig = true;
        season1TestMerkleRoot = merkleRoot_;
        season1TestEvmSigner = evmSigner_;
        season1TestVoucherSigner = voucherSigner_;
        season1TestStartTime = startTime_;
        season1TestEndTime = endTime_;
        season1TestMintCap = mintCap_;
        season1TestCampaignCap = campaignCap_;
        season1TestPoolCap = poolCap_;
        season1TestMaxClaim = maxClaim_;
        season1TestPeerCredit = address(0);
        season1TestCreditName = "Outrun Credit UUSD";
    }

    function _season1MerkleRoot() internal view override returns (bytes32) {
        return season1TestConfig ? season1TestMerkleRoot : super._season1MerkleRoot();
    }

    function _season1EvmSigner() internal view override returns (address) {
        return season1TestConfig ? season1TestEvmSigner : super._season1EvmSigner();
    }

    function _season1VoucherSigner() internal view override returns (address) {
        return season1TestConfig ? season1TestVoucherSigner : super._season1VoucherSigner();
    }

    function _season1StartTime() internal view override returns (uint64) {
        return season1TestConfig ? season1TestStartTime : super._season1StartTime();
    }

    function _season1EndTime() internal view override returns (uint64) {
        return season1TestConfig ? season1TestEndTime : super._season1EndTime();
    }

    function _season1MintCap() internal view override returns (uint256) {
        return season1TestConfig ? season1TestMintCap : super._season1MintCap();
    }

    function _season1PeerCredit() internal view override returns (address) {
        return season1TestPeerCredit;
    }

    function _season1CreditName() internal view override returns (string memory) {
        return season1TestCreditName;
    }

    function _season1CampaignCap() internal view override returns (uint256) {
        return season1TestConfig ? season1TestCampaignCap : super._season1CampaignCap();
    }

    function _season1PoolCap() internal view override returns (uint256) {
        return season1TestConfig ? season1TestPoolCap : super._season1PoolCap();
    }

    function _season1MaxClaim() internal view override returns (uint256) {
        return season1TestConfig ? season1TestMaxClaim : super._season1MaxClaim();
    }

    function setDeploymentAddresses(
        address owner_,
        address ueth,
        address uusd,
        address launcher,
        address registrar,
        address proxyDeployer,
        address yieldDispatcher,
        address polend,
        address polSplitter
    ) external {
        owner = owner_;
        UETH = ueth;
        UUSD = uusd;
        MEMEVERSE_LAUNCHER = launcher;
        MEMEVERSE_REGISTRAR = registrar;
        MEMEVERSE_PROXY_DEPLOYER = proxyDeployer;
        MEMEVERSE_YIELD_DISPATCHER = yieldDispatcher;
        POLEND = polend;
        POLSPLITTER = polSplitter;
    }

    function requireDeploymentReady(address swapRouter, address hook) external view {
        _requireDeploymentReady(swapRouter, hook);
    }

    function requireSwapReady(address router, address hook) external view {
        _requireSwapReady(router, hook);
    }

    function openSupportedUAssetsAfterReadinessForTest(address registrationCenter, address router, address hook)
        external
    {
        _openSupportedUAssetsAfterReadiness(registrationCenter, router, hook);
    }

    function setOutrunDeployerForTest(address deployer) external {
        OUTRUN_DEPLOYER = deployer;
    }

    function setSwapReadinessEnvForTest(address router, address hook) external {
        MEMEVERSE_SWAP_ROUTER = router;
        MEMEVERSE_UNISWAP_HOOK = hook;
    }

    function setExpectedRegistrationDayForTest(uint256 day) external {
        expectedRegistrationDay = day;
    }

    /// @dev Readiness config is injected through storage setters so parallel tests never race on
    ///      process-wide environment variables.
    function _loadReadinessEnv() internal view override {}

    function _canonicalRegistrationCenter() internal view override returns (address) {
        return MEMEVERSE_REGISTRATION_CENTER;
    }

    /// @dev Reaches onboardUAsset's DAY/swap-readiness checks without `_loadReadinessEnv`, so
    ///      the second `_requireRegistrationCenterReady` call site is pinned via storage setters (env
    ///      vars are not set in these tests). It does not mirror the env-dependent canonical-center
    ///      comparison or the launcher owner readback.
    function onboardUAssetForTest(address registrationCenter, address uAsset) external {
        require(deployer == owner, "SIGNER_NOT_OWNER");
        require(uAsset != address(0), "ZERO_UASSET");
        require(registrationCenter != address(0), "ZERO_REGISTRATION_CENTER");
        _requireRegistrationCenterReady(registrationCenter);
        _requireSwapReady(MEMEVERSE_SWAP_ROUTER, MEMEVERSE_UNISWAP_HOOK);
    }

    /// @dev Reaches the per-chain registration readiness gate without `_loadReadinessEnv` /
    ///      `_chainsInit` (env vars are not set in these tests); the pins and chain list come from
    ///      the storage setters, mirroring the openSupportedUAssetsAfterReadinessForTest precedent.
    function checkPerChainRegistrationReadinessForTest(address[] calldata uAssets) external view {
        _checkPerChainRegistrationReadiness(uAssets);
    }

    function setEndpointForTest(uint32 chainId, address endpoint) external {
        endpoints[chainId] = endpoint;
    }

    /// @dev Content-probe inputs: production fills omnichainIds/endpointIds via _chainsInit (env);
    ///      this harness has no env, so pin them explicitly to mirror the deployed registry pairs.
    function setOmnichainIdsForTest(uint32[] memory chainIds) external {
        omnichainIds = chainIds;
    }

    function setEndpointIdForTest(uint32 chainId, uint32 endpointId) external {
        endpointIds[chainId] = endpointId;
    }

    function setOmnichainMemecoinStakerForTest(address staker) external {
        OMNICHAIN_MEMECOIN_STAKER = staker;
    }

    /// @dev Mirrors the five implementation env pins: production loads them via _loadReadinessEnv /
    ///      _loadScriptEnv; this harness has no env, so tests set them explicitly.
    function setImplementationPinsForTest(
        address memecoinImplementation_,
        address polImplementation_,
        address vaultImplementation_,
        address governorImplementation_,
        address incentivizerImplementation_
    ) external {
        MEMECOIN_IMPLEMENTATION = memecoinImplementation_;
        POL_IMPLEMENTATION = polImplementation_;
        MEMECOIN_VAULT_IMPLEMENTATION = vaultImplementation_;
        MEMECOIN_GOVERNOR_IMPLEMENTATION = governorImplementation_;
        CYCLE_INCENTIVIZER_IMPLEMENTATION = incentivizerImplementation_;
    }

    function setMemeverseOmnichainInteroperationForTest(address interoperation) external {
        MEMEVERSE_OMNICHAIN_INTEROPERATION = interoperation;
    }

    function setMemeverseLauncherForTest(address launcher_) external {
        MEMEVERSE_LAUNCHER = launcher_;
    }

    function setMemeverseProxyDeployerForTest(address proxyDeployer_) external {
        MEMEVERSE_PROXY_DEPLOYER = proxyDeployer_;
    }

    function setMemeverseYieldDispatcherForTest(address yieldDispatcher_) external {
        MEMEVERSE_YIELD_DISPATCHER = yieldDispatcher_;
    }

    function setMemeverseRegistrarForTest(address registrar_) external {
        MEMEVERSE_REGISTRAR = registrar_;
    }

    function setMemeverseRegistrationCenterForTest(address registrationCenter_) external {
        MEMEVERSE_REGISTRATION_CENTER = registrationCenter_;
    }

    function setLzEndpointRegistryForTest(address lzEndpointRegistry_) external {
        LZ_ENDPOINT_REGISTRY = lzEndpointRegistry_;
    }

    function setProtocolTreasuryForTest(address treasury) external {
        PROTOCOL_TREASURY = treasury;
    }

    function deploySeason1ClaimForTest(uint256 nonce) external {
        _deployStandaloneSeason1Airdrop(nonce);
    }

    function claimDeploymentNonceForTest() external view returns (uint256) {
        return _claimDeploymentNonce();
    }

    function runProductBatchForTest(string calldata batchName, uint256 nonce, bool centerChain) external {
        _dispatchProductBatch(batchName, nonce, centerChain);
    }

    function wireCreditToPolendForTest(address polend_, address uAsset_, address credit_) external {
        _wireCreditToPolend(polend_, uAsset_, credit_);
    }

    function deployOmnichainMemecoinStakerForTest(uint256 nonce) external {
        _deployOmnichainMemecoinStaker(nonce);
    }

    function deployMemeverseOmnichainInteroperationForTest(uint256 nonce) external {
        _deployMemeverseOmnichainInteroperation(nonce);
    }

    function deployYieldDispatcherForTest(uint256 nonce) external {
        _deployYieldDispatcher(nonce);
    }

    function deployImplementationForTest(uint256 nonce) external {
        _deployImplementation(nonce);
    }

    function deployMemecoinPOLImplementationForTest(uint256 nonce) external {
        _deployMemecoinPOLImplementation(nonce);
    }

    function deployMemecoinGovernorImplementationForTest(uint256 nonce) external {
        _deployMemecoinGovernorImplementation(nonce);
    }

    function deployRegistrationCenterForTest(uint256 nonce) external {
        _deployRegistrationCenter(nonce);
    }

    function deployMemeverseRegistrarForTest(uint256 nonce) external {
        _deployMemeverseRegistrar(nonce);
    }

    function deployLzEndpointRegistryForTest(uint256 nonce) external {
        _deployLzEndpointRegistry(nonce);
    }

    function deployMemeverseProxyDeployerForTest(uint256 nonce) external {
        _deployMemeverseProxyDeployer(nonce);
    }

    function optionalEnvAddressForTest(string memory name) external view returns (address) {
        return _optionalEnvAddress(name);
    }

    function setBroadcastSender(address sender) external {
        deployer = sender;
    }

    function setPolendConfigForTest(uint256 interestRate_, uint256 debtFactor_, uint256 ratio_, address treasury_)
        external
    {
        POLEND_INTEREST_RATE = interestRate_;
        POLEND_LEVERAGED_DEBT_FACTOR = debtFactor_;
        POLEND_CREDIT_DEBT_CAP_RATIO = ratio_;
        POLEND_TREASURY = treasury_;
    }

    function buildPOLendCreationCodeForTest(
        address implementation,
        address initialOwner,
        address launcherProxy,
        address polSplitterProxy
    ) external view returns (bytes memory) {
        return _buildPOLendCreationCode(implementation, initialOwner, launcherProxy, polSplitterProxy);
    }

    function loadScriptEnvForTest() external {
        _loadScriptEnv();
    }

    function polendCreditDebtCapRatioForTest() external view returns (uint256) {
        return POLEND_CREDIT_DEBT_CAP_RATIO;
    }

    function verifyPOLendDeploymentConfigForTest(address polendAddr, address initialOwner) external view {
        _verifyPOLendDeploymentConfig(polendAddr, initialOwner);
    }
}

contract MemeverseScriptTest is Test {
    address internal constant UETH = address(0x1001);
    address internal constant UUSD = address(0x1002);
    address internal constant LOCAL_ENDPOINT = address(0x1337);
    address internal constant STAKER = address(0x6002);
    // The five implementation pointers burned into MockScriptProxyDeployer's constructor and
    // mirrored as the script's pins; each is etched with code in setUp so the readiness code
    // probes pass, matching how the production deployer bakes coded artifacts.
    address internal constant MEMECOIN_IMPL = address(0x6101);
    address internal constant POL_IMPL = address(0x6102);
    address internal constant VAULT_IMPL = address(0x6103);
    address internal constant GOVERNOR_IMPL = address(0x6104);
    address internal constant INCENTIVIZER_IMPL = address(0x6105);
    // Registry pin: assigned in setUp to a REAL LzEndpointRegistry (owner = this test contract) so
    // the content probes exercise the production contract instead of an etch placeholder.
    address internal LZ_ENDPOINT_REGISTRY;
    // eid() the mocked local endpoint reports; must equal the registry's local-chain pair.
    uint32 internal constant LOCAL_ENDPOINT_EID = 40_001;
    // Probe chain/eid pairs, named after the _chainsInit env vars they mirror (BSC_TESTNET_* /
    // BASE_SEPOLIA_*). Every registry pair, harness endpointId and wrong-value derivation below
    // references these, so a chain-list edit cannot desynchronize setUp from the drift/boundary
    // tests (a stale hardcoded chain would make the boundary test pass vacuously on 0 == 0).
    uint32 internal constant BSC_TESTNET_CHAIN_ID = 97;
    uint32 internal constant BASE_SEPOLIA_CHAIN_ID = 84532;
    uint32 internal constant BSC_TESTNET_EID = 40102;
    uint32 internal constant BASE_SEPOLIA_EID = 40245;
    address internal constant MOCK_POOL_MANAGER = address(0x4631);
    // Facet addresses wired onto readyHook by _mockFacetsOnHook; named so individual tests can override one facet.
    address internal constant READY_SWAP_FACET = address(uint160(0xFAB1));
    address internal constant READY_DYNAMIC_FEE_FACET = address(uint160(0xFAB2));
    address internal constant READY_SETTLEMENT_FACET = address(uint160(0xFAB3));
    // Registry address whose hook() mock reports the ready hook; wired by _mockReferralBindingOnHook.
    address internal constant READY_REFERRAL_REGISTRY = address(uint160(0x9001));
    // Minimum green launcher fund metadata: the smallest (minTotalFund, fundBasedAmount) pair whose
    // derived virtual buffer rounds above zero (143 * 1 * 7 / 1000 = 1 > 0); one tick below on
    // minTotalFund rounds V to zero and readiness keeps registration closed.
    uint256 internal constant MIN_GREEN_MIN_TOTAL_FUND = 143;
    uint256 internal constant MIN_GREEN_FUND_BASED_AMOUNT = 1;

    MemeverseScriptHarness internal script;
    MemeverseUniswapHookLens internal lens;
    // Typed handle on the deployed registry pin; owner (this contract) re-points pairs in the
    // content-probe regression tests below.
    LzEndpointRegistry internal lzEndpointRegistry;
    MockScriptLauncher internal launcher;
    MockScriptRegistrar internal registrar;
    MockScriptProxyDeployer internal proxyDeployer;
    MockScriptYieldDispatcher internal yieldDispatcher;
    MockScriptPOLend internal polend;
    MockScriptPOLSplitter internal splitter;
    MockScriptInteroperation internal interoperation;

    function setUp() external {
        script = new MemeverseScriptHarness();
        lens = new MemeverseUniswapHookLens(IPoolManager(MOCK_POOL_MANAGER));
        launcher = new MockScriptLauncher();
        registrar = new MockScriptRegistrar(address(launcher));
        proxyDeployer = new MockScriptProxyDeployer(
            address(launcher), MEMECOIN_IMPL, POL_IMPL, VAULT_IMPL, GOVERNOR_IMPL, INCENTIVIZER_IMPL
        );
        yieldDispatcher = new MockScriptYieldDispatcher(address(launcher));
        splitter = new MockScriptPOLSplitter(address(launcher), address(0));
        polend = new MockScriptPOLend(address(launcher), address(splitter));
        polend.setOwner(address(script));
        splitter.setPolend(address(polend));

        launcher.setOwner(address(script));
        launcher.setLauncherDependencies(address(registrar), address(proxyDeployer), address(yieldDispatcher));
        launcher.setPolend(address(polend));
        launcher.setPolSplitter(address(splitter));
        // Minimum config that passes the derived virtual-buffer guard (143 * 1 * 7 / 1000 = 1 > 0);
        // values below 143 would round V to zero and keep registration closed.
        launcher.setFundMetaData(UETH, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);
        launcher.setFundMetaData(UUSD, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);
        script.setDeploymentAddresses(
            address(script),
            UETH,
            UUSD,
            address(launcher),
            address(registrar),
            address(proxyDeployer),
            address(yieldDispatcher),
            address(polend),
            address(splitter)
        );
        // Readiness wiring: _requireDeploymentReady reads back staker.localEndpoint() and compares it
        // with endpoints[block.chainid] (STAKER_ENDPOINT_NOT_READY); a missing/zero staker fails the
        // readback with STATICCALL_ADDRESS_FAILED. Mock the low-level probe to match endpoints[block.chainid].
        vm.mockCall(STAKER, abi.encodeWithSignature("localEndpoint()"), abi.encode(LOCAL_ENDPOINT));
        script.setOmnichainMemecoinStakerForTest(STAKER);
        yieldDispatcher.setLocalEndpoint(LOCAL_ENDPOINT);
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        // Readiness wiring: _requireDeploymentReady reads the launcher's lzEndpointRegistry back
        // against the same pin (LAUNCHER_REGISTRY_NOT_READY) and probes the registry's chain->eid
        // pairs against the harness endpointIds plus a local anchor against the endpoint's own eid()
        // (REGISTRY_PAIR_NOT_READY / REGISTRY_LOCAL_EID_NOT_READY); there is no separate registry
        // code check — a codeless pin fails the lzEndpointIdOfChain probe with
        // REGISTRY_PROBE_CALL_FAILED. Deploy a REAL registry with owner-written pairs so the probes
        // exercise the production contract; the pin is therefore an setUp-assigned address, not a
        // fixed constant.
        lzEndpointRegistry = new LzEndpointRegistry(address(this));
        ILzEndpointRegistry.LzEndpointIdPair[] memory registryPairs = new ILzEndpointRegistry.LzEndpointIdPair[](3);
        registryPairs[0] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: BSC_TESTNET_CHAIN_ID, endpointId: BSC_TESTNET_EID});
        registryPairs[1] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: BASE_SEPOLIA_CHAIN_ID, endpointId: BASE_SEPOLIA_EID});
        registryPairs[2] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: uint32(block.chainid), endpointId: LOCAL_ENDPOINT_EID});
        lzEndpointRegistry.setLzEndpointIds(registryPairs);
        LZ_ENDPOINT_REGISTRY = address(lzEndpointRegistry);
        launcher.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        script.setLzEndpointRegistryForTest(LZ_ENDPOINT_REGISTRY);
        // Content-probe inputs: mirror the registry pairs above through the harness (production
        // fills these via _chainsInit; this harness has no env).
        uint32[] memory chainIds = new uint32[](2);
        chainIds[0] = BSC_TESTNET_CHAIN_ID;
        chainIds[1] = BASE_SEPOLIA_CHAIN_ID;
        script.setOmnichainIdsForTest(chainIds);
        script.setEndpointIdForTest(BSC_TESTNET_CHAIN_ID, BSC_TESTNET_EID);
        script.setEndpointIdForTest(BASE_SEPOLIA_CHAIN_ID, BASE_SEPOLIA_EID);
        // Local anchor: the probe reads the endpoint's eid() back on-chain, so satisfy it with the
        // value the registry maps for the local chain (mockCall, like the composeQueue probe above).
        vm.mockCall(LOCAL_ENDPOINT, abi.encodeWithSignature("eid()"), abi.encode(LOCAL_ENDPOINT_EID));
        // Readiness wiring: _requireDeploymentReady reads the interoperation's constructor-baked
        // LZ_ENDPOINT_REGISTRY immutable back against the same pin
        // (INTEROPERATION_REGISTRY_NOT_READY); a zero/codeless interoperation fails that _readAddress
        // readback with STATICCALL_ADDRESS_FAILED. The deployed mock is a real contract.
        interoperation = new MockScriptInteroperation(LZ_ENDPOINT_REGISTRY);
        script.setMemeverseOmnichainInteroperationForTest(address(interoperation));
        // Readiness wiring: _requireDeploymentReady reads the deployer's five implementation
        // pointers back (code probe MEMECOIN_IMPLEMENTATION_CODE_NOT_READY family, then identity
        // against the script pins), so each pointer needs code and the pins must mirror the same
        // values the mock constructor baked.
        vm.etch(MEMECOIN_IMPL, address(lens).code);
        vm.etch(POL_IMPL, address(lens).code);
        vm.etch(VAULT_IMPL, address(lens).code);
        vm.etch(GOVERNOR_IMPL, address(lens).code);
        vm.etch(INCENTIVIZER_IMPL, address(lens).code);
        script.setImplementationPinsForTest(MEMECOIN_IMPL, POL_IMPL, VAULT_IMPL, GOVERNOR_IMPL, INCENTIVIZER_IMPL);
        // _deployYieldDispatcher reads PROTOCOL_TREASURY (UASSET no-code settlement sink). Default it to a non-zero
        // address so the dispatcher deploy tests pass; the zero-treasury test overrides it.
        script.setProtocolTreasuryForTest(address(0xBEEF));
        // Endpoint capability check: _requireDeploymentReady probes the endpoint's MessagingComposer
        // composeQueue getter; there is no separate endpoint code check (a codeless endpoint fails the
        // probe with ENDPOINT_COMPOSE_QUEUE_NOT_READY on the empty return). Mock the low-level probe
        // with the exact placeholder calldata the script uses.
        vm.mockCall(
            LOCAL_ENDPOINT,
            abi.encodeWithSignature(
                "composeQueue(address,address,bytes32,uint16)", address(1), address(1), bytes32(0), uint16(0)
            ),
            abi.encode(bytes32(0))
        );
    }

    function testReadinessRevertsWhenUethReserveMaxIsZero() external {
        polend.setSettlementDustState(UETH, 0, 0);
        polend.setSettlementDustState(UUSD, 0, 1);

        vm.expectRevert("UETH_RESERVE_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // readiness must reject fund metadata whose derived virtual buffer V would round to zero,
    // since a zero V would make MemecoinYieldVault.initialize revert and DoS governance-chain deploy.
    // 142 * 1 * 7 = 994 -> floor(/1000) = 0, while setUp leaves UUSD at 143 (1 > 0). Only UETH fails,
    // and it is checked before UUSD, so the revert surfaces the UETH message.
    function testReadinessRevertsWhenVirtualAssetsWouldRoundToZero() external {
        // Reserve checks run before fund-metadata checks, so wire both reserves to pass
        // and then only break the derived virtual buffer for UETH.
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        launcher.setFundMetaData(UETH, MIN_GREEN_MIN_TOTAL_FUND - 1, MIN_GREEN_FUND_BASED_AMOUNT);

        vm.expectRevert("UETH_FUND_METADATA_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    function testSwapReadinessRejectsHookFlagsAndAcceptsExpectedFlags() external {
        address badHook = address(uint160(0x28cd));
        address goodHook = address(uint160(0x28cc));

        MockScriptRouter badRouter = new MockScriptRouter(badHook, address(lens), MOCK_POOL_MANAGER);
        MockScriptRouter goodRouter = new MockScriptRouter(goodHook, address(lens), MOCK_POOL_MANAGER);
        vm.mockCall(badHook, abi.encodeWithSignature("launcher()"), abi.encode(address(launcher)));
        vm.mockCall(badHook, abi.encodeWithSignature("poolInitializer()"), abi.encode(address(badRouter)));
        vm.mockCall(goodHook, abi.encodeWithSignature("launcher()"), abi.encode(address(launcher)));
        vm.mockCall(goodHook, abi.encodeWithSignature("poolInitializer()"), abi.encode(address(goodRouter)));
        _mockFacetsOnHook(goodHook);
        _mockReferralBindingOnHook(goodHook);

        launcher.setMemeverseSwapRouter(address(badRouter));
        launcher.setMemeverseUniswapHook(badHook);

        vm.expectRevert("HOOK_FLAGS_NOT_READY");
        script.requireSwapReady(address(badRouter), badHook);

        launcher.setMemeverseSwapRouter(address(goodRouter));
        launcher.setMemeverseUniswapHook(goodHook);

        script.requireSwapReady(address(goodRouter), goodHook);
    }

    function testSwapReadinessRevertsWhenSwapFacetCodeMissing() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        // Override swapFacet() to return an address with no code; the direct poolManager() probe fails
        // closed on the empty return.
        vm.mockCall(readyHook, abi.encodeWithSignature("swapFacet()"), abi.encode(address(0xDEAD)));

        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testSwapReadinessRevertsWhenDynamicFeeFacetCodeMissing() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(readyHook, abi.encodeWithSignature("dynamicFeeFacet()"), abi.encode(address(0xDEAD)));

        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testSwapReadinessRevertsWhenSettlementFacetCodeMissing() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(readyHook, abi.encodeWithSignature("settlementFacet()"), abi.encode(address(0xDEAD)));

        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireSwapReady(readyRouter, readyHook);
    }

    // readiness must reject when a facet's poolManager differs from the hook's
    // (mirrors hook.initialize _requireFacetPoolManager).
    function testSwapReadinessRevertsWhenSwapFacetPoolManagerMismatch() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(READY_SWAP_FACET, abi.encodeWithSignature("poolManager()"), abi.encode(address(0xBAD)));

        vm.expectRevert("SWAP_FACET_POOL_MANAGER_NOT_READY");
        script.requireSwapReady(readyRouter, readyHook);
    }

    // readiness must reject when the router's poolManager differs from the hook's: the router unlocks/
    // initializes on its own PoolManager, whose callback into the hook is gated by onlyPoolManager against
    // the hook's PoolManager, so a mismatch DoSes every swap and pool initialization.
    function testSwapReadinessRevertsWhenRouterPoolManagerMismatch() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(readyHook, abi.encodeWithSignature("poolManager()"), abi.encode(address(0xBAD)));

        vm.expectRevert("ROUTER_POOL_MANAGER_NOT_READY");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testSwapReadinessRevertsWhenReferralRegistryHasNoCode() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(readyHook, abi.encodeWithSignature("referralRegistry()"), abi.encode(address(0)));

        // A zero or codeless Registry fails closed at the direct hook() probe's empty return.
        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireSwapReady(readyRouter, readyHook);

        vm.mockCall(readyHook, abi.encodeWithSignature("referralRegistry()"), abi.encode(address(0xDEAD)));

        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testSwapReadinessRevertsWhenReferralRegistryIsUnbound() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(READY_REFERRAL_REGISTRY, abi.encodeWithSignature("hook()"), abi.encode(address(0)));

        vm.expectRevert("REFERRAL_REGISTRY_HOOK_NOT_READY");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testSwapReadinessRevertsWhenReferralRegistryBoundToAnotherHook() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(READY_REFERRAL_REGISTRY, abi.encodeWithSignature("hook()"), abi.encode(address(0xBEEF)));

        vm.expectRevert("REFERRAL_REGISTRY_HOOK_NOT_READY");
        script.requireSwapReady(readyRouter, readyHook);
    }

    function testOpenSupportedUAssetsAfterReadinessDoesNotOpenWhenReferralRegistryUnbound() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        vm.mockCall(READY_REFERRAL_REGISTRY, abi.encodeWithSignature("hook()"), abi.encode(address(0)));

        vm.expectRevert("REFERRAL_REGISTRY_HOOK_NOT_READY");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    function testOpenSupportedUAssetsAfterReadinessDoesNotOpenWhenReadinessFails() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        // The reserve-missing lever is not a readiness failure (the open batch idempotently
        // self-heals it), so break fund metadata instead - still a hard readiness gate.
        launcher.setFundMetaData(UETH, MIN_GREEN_MIN_TOTAL_FUND - 1, MIN_GREEN_FUND_BASED_AMOUNT);

        vm.expectRevert("UETH_FUND_METADATA_NOT_READY");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    // The open batch wires the initial UETH/UUSD settlement-dust reserve itself (no dedicated
    // deploy batch exists for it): a zero cap is set to the default 1e9 before the gate runs.
    function testOpenSupportedUAssetsAfterReadinessSetsMissingReserveToDefault() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 0);
        polend.setSettlementDustState(UUSD, 0, 0);

        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        (, uint128 uethMax) = polend.settlementDustStates(UETH);
        (, uint128 uusdMax) = polend.settlementDustStates(UUSD);
        assertEq(uethMax, 1e9);
        assertEq(uusdMax, 1e9);
        assertTrue(center.supportedUAssets(UETH));
        assertTrue(center.supportedUAssets(UUSD));
    }

    // A codeless RegistrationCenter fails closed at the direct typed DAY() call (empty revert).
    function testOpenSupportedUAssetsAfterReadinessRejectsMissingRegistrationCenterCode() external {
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        vm.expectRevert(bytes(""));
        script.openSupportedUAssetsAfterReadinessForTest(address(0xCAFE), readyRouter, readyHook);
    }

    // Registry probe runs inside _requireRegistrationCenterReady before the open path's reserve
    // writes: a codeless registry shared by the center pointer and the script pin passes the pointer
    // equality check, then fails closed at the lzEndpointIdOfChain probe with
    // REGISTRY_PROBE_CALL_FAILED. The mocked reserve setter would revert with a distinct tripwire
    // string, so the expected revert proves the probe precedes _ensureCanonicalPairReserve().
    function testOpenSupportedUAssetsAfterReadinessRejectsCodelessSharedRegistryBeforeReserveWrite() external {
        address codelessRegistry = makeAddr("codelessRegistry");
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(codelessRegistry);
        script.setLzEndpointRegistryForTest(codelessRegistry);

        vm.mockCallRevert(
            address(polend),
            abi.encodeWithSignature("setMaxSettlementDustReserve(address,uint128)", UETH, uint128(1e9)),
            bytes("RESERVE_WRITE_REACHED")
        );

        vm.expectRevert("REGISTRY_PROBE_CALL_FAILED");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), address(0), address(0));

        (, uint128 uethMaxReserve) = polend.settlementDustStates(UETH);
        (, uint128 uusdMaxReserve) = polend.settlementDustStates(UUSD);
        assertEq(uethMaxReserve, 0);
        assertEq(uusdMaxReserve, 0);
        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    function testOpenSupportedUAssetsAfterReadinessOpensWhenReadinessPasses() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertTrue(center.supportedUAssets(UETH));
        assertTrue(center.supportedUAssets(UUSD));
    }

    // Open-path canonical credit-sink probe: a deployed UETH credit whose POLend sink is missing
    // must block the whitelist write (the credit would revert on every claim/escrow path), and
    // the factory is resolved from POLendUpgradeable's own pointer, not an env pin.
    function testOpenSupportedUAssetsAfterReadinessRevertsWhenCanonicalCreditSinkMissing() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        MockGenesisCreditEndpoint creditEndpoint = new MockGenesisCreditEndpoint();
        GenesisCredit credit = new GenesisCredit("Credit", "CRD", address(creditEndpoint), address(this));
        polend.setCredit(UETH, address(credit));

        vm.expectRevert("CREDIT_SINK_NOT_READY");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    // Regression: the open path must reject a RegistrationCenter whose DAY() does not match the
    // expected deployment value (default production 86400), so the whitelist is never written for a
    // center configured for a non-prod day (the DAY() == expected-day check runs before the
    // launch/settlement/liquidity readiness gates).
    function testOpenSupportedUAssetsAfterReadinessRevertsWhenDayIsNotProduction() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setDay(180);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        vm.expectRevert("REGISTRATION_DAY_NOT_READY");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    // Testnet path: a center configured for the fast-window DAY (180) is accepted when the
    // deployment sets EXPECTED_DAY=180, so testnet keeps the practical short window.
    function testOpenSupportedUAssetsAfterReadinessOpensWhenDayMatchesTestnetValue() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setDay(180);
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        script.setExpectedRegistrationDayForTest(180);
        (address readyRouter, address readyHook) = _configureReadySwap();
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        script.openSupportedUAssetsAfterReadinessForTest(address(center), readyRouter, readyHook);

        assertTrue(center.supportedUAssets(UETH));
        assertTrue(center.supportedUAssets(UUSD));
    }

    // Regression: onboardUAsset's DAY gate (the second _requireRegistrationCenterReady call site) must
    // reject a center whose DAY() != expected. The shared helper is tested via the open path; this pins
    // the onboardUAsset call site through a harness entry that skips env-loading.
    function testOnboardUAssetRevertsWhenDayIsNotProduction() external {
        script.setBroadcastSender(address(script));
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setDay(180);

        vm.expectRevert("REGISTRATION_DAY_NOT_READY");
        script.onboardUAssetForTest(address(center), UETH);
    }

    // Regression: onboardUAsset must fail closed on swap readiness before any onboarding write, so
    // a new uAsset cannot be whitelisted into a swap-revoking or inoperable system. Drives the
    // production entrypoint with the readiness env pinned to the setUp fixtures.
    function testOnboardUAssetRevertsWhenReferralRegistryUnbound() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1003);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(READY_REFERRAL_REGISTRY, abi.encodeWithSignature("hook()"), abi.encode(address(0)));

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        vm.expectRevert("REFERRAL_REGISTRY_HOOK_NOT_READY");
        script.onboardUAsset(address(center), newAsset, 100, 1, 100, false, "", "", address(0));

        assertFalse(center.supportedUAssets(newAsset));
        (uint256 minTotalFund, uint256 fundBasedAmount) = launcher.fundMetaDatas(newAsset);
        assertEq(minTotalFund, 0);
        assertEq(fundBasedAmount, 0);
        (, uint128 maxReserve) = polend.settlementDustStates(newAsset);
        assertEq(maxReserve, 0);
    }

    // Registry probe runs inside _requireRegistrationCenterReady before any onboarding write: a
    // codeless registry shared by the center pointer and the LZ_ENDPOINT_REGISTRY env pin passes the
    // pointer equality check, then fails closed with REGISTRY_PROBE_CALL_FAILED. Swap readiness is
    // configured green so absent the probe onboarding would otherwise complete.
    function testOnboardUAssetRevertsWhenSharedRegistryHasNoCode() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1004);
        address codelessRegistry = makeAddr("codelessRegistry");
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(codelessRegistry);
        (address readyRouter, address readyHook) = _configureReadySwap();

        _setOnboardEnv(address(center), readyRouter, readyHook, codelessRegistry);

        vm.expectRevert("REGISTRY_PROBE_CALL_FAILED");
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            false,
            "",
            "",
            address(0)
        );

        assertFalse(center.supportedUAssets(newAsset));
        (uint256 minTotalFund, uint256 fundBasedAmount) = launcher.fundMetaDatas(newAsset);
        assertEq(minTotalFund, 0);
        assertEq(fundBasedAmount, 0);
        (, uint128 maxReserve) = polend.settlementDustStates(newAsset);
        assertEq(maxReserve, 0);
    }

    // Step 3 sink registration, driven to completion through the production onboardUAsset:
    // a pre-bound real GenesisCredit (owner == script owner) has POLend registered as sink before
    // the whitelist opens. A second run exercises the already-registered idempotent path.
    function testOnboardUAssetWithCreditRegistersPOLendSinkAndWhitelists() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1005);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        MockGenesisCreditEndpoint creditEndpoint = new MockGenesisCreditEndpoint();
        address credit = address(new GenesisCredit("Credit", "CRD", address(creditEndpoint), address(script)));
        polend.setCredit(newAsset, credit);

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            true,
            "Credit",
            "CRD",
            address(script)
        );

        assertTrue(credit != address(0));
        assertTrue(IGenesisCredit(credit).isCreditSink(address(polend)));
        assertTrue(center.supportedUAssets(newAsset));

        // Re-run: credit already deployed and sink already registered, so onboarding completes
        // without the owner-gated registration call.
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            true,
            "Credit",
            "CRD",
            address(script)
        );
        assertTrue(center.supportedUAssets(newAsset));
    }

    // Step 3 fail-closed owner check: credit pre-deployed with a delegate other than the script
    // owner and no sink registered — onboarding reverts CREDIT_SINK_OWNER_NOT_READY before the
    // whitelist opens.
    function testOnboardUAssetWithCreditRevertsWhenCreditOwnerIsNotScriptOwner() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1006);
        address otherDelegate = address(0xB0B);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        MockGenesisCreditEndpoint creditEndpoint = new MockGenesisCreditEndpoint();
        address credit = address(new GenesisCredit("Credit", "CRD", address(creditEndpoint), otherDelegate));
        polend.setCredit(newAsset, credit);
        assertFalse(IGenesisCredit(credit).isCreditSink(address(polend)));

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        vm.expectRevert("CREDIT_SINK_OWNER_NOT_READY");
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            true,
            "Credit",
            "CRD",
            address(script)
        );

        assertFalse(center.supportedUAssets(newAsset));
    }

    // POLEND pin binding: launcher.polend() must equal the POLEND env pin before any onboarding
    // write, so a stale-generation pin cannot receive the step-2 reserve or sink privilege.
    function testOnboardUAssetRevertsWhenLauncherPolendDiffersFromPin() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1007);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        launcher.setPolend(address(0xBAD));

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        vm.expectRevert("LAUNCHER_POLEND_NOT_READY");
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            false,
            "",
            "",
            address(0)
        );

        assertFalse(center.supportedUAssets(newAsset));
        (uint256 minTotalFund, uint256 fundBasedAmount) = launcher.fundMetaDatas(newAsset);
        assertEq(minTotalFund, 0);
        assertEq(fundBasedAmount, 0);
    }

    // Manual-recovery completion: credit pre-deployed with delegate 0xB0B (credit owner != script
    // owner) and POLend sink registered by that owner beforehand. Onboarding must complete via
    // the isCreditSink short-circuit — an unconditional credit-owner check would revert
    // CREDIT_SINK_OWNER_NOT_READY here.
    function testOnboardUAssetWithCreditCompletesAfterManualSinkRegistration() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1008);
        address otherDelegate = address(0xB0B);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        MockGenesisCreditEndpoint creditEndpoint = new MockGenesisCreditEndpoint();
        address credit = address(new GenesisCredit("Credit", "CRD", address(creditEndpoint), otherDelegate));
        polend.setCredit(newAsset, credit);
        vm.prank(otherDelegate);
        IGenesisCredit(credit).setCreditSink(address(polend), true);
        assertTrue(IGenesisCredit(credit).isCreditSink(address(polend)));

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            true,
            "Credit",
            "CRD",
            otherDelegate
        );

        assertTrue(center.supportedUAssets(newAsset));
        assertTrue(IGenesisCredit(credit).isCreditSink(address(polend)));
    }

    // Reverse POLEND binding: launcher.polend() equals the pin, but the pin's launcher() back-
    // reference does not point at the launcher — onboarding reverts before any write.
    function testOnboardUAssetRevertsWhenPolendLauncherDiffersFromLauncher() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1009);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();
        vm.mockCall(address(polend), abi.encodeWithSignature("launcher()"), abi.encode(address(0xBAD)));

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        vm.expectRevert("POLEND_LAUNCHER_NOT_READY");
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            false,
            "",
            "",
            address(0)
        );

        assertFalse(center.supportedUAssets(newAsset));
        (uint256 minTotalFund, uint256 fundBasedAmount) = launcher.fundMetaDatas(newAsset);
        assertEq(minTotalFund, 0);
        assertEq(fundBasedAmount, 0);
    }

    // Step 3 credit readiness: onboarding withCredit requires POLend to already map a credit
    // token for the uAsset; an unbound uAsset reverts before the whitelist opens.
    function testOnboardUAssetWithCreditRevertsWhenCreditNotBound() external {
        script.setBroadcastSender(address(script));
        address newAsset = address(0x1010);
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(LZ_ENDPOINT_REGISTRY);
        (address readyRouter, address readyHook) = _configureReadySwap();

        _setOnboardEnv(address(center), readyRouter, readyHook, LZ_ENDPOINT_REGISTRY);

        vm.expectRevert("CREDIT_NOT_READY");
        script.onboardUAsset(
            address(center),
            newAsset,
            MIN_GREEN_MIN_TOTAL_FUND,
            MIN_GREEN_FUND_BASED_AMOUNT,
            100,
            true,
            "Credit",
            "CRD",
            address(script)
        );

        assertFalse(center.supportedUAssets(newAsset));
        assertEq(polend.creditOf(newAsset), address(0));
    }

    // Readiness gate: a codeless staker fails the localEndpoint() readback with
    // STATICCALL_ADDRESS_FAILED (a missing/zero staker cannot answer the probe).
    function testReadinessRevertsWhenStakerHasNoCode() external {
        script.setOmnichainMemecoinStakerForTest(address(0xDEAD));

        vm.expectRevert("STATICCALL_ADDRESS_FAILED");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate: the dispatcher's localEndpoint() must match endpoints[block.chainid]; a mismatch
    // must be rejected with YIELD_DISPATCHER_ENDPOINT_NOT_READY.
    function testReadinessRevertsWhenDispatcherEndpointMismatchesLocal() external {
        yieldDispatcher.setLocalEndpoint(address(0x9999));

        vm.expectRevert("YIELD_DISPATCHER_ENDPOINT_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate: the launcher's lzEndpointRegistry is initialize-only (no setter), so a launcher
    // bound to a different registry than the script pin can only be fixed by redeploying; readiness
    // must reject it before the system opens.
    function testReadinessRevertsWhenLauncherRegistryMismatchesPin() external {
        launcher.setLzEndpointRegistry(address(0xBAD));

        vm.expectRevert("LAUNCHER_REGISTRY_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate: a codeless registry pin cannot answer lzEndpointIdOfChain, so the shared
    // registry content probe fails with REGISTRY_PROBE_CALL_FAILED. Align the launcher and
    // interoperation pointers with the codeless pin so readiness reaches the content probe.
    function testReadinessRevertsWhenRegistryPinHasNoCode() external {
        address codelessRegistry = address(0x9999);
        launcher.setLzEndpointRegistry(codelessRegistry);
        interoperation.setLzEndpointRegistry(codelessRegistry);
        script.setLzEndpointRegistryForTest(codelessRegistry);

        vm.expectRevert("REGISTRY_PROBE_CALL_FAILED");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate: the RegistrationCenter binds lzEndpointRegistry as an initialize-time storage
    // pointer with no setter (quoteSend/registration resolve omnichain eids through it), so a center
    // bound to a different registry than the script pin can only be fixed by redeploying; the center
    // gate must reject it
    // before the whitelist is written (runs inside _requireRegistrationCenterReady, before
    // _requireDeploymentReady).
    function testReadinessRevertsWhenCenterRegistryMismatchesPin() external {
        MockScriptRegistrationCenter center = new MockScriptRegistrationCenter();
        center.setLzEndpointRegistry(address(0xBAD));

        vm.expectRevert("REGISTRATION_CENTER_REGISTRY_NOT_READY");
        script.openSupportedUAssetsAfterReadinessForTest(address(center), address(0), address(0));

        assertFalse(center.supportedUAssets(UETH));
        assertFalse(center.supportedUAssets(UUSD));
    }

    // Readiness gate: MemeverseOmnichainInteroperation bakes LZ_ENDPOINT_REGISTRY as its own
    // constructor immutable (gov-chain sends resolve dst eids through it); a mismatch with the script
    // pin is only fixable by redeploying, so readiness must reject it before the system opens.
    function testReadinessRevertsWhenInteroperationRegistryMismatchesPin() external {
        interoperation.setLzEndpointRegistry(address(0xBAD));

        vm.expectRevert("INTEROPERATION_REGISTRY_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate: every one of the five deployer implementation pointers must match its script
    // pin. The pointers are cloned into every per-verse token, so a pointer that drifted from its
    // pin (cross-session env drift, or a stale pre-nonce-bump artifact) must block before the
    // system opens. Parametrized over the pin slots: exactly one slot drifts per pass, proving each
    // branch surfaces its own named error (the readback pointer keeps code, so the identity
    // readback is what fires).
    function testReadinessRevertsWhenAnyImplementationPinMismatchesDeployer() external {
        address driftPin = address(0xBAD);
        string[5] memory expectedErrors = [
            "PROXY_DEPLOYER_MEMECOIN_IMPLEMENTATION_NOT_READY",
            "PROXY_DEPLOYER_POL_IMPLEMENTATION_NOT_READY",
            "PROXY_DEPLOYER_VAULT_IMPLEMENTATION_NOT_READY",
            "PROXY_DEPLOYER_GOVERNOR_IMPLEMENTATION_NOT_READY",
            "PROXY_DEPLOYER_INCENTIVIZER_IMPLEMENTATION_NOT_READY"
        ];

        for (uint256 i = 0; i < expectedErrors.length; i++) {
            // Rebuilt from the setUp constants every pass, so exactly one slot drifts per pass.
            script.setImplementationPinsForTest(
                i == 0 ? driftPin : MEMECOIN_IMPL,
                i == 1 ? driftPin : POL_IMPL,
                i == 2 ? driftPin : VAULT_IMPL,
                i == 3 ? driftPin : GOVERNOR_IMPL,
                i == 4 ? driftPin : INCENTIVIZER_IMPL
            );

            vm.expectRevert(bytes(expectedErrors[i]));
            script.requireDeploymentReady(address(0), address(0));
        }
    }

    // Readiness gate: a codeless pointer must block ahead of the identity readback — clones would
    // derive from a codeless implementation, which no runtime path can repair. Parametrized over
    // the five getters: exactly one slot is blanked per pass, proving each code check surfaces its
    // own named error. Every pass resets all five getters to their setUp values first — the same
    // rebuild pattern as the pin-drift test — so no state leaks across passes.
    function testReadinessRevertsWhenAnyImplementationPointerHasNoCode() external {
        address codelessPin = address(0xDEAD);
        string[5] memory expectedErrors = [
            "MEMECOIN_IMPLEMENTATION_CODE_NOT_READY",
            "POL_IMPLEMENTATION_CODE_NOT_READY",
            "VAULT_IMPLEMENTATION_CODE_NOT_READY",
            "GOVERNOR_IMPLEMENTATION_CODE_NOT_READY",
            "INCENTIVIZER_IMPLEMENTATION_CODE_NOT_READY"
        ];

        for (uint256 i = 0; i < expectedErrors.length; i++) {
            proxyDeployer.setMemecoinImplementation(i == 0 ? codelessPin : MEMECOIN_IMPL);
            proxyDeployer.setPolImplementation(i == 1 ? codelessPin : POL_IMPL);
            proxyDeployer.setVaultImplementation(i == 2 ? codelessPin : VAULT_IMPL);
            proxyDeployer.setGovernorImplementation(i == 3 ? codelessPin : GOVERNOR_IMPL);
            proxyDeployer.setIncentivizerImplementation(i == 4 ? codelessPin : INCENTIVIZER_IMPL);

            vm.expectRevert(bytes(expectedErrors[i]));
            script.requireDeploymentReady(address(0), address(0));
        }
    }

    // Readiness gate: a codeless implementation shared by the deployer pointer and the script pin
    // passes any identity comparison, so the code probe must fail each slot with its own named error.
    // Parametrized over the five slots, rebuild both sides on every pass so no codeless value leaks.
    function testReadinessRevertsWhenCodelessImplementationSharedByDeployerAndPin() external {
        address codelessPin = address(0xDEAD);
        string[5] memory expectedErrors = [
            "MEMECOIN_IMPLEMENTATION_CODE_NOT_READY",
            "POL_IMPLEMENTATION_CODE_NOT_READY",
            "VAULT_IMPLEMENTATION_CODE_NOT_READY",
            "GOVERNOR_IMPLEMENTATION_CODE_NOT_READY",
            "INCENTIVIZER_IMPLEMENTATION_CODE_NOT_READY"
        ];

        for (uint256 i = 0; i < expectedErrors.length; i++) {
            script.setImplementationPinsForTest(
                i == 0 ? codelessPin : MEMECOIN_IMPL,
                i == 1 ? codelessPin : POL_IMPL,
                i == 2 ? codelessPin : VAULT_IMPL,
                i == 3 ? codelessPin : GOVERNOR_IMPL,
                i == 4 ? codelessPin : INCENTIVIZER_IMPL
            );
            proxyDeployer.setMemecoinImplementation(i == 0 ? codelessPin : MEMECOIN_IMPL);
            proxyDeployer.setPolImplementation(i == 1 ? codelessPin : POL_IMPL);
            proxyDeployer.setVaultImplementation(i == 2 ? codelessPin : VAULT_IMPL);
            proxyDeployer.setGovernorImplementation(i == 3 ? codelessPin : GOVERNOR_IMPL);
            proxyDeployer.setIncentivizerImplementation(i == 4 ? codelessPin : INCENTIVIZER_IMPL);

            vm.expectRevert(bytes(expectedErrors[i]));
            script.requireDeploymentReady(address(0), address(0));
        }
    }

    // Readiness gate (content probe): the registry's chain->eid pairs must match the harness
    // endpointIds for every omnichain chain. Models the pre-open owner re-point drift vector: an
    // owner setLzEndpointIds between deploy and the gate re-points chain 97 to a different eid, so
    // every consumer resolving dst eids through the registry would misroute; readiness must block
    // with REGISTRY_PAIR_NOT_READY.
    function testReadinessRevertsWhenRegistryPairDriftsFromEndpointIds() external {
        ILzEndpointRegistry.LzEndpointIdPair[] memory repointed = new ILzEndpointRegistry.LzEndpointIdPair[](1);
        repointed[0] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: BSC_TESTNET_CHAIN_ID, endpointId: BSC_TESTNET_EID + 897});
        lzEndpointRegistry.setLzEndpointIds(repointed);

        vm.expectRevert("REGISTRY_PAIR_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Readiness gate (local anchor): the registry's local-chain entry must equal the endpoint's own
    // eid() read back on-chain — the env-independent slice of the content probe. A registry that
    // disagrees with the endpoint deployed next to it must block with REGISTRY_LOCAL_EID_NOT_READY
    // even when the env-sourced pairs all agree.
    function testReadinessRevertsWhenRegistryLocalEidMismatchesEndpoint() external {
        ILzEndpointRegistry.LzEndpointIdPair[] memory repointed = new ILzEndpointRegistry.LzEndpointIdPair[](1);
        repointed[0] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: uint32(block.chainid), endpointId: LOCAL_ENDPOINT_EID + 1});
        lzEndpointRegistry.setLzEndpointIds(repointed);

        vm.expectRevert("REGISTRY_LOCAL_EID_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Epistemic boundary, pinned honestly: when the registry pairs and endpointIds drift TOGETHER
    // (same wrong value on every chain, and the local anchor equally wrong on both sides), the
    // content probe passes — inside one process there is no independent ground truth to disagree
    // with. This is the same-source blind spot the script documents at the probe: its value is
    // cross-session/standalone drift and stale registry instances, not same-source corruption
    // (here registry, endpointIds and the mocked eid() all come from this one setUp, exactly like
    // a single run() reads one env).
    function testReadinessPassesWhenRegistryAndEndpointIdsShareSameWrongValues() external {
        uint32 wrongBscEid = BSC_TESTNET_EID + 1000;
        uint32 wrongBaseEid = BASE_SEPOLIA_EID + 1000;
        uint32 wrongLocalEid = LOCAL_ENDPOINT_EID + 1000;
        ILzEndpointRegistry.LzEndpointIdPair[] memory drifted = new ILzEndpointRegistry.LzEndpointIdPair[](3);
        drifted[0] = ILzEndpointRegistry.LzEndpointIdPair({chainId: BSC_TESTNET_CHAIN_ID, endpointId: wrongBscEid});
        drifted[1] = ILzEndpointRegistry.LzEndpointIdPair({chainId: BASE_SEPOLIA_CHAIN_ID, endpointId: wrongBaseEid});
        drifted[2] = ILzEndpointRegistry.LzEndpointIdPair({chainId: uint32(block.chainid), endpointId: wrongLocalEid});
        lzEndpointRegistry.setLzEndpointIds(drifted);
        script.setEndpointIdForTest(BSC_TESTNET_CHAIN_ID, wrongBscEid);
        script.setEndpointIdForTest(BASE_SEPOLIA_CHAIN_ID, wrongBaseEid);
        vm.mockCall(LOCAL_ENDPOINT, abi.encodeWithSignature("eid()"), abi.encode(wrongLocalEid));

        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        (address readyRouter, address readyHook) = _configureReadySwap();

        script.requireDeploymentReady(readyRouter, readyHook);
    }

    // Per-chain readiness gate: the canonical UETH/UUSD pair plus a green uAsset input and matching
    // registry pairs must pass with no revert — this gate is the remote-chain fan-out precondition,
    // so its positive path must be reachable with only this chain's own contracts wired.
    function testCheckPerChainRegistrationReadinessPassesWhenCanonicalPairAndUAssetReady() external {
        address uAsset = address(0x2001);
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        polend.setSettlementDustState(uAsset, 0, 1);
        // Same minimum green metadata as setUp's canonical pair (143 * 1 * 7 / 1000 = 1 > 0).
        launcher.setFundMetaData(uAsset, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);

        address[] memory uAssets = new address[](1);
        uAssets[0] = uAsset;

        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate: a uAsset whose settlement-dust reserve cap is zero must block with
    // RESERVE_NOT_READY — POLendUpgradeable refuses market registration until the cap is configured,
    // which would otherwise surface only as a user-facing revert on the remote chain.
    function testCheckPerChainRegistrationReadinessRevertsWhenUAssetReserveIsZero() external {
        address uAsset = address(0x2001);
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        launcher.setFundMetaData(uAsset, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);
        // uAsset reserve deliberately left at (0, 0); reserve is checked before fund metadata.

        address[] memory uAssets = new address[](1);
        uAssets[0] = uAsset;

        vm.expectRevert("RESERVE_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate: a uAsset with a usable reserve but zero launcher fund metadata must
    // block with FUND_METADATA_NOT_READY — registration reverts ZeroInput until it is set.
    function testCheckPerChainRegistrationReadinessRevertsWhenUAssetFundMetaDataIsZero() external {
        address uAsset = address(0x2001);
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        polend.setSettlementDustState(uAsset, 0, 1);
        // uAsset fund metadata deliberately left at (0, 0).

        address[] memory uAssets = new address[](1);
        uAssets[0] = uAsset;

        vm.expectRevert("FUND_METADATA_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate: a deployed credit whose sink set does not include POLend must
    // block with CREDIT_SINK_NOT_READY — minting/bridging for that uAsset would revert at
    // runtime until the sink is registered (see onboardUAsset step 3).
    function testCheckPerChainRegistrationReadinessRevertsWhenCreditSinkMissing() external {
        address uAsset = address(0x2002);
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        polend.setSettlementDustState(uAsset, 0, 1);
        launcher.setFundMetaData(uAsset, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);
        MockGenesisCreditEndpoint creditEndpoint = new MockGenesisCreditEndpoint();
        GenesisCredit credit = new GenesisCredit("Credit", "CRD", address(creditEndpoint), address(this));
        polend.setCredit(uAsset, address(credit));

        address[] memory uAssets = new address[](1);
        uAssets[0] = uAsset;

        vm.expectRevert("CREDIT_SINK_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate: a zero address in the uAsset list must block with ZERO_UASSET; the
    // fully green leading element proves each element is validated in order before the failure.
    function testCheckPerChainRegistrationReadinessRevertsWhenUAssetIsZero() external {
        address uAsset = address(0x2001);
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);
        polend.setSettlementDustState(uAsset, 0, 1);
        launcher.setFundMetaData(uAsset, MIN_GREEN_MIN_TOTAL_FUND, MIN_GREEN_FUND_BASED_AMOUNT);

        address[] memory uAssets = new address[](2);
        uAssets[0] = uAsset;
        uAssets[1] = address(0);

        vm.expectRevert("ZERO_UASSET");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate: the canonical UETH/UUSD pair is checked unconditionally — with an
    // EMPTY uAsset list a zero UETH reserve still blocks (UUSD is wired green so the revert pins
    // the UETH slot, which is checked first).
    function testCheckPerChainRegistrationReadinessRevertsWhenCanonicalUethReserveIsZero() external {
        polend.setSettlementDustState(UUSD, 0, 1);
        // UETH reserve deliberately left at (0, 0); empty input list.
        address[] memory uAssets = new address[](0);

        vm.expectRevert("UETH_RESERVE_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (registry content probe): the shared _requireRegistryPairsReady probe
    // must fire through this entry too — a registry pair re-pointed away from this run's endpointIds
    // would silently misroute every omnichain send from this chain, so the gate must block with
    // REGISTRY_PAIR_NOT_READY before the whitelist opens at the center. Mirrors the
    // requireDeploymentReady drift test's registry re-point construction.
    function testCheckPerChainRegistrationReadinessRevertsWhenRegistryPairDrifts() external {
        ILzEndpointRegistry.LzEndpointIdPair[] memory repointed = new ILzEndpointRegistry.LzEndpointIdPair[](1);
        repointed[0] =
            ILzEndpointRegistry.LzEndpointIdPair({chainId: BSC_TESTNET_CHAIN_ID, endpointId: BSC_TESTNET_EID + 897});
        lzEndpointRegistry.setLzEndpointIds(repointed);

        address[] memory uAssets = new address[](0);

        vm.expectRevert("REGISTRY_PAIR_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (registrar code check): only the per-chain gate retains the
    // REGISTRAR_CODE_NOT_READY requirement because it has no later registrar readback. The
    // deployment gate omits the duplicate check because its later registrar MEMEVERSE_LAUNCHER()
    // readback fails closed on codeless code. Both the launcher wiring and the script pin point
    // at the same codeless address, so the identity readback would agree and only the code check
    // can fire; it runs ahead of every other per-chain probe, so no reserve wiring is needed.
    function testCheckPerChainRegistrationReadinessRevertsWhenRegistrarPinHasNoCode() external {
        address codelessRegistrar = address(0x9999);
        launcher.setLauncherDependencies(codelessRegistrar, address(proxyDeployer), address(yieldDispatcher));
        script.setMemeverseRegistrarForTest(codelessRegistrar);

        address[] memory uAssets = new address[](0);

        vm.expectRevert("REGISTRAR_CODE_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (baked-pointer readback): the deployer's five implementation pointers
    // are cloned into every per-verse token, so a script pin that drifted from the pointer baked into
    // THIS chain's deployer must block this chain's gate with the same named error the deployment
    // gate uses. Mirrors the requireDeploymentReady pin-drift construction through the per-chain
    // entry; fires before the reserve checks, so no reserve wiring is needed.
    function testCheckPerChainRegistrationReadinessRevertsWhenBakedPointerMismatchesPin() external {
        script.setImplementationPinsForTest(address(0xBAD), POL_IMPL, VAULT_IMPL, GOVERNOR_IMPL, INCENTIVIZER_IMPL);

        address[] memory uAssets = new address[](0);

        vm.expectRevert("PROXY_DEPLOYER_MEMECOIN_IMPLEMENTATION_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (launcher registry identity readback): remote registration resolves
    // dst eids through the launcher's initialize-only lzEndpointRegistry pointer, so a launcher baked
    // with a different registry than this run's pin (cross-session env drift, or a stale pre-nonce-
    // bump instance) would leave this gate's registry content probe green while every remote
    // registration misroutes; the gate must block with the deployment gate's named error. Only the
    // launcher-side pointer drifts — the pin keeps pointing at setUp's real registry, so the content
    // probe stays green and the revert pins the identity readback itself. Canonical reserves are
    // wired green because the readback runs after the canonical pair check.
    function testCheckPerChainRegistrationReadinessRevertsWhenLauncherRegistryMismatchesPin() external {
        launcher.setLzEndpointRegistry(address(0xBAD));
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        address[] memory uAssets = new address[](0);

        vm.expectRevert("LAUNCHER_REGISTRY_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (launcher proxyDeployer identity readback): verse clones are
    // deployed through the launcher's baked proxyDeployer storage pointer, not the env pin, so a
    // launcher initialized with a different deployer than this run's pin (cross-session env drift)
    // would leave this gate green while every per-verse token deploy resolves through an
    // unverified deployer; the gate must block with the deployment gate's named error. Only the
    // launcher-side pointer drifts — the pin keeps pointing at setUp's real deployer, so the
    // deployer-side probes stay green and the revert pins the identity readback itself. Canonical
    // reserves are wired green because the readback runs after the canonical pair check.
    function testCheckPerChainRegistrationReadinessRevertsWhenLauncherProxyDeployerMismatchesPin() external {
        launcher.setLauncherDependencies(address(registrar), address(0xBAD), address(yieldDispatcher));
        polend.setSettlementDustState(UETH, 0, 1);
        polend.setSettlementDustState(UUSD, 0, 1);

        address[] memory uAssets = new address[](0);

        vm.expectRevert("LAUNCHER_PROXY_DEPLOYER_NOT_READY");
        script.checkPerChainRegistrationReadinessForTest(uAssets);
    }

    // Per-chain readiness gate (launcher wiring identity readback): the gate consumes the launcher's
    // full wiring through the shared _requireLauncherWiringReady helper, so any of the four pointers
    // beyond the registry/proxyDeployer pair already covered above (registrar, yieldDispatcher,
    // polend, polSplitter) drifting from this run's pin must block with the deployment gate's named
    // error. Parametrized over the four slots: exactly one launcher-side pointer drifts per pass
    // while the pins keep pointing at setUp's real instances, so the code probes and registry content
    // probe stay green and the revert pins the identity readback itself. Canonical reserves are wired
    // green because the readback runs after the canonical pair check.
    function testCheckPerChainRegistrationReadinessRevertsWhenAnyLauncherWiringMismatchesPin() external {
        string[4] memory expectedErrors = [
            "LAUNCHER_REGISTRAR_NOT_READY",
            "LAUNCHER_YIELD_DISPATCHER_NOT_READY",
            "LAUNCHER_POLEND_NOT_READY",
            "LAUNCHER_POLSPLITTER_NOT_READY"
        ];

        for (uint256 i = 0; i < expectedErrors.length; i++) {
            // Exactly one launcher-side pointer drifts per pass; every other slot keeps its setUp value.
            launcher.setLauncherDependencies(
                i == 0 ? address(0xBAD) : address(registrar),
                address(proxyDeployer),
                i == 1 ? address(0xBAD) : address(yieldDispatcher)
            );
            launcher.setPolend(i == 2 ? address(0xBAD) : address(polend));
            launcher.setPolSplitter(i == 3 ? address(0xBAD) : address(splitter));
            polend.setSettlementDustState(UETH, 0, 1);
            polend.setSettlementDustState(UUSD, 0, 1);

            address[] memory uAssets = new address[](0);

            vm.expectRevert(bytes(expectedErrors[i]));
            script.checkPerChainRegistrationReadinessForTest(uAssets);
        }
    }

    function testOptionalEnvAddressReturnsZeroWhenMissing() external view {
        assertEq(script.optionalEnvAddressForTest("MEMEVERSE_SCRIPT_OPTIONAL_ADDRESS_MISSING_FOR_TEST"), address(0));
    }

    function testOptionalEnvAddressReturnsEnvValueWhenPresent() external {
        vm.setEnv("MEMEVERSE_SCRIPT_OPTIONAL_ADDRESS_PRESENT_FOR_TEST", "0x0000000000000000000000000000000000001234");

        assertEq(
            script.optionalEnvAddressForTest("MEMEVERSE_SCRIPT_OPTIONAL_ADDRESS_PRESENT_FOR_TEST"), address(0x1234)
        );
    }

    // Regression: pins _deployYieldDispatcher's two-step UUPS encoding (impl CREATE3, then ERC1967Proxy CREATE3
    // wrapping initializeData) against the real YieldDispatcherUpgradeable ABI. The script builds both creation codes by
    // type-erased abi encoding, so an initialize-signature drift compiles cleanly and would silently bake a proxy
    // that initializes with wrong args. Byte-equality alone cannot catch arg-order drift (both sides keep the same
    // handwritten order), so initializeData is ALSO executed against a real impl+proxy and every arg read back: any
    // arg-count mismatch reverts the proxy's delegatecall, any arg-order mismatch flips a read-back. The captured
    // proxy creationCode embeds implementation=address(0) (the mock returns 0) and so cannot be `create`d directly —
    // the read-back uses a separate real impl+proxy deploy with the identical initializeData args instead.
    function testDeployYieldDispatcherPinsConstructorArgEncoding() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        address localEndpoint = address(0x1234);
        address treasury = address(0xBEEF);
        // owner comes from setUp (setDeploymentAddresses wired owner = address(script)); launcher from setUp.
        address expectedOwner = address(script);
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        script.setProtocolTreasuryForTest(treasury);
        // The mock returns address(0) for every deploy, so the dispatcher pin must mirror that actual
        // for the post-deploy env-pin guard (YIELD_DISPATCHER_DEPLOY_MISMATCH).
        script.setMemeverseYieldDispatcherForTest(address(0));

        script.deployYieldDispatcherForTest(2);

        // Deploy #1: implementation (no constructor args).
        (bytes32 implSalt, bytes memory implCreationCode) = deployer.deployCalls(0);
        assertEq(implSalt, keccak256(abi.encodePacked("YieldDispatcherImplementation", uint256(2))));
        assertEq(implCreationCode, type(YieldDispatcherUpgradeable).creationCode);

        // Deploy #2: ERC1967Proxy wrapping (implementation, initializeData). The mock returns address(0) for the
        // impl deploy, so the encoded implementation address is address(0).
        bytes memory initializeData = abi.encodeCall(
            YieldDispatcherUpgradeable.initialize, (expectedOwner, localEndpoint, address(launcher), treasury)
        );
        (bytes32 proxySalt, bytes memory proxyCreationCode) = deployer.deployCalls(1);
        assertEq(proxySalt, keccak256(abi.encodePacked("YieldDispatcher", uint256(2))));
        assertEq(
            proxyCreationCode, abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(0), initializeData))
        );

        // Read-back: a REAL impl+proxy deploy with the identical initializeData args, read through the proxy.
        YieldDispatcherUpgradeable impl = new YieldDispatcherUpgradeable();
        YieldDispatcherUpgradeable proxy =
            YieldDispatcherUpgradeable(address(new ERC1967Proxy(address(impl), initializeData)));
        assertEq(proxy.localEndpoint(), localEndpoint);
        assertEq(proxy.memeverseLauncher(), address(launcher));
        assertEq(proxy.protocolTreasury(), treasury);
        assertEq(proxy.owner(), expectedOwner);
    }

    // Regression: a zero PROTOCOL_TREASURY must fail loudly at deploy time instead of initializing a dispatcher
    // that routes UASSET no-code settlement to address(0). Pins that the guard fires BEFORE any OutrunDeployer call.
    function testDeployYieldDispatcherRevertsOnZeroProtocolTreasury() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        script.setProtocolTreasuryForTest(address(0));

        vm.expectRevert("ZERO_PROTOCOL_TREASURY");
        script.deployYieldDispatcherForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Address-stability: the proxy still lands at the CREATE3 address derived from (factory, owner, SALT_YIELD_DISPATCHER),
    // independent of the creationCode change to the UUPS proxy form. Deploys through a REAL OutrunDeployer (CREATE3)
    // and asserts the proxy lands at getDeployed(owner, salt) and is a real initialized YieldDispatcherUpgradeable there.
    function testDeployYieldDispatcherProxyAddressIsCreate3Stable() external {
        // Real CREATE3 factory owned by the harness (= the deploy caller / owner), so its onlyOwner deploy gate passes.
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        address localEndpoint = address(0x4321);
        address treasury = address(0xCAFE);
        script.setOutrunDeployerForTest(address(realDeployer));
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        script.setProtocolTreasuryForTest(treasury);
        // Pre-fill the dispatcher env pin with the current-nonce CREATE3 prediction, as the deploy
        // guard (YIELD_DISPATCHER_DEPLOY_MISMATCH) requires.
        bytes32 salt = keccak256(abi.encodePacked("YieldDispatcher", uint256(7)));
        address predictedProxy = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        script.setMemeverseYieldDispatcherForTest(predictedProxy);

        script.deployYieldDispatcherForTest(7);

        // The proxy is deployed and is a real initialized dispatcher at the predicted CREATE3 address.
        assertGt(predictedProxy.code.length, 0, "proxy not deployed at predicted address");
        assertEq(YieldDispatcherUpgradeable(predictedProxy).localEndpoint(), localEndpoint);
        assertEq(YieldDispatcherUpgradeable(predictedProxy).memeverseLauncher(), address(launcher));
        assertEq(YieldDispatcherUpgradeable(predictedProxy).protocolTreasury(), treasury);
        assertEq(YieldDispatcherUpgradeable(predictedProxy).owner(), address(script));
    }

    // Regression: under the documented dual-role deployment (deployer/broadcaster != owner), the CREATE3
    // namespace is keyed by the deploy caller (msg.sender = address(script) here), NOT by owner. The proxy must land
    // at getDeployed(deployCaller, salt) and the assert must pass even though owner (the initialize initialOwner,
    // the multisig) differs from the deploy caller.
    function testDeployYieldDispatcherDualRoleOwnerDistinctFromCaller() external {
        address multisig = makeAddr("multisig"); // OWNER env = protocol owner, distinct from the deploy caller
        // Re-wire owner = multisig; the deploy caller stays address(script) (the harness calling OutrunDeployer.deploy).
        script.setDeploymentAddresses(
            multisig,
            UETH,
            UUSD,
            address(launcher),
            address(registrar),
            address(proxyDeployer),
            address(yieldDispatcher),
            address(polend),
            address(splitter)
        );

        OutrunDeployer realDeployer = new OutrunDeployer(address(script)); // owned by the deploy caller
        address localEndpoint = address(0x4321);
        address treasury = address(0xCAFE);
        script.setOutrunDeployerForTest(address(realDeployer));
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        script.setProtocolTreasuryForTest(treasury);

        bytes32 salt = keccak256(abi.encodePacked("YieldDispatcher", uint256(7)));
        address predictedByCaller = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        address predictedByOwner = IOutrunDeployer(address(realDeployer)).getDeployed(multisig, salt);
        // Pre-fill the dispatcher env pin with the caller-namespaced prediction the deploy guard
        // (YIELD_DISPATCHER_DEPLOY_MISMATCH) requires.
        script.setMemeverseYieldDispatcherForTest(predictedByCaller);

        script.deployYieldDispatcherForTest(7);

        // The dual-role setup must actually diverge — otherwise the branch under test is not exercised.
        assertFalse(predictedByCaller == predictedByOwner, "dual-role namespaces must diverge");
        // The proxy lands at the deploy-caller-namespaced address (not owner's), proving the prediction caller is correct.
        assertGt(predictedByCaller.code.length, 0, "proxy not deployed at caller-namespaced address");
        assertEq(
            YieldDispatcherUpgradeable(predictedByCaller).owner(),
            multisig,
            "dispatcher owner is the multisig, not the caller"
        );
        assertEq(YieldDispatcherUpgradeable(predictedByCaller).localEndpoint(), localEndpoint);
        assertEq(YieldDispatcherUpgradeable(predictedByCaller).memeverseLauncher(), address(launcher));
        assertEq(YieldDispatcherUpgradeable(predictedByCaller).protocolTreasury(), treasury);
    }

    // Mirror of testDeployYieldDispatcherPinsConstructorArgEncoding for the staker. Same motivation:
    // _deployOmnichainMemecoinStaker builds both creation codes by type-erased abi encoding (a bare
    // parameterless UUPS implementation, then an ERC1967Proxy wrapping initializeData), so an
    // initialize-signature drift compiles cleanly and would silently bake a proxy that initializes with
    // wrong args — a wrong localEndpoint makes the lzCompose `msg.sender == localEndpoint` guard
    // permanently false, so the staker would silently drop every omnichain staking message.
    // Byte-equality alone cannot catch arg-order drift (both sides keep the same handwritten order), so
    // initializeData is ALSO executed against a real impl+proxy and every arg read back: any arg-count
    // mismatch reverts the proxy's delegatecall, any arg-order mismatch flips a read-back. The captured
    // proxy creationCode embeds implementation=address(0) (the mock returns 0), so the read-back uses a
    // separate real impl+proxy deploy with the identical initializeData args instead.
    function testDeployOmnichainMemecoinStakerPinsConstructorArgEncoding() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        address localEndpoint = address(0x1234);
        // owner comes from setUp (setDeploymentAddresses wired owner = address(script)).
        address expectedOwner = address(script);
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        // The mock returns address(0) for every deploy, so the staker pin must mirror that actual for
        // the post-deploy env-pin guard (OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH).
        script.setOmnichainMemecoinStakerForTest(address(0));

        script.deployOmnichainMemecoinStakerForTest(2);

        // Deploy #1: parameterless UUPS implementation (bare creationCode).
        (bytes32 implSalt, bytes memory implCreationCode) = deployer.deployCalls(0);
        assertEq(implSalt, keccak256(abi.encodePacked("OmnichainMemecoinStakerImplementation", uint256(2))));
        assertEq(implCreationCode, type(OmnichainMemecoinStakerUpgradeable).creationCode);

        // Deploy #2: ERC1967Proxy wrapping (implementation, initializeData). The mock returns address(0)
        // for the impl deploy, so the encoded implementation address is address(0).
        bytes memory initializeData =
            abi.encodeCall(OmnichainMemecoinStakerUpgradeable.initialize, (expectedOwner, localEndpoint));
        (bytes32 proxySalt, bytes memory proxyCreationCode) = deployer.deployCalls(1);
        assertEq(proxySalt, keccak256(abi.encodePacked("OmnichainMemecoinStaker", uint256(2))));
        assertEq(
            proxyCreationCode, abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(0), initializeData))
        );

        // Read-back: a REAL impl+proxy deploy with the identical initializeData args, read through the
        // proxy.
        OmnichainMemecoinStakerUpgradeable impl = new OmnichainMemecoinStakerUpgradeable();
        OmnichainMemecoinStakerUpgradeable proxy =
            OmnichainMemecoinStakerUpgradeable(address(new ERC1967Proxy(address(impl), initializeData)));
        assertEq(proxy.localEndpoint(), localEndpoint);
        assertEq(proxy.owner(), expectedOwner);
    }

    // Mirror of testDeployYieldDispatcherPinsConstructorArgEncoding for the registration center. The center
    // is the family's only conversion that combines BOTH encodings: the implementation creationCode itself
    // takes abi.encode(localEndpoint) (burned in as the constructor immutable, unlike the parameterless
    // dispatcher/staker implementations) AND the proxy calldata packs a three-arg initialize by type-erased
    // abi encoding. A parameter reorder there compiles cleanly and silently bakes a proxy whose
    // registrar/registry pointers are swapped (both address-typed — the swap only surfaces at runtime as
    // misrouted registrations). Byte-equality alone cannot catch arg-order drift (both sides keep the same
    // handwritten order), so initializeData is ALSO executed against a real impl+proxy and every arg read
    // back: any arg-count mismatch reverts the proxy's delegatecall, any arg-order mismatch flips a
    // read-back. The captured proxy creationCode embeds implementation=address(0) (the mock returns 0), so
    // the read-back uses a separate real impl+proxy deploy with the identical initializeData args instead.
    function testDeployRegistrationCenterPinsConstructorArgEncoding() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        address localEndpoint = address(0x1234);
        // owner and MEMEVERSE_REGISTRAR come from setUp (setDeploymentAddresses wired owner =
        // address(script) and the registrar pin); LZ_ENDPOINT_REGISTRY is setUp's real registry instance.
        address expectedOwner = address(script);
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        // The post-deploy peer/ULN wiring loop targets centerAddr = address(0) (the mock's return), which
        // this pin does not cover; clear setUp's probe chains so the loop is skipped.
        script.setOmnichainIdsForTest(new uint32[](0));
        // Same reason for the script's trailing owner wiring (setRegisterGasLimit/setDurationDaysRange on
        // centerAddr = address(0)): a high-level void call reverts on Solidity's extcodesize guard (the
        // compiled script checks extcodesize before the CALL), so mock both. foundry intercepts any call
        // matching the registered (address(0), exact calldata prefix) and bypasses that guard entirely.
        // Using the script's exact wiring literals (2000000 / 1,3) in the prefix is a deliberate secondary
        // pin: editing either literal makes the interception miss, the real call falls back to the guard,
        // and the test fails.
        vm.mockCall(
            address(0),
            abi.encodeWithSelector(IMemeverseRegistrationCenter.setRegisterGasLimit.selector, uint256(2000000)),
            bytes("mocked")
        );
        vm.mockCall(
            address(0),
            abi.encodeWithSelector(IMemeverseRegistrationCenter.setDurationDaysRange.selector, uint128(1), uint128(3)),
            bytes("mocked")
        );

        script.deployRegistrationCenterForTest(2);

        // Deploy #1: UUPS implementation whose creationCode appends the local endpoint (its only constructor
        // arg, shared by every upgrade).
        (bytes32 implSalt, bytes memory implCreationCode) = deployer.deployCalls(0);
        assertEq(implSalt, keccak256(abi.encodePacked("MemeverseRegistrationCenterImplementation", uint256(2))));
        assertEq(
            implCreationCode,
            abi.encodePacked(type(MemeverseRegistrationCenterUpgradeable).creationCode, abi.encode(localEndpoint))
        );

        // Deploy #2: ERC1967Proxy wrapping (implementation, initializeData). The mock returns address(0)
        // for the impl deploy, so the encoded implementation address is address(0).
        bytes memory initializeData = abi.encodeCall(
            MemeverseRegistrationCenterUpgradeable.initialize, (expectedOwner, address(registrar), LZ_ENDPOINT_REGISTRY)
        );
        (bytes32 proxySalt, bytes memory proxyCreationCode) = deployer.deployCalls(1);
        assertEq(proxySalt, keccak256(abi.encodePacked("MemeverseRegistrationCenter", uint256(2))));
        assertEq(
            proxyCreationCode, abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(0), initializeData))
        );

        // Read-back: a REAL impl+proxy deploy with the identical initializeData args, read through the
        // proxy. initialize runs __OApp_init -> endpoint.setDelegate(owner), so the endpoint burned into the
        // read-back implementation must be a contract accepting setDelegate (the composer mock); the
        // script-side localEndpoint baked into deploy #1's creationCode is already pinned byte-exactly above.
        MockMessagingComposerEndpoint endpointMock = new MockMessagingComposerEndpoint();
        MemeverseRegistrationCenterUpgradeable impl = new MemeverseRegistrationCenterUpgradeable(address(endpointMock));
        MemeverseRegistrationCenterUpgradeable proxy =
            MemeverseRegistrationCenterUpgradeable(payable(address(new ERC1967Proxy(address(impl), initializeData))));
        assertEq(proxy.memeverseRegistrar(), address(registrar));
        assertEq(proxy.lzEndpointRegistry(), LZ_ENDPOINT_REGISTRY);
        assertEq(proxy.owner(), expectedOwner);
        // The constructor endpoint is read back through the OApp core getter exactly like _authorizeUpgrade.
        assertEq(address(IOAppCore(address(proxy)).endpoint()), address(endpointMock));
        assertEq(endpointMock.delegate(), expectedOwner);
    }

    // Mirror of testDeployYieldDispatcherPinsConstructorArgEncoding for the interoperation. Same
    // motivation but stronger: _deployMemeverseOmnichainInteroperation packs seven constructor args by
    // type-erased abi.encode, so a parameter reorder or type swap compiles cleanly and silently bakes
    // wrong immutables. Byte-equality alone cannot catch arg-order drift, so the captured bytes are also
    // executed and ALL seven constructor args are read back to detect any reorder or count change.
    function testDeployMemeverseOmnichainInteroperationPinsConstructorArgEncoding() external {
        // owner comes from setUp (setDeploymentAddresses wired owner = address(script)); owner is passed
        // as the first constructor arg and is the only input not exposed via a script storage slot, so it
        // is reused directly rather than re-set.
        address expectedOwner = address(script);
        // Gas limits come from the script's staking-route constants (450000 / 1250000 / 1500000); mirror
        // them exactly so the byte-equality check would fail if any constant were edited.
        uint128 oftReceiveGasLimit = 450000;
        uint128 omnichainStakingGasLimit = 1250000;
        uint128 omnichainStakingDelegationGasLimit = 1500000;

        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setLzEndpointRegistryForTest(LZ_ENDPOINT_REGISTRY);
        script.setMemeverseLauncherForTest(address(launcher));
        script.setOmnichainMemecoinStakerForTest(STAKER);

        script.deployMemeverseOmnichainInteroperationForTest(2);

        assertEq(
            deployer.lastCreationCode(),
            abi.encodePacked(
                type(MemeverseOmnichainInteroperation).creationCode,
                abi.encode(
                    expectedOwner,
                    LZ_ENDPOINT_REGISTRY,
                    address(launcher),
                    STAKER,
                    oftReceiveGasLimit,
                    omnichainStakingGasLimit,
                    omnichainStakingDelegationGasLimit
                )
            )
        );
        assertEq(deployer.lastSalt(), keccak256(abi.encodePacked("MemeverseOmnichainInteroperation", uint256(2))));

        // Execute the exact creation code and read back every constructor arg. The interoperation
        // constructor performs no external calls, so a plain create is safe in the test EVM.
        bytes memory creationCode = deployer.lastCreationCode();
        address deployed;
        assembly {
            deployed := create(0, add(creationCode, 0x20), mload(creationCode))
        }
        assertTrue(deployed != address(0), "creationCode deploy reverted");
        // The script passes LZ_ENDPOINT_REGISTRY as the `_lzEndpointRegistry` constructor arg, so the
        // LZ_ENDPOINT_REGISTRY() read-back must equal the pin set above. Pinning this faithfully exposes
        // any future change to which script slot feeds that arg.
        assertEq(MemeverseOmnichainInteroperation(deployed).LZ_ENDPOINT_REGISTRY(), LZ_ENDPOINT_REGISTRY);
        assertEq(MemeverseOmnichainInteroperation(deployed).MEMEVERSE_LAUNCHER(), address(launcher));
        assertEq(MemeverseOmnichainInteroperation(deployed).OMNICHAIN_MEMECOIN_STAKER(), STAKER);
        assertEq(MemeverseOmnichainInteroperation(deployed).oftReceiveGasLimit(), oftReceiveGasLimit);
        assertEq(MemeverseOmnichainInteroperation(deployed).omnichainStakingGasLimit(), omnichainStakingGasLimit);
        assertEq(
            MemeverseOmnichainInteroperation(deployed).omnichainStakingDelegationGasLimit(),
            omnichainStakingDelegationGasLimit
        );
        assertEq(MemeverseOmnichainInteroperation(deployed).owner(), expectedOwner);
    }

    // REGISTRY_DEPLOY_MISMATCH regression: LZ_ENDPOINT_REGISTRY is a required env pin consumed by the
    // center/interoperation constructor args and the readiness probes. When the pin still
    // points at a stale (old-nonce) instance while CREATE3 deploys a fresh registry, the new deploy
    // would be orphaned and the whole system would wire itself to the env address — the deploy must
    // fail fast instead. The stale pin is modeled by setUp's `new`-deployed registry instance.
    function testDeployLzEndpointRegistryRevertsWhenPinMismatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        // Non-vacuous guard: the fresh CREATE3 prediction this run deploys at must differ from the pin.
        bytes32 salt = keccak256(abi.encodePacked("LzEndpointRegistry", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        assertFalse(predicted == LZ_ENDPOINT_REGISTRY, "stale pin must not equal fresh CREATE3 address");

        vm.expectRevert("REGISTRY_DEPLOY_MISMATCH");
        script.deployLzEndpointRegistryForTest(7);
    }

    // Positive mirror: when the env pin is pre-filled with the current-nonce CREATE3 prediction (the
    // documented operator step, _getDeployedLzEndpointRegistry), the deploy passes the mismatch assert,
    // and setLzEndpointIds writes this run's endpointIds pairs onto the deployed registry.
    function testDeployLzEndpointRegistryDeploysWhenPinMatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        bytes32 salt = keccak256(abi.encodePacked("LzEndpointRegistry", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        script.setLzEndpointRegistryForTest(predicted);

        script.deployLzEndpointRegistryForTest(7);

        // The registry is a real contract at the predicted address with the harness-written pairs; the
        // onlyOwner setLzEndpointIds also transitively proves the constructor baked owner = address(script).
        assertGt(predicted.code.length, 0, "registry not deployed at predicted address");
        assertEq(ILzEndpointRegistry(predicted).lzEndpointIdOfChain(BSC_TESTNET_CHAIN_ID), BSC_TESTNET_EID);
        assertEq(ILzEndpointRegistry(predicted).lzEndpointIdOfChain(BASE_SEPOLIA_CHAIN_ID), BASE_SEPOLIA_EID);
    }

    // MEMEVERSE_PROXY_DEPLOYER_DEPLOY_MISMATCH regression: MEMEVERSE_PROXY_DEPLOYER is a required
    // env pin burned into the launcher's initialize args.
    // When the pin still points at a stale (old-nonce) instance while CREATE3 deploys a fresh proxy
    // deployer, the new deploy would be orphaned and the launcher would initialize itself to the
    // stale env address — the deploy must fail fast instead. The stale pin is modeled by setUp's
    // `new`-deployed readiness mock proxyDeployer.
    function testDeployMemeverseProxyDeployerRevertsWhenPinMismatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        // Non-vacuous guard: the fresh CREATE3 prediction this run deploys at must differ from the pin.
        bytes32 salt = keccak256(abi.encodePacked("MemeverseProxyDeployer", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        assertFalse(predicted == address(proxyDeployer), "stale pin must not equal fresh CREATE3 address");

        vm.expectRevert("MEMEVERSE_PROXY_DEPLOYER_DEPLOY_MISMATCH");
        script.deployMemeverseProxyDeployerForTest(7);
    }

    // Positive mirror: when the env pin is pre-filled with the current-nonce CREATE3 prediction (the
    // documented operator step, _getDeployedMemeverseProxyDeployer), the deploy passes the mismatch
    // assert and a real MemeverseProxyDeployer lands at the predicted address.
    function testDeployMemeverseProxyDeployerDeploysWhenPinMatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        bytes32 salt = keccak256(abi.encodePacked("MemeverseProxyDeployer", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        script.setMemeverseProxyDeployerForTest(predicted);

        script.deployMemeverseProxyDeployerForTest(7);

        // The proxy deployer is a real contract at the predicted address (its constructor guards
        // require every setUp pin non-zero, so a deployed contract also proves the args were wired).
        assertGt(predicted.code.length, 0, "proxy deployer not deployed at predicted address");
    }

    // YIELD_DISPATCHER_DEPLOY_MISMATCH regression: MEMEVERSE_YIELD_DISPATCHER is a required env pin
    // burned into the launcher's initialize args and consumed by the readiness gates. When the pin
    // still points at a stale (old-nonce) instance while CREATE3 deploys a fresh dispatcher, the new
    // deploy would be orphaned and the launcher would wire itself to the stale env address — the
    // deploy must fail fast instead. The stale pin is modeled by setUp's readiness mock dispatcher.
    function testDeployYieldDispatcherRevertsWhenPinMismatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        // Non-vacuous guard: the fresh CREATE3 prediction this run deploys at must differ from the pin.
        bytes32 salt = keccak256(abi.encodePacked("YieldDispatcher", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        assertFalse(predicted == address(yieldDispatcher), "stale pin must not equal fresh CREATE3 address");

        vm.expectRevert("YIELD_DISPATCHER_DEPLOY_MISMATCH");
        script.deployYieldDispatcherForTest(7);
    }

    // Positive mirror: when the env pin is pre-filled with the current-nonce CREATE3 prediction (the
    // documented operator step, _getDeployedYieldDispatcher), the deploy passes the mismatch assert
    // and a real initialized YieldDispatcherUpgradeable lands at the predicted address.
    function testDeployYieldDispatcherDeploysWhenPinMatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        bytes32 salt = keccak256(abi.encodePacked("YieldDispatcher", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        script.setMemeverseYieldDispatcherForTest(predicted);

        script.deployYieldDispatcherForTest(7);

        // The dispatcher is a real initialized contract at the predicted address (setUp wired owner,
        // launcher and treasury = address(0xBEEF), all read back through the proxy).
        assertGt(predicted.code.length, 0, "dispatcher not deployed at predicted address");
        assertEq(YieldDispatcherUpgradeable(predicted).memeverseLauncher(), address(launcher));
        assertEq(YieldDispatcherUpgradeable(predicted).protocolTreasury(), address(0xBEEF));
        assertEq(YieldDispatcherUpgradeable(predicted).owner(), address(script));
    }

    // OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH regression: OMNICHAIN_MEMECOIN_STAKER is a required
    // env pin that interoperation bakes as a constructor immutable (no setter, and the staker deploy
    // writes nothing back). When the pin still points at a stale (old-nonce) address while CREATE3
    // deploys a fresh staker, the fresh staker would be orphaned while interoperation irreversibly
    // wires itself to the stale env address — the deploy must fail fast instead. The stale pin is
    // modeled by setUp's STAKER constant.
    function testDeployOmnichainMemecoinStakerRevertsWhenPinMismatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        // Non-vacuous guard: the fresh CREATE3 prediction this run deploys at must differ from the pin.
        bytes32 salt = keccak256(abi.encodePacked("OmnichainMemecoinStaker", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        assertFalse(predicted == STAKER, "stale pin must not equal fresh CREATE3 address");

        vm.expectRevert("OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH");
        script.deployOmnichainMemecoinStakerForTest(7);
    }

    // Positive mirror: when the env pin is pre-filled with the current-nonce CREATE3 prediction (the
    // documented operator step, _getDeployedOmnichainMemecoinStaker), the deploy passes the mismatch
    // assert and a real initialized OmnichainMemecoinStakerUpgradeable lands at the predicted address.
    function testDeployOmnichainMemecoinStakerDeploysWhenPinMatchesCreate3Address() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));
        address localEndpoint = address(0x4321);
        script.setEndpointForTest(uint32(block.chainid), localEndpoint);
        // Pre-fill the staker env pin with the current-nonce CREATE3 prediction, as the deploy guard
        // (OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH) requires.
        bytes32 salt = keccak256(abi.encodePacked("OmnichainMemecoinStaker", uint256(7)));
        address predicted = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);
        script.setOmnichainMemecoinStakerForTest(predicted);

        script.deployOmnichainMemecoinStakerForTest(7);

        // The staker is a real initialized contract at the predicted address (setUp wired owner =
        // address(script), read back through the proxy with the fresh local endpoint).
        assertGt(predicted.code.length, 0, "staker not deployed at predicted address");
        assertEq(OmnichainMemecoinStakerUpgradeable(predicted).localEndpoint(), localEndpoint);
        assertEq(OmnichainMemecoinStakerUpgradeable(predicted).owner(), address(script));
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into a permanently unusable dispatcher.
    function testDeployYieldDispatcherRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployYieldDispatcherForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call. The revert alone would still
        // pass if the require were later moved after the deploy call (the mock deployer never reverts),
        // silently losing the "deploy never invoked" property this test exists to protect.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into a permanently unusable staker.
    function testDeployOmnichainMemecoinStakerRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployOmnichainMemecoinStakerForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero omnichain staker must fail loudly at deploy time instead of baking
    // OMNICHAIN_MEMECOIN_STAKER=0 into the interoperation contract (its send path would always target zero).
    function testDeployMemeverseOmnichainInteroperationRevertsOnZeroStaker() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setOmnichainMemecoinStakerForTest(address(0));

        vm.expectRevert("ZERO_OMNICHAIN_MEMECOIN_STAKER");
        script.deployMemeverseOmnichainInteroperationForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero MEMEVERSE_LAUNCHER must fail loudly at dispatcher deploy time instead of baking
    // memeverseLauncher=0 into the dispatcher (distributeSameChain would be permanently unusable).
    function testDeployYieldDispatcherRevertsOnZeroMemeverseLauncher() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        script.setMemeverseLauncherForTest(address(0));

        vm.expectRevert("ZERO_MEMEVERSE_LAUNCHER");
        script.deployYieldDispatcherForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero OUTRUN_DEPLOYER must fail loudly at dispatcher deploy time instead of
    // handing the CREATE3 salt/creation code to an unusable deployer (calls to address(0) succeed
    // silently with empty return data, so the deploy would look "successful" without deploying).
    function testDeployYieldDispatcherRevertsOnZeroOutrunDeployer() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(0));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);

        vm.expectRevert("ZERO_OUTRUN_DEPLOYER");
        script.deployYieldDispatcherForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into the Memecoin/MemecoinYieldVault/Incentivizer implementations.
    function testDeployImplementationRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployImplementationForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into the MemecoinPOL implementation.
    function testDeployMemecoinPOLImplementationRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployMemecoinPOLImplementationForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // IMPLEMENTATION_DEPLOY_MISMATCH coverage: the deploy asserts compare each fresh CREATE3 actual
    // against its env pin. The mock deployer returns address(0) for every deploy, so the
    // matching-pin positive must zero the pins (actual == pin); the negative cases keep the setUp
    // pins non-zero so the mock's actual diverges.
    function testDeployImplementationsPassWhenPinsMatchDeployedAddresses() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        script.setImplementationPinsForTest(address(0), address(0), address(0), address(0), address(0));

        script.deployImplementationForTest(2);
        script.deployMemecoinPOLImplementationForTest(2);
        script.deployMemecoinGovernorImplementationForTest(2);

        // Each mismatch guard runs after its deploy call, so all creation codes reached the deployer.
        (bytes32 memecoinSalt,) = deployer.deployCalls(0);
        (bytes32 polSalt,) = deployer.deployCalls(3);
        (bytes32 governorSalt,) = deployer.deployCalls(4);
        assertEq(memecoinSalt, keccak256(abi.encodePacked("MemecoinImplementation", uint256(2))));
        assertEq(polSalt, keccak256(abi.encodePacked("MemecoinPOLImplementation", uint256(2))));
        assertEq(governorSalt, keccak256(abi.encodePacked("MemecoinDaoGovernorImplementation", uint256(2))));
    }

    // Positive mirror of the proxyDeployer/registry deploy-gate family for the three implementation
    // deploy functions: with a REAL OutrunDeployer and every env pin pre-filled with the current-nonce
    // CREATE3 prediction (the documented operator step), each mismatch assert passes and a real
    // implementation lands at its predicted address with code. The pins are the real non-zero
    // getDeployed predictions — a degenerate pin (e.g. address(0)) cannot satisfy both the guard and
    // these code assertions, so the pass proves the guard admits exactly the fresh artifacts.
    function testDeployImplementationsDeploysWhenPinsMatchCreate3Addresses() external {
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));

        // Non-degenerate pins: each prediction is a real non-zero CREATE3 address.
        bytes32 memecoinSalt = keccak256(abi.encodePacked("MemecoinImplementation", uint256(7)));
        bytes32 vaultSalt = keccak256(abi.encodePacked("MemecoinYieldVaultImplementation", uint256(7)));
        bytes32 incentivizerSalt = keccak256(abi.encodePacked("GovernanceCycleIncentivizerImplementation", uint256(7)));
        bytes32 polSalt = keccak256(abi.encodePacked("MemecoinPOLImplementation", uint256(7)));
        bytes32 governorSalt = keccak256(abi.encodePacked("MemecoinDaoGovernorImplementation", uint256(7)));
        address predictedMemecoin = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), memecoinSalt);
        address predictedVault = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), vaultSalt);
        address predictedIncentivizer =
            IOutrunDeployer(address(realDeployer)).getDeployed(address(script), incentivizerSalt);
        address predictedPol = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), polSalt);
        address predictedGovernor = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), governorSalt);
        assertTrue(
            predictedMemecoin != address(0) && predictedVault != address(0) && predictedIncentivizer != address(0)
                && predictedPol != address(0) && predictedGovernor != address(0),
            "predictions must be real non-zero CREATE3 addresses"
        );
        script.setImplementationPinsForTest(
            predictedMemecoin, predictedPol, predictedVault, predictedGovernor, predictedIncentivizer
        );

        script.deployImplementationForTest(7);
        script.deployMemecoinPOLImplementationForTest(7);
        script.deployMemecoinGovernorImplementationForTest(7);

        // Every mismatch guard passed (no revert) and each fresh implementation has code at its
        // predicted address; the five predictions must also be pairwise distinct artifacts.
        assertGt(predictedMemecoin.code.length, 0, "memecoin implementation not deployed at predicted address");
        assertGt(predictedVault.code.length, 0, "vault implementation not deployed at predicted address");
        assertGt(predictedIncentivizer.code.length, 0, "incentivizer implementation not deployed at predicted address");
        assertGt(predictedPol.code.length, 0, "POL implementation not deployed at predicted address");
        assertGt(predictedGovernor.code.length, 0, "governor implementation not deployed at predicted address");
        assertTrue(
            predictedMemecoin != predictedVault && predictedMemecoin != predictedIncentivizer
                && predictedMemecoin != predictedPol && predictedMemecoin != predictedGovernor
                && predictedVault != predictedIncentivizer && predictedVault != predictedPol
                && predictedVault != predictedGovernor && predictedIncentivizer != predictedPol
                && predictedIncentivizer != predictedGovernor && predictedPol != predictedGovernor,
            "predictions must be pairwise distinct"
        );
    }

    function testDeployImplementationRevertsWhenMemecoinPinMismatchesDeployedAddress() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        // setUp pins point at the readiness mocks (non-zero); the mock deploy returns address(0).

        vm.expectRevert("MEMECOIN_IMPLEMENTATION_DEPLOY_MISMATCH");
        script.deployImplementationForTest(2);
    }

    function testDeployMemecoinPOLImplementationRevertsWhenPinMismatchesDeployedAddress() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);

        vm.expectRevert("POL_IMPLEMENTATION_DEPLOY_MISMATCH");
        script.deployMemecoinPOLImplementationForTest(2);
    }

    function testDeployMemecoinGovernorImplementationRevertsWhenPinMismatchesDeployedAddress() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);

        vm.expectRevert("MEMECOIN_GOVERNOR_IMPLEMENTATION_DEPLOY_MISMATCH");
        script.deployMemecoinGovernorImplementationForTest(2);
    }

    // The mock deployer returns address(0) for every deploy, so every guard BEFORE the one under
    // test must see a matching (zero) pin, and the slot under test keeps its non-zero setUp pin.
    function testDeployImplementationRevertsWhenVaultPinMismatchesDeployedAddress() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        script.setImplementationPinsForTest(address(0), address(0), VAULT_IMPL, address(0), address(0));

        vm.expectRevert("MEMECOIN_VAULT_IMPLEMENTATION_DEPLOY_MISMATCH");
        script.deployImplementationForTest(2);
    }

    function testDeployImplementationRevertsWhenIncentivizerPinMismatchesDeployedAddress() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);
        script.setImplementationPinsForTest(address(0), address(0), address(0), address(0), INCENTIVIZER_IMPL);

        vm.expectRevert("CYCLE_INCENTIVIZER_IMPLEMENTATION_DEPLOY_MISMATCH");
        script.deployImplementationForTest(2);
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into the registration center.
    function testDeployRegistrationCenterRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployRegistrationCenterForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero local endpoint must fail loudly at deploy time instead of baking
    // localEndpoint=0 into the memeverse registrar.
    function testDeployMemeverseRegistrarRevertsOnZeroLocalEndpoint() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));
        script.setEndpointForTest(uint32(block.chainid), address(0));

        vm.expectRevert("ZERO_LOCAL_ENDPOINT");
        script.deployMemeverseRegistrarForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Spoke-branch registrar deploy: on a non-center chain the script must land the UUPS registrar
    // (implementation + ERC1967Proxy carrying initialize(owner)) on the SALT_MEMEVERSE_REGISTRAR
    // CREATE3 family address — the value the center's registrar pointer and every launcher's ACL
    // consume — then apply the 1M/5M/250K gas schedule and wire the center peer. Drives the full
    // `_deployMemeverseRegistrar` spoke path through a REAL OutrunDeployer (CREATE3), mirroring the
    // dispatcher address-stability test: `vm.chainId` switches to a remote chain, CENTER_CHAIN_ID
    // pins the center to BSC Testnet (its endpointId is wired in setUp), and a real compose-mock
    // endpoint gives initialize's `endpoint.setDelegate(owner)` a live surface.
    function testDeployMemeverseRegistrarSpokeBranchUupsShape() external {
        vm.chainId(BASE_SEPOLIA_CHAIN_ID);
        vm.setEnv("CENTER_CHAIN_ID", "97");

        MockMessagingComposerEndpoint spokeEndpoint = new MockMessagingComposerEndpoint();
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));
        script.setEndpointForTest(BASE_SEPOLIA_CHAIN_ID, address(spokeEndpoint));
        // Center-side contract pin consumed by the deploy's setPeer tail (setDeploymentAddresses
        // does not wire it, so pin it explicitly — a zero peer would make assertion (d) vacuous).
        address center = address(0x7001);
        script.setMemeverseRegistrationCenterForTest(center);

        // Mirror _getDeployed(SALT_MEMEVERSE_REGISTRAR, _memeverseLauncherDeployCaller(), nonce):
        // the deploy caller is address(script) (harness runs without broadcast).
        bytes32 salt = keccak256(abi.encodePacked("MemeverseRegistrar", uint256(3)));
        address predictedProxy = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), salt);

        script.deployMemeverseRegistrarForTest(3);

        // (a) The proxy landed on the predicted SALT_MEMEVERSE_REGISTRAR family address, initialized.
        assertGt(predictedProxy.code.length, 0, "registrar proxy not deployed at predicted address");
        MemeverseRegistrarOmnichainUpgradeable registrarProxy = MemeverseRegistrarOmnichainUpgradeable(predictedProxy);
        // (b) initialize bound the owner (setUp pinned owner = address(script)).
        assertEq(registrarProxy.owner(), address(script));
        // (c) The deploy-time gas schedule: base 1M / local 5M / omnichain 250K.
        (uint80 base, uint80 local, uint80 omnichain) = registrarProxy.registrationGasLimit();
        assertEq(base, 1000000);
        assertEq(local, 5000000);
        assertEq(omnichain, 250000);
        // (d) setPeer wired the center endpoint to the center-side contract pin.
        assertEq(IOAppCore(predictedProxy).peers(BSC_TESTNET_EID), bytes32(uint256(uint160(center))));
        // initialize's __OApp_init also set the endpoint delegate to the owner.
        assertEq(spokeEndpoint.delegate(), address(script));
    }

    // Regression: a zero OUTRUN_DEPLOYER must fail loudly at staker deploy time (the endpoint guard
    // fires first, so wire a non-zero endpoint to reach the deployer guard).
    function testDeployOmnichainMemecoinStakerRevertsOnZeroOutrunDeployer() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(0));
        script.setEndpointForTest(uint32(block.chainid), LOCAL_ENDPOINT);

        vm.expectRevert("ZERO_OUTRUN_DEPLOYER");
        script.deployOmnichainMemecoinStakerForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Regression: a zero OUTRUN_DEPLOYER must fail loudly at interoperation deploy time (the staker
    // guard fires first, so wire a non-zero staker to reach the deployer guard).
    function testDeployMemeverseOmnichainInteroperationRevertsOnZeroOutrunDeployer() external {
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(0));
        script.setOmnichainMemecoinStakerForTest(STAKER);

        vm.expectRevert("ZERO_OUTRUN_DEPLOYER");
        script.deployMemeverseOmnichainInteroperationForTest(2);

        // Pin that the guard fires BEFORE any OutrunDeployer call.
        assertEq(deployer.lastSalt(), bytes32(0));
        assertEq(deployer.lastCreationCode(), bytes(""));
    }

    // Endpoint capability check: readiness must reject a codeless endpoint. There is no separate
    // endpoint code check; the composeQueue probe catches it on the empty return. The endpoint
    // identity readbacks (STAKER/YIELD_DISPATCHER_ENDPOINT_NOT_READY) compare against the same
    // endpoints[chainid] the deploy functions bake, so a wrong env value passes them; realign
    // staker/dispatcher localEndpoint to the new endpoint value to isolate the probe revert.
    function testReadinessRevertsWhenEndpointHasNoCode() external {
        address badEndpoint = address(0xDEAD);
        script.setEndpointForTest(uint32(block.chainid), badEndpoint);
        vm.mockCall(STAKER, abi.encodeWithSignature("localEndpoint()"), abi.encode(badEndpoint));
        yieldDispatcher.setLocalEndpoint(badEndpoint);

        vm.expectRevert("ENDPOINT_COMPOSE_QUEUE_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Endpoint capability check: readiness must reject an endpoint that has code but does not expose
    // the MessagingComposer composeQueue getter (e.g. a wrong contract wired as the endpoint).
    function testReadinessRevertsWhenEndpointLacksComposeQueue() external {
        address codedEndpoint = address(0x1234);
        vm.etch(codedEndpoint, address(lens).code);
        script.setEndpointForTest(uint32(block.chainid), codedEndpoint);
        vm.mockCall(STAKER, abi.encodeWithSignature("localEndpoint()"), abi.encode(codedEndpoint));
        yieldDispatcher.setLocalEndpoint(codedEndpoint);

        vm.expectRevert("ENDPOINT_COMPOSE_QUEUE_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Regression: readiness must reject a staker whose localEndpoint() differs from
    // endpoints[block.chainid] (mirror of the dispatcher's YIELD_DISPATCHER_ENDPOINT_NOT_READY check).
    function testReadinessRevertsWhenStakerEndpointMismatchesLocal() external {
        vm.mockCall(STAKER, abi.encodeWithSignature("localEndpoint()"), abi.encode(address(0x9999)));

        vm.expectRevert("STAKER_ENDPOINT_NOT_READY");
        script.requireDeploymentReady(address(0), address(0));
    }

    // Regression: product predict batch must query POLend and never GenesisCreditDistributor
    // (standalone airdrop owns distributor prediction and deployment).
    function testPredictBatchExcludesGenesisCreditDistributor() external {
        uint256 nonce = 7;
        MockScriptOutrunDeployer deployer = new MockScriptOutrunDeployer();
        script.setOutrunDeployerForTest(address(deployer));

        bytes32 polendSalt = keccak256(abi.encodePacked("POLend", nonce));
        bytes32 distributorSalt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));

        vm.expectCall(address(deployer), abi.encodeCall(IOutrunDeployer.getDeployed, (address(script), polendSalt)), 1);
        vm.expectCall(
            address(deployer), abi.encodeCall(IOutrunDeployer.getDeployed, (address(script), distributorSalt)), 0
        );
        script.runProductBatchForTest("predict", nonce, false);
    }

    // Regression: product core batch must deploy POLend and never deploy GenesisCreditDistributor
    // (standalone airdrop / claim batch remains the sole distributor deployer).
    function testCoreBatchDeploysPolendWithoutGenesisCreditDistributor() external {
        uint256 nonce = 7;
        address polendTreasury = address(0x7EA5);
        OutrunDeployer realDeployer = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(realDeployer));
        script.setPolendConfigForTest(1e17, 10e18, 5000, polendTreasury);

        bytes32 polendSalt = keccak256(abi.encodePacked("POLend", nonce));
        bytes32 distributorSalt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));
        address predictedPolend = IOutrunDeployer(address(realDeployer)).getDeployed(address(script), polendSalt);
        address predictedDistributor =
            IOutrunDeployer(address(realDeployer)).getDeployed(address(script), distributorSalt);

        vm.expectCall(
            address(realDeployer), abi.encodeCall(IOutrunDeployer.getDeployed, (address(script), distributorSalt)), 0
        );
        script.runProductBatchForTest("core", nonce, false);

        assertGt(predictedPolend.code.length, 0, "POLend not deployed at predicted address");
        assertEq(POLendUpgradeable(predictedPolend).owner(), address(script), "POLend owner mismatch");
        assertEq(POLendUpgradeable(predictedPolend).treasury(), polendTreasury, "POLend treasury mismatch");
        assertEq(POLendUpgradeable(predictedPolend).creditDebtCapRatio(), 5000, "POLend ratio mismatch");
        assertEq(predictedDistributor.code.length, 0, "core batch must not deploy GenesisCreditDistributor");
    }

    function testDispatchProductBatchRevertsWithPassedBatchNameAndUnsetWhenEmpty() external {
        vm.expectRevert(
            bytes(
                "UnknownBatch: 'unknown-batch' (expected one of: predict core claim wire-credit launcher splitter governor impls infra center open)"
            )
        );
        script.runProductBatchForTest("unknown-batch", 7, false);

        vm.expectRevert(
            bytes(
                "UnknownBatch: '<unset>' (expected one of: predict core claim wire-credit launcher splitter governor impls infra center open)"
            )
        );
        script.runProductBatchForTest("", 7, false);
    }

    function testBuildPOLendCreationCode_EncodesCreditDebtCapRatio() external {
        POLendUpgradeable impl = new POLendUpgradeable();
        uint256[3] memory ratios = [uint256(0), 5000, 10000];
        for (uint256 i; i < ratios.length; ++i) {
            script.setPolendConfigForTest(1e17, 10e18, ratios[i], address(0x7EA5));
            bytes memory code =
                script.buildPOLendCreationCodeForTest(address(impl), address(this), address(0x1111), address(0x2222));
            address proxy = _deployFromCreationCode(code);
            POLendUpgradeable deployed = POLendUpgradeable(proxy);
            assertEq(deployed.creditDebtCapRatio(), ratios[i], "ratio encoded into initialize");
            assertEq(deployed.owner(), address(this), "owner set");
            assertEq(deployed.treasury(), address(0x7EA5), "treasury set");
        }
    }

    function testBuildPOLendCreationCode_RevertsWhenCreditDebtCapRatioAboveBps() external {
        POLendUpgradeable impl = new POLendUpgradeable();
        script.setPolendConfigForTest(1e17, 10e18, 10001, address(0x7EA5));

        vm.expectRevert("POLEND_CREDIT_DEBT_CAP_RATIO_OVERFLOW");
        script.buildPOLendCreationCodeForTest(address(impl), address(this), address(0x1111), address(0x2222));
    }

    function testVerifyPOLendDeploymentConfig_ChecksOwnerTreasuryAndCreditDebtCapRatio() external {
        POLendUpgradeable impl = new POLendUpgradeable();
        script.setPolendConfigForTest(1e17, 10e18, 5000, address(0x7EA5));
        bytes memory code =
            script.buildPOLendCreationCodeForTest(address(impl), address(this), address(0x1111), address(0x2222));
        address proxy = _deployFromCreationCode(code);

        script.verifyPOLendDeploymentConfigForTest(proxy, address(this));

        vm.expectRevert("POLEND_OWNER_MISMATCH");
        script.verifyPOLendDeploymentConfigForTest(proxy, address(0xD00D));

        script.setPolendConfigForTest(1e17, 10e18, 5000, address(0x7EA6));
        vm.expectRevert("POLEND_TREASURY_MISMATCH");
        script.verifyPOLendDeploymentConfigForTest(proxy, address(this));

        script.setPolendConfigForTest(1e17, 10e18, 5001, address(0x7EA5));
        vm.expectRevert("POLEND_CREDIT_DEBT_CAP_RATIO_MISMATCH");
        script.verifyPOLendDeploymentConfigForTest(proxy, address(this));
    }

    function testLoadScriptEnv_ReadsRequiredCreditDebtCapRatio() external {
        _setOnboardEnv(address(script), address(0), address(0), LZ_ENDPOINT_REGISTRY);
        vm.setEnv("MEMEVERSE_REGISTRATION_CENTER", vm.toString(address(script)));
        vm.setEnv("OUTRUN_DEPLOYER", vm.toString(address(0xD0E5)));
        vm.setEnv("POLEND_INTEREST_RATE", "100000000000000000");
        vm.setEnv("POLEND_LEVERAGED_DEBT_FACTOR", "10000000000000000000");
        vm.setEnv("POLEND_CREDIT_DEBT_CAP_RATIO", "5000");
        vm.setEnv("POLEND_TREASURY", vm.toString(address(0x7EA5)));
        vm.setEnv("PROTOCOL_TREASURY", vm.toString(address(0xBEEF)));

        script.loadScriptEnvForTest();
        assertEq(script.polendCreditDebtCapRatioForTest(), 5000, "required env ratio loaded");
    }

    function _deployFromCreationCode(bytes memory creationCode) internal returns (address deployed) {
        assembly ("memory-safe") {
            deployed := create(0, add(creationCode, 0x20), mload(creationCode))
        }
        require(deployed != address(0), "CREATE_FAILED");
    }

    function _setOnboardEnv(address center, address router, address hook, address endpointRegistry) private {
        script.setDeploymentAddresses(
            address(script),
            UETH,
            UUSD,
            address(launcher),
            address(registrar),
            address(proxyDeployer),
            address(yieldDispatcher),
            address(polend),
            address(splitter)
        );
        script.setLzEndpointRegistryForTest(endpointRegistry);
        script.setOmnichainMemecoinStakerForTest(STAKER);
        script.setImplementationPinsForTest(MEMECOIN_IMPL, POL_IMPL, VAULT_IMPL, GOVERNOR_IMPL, INCENTIVIZER_IMPL);
        script.setMemeverseOmnichainInteroperationForTest(address(interoperation));
        script.setMemeverseRegistrationCenterForTest(center);
        script.setSwapReadinessEnvForTest(router, hook);
        script.setExpectedRegistrationDayForTest(86400);
    }

    function _configureReadySwap() internal returns (address readyRouter, address readyHook) {
        readyHook = address(uint160(0x28cc));
        MockScriptRouter router = new MockScriptRouter(readyHook, address(lens), MOCK_POOL_MANAGER);
        vm.mockCall(readyHook, abi.encodeWithSignature("launcher()"), abi.encode(address(launcher)));
        vm.mockCall(readyHook, abi.encodeWithSignature("poolInitializer()"), abi.encode(address(router)));
        _mockFacetsOnHook(readyHook);
        _mockReferralBindingOnHook(readyHook);
        launcher.setMemeverseSwapRouter(address(router));
        launcher.setMemeverseUniswapHook(readyHook);
        return (address(router), readyHook);
    }

    function _mockReferralBindingOnHook(address readyHook) internal {
        vm.mockCall(readyHook, abi.encodeWithSignature("referralRegistry()"), abi.encode(READY_REFERRAL_REGISTRY));
        vm.mockCall(READY_REFERRAL_REGISTRY, abi.encodeWithSignature("hook()"), abi.encode(readyHook));
    }

    function _mockFacetsOnHook(address readyHook) internal {
        // Mock every hook and facet getter individually; readiness probes them with low-level staticcalls.
        vm.mockCall(readyHook, abi.encodeWithSignature("swapFacet()"), abi.encode(READY_SWAP_FACET));
        vm.mockCall(readyHook, abi.encodeWithSignature("dynamicFeeFacet()"), abi.encode(READY_DYNAMIC_FEE_FACET));
        vm.mockCall(readyHook, abi.encodeWithSignature("settlementFacet()"), abi.encode(READY_SETTLEMENT_FACET));
        vm.mockCall(readyHook, abi.encodeWithSignature("poolManager()"), abi.encode(MOCK_POOL_MANAGER));
        // Mock each facet's poolManager() probe to report the hook's PoolManager (mirrors readiness).
        vm.mockCall(READY_SWAP_FACET, abi.encodeWithSignature("poolManager()"), abi.encode(MOCK_POOL_MANAGER));
        vm.mockCall(READY_DYNAMIC_FEE_FACET, abi.encodeWithSignature("poolManager()"), abi.encode(MOCK_POOL_MANAGER));
        vm.mockCall(READY_SETTLEMENT_FACET, abi.encodeWithSignature("poolManager()"), abi.encode(MOCK_POOL_MANAGER));
    }

    // ---- Season 1 claim deployment (delegates to standalone airdrop logic) -----------------------

    address internal constant SEASON1_EVM_SIGNER = address(0xE5E1);
    address internal constant SEASON1_VOUCHER_SIGNER = address(0x50A0);
    bytes32 internal constant SEASON1_ROOT = 0x5f4e1b1fea0e5e563426520a302a748ad6e2b3997a6581996fae7f53c6535922;

    function _setupSeason1(uint256 chainId)
        internal
        returns (OutrunDeployer deployer_, MockGenesisCreditEndpoint endpoint_)
    {
        vm.chainId(chainId);
        endpoint_ = new MockGenesisCreditEndpoint();
        script.setEndpointForTest(11155111, address(endpoint_));
        script.setEndpointForTest(84532, address(endpoint_));
        script.setEndpointIdForTest(11155111, 40161);
        script.setEndpointIdForTest(84532, 40245);
        deployer_ = new OutrunDeployer(address(script));
        script.setOutrunDeployerForTest(address(deployer_));
    }

    function _configureSeason1Ethereum(bytes32 merkleRoot_) internal {
        script.setSeason1ClaimConfigForTest(
            merkleRoot_, SEASON1_EVM_SIGNER, SEASON1_VOUCHER_SIGNER, 0, 0, 185 ether, 160 ether, 25 ether, 300 ether
        );
    }

    function _configureSeason1Base() internal {
        // Voucher signer is deliberately zero: Base Sepolia must never read it.
        script.setSeason1ClaimConfigForTest(
            SEASON1_ROOT, SEASON1_EVM_SIGNER, address(0), 0, 0, 160 ether, 160 ether, 0, 0
        );
    }

    /// @dev Exercises the production env-backed configuration path in a single test so parallel
    ///      tests never race on process-wide environment variables.
    function _applySeason1Env() internal {
        vm.setEnv("SEASON1_MERKLE_ROOT", vm.toString(SEASON1_ROOT));
        vm.setEnv("SEASON1_EVM_SIGNER", vm.toString(SEASON1_EVM_SIGNER));
        vm.setEnv("SEASON1_VOUCHER_SIGNER", vm.toString(SEASON1_VOUCHER_SIGNER));
        vm.setEnv("SEASON1_START_TIME", "0");
        vm.setEnv("SEASON1_END_TIME", "0");
        vm.setEnv("SEASON1_ETHEREUM_MINT_CAP", vm.toString(uint256(185 ether)));
        vm.setEnv("SEASON1_BASE_MINT_CAP", vm.toString(uint256(160 ether)));
        vm.setEnv("SEASON1_ETHEREUM_CAMPAIGN_CAP", vm.toString(uint256(160 ether)));
        vm.setEnv("SEASON1_BASE_CAMPAIGN_CAP", vm.toString(uint256(160 ether)));
        vm.setEnv("SEASON1_VOUCHER_POOL_CAP", vm.toString(uint256(25 ether)));
        vm.setEnv("SEASON1_VOUCHER_MAX_CLAIM", vm.toString(uint256(300 ether)));
    }

    function _season1Credit(OutrunDeployer deployer_, uint256 nonce) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        return IOutrunDeployer(address(deployer_)).getDeployed(address(script), salt);
    }

    function _season1Distributor(OutrunDeployer deployer_, uint256 nonce) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));
        return IOutrunDeployer(address(deployer_)).getDeployed(address(script), salt);
    }

    function testSeason1ClaimRevertsOnUnsupportedChains() external {
        uint256[3] memory unsupported = [uint256(1), uint256(97), uint256(421614)];
        for (uint256 i = 0; i < unsupported.length; ++i) {
            vm.chainId(unsupported[i]);
            vm.expectRevert("SEASON1_UNSUPPORTED_CHAIN");
            script.deploySeason1ClaimForTest(11);
        }
    }

    function testSeason1ClaimRequiresExplicitDeploymentNonce() external {
        // The claim batch reads DEPLOYMENT_NONCE through this accessor and never falls back to 1.
        vm.setEnv("DEPLOYMENT_NONCE", "");
        vm.expectRevert("CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        script.claimDeploymentNonceForTest();
    }

    function testSeason1ClaimRevertsWhenDeploymentNonceIsZero() external {
        // A zero nonce would silently reuse the generation-1 CREATE3 salts.
        vm.setEnv("DEPLOYMENT_NONCE", "0");
        vm.expectRevert("CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        script.claimDeploymentNonceForTest();
    }

    function testSeason1ClaimRevertsWhenMerkleRootIsZero() external {
        _setupSeason1(11155111);
        script.setSeason1ClaimConfigForTest(
            bytes32(0), SEASON1_EVM_SIGNER, SEASON1_VOUCHER_SIGNER, 0, 0, 185 ether, 160 ether, 25 ether, 300 ether
        );

        vm.expectRevert("CLAIM_ZERO_MERKLE_ROOT");
        script.deploySeason1ClaimForTest(11);
    }

    function testSeason1ClaimRevertsWhenEvmSignerIsZero() external {
        _setupSeason1(11155111);
        script.setSeason1ClaimConfigForTest(
            SEASON1_ROOT, address(0), SEASON1_VOUCHER_SIGNER, 0, 0, 185 ether, 160 ether, 25 ether, 300 ether
        );

        vm.expectRevert("ZERO_EVM_SIGNER");
        script.deploySeason1ClaimForTest(11);
    }

    function testSeason1ClaimRevertsWhenVoucherSignerIsZeroOnEthereum() external {
        _setupSeason1(11155111);
        script.setSeason1ClaimConfigForTest(
            SEASON1_ROOT, SEASON1_EVM_SIGNER, address(0), 0, 0, 185 ether, 160 ether, 25 ether, 300 ether
        );

        vm.expectRevert("ZERO_VOUCHER_SIGNER");
        script.deploySeason1ClaimForTest(11);
    }

    function testSeason1ClaimSucceedsWhenVoucherSignerIsZeroOnBaseSepolia() external {
        // Base Sepolia has no voucher pool, so a zero voucher signer must not block the claim.
        (OutrunDeployer deployer_,) = _setupSeason1(84532);
        _configureSeason1Base();

        script.deploySeason1ClaimForTest(12);

        address credit = _season1Credit(deployer_, 12);
        assertEq(IERC20Metadata(credit).symbol(), "crUUSD");
        assertEq(polend.creditOf(UUSD), address(0), "claim does not touch POLend");
    }

    function testSeason1ClaimDeploysStandaloneOnEthereumSepoliaWithoutProductContracts() external {
        uint256 nonce = 11;
        (OutrunDeployer deployer_, MockGenesisCreditEndpoint endpoint_) = _setupSeason1(11155111);
        // Production env-backed configuration path; kept as the only test mutating SEASON1_* keys.
        _applySeason1Env();

        script.deploySeason1ClaimForTest(nonce);

        address credit = _season1Credit(deployer_, nonce);
        address distributor = _season1Distributor(deployer_, nonce);
        assertEq(IERC20Metadata(credit).name(), "Outrun Credit UUSD");
        assertEq(IERC20Metadata(credit).symbol(), "crUUSD");
        assertEq(IERC20Metadata(credit).decimals(), 18);
        assertEq(GenesisCredit(credit).owner(), address(script));
        assertEq(endpoint_.delegates(credit), address(script));
        assertEq(IGenesisCredit(credit).mintCap(distributor), 185 ether);
        assertEq(IGenesisCredit(credit).creditSinkCount(), 0, "airdrop deploy registers no sink");
        assertEq(polend.creditOf(UUSD), address(0), "airdrop deploy leaves POLend untouched");

        bytes32 wantPeer = bytes32(abi.encode(credit));
        assertEq(IOAppCore(credit).peers(40245), wantPeer);

        IGenesisCreditDistributor.MerkleCampaign memory campaign =
            GenesisCreditDistributor(distributor).getMerkleCampaign(1);
        assertEq(campaign.credit, credit);
        assertTrue(campaign.requireSigner);
        assertEq(campaign.signer, SEASON1_EVM_SIGNER);
        assertEq(campaign.merkleRoot, SEASON1_ROOT);
        assertEq(campaign.startTime, 0);
        assertEq(campaign.endTime, 0);
        assertEq(campaign.cap, 160 ether);
        assertFalse(campaign.paused);

        IGenesisCreditDistributor.VoucherPool memory pool = GenesisCreditDistributor(distributor).getVoucherPool(1);
        assertEq(pool.credit, credit);
        assertEq(pool.signer, SEASON1_VOUCHER_SIGNER);
        assertEq(pool.startTime, 0);
        assertEq(pool.endTime, 0);
        assertEq(pool.cap, 25 ether);
        assertEq(pool.maxClaimAmount, 300 ether);
        assertFalse(pool.paused);
    }

    function testSeason1Claim_UsesHarnessPeerOverrideWithoutReadingEnv() external {
        uint256 nonce = 11;
        address overridePeer = address(0xA1C0DE);
        (OutrunDeployer deployer_,) = _setupSeason1(11155111);
        _configureSeason1Ethereum(SEASON1_ROOT);
        script.setSeason1PeerCreditForTest(overridePeer);

        script.deploySeason1ClaimForTest(nonce);

        address credit = _season1Credit(deployer_, nonce);
        assertEq(IERC20Metadata(credit).name(), "Outrun Credit UUSD", "harness credit name");
        assertEq(IOAppCore(credit).peers(40245), bytes32(abi.encode(overridePeer)), "harness peer override stored");
    }

    function testSeason1ClaimDeploysWithoutVoucherPoolOnBaseSepolia() external {
        uint256 nonce = 12;
        (OutrunDeployer deployer_, MockGenesisCreditEndpoint endpoint_) = _setupSeason1(84532);
        // Voucher signer is configured as zero: Base Sepolia must never read or require it.
        _configureSeason1Base();

        script.deploySeason1ClaimForTest(nonce);

        address credit = _season1Credit(deployer_, nonce);
        address distributor = _season1Distributor(deployer_, nonce);
        assertEq(IERC20Metadata(credit).symbol(), "crUUSD");
        assertEq(endpoint_.delegates(credit), address(script));
        assertEq(IGenesisCredit(credit).mintCap(distributor), 160 ether);
        assertEq(IGenesisCredit(credit).creditSinkCount(), 0, "airdrop deploy registers no sink");
        assertEq(IOAppCore(credit).peers(40161), bytes32(abi.encode(credit)));
        assertEq(GenesisCreditDistributor(distributor).getVoucherPool(1).credit, address(0));

        IGenesisCreditDistributor.MerkleCampaign memory campaign =
            GenesisCreditDistributor(distributor).getMerkleCampaign(1);
        assertEq(campaign.credit, credit);
        assertEq(campaign.signer, SEASON1_EVM_SIGNER);
        assertEq(campaign.cap, 160 ether);
        assertFalse(campaign.paused);
    }

    function testSeason1ClaimRerunPreservesPauseStateAndSkipsWrites() external {
        uint256 nonce = 11;
        (OutrunDeployer deployer_,) = _setupSeason1(11155111);
        _configureSeason1Ethereum(SEASON1_ROOT);
        script.deploySeason1ClaimForTest(nonce);

        address distributor = _season1Distributor(deployer_, nonce);
        address credit = _season1Credit(deployer_, nonce);
        bytes32 wantPeer = bytes32(abi.encode(credit));
        IGenesisCreditDistributor.MerkleCampaign memory beforeCampaign =
            GenesisCreditDistributor(distributor).getMerkleCampaign(1);
        IGenesisCreditDistributor.VoucherPool memory beforePool =
            GenesisCreditDistributor(distributor).getVoucherPool(1);

        vm.prank(address(script));
        GenesisCreditDistributor(distributor).setMerkleCampaignPaused(1, true);
        vm.prank(address(script));
        GenesisCreditDistributor(distributor).setVoucherPoolPaused(1, true);

        vm.expectCall(address(credit), abi.encodeCall(IOAppCore.setPeer, (uint32(40245), wantPeer)), 0);
        vm.expectCall(
            address(distributor),
            abi.encodeWithSignature("updateMerkleCampaign(uint256,bytes32,address,uint64,uint64,uint256,bool)"),
            0
        );
        vm.expectCall(
            address(distributor),
            abi.encodeWithSignature("updateVoucherPool(uint256,address,uint64,uint64,uint256,uint256,bool)"),
            0
        );
        vm.expectCall(address(polend), abi.encodeWithSignature("setCredit(address,address)"), 0);
        vm.expectCall(address(credit), abi.encodeCall(IGenesisCredit.setMintCap, (distributor, uint256(185 ether))), 0);
        vm.expectCall(address(credit), abi.encodeCall(IGenesisCredit.setCreditSink, (address(polend), true)), 0);

        script.deploySeason1ClaimForTest(nonce);

        IGenesisCreditDistributor.MerkleCampaign memory afterCampaign =
            GenesisCreditDistributor(distributor).getMerkleCampaign(1);
        IGenesisCreditDistributor.VoucherPool memory afterPool = GenesisCreditDistributor(distributor).getVoucherPool(1);
        assertTrue(afterCampaign.paused, "campaign pause preserved");
        assertTrue(afterPool.paused, "pool pause preserved");
        assertEq(afterCampaign.credit, beforeCampaign.credit);
        assertEq(afterCampaign.merkleRoot, beforeCampaign.merkleRoot);
        assertEq(afterCampaign.signer, beforeCampaign.signer);
        assertEq(afterCampaign.startTime, beforeCampaign.startTime);
        assertEq(afterCampaign.endTime, beforeCampaign.endTime);
        assertEq(afterCampaign.cap, beforeCampaign.cap);
        assertEq(afterPool.credit, beforePool.credit);
        assertEq(afterPool.signer, beforePool.signer);
        assertEq(afterPool.startTime, beforePool.startTime);
        assertEq(afterPool.endTime, beforePool.endTime);
        assertEq(afterPool.cap, beforePool.cap);
        assertEq(afterPool.maxClaimAmount, beforePool.maxClaimAmount);
        assertEq(IGenesisCredit(credit).mintCap(distributor), 185 ether);
        assertEq(polend.creditOf(UUSD), address(0));
    }

    function testSeason1ClaimRerunRevertsWhenMerkleRootChanges() external {
        uint256 nonce = 11;
        _setupSeason1(11155111);
        _configureSeason1Ethereum(SEASON1_ROOT);
        script.deploySeason1ClaimForTest(nonce);

        _configureSeason1Ethereum(bytes32(uint256(0xA11CE)));
        vm.expectRevert("CLAIM_CAMPAIGN_ROOT_IMMUTABLE");
        script.deploySeason1ClaimForTest(nonce);
    }

    function testSeason1ClaimRevertsWhenSignersMatchOnEthereumSepolia() external {
        _setupSeason1(11155111);
        script.setSeason1ClaimConfigForTest(
            SEASON1_ROOT, SEASON1_EVM_SIGNER, SEASON1_EVM_SIGNER, 0, 0, 185 ether, 160 ether, 25 ether, 300 ether
        );

        vm.expectRevert("CLAIM_SIGNERS_MUST_DIFFER");
        script.deploySeason1ClaimForTest(11);
    }

    function testSeason1ClaimRevertsOnExistingNonCrUusdCredit() external {
        uint256 nonce = 11;
        (OutrunDeployer deployer_, MockGenesisCreditEndpoint endpoint_) = _setupSeason1(11155111);
        _configureSeason1Ethereum(SEASON1_ROOT);
        bytes32 creditSalt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        address expectedCredit = _season1Credit(deployer_, nonce);
        bytes memory creditCode = abi.encodePacked(
            type(GenesisCredit).creationCode,
            abi.encode("Outrun Credit UUSD", "cUUSD", address(endpoint_), address(script))
        );
        vm.prank(address(script));
        address credit = deployer_.deploy(creditSalt, creditCode);
        assertEq(credit, expectedCredit);

        vm.expectRevert("CLAIM_CREDIT_SYMBOL_MISMATCH");
        script.deploySeason1ClaimForTest(nonce);
    }

    function testSeason1ClaimRevertsWhenVoucherPoolExistsOnBaseSepolia() external {
        uint256 nonce = 12;
        (OutrunDeployer deployer_,) = _setupSeason1(84532);
        _configureSeason1Base();
        script.deploySeason1ClaimForTest(nonce);
        address distributor = _season1Distributor(deployer_, nonce);
        address credit = _season1Credit(deployer_, nonce);
        vm.prank(address(script));
        GenesisCreditDistributor(distributor).createVoucherPool(1, credit, address(0x50A1), 0, 0, 25 ether, 300 ether);

        vm.expectRevert("CLAIM_POOL_FORBIDDEN_ON_CHAIN");
        script.deploySeason1ClaimForTest(nonce);
    }

    function testSeason1ClaimRevertsWhenMintCapBelowCampaignPlusPool() external {
        _setupSeason1(11155111);
        script.setSeason1ClaimConfigForTest(
            SEASON1_ROOT, SEASON1_EVM_SIGNER, SEASON1_VOUCHER_SIGNER, 0, 0, 184 ether, 160 ether, 25 ether, 300 ether
        );

        vm.expectRevert("CLAIM_MINT_CAP_TOO_LOW");
        script.deploySeason1ClaimForTest(11);
    }

    // ---- One-way product wiring (`wire-credit`) ------------------------------------------------

    function testWireCreditToPolend_BindsMappingAndRegistersSinkIdempotently() external {
        MockGenesisCreditEndpoint endpoint = new MockGenesisCreditEndpoint();
        address credit = address(new GenesisCredit("Outrun Credit UUSD", "crUUSD", address(endpoint), address(script)));

        script.wireCreditToPolendForTest(address(polend), UUSD, credit);
        assertEq(polend.creditOf(UUSD), credit, "credit mapping bound");
        assertTrue(IGenesisCredit(credit).isCreditSink(address(polend)), "POLend registered as sink");
        assertEq(IGenesisCredit(credit).creditSinkCount(), 1, "one sink");

        // A second call is idempotent: the existing binding and sink are kept.
        script.wireCreditToPolendForTest(address(polend), UUSD, credit);
        assertEq(polend.creditOf(UUSD), credit, "mapping retained");
        assertEq(IGenesisCredit(credit).creditSinkCount(), 1, "sink not double-counted");
    }

    function testWireCreditToPolend_ReplacesExistingMapping() external {
        MockGenesisCreditEndpoint endpoint = new MockGenesisCreditEndpoint();
        address oldCredit = address(new GenesisCredit("Old Credit", "old", address(endpoint), address(script)));
        address newCredit = address(new GenesisCredit("New Credit", "new", address(endpoint), address(script)));
        polend.setCredit(UUSD, oldCredit);

        script.wireCreditToPolendForTest(address(polend), UUSD, newCredit);
        assertEq(polend.creditOf(UUSD), newCredit, "mapping replaced");
        assertTrue(IGenesisCredit(newCredit).isCreditSink(address(polend)), "new credit sink set");
        assertFalse(IGenesisCredit(oldCredit).isCreditSink(address(polend)), "old credit untouched");
    }

    function testWireCreditToPolend_RevertsOnZeroInputs() external {
        vm.expectRevert("WIRE_CREDIT_ZERO_INPUT");
        script.wireCreditToPolendForTest(address(0), UUSD, address(0x1));
        vm.expectRevert("WIRE_CREDIT_ZERO_INPUT");
        script.wireCreditToPolendForTest(address(polend), address(0), address(0x1));
        vm.expectRevert("WIRE_CREDIT_ZERO_INPUT");
        script.wireCreditToPolendForTest(address(polend), UUSD, address(0));
    }
}
