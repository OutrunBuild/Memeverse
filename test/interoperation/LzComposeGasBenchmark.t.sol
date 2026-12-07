// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {OFTComposeMsgCodec} from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import {VmSafe} from "forge-std/Vm.sol";

import {OmnichainMemecoinStakerUpgradeable} from "../../src/interoperation/OmnichainMemecoinStakerUpgradeable.sol";
import {IOmnichainMemecoinStaker} from "../../src/interoperation/interfaces/IOmnichainMemecoinStaker.sol";
import {IComposeState} from "../../src/common/types/IComposeState.sol";
import {IMemeverseOFTEnum} from "../../src/common/types/IMemeverseOFTEnum.sol";
import {Memecoin} from "../../src/token/Memecoin.sol";
import {MemecoinYieldVault} from "../../src/yield/MemecoinYieldVault.sol";
import {YieldDispatcherUpgradeable} from "../../src/verse/YieldDispatcherUpgradeable.sol";
import {IYieldDispatcher} from "../../src/verse/interfaces/IYieldDispatcher.sol";

import {MockMessagingComposerEndpoint} from "../mocks/infrastructure/MockMessagingComposerEndpoint.sol";
import {ComposerEndpointFixture} from "../mocks/infrastructure/ComposerEndpointFixture.sol";

/// @notice Mirror vault used by the dispatcher gas benchmark. The dispatcher's MEMECOIN branch binds the delivered
///         token to `receiver.asset()` before pulling, so this mock reports `asset()` = the delivered token and pulls
///         the approved amount via `transferFrom` — the minimal happy-path stand-in for the real
///         `MemecoinYieldVault.accumulateYields` pull.
contract GasVault {
    address public immutable asset;
    uint256 public lastAccumulated;

    constructor(address asset_) {
        asset = asset_;
    }

    function accumulateYields(uint256 amount) external {
        MockERC20(asset).transferFrom(msg.sender, address(this), amount);
        lastAccumulated = amount;
    }
}

/// @notice Mirror governor used by the dispatcher gas benchmark. The UASSET branch has no binding; the mock pulls
///         the approved amount via `transferFrom`, mirroring the real governor's `receiveTreasuryIncome` pull.
contract GasGovernor {
    address public lastToken;
    uint256 public lastAmount;

    function receiveTreasuryIncome(address token_, uint256 amount) external {
        MockERC20(token_).transferFrom(msg.sender, address(this), amount);
        lastToken = token_;
        lastAmount = amount;
    }
}

/// @notice Plain ERC20 custody token for the dispatcher gas benchmarks (bridged-fee stand-in).
contract GasToken is MockERC20 {
    constructor(string memory name_, string memory symbol_) MockERC20(name_, symbol_, 18) {}
}

/// @title LzComposeGasBenchmark
/// @notice Gas baseline for the two composers' `lzCompose` happy paths, closing the verification gap flagged by
///         the executor's compose gas budget (`omnichainStakingGasLimit` / `yieldDispatcherGasLimit`) must
///         comfortably bound the post-rewrite `lzCompose` footprint (asset() binding, abi.decode, _safeApprove,
///         _parseCompose dual slices, mutex SLOAD+SSTORE). Each test reports the measured gas and asserts a ceiling
///         shaped by two constraints: a regression margin over the measured warm footprint (~40% for most branches),
///         and a fixed safety gap between the ceiling and the optioned compose budget when a branch's measured
///         footprint sits close to it (the staker deposit ceiling is tightened by that gap). The deployment budgets
///         these are checked
///         against are `omnichainStakingGasLimit` = 1250000 (staking compose, `MemeverseOmnichainInteroperation`
///         constructor arg 6) and `yieldDispatcherGasLimit` = 500000 (yield compose, `MemeverseLauncherUpgradeable.initialize`
///         arg 11); the staking arg 5 `oftReceiveGasLimit` = 450000 is the OFT *receive* gas, NOT the compose budget.
///
/// @dev === WHAT THE NUMBER COVERS ===
///      `gasleft()` brackets the `lzCompose` body only: endpoint hash-check + RECEIVED-sentinel write happen in the
///      mock's `lzCompose` wrapper BEFORE the gas window opens, so they are NOT counted. The measurement starts at
///      the composer's entry guard and ends after the success event.
///
///      === WARM-STATE MODEL (critical for fidelity) ===
///      Production `lzCompose` lands on a vault/governor that has been live for many blocks — every shared storage
///      slot (`totalAssets`, checkpoints, share balances, allowances, the dispatcher/staker compose-state mapping)
///      is WARM (EIP-2929). A naive forge test starts from a freshly-deployed clone and over-counts by the full
///      cold-access surcharge (~2,600 per cold slot): a cold probe measured the staker deposit branch at ~268k,
///      while the warm-state value (after one pre-deposit warms the vault slots) is ~86k post-UUPS-conversion
///      (~79k pre-conversion; the delta is the ERC1967Proxy delegatecall hop plus the ERC-7201 namespaced
///      storage reads on the lzCompose path) — a ~3.1x distortion. To
///      reflect production, each test runs a WARM-UP that seeds the vault/governor with one prior settle BEFORE the
///      gas window opens (mirroring the swap benchmark's documented warm-up model, `MemeverseSwapGasBenchmark`).
///      The compose-state slot for the *measured* guid is always fresh (each guid resolves once in production too),
///      so that SSTORE is correctly counted at its real cold-creation cost.
///
///      === WHAT THE NUMBER DOES NOT COVER (and why the ceiling carries margin) ===
///      1. The self-harm forged-vault `asset()` path: a sender forging its own message may name a contract whose
///         `asset()` burns gas under EIP-150 (up to 63/64 of the forwarded budget) — this branch is only reachable
///         via a permissionless self-forged OFT send (the protocol send path always encodes the real
///         `verse.yieldVault`), so it is self-harm-only and documented as such. No static
///         snapshot can bound it; the ceiling margin is the documented accommodation, not a hard upper bound.
///      2. EVM 21k intrinsic + tx calldata — a real standalone delivery pays these on top; forge tests are calls,
///         not txs. The warm-up removes the cold-access distortion so the number reflects steady-state production.
///      3. Endpoint wrapper overhead (hash-check + RECEIVED-sentinel write) — a small fixed constant the executor
///         also pays; not bracketed here.
contract LzComposeGasBenchmark is ComposerEndpointFixture {
    using OFTComposeMsgCodec for bytes;

    // --- Staker fixtures (real Memecoin + real MemecoinYieldVault, minimal-proxy clones like production) ---
    OmnichainMemecoinStakerUpgradeable internal staker;
    Memecoin internal memecoin;
    MemecoinYieldVault internal vault;

    // --- Dispatcher fixtures (real dispatcher + mirror vault/governor/custody token) ---
    YieldDispatcherUpgradeable internal dispatcher;
    GasToken internal gasToken;
    GasVault internal dispatchVault;
    GasGovernor internal governor;

    address internal constant RECEIVER = address(0xBEEF);
    address internal constant LAUNCHER = address(0x2222);
    // An undeployed address used to exercise the staker's vault-absent fallback branch (no code -> _transferOut).
    address internal constant UNDEPLOYED_VAULT = address(0xDEAD);

    /// @dev Fixed nonce source keeps guids unique across tests so each writes its own fresh compose slot.
    bytes32 private _guidNonce = bytes32(uint256(1));

    function setUp() external {
        // Skipped under coverage: --ir-minimum instrumentation inflates the measured gas so the ceilings are only
        // meaningful in normal runs (same coverage skip pattern as the swap-router gas-ceiling tests).
        if (vm.isContext(VmSafe.ForgeContext.Coverage)) {
            vm.skip(true);
            return;
        }

        // ---- Staker ----
        _etchComposer();
        // Deployed through the shared fixture helper (production UUPS shape); owner is this benchmark contract.
        staker = _deployStaker(address(this), LOCAL_ENDPOINT);

        Memecoin memecoinImpl = new Memecoin(LOCAL_ENDPOINT);
        memecoin = Memecoin(Clones.clone(address(memecoinImpl)));
        memecoin.initialize("Memecoin", "MEME", address(this), address(this));

        MemecoinYieldVault vaultImpl = new MemecoinYieldVault();
        vault = MemecoinYieldVault(Clones.clone(address(vaultImpl)));
        // V = 1e18 virtual buffer (V > 0 required); shares mint 1:1 at the genesis rate.
        vault.initialize("Verse 1 Vault", "vMEME", address(memecoin), 1e18);

        // ---- Dispatcher ----
        // Re-etch the shared endpoint for the dispatcher's localEndpoint storage slot; the staker's slot state is
        // keyed by (from=memecoin OFT, to=staker) and the dispatcher's by (from=token, to=dispatcher), so they never
        // collide even on the shared etched mock. The dispatcher is measured through its proxy (impl+proxy+initialize).
        _etchComposer();
        YieldDispatcherUpgradeable dispatcherImpl = new YieldDispatcherUpgradeable();
        dispatcher = YieldDispatcherUpgradeable(
            address(
                new ERC1967Proxy(
                    address(dispatcherImpl),
                    abi.encodeCall(
                        YieldDispatcherUpgradeable.initialize, (address(this), LOCAL_ENDPOINT, LAUNCHER, address(this))
                    )
                )
            )
        );
        gasToken = new GasToken("Custody Token", "CST");
        dispatchVault = new GasVault(address(gasToken));
        governor = new GasGovernor();
    }

    function _nextGuid() internal returns (bytes32 guid) {
        guid = keccak256(abi.encodePacked(_guidNonce, "lzcompose-gas"));
        _guidNonce = bytes32(uint256(_guidNonce) + 1);
    }

    /// @dev Warm the staker vault's storage to the production steady state: one prior deposit + a yield checkpoint
    ///      write makes `totalAssets`, the receiver's share balance, the allowance slot, and the checkpoint slot
    ///      WARM. The measured compose then sees these slots at warm price, matching a vault that has been live for
    ///      many blocks. The measured guid's compose-state slot is still fresh (correct — each guid resolves once).
    function _warmStakerVault() internal {
        uint256 seed = 1 ether;
        memecoin.mint(address(this), seed);
        memecoin.approve(address(vault), seed);
        vault.deposit(seed, RECEIVER);
        assertGt(vault.totalAssets(), 0, "staker vault warmed: totalAssets set");
    }

    /// @dev Warm the dispatcher-side settle slots (mirror vault/governor pull accounting) to the production steady
    ///      state. One prior pull warms the pull-side storage so the measured settle sees warm slots.
    function _warmDispatcherSettle() internal {
        uint256 seed = 1 ether;
        gasToken.mint(address(dispatcher), seed * 2);
        // Warm the MEMECOIN-vault pull path.
        bytes memory msgV = OFTComposeMsgCodec.encode(
            1,
            101,
            seed,
            abi.encodePacked(
                bytes32(uint256(uint160(RECEIVER))),
                abi.encode(address(dispatchVault), IMemeverseOFTEnum.TokenType.MEMECOIN)
            )
        );
        bytes32 guidV = _nextGuid();
        vm.prank(address(gasToken));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(dispatcher), guidV, 0, msgV);
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(gasToken), address(dispatcher), guidV, 0, msgV, "");
        // Warm the UASSET-governor pull path.
        bytes memory msgG = OFTComposeMsgCodec.encode(
            1,
            101,
            seed,
            abi.encodePacked(
                bytes32(uint256(uint160(RECEIVER))), abi.encode(address(governor), IMemeverseOFTEnum.TokenType.UASSET)
            )
        );
        bytes32 guidG = _nextGuid();
        vm.prank(address(gasToken));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(dispatcher), guidG, 0, msgG);
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(gasToken), address(dispatcher), guidG, 0, msgG, "");
    }

    // -----------------------------------------------------------------------------------------------
    // OmnichainMemecoinStakerUpgradeable.lzCompose
    // -----------------------------------------------------------------------------------------------

    /// @notice Staker deposit branch: real vault pulls the bridged memecoin and mints shares to the receiver.
    ///         The heaviest staker path — `asset()` STATICCALL + `_safeApprove` (amount) + `deposit` +
    ///         `_safeApprove` (zero). Executor budget: `omnichainStakingGasLimit` = 1250000 (compose arg, not the
    ///         separate 450000 `oftReceiveGasLimit`).
    /// @dev The vault is warmed by a prior deposit (`_warmStakerVault`) to reflect a live production vault; without
    ///      it, a fresh-clone vault over-counts by the full EIP-2929 cold-slot surcharge (cold ~268k vs warm ~86k).
    function test_Gas_StakerDepositBranch() public {
        _warmStakerVault();
        uint256 amount = 100 ether;
        memecoin.mint(address(staker), amount);

        bytes memory composeMsg =
            abi.encodePacked(OFTComposeMsgCodec.addressToBytes32(RECEIVER), abi.encode(RECEIVER, address(vault)));
        bytes memory message = OFTComposeMsgCodec.encode(1, 40106, amount, composeMsg);
        bytes32 guid = _nextGuid();

        vm.prank(address(memecoin));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(staker), guid, 0, message);

        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(memecoin), address(staker), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(uint256(staker.composeStates(address(memecoin), guid)), uint256(IComposeState.ComposeState.Settled));
        emit log_named_uint("GAS staker lzCompose deposit branch (endpoint.lzCompose body)", gasUsed);
        // Post-UUPS-conversion re-measure (2026-08): 86_082 warm, up from the pre-conversion ~79k — the delta is
        // the ERC1967Proxy delegatecall hop plus the ERC-7201 namespaced storage reads on the lzCompose path. The
        // 100_000 ceiling = that footprint + ~14k regression tolerance, and it also pins a ~35k fixed gap below the
        // optioned compose budget `omnichainStakingGasLimit` = 1250000 (symmetric with the fallback branch's
        // 99k-vs-135k gap): a CI-green body drift that eats the gap OOGs the live delivery once the executor compose
        // prologue (~1.5k) and the EIP-150 63/64 forwarding loss are subtracted, stranding the guid in compose
        // revert-retry. If the assertion fails, the path regressed; re-measure, then raise
        // `omnichainStakingGasLimit` in the deploy script/config via `setGasLimits` — do not raise this ceiling
        // without re-measuring. The 450000 `oftReceiveGasLimit` is the separate OFT *receive* budget (see header):
        // a different, unmeasured surface with no settle fallback — not a comparison budget for this branch.
        assertLt(gasUsed, 100_000, "staker deposit lzCompose gas ceiling exceeded");
    }

    /// @notice Staker fallback branch: the predicted vault is not deployed on the destination chain, so the bridged
    ///         memecoin is released directly to the receiver via `_transferOut` (no `asset()` / `deposit`). This is
    ///         the lighter staker path.
    function test_Gas_StakerFallbackBranch() public {
        uint256 amount = 100 ether;
        memecoin.mint(address(staker), amount);

        // Vault word names an undeployed address -> `yieldVault.code.length == 0` -> fallback `_transferOut`.
        bytes memory composeMsg =
            abi.encodePacked(OFTComposeMsgCodec.addressToBytes32(RECEIVER), abi.encode(RECEIVER, UNDEPLOYED_VAULT));
        bytes memory message = OFTComposeMsgCodec.encode(1, 40106, amount, composeMsg);
        bytes32 guid = _nextGuid();

        vm.prank(address(memecoin));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(staker), guid, 0, message);

        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(memecoin), address(staker), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(memecoin.balanceOf(RECEIVER), amount, "fallback released the bridged memecoin to the receiver");
        emit log_named_uint("GAS staker lzCompose fallback branch (endpoint.lzCompose body)", gasUsed);
        // Post-UUPS-conversion re-measure (2026-08): 70_594 warm, up from ~64k pre-conversion — same ERC1967Proxy
        // delegatecall + ERC-7201 namespaced-storage attribution as the deposit branch above. 99_000 = that footprint
        // + ~40% regression margin; it also holds a fixed safety gap below the 1250000 compose budget, mirroring the fixed-gap
        // constraint the deposit ceiling pins.
        assertLt(gasUsed, 99_000, "staker fallback lzCompose gas ceiling exceeded");
    }

    // --- Delegation-branch helpers (real MemecoinYieldVault EIP-712 domain + Delegation struct) ---

    uint256 internal constant BENCH_DELEGATION_PK = uint256(keccak256("bench-delegation-signer-key"));
    // Warm branch delegatee: given an existing checkpoint during warm-up so the measured delegation only pays the
    // receiver-side vote move against warm slots. Cold branch uses a never-touched delegatee.
    address internal constant DELEGATEE_WARM = address(0x3E1E);
    address internal constant DELEGATEE_COLD = address(0x4E1E);

    /// @dev The delegation vault's EIP-712 domain separator, rebuilt from the ERC-5267 metadata (the documented
    ///      frontend construction path) — same digest the staker's self-verification recovers against.
    function _benchDelegationDigest(address vaultAddr, address delegatee, uint256 nonce, uint256 expiry)
        internal
        view
        returns (bytes32)
    {
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            MemecoinYieldVault(vaultAddr).eip712Domain();
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)"), delegatee, nonce, expiry
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    /// @dev A full 256-byte delegation compose message naming `vaultAddr`, signed by `signerPk`.
    function _benchDelegationMessage(
        uint256 amount,
        address vaultAddr,
        address delegatee,
        uint256 nonce,
        uint256 expiry,
        uint256 signerPk
    ) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, _benchDelegationDigest(vaultAddr, delegatee, nonce, expiry));
        // The frame receiver must be the signer itself: the staker only submits a delegation whose recovered signer
        // equals the frame's receiver, so a mismatched receiver would silently measure the failed branch.
        address receiver = vm.addr(signerPk);
        bytes memory frame = abi.encode(receiver, vaultAddr, delegatee, nonce, expiry, v, r, s);
        return OFTComposeMsgCodec.encode(
            1, 40106, amount, abi.encodePacked(OFTComposeMsgCodec.addressToBytes32(receiver), frame)
        );
    }

    /// @notice Staker delegation branch (256-byte frame): deposit branch (real vault pull + share mint) plus the
    ///         fail-soft delegation segment (domain read + EIP-712 digest + non-reverting recovery + bounded
    ///         `delegateBySig`). The heaviest staker path. Executor budget:
    ///         `STAKING_DELEGATION_COMPOSE_GAS_LIMIT` = 1500000 (deploy script constant; shares the
    ///         legacy route's 450000 `oftReceiveGasLimit` receive side).
    /// @dev Vault warmed by a prior deposit (`_warmStakerVault`) plus a second holder delegated to the measured
    ///      delegatee so its vote checkpoint exists (warm), matching a live production vault.
    function test_Gas_StakerDelegationBranch() public {
        _warmStakerVault();
        // Second holder delegated to the measured delegatee: the delegatee's vote checkpoint is warm, so the
        // measured delegation pays only the receiver-side move at warm prices.
        memecoin.mint(address(this), 1 ether);
        memecoin.approve(address(vault), 1 ether);
        vault.deposit(1 ether, address(0x9999));
        vm.prank(address(0x9999));
        vault.delegate(DELEGATEE_WARM);

        uint256 amount = 100 ether;
        memecoin.mint(address(staker), amount);
        bytes memory message = _benchDelegationMessage(
            amount, address(vault), DELEGATEE_WARM, 0, block.timestamp + 1 hours, BENCH_DELEGATION_PK
        );
        bytes32 guid = _nextGuid();

        vm.prank(address(memecoin));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(staker), guid, 0, message);

        vm.expectEmit(true, true, true, true);
        emit IOmnichainMemecoinStaker.OmnichainMemecoinDelegated(
            guid, address(memecoin), address(vault), vm.addr(BENCH_DELEGATION_PK), DELEGATEE_WARM
        );
        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(memecoin), address(staker), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(uint256(staker.composeStates(address(memecoin), guid)), uint256(IComposeState.ComposeState.Settled));
        assertEq(vault.delegates(vm.addr(BENCH_DELEGATION_PK)), DELEGATEE_WARM, "warm delegation executed");
        emit log_named_uint("GAS staker lzCompose delegation branch (endpoint.lzCompose body)", gasUsed);
        assertLt(gasUsed, 300_000, "staker delegation lzCompose gas ceiling exceeded");
    }

    /// @notice Cold-state measurement only (no ceiling assertion): a brand-new vault clone, first deposit, a
    ///         never-touched delegatee, and the signer's first nonce write — the worst-case first-touch delegation
    ///         delivery that the deploy-script budget must absorb. Reports the whole `lzCompose` body gas and, on a
    ///         second fresh clone (deposit first so the vote checkpoint writes are real), the isolated cold
    ///         `delegateBySig` external-call gas that the staker's `DELEGATION_GAS_CAP` must bound.
    /// @dev Same measurement window as the warm branches (endpoint hash-check + sentinel write excluded). The
    ///      isolated `delegateBySig` bracket runs from the test frame, so it lacks the staker's forward hop — the
    ///      number is a lower-bound component for the cap decision, the composed `lzCompose` figure is the budget input.
    function test_Gas_StakerDelegationBranchCold() public {
        // Whole-body cold measurement: fresh vault clone, first deposit, fresh delegatee, first nonce write.
        MemecoinYieldVault coldVaultImpl = new MemecoinYieldVault();
        MemecoinYieldVault coldVault = MemecoinYieldVault(Clones.clone(address(coldVaultImpl)));
        coldVault.initialize("Cold Vault", "cMEME", address(memecoin), 1e18);

        uint256 amount = 100 ether;
        memecoin.mint(address(staker), amount);
        bytes memory message = _benchDelegationMessage(
            amount, address(coldVault), DELEGATEE_COLD, 0, block.timestamp + 1 hours, BENCH_DELEGATION_PK
        );
        bytes32 guid = _nextGuid();

        vm.prank(address(memecoin));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(staker), guid, 0, message);

        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(memecoin), address(staker), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(uint256(staker.composeStates(address(memecoin), guid)), uint256(IComposeState.ComposeState.Settled));
        assertEq(coldVault.delegates(vm.addr(BENCH_DELEGATION_PK)), DELEGATEE_COLD, "cold delegation executed");
        emit log_named_uint("GAS staker cold delegation lzCompose (fresh vault, first deposit, first nonce)", gasUsed);

        // Isolated cold `delegateBySig`: fresh clone, one seed deposit (so the checkpoint writes carry real votes),
        // then the direct call bracketed by gasleft().
        MemecoinYieldVault sigVault = MemecoinYieldVault(Clones.clone(address(coldVaultImpl)));
        sigVault.initialize("Cold Sig Vault", "cSIG", address(memecoin), 1e18);
        memecoin.mint(address(this), 1 wei);
        memecoin.approve(address(sigVault), 1 wei);
        sigVault.deposit(1 wei, address(this));
        bytes32 digest = _benchDelegationDigest(address(sigVault), DELEGATEE_COLD, 0, block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BENCH_DELEGATION_PK, digest);
        uint256 sigGasBefore = gasleft();
        sigVault.delegateBySig(DELEGATEE_COLD, 0, block.timestamp + 1 hours, v, r, s);
        uint256 sigGas = sigGasBefore - gasleft();
        assertEq(sigVault.delegates(vm.addr(BENCH_DELEGATION_PK)), DELEGATEE_COLD, "cold delegateBySig executed");
        emit log_named_uint("GAS cold delegateBySig external call (direct, with seed deposit)", sigGas);
    }

    /// @notice Worst-case `delegateBySig` measurement: the single storage-heaviest branch of the vault's
    ///         `_delegate` path, run in isolation on a fresh vault clone so every write is first-touch.
    /// @dev This is the cap-setting measurement, not a throughput number. The write set of
    ///      `OutrunVotesInit.delegateBySig` is fixed, so the worst case is enumerable: first `_useCheckedNonce`
    ///      write, first `_delegatee[account]` write, and BOTH checkpoint traces pushing a new entry in the same
    ///      call — the old delegate is `address(0)` (genesis, so `_push` on the mint trace) and the new delegatee
    ///      has never been seen (so `_push` on its trace). The isolated bracket lacks the staker's forward hop and
    ///      is therefore a lower bound on the in-compose cost; the recorded figure is used as the cap basis, with
    ///      the margin covering the forward hop and EIP-150 reservation.
    function test_Gas_DelegateBySigWorstCase() public {
        MemecoinYieldVault impl = new MemecoinYieldVault();
        MemecoinYieldVault benchVault = MemecoinYieldVault(Clones.clone(address(impl)));
        benchVault.initialize("Worst Case Vault", "wCASE", address(memecoin), 1e18);

        // Real voting units so both traces carry a non-zero move; the signer is freshly derived so its nonce,
        // delegatee slot and both checkpoint traces are all first-touch.
        uint256 signerPk = uint256(keccak256("bench-worst-case-signer"));
        address signer = vm.addr(signerPk);
        uint256 amount = 100 ether;
        memecoin.mint(signer, amount);
        vm.prank(signer);
        memecoin.approve(address(benchVault), amount);
        vm.prank(signer);
        benchVault.deposit(amount, signer);

        // A delegatee that has never participated: `_delegateCheckpoints[delegatee]` is empty, so `_moveDelegateVotes`
        // appends a new entry instead of overwriting an existing one.
        address freshDelegatee = address(0xDEC0DE);
        assertEq(benchVault.delegates(signer), address(0), "fixture: undelegated");
        bytes32 digest = _benchDelegationDigest(address(benchVault), freshDelegatee, 0, block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);

        uint256 gasBefore = gasleft();
        benchVault.delegateBySig(freshDelegatee, 0, block.timestamp + 1 hours, v, r, s);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(benchVault.delegates(signer), freshDelegatee, "worst-case delegation executed");
        assertEq(benchVault.nonces(signer), 1, "nonce consumed once");
        emit log_named_uint(
            "GAS delegateBySig WORST CASE (first nonce + first delegatee slot + both traces pushed)", gasUsed
        );
    }

    /// @notice Second delegation branch: the account is ALREADY delegated to one address and moves to another one
    ///         whose checkpoint trace already exists. This is the other heavy shape — both traces are updated rather
    ///         than appended, so it must not exceed the worst-case cap basis recorded above.
    function test_Gas_DelegateBySigRedelegation() public {
        MemecoinYieldVault impl = new MemecoinYieldVault();
        MemecoinYieldVault benchVault = MemecoinYieldVault(Clones.clone(address(impl)));
        benchVault.initialize("Redelegate Vault", "rDELEG", address(memecoin), 1e18);

        uint256 signerPk = uint256(keccak256("bench-redelegation-signer"));
        address signer = vm.addr(signerPk);
        uint256 amount = 100 ether;
        memecoin.mint(signer, amount);
        vm.prank(signer);
        memecoin.approve(address(benchVault), amount);
        vm.prank(signer);
        benchVault.deposit(amount, signer);

        // Each step lands in its own second: OZ Checkpoints overwrite in place when the clock is unchanged, so
        // same-second steps would measure a cheap overwrite instead of the append the worst-case basis describes.
        address firstDelegatee = address(0xA11CE);
        address secondDelegatee = address(0xB0B);
        bytes32 firstDigest = _benchDelegationDigest(address(benchVault), firstDelegatee, 0, block.timestamp + 1 hours);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(signerPk, firstDigest);
        benchVault.delegateBySig(firstDelegatee, 0, block.timestamp + 1 hours, v1, r1, s1);

        vm.warp(block.timestamp + 1);
        uint256 otherPk = uint256(keccak256("bench-redelegation-other"));
        address other = vm.addr(otherPk);
        memecoin.mint(other, 1 ether);
        vm.prank(other);
        memecoin.approve(address(benchVault), 1 ether);
        vm.prank(other);
        benchVault.deposit(1 ether, other);
        bytes32 otherDigest = _benchDelegationDigest(address(benchVault), secondDelegatee, 0, block.timestamp + 1 hours);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(otherPk, otherDigest);
        vm.prank(other);
        benchVault.delegateBySig(secondDelegatee, 0, block.timestamp + 1 hours, v2, r2, s2);

        vm.warp(block.timestamp + 1);
        bytes32 digest = _benchDelegationDigest(address(benchVault), secondDelegatee, 1, block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);
        uint256 gasBefore = gasleft();
        benchVault.delegateBySig(secondDelegatee, 1, block.timestamp + 1 hours, v, r, s);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(benchVault.delegates(signer), secondDelegatee, "redelegation executed");
        emit log_named_uint("GAS delegateBySig REDELEGATION (A -> B, both traces updated)", gasUsed);
        // Redellegation updates existing entries, so it must stay below the append basis recorded by
        // `test_Gas_DelegateBySigWorstCase` (98,531): the cap is sized on the more expensive append branch.
        assertLt(gasUsed, 98_531, "redelegation must stay below the worst-case append basis");
    }

    // -----------------------------------------------------------------------------------------------
    // YieldDispatcherUpgradeable.lzCompose
    // -----------------------------------------------------------------------------------------------

    /// @notice Dispatcher MEMECOIN branch: binds delivered token to `receiver.asset()`, then pulls via
    ///         `accumulateYields`. Executor budget: `yieldDispatcherGasLimit` (script default 500000).
    /// @dev `_warmDispatcherSettle` runs one prior MEMECOIN + UASSET settle so the pull-side slots are warm.
    function test_Gas_DispatcherMemecoinBranch() public {
        _warmDispatcherSettle();
        uint256 amount = 50 ether;
        gasToken.mint(address(dispatcher), amount);

        // Layout: [composeFrom(32)][receiver(32)][tokenType(32)] — tokenType = MEMECOIN (1).
        bytes memory composeMsg = abi.encodePacked(
            bytes32(uint256(uint160(RECEIVER))),
            abi.encode(address(dispatchVault), IMemeverseOFTEnum.TokenType.MEMECOIN)
        );
        bytes memory message = OFTComposeMsgCodec.encode(1, 101, amount, composeMsg);
        bytes32 guid = _nextGuid();

        vm.prank(address(gasToken));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(dispatcher), guid, 0, message);

        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(gasToken), address(dispatcher), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(
            uint256(dispatcher.composeStates(address(gasToken), guid)), uint256(IComposeState.ComposeState.Settled)
        );
        assertEq(dispatchVault.lastAccumulated(), amount, "vault pulled the delivered token");
        emit log_named_uint("GAS dispatcher lzCompose MEMECOIN branch (endpoint.lzCompose body)", gasUsed);
        assertLt(gasUsed, 90_000, "dispatcher MEMECOIN lzCompose gas ceiling exceeded");
    }

    /// @notice Dispatcher UASSET branch: no binding; pulls via `receiveTreasuryIncome`.
    /// @dev `_warmDispatcherSettle` runs one prior MEMECOIN + UASSET settle so the pull-side slots are warm.
    function test_Gas_DispatcherUassetBranch() public {
        _warmDispatcherSettle();
        uint256 amount = 50 ether;
        gasToken.mint(address(dispatcher), amount);

        bytes memory composeMsg = abi.encodePacked(
            bytes32(uint256(uint160(RECEIVER))), abi.encode(address(governor), IMemeverseOFTEnum.TokenType.UASSET)
        );
        bytes memory message = OFTComposeMsgCodec.encode(1, 101, amount, composeMsg);
        bytes32 guid = _nextGuid();

        vm.prank(address(gasToken));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(dispatcher), guid, 0, message);

        uint256 gasBefore = gasleft();
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(gasToken), address(dispatcher), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(
            uint256(dispatcher.composeStates(address(gasToken), guid)), uint256(IComposeState.ComposeState.Settled)
        );
        assertEq(governor.lastAmount(), amount, "governor pulled the delivered token");
        emit log_named_uint("GAS dispatcher lzCompose UASSET branch (endpoint.lzCompose body)", gasUsed);
        assertLt(gasUsed, 85_000, "dispatcher UASSET lzCompose gas ceiling exceeded");
    }

    /// @notice Dispatcher no-code-receiver revert branch: a non-zero settlement naming a codeless receiver reverts
    ///         `ReceiverNotDeployed` before any fund movement, keeping the frame retryable (no burn, no re-route).
    /// @dev `_warmDispatcherSettle` warms the dispatcher's token-balance slot (held warm by custody in production).
    ///      Measured on the reverting call: `vm.expectRevert` still executes the full endpoint forward (hash-check +
    ///      RECEIVED-sentinel write roll back with the revert), so the gasleft() delta covers the same surface as
    ///      the happy-path branches up to the revert point. The measured guid's compose slot is fresh on every run
    ///      (the Settled write rolls back), matching the retryable steady state.
    function test_Gas_DispatcherNoCodeReceiverRevertBranch() public {
        _warmDispatcherSettle();
        uint256 amount = 50 ether;
        gasToken.mint(address(dispatcher), amount);
        uint256 custodyBefore = gasToken.balanceOf(address(dispatcher));

        // RECEIVER is a fixed, never-deployed address: no code -> `_settle` reverts ReceiverNotDeployed.
        bytes memory composeMsg = abi.encodePacked(
            bytes32(uint256(uint160(RECEIVER))), abi.encode(RECEIVER, IMemeverseOFTEnum.TokenType.MEMECOIN)
        );
        bytes memory message = OFTComposeMsgCodec.encode(1, 101, amount, composeMsg);
        bytes32 guid = _nextGuid();

        vm.prank(address(gasToken));
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT).sendCompose(address(dispatcher), guid, 0, message);

        uint256 gasBefore = gasleft();
        vm.expectRevert(IYieldDispatcher.ReceiverNotDeployed.selector);
        MockMessagingComposerEndpoint(LOCAL_ENDPOINT)
            .lzCompose(address(gasToken), address(dispatcher), guid, 0, message, "");
        uint256 gasUsed = gasBefore - gasleft();

        // The revert rolled the whole forward back: the compose mutex is still None and custody is unchanged.
        assertEq(uint256(dispatcher.composeStates(address(gasToken), guid)), uint256(IComposeState.ComposeState.None));
        assertEq(gasToken.balanceOf(address(dispatcher)), custodyBefore, "no funds move on the revert path");
        emit log_named_uint(
            "GAS dispatcher lzCompose no-code-receiver revert branch (endpoint.lzCompose body)", gasUsed
        );
        // Measured 31_511 (2026-10, warm custody): the revert path skips the approve + callback pulls entirely, so
        // it is the lightest dispatcher branch. 45_000 = that footprint + ~40% regression margin, the same margin
        // convention as the happy-path ceilings above. If the assertion fails, the revert path regressed; re-measure
        // before raising the ceiling.
        assertLt(gasUsed, 45_000, "dispatcher no-code-receiver revert lzCompose gas ceiling exceeded");
    }
}
