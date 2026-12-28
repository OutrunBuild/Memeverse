// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @title IGenesisCredit
/// @notice Interface for the GenesisCredit ERC-20 / LayerZero OFT credit token with per-minter caps.
/// @dev GenesisCredit is minted on demand by authorized minters up to each minter's monotonic
///      cumulative cap, can be self-burned by holders, and bridges across chains via LayerZero OFT
///      without consuming mint caps. Airdrop-period issuance and self-bridging work before any
///      credit sink is registered; direct transfers between non-sink holders stay blocked.
interface IGenesisCredit {
    /// @notice Emitted when the owner updates a minter's cumulative mint cap.
    /// @param minter Address whose mint cap was updated.
    /// @param oldCap Previous cumulative mint cap.
    /// @param newCap New cumulative mint cap.
    event MintCapUpdated(address indexed minter, uint256 oldCap, uint256 newCap);

    /// @notice Emitted when a minter mints credit tokens through `mint`.
    /// @dev Distinguishes Mint-on-claim / operational minting from LayerZero OFT inbound `_credit`
    ///      mints, which only emit ERC-20 `Transfer(address(0), to, amount)`.
    /// @param minter Caller whose mint cap was consumed.
    /// @param to Recipient receiving the newly minted credit tokens.
    /// @param amount Credit amount minted.
    event Minted(address indexed minter, address indexed to, uint256 amount);

    /// @notice Emitted when the owner enables or disables a registered credit sink.
    /// @param sink Address enabled or disabled as a credit sink.
    /// @param enabled True when the sink was enabled, false when disabled.
    event CreditSinkUpdated(address indexed sink, bool enabled);

    /// @notice Reverts when a zero amount is passed to `mint` or `burn`.
    error ZeroInput();

    /// @notice Reverts when a zero address is passed as `minter`, `to`, or `sink`.
    error ZeroAddress();

    /// @notice Reverts when `mint` requests more than the caller's remaining mint cap.
    /// @param minter Caller attempting to mint.
    /// @param requested Amount requested to mint.
    /// @param remaining Remaining mintable allowance for `minter`.
    error MintCapExceeded(address minter, uint256 requested, uint256 remaining);

    /// @notice Reverts when a non-zero credit transfer moves value between two non-sink addresses.
    /// @param from Sender address.
    /// @param to Recipient address.
    error NonSinkTransfer(address from, address to);

    /// @notice Reverts when an OFT bridge send names a recipient other than the sender.
    /// @param sender Caller sending the bridge transfer.
    /// @param recipient Address named as the bridge recipient.
    error OFTRecipientMismatch(address sender, address recipient);

    /// @notice Sets the cumulative mint cap for `minter`.
    /// @dev Setting `newCap <= minted(minter)` immediately seals further minting for `minter`
    ///      without affecting previously minted supply. Callable even while paused so the owner
    ///      can revoke or tighten minter caps during incident response.
    /// @param minter Address granted or adjusted minting capacity (EOA, multisig, or contract).
    /// @param newCap New cumulative mint cap for `minter`.
    function setMintCap(address minter, uint256 newCap) external;

    /// @notice Mints `amount` credit tokens to `to`, consuming `msg.sender`'s cumulative mint cap.
    /// @dev Reverts when paused (`EnforcedPause`), on zero address/amount, or when `amount` exceeds
    ///      `remainingMintCap(msg.sender)`. Minting is allowed while no credit sink is registered,
    ///      so airdrop claims can distribute credit before any product integrates with the token.
    /// @param to Recipient address.
    /// @param amount Credit amount to mint.
    function mint(address to, uint256 amount) external;

    /// @notice Standard self-burn (caller burns own balance).
    /// @dev Burning never decrements any minter's cumulative `minted` counter.
    /// @param amount Credit amount to burn from `msg.sender`'s balance.
    function burn(uint256 amount) external;

    /// @notice Emergency stop: halts all token state changes (transfers, mints, burns, and OFT
    ///         bridging in both directions). Reverts with `EnforcedPause` if already paused.
    function pause() external;

    /// @notice Lifts an existing pause so all token state changes resume. Reverts with
    ///         `ExpectedPause` if not currently paused.
    function unpause() external;

    /// @notice Registers or unregisters a credit sink address.
    /// @dev Owner-only and intentionally NOT gated by pause so the owner can fix sink
    ///      configuration while the token is paused. Adjusts `creditSinkCount` and emits
    ///      `CreditSinkUpdated` only when the sink's flag actually changes; re-setting the
    ///      current flag is a no-op. Minting, burning, and self-recipient OFT bridging work even
    ///      while `creditSinkCount == 0`, but every non-zero transfer between two non-sink
    ///      addresses reverts `NonSinkTransfer`, so credit can only enter or leave a user's
    ///      balance through minting, burning, OFT bridging, or a registered sink.
    /// @param sink Address to enable or disable as a credit sink.
    /// @param enabled True to register the sink, false to unregister it.
    function setCreditSink(address sink, bool enabled) external;

    /// @notice Cumulative mint cap configured for `minter`.
    /// @param minter Minter address to query.
    /// @return Cumulative maximum amount `minter` is authorized to mint.
    function mintCap(address minter) external view returns (uint256);

    /// @notice Monotonic cumulative amount already minted by `minter` via `mint`.
    /// @param minter Minter address to query.
    /// @return Total credit amount minted by `minter`.
    function minted(address minter) external view returns (uint256);

    /// @notice Saturating remaining mintable allowance for `minter`.
    /// @param minter Minter address to query.
    /// @return Remaining amount `minter` can still mint (0 when `mintCap <= minted`).
    function remainingMintCap(address minter) external view returns (uint256);

    /// @notice Whether `sink` is currently registered as a credit sink.
    /// @param sink Address to query.
    /// @return True when the address is a registered credit sink.
    function isCreditSink(address sink) external view returns (bool);

    /// @notice Number of currently registered credit sinks.
    /// @return Count of registered credit sinks (zero during pre-sink airdrop operation).
    function creditSinkCount() external view returns (uint256);

    /// @notice Whether the token is currently paused (all token state changes revert).
    /// @return True when paused.
    function paused() external view returns (bool);
}
