// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import {DeployGenesisCreditAirdrop} from "../../script/DeployGenesisCreditAirdrop.s.sol";
import {IOutrunDeployer} from "../../script/deployment/interfaces/IOutrunDeployer.sol";
import {OutrunDeployer} from "../../script/deployment/OutrunDeployer.sol";
import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {GenesisCreditDistributor} from "../../src/credit/GenesisCreditDistributor.sol";
import {IGenesisCredit} from "../../src/credit/interfaces/IGenesisCredit.sol";
import {IGenesisCreditDistributor} from "../../src/credit/interfaces/IGenesisCreditDistributor.sol";
import {POLendUpgradeable} from "../../src/polend/POLendUpgradeable.sol";
import {MockGenesisCreditEndpoint} from "../mocks/credit/MockGenesisCreditEndpoint.sol";

/// @notice Shared per-test harness config for the standalone airdrop script. Config is stored in
///         contract state instead of process env so tests run independently and can mutate a
///         single field.
abstract contract DeployGenesisCreditAirdropConfigHarness is DeployGenesisCreditAirdrop {
    address internal harnessOutrunDeployer;
    address internal harnessOwner;
    mapping(uint256 chainId => address endpoint) internal harnessEndpoints;
    mapping(uint256 chainId => uint32 endpointId) internal harnessEndpointIds;
    bytes32 internal harnessMerkleRoot;
    address internal harnessEvmSigner;
    address internal harnessVoucherSigner;
    uint64 internal harnessStartTime;
    uint64 internal harnessEndTime;
    uint256 internal harnessMintCap;
    uint256 internal harnessCampaignCap;
    uint256 internal harnessPoolCap;
    uint256 internal harnessMaxClaim;

    function setDeployerAndOwner(address outrunDeployer_, address owner_) external {
        harnessOutrunDeployer = outrunDeployer_;
        harnessOwner = owner_;
    }

    function setChain(uint256 chainId, address endpoint, uint32 endpointId) external {
        harnessEndpoints[chainId] = endpoint;
        harnessEndpointIds[chainId] = endpointId;
    }

    function setSeasonConfig(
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
        harnessMerkleRoot = merkleRoot_;
        harnessEvmSigner = evmSigner_;
        harnessVoucherSigner = voucherSigner_;
        harnessStartTime = startTime_;
        harnessEndTime = endTime_;
        harnessMintCap = mintCap_;
        harnessCampaignCap = campaignCap_;
        harnessPoolCap = poolCap_;
        harnessMaxClaim = maxClaim_;
    }

    function deployForTest(uint256 nonce) external {
        _deployStandaloneSeason1Airdrop(nonce);
    }

    function requireDeploymentNonceForTest() external view returns (uint256) {
        return _requirePositiveDeploymentNonce();
    }

    function _airdropOutrunDeployer() internal view override returns (address) {
        return harnessOutrunDeployer;
    }

    function _airdropOwner() internal view override returns (address) {
        return harnessOwner;
    }

    function _airdropLocalEndpoint() internal view override returns (address) {
        return harnessEndpoints[block.chainid];
    }

    function _airdropEndpointId(uint256 chainId) internal view override returns (uint32) {
        return harnessEndpointIds[chainId];
    }

    function _season1MerkleRoot() internal view override returns (bytes32) {
        return harnessMerkleRoot;
    }

    function _season1EvmSigner() internal view override returns (address) {
        return harnessEvmSigner;
    }

    function _season1VoucherSigner() internal view override returns (address) {
        return harnessVoucherSigner;
    }

    function _season1StartTime() internal view override returns (uint64) {
        return harnessStartTime;
    }

    function _season1EndTime() internal view override returns (uint64) {
        return harnessEndTime;
    }

    function _season1MintCap() internal view override returns (uint256) {
        return harnessMintCap;
    }

    function _season1CampaignCap() internal view override returns (uint256) {
        return harnessCampaignCap;
    }

    function _season1PoolCap() internal view override returns (uint256) {
        return harnessPoolCap;
    }

    function _season1MaxClaim() internal view override returns (uint256) {
        return harnessMaxClaim;
    }
}

/// @notice Local-config harness: overrides every getter, including the optional peer override
///         and the credit name, so process env never leaks into these tests.
contract DeployGenesisCreditAirdropHarness is DeployGenesisCreditAirdropConfigHarness {
    address internal harnessPeerCredit;
    string internal creditName = "Outrun Credit UUSD";

    function setPeerCredit(address peerCredit_) external {
        harnessPeerCredit = peerCredit_;
    }

    function setCreditName(string memory creditName_) external {
        creditName = creditName_;
    }

    function setBroadcastDeployer(address deployer_) external {
        deployer = deployer_;
    }

    function airdropDeployCallerForTest() external view returns (address) {
        return _airdropDeployCaller();
    }

    function deployAsBroadcasterForTest(uint256 nonce) external {
        vm.startPrank(deployer);
        _deployStandaloneSeason1Airdrop(nonce);
        vm.stopPrank();
    }

    function _season1PeerCredit() internal view override returns (address) {
        return harnessPeerCredit;
    }

    function _season1CreditName() internal view override returns (string memory) {
        return creditName;
    }
}

/// @notice Env-backed harness: reads the production peer override and credit name env vars while
///         every other getter stays local so concurrent process env cannot alter unrelated config.
contract DeployGenesisCreditAirdropEnvHarness is DeployGenesisCreditAirdropConfigHarness {}

contract DeployGenesisCreditAirdropTest is Test {
    uint256 internal constant ETH_SEPOLIA = 11155111;
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint32 internal constant ETH_EID = 40161;
    uint32 internal constant BASE_EID = 40245;
    uint256 internal constant EVM_SIGNER_KEY = 0xE5E1;
    uint256 internal constant VOUCHER_SIGNER_KEY = 0x50A0;
    address internal constant CLAIMANT = address(0xC1A1);
    address internal constant OTHER = address(0xB0B);
    uint256 internal constant MERKLE_AMOUNT = 100 ether;
    uint256 internal constant VOUCHER_AMOUNT = 10 ether;
    bytes32 internal constant VOUCHER_ID = keccak256("season1-voucher-1");
    uint256 internal constant MINT_CAP = 185 ether;
    uint256 internal constant CAMPAIGN_CAP = 160 ether;
    uint256 internal constant POOL_CAP = 25 ether;
    uint256 internal constant MAX_CLAIM = 300 ether;

    DeployGenesisCreditAirdropHarness internal script;
    OutrunDeployer internal outrunDeployer;
    MockGenesisCreditEndpoint internal endpoint;
    bytes32 internal merkleRoot;

    function setUp() external {
        vm.chainId(ETH_SEPOLIA);
        address evmSigner = vm.addr(EVM_SIGNER_KEY);
        address voucherSigner = vm.addr(VOUCHER_SIGNER_KEY);
        require(evmSigner != voucherSigner, "signer keys must differ");
        merkleRoot = _leaf(CLAIMANT, MERKLE_AMOUNT);

        script = new DeployGenesisCreditAirdropHarness();
        endpoint = new MockGenesisCreditEndpoint();
        outrunDeployer = new OutrunDeployer(address(script));
        script.setDeployerAndOwner(address(outrunDeployer), address(script));
        script.setChain(ETH_SEPOLIA, address(endpoint), ETH_EID);
        script.setChain(BASE_SEPOLIA, address(endpoint), BASE_EID);
        script.setSeasonConfig(merkleRoot, evmSigner, voucherSigner, 0, 0, MINT_CAP, CAMPAIGN_CAP, POOL_CAP, MAX_CLAIM);
    }

    function test_DeployAndClaimMerkleAndVoucher_WithoutProductsOrSinks() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);

        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);
        assertGt(credit.code.length, 0, "credit deployed");
        assertGt(distributor.code.length, 0, "distributor deployed");
        assertEq(IERC20Metadata(credit).name(), "Outrun Credit UUSD");
        assertEq(IERC20Metadata(credit).symbol(), "crUUSD");
        assertEq(IERC20Metadata(credit).decimals(), 18);
        assertEq(GenesisCredit(credit).owner(), address(script));
        assertEq(endpoint.delegates(credit), address(script));
        assertEq(GenesisCreditDistributor(distributor).owner(), address(script));
        assertEq(IGenesisCredit(credit).mintCap(distributor), MINT_CAP);
        assertEq(IGenesisCredit(credit).creditSinkCount(), 0, "no sink registered");
        assertEq(IOAppCorePeers(credit, BASE_EID), bytes32(abi.encode(credit)), "peer configured");

        _assertCampaign(distributor, credit, false);
        _assertPool(distributor, credit, false);

        // No product contract (UUSD, POLend, registry) exists anywhere in this fixture.
        uint256 deadline = block.timestamp + 1 days;
        _claimMerkle(credit, distributor, CLAIMANT, MERKLE_AMOUNT, deadline, EVM_SIGNER_KEY);
        assertEq(GenesisCredit(credit).balanceOf(CLAIMANT), MERKLE_AMOUNT, "merkle minted credit");

        _claimVoucher(credit, distributor, CLAIMANT, VOUCHER_AMOUNT, deadline, VOUCHER_SIGNER_KEY);
        assertEq(GenesisCredit(credit).balanceOf(CLAIMANT), MERKLE_AMOUNT + VOUCHER_AMOUNT, "voucher minted");

        vm.prank(CLAIMANT);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.NonSinkTransfer.selector, CLAIMANT, OTHER));
        GenesisCredit(credit).transfer(OTHER, 1 ether);
        assertEq(GenesisCredit(credit).balanceOf(CLAIMANT), MERKLE_AMOUNT + VOUCHER_AMOUNT);
        assertEq(GenesisCredit(credit).balanceOf(OTHER), 0);
    }

    function test_DeployOnBaseSepolia_ClaimsMerkleWithoutVoucherPool() external {
        vm.chainId(BASE_SEPOLIA);
        script.setSeasonConfig(merkleRoot, vm.addr(EVM_SIGNER_KEY), address(0), 0, 0, 160 ether, CAMPAIGN_CAP, 0, 0);

        script.deployForTest(12);

        address credit = _predictedCredit(12);
        address distributor = _predictedDistributor(12);
        assertEq(IGenesisCredit(credit).mintCap(distributor), 160 ether);
        assertEq(IOAppCorePeers(credit, ETH_EID), bytes32(abi.encode(credit)));
        _assertCampaign(distributor, credit, false);
        assertEq(GenesisCreditDistributor(distributor).getVoucherPool(1).credit, address(0), "no voucher pool");

        _claimMerkle(credit, distributor, CLAIMANT, MERKLE_AMOUNT, block.timestamp + 1 days, EVM_SIGNER_KEY);
        assertEq(GenesisCredit(credit).balanceOf(CLAIMANT), MERKLE_AMOUNT);

        vm.prank(CLAIMANT);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.NonSinkTransfer.selector, CLAIMANT, OTHER));
        GenesisCredit(credit).transfer(OTHER, 1 ether);
    }

    function test_RerunSameNonce_PreservesPauseAndRootWithoutMutation() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);

        vm.startPrank(address(script));
        GenesisCreditDistributor(distributor).setMerkleCampaignPaused(1, true);
        GenesisCreditDistributor(distributor).setVoucherPoolPaused(1, true);
        vm.stopPrank();

        vm.expectCall(
            distributor,
            abi.encodeWithSignature("updateMerkleCampaign(uint256,bytes32,address,uint64,uint64,uint256,bool)"),
            0
        );
        vm.expectCall(
            distributor,
            abi.encodeWithSignature("updateVoucherPool(uint256,address,uint64,uint64,uint256,uint256,bool)"),
            0
        );
        script.deployForTest(nonce);

        IGenesisCreditDistributor.MerkleCampaign memory campaign =
            GenesisCreditDistributor(distributor).getMerkleCampaign(1);
        IGenesisCreditDistributor.VoucherPool memory pool = GenesisCreditDistributor(distributor).getVoucherPool(1);
        assertTrue(campaign.paused, "campaign pause preserved");
        assertTrue(pool.paused, "pool pause preserved");
        assertEq(campaign.merkleRoot, merkleRoot, "campaign root unchanged");
        assertEq(pool.credit, credit, "pool credit unchanged");
        assertEq(IGenesisCredit(credit).creditSinkCount(), 0, "still no sink");

        // Changing the configured root cannot overwrite an existing campaign root.
        script.setSeasonConfig(
            bytes32(uint256(0xA11CE)),
            vm.addr(EVM_SIGNER_KEY),
            vm.addr(VOUCHER_SIGNER_KEY),
            0,
            0,
            MINT_CAP,
            CAMPAIGN_CAP,
            POOL_CAP,
            MAX_CLAIM
        );
        vm.expectRevert("CLAIM_CAMPAIGN_ROOT_IMMUTABLE");
        script.deployForTest(nonce);
    }

    function test_RerunSameNonce_RevertsWhenMintCapDrifts() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);

        vm.prank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, MINT_CAP - 1 ether);
        vm.expectRevert("CLAIM_MINT_CAP_MISMATCH");
        script.deployForTest(nonce);

        vm.prank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, MINT_CAP + 1 ether);
        vm.expectRevert("CLAIM_MINT_CAP_MISMATCH");
        script.deployForTest(nonce);
    }

    function test_RerunSameNonce_RevertsWhenPeerDrifts() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);

        vm.prank(address(script));
        IOAppCoreLite(credit).setPeer(BASE_EID, bytes32(uint256(0xDEAD)));

        vm.expectRevert("CLAIM_PEER_MISMATCH");
        script.deployForTest(nonce);
    }

    function test_RerunSameNonce_RevertsWhenCreditNameDrifts() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);

        script.setCreditName("Renamed Credit");
        vm.expectRevert("CLAIM_CREDIT_NAME_MISMATCH");
        script.deployForTest(nonce);
    }

    function test_RerunSameNonce_RevertsWhenMintCapRevokedToZero() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);

        vm.prank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, 0);

        vm.expectRevert("CLAIM_MINT_CAP_MISMATCH");
        script.deployForTest(nonce);
        assertEq(IGenesisCredit(credit).mintCap(distributor), 0, "revoked mintCap stays zero");
    }

    function test_RerunSameNonce_RevertsWhenPeerRevokedToZero() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);

        vm.prank(address(script));
        IOAppCoreLite(credit).setPeer(BASE_EID, bytes32(0));

        vm.expectRevert("CLAIM_PEER_MISMATCH");
        script.deployForTest(nonce);
        assertEq(IOAppCorePeers(credit, BASE_EID), bytes32(0), "revoked peer stays zero");
    }

    function test_RerunSameNonce_RevertsWhenAlreadyMintedAndMintCapRevoked() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);

        _claimMerkle(credit, distributor, CLAIMANT, MERKLE_AMOUNT, block.timestamp + 1 days, EVM_SIGNER_KEY);
        assertEq(IGenesisCredit(credit).minted(distributor), MERKLE_AMOUNT, "distributor mint recorded");

        // Minted activity alone keeps a matching cap valid on rerun.
        script.deployForTest(nonce);
        assertEq(IGenesisCredit(credit).mintCap(distributor), MINT_CAP, "matching cap stays live");

        vm.prank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, 0);

        vm.expectRevert("CLAIM_MINT_CAP_MISMATCH");
        script.deployForTest(nonce);
        assertEq(IGenesisCredit(credit).mintCap(distributor), 0, "revoked mintCap stays zero");
        assertEq(IGenesisCredit(credit).minted(distributor), MERKLE_AMOUNT, "mint history preserved");
    }

    function test_RerunSameNonce_RevertsWhenMintedWithoutCampaignAndConfigRevoked() external {
        uint256 nonce = 11;
        address credit = _predictedCredit(nonce);
        address distributor = _predictedDistributor(nonce);
        bytes32 creditSalt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        bytes32 distributorSalt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));

        vm.startPrank(address(script));
        address deployedCredit = outrunDeployer.deploy(
            creditSalt,
            abi.encodePacked(
                type(GenesisCredit).creationCode,
                abi.encode("Outrun Credit UUSD", "crUUSD", address(endpoint), address(script))
            )
        );
        address deployedDistributor = outrunDeployer.deploy(
            distributorSalt, abi.encodePacked(type(GenesisCreditDistributor).creationCode, abi.encode(address(script)))
        );
        IGenesisCredit(credit).setMintCap(distributor, MINT_CAP);
        IOAppCoreLite(credit).setPeer(BASE_EID, bytes32(abi.encode(credit)));
        GenesisCreditDistributor(distributor)
            .createVoucherPool(1, credit, vm.addr(VOUCHER_SIGNER_KEY), 0, 0, POOL_CAP, MAX_CLAIM);
        vm.stopPrank();

        assertEq(deployedCredit, credit, "manual credit matches predicted CREATE3 address");
        assertEq(deployedDistributor, distributor, "manual distributor matches predicted CREATE3 address");

        _claimVoucher(credit, distributor, CLAIMANT, VOUCHER_AMOUNT, block.timestamp + 1 days, VOUCHER_SIGNER_KEY);

        assertEq(GenesisCreditDistributor(distributor).getMerkleCampaign(1).credit, address(0), "campaign absent");
        assertGt(IGenesisCredit(credit).minted(distributor), 0, "distributor minted without a campaign");

        vm.prank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, 0);

        vm.expectRevert("CLAIM_MINT_CAP_MISMATCH");
        script.deployForTest(nonce);
        assertEq(IGenesisCredit(credit).mintCap(distributor), 0, "revoked mintCap stays zero");

        vm.startPrank(address(script));
        IGenesisCredit(credit).setMintCap(distributor, MINT_CAP);
        IOAppCoreLite(credit).setPeer(BASE_EID, bytes32(0));
        vm.stopPrank();

        vm.expectRevert("CLAIM_PEER_MISMATCH");
        script.deployForTest(nonce);
        assertEq(IOAppCorePeers(credit, BASE_EID), bytes32(0), "revoked peer stays zero");
    }

    function test_ExplicitPeerCreditOverride_SetsAndVerifiesRemotePeer() external {
        uint256 nonce = 11;
        address remoteCredit = address(0xA1C0DE);
        script.setPeerCredit(remoteCredit);
        script.deployForTest(nonce);
        address credit = _predictedCredit(nonce);

        assertEq(
            IOAppCorePeers(credit, BASE_EID),
            bytes32(abi.encode(remoteCredit)),
            "remote peer override stored instead of local credit"
        );

        script.deployForTest(nonce);

        script.setPeerCredit(address(0xFA11));
        vm.expectRevert("CLAIM_PEER_MISMATCH");
        script.deployForTest(nonce);
    }

    function test_RevertWhen_OwnerDiffersFromDeployCaller() external {
        uint256 nonce = 11;
        script.setDeployerAndOwner(address(outrunDeployer), OTHER);

        vm.expectRevert("CLAIM_OWNER_NOT_SIGNER");
        script.deployForTest(nonce);

        assertEq(_predictedCredit(nonce).code.length, 0, "credit not deployed");
        assertEq(_predictedDistributor(nonce).code.length, 0, "distributor not deployed");
    }

    function test_EnvBackedPeerCreditAndName_UsedByEnvHarnessAndIsolatedFromLocalHarness() external {
        address envPeer = address(0xDEAD);
        vm.setEnv("SEASON1_PEER_CREDIT", vm.toString(envPeer));
        vm.setEnv("SEASON1_CREDIT_NAME", "Custom Season 1 Credit");

        uint256 localNonce = 11;
        script.deployForTest(localNonce);
        address localCredit = _predictedCredit(localNonce);
        string memory localName = IERC20Metadata(localCredit).name();
        bytes32 localPeer = IOAppCorePeers(localCredit, BASE_EID);

        (string memory customName, address customCredit, bytes32 customPeer) = _deployEnvHarnessAndRead(12);

        vm.setEnv("SEASON1_PEER_CREDIT", "");
        vm.setEnv("SEASON1_CREDIT_NAME", "");
        (string memory emptyName, address emptyCredit, bytes32 emptyPeer) = _deployEnvHarnessAndRead(13);

        // Restore process env before assertions so a failing assertion cannot leak dirty state.
        vm.setEnv("SEASON1_PEER_CREDIT", "");
        vm.setEnv("SEASON1_CREDIT_NAME", "");

        assertEq(localName, "Outrun Credit UUSD", "local harness ignores env credit name");
        assertEq(localPeer, bytes32(abi.encode(localCredit)), "local harness ignores env peer");
        assertEq(customName, "Custom Season 1 Credit", "env harness reads SEASON1_CREDIT_NAME");
        assertEq(customPeer, bytes32(abi.encode(envPeer)), "env harness reads SEASON1_PEER_CREDIT");
        assertEq(emptyName, "Outrun Credit UUSD", "empty env credit name falls back to default");
        assertEq(emptyPeer, bytes32(abi.encode(emptyCredit)), "empty env peer falls back to local credit");
        assertTrue(customCredit != address(0), "env credit deployed");
    }

    function _deployEnvHarnessAndRead(uint256 nonce)
        internal
        returns (string memory creditName, address credit, bytes32 peer)
    {
        DeployGenesisCreditAirdropEnvHarness envScript = new DeployGenesisCreditAirdropEnvHarness();
        OutrunDeployer envOutrunDeployer = new OutrunDeployer(address(envScript));
        envScript.setDeployerAndOwner(address(envOutrunDeployer), address(envScript));
        envScript.setChain(ETH_SEPOLIA, address(endpoint), ETH_EID);
        envScript.setChain(BASE_SEPOLIA, address(endpoint), BASE_EID);
        envScript.setSeasonConfig(
            merkleRoot,
            vm.addr(EVM_SIGNER_KEY),
            vm.addr(VOUCHER_SIGNER_KEY),
            0,
            0,
            MINT_CAP,
            CAMPAIGN_CAP,
            POOL_CAP,
            MAX_CLAIM
        );
        envScript.deployForTest(nonce);

        bytes32 creditSalt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        credit = IOutrunDeployer(address(envOutrunDeployer)).getDeployed(address(envScript), creditSalt);
        return (IERC20Metadata(credit).name(), credit, IOAppCorePeers(credit, BASE_EID));
    }

    function test_DeployCallerUsesNonZeroBroadcasterAndEnforcesOwnerMatch() external {
        uint256 nonce = 11;
        address broadcaster = address(0xB0B);
        assertEq(script.airdropDeployCallerForTest(), address(script), "zero deployer falls back to script");

        script.setBroadcastDeployer(broadcaster);
        assertEq(script.airdropDeployCallerForTest(), broadcaster, "non-zero deployer becomes deploy caller");

        vm.expectRevert("CLAIM_OWNER_NOT_SIGNER");
        script.deployForTest(nonce);

        OutrunDeployer broadcasterDeployer = new OutrunDeployer(broadcaster);
        script.setDeployerAndOwner(address(broadcasterDeployer), broadcaster);
        script.deployAsBroadcasterForTest(nonce);

        bytes32 creditSalt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        bytes32 distributorSalt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));
        address credit = IOutrunDeployer(address(broadcasterDeployer)).getDeployed(broadcaster, creditSalt);
        address distributor = IOutrunDeployer(address(broadcasterDeployer)).getDeployed(broadcaster, distributorSalt);
        assertGt(credit.code.length, 0, "credit deployed at broadcaster namespace");
        assertGt(distributor.code.length, 0, "distributor deployed at broadcaster namespace");
        assertEq(GenesisCredit(credit).owner(), broadcaster, "credit owner is broadcaster");
        assertEq(GenesisCreditDistributor(distributor).owner(), broadcaster, "distributor owner is broadcaster");
    }

    function test_MultipleNoncesProduceDifferentAddresses() external {
        script.deployForTest(11);
        address credit11 = _predictedCredit(11);
        address distributor11 = _predictedDistributor(11);
        script.deployForTest(12);
        address credit12 = _predictedCredit(12);
        address distributor12 = _predictedDistributor(12);

        assertTrue(credit11 != address(0) && credit12 != address(0));
        assertTrue(distributor11 != address(0) && distributor12 != address(0));
        assertTrue(credit11 != credit12, "different nonce yields different credit address");
        assertTrue(distributor11 != distributor12, "different nonce yields different distributor address");
    }

    function test_SameNonceProducesSameAddressesAcrossEnabledChains() external {
        uint256 nonce = 11;
        uint256 snapshot = vm.snapshotState();

        script.deployForTest(nonce);
        address ethCredit = _predictedCredit(nonce);
        address ethDistributor = _predictedDistributor(nonce);
        assertGt(ethCredit.code.length, 0);

        vm.revertToState(snapshot);
        vm.chainId(BASE_SEPOLIA);
        script.setSeasonConfig(merkleRoot, vm.addr(EVM_SIGNER_KEY), address(0), 0, 0, 160 ether, CAMPAIGN_CAP, 0, 0);
        script.deployForTest(nonce);
        address baseCredit = _predictedCredit(nonce);
        address baseDistributor = _predictedDistributor(nonce);

        assertEq(baseCredit, ethCredit, "credit address is cross-chain deterministic");
        assertEq(baseDistributor, ethDistributor, "distributor address is cross-chain deterministic");
    }

    function test_ProductWiringAfterAirdropEnablesSinkTransfers() external {
        uint256 nonce = 11;
        script.deployForTest(nonce);
        address creditAddress = _predictedCredit(nonce);
        GenesisCredit credit = GenesisCredit(creditAddress);
        uint256 deadline = block.timestamp + 1 days;
        _claimMerkle(creditAddress, _predictedDistributor(nonce), CLAIMANT, MERKLE_AMOUNT, deadline, EVM_SIGNER_KEY);

        MockERC20 uusd = new MockERC20("UUSD", "UUSD", 18);
        POLendUpgradeable polendImpl = new POLendUpgradeable();
        POLendUpgradeable polend = POLendUpgradeable(
            address(
                new ERC1967Proxy(
                    address(polendImpl),
                    abi.encodeCall(
                        POLendUpgradeable.initialize,
                        (address(script), 1e17, 10e18, address(0xBEEF), address(0x1111), address(0x2222), 10000)
                    )
                )
            )
        );

        vm.prank(CLAIMANT);
        vm.expectRevert(abi.encodeWithSelector(IGenesisCredit.NonSinkTransfer.selector, CLAIMANT, address(polend)));
        credit.transfer(address(polend), 1 ether);

        vm.startPrank(address(script));
        polend.setCredit(address(uusd), creditAddress);
        credit.setCreditSink(address(polend), true);
        vm.stopPrank();

        assertEq(polend.creditOf(address(uusd)), creditAddress, "POLend credit mapping");
        assertTrue(credit.isCreditSink(address(polend)), "POLend credit sink");
        assertEq(credit.creditSinkCount(), 1, "one sink");

        vm.prank(CLAIMANT);
        credit.transfer(address(polend), 1 ether);
        assertEq(credit.balanceOf(address(polend)), 1 ether, "sink-directed transfer succeeds");
    }

    function test_DeploymentNonceMustBeExplicitPositive() external {
        vm.setEnv("DEPLOYMENT_NONCE", "");
        vm.expectRevert("CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        script.requireDeploymentNonceForTest();

        vm.setEnv("DEPLOYMENT_NONCE", "0");
        vm.expectRevert("CLAIM_DEPLOYMENT_NONCE_REQUIRED");
        script.requireDeploymentNonceForTest();

        vm.setEnv("DEPLOYMENT_NONCE", "11");
        assertEq(script.requireDeploymentNonceForTest(), 11);
    }

    function _predictedCredit(uint256 nonce) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce));
        return IOutrunDeployer(address(outrunDeployer)).getDeployed(address(script), salt);
    }

    function _predictedDistributor(uint256 nonce) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked("GenesisCreditDistributor", nonce));
        return IOutrunDeployer(address(outrunDeployer)).getDeployed(address(script), salt);
    }

    function _leaf(address account, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, amount))));
    }

    function _claimMerkle(
        address credit,
        address distributorAddress,
        address account,
        uint256 amount,
        uint256 deadline,
        uint256 signerKey
    ) internal {
        GenesisCreditDistributor distributor = GenesisCreditDistributor(distributorAddress);
        bytes32 structHash =
            keccak256(abi.encode(distributor.MERKLE_CLAIM_TYPEHASH(), uint256(1), credit, account, deadline));
        bytes32 digest = MessageHashUtils.toTypedDataHash(distributor.domainSeparator(), structHash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        bytes32[] memory proof = new bytes32[](0);
        vm.prank(account);
        distributor.claimMerkle(1, amount, proof, account, deadline, abi.encodePacked(r, s, v));
    }

    function _claimVoucher(
        address credit,
        address distributorAddress,
        address account,
        uint256 amount,
        uint256 deadline,
        uint256 signerKey
    ) internal {
        GenesisCreditDistributor distributor = GenesisCreditDistributor(distributorAddress);
        bytes32 structHash = keccak256(
            abi.encode(distributor.VOUCHER_CLAIM_TYPEHASH(), uint256(1), VOUCHER_ID, credit, account, amount, deadline)
        );
        bytes32 digest = MessageHashUtils.toTypedDataHash(distributor.domainSeparator(), structHash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        vm.prank(account);
        distributor.claimVoucher(1, VOUCHER_ID, amount, account, deadline, abi.encodePacked(r, s, v));
    }

    function _assertCampaign(address distributorAddress, address credit, bool expectedPaused) internal view {
        IGenesisCreditDistributor.MerkleCampaign memory campaign =
            GenesisCreditDistributor(distributorAddress).getMerkleCampaign(1);
        assertEq(campaign.credit, credit);
        assertTrue(campaign.requireSigner);
        assertEq(campaign.signer, vm.addr(EVM_SIGNER_KEY));
        assertEq(campaign.merkleRoot, merkleRoot);
        assertEq(campaign.startTime, 0);
        assertEq(campaign.endTime, 0);
        assertEq(campaign.cap, CAMPAIGN_CAP);
        assertEq(campaign.paused, expectedPaused);
    }

    function _assertPool(address distributorAddress, address credit, bool expectedPaused) internal view {
        IGenesisCreditDistributor.VoucherPool memory pool =
            GenesisCreditDistributor(distributorAddress).getVoucherPool(1);
        assertEq(pool.credit, credit);
        assertEq(pool.signer, vm.addr(VOUCHER_SIGNER_KEY));
        assertEq(pool.startTime, 0);
        assertEq(pool.endTime, 0);
        assertEq(pool.cap, POOL_CAP);
        assertEq(pool.maxClaimAmount, MAX_CLAIM);
        assertEq(pool.paused, expectedPaused);
    }

    function IOAppCorePeers(address credit, uint32 eid) internal view returns (bytes32) {
        return IOAppCoreLite(credit).peers(eid);
    }
}

interface IOAppCoreLite {
    function peers(uint32 eid) external view returns (bytes32);

    function setPeer(uint32 eid, bytes32 peer) external;
}
