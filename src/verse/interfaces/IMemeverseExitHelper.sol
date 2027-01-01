// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @title IMemeverseExitHelper
/// @notice Stateless periphery helper that completes the Unlocked-phase full exit in one call.
/// @dev The caller-context claims (`claimNormalYT`, `claimNormalFees`, `redeemAuxiliaryLiquidity`,
///      `redeemYT`) still run from the user's own account, because the launcher keys them by
///      `msg.sender`. This helper covers the remaining unwind: it pulls the user's auxiliary-pool
///      LP shares, PT and POL, removes the three auxiliary-pool positions, redeems all PT and POL
///      against the verse, enforces the caller's end-to-end minimum outputs, and forwards the
///      resulting uAsset and memecoin to the caller.
interface IMemeverseExitHelper {
    /// @notice Token amounts the caller hands to the helper for the exit.
    struct ExitAmounts {
        uint256 polUAssetLp;
        uint256 ptUAssetLp;
        uint256 ptPolLp;
        uint256 pt;
        uint256 pol;
    }

    /// @notice End-to-end protection limits applied to the whole exit.
    struct ExitLimits {
        uint256 minUAssetOut;
        uint256 minMemecoinOut;
        uint256 deadline;
    }

    /// @notice Emitted after a completed exit.
    /// @param verseId The memeverse id.
    /// @param account The caller who received the underlying assets.
    /// @param uAssetOut The uAsset amount forwarded to the caller.
    /// @param memecoinOut The memecoin amount forwarded to the caller.
    event ProtectionExit(uint256 indexed verseId, address indexed account, uint256 uAssetOut, uint256 memecoinOut);

    /// @dev Reverted when the zero address is passed to the constructor.
    error ZeroInput();

    /// @dev Reverted when every amount in `ExitAmounts` is zero.
    error EmptyExit();

    /// @dev Reverted when the verse is not in the `Unlocked` stage.
    error NotUnlocked();

    /// @dev Reverted when `deadline` has already passed.
    error DeadlineExpired();

    /// @dev Reverted when the total uAsset or memecoin output is below the caller's minimum.
    error InsufficientOutput();

    /// @notice Runs the full post-claim exit unwind in one transaction.
    /// @dev The caller must have approved this contract for every non-zero amount in `amounts` before
    ///      calling. All intermediate proceeds stay inside the helper until the final end-to-end
    ///      minimum check, then the total uAsset and memecoin deltas are forwarded to `msg.sender`.
    ///      Pre-existing balances held by the helper are neither spent nor swept.
    /// @param verseId The memeverse id.
    /// @param amounts Auxiliary-pool LP shares, PT and POL to unwind.
    /// @param limits End-to-end minimum outputs and deadline.
    /// @return uAssetOut The uAsset amount forwarded to the caller.
    /// @return memecoinOut The memecoin amount forwarded to the caller.
    function exitProtection(uint256 verseId, ExitAmounts calldata amounts, ExitLimits calldata limits)
        external
        returns (uint256 uAssetOut, uint256 memecoinOut);
}
