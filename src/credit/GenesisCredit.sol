// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {AddressCast} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/AddressCast.sol";
import {
    MessagingFee,
    MessagingReceipt,
    OFTReceipt,
    SendParam
} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {OFT} from "@layerzerolabs/oft-evm/contracts/OFT.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Pausable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Pausable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {IGenesisCredit} from "./interfaces/IGenesisCredit.sol";

/**
 * @title GenesisCredit
 * @notice Minimal omnichain credit token (ERC-20 + LayerZero OFT) with per-minter cumulative caps.
 * @dev Plain (non-upgradeable) contract inheriting the official LayerZero OFT and OZ ERC20Pausable.
 *      Distribution logic is decoupled into external minters (such as GenesisCreditDistributor)
 *      bounded by owner-configured cumulative mint caps. Using monotonic `(mintCap, minted)` pairs
 *      avoids race conditions when an owner raises or lowers caps concurrently with active minting
 *      and allows ad-hoc operational minting through the same audited `setMintCap` + `mint` path
 *      without an unbounded owner mint entrypoint. LayerZero OFT `_credit` calls internal `_mint`
 *      directly so supply-neutral cross-chain bridging never consumes mint caps.
 *      Ownership and the LayerZero delegate come from OFTCore's plain OZ Ownable; `delegate_` is
 *      explicitly bound via `Ownable(delegate_)`, gating `setMintCap`, `pause`, `unpause`, and OFT
 *      endpoint configuration.
 */
contract GenesisCredit is OFT, ERC20Pausable, IGenesisCredit {
    using AddressCast for address;
    using AddressCast for bytes32;

    /// @notice Per-minter cumulative cap and minted accounting.
    struct MinterData {
        uint256 cap;
        uint256 minted;
    }

    /// @notice Per-minter accounting grouped under one mapping base slot so mint-cap reads avoid
    ///         hashing a second mapping for the same minter.
    mapping(address minter => MinterData data) private _minters;

    /// @notice Registered credit sinks: addresses allowed on either side of a credit transfer.
    /// @dev Minting is impossible until at least one sink is registered.
    mapping(address sink => bool enabled) public override isCreditSink;

    /// @notice Number of currently registered credit sinks.
    uint256 public override creditSinkCount;

    /// @notice Reverts when ownership renunciation is attempted.
    /// @dev Repo invariant: ownership is never renounceable.
    error OwnershipRenounceDisabled();

    /// @notice Constructs a plain GenesisCredit OFT instance.
    /// @dev ERC-20 metadata and the LayerZero endpoint/delegate are forwarded to the OFT constructor.
    ///      `Ownable(delegate_)` is called explicitly because OFTCore's constructor does not forward
    ///      `_delegate` to its Ownable base; `delegate_` thus becomes both the contract owner and
    ///      the LayerZero admin delegate registered on the endpoint.
    /// @param name_ Human-readable token name.
    /// @param symbol_ Token ticker symbol.
    /// @param lzEndpoint_ Local LayerZero endpoint address.
    /// @param delegate_ Initial owner and LayerZero admin delegate.
    constructor(string memory name_, string memory symbol_, address lzEndpoint_, address delegate_)
        OFT(name_, symbol_, lzEndpoint_, delegate_)
        Ownable(delegate_)
    {}

    /// @inheritdoc IGenesisCredit
    /// @dev Owner-only and intentionally NOT gated by `whenNotPaused` so an owner can revoke or
    ///      tighten a compromised minter's cap while the token is paused before unpausing. Does not
    ///      restrict `minter` to contracts so multisigs or capped ops wallets may also mint ad hoc.
    function setMintCap(address minter, uint256 newCap) external override onlyOwner {
        require(minter != address(0), ZeroAddress());
        MinterData storage m = _minters[minter];
        uint256 oldCap = m.cap;
        m.cap = newCap;
        emit MintCapUpdated(minter, oldCap, newCap);
    }

    /// @inheritdoc IGenesisCredit
    /// @dev Owner-only and intentionally NOT gated by `whenNotPaused` so the owner can fix sink
    ///      configuration while the token is paused, mirroring `setMintCap`. Count and event move
    ///      only on an actual flag change.
    function setCreditSink(address sink, bool enabled) external override onlyOwner {
        require(sink != address(0), ZeroAddress());
        if (isCreditSink[sink] == enabled) return;
        isCreditSink[sink] = enabled;
        if (enabled) {
            ++creditSinkCount;
        } else {
            --creditSinkCount;
        }
        emit CreditSinkUpdated(sink, enabled);
    }

    /// @inheritdoc IGenesisCredit
    /// @dev Computes saturating remaining allowance before comparing `amount` so lowering `mintCap`
    ///      below `minted` or requesting an extreme `amount` reverts with `MintCapExceeded` instead
    ///      of an arithmetic panic. Updates `minted` before `_mint` (CEI); `_mint` funnels through
    ///      `ERC20Pausable._update` so paused tokens revert `EnforcedPause`.
    function mint(address to, uint256 amount) external override {
        require(to != address(0), ZeroAddress());
        require(amount != 0, ZeroInput());

        MinterData storage m = _minters[msg.sender];
        uint256 currentMinted = m.minted;
        uint256 cap = m.cap;
        uint256 remaining = _remainingCap(cap, currentMinted);
        require(amount <= remaining, MintCapExceeded(msg.sender, amount, remaining));

        // Safe: `amount != 0` and `amount <= remaining <= cap - currentMinted` rules out overflow.
        unchecked {
            m.minted = currentMinted + amount;
        }
        _mint(to, amount);
        emit Minted(msg.sender, to, amount);
    }

    /// @inheritdoc IGenesisCredit
    function burn(uint256 amount) external override {
        require(amount != 0, ZeroInput());
        _burn(msg.sender, amount);
    }

    /// @notice Bridges credit to another chain, restricted to self-recipient sends.
    /// @dev Reverts `EnforcedPause` while paused before any other check, then reverts
    ///      `OFTRecipientMismatch` unless the named recipient equals the caller, before any
    ///      balance is debited. The check lives only here on the source chain: it is the only
    ///      point that knows the original sender (the destination sees the peer contract as
    ///      the message origin), so every peered chain must run this same restriction.
    /// @param _sendParam Bridge parameters; `to` must encode `msg.sender`.
    /// @param _fee LayerZero messaging fee paid by the caller.
    /// @param _refundAddress Recipient of any excess native fee refund.
    /// @return msgReceipt LayerZero messaging receipt.
    /// @return oftReceipt Amounts actually sent and received.
    function send(SendParam calldata _sendParam, MessagingFee calldata _fee, address _refundAddress)
        external
        payable
        override
        returns (MessagingReceipt memory msgReceipt, OFTReceipt memory oftReceipt)
    {
        if (paused()) revert Pausable.EnforcedPause();
        require(_sendParam.to == msg.sender.toBytes32(), OFTRecipientMismatch(msg.sender, _sendParam.to.toAddress()));
        // `send` is external in the base OFT and cannot be reached via `super`; its body only
        // forwards to the internal `_send`, which preserves `msg.sender` as the debited account.
        return _send(_sendParam, _fee, _refundAddress);
    }

    /// @inheritdoc IGenesisCredit
    /// @dev Owner-only (same OZ Ownable as `setMintCap`). ERC20Pausable's `_update` is the
    ///      most-derived override of ERC-20's single state-change chokepoint, which `_transfer`,
    ///      `_mint`, and `_burn` all route through — so a pause also blocks `mint` and OFT bridging
    ///      in both directions (send burns on the source chain, lzReceive mints on the destination
    ///      chain). A paused token cannot move supply anywhere.
    function pause() external override onlyOwner {
        _pause();
    }

    /// @inheritdoc IGenesisCredit
    /// @dev Owner-only (same OZ Ownable as `setMintCap`).
    function unpause() external override onlyOwner {
        _unpause();
    }

    /// @inheritdoc IGenesisCredit
    function mintCap(address minter) external view override returns (uint256) {
        return _minters[minter].cap;
    }

    /// @inheritdoc IGenesisCredit
    function minted(address minter) external view override returns (uint256) {
        return _minters[minter].minted;
    }

    /// @inheritdoc IGenesisCredit
    function remainingMintCap(address minter) external view override returns (uint256) {
        MinterData storage m = _minters[minter];
        return _remainingCap(m.cap, m.minted);
    }

    /// @notice Transfers contract ownership and rotates the LayerZero EndpointV2 delegate together.
    /// @dev Overrides OZ `Ownable.transferOwnership` so the owner and the LayerZero delegate stay
    ///      in sync atomically: `super.transferOwnership` preserves the `onlyOwner` gate and the
    ///      zero-`newOwner` rejection (`OwnableInvalidOwner`), then `endpoint.setDelegate(newOwner)`
    ///      updates the registered delegate before control returns. Keeps `setMintCap`, `pause`,
    ///      `unpause`, and OFT endpoint configuration under the same address after rotation.
    /// @param newOwner New contract owner and LayerZero endpoint delegate.
    function transferOwnership(address newOwner) public override {
        super.transferOwnership(newOwner);
        endpoint.setDelegate(newOwner);
    }

    /// @notice Ownership renunciation is permanently disabled.
    /// @dev Kept local instead of deriving from `NeverRenounceable` because the vendored official
    ///      LayerZero OFT stack embeds OZ `Ownable` bound directly via `Ownable(delegate_)`.
    function renounceOwnership() public override {
        revert OwnershipRenounceDisabled();
    }

    /// @dev Bridges IGenesisCredit.paused() to OZ Pausable's getter. Both an interface branch and
    ///      a contract branch declare `paused()`, so Solidity requires this explicit override.
    function paused() public view override(IGenesisCredit, Pausable) returns (bool) {
        return super.paused();
    }

    /// @dev Solidity requires an explicit disambiguation because `ERC20._update` is reachable via
    ///      both the OFT branch and ERC20Pausable. This makes pause a total block: `_transfer`,
    ///      `_mint` (`mint` / OFT receive), and `_burn` (self-burn / OFT send) all funnel through
    ///      `_update`. The pause check runs once, here, before the sink gate; the body then calls
    ///      `ERC20._update` directly so the identical pause check inside `ERC20Pausable._update`
    ///      is not executed a second time. The sink gate also runs here: non-zero mints require at
    ///      least one registered sink and every non-zero non-mint/non-burn move requires a sink
    ///      on either side, so credit cannot move directly between users. Zero-value moves
    ///      (including zero-value mints) transfer nothing and pass both branches freely; pause
    ///      still runs first.
    function _update(address from, address to, uint256 value) internal override(ERC20Pausable, ERC20) {
        // Pause outranks every other revert so a paused token always reports `EnforcedPause`.
        if (paused()) revert Pausable.EnforcedPause();
        if (from == address(0)) {
            // Fresh issuance (mint and OFT receive) requires a registered sink, except that a
            // zero-value mint transfers nothing and passes without one.
            require(value == 0 || creditSinkCount != 0, CreditSinksNotConfigured());
        } else if (to != address(0) && value != 0) {
            // Burns (`to == address(0)`) and zero-value moves pass freely; every other move needs
            // a sink on either side.
            require(isCreditSink[from] || isCreditSink[to], NonSinkTransfer(from, to));
        }
        // Pause already checked above; bypass ERC20Pausable's duplicate check.
        ERC20._update(from, to, value);
    }

    /// @dev Returns saturating remaining allowance (`0` when `cap <= currentMinted`).
    function _remainingCap(uint256 cap, uint256 currentMinted) internal pure returns (uint256) {
        return cap > currentMinted ? cap - currentMinted : 0;
    }
}
