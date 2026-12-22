// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Bytes32AddressLib} from "solmate/utils/Bytes32AddressLib.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";

import {DeployMemeverseHookProxy} from "../../script/DeployMemeverseHookProxy.s.sol";
import {IOutrunDeployer} from "../../script/deployment/interfaces/IOutrunDeployer.sol";
import {OutrunDeployer} from "../../script/deployment/OutrunDeployer.sol";
import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {FakeDeploymentHook} from "../mocks/swap/FakeDeploymentHook.sol";
import {MemeverseUniswapHookV2} from "../mocks/upgrade/MemeverseUniswapHookV2.sol";

contract DeployMemeverseHookProxyHarness is DeployMemeverseHookProxy {
    function exposedComputeSwapFacet(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
        view
        returns (bytes32 salt, address facet)
    {
        return _computeSwapFacet(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedComputeDynamicFeeFacet(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
        view
        returns (bytes32 salt, address facet)
    {
        return _computeDynamicFeeFacet(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedComputeSettlementFacet(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
        view
        returns (bytes32 salt, address facet)
    {
        return _computeSettlementFacet(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedComputeHookImpl(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
        view
        returns (bytes32 salt, address impl)
    {
        return _computeHookImpl(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedComputeLpTokenImpl(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
        view
        returns (bytes32 salt, address impl)
    {
        return _computeLpTokenImpl(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedDeploySwapFacet(
        IOutrunDeployer outrunDeployer,
        address deployerNamespace,
        uint256 nonce,
        IPoolManager poolManager
    ) external {
        _deploySwapFacet(outrunDeployer, deployerNamespace, nonce, poolManager);
    }

    function exposedDeployDynamicFeeFacet(
        IOutrunDeployer outrunDeployer,
        address deployerNamespace,
        uint256 nonce,
        IPoolManager poolManager
    ) external {
        _deployDynamicFeeFacet(outrunDeployer, deployerNamespace, nonce, poolManager);
    }

    function exposedDeploySettlementFacet(
        IOutrunDeployer outrunDeployer,
        address deployerNamespace,
        uint256 nonce,
        IPoolManager poolManager
    ) external {
        _deploySettlementFacet(outrunDeployer, deployerNamespace, nonce, poolManager);
    }

    function exposedDeployHookImpl(
        IOutrunDeployer outrunDeployer,
        address deployerNamespace,
        uint256 nonce,
        IPoolManager poolManager
    ) external {
        _deployHookImpl(outrunDeployer, deployerNamespace, nonce, poolManager);
    }

    function exposedDeployLpTokenImpl(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        external
    {
        _deployLpTokenImpl(outrunDeployer, deployerNamespace, nonce);
    }

    function exposedSelectProxySalt(
        IOutrunDeployer outrunDeployer,
        address deployerNamespace,
        uint256 nonce,
        address hookOwner,
        address hookTreasury,
        IPoolManager poolManager,
        address hookLauncher,
        address referralRegistry
    ) external view returns (bytes32 salt, address proxy, bool reuseExistingProxy) {
        return _selectProxySalt(
            outrunDeployer,
            deployerNamespace,
            nonce,
            hookOwner,
            hookTreasury,
            poolManager,
            hookLauncher,
            referralRegistry
        );
    }
}

contract DeployMemeverseHookProxyTest is Test {
    using Bytes32AddressLib for bytes32;

    address internal constant POOL_MANAGER = address(0x1001);
    address internal constant HOOK_OWNER = address(0x1002);
    address internal constant HOOK_TREASURY = address(0x1003);
    address internal constant DEPLOYER_NAMESPACE = address(0x1004);
    address internal constant HOOK_LAUNCHER = address(0x1005);
    /// @dev Referral Registry proxy address. Tests etch runtime code here; the only thing the deploy script
    ///      reads from the Registry is what its `hook()` getter answers.
    address internal constant REFERRAL_REGISTRY = address(0x1006);
    /// @dev Broadcaster key and deployment nonce used by the tests that drive `run()`.
    uint256 internal constant RUN_PRIVATE_KEY = 1;
    uint256 internal constant RUN_DEPLOYMENT_NONCE = 7;

    // Solmate CREATE3 minimal proxy bytecode hash, derived independently here (same value as
    // Create3AddressLib.CREATE3_PROXY_BYTECODE_HASH).
    bytes32 internal constant CREATE3_PROXY_BYTECODE_HASH = keccak256(hex"67363d3d37363d34f03d5260086018f3");
    bytes4 internal constant UNUSABLE_HOOK_OWNER_SELECTOR = bytes4(keccak256("UnusableHookOwner(address)"));
    bytes4 internal constant OWNABLE_UNAUTHORIZED_ACCOUNT_SELECTOR =
        bytes4(keccak256("OwnableUnauthorizedAccount(address)"));

    OutrunDeployer internal outrunDeployer;
    DeployMemeverseHookProxyHarness internal script;

    function setUp() external {
        outrunDeployer = new OutrunDeployer(address(this));
        script = new DeployMemeverseHookProxyHarness();
        // Expected-codehash env pins default to unset: every reuse-path test that needs them calls
        // `_setExpectedImplementationCodehashes` with the real runtime hashes, and an unset (or zero)
        // value makes `_requireCodehashMatch` revert ExpectedCodehashNotSet identically.
    }

    function testMinesSaltForOutrunDeployerAddressWithExpectedHookFlags() external view {
        (bytes32 salt, address proxy) =
            script.mineProxySalt(IOutrunDeployer(address(outrunDeployer)), DEPLOYER_NAMESPACE);

        assertEq(uint160(proxy) & script.uniswapV4HookFlagMask(), script.memeverseHookFlags());
        assertEq(outrunDeployer.getDeployed(DEPLOYER_NAMESPACE, salt), proxy);
    }

    function testMineProxySaltSkipsOccupiedMatchingAddress() external {
        (bytes32 occupiedSalt, address occupiedProxy) =
            script.mineProxySalt(IOutrunDeployer(address(outrunDeployer)), DEPLOYER_NAMESPACE);
        vm.etch(occupiedProxy, hex"01");

        (bytes32 nextSalt, address nextProxy) =
            script.mineProxySalt(IOutrunDeployer(address(outrunDeployer)), DEPLOYER_NAMESPACE);

        assertTrue(nextSalt != occupiedSalt);
        assertTrue(nextProxy != occupiedProxy);
        assertEq(uint160(nextProxy) & script.uniswapV4HookFlagMask(), script.memeverseHookFlags());
    }

    function testSameSaltPredictsDeterministicAddress() external view {
        bytes32 salt = bytes32(uint256(123));

        // Independent derivation of the CREATE3 prediction: OutrunDeployer namespaces the salt by
        // hashing it with the deployer address, then resolves the solmate CREATE3 layout — a CREATE2
        // proxy (fixed 15-byte bytecode below) deployed by the OutrunDeployer itself, with the final
        // contract at that proxy's nonce-1 address.
        bytes32 namespacedSalt = keccak256(abi.encodePacked(DEPLOYER_NAMESPACE, salt));
        bytes32 proxyBytecodeHash = keccak256(hex"67363d3d37363d34f03d5260086018f3");
        address create2Proxy = address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(bytes1(0xFF), address(outrunDeployer), namespacedSalt, proxyBytecodeHash)
                    )
                )
            )
        );
        address expected = address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", create2Proxy, hex"01")))));

        assertEq(outrunDeployer.getDeployed(DEPLOYER_NAMESPACE, salt), expected);
    }

    function testDeployProxyInitializesHookAtMinedAddress() external {
        (bytes32 salt, address predictedProxy,) = script.exposedSelectProxySalt(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            1,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        MemeverseUniswapHookUpgradeable hook = MemeverseUniswapHookUpgradeable(r.hookProxy);

        assertEq(outrunDeployer.getDeployed(address(script), salt), predictedProxy);
        assertEq(r.hookProxy, predictedProxy);
        assertGt(r.hookImplementation.code.length, 0);
        assertGt(r.hookProxy.code.length, 0);
        // UUPS carries no ProxyAdmin: only the implementation slot is checked (owner is verified via hook.owner()).
        assertGt(r.lpTokenImplementation.code.length, 0);
        assertGt(r.swapFacet.code.length, 0);
        assertGt(r.dynamicFeeFacet.code.length, 0);
        assertGt(r.settlementFacet.code.length, 0);
        assertEq(uint160(r.hookProxy) & script.uniswapV4HookFlagMask(), script.memeverseHookFlags());
        assertEq(hook.owner(), HOOK_OWNER);
        assertEq(hook.treasury(), HOOK_TREASURY);
        assertEq(hook.launcher(), HOOK_LAUNCHER);
        assertEq(hook.referralRegistry(), REFERRAL_REGISTRY, "referral registry bound at deploy");
        assertEq(address(hook.poolManager()), POOL_MANAGER);
        assertEq(hook.lpTokenImplementation(), r.lpTokenImplementation);
        assertEq(hook.swapFacet(), r.swapFacet);
        assertEq(hook.dynamicFeeFacet(), r.dynamicFeeFacet);
        assertEq(hook.settlementFacet(), r.settlementFacet);
        // Each facet binds the same PoolManager immutably; under delegatecall it settles/takes against it.
        assertEq(address(ImmutableState(r.swapFacet).poolManager()), POOL_MANAGER);
        assertEq(address(ImmutableState(r.dynamicFeeFacet).poolManager()), POOL_MANAGER);
        assertEq(address(ImmutableState(r.settlementFacet).poolManager()), POOL_MANAGER);
        assertEq(
            address(uint160(uint256(vm.load(r.hookProxy, ERC1967Utils.IMPLEMENTATION_SLOT)))), r.hookImplementation
        );
    }

    function testRunReadsDeploymentNonceFromEnv() external {
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(address(0)));
        address deploymentSender = _setUpRun();

        (bytes32 expectedHookImplSalt, address expectedHookImpl) = script.exposedComputeHookImpl(
            IOutrunDeployer(address(outrunDeployer)), deploymentSender, RUN_DEPLOYMENT_NONCE
        );
        (bytes32 expectedLpTokenImplSalt, address expectedLpTokenImpl) = script.exposedComputeLpTokenImpl(
            IOutrunDeployer(address(outrunDeployer)), deploymentSender, RUN_DEPLOYMENT_NONCE
        );
        (bytes32 expectedSettlementFacetSalt, address expectedSettlementFacet) = script.exposedComputeSettlementFacet(
            IOutrunDeployer(address(outrunDeployer)), deploymentSender, RUN_DEPLOYMENT_NONCE
        );
        (bytes32 expectedSwapFacetSalt, address expectedSwapFacet) = script.exposedComputeSwapFacet(
            IOutrunDeployer(address(outrunDeployer)), deploymentSender, RUN_DEPLOYMENT_NONCE
        );
        (bytes32 expectedDynamicFeeFacetSalt, address expectedDynamicFeeFacet) = script.exposedComputeDynamicFeeFacet(
            IOutrunDeployer(address(outrunDeployer)), deploymentSender, RUN_DEPLOYMENT_NONCE
        );

        DeployMemeverseHookProxy.DeploymentResult memory r = script.run();

        assertEq(r.hookImplementation, expectedHookImpl);
        assertEq(r.lpTokenImplementation, expectedLpTokenImpl);
        assertEq(r.swapFacet, expectedSwapFacet);
        assertEq(r.dynamicFeeFacet, expectedDynamicFeeFacet);
        assertEq(r.settlementFacet, expectedSettlementFacet);
        assertEq(
            MemeverseUniswapHookUpgradeable(r.hookProxy).launcher(), HOOK_LAUNCHER, "hook launcher bound at deploy"
        );
        assertEq(
            MemeverseUniswapHookUpgradeable(r.hookProxy).referralRegistry(),
            REFERRAL_REGISTRY,
            "hook referral registry bound at deploy"
        );
        assertGt(r.hookProxy.code.length, 0);
        assertEq(outrunDeployer.getDeployed(deploymentSender, expectedHookImplSalt), expectedHookImpl);
        assertEq(outrunDeployer.getDeployed(deploymentSender, expectedLpTokenImplSalt), expectedLpTokenImpl);
        assertEq(outrunDeployer.getDeployed(deploymentSender, expectedSwapFacetSalt), expectedSwapFacet);
        assertEq(outrunDeployer.getDeployed(deploymentSender, expectedDynamicFeeFacetSalt), expectedDynamicFeeFacet);
        assertEq(outrunDeployer.getDeployed(deploymentSender, expectedSettlementFacetSalt), expectedSettlementFacet);
    }

    function testDeployProxyRejectsHookOwnerEqualToPredictedHookProxy() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        address selectedProxy = script.getPredictedProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            nonce,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );

        _deployExpectingRevert(abi.encodeWithSelector(UNUSABLE_HOOK_OWNER_SELECTOR, selectedProxy), selectedProxy);
    }

    function testReusesExistingDeployment() external {
        // First deploy: creates facets + hook proxy.
        DeployMemeverseHookProxy.DeploymentResult memory first = _deployHookProxyForTest();
        assertGt(first.lpTokenImplementation.code.length, 0);
        assertGt(first.swapFacet.code.length, 0);
        assertGt(first.dynamicFeeFacet.code.length, 0);
        assertGt(first.settlementFacet.code.length, 0);
        _setExpectedImplementationCodehashes(first.hookProxy);

        // Second deploy with same nonce: idempotent through the already validated hook proxy.
        vm.prank(address(script));
        DeployMemeverseHookProxy.DeploymentResult memory second = script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );

        // All addresses must be identical — deterministic CREATE3 salts guarantee this.
        assertEq(second.hookImplementation, first.hookImplementation);
        assertEq(second.hookProxy, first.hookProxy);
        assertEq(second.lpTokenImplementation, first.lpTokenImplementation);
        assertEq(second.swapFacet, first.swapFacet);
        assertEq(second.dynamicFeeFacet, first.dynamicFeeFacet);
        assertEq(second.settlementFacet, first.settlementFacet);

        // State is intact: owner, poolManager, and facet bindings unchanged.
        assertEq(MemeverseUniswapHookUpgradeable(second.hookProxy).owner(), HOOK_OWNER);
        assertEq(address(MemeverseUniswapHookUpgradeable(second.hookProxy).poolManager()), POOL_MANAGER);
        assertEq(MemeverseUniswapHookUpgradeable(second.hookProxy).lpTokenImplementation(), first.lpTokenImplementation);
        assertEq(MemeverseUniswapHookUpgradeable(second.hookProxy).swapFacet(), first.swapFacet);
        assertEq(MemeverseUniswapHookUpgradeable(second.hookProxy).dynamicFeeFacet(), first.dynamicFeeFacet);
        assertEq(MemeverseUniswapHookUpgradeable(second.hookProxy).settlementFacet(), first.settlementFacet);
    }

    function testSameNonceReuseRejectsStaleHookImplementationBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        // The stale fake implementation has its own slot-0 owner getter. Seed slot-0 owner so owner-read in
        // _validateExistingDeployment does not short-circuit before reaching the implementation-codehash
        // check this test targets.
        _assertStaleBytecodeReverts(
            r,
            r.hookImplementation,
            DeployMemeverseHookProxy.CodehashMismatch.selector,
            bytes32(0),
            bytes32(uint256(uint160(HOOK_OWNER)))
        );
    }

    /// @dev Deploys a hook proxy with the standard test config; shared by the stale-bytecode codehash tests.
    function _deployHookProxyForTest() internal returns (DeployMemeverseHookProxy.DeploymentResult memory r) {
        return _deployHookProxyForTest(1);
    }

    /// @dev Variant for tests that need a non-default nonce (e.g. nonce-scoped prediction tests).
    function _deployHookProxyForTest(uint256 nonce)
        internal
        returns (DeployMemeverseHookProxy.DeploymentResult memory r)
    {
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(address(0)));
        outrunDeployer.transferOwnership(address(script));
        vm.prank(address(script));
        r = script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            nonce
        );
    }

    /// @dev Re-runs `deployHookProxy` (nonce=1) under the script prank, expecting `encodedError`.
    ///      Consolidates the prank + expectRevert + redeploy sequence shared by the stale-bytecode,
    ///      slot-spoof, and UnusableHookOwner tests.
    function _deployExpectingRevert(bytes memory encodedError) internal {
        _deployExpectingRevert(encodedError, HOOK_OWNER);
    }

    /// @dev Variant for tests that pass a non-default hookOwner (e.g. UnusableHookOwner cases where
    ///      hookOwner is the predicted proxy/admin address). `_executeDeployment` runs
    ///      `_selectProxySaltWithSnapshot`, then `_requireUsableHookOwner`, then
    ///      `_requireRegistryBindableToHook`; this overload is used only by tests that revert before
    ///      the Registry probe, so no Registry code etch is needed.
    function _deployExpectingRevert(bytes memory encodedError, address hookOwner) internal {
        vm.prank(address(script));
        vm.expectRevert(encodedError);
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            hookOwner,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );
    }

    /// @dev Variant for tests that pass a non-default hookLauncher (e.g. launcher mismatch on reuse).
    function _deployExpectingRevert(bytes memory encodedError, address hookOwner, address hookLauncher) internal {
        _deployExpectingRevert(encodedError, hookOwner, hookLauncher, REFERRAL_REGISTRY);
    }

    /// @dev Variant for tests that pass non-default write-once bindings (launcher and/or referral Registry
    ///      mismatch on reuse).
    function _deployExpectingRevert(
        bytes memory encodedError,
        address hookOwner,
        address hookLauncher,
        address referralRegistry
    ) internal {
        vm.prank(address(script));
        vm.expectRevert(encodedError);
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            hookOwner,
            HOOK_TREASURY,
            hookLauncher,
            referralRegistry,
            1
        );
    }

    /// @dev Etches stale bytecode at `target`, then re-deploys expecting the codehash-mismatch revert.
    function _assertStaleBytecodeReverts(
        DeployMemeverseHookProxy.DeploymentResult memory r,
        address target,
        bytes4 mismatchSelector
    ) internal {
        bytes32 expectedCodehash = target.codehash;
        _setExpectedImplementationCodehashes(r.hookProxy);
        FakeDeploymentHook stale = new FakeDeploymentHook();
        vm.etch(target, address(stale).code);
        bytes32 currentCodehash = target.codehash;

        _deployExpectingRevert(abi.encodeWithSelector(mismatchSelector, target, expectedCodehash, currentCodehash));
    }

    /// @dev Variant that seeds a proxy storage slot before the stale-bytecode check — used by the
    ///      hook-implementation test where `FakeDeploymentHook.owner()` reads slot 0 under delegatecall.
    function _assertStaleBytecodeReverts(
        DeployMemeverseHookProxy.DeploymentResult memory r,
        address target,
        bytes4 mismatchSelector,
        bytes32 seedSlot,
        bytes32 seedValue
    ) internal {
        vm.store(r.hookProxy, seedSlot, seedValue);
        _assertStaleBytecodeReverts(r, target, mismatchSelector);
    }

    function testSameNonceReuseRejectsStaleSwapFacetBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _assertStaleBytecodeReverts(r, r.swapFacet, DeployMemeverseHookProxy.CodehashMismatch.selector);
    }

    function testSameNonceReuseRejectsStaleDynamicFeeFacetBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _assertStaleBytecodeReverts(r, r.dynamicFeeFacet, DeployMemeverseHookProxy.CodehashMismatch.selector);
    }

    function testSameNonceReuseRejectsStaleSettlementFacetBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _assertStaleBytecodeReverts(r, r.settlementFacet, DeployMemeverseHookProxy.CodehashMismatch.selector);
    }

    function testSameNonceReuseRejectsStaleLPTokenImplementationBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _assertStaleBytecodeReverts(r, r.lpTokenImplementation, DeployMemeverseHookProxy.CodehashMismatch.selector);
    }

    function testSameNonceReuseRejectsStaleHookProxyBytecode() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        // proxy.codehash is checked first in _validateExistingImplementationCodehashes, so etching stale
        // bytecode at the proxy trips CodehashMismatch before any slot is read.
        _assertStaleBytecodeReverts(r, r.hookProxy, DeployMemeverseHookProxy.CodehashMismatch.selector);
    }

    /// @notice A reused proxy whose owner slot was corrupted is rejected at the deeper
    ///         _validateExistingDeployment layer (owner mismatch); under UUPS there is no ProxyAdmin, so the
    ///         corrupted owner slot is the only signal needed.
    /// @dev Corrupts the ERC7201 `outrun.storage.Ownable` slot; codehash checks still pass (a storage write
    ///      doesn't change bytecode), and the script reaches `_validateExistingDeployment` which reverts with
    ///      `ExistingHookOwnerMismatch`. Other storage-backed fields (treasury) follow the same mechanism;
    ///      code-backed fields (impl/lpTokenImpl/facets/poolManager) are guarded earlier by the codehash checks.
    function testSameNonceReuseRejectsExistingHookOwnerMismatch() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(r.hookProxy);
        // UUPS has no ProxyAdmin: corrupting only the proxy owner slot falls through to
        // `_validateExistingDeployment` which reverts `ExistingHookOwnerMismatch`.
        bytes32 OWNABLE_SLOT = 0x7f241041d6960443a72c6e46e3b41069d0f1a8933ddb434b1da86a3f3cba9f00;
        address stranger = address(0xB0B0);
        vm.store(r.hookProxy, OWNABLE_SLOT, bytes32(uint256(uint160(stranger))));
        _deployExpectingRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ExistingHookOwnerMismatch.selector, r.hookProxy, HOOK_OWNER, stranger
            )
        );
    }

    /// @notice A same-nonce reuse that supplies a different launcher is rejected.
    /// @dev The launcher is init-bound and write-once, so `_validateExistingDeployment` reverts
    ///      `ExistingHookLauncherMismatch` when the caller-supplied launcher differs from the on-chain binding
    ///      (a stale/wrong MEMEVERSE_LAUNCHER env must not be silently accepted on reuse).
    function testSameNonceReuseRejectsExistingHookLauncherMismatch() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(r.hookProxy);
        address stranger = address(0xB0B0);
        _deployExpectingRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ExistingHookLauncherMismatch.selector, r.hookProxy, stranger, HOOK_LAUNCHER
            ),
            HOOK_OWNER,
            stranger
        );
    }

    /// @notice A same-nonce reuse that supplies a different referral Registry is rejected.
    /// @dev The Registry pointer is init-bound and write-once like the launcher, so
    ///      `_validateExistingDeployment` reverts `ExistingHookReferralRegistryMismatch` when the
    ///      caller-supplied Registry differs from the on-chain binding (a stale/wrong
    ///      MEMEVERSE_REFERRAL_REGISTRY env must not be silently accepted on reuse).
    function testSameNonceReuseRejectsExistingReferralRegistryMismatch() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(r.hookProxy);
        // Reuse-path validation rejects the mismatch before the deploy-time Registry probe, so
        // `stranger` may be codeless here.
        address stranger = address(0xB0B0);
        _deployExpectingRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ExistingHookReferralRegistryMismatch.selector,
                r.hookProxy,
                stranger,
                REFERRAL_REGISTRY
            ),
            HOOK_OWNER,
            HOOK_LAUNCHER,
            stranger
        );
    }

    /// @notice The Registry probe rejects a codeless Registry before any CREATE3 salt is spent: its `hook()`
    ///         staticcall returns no bytes, which lands in `ReferralRegistryProbeFailed`.
    function testDeployProxyRejectsReferralRegistryWithoutCode() external {
        address registryWithoutCode = makeAddr("ReferralRegistryWithoutCode");
        _forbidDeploys();
        _deployExpectingRevert(
            abi.encodeWithSelector(DeployMemeverseHookProxy.ReferralRegistryProbeFailed.selector, registryWithoutCode),
            HOOK_OWNER,
            HOOK_LAUNCHER,
            registryWithoutCode
        );
    }

    /// @notice A Registry whose `hook()` answers zero (no hook bound yet) passes the probe and the run
    ///         deploys.
    /// @dev The proxy address is predicted before the deploy: afterwards the same prediction would take the
    ///      reuse path, which demands the ops-pinned codehashes.
    function testDeployProxyDeploysWhenRegistryHookIsUnbound() external {
        address predictedProxy = script.getPredictedProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            1,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );

        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();

        assertGt(r.hookProxy.code.length, 0, "hook proxy deployed");
        assertEq(r.hookProxy, predictedProxy, "hook proxy at the selected address");
        assertEq(MemeverseUniswapHookUpgradeable(r.hookProxy).referralRegistry(), REFERRAL_REGISTRY);
    }

    /// @notice The Registry's write-once `hook` pointer is probed before the run spends a CREATE3 salt. A
    ///         Registry whose `hook()` reverts, returns nothing, returns too little, or returns a word that is
    ///         not an address stops the deployment with the named error, and the deployer is never asked to
    ///         deploy.
    function testDeployProxyRevertsWhenRegistryHookProbeFails() external {
        _forbidDeploys();
        bytes[4] memory unreadableRegistries = [
            // Reverts with a 4-byte custom error.
            _registryRevertingWith(bytes4(keccak256("HookUnavailable()"))),
            hex"00", // STOP: the call succeeds with no return data.
            hex"6000600052601f6000f3", // 31 zero bytes: one short of an address word.
            // An address word with non-zero bytes above the address: not a decodable address.
            _registryAnsweringWord(bytes32((uint256(1) << 160) | uint256(uint160(address(0xB0B0)))))
        ];

        for (uint256 i = 0; i < unreadableRegistries.length; i++) {
            vm.etch(REFERRAL_REGISTRY, unreadableRegistries[i]);
            // The four-argument variant leaves the Registry fixture as arranged above.
            _deployExpectingRevert(
                abi.encodeWithSelector(
                    DeployMemeverseHookProxy.ReferralRegistryProbeFailed.selector, REFERRAL_REGISTRY
                ),
                HOOK_OWNER,
                HOOK_LAUNCHER,
                REFERRAL_REGISTRY
            );
        }

        _assertNothingDeployed(address(script), 1);
    }

    /// @notice A Registry that is already bound to another hook could never be registered with the hook this
    ///         run deploys, so the run stops with the named error before any deploy.
    function testDeployProxyRevertsWhenRegistryIsAlreadyBoundToAnotherHook() external {
        address otherHook = address(0xB0B0);
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(otherHook));
        _forbidDeploys();

        _deployExpectingRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ReferralRegistryAlreadyBound.selector, REFERRAL_REGISTRY, otherHook
            ),
            HOOK_OWNER,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );

        _assertNothingDeployed(address(script), 1);
    }

    /// @notice `run()` applies the same Registry probe as `deployHookProxy`: a Registry whose `hook()` cannot
    ///         be read fails the run before any deploy.
    function testRunRevertsWhenRegistryHookProbeFails() external {
        address deploymentSender = _setUpRun();
        vm.etch(REFERRAL_REGISTRY, hex"00");
        _forbidDeploys();

        vm.expectRevert(
            abi.encodeWithSelector(DeployMemeverseHookProxy.ReferralRegistryProbeFailed.selector, REFERRAL_REGISTRY)
        );
        script.run();
        vm.stopBroadcast();

        _assertNothingDeployed(deploymentSender, RUN_DEPLOYMENT_NONCE);
    }

    /// @notice `run()` applies the same Registry probe as `deployHookProxy`: a Registry bound to another hook
    ///         fails the run before any deploy.
    function testRunRevertsWhenRegistryIsAlreadyBoundToAnotherHook() external {
        address deploymentSender = _setUpRun();
        address otherHook = address(0xB0B0);
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(otherHook));
        _forbidDeploys();

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ReferralRegistryAlreadyBound.selector, REFERRAL_REGISTRY, otherHook
            )
        );
        script.run();
        vm.stopBroadcast();

        _assertNothingDeployed(deploymentSender, RUN_DEPLOYMENT_NONCE);
    }

    /// @notice A same-nonce re-run that reuses an existing hook proxy passes the Registry probe when the
    ///         Registry is already bound to that proxy, as it is once `setHook` has run.
    function testSameNonceReusePassesWhenRegistryIsBoundToTheExistingHookProxy() external {
        DeployMemeverseHookProxy.DeploymentResult memory first = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(first.hookProxy);
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(first.hookProxy));

        vm.prank(address(script));
        DeployMemeverseHookProxy.DeploymentResult memory second = script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );

        assertEq(second.hookProxy, first.hookProxy, "existing hook proxy reused");
        assertEq(second.hookImplementation, first.hookImplementation, "existing implementation reused");
        assertEq(
            MemeverseUniswapHookUpgradeable(second.hookProxy).referralRegistry(), REFERRAL_REGISTRY, "same Registry"
        );
    }

    /// @notice The allowance for an already bound Registry covers only the proxy a same-nonce re-run reuses:
    ///         bound to any other hook, the Registry refuses the re-run too.
    function testSameNonceReuseRevertsWhenRegistryIsBoundToAnotherHook() external {
        DeployMemeverseHookProxy.DeploymentResult memory first = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(first.hookProxy);
        address otherHook = address(0xB0B0);
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(otherHook));
        _forbidDeploys();

        vm.prank(address(script));
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ReferralRegistryAlreadyBound.selector, REFERRAL_REGISTRY, otherHook
            )
        );
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );

        assertGt(first.hookProxy.code.length, 0, "the existing deployment is untouched");
    }

    /// @notice A new nonce deploys a fresh hook, so the Registry must not be bound at all. Bound to the hook
    ///         of an earlier nonce, it refuses the run before any deploy.
    function testNewNonceRevertsWhenRegistryIsAlreadyBound() external {
        DeployMemeverseHookProxy.DeploymentResult memory first = _deployHookProxyForTest();
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(first.hookProxy));
        _forbidDeploys();

        vm.prank(address(script));
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.ReferralRegistryAlreadyBound.selector, REFERRAL_REGISTRY, first.hookProxy
            )
        );
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            2
        );

        _assertNothingDeployed(address(script), 2);
    }

    /// @notice The deploy sentinel of the Registry probe tests is live: once the Registry answers, the same
    ///         run reaches the deployer and stops on it. A probe test that observes the probe's own error has
    ///         therefore not reached any deploy.
    function testDeploySentinelStopsTheRunAtItsFirstDeploy() external {
        vm.etch(REFERRAL_REGISTRY, _registryAnsweringHook(address(0)));
        outrunDeployer.transferOwnership(address(script));
        _forbidDeploys();

        vm.prank(address(script));
        vm.expectRevert(_mustNotBeCalled());
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );
    }

    /// @dev Points `run()` at this test's deployer, PoolManager, hook configuration, and Registry.
    function _setDeploymentEnv(uint256 privateKey, uint256 deploymentNonce) internal {
        vm.setEnv("PRIVATE_KEY", vm.toString(privateKey));
        vm.setEnv("OUTRUN_DEPLOYER", vm.toString(address(outrunDeployer)));
        vm.setEnv("POOL_MANAGER", vm.toString(POOL_MANAGER));
        vm.setEnv("HOOK_OWNER", vm.toString(HOOK_OWNER));
        vm.setEnv("HOOK_TREASURY", vm.toString(HOOK_TREASURY));
        vm.setEnv("MEMEVERSE_LAUNCHER", vm.toString(HOOK_LAUNCHER));
        vm.setEnv("MEMEVERSE_REFERRAL_REGISTRY", vm.toString(REFERRAL_REGISTRY));
        vm.setEnv("DEPLOYMENT_NONCE", vm.toString(deploymentNonce));
    }

    /// @dev What a test needs before `run()` can reach the Registry probe: the deployer owned by the
    ///      broadcasting sender and the script environment. The Registry fixture is left to the test.
    function _setUpRun() internal returns (address deploymentSender) {
        deploymentSender = vm.addr(RUN_PRIVATE_KEY);
        outrunDeployer.transferOwnership(deploymentSender);
        _setDeploymentEnv(RUN_PRIVATE_KEY, RUN_DEPLOYMENT_NONCE);
        script.setUp();
    }

    /// @dev Runtime code answering every call with the 32-byte word `word`: PUSH32 word; MSTORE(0, word);
    ///      RETURN(0, 32). A left-padded address in the word makes `hook()` answer that address.
    function _registryAnsweringWord(bytes32 word) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"7f", word, hex"60005260206000f3");
    }

    /// @dev Registry runtime code whose `hook()` answers `boundHook`.
    function _registryAnsweringHook(address boundHook) internal pure returns (bytes memory) {
        return _registryAnsweringWord(bytes32(uint256(uint160(boundHook))));
    }

    /// @dev Registry runtime code that reverts every call with the 4-byte `selector`:
    ///      PUSH4 selector; SHL into the top 4 bytes of the word; MSTORE(0, word); REVERT(0, 4).
    function _registryRevertingWith(bytes4 selector) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"63", selector, hex"60e01b60005260046000fd");
    }

    /// @dev Revert data of a call the test forbids.
    function _mustNotBeCalled() internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", "must not be called");
    }

    /// @dev Makes every `deploy` call to the CREATE3 deployer revert with `_mustNotBeCalled()`. A run that
    ///      then stops with its own named error has provably not reached its first deploy.
    function _forbidDeploys() internal {
        vm.mockCallRevert(address(outrunDeployer), IOutrunDeployer.deploy.selector, _mustNotBeCalled());
    }

    /// @dev Nothing of `nonce` exists in `namespace`: neither the five artifacts nor the CREATE3 proxies their
    ///      salts would occupy, so no salt has been consumed.
    function _assertNothingDeployed(address namespace, uint256 nonce) internal view {
        IOutrunDeployer deployer = IOutrunDeployer(address(outrunDeployer));
        (bytes32 lpTokenImplSalt, address lpTokenImpl) = script.exposedComputeLpTokenImpl(deployer, namespace, nonce);
        (bytes32 swapFacetSalt, address swapFacet) = script.exposedComputeSwapFacet(deployer, namespace, nonce);
        (bytes32 dynamicFeeFacetSalt, address dynamicFeeFacet) =
            script.exposedComputeDynamicFeeFacet(deployer, namespace, nonce);
        (bytes32 settlementFacetSalt, address settlementFacet) =
            script.exposedComputeSettlementFacet(deployer, namespace, nonce);
        (bytes32 hookImplSalt, address hookImpl) = script.exposedComputeHookImpl(deployer, namespace, nonce);

        assertEq(lpTokenImpl.code.length, 0, "LP token implementation deployed");
        assertEq(swapFacet.code.length, 0, "swap facet deployed");
        assertEq(dynamicFeeFacet.code.length, 0, "dynamic fee facet deployed");
        assertEq(settlementFacet.code.length, 0, "settlement facet deployed");
        assertEq(hookImpl.code.length, 0, "hook implementation deployed");
        assertEq(
            _create3ProxyAddress(namespace, lpTokenImplSalt).code.length, 0, "LP token implementation salt consumed"
        );
        assertEq(_create3ProxyAddress(namespace, swapFacetSalt).code.length, 0, "swap facet salt consumed");
        assertEq(_create3ProxyAddress(namespace, dynamicFeeFacetSalt).code.length, 0, "dynamic fee facet salt consumed");
        assertEq(_create3ProxyAddress(namespace, settlementFacetSalt).code.length, 0, "settlement facet salt consumed");
        assertEq(_create3ProxyAddress(namespace, hookImplSalt).code.length, 0, "hook implementation salt consumed");
    }

    /// @notice The Registry binding is mandatory: there is no "hook without a Registry" deployment mode.
    function testDeployProxyRejectsZeroReferralRegistry() external {
        vm.prank(address(script));
        vm.expectRevert(DeployMemeverseHookProxy.ZeroAddressNotAllowed.selector);
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            address(0),
            1
        );
    }

    /// @notice A reused proxy whose on-chain owner slot was rewritten to the proxy's own address
    ///         (self-ownership) is rejected on the reuse path because it would brick UUPS upgrades.
    /// @dev `_validateExistingDeployment` checks `_requireUsableHookOwner(actual.hookOwner, proxy)` before
    ///      comparing the owner with caller-supplied `HOOK_OWNER`, so this case reverts `UnusableHookOwner`.
    function testSameNonceReuseRejectsSelfOwnedProxy() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();
        _setExpectedImplementationCodehashes(r.hookProxy);
        // Rewrite the on-chain owner slot to the proxy address, simulating a self-owned (bricked) proxy.
        bytes32 OWNABLE_SLOT = 0x7f241041d6960443a72c6e46e3b41069d0f1a8933ddb434b1da86a3f3cba9f00;
        vm.store(r.hookProxy, OWNABLE_SLOT, bytes32(uint256(uint160(r.hookProxy))));
        _deployExpectingRevert(abi.encodeWithSelector(UNUSABLE_HOOK_OWNER_SELECTOR, r.hookProxy));
    }

    /// @notice Under UUPS the hook owner drives upgrades directly through the proxy (no ProxyAdmin): a
    ///         non-owner is rejected by `_authorizeUpgrade`'s `onlyOwner` guard, and the owner can upgrade
    ///         to a fresh implementation that itself carries UUPS (so the proxy never locks).
    function testOwnerCanUpgradeViaUUPS() external {
        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();

        MemeverseUniswapHookUpgradeable hook = MemeverseUniswapHookUpgradeable(r.hookProxy);
        address newOwner = address(0xB0B0);

        assertEq(hook.owner(), HOOK_OWNER);

        MemeverseUniswapHookV2 newImpl = new MemeverseUniswapHookV2(IPoolManager(POOL_MANAGER));

        // Non-owner upgrade is rejected by UUPS `_authorizeUpgrade` (onlyOwner) in the proxy delegatecall context.
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSelector(OWNABLE_UNAUTHORIZED_ACCOUNT_SELECTOR, newOwner));
        hook.upgradeToAndCall(address(newImpl), "");

        // Owner drives the upgrade directly via UUPS; the proxy address is preserved and V2's marker is live.
        vm.prank(HOOK_OWNER);
        hook.upgradeToAndCall(address(newImpl), "");
        assertEq(MemeverseUniswapHookV2(r.hookProxy).version(), 2);
    }

    function testNewNonceDeploysNewHookProxyInsteadOfReusingOlderProxy() external {
        DeployMemeverseHookProxy.DeploymentResult memory first = _deployHookProxyForTest();

        vm.prank(address(script));
        DeployMemeverseHookProxy.DeploymentResult memory second = script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            2
        );

        assertTrue(second.hookProxy != first.hookProxy);
        assertGt(second.hookProxy.code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(second.hookProxy).swapFacet().code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(second.hookProxy).dynamicFeeFacet().code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(second.hookProxy).settlementFacet().code.length, 0);
        assertEq(
            address(ImmutableState(MemeverseUniswapHookUpgradeable(second.hookProxy).swapFacet()).poolManager()),
            POOL_MANAGER
        );
    }

    function testOccupiedGlobalFirstHookFlagAddressDoesNotBlockNonceProxyDeploy() external {
        address globalFirstProxy = script.getPredictedProxy(IOutrunDeployer(address(outrunDeployer)), address(script));
        vm.etch(globalFirstProxy, hex"01");

        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest();

        assertTrue(r.hookProxy != globalFirstProxy);
        assertGt(r.hookProxy.code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(r.hookProxy).swapFacet().code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(r.hookProxy).dynamicFeeFacet().code.length, 0);
        assertGt(MemeverseUniswapHookUpgradeable(r.hookProxy).settlementFacet().code.length, 0);
        assertEq(
            address(ImmutableState(MemeverseUniswapHookUpgradeable(r.hookProxy).swapFacet()).poolManager()),
            POOL_MANAGER
        );
    }

    function testNonceScopedPredictedProxyMatchesDeployedProxy() external {
        // Skipped under coverage: the nonce=11 salt-mining loop blows past the per-call gas cap when
        // instrumentation is injected.
        if (vm.isContext(VmSafe.ForgeContext.Coverage)) return;

        uint256 nonce = 11;
        address predictedProxy = script.getPredictedProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            nonce,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );

        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest(nonce);

        assertEq(r.hookProxy, predictedProxy);
    }

    function testNonceScopedSelectedPredictionSkipsDirtyCandidate() external {
        uint256 nonce = 498;
        address firstCandidate =
            script.getPredictedProxy(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        vm.etch(firstCandidate, hex"01");

        address predictedProxy = script.getPredictedProxy(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            nonce,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );

        DeployMemeverseHookProxy.DeploymentResult memory r = _deployHookProxyForTest(nonce);

        assertTrue(predictedProxy != firstCandidate);
        assertEq(r.hookProxy, predictedProxy);
    }

    function testDeployProxyRejectsConsumedHookProxySaltBeforeIntermediateDeploys() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 hookProxySalt,,) = script.exposedSelectProxySalt(
            IOutrunDeployer(address(outrunDeployer)),
            address(script),
            nonce,
            HOOK_OWNER,
            HOOK_TREASURY,
            IPoolManager(POOL_MANAGER),
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY
        );
        address hookCreate3Proxy = _create3ProxyAddress(address(script), hookProxySalt);
        vm.etch(hookCreate3Proxy, hex"01");

        (, address lpTokenImpl) =
            script.exposedComputeLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        (bytes32 swapFacetSalt, address swapFacet) =
            script.exposedComputeSwapFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        (, address dynamicFeeFacet) =
            script.exposedComputeDynamicFeeFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        (, address settlementFacet) =
            script.exposedComputeSettlementFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        (, address hookImpl) =
            script.exposedComputeHookImpl(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);

        // If hook proxy salt validation is late, this occupied swap-facet CREATE3 proxy is hit first.
        vm.etch(_create3ProxyAddress(address(script), swapFacetSalt), hex"01");

        _deployExpectingRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.Create3SaltConsumed.selector, hookProxySalt, hookCreate3Proxy
            )
        );

        assertEq(lpTokenImpl.code.length, 0);
        assertEq(swapFacet.code.length, 0);
        assertEq(dynamicFeeFacet.code.length, 0);
        assertEq(settlementFacet.code.length, 0);
        assertEq(hookImpl.code.length, 0);
    }

    /// @dev Shared setup for the five same-nonce resume tests: a garbage-etched artifact must be
    ///      REUSED (deploy returns the occupied address, no revert) and the deployment continues
    ///      with the next artifact, consuming its CREATE3 salt. Asserted through the per-artifact
    ///      seams because the full deployHookProxy call is atomic in tests — a downstream garbage
    ///      revert would roll the whole call back, unlike a real broadcast where each step is its
    ///      own transaction.
    function _etchedResumeSetup() internal {
        outrunDeployer.transferOwnership(address(script));
    }

    function testDeployProxyResumesPastOccupiedLpTokenImplementation() external {
        _etchedResumeSetup();
        (, address lpTokenImpl) =
            script.exposedComputeLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.etch(lpTokenImpl, hex"01");
        vm.prank(address(script));
        script.exposedDeployLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        assertEq(lpTokenImpl.code.length, 1, "occupied artifact must be reused, not redeployed or burnt");
        (bytes32 swapFacetSalt,) =
            script.exposedComputeSwapFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.prank(address(script));
        script.exposedDeploySwapFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertGt(
            _create3ProxyAddress(address(script), swapFacetSalt).code.length, 0, "resume must consume the next salt"
        );
    }

    function testDeployProxyResumesPastOccupiedSwapFacet() external {
        _etchedResumeSetup();
        (, address swapFacet) =
            script.exposedComputeSwapFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.etch(swapFacet, hex"01");
        vm.prank(address(script));
        script.exposedDeploySwapFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertEq(swapFacet.code.length, 1, "occupied artifact must be reused, not redeployed or burnt");
        (bytes32 dynamicFeeFacetSalt,) =
            script.exposedComputeDynamicFeeFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.prank(address(script));
        script.exposedDeployDynamicFeeFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertGt(
            _create3ProxyAddress(address(script), dynamicFeeFacetSalt).code.length,
            0,
            "resume must consume the next salt"
        );
    }

    function testDeployProxyResumesPastOccupiedDynamicFeeFacet() external {
        _etchedResumeSetup();
        (, address dynamicFeeFacet) =
            script.exposedComputeDynamicFeeFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.etch(dynamicFeeFacet, hex"01");
        vm.prank(address(script));
        script.exposedDeployDynamicFeeFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertEq(dynamicFeeFacet.code.length, 1, "occupied artifact must be reused, not redeployed or burnt");
        (bytes32 settlementFacetSalt,) =
            script.exposedComputeSettlementFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.prank(address(script));
        script.exposedDeploySettlementFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertGt(
            _create3ProxyAddress(address(script), settlementFacetSalt).code.length,
            0,
            "resume must consume the next salt"
        );
    }

    function testDeployProxyResumesPastOccupiedSettlementFacet() external {
        _etchedResumeSetup();
        (, address settlementFacet) =
            script.exposedComputeSettlementFacet(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.etch(settlementFacet, hex"01");
        vm.prank(address(script));
        script.exposedDeploySettlementFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertEq(settlementFacet.code.length, 1, "occupied artifact must be reused, not redeployed or burnt");
        (bytes32 hookImplSalt,) =
            script.exposedComputeHookImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.prank(address(script));
        script.exposedDeployHookImpl(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertGt(
            _create3ProxyAddress(address(script), hookImplSalt).code.length, 0, "resume must consume the next salt"
        );
    }

    function testDeployProxyResumesPastOccupiedHookImplementation() external {
        _etchedResumeSetup();
        (bytes32 lpTokenSalt,) =
            script.exposedComputeLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        (, address hookImpl) =
            script.exposedComputeHookImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        vm.etch(hookImpl, hex"01");
        vm.prank(address(script));
        script.exposedDeployHookImpl(
            IOutrunDeployer(address(outrunDeployer)), address(script), 1, IPoolManager(POOL_MANAGER)
        );
        assertEq(hookImpl.code.length, 1, "occupied artifact must be reused, not redeployed or burnt");
        vm.prank(address(script));
        script.exposedDeployLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), 1);
        assertGt(_create3ProxyAddress(address(script), lpTokenSalt).code.length, 0, "resume must consume the next salt");
    }

    function testDeploySwapFacetRejectsConsumedCreate3Salt() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 salt,) =
            script.exposedComputeSwapFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        address create3Proxy = _create3ProxyAddress(address(script), salt);
        vm.etch(create3Proxy, hex"01");

        vm.expectPartialRevert(DeployMemeverseHookProxy.ArtifactCreate3SaltConsumed.selector);
        script.exposedDeploySwapFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), nonce, IPoolManager(POOL_MANAGER)
        );
    }

    function testDeployLPTokenImplRejectsConsumedCreate3Salt() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 salt,) =
            script.exposedComputeLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        address create3Proxy = _create3ProxyAddress(address(script), salt);
        vm.etch(create3Proxy, hex"01");

        vm.expectPartialRevert(DeployMemeverseHookProxy.ArtifactCreate3SaltConsumed.selector);
        script.exposedDeployLpTokenImpl(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
    }

    function testDeploySettlementFacetRejectsConsumedCreate3Salt() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 salt,) =
            script.exposedComputeSettlementFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        address create3Proxy = _create3ProxyAddress(address(script), salt);
        vm.etch(create3Proxy, hex"01");

        vm.expectPartialRevert(DeployMemeverseHookProxy.ArtifactCreate3SaltConsumed.selector);
        script.exposedDeploySettlementFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), nonce, IPoolManager(POOL_MANAGER)
        );
    }

    function testDeployDynamicFeeFacetRejectsConsumedCreate3Salt() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 salt,) =
            script.exposedComputeDynamicFeeFacet(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        address create3Proxy = _create3ProxyAddress(address(script), salt);
        vm.etch(create3Proxy, hex"01");

        vm.expectPartialRevert(DeployMemeverseHookProxy.ArtifactCreate3SaltConsumed.selector);
        script.exposedDeployDynamicFeeFacet(
            IOutrunDeployer(address(outrunDeployer)), address(script), nonce, IPoolManager(POOL_MANAGER)
        );
    }

    function testDeployHookImplRejectsConsumedCreate3Salt() external {
        outrunDeployer.transferOwnership(address(script));

        uint256 nonce = 1;
        (bytes32 salt,) =
            script.exposedComputeHookImpl(IOutrunDeployer(address(outrunDeployer)), address(script), nonce);
        address create3Proxy = _create3ProxyAddress(address(script), salt);
        vm.etch(create3Proxy, hex"01");

        vm.expectPartialRevert(DeployMemeverseHookProxy.ArtifactCreate3SaltConsumed.selector);
        script.exposedDeployHookImpl(
            IOutrunDeployer(address(outrunDeployer)), address(script), nonce, IPoolManager(POOL_MANAGER)
        );
    }

    function testDeployProxyRejectsMismatchedDeployerNamespace() external {
        address wrongNamespace = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployMemeverseHookProxy.DeployerNamespaceMismatch.selector, address(this), wrongNamespace
            )
        );
        script.deployHookProxy(
            IOutrunDeployer(address(outrunDeployer)),
            wrongNamespace,
            IPoolManager(POOL_MANAGER),
            HOOK_OWNER,
            HOOK_TREASURY,
            HOOK_LAUNCHER,
            REFERRAL_REGISTRY,
            1
        );
    }

    function _create3ProxyAddress(address deployerNamespace, bytes32 salt)
        internal
        view
        returns (address create3Proxy)
    {
        bytes32 hashedSalt = keccak256(abi.encodePacked(deployerNamespace, salt));
        create3Proxy = keccak256(
                abi.encodePacked(bytes1(0xFF), address(outrunDeployer), hashedSalt, CREATE3_PROXY_BYTECODE_HASH)
            )
            .fromLast20Bytes();
    }

    function _setExpectedImplementationCodehashes(address proxy) internal {
        address hookImplementation = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        vm.setEnv("EXPECTED_HOOK_PROXY_CODEHASH", vm.toString(proxy.codehash));
        vm.setEnv("EXPECTED_HOOK_IMPLEMENTATION_CODEHASH", vm.toString(hookImplementation.codehash));
        address lpTokenImplementation = MemeverseUniswapHookUpgradeable(proxy).lpTokenImplementation();
        vm.setEnv("EXPECTED_LP_TOKEN_IMPLEMENTATION_CODEHASH", vm.toString(lpTokenImplementation.codehash));
        address swapFacet = MemeverseUniswapHookUpgradeable(proxy).swapFacet();
        vm.setEnv("EXPECTED_SWAP_FACET_CODEHASH", vm.toString(swapFacet.codehash));
        address dynamicFeeFacet = MemeverseUniswapHookUpgradeable(proxy).dynamicFeeFacet();
        vm.setEnv("EXPECTED_DYNAMIC_FEE_FACET_CODEHASH", vm.toString(dynamicFeeFacet.codehash));
        address settlementFacet = MemeverseUniswapHookUpgradeable(proxy).settlementFacet();
        vm.setEnv("EXPECTED_SETTLEMENT_FACET_CODEHASH", vm.toString(settlementFacet.codehash));
    }
}
