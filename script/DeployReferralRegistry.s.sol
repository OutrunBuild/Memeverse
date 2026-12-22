// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseScript} from "./BaseScript.s.sol";
import {console} from "forge-std/console.sol";
import {Create3AddressLib} from "./deployment/Create3AddressLib.sol";
import {IOutrunDeployer} from "./deployment/interfaces/IOutrunDeployer.sol";
import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../src/referral/MemeverseReferralRegistryUpgradeable.sol";
import {IMemeverseReferralRegistry} from "../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {IMemeverseUniswapHook} from "../src/swap/interfaces/IMemeverseUniswapHook.sol";

/// @notice One activity threshold this script configures: the protocol fee, in one currency, that a referee
///         must generate within an epoch for its referrer to count it as an active referral.
struct CurrencyThreshold {
    /// @notice Environment variable that carries the currency address, such as `UUSD`.
    string envVar;
    /// @notice Currency address as read from the environment; zero when the entry is skipped.
    address currency;
    /// @notice Threshold in the currency's base units; zero when the entry is skipped.
    uint256 amount;
}

/// @notice The target state of the Registry, as read from the environment.
struct RegistryConfig {
    /// @notice Accounts allowed to bind referrals on a user's behalf.
    address[] registrars;
    /// @notice Configured activity thresholds, in the order UUSD, UETH, UBNB.
    CurrencyThreshold[] thresholds;
    /// @notice Hook to bind. Zero while the caller has not set it: the `referral` batch runs before the
    ///         hook exists.
    address hook;
}

/// @notice An owner-only call on the Registry that is still to be made.
struct OwnerCall {
    /// @notice Contract the call is made on: the Registry proxy.
    address target;
    /// @notice Exact transaction data, ready to be submitted from the Registry owner.
    bytes callData;
    /// @notice Human-readable `function(arguments)`. The `setHook` entry continues with a fingerprint of
    ///         what it binds: the Registry, the hook, the implementation the hook runs, the hook's three
    ///         facets and the block of the report.
    string description;
}

/// @notice How the implementation on chain at the predicted address relates to this build.
enum ImplementationBuild {
    /// @notice Nothing was read: the implementation was not on chain.
    Unchecked,
    /// @notice Compiled from the sources and settings of this run.
    Same,
    /// @notice Compiled from other sources or settings.
    Other,
    /// @notice Its runtime code ends in no compiler metadata, so it is no build of this implementation.
    NoMetadata
}

/// @notice Everything the `referral` batch reads from the environment, validated before the first write.
struct RegistryPlan {
    /// @notice CREATE3 deployer both artifacts go through.
    IOutrunDeployer outrunDeployer;
    /// @notice Deployment generation, mixed into both CREATE3 salts.
    uint256 nonce;
    /// @notice Registry owner written by `initialize(owner)`.
    address owner;
    /// @notice Owner configuration read from the environment.
    RegistryConfig config;
    /// @notice Predicted implementation address.
    address implementation;
    /// @notice CREATE3 salt of the implementation.
    bytes32 implementationSalt;
    /// @notice Predicted proxy address: the Registry.
    address proxy;
    /// @notice CREATE3 salt of the proxy.
    bytes32 proxySalt;
    /// @notice How the implementation on chain relates to this build; read only when it is on chain.
    ImplementationBuild implementationBuild;
}

/// @title DeployReferralRegistry
/// @notice Deploys and wires the Memeverse referral Registry: its UUPS implementation and proxy, the owner
///         configuration that precedes the hook, the one-shot hook binding, and the post-deployment
///         checks.
/// @dev Two batches, selected by the `BATCH` environment variable:
///      - `referral`: implementation + proxy (`initialize(owner)`), then the registrar whitelist, the owner
///        configuration that must be in place before the hook exists. Activity thresholds need a bound hook
///        and are left to `referralwire`.
///      - `referralwire`: the one-shot `setHook` binding, then the activity thresholds, then the deployment
///        checks. It runs after the hook batch.
///
///      CONFIGURATION ORDER: `setActivityThreshold` accepts a non-zero threshold only when the hook is bound
///      and supports the currency, while `setProtocolFeeCurrency(currency, false)` refuses to unregister a
///      currency whose Registry threshold is non-zero. The script therefore writes thresholds only after
///      `setHook`, and reports every pending owner call in the order it can be submitted: registrars, then
///      the hook binding, then the thresholds.
///
///      DUAL-ROLE DEPLOYMENT: the Registry is initialized with `OWNER`, which may be a multisig, while the
///      script signs with the `PRIVATE_KEY` broadcaster. When the broadcaster is not the owner, every
///      owner-only call is skipped and reported instead: a WARNING log line and an `OwnerCallPending` event
///      per call, both carrying the exact calldata for the owner to submit. Nothing reverts for a skipped
///      owner call. The deployment checks at the end of `referralwire` stay fail-closed: they list the calls
///      still pending, then revert on the first unmet condition. So with a multisig owner the flow is
///      `referral`, the owner submits the logged registrar calls, then `referralwire` reports the hook
///      binding and threshold calls, and the owner submits those in order.
///
///      BINDING GATE: `referralwire` and the stand-alone deployment check read what guards the one-shot
///      hook binding before they send or print any owner call. A Registry bound to another hook is
///      refused. Whether the Registry is unbound or already bound to the hook, the hook must point back
///      at it and support every currency a threshold is configured for. So the three binding failures
///      revert before any value is printed or any owner call reported, and no batch sends, and no output
///      prints, a `setHook` that would bind the Registry wrongly: printed calldata is still an owner call
///      that would succeed.
///
///      BINDING REPORT: the `setHook` line reported to the owner carries a fingerprint of what it binds:
///      the Registry, the hook, the implementation the hook runs (read from its ERC-1967 implementation
///      slot), the hook's three facets and the block the report was made at. These fields name what is
///      being bound: the fingerprint changes with the hook address and with an upgrade of the hook's
///      implementation or of one of its facets. The calldata on that line stays a valid owner call after
///      `MEMEVERSE_UNISWAP_HOOK` changed, so every `setHook` report made before the change is void: before
///      signing a proposal, the owner compares it with the output of the latest `referralwire` run.
///
///      IDEMPOTENCY: every write whose target state is already in place is skipped, so a re-run at the same
///      `DEPLOYMENT_NONCE` only performs what is missing and never reverts because it was already done.
///
///      SAME-NONCE REUSE: an artifact that is already on chain at its predicted address is not deployed
///      again, and its line says `reused` instead of `deployed`. An artifact found on chain must then carry
///      the runtime code the operator pinned: the implementation
///      `EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH`, the proxy `EXPECTED_REGISTRY_PROXY_CODEHASH`. The pin
///      is the operator's anchor: the codehash a deployment of this script printed for the artifact. By
///      itself it cannot tell this build from an earlier one, because an operator may still hold the output
///      of the build that was interrupted after the sources changed. So a pin must be taken from the first
///      deployment output of the same build, and whatever is on chain must not be pinned to make the old
///      nonce pass. A variable is required only when its artifact is on chain, so a fresh deployment needs
///      neither.
///
///      BUILD CHECK: while the proxy is still missing, the implementation on chain must also be the one
///      this build compiles to, because the run would put the proxy on top of that code. A runtime code
///      ends with the compiler metadata, which covers the sources and the compiler settings, as they are,
///      comment and layout included, and never the contract address: it is the same wherever that build is
///      deployed. So the metadata of the code on chain is compared with the one of this build, and a run
///      interrupted after its implementation landed is resumed only from the sources it was interrupted
///      with. After a source change, that deployment is continued under a new `DEPLOYMENT_NONCE`, with the
///      pins of the new deployment's output. Once the proxy is on chain the check no longer refuses: a
///      deployed Registry keeps its code, a source change reaches it only through an owner upgrade, and a
///      re-run of `referral` at the same nonce only applies the owner configuration that is still missing.
///      The implementation line then says that the code on chain was built from another source state than
///      this run; the `referralwire` batch and the stand-alone deployment check print that line as well.
///
///      ATOMICITY: `run()` broadcasts through `BaseScript`, so each deployment and each configuration call
///      is its own on-chain transaction. After `--broadcast` a failure does not roll back earlier
///      transactions; recovery is a same-nonce re-run. Everything checkable by a read (environment values,
///      artifact presence on chain, a missing proxy's implementation being this build's, the pinned codehash
///      of an artifact that is reused, predicted addresses, the preconditions of the one-shot hook binding) is
///      checked before the first write, so a misconfiguration fails the dry-run with nothing on chain.
///
///      ADDRESSES: both artifacts are deployed through the OutrunDeployer (CREATE3: the address depends on
///      the sender and the salt, not on the creation code) with salt `keccak256(saltSeed ++ nonce)` in the
///      broadcaster's namespace. The addresses are therefore deterministic per
///      (OutrunDeployer, broadcaster, nonce) and identical on every chain that shares those three inputs.
///
///      ENVIRONMENT:
///      - `DEPLOYMENT_NONCE`: deployment generation, mixed into both CREATE3 salts.
///      - `OUTRUN_DEPLOYER`: CREATE3 deployer; the broadcaster must be its owner.
///      - `OWNER`: Registry owner written by `initialize`. Owner-only calls are sent by the script only
///        when the broadcaster is this address; otherwise they are logged for the owner. It must be an
///        account that can send transactions: the Registry proxy, its implementation and the
///        OutrunDeployer are refused, on a fresh deployment and on a re-run alike.
///      - `REFERRAL_REGISTRARS` (optional): comma-separated addresses allowed to bind referrals.
///      - `UUSD`, `UETH`, `UBNB` (each optional): currency addresses. Unset, empty or zero skips the
///        currency; its threshold is neither written nor checked.
///      - `MEMEVERSE_UNISWAP_HOOK`: hook proxy the `referralwire` batch binds.
///      - `EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH`, `EXPECTED_REGISTRY_PROXY_CODEHASH` (optional unless
///        an artifact is reused): runtime codehash the `referral` batch requires for an artifact it finds
///        on chain, as printed by the deployment that created it. See SAME-NONCE REUSE.
///
///      The `referral` batch prints one machine-readable line per artifact,
///      `<name> <deployed|reused> on <address> codehash <hash>`: the codehash is what the two
///      `EXPECTED_REGISTRY_*_CODEHASH` variables take. It prints `MEMEVERSE_REFERRAL_REGISTRY=<address>` as
///      its last line. The Registry address comes from that prediction only: the line is what the operator
///      pastes into `.env` before the hook deployment, which reads the variable.
contract DeployReferralRegistry is BaseScript {
    /// @notice CREATE3 salt seed of the implementation; the salt is `keccak256(seed ++ nonce)`.
    bytes internal constant SALT_SEED_REGISTRY_IMPLEMENTATION =
        hex"4d656d657665727365526566657272616c5265676973747279496d706c656d656e746174696f6e";
    /// @notice CREATE3 salt seed of the proxy; the salt is `keccak256(seed ++ nonce)`.
    bytes internal constant SALT_SEED_REGISTRY_PROXY =
        hex"4d656d657665727365526566657272616c526567697374727950726f7879";

    /// @notice Activity thresholds as token amounts on an 18-decimals scale: 35, 0.02 and 0.05 tokens.
    uint256 internal constant UUSD_THRESHOLD_SCALED18 = 35e18;
    uint256 internal constant UETH_THRESHOLD_SCALED18 = 2e16;
    uint256 internal constant UBNB_THRESHOLD_SCALED18 = 5e16;

    /// @notice Largest token decimals the threshold conversion accepts. The bound only keeps the power of
    ///         ten inside uint256; it is far above the decimals of any deployed asset.
    uint8 internal constant MAX_CURRENCY_DECIMALS = 36;

    /// @notice Note on the implementation line that the `referral` batch, the `referralwire` batch and the
    ///         deployment checks print for a Registry on chain that runs code compiled from other sources
    ///         or settings than this run.
    string internal constant BUILT_FROM_ANOTHER_SOURCE_NOTE =
        "built from a different source state than this run: this batch never replaces the code of a deployed Registry, that is an owner upgrade";

    /// @notice The same line for a Registry on chain that runs code that ends in no compiler metadata.
    string internal constant NO_METADATA_NOTE =
        "its code ends in no compiler metadata, so it is no build of this implementation: this batch never replaces the code of a deployed Registry, that is an owner upgrade";

    /// @notice Emitted for every owner-only call a batch leaves to the Registry owner: the configuration
    ///         the `referral` batch skips when the broadcaster is not the owner, and everything still
    ///         missing when `referralwire` runs. `callData` is the exact transaction data the owner submits.
    /// @dev The line printed next to it carries a fingerprint of what a `setHook` call binds: the hook, the
    ///      implementation the hook runs and its facets. Changing `MEMEVERSE_UNISWAP_HOOK` voids every
    ///      `setHook` report made before the change; before signing, the owner compares a proposal with the
    ///      output of the latest `referralwire` run.
    event OwnerCallPending(address indexed target, bytes callData);

    error UnknownBatch(string batch);
    error MissingEnvVariable(string envVar);
    /// @dev The owner is a contract of this deployment: the Registry proxy, its implementation or the
    ///      OutrunDeployer. None of them can send the owner-only calls.
    error RegistryOwnerUnusable(address owner);
    /// @dev The artifact address is empty while its CREATE3 proxy slot is taken: the salt was spent by a
    ///      failed inner deployment and can never be used again.
    error RegistrySaltConsumed(bytes saltSeed, bytes32 salt, address create3Proxy);
    error RegistryDeploymentMismatch(address expected, address actual);
    /// @dev A same-nonce re-run found an artifact on chain and the operator pinned no runtime codehash for
    ///      it: the variable is unset, empty or zero.
    error RegistryExpectedCodehashNotSet(string envVar);
    /// @dev The runtime code on chain at `artifact`, which a same-nonce re-run is about to reuse, is not
    ///      the code the operator pinned.
    error RegistryCodehashMismatch(address artifact, bytes32 expectedCodehash, bytes32 actualCodehash);
    /// @dev A same-nonce re-run found an implementation on chain, with the proxy still missing, whose
    ///      runtime code was not compiled from the sources of this run: the compiler metadata at the end of
    ///      that code is not the one of this build. The batch stops before any write, so no proxy is put on
    ///      top of that code. `expectedMetadataHash` is zero when the creation code of this build holds no
    ///      readable metadata: such a build cannot be told from another one, so it reuses nothing.
    error RegistryImplementationBuildMismatch(
        address implementation, bytes32 expectedMetadataHash, bytes32 actualMetadataHash
    );
    /// @dev A same-nonce re-run found an implementation on chain, with the proxy still missing, whose
    ///      runtime code does not end in compiler metadata: it is shorter than the two bytes that carry the
    ///      metadata length, that length is zero, or it is longer than the code can hold. Whatever is
    ///      deployed there, it is not the implementation of this build, and the operator's pin does not
    ///      change that.
    error RegistryImplementationMetadataUnreadable(address implementation, uint256 metadataLength, uint256 codeLength);
    error RegistryImplementationMismatch(address registry, address expected, address actual);
    error RegistryOwnerMismatch(address registry, address expected, address actual);
    error CurrencyDecimalsUnsupported(address currency, uint8 decimals);
    /// @dev A configured threshold that converts to zero would opt the currency out of referral economics.
    error CurrencyThresholdRoundsToZero(address currency, string envVar);
    /// @dev Two currency variables name the same token, so two different thresholds would target it.
    error DuplicateThresholdCurrency(address currency, string envVar, string otherEnvVar);
    error InvalidRegistrarEntry(string entry);
    /// @dev The Registry is already bound to a different hook; the binding is one-shot.
    error RegistryHookMismatch(address registry, address expectedHook, address actualHook);
    error HookRegistryMismatch(address hook, address expectedRegistry, address actualRegistry);
    /// @dev Deployment assertion: a currency with an activity threshold is not a protocol-fee currency of
    ///      the hook.
    error CurrencyNotSupportedByHook(address hook, address currency);
    error RegistrarNotWhitelisted(address registry, address registrar);
    error ActivityThresholdMismatch(address registry, address currency, uint256 expected, uint256 actual);

    /// @notice Runs the batch selected by the `BATCH` environment variable.
    /// @dev `referral` deploys the Registry and applies its owner configuration; `referralwire` binds the
    ///      hook and checks the deployment. Both batches act only on the Registry this script deploys at
    ///      the current `DEPLOYMENT_NONCE`: its proxy is the predicted CREATE3 address and must point at
    ///      the predicted implementation. A Registry that was upgraded afterwards no longer passes, so
    ///      these batches cannot serve as a post-upgrade check.
    ///
    ///      OWNER AND BROADCASTER: owner-only calls are sent only when the broadcaster is the Registry
    ///      owner. Otherwise they are logged for the owner with their exact calldata, and the batch goes on.
    ///      Pending calls are reported in executable order: registrars, the hook binding, then activity
    ///      thresholds.
    ///
    ///      TIMING: until the hook is bound, the first public swap of every referee on it reverts as a
    ///      whole. Run `referralwire` before the hook opens to users.
    function run() public broadcaster {
        string memory batch = _env("BATCH");
        bytes32 batchKey = keccak256(bytes(batch));
        if (batchKey == keccak256(bytes("referral"))) {
            _deployRegistry();
        } else if (batchKey == keccak256(bytes("referralwire"))) {
            _wireRegistry();
        } else {
            revert UnknownBatch(batch);
        }
    }

    // -----------------------------------------------------------------
    // Address prediction
    // -----------------------------------------------------------------

    /// @notice Predicts the CREATE3 salt and address of the Registry implementation.
    /// @dev The salt is `keccak256(saltSeed ++ nonce)`, namespaced by `deployerNamespace` inside
    ///      OutrunDeployer. The address is independent of the creation code, so it is the same on every
    ///      chain that shares the deployer, the OutrunDeployer and the nonce.
    /// @param outrunDeployer CREATE3 deployer.
    /// @param deployerNamespace Account that calls `OutrunDeployer.deploy`.
    /// @param nonce Deployment generation, mixed into the salt.
    /// @return salt Salt passed to `OutrunDeployer.deploy`.
    /// @return implementation Predicted implementation address.
    function predictRegistryImplementation(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        public
        view
        returns (bytes32 salt, address implementation)
    {
        (salt, implementation) = _predict(outrunDeployer, deployerNamespace, nonce, SALT_SEED_REGISTRY_IMPLEMENTATION);
    }

    /// @notice Predicts the CREATE3 salt and address of the Registry proxy.
    /// @dev Same derivation as `predictRegistryImplementation`, with the proxy seed.
    /// @param outrunDeployer CREATE3 deployer.
    /// @param deployerNamespace Account that calls `OutrunDeployer.deploy`.
    /// @param nonce Deployment generation, mixed into the salt.
    /// @return salt Salt passed to `OutrunDeployer.deploy`.
    /// @return proxy Predicted proxy address. This is the Registry address every other component uses.
    function predictRegistryProxy(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce)
        public
        view
        returns (bytes32 salt, address proxy)
    {
        (salt, proxy) = _predict(outrunDeployer, deployerNamespace, nonce, SALT_SEED_REGISTRY_PROXY);
    }

    // -----------------------------------------------------------------
    // Deployment checks
    // -----------------------------------------------------------------

    /// @notice Prints and checks the deployed state of `registry`: hook binding, the hook's Registry pointer,
    ///         registrar whitelist, activity thresholds, the hook's protocol-fee currencies, and the build
    ///         of the implementation the Registry runs.
    /// @dev Read-only and fail-closed. It gates the one-shot hook binding first, exactly as `referralwire`
    ///      does: the three binding failures (the Registry bound to another hook, the hook pointing at
    ///      another Registry, or a threshold currency the hook does not support) revert before any value
    ///      is printed or any owner call reported, whether the Registry is unbound or already bound to
    ///      the hook. A reported `setHook` is still a valid owner call that would succeed and bind the
    ///      Registry for good, and a threshold on a currency the hook rejects breaks every referred swap
    ///      in it. Once the gate passes, it prints every value, lists the owner calls that are still
    ///      pending with their exact calldata in executable order (registrars, hook binding, thresholds),
    ///      and only then reverts on the first remaining unmet condition. So it is both the last step of
    ///      `referralwire` and a stand-alone dry-run check:
    ///      `forge script script/DeployReferralRegistry.s.sol:DeployReferralRegistry` with
    ///      `--sig "checkReferralDeployment(address,address)" <registry> <hook>`.
    ///      Expected values come from the same environment variables the batches read.
    ///
    ///      BUILD REPORT: when the implementation the Registry runs is no build of this run, the check prints
    ///      the implementation line with its note, the line the `referral` batch prints for it, so that every
    ///      entry point says the same of a Registry.
    ///
    ///      DEPLOYMENT ASSERTION: every currency this script configures an activity threshold for must be
    ///      registered as a protocol-fee currency on the hook. A referred swap that yields a rebate or a
    ///      discount in a currency the hook does not support reverts as a whole, so such a currency fails
    ///      here. The Registry itself also refuses a non-zero threshold for a currency the bound hook does
    ///      not support, and the hook refuses to unregister a currency whose threshold is non-zero. It
    ///      covers the currencies named by `UUSD`, `UETH` and `UBNB`; a threshold set on another currency
    ///      must be asserted by the operator.
    ///
    ///      The check passes only when nothing this script configures is left to the owner: a configured
    ///      registrar or activity threshold that is not in effect fails it.
    /// @param registry Registry proxy address.
    /// @param hook Hook proxy address the Registry must be bound to.
    function checkReferralDeployment(address registry, address hook) public view {
        RegistryConfig memory config = _loadRegistryConfig();
        config.hook = hook;

        // Before anything is reported: the binding gate applies whether the Registry is unbound or
        // already bound to the hook. A pending `setHook` printed for a hook that is not safe to bind
        // would still succeed as an owner call.
        _requireBindingAllowed(registry, config);

        // Reported like everything else, after the gate: the code the Registry runs.
        address implementation = address(uint160(uint256(vm.load(registry, ERC1967Utils.IMPLEMENTATION_SLOT))));
        _logImplementationBuild(implementation);
        _logDeploymentState(registry, config);
        _logPendingOwnerCalls(_pendingRegistrarCalls(registry, config));
        _logPendingOwnerCalls(_pendingWiringCalls(registry, config));
        _logPendingOwnerCalls(_pendingThresholdCalls(registry, config));
        _requireDeploymentVerified(registry, config);
        console.log("Referral Registry deployment verified on %s", registry);
    }

    /// @dev Prints every value of the deployment checks, whether or not it matches, so the log shows the
    ///      whole picture before the first unmet condition reverts.
    function _logDeploymentState(address registry, RegistryConfig memory config) internal view {
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);
        IMemeverseUniswapHook hookContract = IMemeverseUniswapHook(config.hook);

        console.log("Registry.hook(): %s (expected %s)", registryContract.hook(), config.hook);
        console.log("hook.referralRegistry(): %s (expected %s)", hookContract.referralRegistry(), registry);

        for (uint256 i = 0; i < config.registrars.length; i++) {
            console.log(
                "Registry.isRegistrar(%s): %s", config.registrars[i], registryContract.isRegistrar(config.registrars[i])
            );
        }

        for (uint256 i = 0; i < config.thresholds.length; i++) {
            CurrencyThreshold memory entry = config.thresholds[i];
            if (entry.currency == address(0)) continue;
            console.log(
                "Registry.activityThreshold(%s): %s (expected %s)",
                entry.currency,
                registryContract.activityThreshold(entry.currency),
                entry.amount
            );
            console.log(
                "hook.supportedProtocolFeeCurrencies(%s): %s",
                entry.currency,
                hookContract.supportedProtocolFeeCurrencies(entry.currency)
            );
        }
    }

    /// @dev Reverts on the first unmet condition. The binding conditions come first and repeat the binding
    ///      gate as a defense in depth: a Registry bound to another hook and a hook that points at another
    ///      Registry cannot be repaired by any owner call, and a threshold on a currency the hook does not
    ///      support makes every referred swap in it revert. Every configured registrar must then be
    ///      whitelisted (extra on-chain registrars are not enumerated and need owner audit and removal), and
    ///      the configured activity thresholds must equal the configured values.
    function _requireDeploymentVerified(address registry, RegistryConfig memory config) internal view {
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        address boundHook = registryContract.hook();
        if (boundHook != config.hook) revert RegistryHookMismatch(registry, config.hook, boundHook);
        address hookRegistry = IMemeverseUniswapHook(config.hook).referralRegistry();
        if (hookRegistry != registry) revert HookRegistryMismatch(config.hook, registry, hookRegistry);
        _requireThresholdCurrenciesSupported(config.hook, config.thresholds);

        _requireRegistrarsApplied(registry, config);
        _requireThresholdsApplied(registry, config);
    }

    /// @dev Deployment assertion, made by the binding gate before any owner call is sent or reported, and
    ///      again by the deployment check: a currency with an activity threshold must be a protocol-fee
    ///      currency of the hook, because a referred swap that yields a rebate or a discount in a currency
    ///      the hook does not support reverts as a whole. Every configured currency is asserted, whether
    ///      its threshold is on chain yet or not: the environment loader refuses a threshold of zero, so
    ///      the script neither binds the Registry nor reports any owner call while a configured threshold
    ///      would land on an unsupported currency, whether the Registry is unbound or already bound to the
    ///      hook. The assertion covers the currencies named by `UUSD`, `UETH` and `UBNB`; a threshold set
    ///      on another currency must be asserted by the operator.
    function _requireThresholdCurrenciesSupported(address hook, CurrencyThreshold[] memory thresholds) internal view {
        for (uint256 i = 0; i < thresholds.length; i++) {
            CurrencyThreshold memory entry = thresholds[i];
            if (entry.currency == address(0)) continue;
            if (!IMemeverseUniswapHook(hook).supportedProtocolFeeCurrencies(entry.currency)) {
                revert CurrencyNotSupportedByHook(hook, entry.currency);
            }
        }
    }

    /// @dev Every configured registrar is whitelisted. Extra on-chain registrars are not enumerated; the
    ///      owner audits and removes them.
    function _requireRegistrarsApplied(address registry, RegistryConfig memory config) internal view {
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        for (uint256 i = 0; i < config.registrars.length; i++) {
            if (!registryContract.isRegistrar(config.registrars[i])) {
                revert RegistrarNotWhitelisted(registry, config.registrars[i]);
            }
        }
    }

    /// @dev Activity thresholds equal the configured ones.
    function _requireThresholdsApplied(address registry, RegistryConfig memory config) internal view {
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        for (uint256 i = 0; i < config.thresholds.length; i++) {
            CurrencyThreshold memory entry = config.thresholds[i];
            if (entry.currency == address(0)) continue;
            uint256 actual = registryContract.activityThreshold(entry.currency);
            if (actual != entry.amount) {
                revert ActivityThresholdMismatch(registry, entry.currency, entry.amount, actual);
            }
        }
    }

    /// @dev The reads that gate the one-shot hook binding, shared by `referralwire` and the stand-alone
    ///      check. They run before any owner call is sent or printed. A Registry bound to another hook is
    ///      refused: the binding cannot be redone. Whether the Registry is unbound or already bound to
    ///      this hook, the hook must point back at it and support every currency a threshold is configured
    ///      for: an unbound Registry is about to be bound by the batch or by the owner from the reported
    ///      calldata, and a bound one is checked and reported against the hook it is bound to.
    /// @return unbound Whether the Registry is not bound yet.
    function _requireBindingAllowed(address registry, RegistryConfig memory config)
        internal
        view
        returns (bool unbound)
    {
        address boundHook = IMemeverseReferralRegistry(registry).hook();
        if (boundHook != address(0) && boundHook != config.hook) {
            revert RegistryHookMismatch(registry, config.hook, boundHook);
        }
        unbound = boundHook == address(0);
        _requireHookReadyToBind(registry, config.hook, config.thresholds);
    }

    /// @dev Reads that must hold for the configured hook, whether the Registry is about to be bound or is
    ///      already bound to it: the hook's Registry pointer must name this Registry and every currency a
    ///      threshold is configured for must be a protocol-fee currency. The hook's Registry pointer has
    ///      no setter, so a hook that points elsewhere can never be bound to this Registry. A failed read
    ///      stops the run before any call is sent, printed or reported.
    function _requireHookReadyToBind(address registry, address hook, CurrencyThreshold[] memory thresholds)
        internal
        view
    {
        address hookRegistry = IMemeverseUniswapHook(hook).referralRegistry();
        if (hookRegistry != registry) revert HookRegistryMismatch(hook, registry, hookRegistry);
        _requireThresholdCurrenciesSupported(hook, thresholds);
    }

    // -----------------------------------------------------------------
    // `referral` batch
    // -----------------------------------------------------------------

    /// @dev Deploys the implementation and the proxy, then applies the owner configuration.
    function _deployRegistry() internal {
        RegistryPlan memory plan = _planRegistryDeployment();

        (address implementation, bool implementationReused) = _deployArtifact(
            plan.outrunDeployer,
            plan.implementationSalt,
            plan.implementation,
            type(MemeverseReferralRegistryUpgradeable).creationCode
        );
        // The proxy runs `initialize(owner)` in its constructor: the Registry never exists without an
        // owner.
        (address proxy, bool proxyReused) = _deployArtifact(
            plan.outrunDeployer,
            plan.proxySalt,
            plan.proxy,
            abi.encodePacked(
                type(ERC1967Proxy).creationCode,
                abi.encode(implementation, abi.encodeCall(MemeverseReferralRegistryCore.initialize, (plan.owner)))
            )
        );
        if (!proxyReused) _requireRegistryIdentity(proxy, implementation, plan.owner);

        OwnerCall[] memory pending = _pendingRegistrarCalls(proxy, plan.config);
        if (plan.owner == deployer) {
            _executeOwnerCalls(pending);
        } else {
            console.log(
                "WARNING: the broadcaster %s is not the Registry owner %s, so the registrar configuration is left to the owner.",
                deployer,
                plan.owner
            );
            _logPendingOwnerCalls(pending);
            _emitPendingOwnerCalls(pending);
        }

        // Machine-readable pins, one line per artifact. The wording says whether this run deployed the
        // artifact or reused it; the codehash is what a re-run must pin to reuse it. The implementation
        // line carries a note when the Registry on chain runs code from another source state. The last
        // line is the .env pin the hook deployment reads: paste it as is.
        _logLine(_artifactLine("MemeverseReferralRegistry", proxy, proxyReused, ""));
        _logLine(
            _artifactLine(
                "MemeverseReferralRegistryImplementation",
                implementation,
                implementationReused,
                _buildNote(plan.implementationBuild)
            )
        );
        console.log(registryEnvLine(proxy));
    }

    /// @notice The `.env` line that pins the Registry proxy for the hook deployment.
    /// @dev The `referral` batch prints this line last, so it is easy to copy into `.env`: the hook batch
    ///      reads `MEMEVERSE_REFERRAL_REGISTRY` and refuses to deploy without it.
    /// @param registry Registry proxy address.
    /// @return pin `MEMEVERSE_REFERRAL_REGISTRY=<address>`.
    function registryEnvLine(address registry) public pure returns (string memory pin) {
        pin = string.concat("MEMEVERSE_REFERRAL_REGISTRY=", vm.toString(registry));
    }

    /// @dev Gathers and validates everything the `referral` batch needs. The environment loader also
    ///      validates the configured activity thresholds, though the `referral` batch writes only the
    ///      registrar whitelist. Read-only, so a bad environment, an owner that cannot act or an artifact
    ///      that must not be reused fails the dry-run before any CREATE3 salt is spent.
    function _planRegistryDeployment() internal view returns (RegistryPlan memory plan) {
        plan.outrunDeployer = _outrunDeployer();
        plan.nonce = _requiredEnvUint("DEPLOYMENT_NONCE");
        plan.owner = _requiredEnvAddress("OWNER");
        plan.config = _loadRegistryConfig();

        (plan.implementationSalt, plan.implementation) =
            predictRegistryImplementation(plan.outrunDeployer, deployer, plan.nonce);
        (plan.proxySalt, plan.proxy) = predictRegistryProxy(plan.outrunDeployer, deployer, plan.nonce);
        console.log("MemeverseReferralRegistryImplementation predicted on %s", plan.implementation);
        console.log("MemeverseReferralRegistry predicted on %s", plan.proxy);

        // Refused on a fresh deployment and on a re-run alike. Runs before the deployment-artifact chain
        // reads below (implementation-slot identity, codehash pins, CREATE3 salt-slot availability), not
        // before all chain reads: the config and prediction reads above have already run.
        _requireUsableOwner(plan);

        // Same-nonce re-run: the batch reuses whatever is already on chain, so it must be this batch's own
        // deployment, in the code the operator pinned for it.
        if (plan.proxy.code.length != 0) {
            // The Registry found at the predicted address must be the one this batch deploys, otherwise the
            // configuration below would land on a foreign contract.
            _requireRegistryIdentity(plan.proxy, plan.implementation, plan.owner);
            _requireCodehashMatch(plan.proxy, "EXPECTED_REGISTRY_PROXY_CODEHASH");
        }
        // Checked on its own: a run interrupted before its proxy left the implementation on chain. The pin
        // is asked for whether or not the proxy is there. The build check is made only while the proxy is
        // missing: that is when this run would put the proxy on top of that code.
        if (plan.implementation.code.length != 0) {
            plan.implementationBuild = _implementationBuildOf(plan.implementation);
            if (plan.proxy.code.length == 0) {
                _requireImplementationOfThisBuild(plan.implementation, plan.implementationBuild);
            }
            _requireCodehashMatch(plan.implementation, "EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH");
        }
        _requireSaltAvailable(
            plan.outrunDeployer, SALT_SEED_REGISTRY_IMPLEMENTATION, plan.implementationSalt, plan.implementation
        );
        _requireSaltAvailable(plan.outrunDeployer, SALT_SEED_REGISTRY_PROXY, plan.proxySalt, plan.proxy);
    }

    // -----------------------------------------------------------------
    // `referralwire` batch
    // -----------------------------------------------------------------

    /// @dev Binds the hook, writes the activity thresholds after the binding, then checks the deployment.
    function _wireRegistry() internal {
        IOutrunDeployer outrunDeployer = _outrunDeployer();
        uint256 nonce = _requiredEnvUint("DEPLOYMENT_NONCE");
        address owner = _requiredEnvAddress("OWNER");
        RegistryConfig memory config = _loadRegistryConfig();
        config.hook = _requiredEnvAddress("MEMEVERSE_UNISWAP_HOOK");

        (, address implementation) = predictRegistryImplementation(outrunDeployer, deployer, nonce);
        (, address registryAddress) = predictRegistryProxy(outrunDeployer, deployer, nonce);
        // A codeless Registry has implementation slot zero and fails `_requireRegistryIdentity` as
        // `RegistryImplementationMismatch`; a codeless hook fails closed at the typed `referralRegistry()`
        // getter in `_requireHookReadyToBind`.
        _requireRegistryIdentity(registryAddress, implementation, owner);

        // Everything below is read before anything is sent or reported.
        bool unbound = _requireBindingAllowed(registryAddress, config);

        if (owner == deployer) {
            // After the binding gate and before the owner call this batch sends: `setHook` opens the swap
            // accounting, so the note on the code it is opened against must be out before the call lands.
            // A bound Registry leaves nothing to send here; the check at the end prints the note instead.
            if (unbound) _logImplementationBuild(implementation);
            // The registrars must be in place before `setHook` opens the accounting and before this batch
            // writes thresholds for an already bound Registry; otherwise a threshold call would land
            // before the check that fails the deployment on a missing registrar.
            _requireRegistrarsApplied(registryAddress, config);
            _executeOwnerCalls(_pendingWiringCalls(registryAddress, config));
            _executeOwnerCalls(_pendingThresholdCalls(registryAddress, config));
        }
        // Announces every call the owner still has to make, in executable order; the check below prints
        // them with their calldata.
        _emitPendingOwnerCalls(_pendingRegistrarCalls(registryAddress, config));
        _emitPendingOwnerCalls(_pendingWiringCalls(registryAddress, config));
        _emitPendingOwnerCalls(_pendingThresholdCalls(registryAddress, config));
        checkReferralDeployment(registryAddress, config.hook);
    }

    // -----------------------------------------------------------------
    // Owner calls
    // -----------------------------------------------------------------

    /// @dev Registrar owner calls that are not yet in effect, in configuration order. A registrar already
    ///      whitelisted is not listed, which is what makes a re-run idempotent.
    function _pendingRegistrarCalls(address registry, RegistryConfig memory config)
        internal
        view
        returns (OwnerCall[] memory pending)
    {
        pending = new OwnerCall[](config.registrars.length);
        uint256 count;
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        for (uint256 i = 0; i < config.registrars.length; i++) {
            address registrar = config.registrars[i];
            if (registryContract.isRegistrar(registrar)) continue;
            pending[count++] = _ownerCall(
                registry,
                abi.encodeCall(IMemeverseReferralRegistry.setRegistrar, (registrar, true)),
                string.concat("setRegistrar(", vm.toString(registrar), ", true)")
            );
        }

        return _writtenPrefix(pending, count);
    }

    /// @dev Activity-threshold owner calls that are not yet in effect, in configuration order. They must be
    ///      submitted after the hook binding: the Registry accepts a non-zero threshold only for a currency
    ///      the bound hook supports.
    function _pendingThresholdCalls(address registry, RegistryConfig memory config)
        internal
        view
        returns (OwnerCall[] memory pending)
    {
        pending = new OwnerCall[](config.thresholds.length);
        uint256 count;
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        for (uint256 i = 0; i < config.thresholds.length; i++) {
            CurrencyThreshold memory entry = config.thresholds[i];
            if (entry.currency == address(0)) continue;
            if (registryContract.activityThreshold(entry.currency) == entry.amount) continue;
            pending[count++] = _ownerCall(
                registry,
                abi.encodeCall(IMemeverseReferralRegistry.setActivityThreshold, (entry.currency, entry.amount)),
                string.concat(
                    "setActivityThreshold(", vm.toString(entry.currency), ", ", vm.toString(entry.amount), ")"
                )
            );
        }

        return _writtenPrefix(pending, count);
    }

    /// @dev Owner call of the hook stage that is not yet in effect: the binding. Must be submitted after the
    ///      registrars and before the activity thresholds.
    function _pendingWiringCalls(address registry, RegistryConfig memory config)
        internal
        view
        returns (OwnerCall[] memory pending)
    {
        // Same allocation rule as `_pendingRegistrarCalls`: the binding alone.
        pending = new OwnerCall[](1);
        uint256 count;
        IMemeverseReferralRegistry registryContract = IMemeverseReferralRegistry(registry);

        if (registryContract.hook() == address(0)) {
            pending[count++] = _ownerCall(
                registry,
                abi.encodeCall(IMemeverseReferralRegistry.setHook, (config.hook)),
                _bindingDescription(registry, config.hook)
            );
        }

        return _writtenPrefix(pending, count);
    }

    /// @dev Description of the hook binding: the call, then a fingerprint of what it binds. The binding is
    ///      one-shot and its calldata stays a valid owner call, so the report of a run that read another
    ///      hook could still be submitted later. The fingerprint tells such a report from the one of the
    ///      latest run: it names the Registry, the hook, what the hook runs (the implementation its ERC-1967
    ///      slot points at, and its three facets) and the block this report was made at. These fields name
    ///      what is being bound: a hook at another address, and a hook whose implementation or facets
    ///      changed, as after an upgrade, both give another fingerprint.
    function _bindingDescription(address registry, address hook) internal view returns (string memory description) {
        IMemeverseUniswapHook hookContract = IMemeverseUniswapHook(hook);
        description = string.concat(
            "setHook(",
            vm.toString(hook),
            ") [registry ",
            vm.toString(registry),
            ", hook ",
            vm.toString(hook),
            ", implementation ",
            vm.toString(_hookImplementation(hook)),
            ", swapFacet ",
            vm.toString(hookContract.swapFacet()),
            ", dynamicFeeFacet ",
            vm.toString(hookContract.dynamicFeeFacet()),
            ", settlementFacet ",
            vm.toString(hookContract.settlementFacet()),
            ", block ",
            vm.toString(block.number),
            "]"
        );
    }

    /// @dev The first `count` entries of `calls`: the part an allocated-at-maximum list actually used.
    function _writtenPrefix(OwnerCall[] memory calls, uint256 count) private pure returns (OwnerCall[] memory prefix) {
        prefix = new OwnerCall[](count);
        for (uint256 i = 0; i < count; i++) {
            prefix[i] = calls[i];
        }
    }

    function _ownerCall(address target, bytes memory callData, string memory description)
        internal
        pure
        returns (OwnerCall memory)
    {
        return OwnerCall({target: target, callData: callData, description: description});
    }

    /// @dev Sends the calls in order. The broadcaster must be the Registry owner; a call the Registry
    ///      refuses bubbles up with the error of the Registry.
    function _executeOwnerCalls(OwnerCall[] memory calls) internal {
        for (uint256 i = 0; i < calls.length; i++) {
            Address.functionCall(calls[i].target, calls[i].callData);
            console.log("Owner call sent: %s", calls[i].description);
        }
    }

    /// @dev Prints the calls the Registry owner still has to make, as WARNING lines that carry the exact
    ///      calldata, so each entry can be submitted as it is from the owner, for example as a multisig
    ///      transaction. Read-only: the stand-alone deployment check prints the same lines.
    function _logPendingOwnerCalls(OwnerCall[] memory calls) internal view {
        if (calls.length == 0) return;
        console.log(
            "WARNING: %s owner-only call(s) are pending on the Registry; the owner must submit them:", calls.length
        );
        for (uint256 i = 0; i < calls.length; i++) {
            console.log("WARNING owner call pending: %s", calls[i].description);
            console.log("  target %s", calls[i].target);
            console.log("  calldata %s", vm.toString(calls[i].callData));
        }
    }

    /// @dev Announces, as events, the calls `_logPendingOwnerCalls` prints. A batch emits them for every
    ///      call it leaves to the owner; the stand-alone check is a view, so it only prints them.
    function _emitPendingOwnerCalls(OwnerCall[] memory calls) internal {
        for (uint256 i = 0; i < calls.length; i++) {
            emit OwnerCallPending(calls[i].target, calls[i].callData);
        }
    }

    // -----------------------------------------------------------------
    // CREATE3 deployment
    // -----------------------------------------------------------------

    /// @dev Salt and predicted address of one artifact. OutrunDeployer hashes the salt together with the
    ///      caller, so the prediction must use the account that will call `deploy`.
    function _predict(IOutrunDeployer outrunDeployer, address deployerNamespace, uint256 nonce, bytes memory saltSeed)
        internal
        view
        returns (bytes32 salt, address artifact)
    {
        salt = keccak256(abi.encodePacked(saltSeed, nonce));
        artifact = outrunDeployer.getDeployed(deployerNamespace, salt);
    }

    /// @dev Deploys one artifact at its predicted address, or reuses it when a same-nonce run already put
    ///      it there. The plan has cleared a reused artifact for this batch: the code on chain is the one
    ///      the operator pinned.
    /// @return deployed Artifact address.
    /// @return reused Whether the artifact was already on chain, so this run sent nothing for it.
    function _deployArtifact(IOutrunDeployer outrunDeployer, bytes32 salt, address expected, bytes memory creationCode)
        internal
        returns (address deployed, bool reused)
    {
        reused = expected.code.length != 0;
        if (reused) return (expected, true);
        deployed = outrunDeployer.deploy(salt, creationCode);
        if (deployed != expected) revert RegistryDeploymentMismatch(expected, deployed);
    }

    /// @dev A salt is usable only when neither the artifact address nor its CREATE3 proxy slot is taken.
    function _requireSaltAvailable(
        IOutrunDeployer outrunDeployer,
        bytes memory saltSeed,
        bytes32 salt,
        address expected
    ) internal view {
        if (expected.code.length != 0) return;
        address create3Proxy = Create3AddressLib.create3ProxyAddress(outrunDeployer, deployer, salt);
        if (create3Proxy.code.length != 0) revert RegistrySaltConsumed(saltSeed, salt, create3Proxy);
    }

    // -----------------------------------------------------------------
    // Environment
    // -----------------------------------------------------------------

    /// @dev Reads the OutrunDeployer; a codeless deployer fails closed at the first typed deploy/getDeployed call.
    function _outrunDeployer() internal view returns (IOutrunDeployer outrunDeployer) {
        outrunDeployer = IOutrunDeployer(_requiredEnvAddress("OUTRUN_DEPLOYER"));
    }

    /// @dev Address carried by `envVar`; unset and empty both read as zero.
    function _optionalEnvAddress(string memory envVar) internal view returns (address) {
        string memory rawValue = _env(envVar);
        if (bytes(rawValue).length == 0) return address(0);
        return vm.parseAddress(rawValue);
    }

    /// @dev Address carried by `envVar`, refusing a variable that is unset, empty or zero.
    function _requiredEnvAddress(string memory envVar) internal view returns (address) {
        address value = _optionalEnvAddress(envVar);
        if (value == address(0)) revert MissingEnvVariable(envVar);
        return value;
    }

    /// @dev Unsigned integer carried by `envVar`, refusing a variable that is unset or empty.
    function _requiredEnvUint(string memory envVar) internal view returns (uint256 value) {
        string memory rawValue = _env(envVar);
        if (bytes(rawValue).length == 0) revert MissingEnvVariable(envVar);
        value = vm.parseUint(rawValue);
    }

    /// @dev Reads one environment variable; unset and empty both read as an empty string. Every variable
    ///      this script reads goes through here. The function is virtual so that a test harness can supply
    ///      its own environment: the tests of one contract run in parallel on one shared process
    ///      environment, so values that differ per test must not go through it.
    function _env(string memory envVar) internal view virtual returns (string memory value) {
        value = vm.envOr(envVar, string(""));
    }

    /// @dev Target configuration read from the environment. The hook is supplied by the caller.
    function _loadRegistryConfig() internal view returns (RegistryConfig memory config) {
        config.registrars = _loadRegistrars();
        config.thresholds = _loadThresholds();
    }

    /// @dev Reads the three activity thresholds in the order UUSD, UETH, UBNB. A currency whose variable is
    ///      unset, empty or zero is skipped: the chain does not carry that asset, so its threshold is left
    ///      at whatever it is on chain.
    function _loadThresholds() internal view returns (CurrencyThreshold[] memory thresholds) {
        thresholds = new CurrencyThreshold[](3);
        thresholds[0] = _loadThreshold("UUSD", UUSD_THRESHOLD_SCALED18);
        thresholds[1] = _loadThreshold("UETH", UETH_THRESHOLD_SCALED18);
        thresholds[2] = _loadThreshold("UBNB", UBNB_THRESHOLD_SCALED18);
        // Two variables naming one currency would write two different thresholds to it, last one winning.
        for (uint256 i = 0; i < thresholds.length; i++) {
            for (uint256 j = i + 1; j < thresholds.length; j++) {
                if (thresholds[i].currency != address(0) && thresholds[i].currency == thresholds[j].currency) {
                    revert DuplicateThresholdCurrency(
                        thresholds[j].currency, thresholds[j].envVar, thresholds[i].envVar
                    );
                }
            }
        }
    }

    /// @dev Converts one threshold from the 18-decimals scale to the currency's base units with the decimals
    ///      the token reports: `35e18` becomes `35e6` for a 6-decimals token. The division rounds down and
    ///      is exact with at least two token decimals, the most the three amounts carry. With fewer
    ///      decimals 0.02 and 0.05 would round to a zero threshold, so that is refused.
    function _loadThreshold(string memory envVar, uint256 scaled18)
        internal
        view
        returns (CurrencyThreshold memory entry)
    {
        entry.envVar = envVar;
        entry.currency = _optionalEnvAddress(envVar);
        if (entry.currency == address(0)) {
            console.log("%s threshold skipped: %s is unset or zero", envVar, envVar);
            return entry;
        }
        uint8 decimals = IERC20Metadata(entry.currency).decimals();
        if (decimals > MAX_CURRENCY_DECIMALS) revert CurrencyDecimalsUnsupported(entry.currency, decimals);
        entry.amount = Math.mulDiv(scaled18, uint256(10) ** decimals, 1e18);
        if (entry.amount == 0) revert CurrencyThresholdRoundsToZero(entry.currency, envVar);
    }

    /// @dev Registrar whitelist from `REFERRAL_REGISTRARS`, a comma-separated list of addresses.
    function _loadRegistrars() internal view returns (address[] memory registrars) {
        string[] memory entries = vm.split(_env("REFERRAL_REGISTRARS"), ",");
        if (entries.length == 1 && bytes(entries[0]).length == 0) return new address[](0);
        registrars = new address[](entries.length);
        for (uint256 i = 0; i < entries.length; i++) {
            // An empty or zero entry is a typo such as a trailing comma: refuse it rather than guess.
            if (bytes(entries[i]).length == 0) revert InvalidRegistrarEntry(entries[i]);
            registrars[i] = vm.parseAddress(entries[i]);
            if (registrars[i] == address(0)) revert InvalidRegistrarEntry(entries[i]);
        }
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev The Registry owner must be an account that can send the owner-only calls. No contract of this
    ///      deployment can: the implementation only acts through the proxy, and the proxy and the
    ///      OutrunDeployer answer nothing but their own functions. Owned by any of them the Registry could
    ///      never be configured, bound to a hook or upgraded, so the owner is refused on a fresh deployment
    ///      and on a re-run alike.
    function _requireUsableOwner(RegistryPlan memory plan) internal view {
        if (plan.owner == plan.proxy || plan.owner == plan.implementation || plan.owner == address(plan.outrunDeployer))
        {
            revert RegistryOwnerUnusable(plan.owner);
        }
    }

    /// @dev The pin check: the runtime code on chain at `artifact`, which a same-nonce re-run is about to
    ///      reuse, must be the one the operator pinned in `envVar`. The pin is the operator's anchor: it is
    ///      the runtime codehash a deployment of this script printed for the artifact. By itself it cannot
    ///      tell this build from an earlier one, because an operator may still hold the output of the build
    ///      that was interrupted after the sources changed. For an implementation without its proxy,
    ///      `_requireImplementationOfThisBuild` decides in addition whether the code is this build's. The
    ///      pin stays tied to one address: the runtime code of the implementation embeds the address it was
    ///      deployed at, so the same creation code gives another runtime code at another address.
    function _requireCodehashMatch(address artifact, string memory envVar) internal view {
        string memory rawValue = _env(envVar);
        bytes32 expectedCodehash = bytes(rawValue).length == 0 ? bytes32(0) : vm.parseBytes32(rawValue);
        // No runtime code hashes to zero, so a zero value is no pin.
        if (expectedCodehash == bytes32(0)) revert RegistryExpectedCodehashNotSet(envVar);
        bytes32 actualCodehash = artifact.codehash;
        if (actualCodehash != expectedCodehash) {
            revert RegistryCodehashMismatch(artifact, expectedCodehash, actualCodehash);
        }
    }

    /// @dev The build check, made only while the proxy is missing: this run would then put the proxy on top
    ///      of the implementation on chain, so that code must be the one this build compiles to. The batch
    ///      stops before any write when it is not, or when that code ends in no compiler metadata: whatever
    ///      is deployed there, it is not the implementation of this build. With the proxy on chain the same
    ///      reading only marks the implementation line (see `_implementationBuildOf`).
    function _requireImplementationOfThisBuild(address implementation, ImplementationBuild build) internal view {
        if (build == ImplementationBuild.Same) return;
        bytes memory onChainRuntimeCode = implementation.code;
        (bytes32 actualMetadataHash, uint256 onChainMetadataLength, bool onChainMetadataReadable) =
            _metadataHashOf(onChainRuntimeCode);
        if (!onChainMetadataReadable) {
            revert RegistryImplementationMetadataUnreadable(
                implementation, onChainMetadataLength, onChainRuntimeCode.length
            );
        }
        // A build whose own creation code holds no readable metadata cannot be told from another one: its
        // run reuses nothing, and the expected hash of the error says so by being zero.
        (bytes32 expectedMetadataHash,) = _builtMetadataHash();
        revert RegistryImplementationBuildMismatch(implementation, expectedMetadataHash, actualMetadataHash);
    }

    /// @dev How the implementation on chain relates to this build. A build is recognized by the compiler
    ///      metadata at the end of its runtime code: it covers the sources and the compiler settings and
    ///      never the contract address, so it is the same wherever that build is deployed. The runtime code
    ///      as a whole cannot be compared, because the implementation embeds the address it was deployed
    ///      at.
    function _implementationBuildOf(address implementation) internal view returns (ImplementationBuild) {
        (bytes32 actualMetadataHash,, bool onChainMetadataReadable) = _metadataHashOf(implementation.code);
        if (!onChainMetadataReadable) return ImplementationBuild.NoMetadata;
        (bytes32 expectedMetadataHash, bool builtWithMetadata) = _builtMetadataHash();
        return builtWithMetadata && expectedMetadataHash == actualMetadataHash
            ? ImplementationBuild.Same
            : ImplementationBuild.Other;
    }

    /// @dev Hash of the compiler metadata of this build's implementation. A contract with an immutable has
    ///      no `runtimeCode` expression, so the metadata is read off its creation code, which carries the
    ///      runtime code it deploys inside it, metadata included.
    /// @return metadataHash `keccak256` of the metadata bytes; zero when the creation code holds none.
    /// @return found Whether the metadata was found.
    function _builtMetadataHash() private pure returns (bytes32 metadataHash, bool found) {
        return _metadataHashIn(type(MemeverseReferralRegistryUpgradeable).creationCode);
    }

    /// @dev Locates the compiler metadata in `creationCode` and hashes it. The creation code is its
    ///      deploying code, then the runtime code, which ends with the metadata, then a short tail that
    ///      copies the last instructions of the runtime code. The metadata is a CBOR map followed by its
    ///      length in two bytes, and it ends with its last entry, the compiler version: the five bytes
    ///      `solc`, then a CBOR short byte string whose declared length fills the rest of the block. A
    ///      block is taken as the metadata when its first byte opens a CBOR map, when it is as long as the
    ///      two bytes after it say, and when it ends with that entry. The first two properties alone do
    ///      not do: the tail can hold bytes that state a length reaching back to the first byte of the
    ///      real metadata, which opens a map, and a block so read covers the real `solc` marker. Such a
    ///      block is the first candidate from the end, and it is passed over because it does not end with
    ///      the entry.
    /// @param creationCode Creation code, scanned from its end.
    /// @return metadataHash `keccak256` of the metadata bytes; zero when none is found.
    /// @return found Whether a metadata block was found.
    function _metadataHashIn(bytes memory creationCode) internal pure returns (bytes32 metadataHash, bool found) {
        // `end` is where the two length bytes of a candidate stop. A block is at least the five marker bytes
        // and those two, so nothing shorter is looked at.
        for (uint256 end = creationCode.length; end >= 7; end--) {
            uint256 metadataLength =
                (uint256(uint8(creationCode[end - 2])) << 8) | uint256(uint8(creationCode[end - 1]));
            if (metadataLength < 5 || metadataLength > end - 2) continue;
            uint256 start = end - 2 - metadataLength;
            // The metadata is a CBOR map, whose major type, 101, opens its first byte.
            if (creationCode[start] & bytes1(0xE0) != bytes1(0xA0)) continue;
            if (!_endsWithSolcVersion(creationCode, start, end - 2)) continue;
            return (_hashOfRange(creationCode, start, metadataLength), true);
        }
        return (bytes32(0), false);
    }

    /// @dev Hash of the compiler metadata at the end of `runtimeCode`, and whether the code ends in any.
    ///      A runtime code ends with its metadata, whose length in bytes stands in the last two bytes,
    ///      big-endian. There is none when the code is shorter than those two bytes, when the length is
    ///      zero, or when the length is more than the code can hold. `metadataHash` is zero then.
    /// @param runtimeCode Deployed code of a contract.
    /// @return metadataHash `keccak256` of the metadata bytes.
    /// @return metadataLength Length of the metadata in bytes as the code states it; zero when it cannot
    ///         be read at all.
    /// @return readable Whether the code ends in metadata.
    function _metadataHashOf(bytes memory runtimeCode)
        private
        pure
        returns (bytes32 metadataHash, uint256 metadataLength, bool readable)
    {
        uint256 codeLength = runtimeCode.length;
        if (codeLength < 2) return (bytes32(0), 0, false);
        metadataLength =
            (uint256(uint8(runtimeCode[codeLength - 2])) << 8) | uint256(uint8(runtimeCode[codeLength - 1]));
        if (metadataLength == 0 || metadataLength > codeLength - 2) {
            return (bytes32(0), metadataLength, false);
        }
        return (_hashOfRange(runtimeCode, codeLength - 2 - metadataLength, metadataLength), metadataLength, true);
    }

    /// @dev `keccak256` of the `length` bytes of `code` that start at `start`.
    function _hashOfRange(bytes memory code, uint256 start, uint256 length) private pure returns (bytes32) {
        // Only part of the code is hashed, so that part is copied out on its own.
        bytes memory range = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            range[i] = code[start + i];
        }
        return keccak256(range);
    }

    /// @dev Whether the metadata block `code[start..stop)` ends with its last entry, the compiler version:
    ///      the five bytes `solc`, then a CBOR short byte string. The header byte of such a string is
    ///      `0x40 | len`, and its `len` bytes are the last bytes of the block, so the entry fills the block
    ///      to its end.
    function _endsWithSolcVersion(bytes memory code, uint256 start, uint256 stop) private pure returns (bool) {
        // The entry is the five key bytes, the header and the value: `len + 6` bytes.
        for (uint256 len = 0; len < 32 && len + 6 <= stop - start; len++) {
            uint256 header = stop - 1 - len;
            if (uint8(code[header]) != (0x40 | len)) continue;
            if (_holdsSolcKey(code, header - 5)) return true;
        }
        return false;
    }

    /// @dev Whether the five bytes of `code` that start at `at` are the compiler version marker `solc`.
    function _holdsSolcKey(bytes memory code, uint256 at) private pure returns (bool) {
        return code[at] == hex"64" && code[at + 1] == hex"73" && code[at + 2] == hex"6f" && code[at + 3] == hex"6c"
            && code[at + 4] == hex"63";
    }

    /// @dev Prints a machine-readable line of the `referral` batch, which a re-run is driven by. The function
    ///      is virtual so that a test harness can keep the lines: the console takes them and gives nothing
    ///      back to a test. It is not a view because the harness keeps the lines in its storage, so a
    ///      deployment check, which is a view, prints through `_logCheckLine`.
    function _logLine(string memory line) internal virtual {
        console.log(line);
    }

    /// @dev Prints a line of a deployment check. A check is a view, so this is a view too, and `_logLine`
    ///      cannot serve: it is not one, because a harness keeps the lines of the batches in its storage.
    ///      The function is virtual so that a harness can still make the line of a check observable.
    function _logCheckLine(string memory line) internal view virtual {
        console.log(line);
    }

    /// @dev One machine-readable line for an artifact: `<name> <deployed|reused> on <address> codehash <hash>`,
    ///      with ` (note)` in front of `codehash` when `note` is not empty. The codehash is that of the
    ///      runtime code on chain, so it is the value a re-run must pin, and it stays the last word.
    function _artifactLine(string memory name, address artifact, bool reused, string memory note)
        internal
        view
        returns (string memory line)
    {
        line = string.concat(
            name,
            " ",
            reused ? "reused" : "deployed",
            " on ",
            vm.toString(artifact),
            bytes(note).length == 0 ? "" : string.concat(" (", note, ")"),
            " codehash ",
            vm.toString(artifact.codehash)
        );
    }

    /// @dev The note that goes on the implementation line for a build; empty when there is nothing to say.
    function _buildNote(ImplementationBuild build) internal pure returns (string memory note) {
        if (build == ImplementationBuild.Other) {
            note = BUILT_FROM_ANOTHER_SOURCE_NOTE;
        } else if (build == ImplementationBuild.NoMetadata) {
            note = NO_METADATA_NOTE;
        }
    }

    /// @dev Reports an implementation on chain that is no build of this run with the line the `referral`
    ///      batch prints when it reuses it, note included: a deployment check prints nothing else about the
    ///      implementation, so one line says the same of a Registry wherever it is read. Nothing is printed
    ///      for an implementation that is this build's or that is not on chain.
    function _logImplementationBuild(address implementation) internal view {
        if (implementation.code.length == 0) return;
        string memory note = _buildNote(_implementationBuildOf(implementation));
        if (bytes(note).length == 0) return;
        _logCheckLine(_artifactLine("MemeverseReferralRegistryImplementation", implementation, true, note));
    }

    /// @dev The implementation an ERC-1967 proxy points at. The binding report reads the hook proxy here.
    function _hookImplementation(address hook) internal view returns (address) {
        return address(uint160(uint256(vm.load(hook, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /// @dev The Registry at `registry` must be the one this script deploys at the current nonce: its ERC-1967
    ///      implementation slot points at the predicted implementation and its owner is the configured owner.
    ///      Nothing is configured or bound on anything else. A codeless Registry has implementation slot zero
    ///      and fails the slot identity check. The owner is read through the Registry's own `owner()`: the base
    ///      keeps it in its own storage namespace, not in the OpenZeppelin ownership slot.
    function _requireRegistryIdentity(address registry, address implementation, address owner) internal view {
        address actualImplementation = address(uint160(uint256(vm.load(registry, ERC1967Utils.IMPLEMENTATION_SLOT))));
        if (actualImplementation != implementation) {
            revert RegistryImplementationMismatch(registry, implementation, actualImplementation);
        }
        address actualOwner = IMemeverseReferralRegistry(registry).owner();
        if (actualOwner != owner) revert RegistryOwnerMismatch(registry, owner, actualOwner);
    }
}
