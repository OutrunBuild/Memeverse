// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {
    DeployReferralRegistry,
    ImplementationBuild,
    OwnerCall,
    RegistryConfig
} from "../../script/DeployReferralRegistry.s.sol";
import {IOutrunDeployer} from "../../script/deployment/interfaces/IOutrunDeployer.sol";
import {OutrunDeployer} from "../../script/deployment/OutrunDeployer.sol";
import {Create3AddressLib} from "../../script/deployment/Create3AddressLib.sol";
import {IMemeverseReferralRegistry} from "../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../src/referral/MemeverseReferralRegistryUpgradeable.sol";

import {ReferralHookMock} from "../mocks/referral/ReferralHookMock.sol";
import {MemeverseReferralRegistryUpgradeableV2} from "../mocks/upgrade/MemeverseReferralRegistryUpgradeableV2.sol";

// The address the harness sends the line a deployment check prints to, as a static call that carries the
// line, so that a test can expect that call. A plain comment: a file-level constant takes no NatSpec.
address constant CHECK_LINE_SINK = address(0x5001);

/// @title DeployReferralRegistryHarness
/// @notice Runs the script against a per-test environment instead of the process environment, keeps the
///         artifact lines the batches print in place of printing them, sends the line a deployment check
///         prints to an address a test can expect a call to, and exposes the salt seeds and the CREATE3
///         proxy derivation the tests need to reproduce a consumed salt.
/// @dev The tests of one contract run in parallel on one shared process environment, so a value that
///      differs per test would leak between two of them. The environment here is storage: every test has
///      its own.
contract DeployReferralRegistryHarness is DeployReferralRegistry {
    mapping(string => string) private env;
    string[] private printed;

    /// @notice Sets one variable of the harness environment. An empty value is an unset variable.
    /// @param envVar Variable name.
    /// @param value Variable value.
    function setEnv(string memory envVar, string memory value) external {
        env[envVar] = value;
    }

    /// @notice Reads one variable of the harness environment.
    /// @param envVar Variable name.
    /// @return value Variable value, empty when unset.
    function envOf(string memory envVar) external view returns (string memory value) {
        value = env[envVar];
    }

    /// @notice Makes `key` the broadcaster, in place of the `PRIVATE_KEY` variable.
    /// @param key Private key the batches sign with.
    function usePrivateKey(uint256 key) external {
        privateKey = key;
        deployer = vm.rememberKey(key);
    }

    /// @notice Runs `run()` as if `BATCH` were `batch`.
    /// @dev One call from the test: nothing sits between a test's `vm.expectRevert` and the batch, so the
    ///      revert the test expects is the batch's own.
    /// @param batch Batch name, `referral` or `referralwire`.
    function runBatch(string calldata batch) external {
        env["BATCH"] = batch;
        this.run();
    }

    function exposedImplementationSaltSeed() external pure returns (bytes memory) {
        return SALT_SEED_REGISTRY_IMPLEMENTATION;
    }

    function exposedProxySaltSeed() external pure returns (bytes memory) {
        return SALT_SEED_REGISTRY_PROXY;
    }

    function exposedCreate3ProxyAddress(IOutrunDeployer outrunDeployer, address deployerNamespace, bytes32 salt)
        external
        pure
        returns (address)
    {
        return Create3AddressLib.create3ProxyAddress(outrunDeployer, deployerNamespace, salt);
    }

    /// @notice The artifact lines the batches printed since the last `clearPrintedLines`, in printing order.
    /// @return lines The lines, two per `referral` batch that ran.
    function printedLines() external view returns (string[] memory lines) {
        lines = printed;
    }

    /// @notice Forgets the lines printed so far.
    function clearPrintedLines() external {
        delete printed;
    }

    /// @notice Owner calls the `referralwire` batch lists for `registry` when the hook to bind is
    ///         `hookAddress`: what a run hands to an owner who is not the broadcaster.
    /// @param registry Registry proxy.
    /// @param hookAddress Hook to bind.
    /// @return calls The pending owner calls, the hook binding first while the Registry is unbound.
    function exposedPendingWiringCalls(address registry, address hookAddress)
        external
        view
        returns (OwnerCall[] memory calls)
    {
        RegistryConfig memory config = _loadRegistryConfig();
        config.hook = hookAddress;
        return _pendingWiringCalls(registry, config);
    }

    /// @notice How the script reads the code on chain at `implementation` relative to its own build.
    /// @param implementation Address whose code is read.
    /// @return build The script's reading of that code.
    function exposedImplementationBuild(address implementation) external view returns (ImplementationBuild build) {
        build = _implementationBuildOf(implementation);
    }

    /// @notice How the script locates the compiler metadata in a creation code, on an input a test built.
    /// @param creationCode Bytes the script scans from their end.
    /// @return metadataHash `keccak256` of the metadata block the script found; zero when it found none.
    /// @return found Whether the script found a metadata block.
    function exposedMetadataHashIn(bytes calldata creationCode)
        external
        pure
        returns (bytes32 metadataHash, bool found)
    {
        return _metadataHashIn(creationCode);
    }

    /// @dev Serves the harness environment to the script.
    function _env(string memory envVar) internal view override returns (string memory value) {
        value = env[envVar];
    }

    /// @dev Keeps an artifact line in place of printing it: console output cannot be read back.
    function _logLine(string memory line) internal override {
        printed.push(line);
    }

    /// @dev Makes the line a deployment check prints observable without keeping it. A check is a view, so
    ///      this override is a view too and cannot write the line into storage as `_logLine` does: the line
    ///      is sent to the sink as a static call, and a test expects that call.
    function _logCheckLine(string memory line) internal view override {
        (bool delivered,) = CHECK_LINE_SINK.staticcall(bytes(line));
        delivered;
    }
}

/// @title DeployReferralRegistryTest
/// @notice Runs the two batches of the Registry deployment script against a real OutrunDeployer, the
///         production Registry, and a stand-in for the hook.
contract DeployReferralRegistryTest is Test {
    /// @dev What the binding report reads off a hook proxy: the implementation of its ERC-1967 slot, and
    ///      its three facets.
    struct HookIdentity {
        address implementation;
        address swapFacet;
        address dynamicFeeFacet;
        address settlementFacet;
    }

    uint256 internal constant CHAIN_ID_BSC_TESTNET = 97;
    uint256 internal constant DEPLOYER_KEY = 0xA11CE;
    uint256 internal constant NONCE = 1;

    address internal constant REGISTRAR_A = address(0x1002);
    address internal constant REGISTRAR_B = address(0x1003);
    /// @dev A registrar added to the environment after the `referral` batch.
    address internal constant LATE_REGISTRAR = address(0x1007);
    /// @dev A Registry other than the one under test, which a hook is made to point at.
    address internal constant ANOTHER_REGISTRY = address(0x1004);
    /// @dev An owner that does not hold the broadcasting key, standing in for a multisig.
    address internal constant MULTISIG = address(0x1006);
    /// @dev An address that carries no code.
    address internal constant WITHOUT_CODE = address(0x2001);
    /// @dev Another implementation the hook reports after an upgrade, and another facet after a replacement.
    address internal constant UPGRADED_HOOK_IMPLEMENTATION = address(0x3005);
    address internal constant REPLACEMENT_FACET = address(0x3006);

    /// @dev The two notes the deployment puts on the implementation line, spelled out here so that a test
    ///      does not read them off the script.
    string internal constant NOTE_ANOTHER_SOURCE =
        "built from a different source state than this run: this batch never replaces the code of a deployed Registry, that is an owner upgrade";
    string internal constant NOTE_NO_METADATA =
        "its code ends in no compiler metadata, so it is no build of this implementation: this batch never replaces the code of a deployed Registry, that is an owner upgrade";

    bytes32 internal constant OWNER_CALL_PENDING_TOPIC = keccak256("OwnerCallPending(address,bytes)");

    /// @dev The artifact names the deployment prints one line for.
    string internal constant REGISTRY_NAME = "MemeverseReferralRegistry";
    string internal constant IMPLEMENTATION_NAME = "MemeverseReferralRegistryImplementation";

    /// @dev What the hook stand-in reports from the start of every test.
    HookIdentity internal hookIdentity;

    DeployReferralRegistryHarness internal script;
    OutrunDeployer internal outrunDeployer;
    ReferralHookMock internal hook;
    MockERC20 internal uusd;
    MockERC20 internal ueth;
    MockERC20 internal ubnb;
    address internal deployer;

    function setUp() external {
        vm.chainId(CHAIN_ID_BSC_TESTNET);
        deployer = vm.addr(DEPLOYER_KEY);
        hook = new ReferralHookMock();
        // UUSD has 6 decimals like a stablecoin; UETH and UBNB have 18 like the coins they wrap.
        uusd = new MockERC20("UUSD", "UUSD", 6);
        ueth = new MockERC20("UETH", "UETH", 18);
        ubnb = new MockERC20("UBNB", "UBNB", 18);
        outrunDeployer = new OutrunDeployer(deployer);
        script = new DeployReferralRegistryHarness();
        // The hook stand-in is neither a proxy nor does it have facets, and the binding report reads both.
        hookIdentity = HookIdentity({
            implementation: address(0x3001),
            swapFacet: address(0x3002),
            dynamicFeeFacet: address(0x3003),
            settlementFacet: address(0x3004)
        });
        _setWhatTheHookRuns(address(hook), hookIdentity);

        // The batches run as `deployer`, which owns the OutrunDeployer and, through OWNER, the Registry.
        script.usePrivateKey(DEPLOYER_KEY);
        script.setEnv("OUTRUN_DEPLOYER", vm.toString(address(outrunDeployer)));
        script.setEnv("DEPLOYMENT_NONCE", vm.toString(NONCE));
        script.setEnv("OWNER", vm.toString(deployer));
        script.setEnv("UUSD", vm.toString(address(uusd)));
        script.setEnv("UETH", vm.toString(address(ueth)));
        script.setEnv("UBNB", vm.toString(address(ubnb)));
        script.setEnv("REFERRAL_REGISTRARS", string.concat(vm.toString(REGISTRAR_A), ",", vm.toString(REGISTRAR_B)));
        script.setEnv("MEMEVERSE_UNISWAP_HOOK", vm.toString(address(hook)));
    }

    // -----------------------------------------------------------------
    // `referral` batch: deployment and configuration
    // -----------------------------------------------------------------

    function test_Deploy_LandsAtThePredictedAddressesAndInitializesTheOwner() external {
        address predictedImplementation = _predictedImplementation();
        address predictedProxy = _predictedProxy();
        _assertNothingDeployed();

        _runReferral();

        assertGt(predictedImplementation.code.length, 0, "implementation not at the predicted address");
        assertGt(predictedProxy.code.length, 0, "proxy not at the predicted address");
        assertEq(IMemeverseReferralRegistry(predictedProxy).owner(), deployer);
        assertEq(
            address(uint160(uint256(vm.load(predictedProxy, ERC1967Utils.IMPLEMENTATION_SLOT)))),
            predictedImplementation
        );
        // The implementation refuses any initialization, and so does the already initialized proxy.
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        MemeverseReferralRegistryCore(predictedImplementation).initialize(MULTISIG);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        MemeverseReferralRegistryCore(predictedProxy).initialize(MULTISIG);
    }

    function test_Deploy_ConfiguresRegistrarsWhenTheBroadcasterIsTheOwner() external {
        address registry = _predictedProxy();
        vm.recordLogs();

        _runReferral();

        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertTrue(registryContract.isRegistrar(REGISTRAR_A));
        assertTrue(registryContract.isRegistrar(REGISTRAR_B));
        // Activity thresholds need a bound hook, so the referral batch leaves them for referralwire.
        assertEq(registryContract.activityThreshold(address(uusd)), 0);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);
        assertEq(_pendingOwnerCallLogs().length, 0, "nothing is left to the owner");
    }

    function testFuzz_Deploy_ConvertsTheThresholdsByTheTokenDecimals(uint256 decimals) external {
        decimals = bound(decimals, 2, 36);
        MockERC20 usd = new MockERC20("UUSD", "UUSD", uint8(decimals));
        MockERC20 eth = new MockERC20("UETH", "UETH", uint8(decimals));
        MockERC20 bnb = new MockERC20("UBNB", "UBNB", uint8(decimals));
        script.setEnv("UUSD", vm.toString(address(usd)));
        script.setEnv("UETH", vm.toString(address(eth)));
        script.setEnv("UBNB", vm.toString(address(bnb)));

        _runReferral();
        address registry = _predictedProxy();
        hook.setReferralRegistry(registry);
        hook.setProtocolFeeCurrency(Currency.wrap(address(usd)), true);
        hook.setProtocolFeeCurrency(Currency.wrap(address(eth)), true);
        hook.setProtocolFeeCurrency(Currency.wrap(address(bnb)), true);
        _runWire();

        IMemeverseReferralRegistry registryContract = _registry();
        assertEq(registryContract.activityThreshold(address(usd)), 35 * uint256(10) ** decimals);
        assertEq(registryContract.activityThreshold(address(eth)), 2 * uint256(10) ** (decimals - 2));
        assertEq(registryContract.activityThreshold(address(bnb)), 5 * uint256(10) ** (decimals - 2));
    }

    function test_Deploy_SkipsACurrencyWhoseVariableIsUnsetOrZero() external {
        script.setEnv("UETH", "");
        script.setEnv("UBNB", vm.toString(address(0)));
        address registry = _deployReferralBatch();

        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertEq(registryContract.activityThreshold(address(uusd)), 0);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);

        _runWire();

        assertEq(registryContract.activityThreshold(address(uusd)), 35e6);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);
    }

    /// @dev The `.env` pin names the Registry that was deployed, so the hook batch is pointed at it and
    ///      not at another address.
    function test_Deploy_ReportsTheRegistryPinTheHookDeploymentReads() external {
        _runReferral();

        assertEq(
            script.registryEnvLine(_predictedProxy()),
            string.concat("MEMEVERSE_REFERRAL_REGISTRY=", vm.toString(_predictedProxy()))
        );
    }

    function test_Deploy_ReRunSkipsEveryCompletedWrite() external {
        _runReferral();
        bytes32 implementationCodehash = _predictedImplementation().codehash;
        _pinDeployedCodehashes();

        _forbidCompletedWrites();
        vm.recordLogs();
        _runReferral();

        assertEq(_predictedImplementation().codehash, implementationCodehash);
        assertEq(_pendingOwnerCallLogs().length, 0, "nothing is left to the owner");
    }

    /// @dev A run was interrupted after its implementation went on chain. The implementation there is this
    ///      build's, which the run checks first: its metadata is the one of a copy of this build deployed
    ///      at another address. With the pinned codehash equal to the code on chain, the run reuses the
    ///      implementation and deploys only the proxy.
    function test_Deploy_ResumesFromAnAlreadyDeployedImplementation() external {
        address implementation = _deployInterruptedImplementation();
        bytes32 implementationCodehash = implementation.codehash;
        // What the build check compares, read without the script: the code on chain ends with the metadata
        // of this build, wherever a copy of it is deployed. The script reads that code as this build's,
        // which it only does when the metadata it finds in its own creation code is the same.
        assertEq(
            _metadataHash(implementation.code),
            _metadataHashOfThisBuild(),
            "the metadata of this build is the same at another address"
        );
        assertTrue(
            script.exposedImplementationBuild(implementation) == ImplementationBuild.Same,
            "the script reads the code on chain as this build's"
        );
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementationCodehash));
        // The implementation must not be deployed a second time.
        (bytes32 implementationSalt,) = script.predictRegistryImplementation(_outrun(), deployer, NONCE);
        vm.mockCallRevert(
            address(outrunDeployer),
            abi.encodeCall(IOutrunDeployer.deploy, (implementationSalt, _implementationCreationCode())),
            _mustNotBeCalled()
        );

        _runReferral();

        string[] memory printed = script.printedLines();
        _assertPrintedArtifactLine(printed, IMPLEMENTATION_NAME, implementation, "reused");
        _assertPrintedArtifactLine(printed, REGISTRY_NAME, _predictedProxy(), "deployed");
        assertEq(_predictedImplementation().codehash, implementationCodehash, "implementation was replaced");
        address proxy = _predictedProxy();
        assertGt(proxy.code.length, 0, "proxy was not deployed");
        assertEq(IMemeverseReferralRegistry(proxy).owner(), deployer);
        assertTrue(IMemeverseReferralRegistry(proxy).isRegistrar(REGISTRAR_A));
        assertEq(IMemeverseReferralRegistry(proxy).activityThreshold(address(uusd)), 0);
    }

    /// @dev A fresh deployment prints one machine-readable line per artifact, and the codehash on the line
    ///      is the one of the runtime code that landed: what a re-run must pin to reuse the artifact.
    function test_Deploy_AFreshDeploymentPrintsTheCodehashOfTheCodeItPutsOnChain() external {
        _runReferral();

        string[] memory printed = script.printedLines();
        _assertPrintedArtifactLine(printed, IMPLEMENTATION_NAME, _predictedImplementation(), "deployed");
        _assertPrintedArtifactLine(printed, REGISTRY_NAME, _predictedProxy(), "deployed");
    }

    /// @dev The operator's flow after a complete run: pin the codehash each artifact's line printed, then
    ///      run again at the same nonce. Both artifacts are reused, nothing is deployed a second time, each
    ///      line says `reused` and nothing else, because both artifacts are this build's, and nothing is
    ///      left to the owner.
    function test_Deploy_SameNonceReRunReusesBothArtifactsUnderThePrintedCodehash() external {
        _runReferral();
        _pinPrintedCodehashes(script.printedLines());

        _forbidCompletedWrites();
        script.clearPrintedLines();
        vm.recordLogs();
        _runReferral();

        string[] memory printed = script.printedLines();
        _assertPrintedArtifactLine(printed, IMPLEMENTATION_NAME, _predictedImplementation(), "reused");
        _assertPrintedArtifactLine(printed, REGISTRY_NAME, _predictedProxy(), "reused");
        assertEq(_pendingOwnerCallLogs().length, 0, "nothing is left to the owner");
    }

    function test_Deploy_WithAnOwnerWhoIsNotTheBroadcasterInitializesAndLeavesTheOwnerCalls() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        address registry = _predictedProxy();
        vm.recordLogs();

        _runReferral();

        assertEq(IMemeverseReferralRegistry(registry).owner(), MULTISIG, "initialize keeps the configured owner");
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        // The broadcaster made no owner-only call, so nothing is configured.
        assertFalse(registryContract.isRegistrar(REGISTRAR_A));
        assertFalse(registryContract.isRegistrar(REGISTRAR_B));
        assertEq(registryContract.activityThreshold(address(uusd)), 0);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);

        // Every skipped registrar call is reported, in deployment order, with the calldata the owner submits.
        // Activity thresholds need a bound hook, so the referral batch does not report or write them.
        Vm.Log[] memory logs = _pendingOwnerCallLogs();
        assertEq(logs.length, 2);
        _assertPendingCall(
            logs[0], registry, abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (REGISTRAR_A, true))
        );
        _assertPendingCall(
            logs[1], registry, abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (REGISTRAR_B, true))
        );

        // The owner submits exactly the reported calldata, which completes the registrar configuration.
        for (uint256 i = 0; i < logs.length; i++) {
            vm.prank(MULTISIG);
            (bool success,) = registry.call(abi.decode(logs[i].data, (bytes)));
            assertTrue(success, "owner could not submit the reported call");
        }
        assertTrue(registryContract.isRegistrar(REGISTRAR_A));
        assertTrue(registryContract.isRegistrar(REGISTRAR_B));
        assertEq(registryContract.activityThreshold(address(uusd)), 0);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);

        // A re-run finds nothing left to do and reports nothing.
        _pinDeployedCodehashes();
        vm.recordLogs();
        _forbidCompletedWrites();
        _runReferral();
        assertEq(_pendingOwnerCallLogs().length, 0);
    }

    // -----------------------------------------------------------------
    // `referral` batch: refused environments
    // -----------------------------------------------------------------

    function test_RevertWhen_BatchIsUnknown() external {
        script.setEnv("BATCH", "referralwire-typo");

        vm.expectRevert(abi.encodeWithSelector(DeployReferralRegistry.UnknownBatch.selector, "referralwire-typo"));
        script.run();
    }

    function test_RevertWhen_OwnerIsMissing() external {
        script.setEnv("OWNER", "");

        vm.expectRevert(abi.encodeWithSelector(DeployReferralRegistry.MissingEnvVariable.selector, "OWNER"));
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_DeploymentNonceIsMissing() external {
        script.setEnv("DEPLOYMENT_NONCE", "");

        vm.expectRevert(abi.encodeWithSelector(DeployReferralRegistry.MissingEnvVariable.selector, "DEPLOYMENT_NONCE"));
        _runReferral();
    }

    /// @dev No contract of the deployment can send the Registry's owner calls, so `owner` is refused on a
    ///      fresh run and on a re-run alike. The refusal costs nothing: nothing is on chain afterwards, and
    ///      the same nonce still deploys both artifacts under a usable owner.
    function test_RevertWhen_OwnerIsTheRegistryItself() external {
        _assertOwnerIsUnusable(_predictedProxy());
    }

    /// @dev The implementation has no code that sends a call: owned by it, the Registry could never be
    ///      configured, bound or upgraded.
    function test_RevertWhen_OwnerIsTheRegistryImplementation() external {
        _assertOwnerIsUnusable(_predictedImplementation());
    }

    function test_RevertWhen_OwnerIsTheOutrunDeployer() external {
        _assertOwnerIsUnusable(address(outrunDeployer));
    }

    function test_RevertWhen_OutrunDeployerHasNoCode() external {
        script.setEnv("OUTRUN_DEPLOYER", vm.toString(WITHOUT_CODE));

        // The typed getDeployed call on the codeless deployer fails closed with an empty revert.
        vm.expectRevert(bytes(""));
        _runReferral();
    }

    function test_RevertWhen_CurrencyHasNoCode() external {
        script.setEnv("UUSD", vm.toString(WITHOUT_CODE));

        // The typed decimals() call on the codeless currency fails closed with an empty revert.
        vm.expectRevert(bytes(""));
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_CurrencyDecimalsAreUnsupported() external {
        vm.mockCall(address(uusd), abi.encodeWithSignature("decimals()"), abi.encode(uint8(40)));

        vm.expectRevert(
            abi.encodeWithSelector(DeployReferralRegistry.CurrencyDecimalsUnsupported.selector, address(uusd), 40)
        );
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_ThresholdRoundsToZero() external {
        // 0.02 of a 1-decimals token is 0.2 base units, which rounds down to a zero threshold.
        MockERC20 oneDecimalEth = new MockERC20("UETH", "UETH", 1);
        script.setEnv("UETH", vm.toString(address(oneDecimalEth)));

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyThresholdRoundsToZero.selector, address(oneDecimalEth), "UETH"
            )
        );
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_TwoCurrencyVariablesNameTheSameToken() external {
        script.setEnv("UETH", vm.toString(address(uusd)));

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.DuplicateThresholdCurrency.selector, address(uusd), "UETH", "UUSD"
            )
        );
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_RegistrarListHasAnEmptyEntry() external {
        script.setEnv("REFERRAL_REGISTRARS", string.concat(vm.toString(REGISTRAR_A), ","));

        vm.expectRevert(abi.encodeWithSelector(DeployReferralRegistry.InvalidRegistrarEntry.selector, ""));
        _runReferral();
        _assertNothingDeployed();
    }

    function test_RevertWhen_Create3SaltIsAlreadyConsumed() external {
        (bytes32 implementationSalt,) = script.predictRegistryImplementation(_outrun(), deployer, NONCE);
        address create3Proxy = script.exposedCreate3ProxyAddress(_outrun(), deployer, implementationSalt);
        vm.etch(create3Proxy, hex"01");

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistrySaltConsumed.selector,
                script.exposedImplementationSaltSeed(),
                implementationSalt,
                create3Proxy
            )
        );
        _runReferral();
        _assertNothingDeployed();
    }

    /// @dev The implementation made it on chain in an earlier run, but the proxy's CREATE3 proxy slot was
    ///      then spent by a failed inner deployment: at this nonce the proxy can never land at its
    ///      predicted address.
    function test_RevertWhen_TheProxySaltIsAlreadyConsumed() external {
        address implementation = _deployInterruptedImplementation();
        bytes32 implementationCodehash = implementation.codehash;
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementationCodehash));
        (bytes32 proxySalt,) = script.predictRegistryProxy(_outrun(), deployer, NONCE);
        address create3Proxy = script.exposedCreate3ProxyAddress(_outrun(), deployer, proxySalt);
        vm.etch(create3Proxy, hex"01");

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistrySaltConsumed.selector,
                script.exposedProxySaltSeed(),
                proxySalt,
                create3Proxy
            )
        );
        _runReferral();

        assertEq(_predictedImplementation().codehash, implementationCodehash, "the implementation was touched");
        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed");
    }

    /// @dev An artifact a re-run finds on chain must have a pinned codehash; an empty or zero variable is no
    ///      pin. After an interrupted run only the implementation is on chain, so only its pin is asked for,
    ///      and the proxy is not put on top of an unchecked implementation. After a complete run both pins
    ///      are asked for.
    function test_RevertWhen_AReusedArtifactHasNoPinnedCodehash() external {
        address implementation = _deployInterruptedImplementation();
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
        bytes memory implementationNotPinned = abi.encodeWithSelector(
            DeployReferralRegistry.RegistryExpectedCodehashNotSet.selector, "EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH"
        );

        _runReferralExpectingRevert(implementationNotPinned);
        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed on top of an unchecked implementation");

        // An empty variable, then a zero value: neither is a pin.
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", "");
        _runReferralExpectingRevert(implementationNotPinned);
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(bytes32(0)));
        _runReferralExpectingRevert(implementationNotPinned);

        // The proxy pin is not asked for while the proxy is not on chain: with the implementation pinned,
        // the run resumes and deploys the proxy.
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementation.codehash));
        vm.clearMockedCalls();
        _runReferral();

        // Complete deployment: the proxy is on chain and has no pin.
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
        _runReferralExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryExpectedCodehashNotSet.selector, "EXPECTED_REGISTRY_PROXY_CODEHASH"
            )
        );
    }

    /// @dev A run was interrupted after its implementation went on chain, and the code there is not the one
    ///      the operator pinned for this run. The run refuses before any write instead of putting the proxy
    ///      on top of that code, and the refusal costs nothing: once the code on chain is pinned, the same
    ///      nonce resumes.
    function test_RevertWhen_TheImplementationOnChainIsNotThePinnedCode() external {
        address implementation = _deployInterruptedImplementation();
        bytes32 codehashOnChain = implementation.codehash;
        bytes32 pinnedCodehash = _codehashOfAnotherBuild();
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(pinnedCodehash));
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());

        _runReferralExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryCodehashMismatch.selector,
                implementation,
                pinnedCodehash,
                codehashOnChain
            )
        );

        assertEq(_predictedImplementation().codehash, codehashOnChain, "the code on chain was replaced");
        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed on top of the implementation");

        // The refusal spent no salt: with the code on chain pinned, the same nonce resumes.
        vm.clearMockedCalls();
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(codehashOnChain));
        _runReferral();
        assertGt(_predictedProxy().code.length, 0, "the refusal spent the proxy salt");
    }

    /// @dev A run was interrupted after its implementation went on chain, then the sources changed. The
    ///      operator still holds the codehash the interrupted run printed, so the pin matches the code on
    ///      chain. That code is not what the current build compiles to, so the run refuses before any write
    ///      instead of putting the proxy of the new build on top of the old implementation. Another leaf of
    ///      the Registry core, compiled from another source file, stands for the earlier build.
    function test_RevertWhen_TheImplementationOnChainIsNotOfThisBuild() external {
        address implementation = _deployImplementationOfAnotherBuild();
        assertEq(implementation, _predictedImplementation(), "the earlier build lands at the predicted address");
        // The operator pins the code on chain, which is what the output of the interrupted run printed.
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementation.codehash));
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());

        // What this build compiles to, read off a copy of it: the error carries the same hashes, which
        // pins that the script reads the same metadata off its own creation code.
        bytes32 expectedMetadataHash = _metadataHashOfThisBuild();
        bytes32 actualMetadataHash = _metadataHash(implementation.code);
        assertNotEq(expectedMetadataHash, actualMetadataHash, "precondition: the two builds carry another metadata");
        assertTrue(
            script.exposedImplementationBuild(implementation) == ImplementationBuild.Other,
            "the script reads the code on chain as another build's"
        );
        _runReferralExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryImplementationBuildMismatch.selector,
                implementation,
                expectedMetadataHash,
                actualMetadataHash
            )
        );

        // Nothing was deployed: the proxy is missing, and its salt is still free.
        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed on top of another build's implementation");
        (bytes32 proxySalt,) = script.predictRegistryProxy(_outrun(), deployer, NONCE);
        assertEq(
            script.exposedCreate3ProxyAddress(_outrun(), deployer, proxySalt).code.length,
            0,
            "the refusal consumed the proxy salt"
        );

        // The refusal cost nothing: under a new nonce this build deploys both of its artifacts. The check is
        // made only on code that is already on chain.
        vm.clearMockedCalls();
        script.setEnv("DEPLOYMENT_NONCE", vm.toString(NONCE + 1));
        _runReferral();
        assertGt(_predictedImplementation().code.length, 0, "this build's implementation was not deployed");
        assertGt(_predictedProxy().code.length, 0, "this build's proxy was not deployed");
    }

    /// @dev The Registry is on chain, deployed from another source state, and the broadcaster is not its
    ///      owner. The run puts no proxy on anything: it reuses both artifacts under their pins, deploys
    ///      nothing, and reports the owner configuration that is missing, as on any re-run. A deployed
    ///      Registry keeps its code, which only an owner upgrade replaces, so the run does not refuse: the
    ///      implementation line says that the code on chain was built from another source state.
    function test_Deploy_ADeployedRegistryBuiltFromAnotherSourceIsReusedAndSaysSo() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        (address implementation, address registry) = _deployRegistryOfAnotherBuild();
        bytes32 implementationCodehash = implementation.codehash;
        _pinCodehashes(implementationCodehash, registry.codehash);
        // Any deployment makes the run revert with the sentinel.
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
        vm.recordLogs();

        _runReferral();

        // The pending registrar calls are reported in deployment order, and nothing was written.
        Vm.Log[] memory logs = _pendingOwnerCallLogs();
        assertEq(logs.length, 2, "two registrars are left to the owner");
        _assertPendingCall(
            logs[1], registry, abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (REGISTRAR_B, true))
        );
        assertEq(implementation.codehash, implementationCodehash, "the implementation was replaced");

        // The artifact lines: the plain one for the Registry, the one with the note for the implementation.
        string[] memory printed = script.printedLines();
        assertEq(printed.length, 2, "one line per artifact");
        _assertPrintedArtifactLine(printed, REGISTRY_NAME, registry, "reused");
        assertEq(
            _lineOf(printed, IMPLEMENTATION_NAME), _implementationLineWithTheNote(implementation, NOTE_ANOTHER_SOURCE)
        );
    }

    /// @dev The code on chain at the predicted implementation address does not end in compiler metadata: it
    ///      is too short to carry the metadata length, states a zero length, or states a length longer than
    ///      the code can hold. Whatever is deployed there, it is not the implementation of this build, so the
    ///      run refuses before any write even when the operator pinned that code.
    function test_RevertWhen_TheCodeOnChainAtTheImplementationEndsInNoMetadata() external {
        address implementation = _predictedImplementation();

        // One byte: shorter than the two bytes that carry the metadata length.
        vm.etch(implementation, hex"00");
        _assertImplementationReuseRefused(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryImplementationMetadataUnreadable.selector, implementation, 0, 1
            )
        );

        // Two zero bytes: a metadata length of zero.
        vm.etch(implementation, hex"0000");
        _assertImplementationReuseRefused(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryImplementationMetadataUnreadable.selector, implementation, 0, 2
            )
        );

        // Four bytes whose last two claim 0x0304 bytes of metadata.
        vm.etch(implementation, hex"01020304");
        _assertImplementationReuseRefused(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryImplementationMetadataUnreadable.selector, implementation, 0x0304, 4
            )
        );

        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed on top of code without metadata");
    }

    /// @dev The same creation code deployed twice gives two runtime codes with different hashes: the
    ///      constructor writes `address(this)` into the runtime code, at two 32-byte positions. A run can
    ///      therefore not check the implementation on chain against a reference copy deployed elsewhere,
    ///      which is why the build check of a re-run compares the compiler metadata, which does not depend
    ///      on the address.
    function test_TheImplementationRuntimeCodeEmbedsItsOwnAddress() external {
        MemeverseReferralRegistryUpgradeable first = new MemeverseReferralRegistryUpgradeable();
        MemeverseReferralRegistryUpgradeable second = new MemeverseReferralRegistryUpgradeable();

        assertNotEq(address(first).codehash, address(second).codehash, "same creation code, another runtime code");
        bytes memory codeOfFirst = address(first).code;
        bytes memory codeOfSecond = address(second).code;
        assertEq(codeOfFirst.length, codeOfSecond.length, "same creation code, another runtime code length");

        // With every position that holds the first contract's own address replaced by the second contract's
        // address, the first runtime code is the second one, byte for byte.
        bytes32 ownAddressOfFirst = bytes32(uint256(uint160(address(first))));
        bytes32 ownAddressOfSecond = bytes32(uint256(uint160(address(second))));
        uint256 positions;
        for (uint256 start = 0; start + 32 <= codeOfFirst.length; start++) {
            if (!_holdsWord(codeOfFirst, start, ownAddressOfFirst)) continue;
            _writeWord(codeOfFirst, start, ownAddressOfSecond);
            positions++;
            // The positions lie apart: the next one does not start inside the one just replaced.
            start += 31;
        }

        assertEq(positions, 2, "positions in the runtime code that hold the contract's own address");
        assertEq(codeOfFirst, codeOfSecond, "the runtime codes differ by more than the embedded address");
    }

    // -----------------------------------------------------------------
    // Compiler metadata locator
    // -----------------------------------------------------------------

    /// @dev The creation code of the implementation is its deploying code, then its runtime code with the
    ///      metadata at the end, then a short tail. A tail can read as a metadata block longer than the
    ///      real one: its last two bytes state a length that reaches back to the first byte of the real
    ///      metadata, which opens a CBOR map, and the block so read holds the `solc` marker, because it
    ///      covers the real metadata. It is the first candidate from the end, and it is passed over
    ///      because its last entry is not the compiler version. The locator returns the hash of the real
    ///      block.
    function test_Locator_TakesTheMetadataUnderATailThatReadsAsAMetadataBlock() external {
        bytes memory metadata = _metadataBlockOfThisBuild();
        bytes memory filler = bytes.concat(hex"0102030405060708090a0b0c0d0e0f10");

        // Control: the block, with its length in two bytes after it, is found.
        (bytes32 foundHash, bool found) =
            script.exposedMetadataHashIn(bytes.concat(filler, metadata, _twoBytes(metadata.length)));
        assertTrue(found, "the metadata block was not found");
        assertEq(foundHash, keccak256(metadata));

        // The tail: zero bytes, closed by a length that reaches from the end of the creation code back to
        // the first byte of the metadata.
        uint256 decoyLength = metadata.length + 32;
        bytes memory tail = bytes.concat(new bytes(30), _twoBytes(decoyLength));
        bytes memory withTail = bytes.concat(filler, metadata, _twoBytes(metadata.length), tail);

        // The block the tail states opens a CBOR map and holds the `solc` marker: all a block used to need
        // to be read as the metadata.
        assertTrue(
            _readsLooselyAsMetadata(withTail, filler.length, decoyLength),
            "precondition: the tail reads as a metadata block"
        );

        (foundHash, found) = script.exposedMetadataHashIn(withTail);
        assertTrue(found, "the metadata block was not found under the tail");
        assertEq(foundHash, keccak256(metadata), "the locator returned the block the tail states");
    }

    /// @dev Code without a metadata block: the locator finds none and returns no hash. This case is not
    ///      evidence of the entry-anchored rule: a loose locator, too, finds nothing here, because the input
    ///      holds no `solc` marker at all.
    function test_Locator_FindsNothingInCodeWithoutAMetadataBlock() external {
        // A runtime code that returns zero bytes, and a block that opens a CBOR map without the entry of
        // the compiler version, closed by its length.
        bytes memory mapWithoutTheVersion = bytes.concat(hex"a2646970667358221220", new bytes(32));
        bytes[2] memory codes = [
            bytes.concat(hex"602a60005260206000f3"),
            bytes.concat(mapWithoutTheVersion, _twoBytes(mapWithoutTheVersion.length))
        ];
        for (uint256 i = 0; i < codes.length; i++) {
            (bytes32 metadataHash, bool found) = script.exposedMetadataHashIn(codes[i]);
            assertFalse(found, "a metadata block was found where there is none");
            assertEq(metadataHash, bytes32(0));
        }
    }

    /// @dev The `solc` marker inside a block does not make the block the metadata: the block has to end
    ///      with that entry, the byte string it declares filling the block to its end. A version entry
    ///      that declares more bytes than the block holds after it, and a block that carries bytes after
    ///      the entry, are both passed over; the marker being nowhere else, nothing is found. Precondition
    ///      of each input: the block is a metadata block to the loose, entry-unaware rule, so the new rule
    ///      is what rejects it.
    function test_Locator_RequiresTheBlockToEndWithTheCompilerVersion() external {
        bytes memory metadata = _metadataBlockOfThisBuild();

        // The header of the version entry is the fourth byte from the end of the block. It is made to
        // declare six bytes, where the block holds three.
        bytes memory longerVersion = _copyRange(metadata, 0, metadata.length);
        longerVersion[metadata.length - 4] = 0x46;

        // Four bytes after the version entry, inside the block.
        bytes memory trailingBytes = bytes.concat(metadata, hex"deadbeef");

        bytes[2] memory codes = [
            bytes.concat(longerVersion, _twoBytes(longerVersion.length)),
            bytes.concat(trailingBytes, _twoBytes(trailingBytes.length))
        ];
        for (uint256 i = 0; i < codes.length; i++) {
            uint256 statedLength =
                (uint256(uint8(codes[i][codes[i].length - 2])) << 8) | uint256(uint8(codes[i][codes[i].length - 1]));
            assertTrue(
                _readsLooselyAsMetadata(codes[i], 0, statedLength),
                "precondition: the loose rule reads the input as a metadata block"
            );
            (bytes32 metadataHash, bool found) = script.exposedMetadataHashIn(codes[i]);
            assertFalse(found, "a block that does not end with the compiler version was taken for the metadata");
            assertEq(metadataHash, bytes32(0));
        }
    }

    /// @dev The deployment-profile mis-hit shape. The real metadata block follows a byte that opens a CBOR
    ///      map, and a 32-byte tail follows the block's length bytes: the two bytes at tail offsets 25 and
    ///      26 state a length that starts a candidate block at that map byte and reaches over the real
    ///      block, `solc` marker included. The loose rule accepts that candidate and, scanning from the
    ///      end, takes it first; the anchored rule passes it over because it does not end with the version
    ///      entry, and finds the real block.
    function test_Locator_TakesTheRealMetadataOverATailCandidateThatStartsAtAMapByte() external {
        bytes memory metadata = _metadataBlockOfThisBuild();
        bytes memory filler = bytes.concat(hex"600160005260206000f3", hex"a0");

        // The candidate block starts at the filler's last byte, the map byte. Its two length bytes are the
        // tail's offsets 25 and 26, so the block covers the map byte, the real block, the real block's two
        // length bytes and the first 25 tail bytes.
        uint256 candidateLength = metadata.length + 28;
        assertLt(candidateLength, 256, "the candidate length fits the low byte written here");
        bytes memory tail = new bytes(32);
        tail[26] = bytes1(uint8(candidateLength));
        bytes memory withTail = bytes.concat(filler, metadata, _twoBytes(metadata.length), tail);

        assertTrue(
            _readsLooselyAsMetadata(withTail, filler.length - 1, candidateLength),
            "precondition: the loose rule reads the tail candidate as a metadata block"
        );
        // The entry-unaware locator scans from the end and takes the first block that passes its checks:
        // that is the tail candidate, not the real block, so the old rule picks the wrong block here.
        (uint256 looseStart,, bool looseFound) = _looseLocatorBlock(withTail);
        assertTrue(looseFound, "precondition: the entry-unaware locator finds a block");
        assertEq(looseStart, filler.length - 1, "precondition: the entry-unaware locator takes the tail candidate");

        (bytes32 metadataHash, bool found) = script.exposedMetadataHashIn(withTail);
        assertTrue(found, "the real metadata block was not found");
        assertEq(metadataHash, keccak256(metadata), "the locator returned the tail candidate");
    }

    /// @dev A complete deployment is re-run with a pin that is not the code on chain: once for the
    ///      implementation, once for the proxy. Each run refuses before any write; with both pins right the
    ///      re-run passes and, every write being forbidden, sends none.
    function test_RevertWhen_ACompleteDeploymentIsNotThePinnedCode() external {
        _runReferral();
        address implementation = _predictedImplementation();
        address registry = _predictedProxy();
        bytes32 pinnedCodehash = _codehashOfAnotherBuild();
        script.setEnv("EXPECTED_REGISTRY_PROXY_CODEHASH", vm.toString(registry.codehash));
        _forbidCompletedWrites();

        // The implementation on chain is not the pinned code.
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(pinnedCodehash));
        _runReferralExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryCodehashMismatch.selector,
                implementation,
                pinnedCodehash,
                implementation.codehash
            )
        );

        // The proxy on chain is not the pinned code.
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementation.codehash));
        script.setEnv("EXPECTED_REGISTRY_PROXY_CODEHASH", vm.toString(pinnedCodehash));
        _runReferralExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryCodehashMismatch.selector, registry, pinnedCodehash, registry.codehash
            )
        );

        // Both pins are the code on chain.
        script.setEnv("EXPECTED_REGISTRY_PROXY_CODEHASH", vm.toString(registry.codehash));
        _runReferral();
    }

    function test_RevertWhen_ExistingRegistryOwnerDiffersFromTheEnv() external {
        _runReferral();
        address registry = _predictedProxy();
        script.setEnv("OWNER", vm.toString(MULTISIG));

        vm.expectRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistryOwnerMismatch.selector, registry, MULTISIG, deployer)
        );
        _runReferral();
    }

    // -----------------------------------------------------------------
    // `referralwire` batch
    // -----------------------------------------------------------------

    function test_Wire_BindsTheHook() external {
        address registry = _deployReferralBatch();
        vm.expectCall(registry, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));

        _runWire();

        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertEq(registryContract.hook(), address(hook));
        assertEq(registryContract.epochStart(), block.timestamp);
        assertEq(hook.referralRegistry(), registry);
        assertEq(registryContract.activityThreshold(address(uusd)), 35e6);
        assertEq(registryContract.activityThreshold(address(ueth)), 2e16);
        assertEq(registryContract.activityThreshold(address(ubnb)), 5e16);
    }

    /// @notice The `referral` batch configures registrars only: thresholds need a bound hook and stay
    ///         untouched until `referralwire`.
    function test_Deploy_DoesNotWriteThresholds() external {
        address registry = _predictedProxy();
        vm.expectCall(
            registry, abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (address(uusd), 35e6)), 0
        );

        _runReferral();

        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertTrue(registryContract.isRegistrar(REGISTRAR_A));
        assertTrue(registryContract.isRegistrar(REGISTRAR_B));
        assertEq(registryContract.activityThreshold(address(uusd)), 0);
        assertEq(registryContract.activityThreshold(address(ueth)), 0);
        assertEq(registryContract.activityThreshold(address(ubnb)), 0);
    }

    /// @notice `referralwire` binds the hook before writing thresholds: the Registry accepts a non-zero
    ///         threshold only once the bound hook supports the currency.
    function test_Wire_WritesThresholdsAfterBinding() external {
        address registry = _deployReferralBatch();
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertEq(registryContract.activityThreshold(address(uusd)), 0, "precondition: thresholds pending");

        vm.startStateDiffRecording();
        _runWire();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        uint256 bindingAt =
            _firstAccessIndex(accesses, registry, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));
        uint256 thresholdAt = _firstAccessIndex(
            accesses, registry, abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (address(uusd), 35e6))
        );
        assertLt(bindingAt, accesses.length, "the hook binding was not sent");
        assertLt(thresholdAt, accesses.length, "the threshold was not written");
        assertLt(bindingAt, thresholdAt, "threshold was written before the hook binding");

        assertEq(registryContract.hook(), address(hook));
        assertEq(registryContract.activityThreshold(address(uusd)), 35e6);
        assertEq(registryContract.activityThreshold(address(ueth)), 2e16);
        assertEq(registryContract.activityThreshold(address(ubnb)), 5e16);
    }

    function test_Wire_ReRunSkipsTheHookBinding() external {
        address registry = _deployAndWire();

        _forbidCompletedWrites();
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.setHook.selector, _mustNotBeCalled());
        vm.recordLogs();
        _runWire();

        assertEq(IMemeverseReferralRegistry(registry).hook(), address(hook));
        assertEq(_pendingOwnerCallLogs().length, 0, "nothing is left to the owner");
    }

    function test_Wire_WithAnOwnerWhoIsNotTheBroadcasterVerifiesOnly() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        address registry = _deployReferralBatch();
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        // Before the owner acted the checks fail, and the run lists every call the owner still has to make.
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(hook), address(0)
            )
        );
        _assertNothingWired();
        Vm.Log[] memory logs = _pendingOwnerCallLogs();
        // Two registrars, the hook binding, then three thresholds: executable order.
        assertEq(logs.length, 6);
        _assertPendingCall(
            logs[0], registry, abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (REGISTRAR_A, true))
        );
        _assertPendingCall(
            logs[1], registry, abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (REGISTRAR_B, true))
        );
        _assertPendingCall(logs[2], registry, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));
        _assertPendingCall(
            logs[3], registry, abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (address(uusd), 35e6))
        );
        _assertPendingCall(
            logs[4], registry, abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (address(ueth), 2e16))
        );
        _assertPendingCall(
            logs[5], registry, abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (address(ubnb), 5e16))
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(hook), address(0)
            )
        );
        script.checkReferralDeployment(registry, address(hook));

        // The owner submits exactly the reported calldata, in the reported order.
        for (uint256 i = 0; i < logs.length; i++) {
            vm.prank(MULTISIG);
            (bool success,) = registry.call(abi.decode(logs[i].data, (bytes)));
            assertTrue(success, "owner could not submit the reported call");
        }
        assertEq(registryContract.hook(), address(hook));
        assertEq(registryContract.activityThreshold(address(uusd)), 35e6);
        assertEq(registryContract.activityThreshold(address(ueth)), 2e16);
        assertEq(registryContract.activityThreshold(address(ubnb)), 5e16);

        // With nothing left to the owner, a run performs no write and the checks pass.
        _forbidCompletedWrites();
        vm.recordLogs();
        _runWire();
        assertEq(_pendingOwnerCallLogs().length, 0);
        script.checkReferralDeployment(registry, address(hook));
    }

    /// @dev The `setHook` description handed to the owner names what it binds. After `MEMEVERSE_UNISWAP_HOOK`
    ///      changed, the report of an earlier run is still a valid owner call, and the fingerprint is what
    ///      tells it from the report of the latest run. Each of its fields follows what it names: the block,
    ///      the hook, the implementation the hook runs and its three facets. The calldata of the call stays
    ///      the hook address alone.
    function test_Wire_TheReportedHookBindingCarriesAFingerprintOfWhatItBinds() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        address registry = _deployReferralBatch();

        // What a run lists for the owner: the hook binding.
        vm.roll(1234);
        OwnerCall[] memory calls = script.exposedPendingWiringCalls(registry, address(hook));
        assertEq(calls.length, 1, "the hook binding is pending");
        assertEq(calls[0].callData, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));
        assertEq(
            _bindingLine(registry, address(hook)), _bindingDescription(registry, address(hook), hookIdentity, 1234)
        );

        // The batch reports that call, and its event carries the calldata alone.
        vm.recordLogs();
        _runWireExpectingRevert(_registryUnboundError(registry, address(hook)));
        // two registrars, then the hook binding, then three thresholds
        Vm.Log[] memory logs = _pendingOwnerCallLogs();
        _assertPendingCall(logs[2], registry, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));

        // Another block.
        vm.roll(5678);
        assertEq(
            _bindingLine(registry, address(hook)), _bindingDescription(registry, address(hook), hookIdentity, 5678)
        );

        // The hook was upgraded: its implementation slot names another implementation, which is all of an
        // upgrade as far as the report reads. Same hook, same facets, same block: another fingerprint.
        string memory beforeTheUpgrade = _bindingLine(registry, address(hook));
        HookIdentity memory upgraded = hookIdentity;
        upgraded.implementation = UPGRADED_HOOK_IMPLEMENTATION;
        _setWhatTheHookRuns(address(hook), upgraded);
        string memory afterTheUpgrade = _bindingLine(registry, address(hook));
        assertNotEq(afterTheUpgrade, beforeTheUpgrade, "the report does not tell an upgraded hook from the old one");
        assertEq(afterTheUpgrade, _bindingDescription(registry, address(hook), upgraded, 5678));

        // One facet replaced at a time: another fingerprint each time.
        for (uint256 facet; facet < 3; facet++) {
            HookIdentity memory withReplacedFacet = upgraded;
            if (facet == 0) {
                withReplacedFacet.swapFacet = REPLACEMENT_FACET;
            } else if (facet == 1) {
                withReplacedFacet.dynamicFeeFacet = REPLACEMENT_FACET;
            } else {
                withReplacedFacet.settlementFacet = REPLACEMENT_FACET;
            }
            _setWhatTheHookRuns(address(hook), withReplacedFacet);
            assertNotEq(
                _bindingLine(registry, address(hook)),
                afterTheUpgrade,
                "the report does not tell a replaced facet from the old one"
            );
            assertEq(
                _bindingLine(registry, address(hook)),
                _bindingDescription(registry, address(hook), withReplacedFacet, 5678)
            );
        }

        // Another hook, as after `MEMEVERSE_UNISWAP_HOOK` changed.
        ReferralHookMock otherHook = new ReferralHookMock();
        _setWhatTheHookRuns(address(otherHook), upgraded);
        assertEq(
            _bindingLine(registry, address(otherHook)),
            _bindingDescription(registry, address(otherHook), upgraded, 5678)
        );
    }

    /// @dev The build note of the `referralwire` batch is printed after the binding gate and before the
    ///      batch sends its first owner call: `setHook` opens swap accounting, so the report of what code
    ///      it is opened against must come first. The Registry here is deployed from another source state
    ///      and owned by the broadcaster, the one case where the batch both prints the note and sends the
    ///      binding itself. Access order is read off the state diff recording, because console output
    ///      cannot be captured.
    function test_Wire_PrintsTheBuildNoteAfterTheGateAndBeforeTheHookBinding() external {
        (address implementation, address registry) = _deployRegistryOfAnotherBuildFor(deployer);
        hook.setReferralRegistry(registry);
        _supportAllCurrencies();
        _whitelistRegistrars(deployer, registry);
        bytes memory noteLine = bytes(_implementationLineWithTheNote(implementation, NOTE_ANOTHER_SOURCE));

        vm.startStateDiffRecording();
        _runWire();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        uint256 noteAt = _firstAccessIndex(accesses, CHECK_LINE_SINK, noteLine);
        uint256 bindingAt =
            _firstAccessIndex(accesses, registry, abi.encodeCall(IMemeverseReferralRegistry.setHook, (address(hook))));
        assertLt(noteAt, accesses.length, "the build note was not printed");
        assertLt(bindingAt, accesses.length, "the hook binding was not sent");
        assertLt(noteAt, bindingAt, "the build note was not printed before the hook binding");
    }

    function test_RevertWhen_TheHookIsUnsafeToBindAndTheOwnerIsNotTheBroadcaster() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        _runReferral();
        address registry = _predictedProxy();
        hook.setReferralRegistry(registry);
        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), false);

        // A currency with a threshold is not registered on the hook. The owner is told why and given no
        // call at all: the binding calldata must not reach a multisig queue before this assertion holds.
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        assertEq(_pendingOwnerCallLogs().length, 0, "calls were reported for an unsafe binding");

        // The currency is registered, but the hook points at another Registry: same refusal.
        _supportAllCurrencies();
        hook.setReferralRegistry(ANOTHER_REGISTRY);
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        assertEq(_pendingOwnerCallLogs().length, 0, "calls were reported for an unsafe binding");
        _assertNothingWired();
    }

    function test_RevertWhen_TheRegistryIsBoundToAnotherHookAndTheOwnerIsNotTheBroadcaster() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        _runReferral();
        address registry = _predictedProxy();
        ReferralHookMock otherHook = new ReferralHookMock();
        otherHook.setReferralRegistry(registry);
        // The owner bound the Registry to another hook. The binding is one-shot: it cannot be redone.
        vm.prank(MULTISIG);
        IMemeverseReferralRegistry(registry).setHook(address(otherHook));

        // No owner call is reported for a Registry that will never be the configured hook's.
        vm.recordLogs();
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(hook), address(otherHook)
            )
        );
        _runWire();
        assertEq(_pendingOwnerCallLogs().length, 0, "calls were reported for a Registry bound to another hook");
    }

    function test_RevertWhen_RegistryIsNotDeployedYet() external {
        // A codeless Registry has its ERC-1967 implementation slot at zero, so identity rejects it.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryImplementationMismatch.selector,
                _predictedProxy(),
                _predictedImplementation(),
                address(0)
            )
        );
        _runWire();
    }

    function test_RevertWhen_HookAddressHasNoCode() external {
        _deployReferralBatch();
        script.setEnv("MEMEVERSE_UNISWAP_HOOK", vm.toString(WITHOUT_CODE));

        // The typed referralRegistry() getter on the codeless hook fails closed with an empty revert.
        vm.expectRevert(bytes(""));
        _runWire();
    }

    function test_RevertWhen_HookPointsAtAnotherRegistry() external {
        address registry = _deployReferralBatch();
        // The hook's Registry pointer is write-once: no owner call can repair this binding.
        hook.setReferralRegistry(ANOTHER_REGISTRY);
        _forbidWiringWrites(registry);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        _runWire();
        _assertNothingWired();
    }

    function test_RevertWhen_HookDoesNotSupportACurrencyWithAThreshold() external {
        address registry = _deployReferralBatch();
        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), false);
        _forbidWiringWrites(registry);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        _runWire();
        _assertNothingWired();
    }

    function test_RevertWhen_ConfigurationIsIncompleteBeforeBinding() external {
        address registry = _deployReferralBatch();
        // A registrar added to the environment after the `referral` batch: it is not whitelisted on chain
        // yet, so the registrar configuration is incomplete before the hook binding.
        script.setEnv("REFERRAL_REGISTRARS", string.concat(vm.toString(REGISTRAR_A), ",", vm.toString(LATE_REGISTRAR)));
        _forbidWiringWrites(registry);

        vm.expectRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistrarNotWhitelisted.selector, registry, LATE_REGISTRAR)
        );
        _runWire();
        _assertNothingWired();
    }

    /// @dev A bound Registry owned by the broadcaster still refuses to send threshold writes while a
    ///      configured registrar is missing: the registrar failure comes before any threshold call, and no
    ///      threshold call is attempted.
    function test_RevertWhen_BoundRegistryHasAPendingRegistrarAndThresholds() external {
        address registry = _deployReferralBatch();
        script.setEnv("REFERRAL_REGISTRARS", string.concat(vm.toString(REGISTRAR_A), ",", vm.toString(LATE_REGISTRAR)));
        vm.prank(deployer);
        IMemeverseReferralRegistry(registry).setHook(address(hook));

        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        assertEq(registryContract.activityThreshold(address(uusd)), 0, "precondition: thresholds pending");
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.setActivityThreshold.selector, _mustNotBeCalled());

        _runWireExpectingRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistrarNotWhitelisted.selector, registry, LATE_REGISTRAR)
        );

        assertEq(registryContract.activityThreshold(address(uusd)), 0, "no threshold was written");
        assertEq(registryContract.activityThreshold(address(ueth)), 0, "no threshold was written");
        assertEq(registryContract.activityThreshold(address(ubnb)), 0, "no threshold was written");
    }

    function test_RevertWhen_RegistryIsAlreadyBoundToAnotherHook() external {
        address registry = _deployAndWire();
        ReferralHookMock otherHook = new ReferralHookMock();
        otherHook.setReferralRegistry(registry);
        script.setEnv("MEMEVERSE_UNISWAP_HOOK", vm.toString(address(otherHook)));

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(otherHook), address(hook)
            )
        );
        _runWire();
    }

    /// @dev A Registry the owner bound to this hook before configuring it still sits under the binding
    ///      gate while the registrars and thresholds are pending. A currency with a threshold the hook
    ///      does not support fails the batch before it announces any pending owner call, and the
    ///      stand-alone check before its first reporting read.
    function test_RevertWhen_AnAlreadyBoundRegistryHasAnUnsupportedThresholdCurrency() external {
        address registry = _deployBoundRegistryWithPendingConfiguration();
        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), false);

        // The batch fails at the gate: no pending owner call is announced.
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        assertEq(_pendingOwnerCallLogs().length, 0, "calls were reported for an unsafe binding");

        // The stand-alone check: a control shows the sentinel catches the first reporting read, then
        // the same unsupported currency fails at the gate before any of them is made.
        _supportAllCurrencies();
        _forbidReportingReads(registry);
        vm.expectRevert(_mustNotBeCalled());
        script.checkReferralDeployment(registry, address(hook));

        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), false);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        script.checkReferralDeployment(registry, address(hook));

        // Supported again: the gate lets the bound Registry through and the batch reports the owner
        // configuration that is still pending before reverting on the first unmet condition.
        _supportAllCurrencies();
        vm.clearMockedCalls();
        _setWhatTheHookRuns(address(hook), hookIdentity);
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistrarNotWhitelisted.selector, registry, REGISTRAR_A)
        );
        assertEq(_pendingOwnerCallLogs().length, 5, "the pending configuration was not reported");
    }

    /// @dev A Registry the owner bound to this hook before configuring it still requires the hook to
    ///      point back at it. A hook that names another Registry fails the batch before any pending
    ///      owner call is announced, and the stand-alone check before its first reporting read.
    function test_RevertWhen_AnAlreadyBoundRegistryHookPointsAtAnotherRegistry() external {
        address registry = _deployBoundRegistryWithPendingConfiguration();
        hook.setReferralRegistry(ANOTHER_REGISTRY);

        // The batch fails at the gate: no pending owner call is announced.
        vm.recordLogs();
        _runWireExpectingRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        assertEq(_pendingOwnerCallLogs().length, 0, "calls were reported for an unsafe binding");

        // The stand-alone check: a control with the hook pointing back shows the sentinel catches the
        // first reporting read, then the hook pointing elsewhere fails at the gate before any of them.
        _forbidReportingReads(registry);
        hook.setReferralRegistry(registry);
        vm.expectRevert(_mustNotBeCalled());
        script.checkReferralDeployment(registry, address(hook));

        hook.setReferralRegistry(ANOTHER_REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        script.checkReferralDeployment(registry, address(hook));
    }

    // -----------------------------------------------------------------
    // Stand-alone deployment checks
    // -----------------------------------------------------------------

    function test_Check_PassesOnAWiredDeployment() external {
        address registry = _deployAndWire();

        script.checkReferralDeployment(registry, address(hook));
    }

    function test_Check_RevertWhenARequiredConditionIsUnmet() external {
        address registry = _deployAndWire();
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        // Hook binding: the Registry is bound to the hook it was wired to, not to the one named here.
        ReferralHookMock otherHook = new ReferralHookMock();
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(otherHook), address(hook)
            )
        );
        script.checkReferralDeployment(registry, address(otherHook));

        // Hook pointer: the hook no longer points back at the Registry it is bound to.
        hook.setReferralRegistry(ANOTHER_REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        script.checkReferralDeployment(registry, address(hook));
        hook.setReferralRegistry(registry);

        // Deployment assertion: a threshold on a currency the hook no longer supports.
        hook.setProtocolFeeCurrency(Currency.wrap(address(ueth)), false);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(ueth)
            )
        );
        script.checkReferralDeployment(registry, address(hook));
        hook.setProtocolFeeCurrency(Currency.wrap(address(ueth)), true);

        // Registrar whitelist.
        vm.prank(deployer);
        registryContract.setRegistrar(REGISTRAR_A, false);
        vm.expectRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistrarNotWhitelisted.selector, registry, REGISTRAR_A)
        );
        script.checkReferralDeployment(registry, address(hook));
        vm.prank(deployer);
        registryContract.setRegistrar(REGISTRAR_A, true);

        // Activity thresholds.
        vm.prank(deployer);
        registryContract.setActivityThreshold(address(uusd), 34e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.ActivityThresholdMismatch.selector, registry, address(uusd), 35e6, 34e6
            )
        );
        script.checkReferralDeployment(registry, address(hook));
        vm.prank(deployer);
        registryContract.setActivityThreshold(address(uusd), 35e6);

        // Everything restored: the same call passes.
        script.checkReferralDeployment(registry, address(hook));
    }

    /// @dev A complete Registry deployed from another source state: its implementation is another leaf of
    ///      the Registry core. The `referralwire` batch, whose last step is the check, and the stand-alone
    ///      check both report it with the implementation line of the `referral` batch, the note in front of
    ///      the codehash: every entry point says the same of a Registry. The check is a view, so the harness
    ///      keeps none of its lines: the harness sends each one to its sink as a call, and the test expects
    ///      that call, with the line built here from its format.
    function test_Check_ReportsARegistryBuiltFromAnotherSource() external {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        (address implementation, address registry) = _deployRegistryOfAnotherBuild();
        bytes memory implementationLine = bytes(_implementationLineWithTheNote(implementation, NOTE_ANOTHER_SOURCE));

        // Complete: the hook points at the Registry and supports every currency, and the owner configured
        // and bound the Registry.
        hook.setReferralRegistry(registry);
        _supportAllCurrencies();
        _completeAsTheOwner(registry);

        // The `referralwire` batch, whose last step is the check.
        vm.expectCall(CHECK_LINE_SINK, implementationLine);
        _runWire();

        // The stand-alone check.
        vm.expectCall(CHECK_LINE_SINK, implementationLine);
        script.checkReferralDeployment(registry, address(hook));
    }

    /// @dev The implementation line is the only build-related line the deployment check prints, and it
    ///      comes after the binding gate: for a hook that is not safe to bind, the check reverts with the
    ///      named error and the line is not printed. The expectation of zero calls holds for the rest of
    ///      the test, so it covers both refusals. This case is not evidence of the build note itself: it
    ///      only proves the gate runs before the reporting, which holds with or without the note.
    function test_Check_PrintsNoImplementationLineWhileTheBindingIsNotAllowed() external {
        (address implementation, address registry) = _deployRegistryOfAnotherBuild();
        vm.expectCall(CHECK_LINE_SINK, bytes(_implementationLineWithTheNote(implementation, NOTE_ANOTHER_SOURCE)), 0);

        // The Registry is unbound and the hook points at another Registry.
        hook.setReferralRegistry(ANOTHER_REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        script.checkReferralDeployment(registry, address(hook));

        // The hook points back, but does not support a currency a threshold is configured for.
        hook.setReferralRegistry(registry);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        script.checkReferralDeployment(registry, address(hook));
    }

    /// @dev The same line, with the other note, for a complete Registry whose implementation ends in no
    ///      compiler metadata: the two bytes at the end of its runtime code that state the length of the
    ///      metadata are zeroed. The Registry still answers every read of the check, which reports the
    ///      code.
    function test_Check_ReportsARegistryWhoseImplementationEndsInNoMetadata() external {
        address registry = _deployAndWire();
        address implementation = _predictedImplementation();
        bytes memory runtimeCode = implementation.code;
        vm.etch(implementation, bytes.concat(_copyRange(runtimeCode, 0, runtimeCode.length - 2), hex"0000"));
        assertTrue(
            script.exposedImplementationBuild(implementation) == ImplementationBuild.NoMetadata,
            "precondition: the code on chain ends in no metadata"
        );

        vm.expectCall(CHECK_LINE_SINK, bytes(_implementationLineWithTheNote(implementation, NOTE_NO_METADATA)));
        script.checkReferralDeployment(registry, address(hook));
    }

    /// @dev The stand-alone check gates the one-shot binding before it reports anything: a `setHook`
    ///      calldata printed for a hook that is not safe to bind would still succeed as an owner call and
    ///      bind the Registry for good. Console output cannot be captured, so the Registry reads that only
    ///      the reporting performs are made to revert with a sentinel: a check that reported before gating
    ///      would return the sentinel instead of the named error.
    function test_Check_RevertWhenTheHookIsUnsafeToBindWithoutReportingIt() external {
        address registry = _deployReferralBatch();
        _forbidReportingReads(registry);

        // Control for the sentinel: as soon as the check reports, it hits a forbidden read.
        vm.expectRevert(_mustNotBeCalled());
        script.checkReferralDeployment(registry, address(hook));

        // Unbound Registry, hook that points at another Registry.
        hook.setReferralRegistry(ANOTHER_REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.HookRegistryMismatch.selector, address(hook), registry, ANOTHER_REGISTRY
            )
        );
        script.checkReferralDeployment(registry, address(hook));

        // Unbound Registry, hook that does not support a currency with a configured threshold.
        hook.setReferralRegistry(registry);
        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), false);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.CurrencyNotSupportedByHook.selector, address(hook), address(uusd)
            )
        );
        script.checkReferralDeployment(registry, address(hook));

        // Control for the gate: with a hook that is safe to bind, the same check gets past it, reports,
        // and fails only on the binding that is still missing. Clearing the mocks also clears what the
        // hook stand-in reports about itself, which the binding report reads: put it back.
        _supportAllCurrencies();
        vm.clearMockedCalls();
        _setWhatTheHookRuns(address(hook), hookIdentity);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, address(hook), address(0)
            )
        );
        script.checkReferralDeployment(registry, address(hook));
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _outrun() internal view returns (IOutrunDeployer) {
        return IOutrunDeployer(address(outrunDeployer));
    }

    function _predictedImplementation() internal view returns (address) {
        (, address implementation) = script.predictRegistryImplementation(_outrun(), deployer, _nonce());
        return implementation;
    }

    function _predictedProxy() internal view returns (address) {
        (, address proxy) = script.predictRegistryProxy(_outrun(), deployer, _nonce());
        return proxy;
    }

    function _nonce() internal view returns (uint256) {
        return vm.parseUint(script.envOf("DEPLOYMENT_NONCE"));
    }

    /// @dev Creation code of the implementation as the script deploys it.
    function _implementationCreationCode() internal pure returns (bytes memory) {
        return type(MemeverseReferralRegistryUpgradeable).creationCode;
    }

    /// @dev Deploys the implementation the way an interrupted run left it on chain: at the predicted
    ///      address, with the proxy still missing.
    function _deployInterruptedImplementation() internal returns (address implementation) {
        (bytes32 implementationSalt,) = script.predictRegistryImplementation(_outrun(), deployer, _nonce());
        vm.prank(deployer);
        return outrunDeployer.deploy(implementationSalt, _implementationCreationCode());
    }

    /// @dev Stands for the runtime codehash of a build other than the one under test.
    function _codehashOfAnotherBuild() internal pure returns (bytes32) {
        return keccak256("runtime code of another build");
    }

    /// @dev Hash of the compiler metadata at the end of a runtime code.
    function _metadataHash(bytes memory runtimeCode) internal pure returns (bytes32) {
        return keccak256(_metadataBlockOf(runtimeCode));
    }

    /// @dev The compiler metadata at the end of a runtime code, read the way the deployment reads it: the
    ///      length stands in the last two bytes of the code, and the metadata is what precedes them.
    function _metadataBlockOf(bytes memory runtimeCode) private pure returns (bytes memory) {
        uint256 codeLength = runtimeCode.length;
        uint256 metadataLength =
            (uint256(uint8(runtimeCode[codeLength - 2])) << 8) | uint256(uint8(runtimeCode[codeLength - 1]));
        return _copyRange(runtimeCode, codeLength - 2 - metadataLength, metadataLength);
    }

    /// @dev The compiler metadata of the implementation as this build compiles it, read off a reference
    ///      copy of it. The metadata does not depend on the address, so the copy tells.
    function _metadataBlockOfThisBuild() internal returns (bytes memory) {
        MemeverseReferralRegistryUpgradeable referenceCopy = new MemeverseReferralRegistryUpgradeable();
        return _metadataBlockOf(address(referenceCopy).code);
    }

    /// @dev Hash of the compiler metadata of the implementation as this build compiles it.
    function _metadataHashOfThisBuild() internal returns (bytes32) {
        return keccak256(_metadataBlockOfThisBuild());
    }

    /// @dev Deploys another leaf of the Registry core at the predicted implementation address: it stands
    ///      for the implementation an earlier build left on chain.
    function _deployImplementationOfAnotherBuild() internal returns (address implementation) {
        (bytes32 implementationSalt,) = script.predictRegistryImplementation(_outrun(), deployer, NONCE);
        vm.prank(deployer);
        implementation =
            outrunDeployer.deploy(implementationSalt, type(MemeverseReferralRegistryUpgradeableV2).creationCode);
    }

    /// @dev Puts a complete Registry on chain that was deployed from another source state: another leaf of
    ///      the Registry core as the implementation, and a proxy on top of it, initialized for the multisig.
    function _deployRegistryOfAnotherBuild() internal returns (address implementation, address registry) {
        return _deployRegistryOfAnotherBuildFor(MULTISIG);
    }

    /// @dev Same as `_deployRegistryOfAnotherBuild`, with `owner` as the Registry owner.
    function _deployRegistryOfAnotherBuildFor(address owner)
        internal
        returns (address implementation, address registry)
    {
        implementation = _deployImplementationOfAnotherBuild();
        (bytes32 proxySalt,) = script.predictRegistryProxy(_outrun(), deployer, NONCE);
        vm.prank(deployer);
        registry = outrunDeployer.deploy(
            proxySalt,
            abi.encodePacked(
                type(ERC1967Proxy).creationCode,
                abi.encode(implementation, abi.encodeCall(MemeverseReferralRegistryCore.initialize, (owner)))
            )
        );
    }

    /// @dev The line the deployment prints for an implementation the Registry on chain runs when a note goes
    ///      on it, spelled out here from the format of that line: the artifact line of a reused
    ///      implementation, the note in front of the codehash. Nothing of it is read off the script, so an
    ///      assertion on it pins the text.
    function _implementationLineWithTheNote(address implementation, string memory note)
        internal
        view
        returns (string memory)
    {
        return string.concat(
            IMPLEMENTATION_NAME,
            " reused on ",
            vm.toString(implementation),
            " (",
            note,
            ") codehash ",
            vm.toString(implementation.codehash)
        );
    }

    /// @dev Pins the code on chain at the implementation, which on its own would let the run through, then
    ///      runs `referral` expecting it to revert with `revertData` before any write.
    function _assertImplementationReuseRefused(bytes memory revertData) internal {
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(_predictedImplementation().codehash));
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
        _runReferralExpectingRevert(revertData);
        assertEq(_predictedProxy().code.length, 0, "the proxy was deployed");
    }

    function _registry() internal view returns (IMemeverseReferralRegistry) {
        return IMemeverseReferralRegistry(_predictedProxy());
    }

    function _runReferral() internal {
        script.runBatch("referral");
    }

    function _runWire() internal {
        script.runBatch("referralwire");
    }

    /// @dev Runs `referralwire` expecting it to revert with `revertData`. A batch that reverts never
    ///      reaches its `stopBroadcast`, so the broadcast it started is stopped here; a test that goes on
    ///      with a prank or another batch could not run otherwise.
    function _runWireExpectingRevert(bytes memory revertData) internal {
        vm.expectRevert(revertData);
        script.runBatch("referralwire");
        vm.stopBroadcast();
    }

    /// @dev Runs the `referral` batch expecting it to revert with `revertData`. The broadcast it started is
    ///      stopped afterwards for the same reason as in `_runWireExpectingRevert`.
    function _runReferralExpectingRevert(bytes memory revertData) internal {
        vm.expectRevert(revertData);
        script.runBatch("referral");
        vm.stopBroadcast();
    }

    /// @dev The error of a deployment check on `registry`, which is not bound to `hookAddress` yet.
    function _registryUnboundError(address registry, address hookAddress) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                DeployReferralRegistry.RegistryHookMismatch.selector, registry, hookAddress, address(0)
            );
    }

    /// @dev The description of the hook binding a `referralwire` batch would list for an unbound `registry`.
    function _bindingLine(address registry, address hookAddress) internal view returns (string memory) {
        return script.exposedPendingWiringCalls(registry, hookAddress)[0].description;
    }

    /// @dev What the description of the hook binding must say: the call, then what it binds and the block
    ///      the report is made at.
    function _bindingDescription(
        address registry,
        address hookAddress,
        HookIdentity memory identity,
        uint256 blockNumber
    ) internal view returns (string memory) {
        return string.concat(
            "setHook(",
            vm.toString(hookAddress),
            ") [registry ",
            vm.toString(registry),
            ", hook ",
            vm.toString(hookAddress),
            ", implementation ",
            vm.toString(identity.implementation),
            ", swapFacet ",
            vm.toString(identity.swapFacet),
            ", dynamicFeeFacet ",
            vm.toString(identity.dynamicFeeFacet),
            ", settlementFacet ",
            vm.toString(identity.settlementFacet),
            ", block ",
            vm.toString(blockNumber),
            "]"
        );
    }

    /// @dev Makes `hookAddress` report what the binding report reads off a hook proxy: `identity` from the
    ///      implementation slot of ERC-1967, and its three facets from the hook's getters. The hook stand-in
    ///      has neither, so its slot is written and its getters are answered for it.
    function _setWhatTheHookRuns(address hookAddress, HookIdentity memory identity) internal {
        vm.store(hookAddress, ERC1967Utils.IMPLEMENTATION_SLOT, bytes32(uint256(uint160(identity.implementation))));
        vm.mockCall(hookAddress, IMemeverseUniswapHook.swapFacet.selector, abi.encode(identity.swapFacet));
        vm.mockCall(hookAddress, IMemeverseUniswapHook.dynamicFeeFacet.selector, abi.encode(identity.dynamicFeeFacet));
        vm.mockCall(hookAddress, IMemeverseUniswapHook.settlementFacet.selector, abi.encode(identity.settlementFacet));
    }

    /// @dev Runs the `referral` batch, then leaves the hook the way the hook batch does: bound to this
    ///      Registry, with every configured currency registered as a protocol-fee currency.
    function _deployReferralBatch() internal returns (address registry) {
        _runReferral();
        registry = _predictedProxy();
        hook.setReferralRegistry(registry);
        _supportAllCurrencies();
    }

    /// @dev Deploys the Registry through the `referral` batch under a multisig owner, which leaves the
    ///      owner configuration pending, then binds the Registry to `hook` as the owner and makes the
    ///      hook support every configured currency. The Registry ends bound to the hook the run wires,
    ///      with every owner configuration call still pending.
    function _deployBoundRegistryWithPendingConfiguration() internal returns (address registry) {
        script.setEnv("OWNER", vm.toString(MULTISIG));
        registry = _deployReferralBatch();
        vm.prank(MULTISIG);
        IMemeverseReferralRegistry(registry).setHook(address(hook));
    }

    function _supportAllCurrencies() internal {
        hook.setProtocolFeeCurrency(Currency.wrap(address(uusd)), true);
        hook.setProtocolFeeCurrency(Currency.wrap(address(ueth)), true);
        hook.setProtocolFeeCurrency(Currency.wrap(address(ubnb)), true);
    }

    function _deployAndWire() internal returns (address registry) {
        registry = _deployReferralBatch();
        _runWire();
    }

    /// @dev Completes a Registry the multisig owns the way the batches leave a complete one: the owner binds
    ///      the hook, then writes the owner configuration itself.
    function _completeAsTheOwner(address registry) internal {
        vm.prank(MULTISIG);
        IMemeverseReferralRegistry(registry).setHook(address(hook));
        _configureAsTheOwner(MULTISIG, registry);
    }

    /// @dev Whitelists the configured registrars on `registry` as `owner`.
    function _whitelistRegistrars(address owner, address registry) internal {
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        vm.startPrank(owner);
        registryContract.setRegistrar(REGISTRAR_A, true);
        registryContract.setRegistrar(REGISTRAR_B, true);
        vm.stopPrank();
    }

    /// @dev Applies the owner configuration to `registry` as `owner`: registrars first, then activity
    ///      thresholds, which requires the hook bound and supporting the configured currencies.
    function _configureAsTheOwner(address owner, address registry) internal {
        _whitelistRegistrars(owner, registry);
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        vm.startPrank(owner);
        registryContract.setActivityThreshold(address(uusd), 35e6);
        registryContract.setActivityThreshold(address(ueth), 2e16);
        registryContract.setActivityThreshold(address(ubnb), 5e16);
        vm.stopPrank();
    }

    /// @dev Index of the first recorded account access on `account` that carries `data`; the length of the
    ///      recording when there is none.
    function _firstAccessIndex(Vm.AccountAccess[] memory accesses, address account, bytes memory data)
        internal
        pure
        returns (uint256)
    {
        for (uint256 i = 0; i < accesses.length; i++) {
            if (accesses[i].account == account && keccak256(accesses[i].data) == keccak256(data)) return i;
        }
        return accesses.length;
    }

    function _mustNotBeCalled() internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", "must not be called");
    }

    /// @dev The `length` bytes of `code` that start at `start`, copied out on their own.
    function _copyRange(bytes memory code, uint256 start, uint256 length) private pure returns (bytes memory range) {
        range = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            range[i] = code[start + i];
        }
    }

    /// @dev `value` in two bytes, most significant first: how a runtime code states the length of its
    ///      metadata.
    function _twoBytes(uint256 value) private pure returns (bytes memory) {
        return _copyRange(abi.encode(value), 30, 2);
    }

    /// @dev Whether the `length` bytes of `code` at `start` pass the three properties a block was read by
    ///      as the metadata as long as its last entry was not what identified it: a length of at least
    ///      five, a first byte that opens a CBOR map, and the `solc` marker anywhere inside.
    function _readsLooselyAsMetadata(bytes memory code, uint256 start, uint256 length) private pure returns (bool) {
        if (code[start] & bytes1(0xE0) != bytes1(0xA0)) return false;
        for (uint256 i = start; i + 5 <= start + length; i++) {
            if (
                code[i] == hex"64" && code[i + 1] == hex"73" && code[i + 2] == hex"6f" && code[i + 3] == hex"6c"
                    && code[i + 4] == hex"63"
            ) {
                return true;
            }
        }
        return false;
    }

    /// @dev The block the entry-unaware locator takes from `code`: it scans from the end and returns the
    ///      first block that states a length of at least five, opens a CBOR map and holds the `solc`
    ///      marker. A test-side replica of the rule the anchored locator replaced, used only as a
    ///      precondition.
    /// @param code Bytes scanned from their end.
    /// @return start First byte of the block the loose rule takes.
    /// @return length Length the block states.
    /// @return found Whether the loose rule takes any block.
    function _looseLocatorBlock(bytes memory code) private pure returns (uint256 start, uint256 length, bool found) {
        for (uint256 end = code.length; end >= 7; end--) {
            uint256 statedLength = (uint256(uint8(code[end - 2])) << 8) | uint256(uint8(code[end - 1]));
            if (statedLength < 5 || statedLength > end - 2) continue;
            uint256 candidateStart = end - 2 - statedLength;
            if (!_readsLooselyAsMetadata(code, candidateStart, statedLength)) continue;
            return (candidateStart, statedLength, true);
        }
        return (0, 0, false);
    }

    /// @dev Whether the 32 bytes of `code` that start at `start` are `word`.
    function _holdsWord(bytes memory code, uint256 start, bytes32 word) private pure returns (bool) {
        for (uint256 i = 0; i < 32; i++) {
            if (code[start + i] != word[i]) return false;
        }
        return true;
    }

    /// @dev Writes `word` into the 32 bytes of `code` that start at `start`.
    function _writeWord(bytes memory code, uint256 start, bytes32 word) private pure {
        for (uint256 i = 0; i < 32; i++) {
            code[start + i] = word[i];
        }
    }

    /// @dev Makes the Registry reads that only the reporting part of the deployment check performs revert
    ///      with a sentinel. A check that stops before reporting never reaches them.
    function _forbidReportingReads(address registry) internal {
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.isRegistrar.selector, _mustNotBeCalled());
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.activityThreshold.selector, _mustNotBeCalled());
    }

    /// @dev Makes `setHook` revert if a batch sends it. The batch under test is expected to revert, which
    ///      undoes everything it did, so the on-chain state says nothing about the order it worked in. These
    ///      mocks do: a batch that binds first and checks afterwards stops on the sentinel instead of the
    ///      named error the test expects.
    function _forbidWiringWrites(address registry) internal {
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.setHook.selector, _mustNotBeCalled());
    }

    /// @dev Makes every write of a completed `referral` run revert if the script repeats it.
    function _forbidCompletedWrites() internal {
        address registry = _predictedProxy();
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.setRegistrar.selector, _mustNotBeCalled());
        vm.mockCallRevert(registry, IMemeverseReferralRegistry.setActivityThreshold.selector, _mustNotBeCalled());
    }

    function _assertNothingDeployed() internal view {
        assertEq(_predictedImplementation().code.length, 0, "implementation was deployed");
        assertEq(_predictedProxy().code.length, 0, "proxy was deployed");
    }

    /// @dev `owner` cannot send the Registry's owner calls, so the batch refuses it on a fresh run and on a
    ///      re-run alike. The refusal costs nothing: nothing is on chain afterwards, and the same nonce still
    ///      deploys both artifacts under a usable owner.
    function _assertOwnerIsUnusable(address owner) internal {
        script.setEnv("OWNER", vm.toString(owner));

        _runReferralExpectingRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistryOwnerUnusable.selector, owner)
        );
        _assertNothingDeployed();

        // No salt was spent: the same nonce still deploys both artifacts.
        script.setEnv("OWNER", vm.toString(deployer));
        _runReferral();
        _pinDeployedCodehashes();

        // Re-run: the Registry is on chain under a usable owner.
        script.setEnv("OWNER", vm.toString(owner));
        _runReferralExpectingRevert(
            abi.encodeWithSelector(DeployReferralRegistry.RegistryOwnerUnusable.selector, owner)
        );
    }

    function _assertNothingWired() internal view {
        IMemeverseReferralRegistry registryContract = _registry();
        assertEq(registryContract.hook(), address(0), "hook was bound");
        assertEq(registryContract.epochStart(), 0, "epoch clock was started");
    }

    // -----------------------------------------------------------------
    // Printed lines
    // -----------------------------------------------------------------

    /// @dev The one printed line that starts with the word `name`, such as an artifact's name.
    function _lineOf(string[] memory printed, string memory name) internal view returns (string memory line) {
        uint256 found;
        for (uint256 i = 0; i < printed.length; i++) {
            string[] memory words = vm.split(printed[i], " ");
            if (words.length == 0 || keccak256(bytes(words[0])) != keccak256(bytes(name))) continue;
            line = printed[i];
            found++;
        }
        assertEq(found, 1, string.concat("the name ", name, " does not have exactly one printed line"));
    }

    /// @dev The line the deployment prints for an artifact: the wording, then its address, then the codehash
    ///      of the code on chain at that address.
    function _artifactLine(string memory name, address artifact, string memory wording)
        internal
        view
        returns (string memory line)
    {
        line = string.concat(
            name, " ", wording, " on ", vm.toString(artifact), " codehash ", vm.toString(artifact.codehash)
        );
    }

    /// @dev Exactly one printed line is about `name`, and it is the one the deployment prints for `artifact`.
    function _assertPrintedArtifactLine(
        string[] memory printed,
        string memory name,
        address artifact,
        string memory wording
    ) internal view {
        assertEq(_lineOf(printed, name), _artifactLine(name, artifact, wording));
    }

    /// @dev Pins the codehashes the deployment printed for its two artifacts, as the operator does: the
    ///      codehash is the last word of the line of each.
    function _pinPrintedCodehashes(string[] memory printed) internal {
        _pinCodehashes(
            vm.parseBytes32(_lastWord(_lineOf(printed, IMPLEMENTATION_NAME))),
            vm.parseBytes32(_lastWord(_lineOf(printed, REGISTRY_NAME)))
        );
    }

    /// @dev Pins the runtime codehashes on chain, as an operator does after reading them off the output.
    function _pinDeployedCodehashes() internal {
        _pinCodehashes(_predictedImplementation().codehash, _predictedProxy().codehash);
    }

    function _pinCodehashes(bytes32 implementationCodehash, bytes32 proxyCodehash) internal {
        script.setEnv("EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH", vm.toString(implementationCodehash));
        script.setEnv("EXPECTED_REGISTRY_PROXY_CODEHASH", vm.toString(proxyCodehash));
    }

    /// @dev The last space-separated word of `line`.
    function _lastWord(string memory line) internal pure returns (string memory word) {
        string[] memory words = vm.split(line, " ");
        word = words[words.length - 1];
    }

    /// @dev The `OwnerCallPending` logs recorded since the last `vm.recordLogs()`.
    function _pendingOwnerCallLogs() internal returns (Vm.Log[] memory pending) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i = 0; i < logs.length; i++) {
            if (_isPendingOwnerCall(logs[i])) count++;
        }
        pending = new Vm.Log[](count);
        uint256 next;
        for (uint256 i = 0; i < logs.length; i++) {
            if (_isPendingOwnerCall(logs[i])) pending[next++] = logs[i];
        }
    }

    function _isPendingOwnerCall(Vm.Log memory log) internal pure returns (bool) {
        return log.topics.length == 2 && log.topics[0] == OWNER_CALL_PENDING_TOPIC;
    }

    function _assertPendingCall(Vm.Log memory log, address registry, bytes memory expectedCallData) internal pure {
        assertEq(address(uint160(uint256(log.topics[1]))), registry, "pending call target");
        assertEq(abi.decode(log.data, (bytes)), expectedCallData, "pending call calldata");
    }
}

/// @title DeployReferralRegistryProcessEnvTest
/// @notice Smoke test of the environment the script reads outside the tests: the process environment.
/// @dev A contract of its own. `DeployReferralRegistryHarness` serves its batches a per-test table, because
///      the tests of one contract run in parallel on one shared process environment. The base implementation
///      of the environment read runs only here, against what `vm.setEnv` wrote.
contract DeployReferralRegistryProcessEnvTest is Test {
    /// @dev An unknown batch needs nothing else from the environment: the run stops at the dispatch, and
    ///      the revert carries the value the script read from the process environment.
    function test_RunReadsTheBatchFromTheProcessEnvironment() external {
        DeployReferralRegistry script = new DeployReferralRegistry();
        string memory previous = vm.envOr("BATCH", string(""));
        vm.setEnv("BATCH", "referralwire-typo");

        bool reverted;
        bytes memory revertData;
        try script.run() {
            reverted = false;
        } catch (bytes memory data) {
            reverted = true;
            revertData = data;
        }

        // The variable goes back before anything is asserted, so a failed assertion does not leave it
        // changed. A run that reverted never stopped the broadcast it started.
        vm.setEnv("BATCH", previous);
        if (reverted) vm.stopBroadcast();

        assertTrue(reverted, "run() accepted an unknown batch");
        assertEq(
            revertData,
            abi.encodeWithSelector(DeployReferralRegistry.UnknownBatch.selector, "referralwire-typo"),
            "the run did not stop at the batch dispatch"
        );
    }
}
