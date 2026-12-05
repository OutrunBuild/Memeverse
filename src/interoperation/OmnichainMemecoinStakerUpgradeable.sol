// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {OFTComposeMsgCodec} from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IVotes} from "@openzeppelin/contracts/governance/utils/IVotes.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";

import {TokenHelper} from "../common/token/TokenHelper.sol";
import {OutrunOwnableUpgradeable} from "../common/access/OutrunOwnableUpgradeable.sol";
import {OFTComposeSettleVerify} from "../common/omnichain/OFTComposeSettleVerify.sol";
import {IMemecoinYieldVault} from "../yield/interfaces/IMemecoinYieldVault.sol";
import {IOmnichainMemecoinStaker} from "./interfaces/IOmnichainMemecoinStaker.sol";

/**
 * @title OmnichainMemecoinStakerUpgradeable
 * @dev The contract is designed to interact with LayerZero's Omnichain Fungible Token (OFT) Standard,
 *      accepts Memecoin and stakes to the yield vault. UUPS form of the former constructor-deployed
 *      OmnichainMemecoinStaker: identical business logic and storage semantics behind an ERC1967Proxy,
 *      so the custody of stranded bridged memecoin survives implementation repair at a stable address.
 *      A 256-byte delegation frame additionally carries the receiver's signed governance delegation,
 *      which this contract verifies itself (recovered signer must equal the frame's receiver) and
 *      submits to the vault after the deposit — strictly as a fail-soft side effect: any delegation
 *      failure is reported by event and never reverts or blocks the settled stake. The owner holds
 *      upgrade authorization and gas-dust recovery (`removeGasDust`) — `lzCompose`
 *      / `settlePendingCompose` carry zero owner permissions, and there is no pause or token rescue path.
 */
contract OmnichainMemecoinStakerUpgradeable layout at erc7201("outrun.storage.OmnichainMemecoinStaker")
    is
    IOmnichainMemecoinStaker,
    Initializable,
    OutrunOwnableUpgradeable,
    UUPSUpgradeable,
    TokenHelper
{
    /// @notice Storage layout for the OmnichainMemecoinStakerUpgradeable ERC-7201 namespace.
    ///         When adding fields in upgrades, append only at the end. Never reorder or insert fields.
    /// @custom:storage-location erc7201:outrun.storage.OmnichainMemecoinStaker
    struct OmnichainMemecoinStakerStorage {
        address localEndpoint;
        /// @dev Single-resolution state per (memecoin, guid), shared by `lzCompose` (Settled) and
        ///      `settlePendingCompose` (Released). Keying on the bridged memecoin (not just the guid) means
        ///      a forged settle with an arbitrary token only advances the attacker's own slot, never a real
        ///      guid's mutex.
        mapping(address memecoin => mapping(bytes32 guid => ComposeState)) composeStates;
    }

    /// @dev Namespaced storage. The contract header's `layout at erc7201(...)` binds this struct to the
    ///      ERC-7201 base slot of "outrun.storage.OmnichainMemecoinStaker".
    OmnichainMemecoinStakerStorage private omnichainMemecoinStakerStorage;

    // Constants only — no storage variables may be added (UUPS layout compatibility).

    /// @dev Inner composeMsg lengths accepted by `lzCompose`: the legacy `(address, address)` frame and the
    ///      delegation frame `abi.encode(receiver, yieldVault, delegatee, nonce, expiry, v, r, s)`.
    uint256 internal constant LEGACY_FRAME_LENGTH = 64;
    uint256 internal constant DELEGATION_FRAME_LENGTH = 256;

    /// @dev EIP-712 typehash of the vault's `Delegation(address delegatee,uint256 nonce,uint256 expiry)`
    ///      authorization (same struct the vault's `delegateBySig` recovers).
    bytes32 internal constant DELEGATION_TYPEHASH =
    // solhint-disable-next-line gas-small-strings
    keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)");

    /// @dev Half of the secp256k1 group order: signatures with `s` above it are non-canonical (malleable), and
    ///      `ecrecover` accepts them, so they are rejected before recovery.
    uint256 internal constant SECP256K1_N_DIV_2 = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @dev Gas allowance for the bounded `delegateBySig` external call in the delegation segment. Public so tests
    ///      and on-chain observers can read it; a constant costs no storage. The allowance is the measured worst case
    ///      doubled: `OutrunVotesInit.delegateBySig` has a fixed write set, and its heaviest branch (first nonce
    ///      write, first `_delegatee` write, and BOTH vote-checkpoint traces appending an entry in one call) was
    ///      measured at 98,531 gas on an Ethereum Sepolia fork by
    ///      `LzComposeGasBenchmark.t.sol::test_Gas_DelegateBySigWorstCase`; the cheaper redelegation shape (both
    ///      traces updated rather than appended) measured 38,457 in `::test_Gas_DelegateBySigRedelegation`. The
    ///      remaining margin covers the staker's forward call hop and the EIP-150 reservation, both of which the
    ///      isolated bracket excludes. The 63/64 forwarding rule guarantees the catch still fires within this
    ///      allowance, so an OOG inside `delegateBySig` fails soft instead of reverting the settled compose.
    uint256 public constant DELEGATION_GAS_CAP = 200_000;

    /// @dev Gas allowance for the untrusted `DOMAIN_SEPARATOR()` read. The vault word in a compose frame is forgeable
    ///      by any holder through a permissionless OFT send, so the read is gas-capped: a hung or gas-burning getter
    ///      exhausts only this allowance, leaving the reserve the failure emit needs. Sized far above the real vault's
    ///      trivial getter cost.
    uint256 internal constant DOMAIN_SEPARATOR_GAS_CAP = 100_000;

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @notice This is the UUPS implementation contract. Do not call directly.
    ///         Use the proxy contract for all interactions.
    constructor() {
        _disableInitializers();
    }

    /// @notice One-time proxy initializer. Binds the owner and the local LayerZero endpoint.
    /// @dev Deterministic dependencies may be predicted addresses during CREATE3 deployment, so
    ///      initialization checks non-zero addresses without requiring code to exist yet. The initial
    ///      owner zero-check is enforced by `__OutrunOwnable_init` (`OwnableInvalidOwner`).
    /// @param initialOwner Address that becomes the initial owner (upgrade authorization and gas-dust recovery).
    /// @param _localEndpoint Local LayerZero endpoint that is allowed to call `lzCompose`.
    function initialize(address initialOwner, address _localEndpoint) external initializer {
        __OutrunOwnable_init(initialOwner);
        require(_localEndpoint != address(0), ZeroAddress());
        omnichainMemecoinStakerStorage.localEndpoint = _localEndpoint;
    }

    function _authorizeUpgrade(address) internal view override onlyOwner {}

    /// @notice Local LayerZero endpoint allowed to call `lzCompose`; set once by `initialize`.
    function localEndpoint() external view returns (address) {
        return omnichainMemecoinStakerStorage.localEndpoint;
    }

    /// @notice Per-(memecoin, guid) compose state — single-resolution semantics documented on the
    ///         `composeStates` storage field's dev note above.
    function composeStates(address memecoin, bytes32 guid) external view returns (ComposeState) {
        return omnichainMemecoinStakerStorage.composeStates[memecoin][guid];
    }

    /// @inheritdoc IOmnichainMemecoinStaker
    /// @dev Recovers ETH stranded via the payable `lzCompose` (third-party OFT direct sends with a non-zero
    ///      compose `value`, or future option misconfiguration) through the shared `TokenHelper._transferOut(NATIVE)`
    ///      path.
    function removeGasDust(address receiver) external override onlyOwner {
        uint256 dust = address(this).balance;
        emit RemoveGasDust(receiver, dust);
        _transferOut(NATIVE, receiver, dust);
    }

    /// @notice Finalizes a remote memecoin staking compose message.
    /// @dev Only the local OFT endpoint may call this after bridged memecoin arrives on the governance chain. If the
    ///      destination vault exists, the tokens are deposited there for the receiver; otherwise they are transferred
    ///      directly to the receiver as a fallback. The compose guid is marked Settled before settlement (CEI); a
    ///      settlement revert rolls back the write and leaves the guid available for endpoint retry. A `Released`
    ///      pair is absorbed as a no-op; content-invalid well-lengthed frames are likewise never reverted — shared
    ///      convergence / hash-binding / self-harm rationale: see `IComposeState`'s dev note (authoritative). Local
    ///      branch selection: a dirty-high-bit receiver word is consumed with `ComposeRejected`; a dirty-high-bit
    ///      vault word is released via the vault-absent fallback; a zero receiver word keeps the documented
    ///      receiver==0 self-harm boundary (the fallback's zero-address guard reverts and the slot stays pinned).
    /// @dev Inner composeMsg shape: 64 bytes (legacy `(receiver, yieldVault)`, behavior unchanged) or 256 bytes
    ///      (delegation frame). On a delegation frame, after the deposit fully settles (or the vault-absent fallback
    ///      releases), the trailing delegation words are processed by `_delegateAfterDeposit` as a fail-soft side
    ///      effect — any delegation failure emits `OmnichainMemecoinDelegationFailed` and never reverts; success
    ///      emits `OmnichainMemecoinDelegated`. Both delegation events precede the frame's
    ///      `OmnichainMemecoinStakingProcessed`, which stays the final statement.
    /// @param memecoin Bridged memecoin address.
    /// @param guid Compose guid used for replay protection.
    /// @param message Encoded compose payload containing the receiver and yield-vault target (plus the delegation
    ///        words on a delegation frame).
    function lzCompose(address memecoin, bytes32 guid, bytes calldata message, address, bytes calldata)
        external
        payable
        override
    {
        require(msg.sender == omnichainMemecoinStakerStorage.localEndpoint, PermissionDenied());
        // Single-resolution guard shared with `settlePendingCompose`: a guid settles at most once via this path.
        ComposeState state = omnichainMemecoinStakerStorage.composeStates[memecoin][guid];
        if (state == ComposeState.Released) return;
        require(state == ComposeState.None, AlreadyResolved());
        // CEI: mark settled first; a revert below rolls the write back, leaving the guid releasable and retryable.
        omnichainMemecoinStakerStorage.composeStates[memecoin][guid] = ComposeState.Settled;

        // Reject a short frame (header incomplete) with a named error before the codec slices (`amountLD` [12:44],
        // `composeMsg` [76:]) revert opaquely. Mirrors `verifySettle`'s header guard. CEI rolls the `Settled` write
        // back, so a short frame leaves the guid `None`.
        require(message.length >= OFTComposeSettleVerify.COMPOSE_HEADER_LENGTH, MalformedComposeMsg());

        uint256 amount = OFTComposeMsgCodec.amountLD(message);
        // composeMsg = message[76:], so this length check is the inner-schema guard (cannot underflow: header guard
        // above proved message.length >= 76). Only the legacy 64-byte frame and the 256-byte delegation frame are
        // valid; any other length reverts here (CEI Settled rolls back; inner >= 32 bytes stays releasable via
        // `settlePendingCompose`, inner < 32 is a dead class with no recovery).
        // Read raw words from calldata at fixed offsets instead of `composeMsg()`+`abi.decode`
        // to skip a memory copy — mirrors `YieldDispatcherUpgradeable._parseCompose`.
        uint256 innerLength = message.length - OFTComposeSettleVerify.COMPOSE_HEADER_LENGTH;
        require(innerLength == LEGACY_FRAME_LENGTH || innerLength == DELEGATION_FRAME_LENGTH, MalformedComposeMsg());
        bool isDelegationFrame = innerLength == DELEGATION_FRAME_LENGTH;
        // Decode as uint256, not (address, address): solc's strict decoder rejects dirty-high-bit address words with
        // an empty unreadable revert, pinning the endpoint queue (no named error, CEI rolled back, no consumption).
        // Raw uint256 words skip that validator so every content class resolves explicitly. Offsets (composeMsg =
        // message[76:]): word0 at [76:108] (receiver), word1 at [108:140] (vault). Both frames share the exact same
        // clean-bit rules for these two words.
        uint256 receiverRaw = uint256(bytes32(message[76:108]));
        uint256 vaultRaw = uint256(bytes32(message[108:140]));
        // A dirty receiver word can never be released (`settlePendingCompose` rejects it) and is hash-bound to this
        // guid, so the Settled slot is consumed with a rejection signal — the queue converges instead of pinning for
        // retries; funds stay in staker custody (self-harm boundary). Consumed BEFORE the delegation segment: no
        // delegation is attempted and no delegation event is emitted for a rejected frame.
        if (receiverRaw >> 160 != 0) {
            emit ComposeRejected(guid, memecoin, amount);
            return;
        }
        address receiver = address(uint160(receiverRaw));
        // A dirty vault word carries no readable vault target, treated as vault-absent, so the existing fallback
        // branch releases to the receiver (yieldVault reported as address(0) in the events).
        address yieldVault = vaultRaw >> 160 == 0 ? address(uint160(vaultRaw)) : address(0);
        if (yieldVault.code.length == 0) {
            // If the predicted vault is not deployed on the destination chain yet, release the bridged memecoin to the user instead of trapping it.
            _transferOut(memecoin, receiver, amount);
            // There is no vault to delegate against: a delegation frame still reports its delegation segment as
            // failed (yieldVault address(0)) so off-chain consumers see one delegation outcome per frame. The
            // release above is the CEI-terminal settlement (Settled already written), so the emit after the
            // transfer is the designed fail-soft report, not a reordering hazard.
            if (isDelegationFrame) {
                // forge-lint: disable-next-line(reentrancy-events)
                emit OmnichainMemecoinDelegationFailed(guid, memecoin, address(0), receiver);
            }
        } else {
            // Otherwise complete the happy path locally by staking the bridged memecoin into the target vault for the receiver.
            // Layer 1 — token↔vault binding: rejects a forged (fake token, real vault) pairing. This check only
            // covers that direction; a fake vault that reports `asset() == memecoin` with the real memecoin passes
            // here. Must revert before any approval or deposit, or the real vault's pull would drain real memecoin
            // from this contract's custody. `asset()` is the vault's own underlying asset. Fake-vault defense is
            // the exact-amount approval and zeroing below (Layer 2).
            require(IMemecoinYieldVault(yieldVault).asset() == memecoin, TokenVaultMismatch());
            // Layer 2 — exact-amount approval: the yieldVault address is decoded from a forgeable compose message,
            // so it is not trustworthy. An unlimited approval would expose the staker's entire custody balance
            // (including other users' stranded compose funds) to any contract named in a forged message; the exact
            // amount caps a malicious (fake) vault's pull to the bridged amount — the primary defense against a
            // fake vault that passes Layer 1.
            _safeApprove(memecoin, yieldVault, amount);
            uint256 shares = IMemecoinYieldVault(yieldVault).deposit(amount, receiver);
            // A non-zero deposit that returns 0 shares (a vault variant not reverting like the real vault does)
            // would settle silently with no shares and no recovery exit (the Settled slot blocks settlePendingCompose).
            // Revert instead so the CEI write rolls back and the beneficiary can still settle; zero-amount deposits
            // return 0 by the interface contract and are exempt (zero-amount convergence).
            require(amount == 0 || shares != 0, IMemecoinYieldVault.ZeroSharesDeposit());
            // Layer 2 cleanup — zero any residual allowance: a (fake) vault that pulls less than the approved
            // amount would otherwise keep a live allowance over the staker's custody balance (which includes other
            // users' stranded funds) and could drain it later. The revert path needs no cleanup — the whole call
            // rolls back.
            _safeApprove(memecoin, yieldVault, 0);
            // Delegation segment runs only after the settlement fully completed (deposit + allowance zeroing) and
            // is strictly fail-soft: it cannot revert the settled stake above.
            if (isDelegationFrame) {
                _delegateAfterDeposit(guid, memecoin, yieldVault, receiver, message);
            }
        }

        emit OmnichainMemecoinStakingProcessed(guid, memecoin, yieldVault, receiver, amount);
    }

    /// @inheritdoc IOmnichainMemecoinStaker
    function settlePendingCompose(address memecoin, bytes32 guid, bytes calldata message)
        external
        override
        returns (uint256 amount)
    {
        // Single-resolution guard shared with `lzCompose`: a guid may be settled at most once, and only if never settled.
        require(omnichainMemecoinStakerStorage.composeStates[memecoin][guid] == ComposeState.None, AlreadyResolved());

        bytes memory composeMsg;
        (amount, composeMsg) =
            OFTComposeSettleVerify.verifySettle(omnichainMemecoinStakerStorage.localEndpoint, memecoin, guid, message);
        require(amount != 0, ZeroInput());
        // Release-path schema guard: accepts any composeMsg of at least 32 bytes, reading only the first word as
        // `receiver` — the lzCompose/release shape asymmetry is documented on `MalformedComposeMsg`'s @dev in
        // IOmnichainMemecoinStaker (authoritative).
        require(composeMsg.length >= 32, MalformedComposeMsg());
        uint256 receiverWord = abi.decode(composeMsg, (uint256));
        // Reject a dirty high-96-bits receiver word: `uint160` would silently truncate it into a forged address
        // A genuine `abi.encode(address, ...)` always packs the address low.
        require(receiverWord >> 160 == 0, MalformedComposeMsg());
        address receiver = address(uint160(receiverWord));

        // Only the beneficiary may release their own stuck stake; the receiver is bound to the queued message hash
        // and cannot be tampered with.
        require(msg.sender == receiver, NotBeneficiary());

        // CEI: flip to Released before the outward transfer so the same guid cannot be released twice.
        omnichainMemecoinStakerStorage.composeStates[memecoin][guid] = ComposeState.Released;
        _transferOut(memecoin, receiver, amount);

        emit StakingComposeSettled(guid, memecoin, receiver, amount);
    }

    /// @dev Delegation segment of a 256-byte frame, run after the deposit fully settled. Reads the raw delegation
    ///      words at fixed offsets (full-frame offsets: delegatee [140:172], nonce [172:204], expiry [204:236],
    ///      v [236:268], r [268:300], s [300:332]), self-verifies the EIP-712 authorization, and submits
    ///      `delegateBySig` to the vault under a bounded gas allowance. Fail-soft by construction: every failure
    ///      path emits `OmnichainMemecoinDelegationFailed` and returns without reverting and without writing state —
    ///      a delegation failure must never undo the already-settled stake (the Settled mutex above stays).
    ///      Self-verification (clean words + non-reverting recovery + recovered signer == receiver) precedes any
    ///      vault call; the vault is only invoked with an authorization whose recovered signer is the frame's
    ///      receiver — the staker never relays a third party's delegation.
    function _delegateAfterDeposit(
        bytes32 guid,
        address memecoin,
        address yieldVault,
        address receiver,
        bytes calldata message
    ) internal {
        uint256 delegateeRaw = uint256(bytes32(message[140:172]));
        uint256 nonce = uint256(bytes32(message[172:204]));
        uint256 expiry = uint256(bytes32(message[204:236]));
        uint256 vRaw = uint256(bytes32(message[236:268]));
        bytes32 r = bytes32(message[268:300]);
        bytes32 s = bytes32(message[300:332]);

        // Clean-word / range validation. A dirty delegatee word would truncate into a forged target; v outside
        // {27, 28} and a non-canonical (malleable) s can never satisfy `ecrecover`. Checked here so the vault's
        // `delegateBySig` — which reverts on these — is only reached with well-formed inputs.
        if (delegateeRaw >> 160 != 0 || (vRaw != 27 && vRaw != 28) || uint256(s) > SECP256K1_N_DIV_2) {
            // forge-lint: disable-next-line(reentrancy-events)
            emit OmnichainMemecoinDelegationFailed(guid, memecoin, yieldVault, receiver);
            return;
        }

        // The guard above proved both words clean, so the narrowing casts are lossless (the static detector cannot
        // see the guard). Converting once here keeps every later use on the typed, provably-clean values.
        // forge-lint: disable-next-line(unsafe-typecast)
        address delegatee = address(uint160(delegateeRaw));
        // forge-lint: disable-next-line(unsafe-typecast)
        uint8 v = uint8(vRaw);

        // The digest domain is the vault's own EIP-712 domain. The vault word is forgeable through a permissionless
        // OFT send, so this read is treated as untrusted: a bounded staticcall that copies at most one word of
        // returndata, not a typed `try ... returns (bytes32)`. Two hazards are handled here:
        //   - Solidity does NOT route an ABI-decoding error of the try's return data into the catch clause, so a
        //     code-bearing vault that reports `asset() == memecoin` while returning empty or short data from
        //     `DOMAIN_SEPARATOR()` would revert the whole `lzCompose`, rolling back the settled deposit and pinning
        //     the queue — the opposite of the fail-soft contract this segment owes.
        //   - A plain high-level staticcall copies the ENTIRE returndata into memory (return-bomb): a hostile vault
        //     returning a huge buffer could OOG the copy. The assembly form below copies exactly the first word.
        // The gas bound also keeps a reserve for the failure emit.
        bytes32 domainSeparator = bytes32(0);
        {
            bytes memory callData = abi.encodeCall(IERC20Permit.DOMAIN_SEPARATOR, ());
            bool ok = false;
            uint256 returnSize = 0;
            assembly ("memory-safe") {
                ok := staticcall(DOMAIN_SEPARATOR_GAS_CAP, yieldVault, add(callData, 0x20), mload(callData), 0x00, 0x20)
                returnSize := returndatasize()
                if and(ok, iszero(lt(returnSize, 32))) { domainSeparator := mload(0x00) }
            }
            if (!ok || returnSize < 32) {
                // forge-lint: disable-next-line(reentrancy-events)
                emit OmnichainMemecoinDelegationFailed(guid, memecoin, yieldVault, receiver);
                return;
            }
        }

        bytes32 structHash = keccak256(abi.encode(DELEGATION_TYPEHASH, delegatee, nonce, expiry));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));

        // Non-reverting recovery is load-bearing: `ECDSA.recover` reverts when the precompile returns the zero
        // address (e.g. r == 0 or an inconsistent (v, r, s) triple), which would turn this fail-soft segment into
        // a full compose rollback. `tryRecover` folds every recover error — and the zero-address result itself —
        // into the signer != receiver outcome below, anchoring the delegation decision to the frame's receiver.
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, v, r, s);
        if (err != ECDSA.RecoverError.NoError || recovered != receiver) {
            // forge-lint: disable-next-line(reentrancy-events)
            emit OmnichainMemecoinDelegationFailed(guid, memecoin, yieldVault, receiver);
            return;
        }

        // Bounded allowance: an adversarial/hung `delegateBySig` runs out of gas inside the cap (63/64 forwarding
        // guarantees the catch fires), so the worst case is a reported delegation failure. The vault re-verifies
        // expiry/nonce/recover internally; its revert lands in the catch (fail-soft).
        try IVotes(yieldVault).delegateBySig{gas: DELEGATION_GAS_CAP}(delegatee, nonce, expiry, v, r, s) {
            // forge-lint: disable-next-line(reentrancy-events)
            emit OmnichainMemecoinDelegated(guid, memecoin, yieldVault, receiver, delegatee);
        } catch {
            // forge-lint: disable-next-line(reentrancy-events)
            emit OmnichainMemecoinDelegationFailed(guid, memecoin, yieldVault, receiver);
        }
    }
}
