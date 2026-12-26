// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @title IGenesisCredit
/// @notice Interface for the GenesisCredit ERC-20 / LayerZero OFT credit token with per-minter caps.
/// @dev GenesisCredit is minted on demand by authorized minters up to each minter's monotonic
///      cumulative cap, can be self-burned by holders, and bridges across chains via LayerZero OFT
///      without consuming mint caps.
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

    /// @notice Reverts when a zero amount is passed to `mint` or `burn`.
    error ZeroInput();

    /// @notice Reverts when a zero address is passed as `minter` or `to`.
    error ZeroAddress();

    /// @notice Reverts when `mint` requests more than the caller's remaining mint cap.
    /// @param minter Caller attempting to mint.
    /// @param requested Amount requested to mint.
    /// @param remaining Remaining mintable allowance for `minter`.
    error MintCapExceeded(address minter, uint256 requested, uint256 remaining);

    /// @notice Sets the cumulative mint cap for `minter`.
    /// @dev Setting `newCap <= minted(minter)` immediately seals further minting for `minter`
    ///      without affecting previously minted supply. Callable even while paused so the owner
    ///      can revoke or tighten minter caps during incident response.
    /// @param minter Address granted or adjusted minting capacity (EOA, multisig, or contract).
    /// @param newCap New cumulative mint cap for `minter`.
    function setMintCap(address minter, uint256 newCap) external;

    /// @notice Mints `amount` credit tokens to `to`, consuming `msg.sender`'s cumulative mint cap.
    /// @dev Reverts when paused (`EnforcedPause`), on zero address/amount, or when `amount`
    ///      exceeds `remainingMintCap(msg.sender)`.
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

    /// @notice Whether the token is currently paused (all token state changes revert).
    /// @return True when paused.
    function paused() external view returns (bool);
}
