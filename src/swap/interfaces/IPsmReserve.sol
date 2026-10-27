// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @title IPsmReserve
/// @notice Minimal integration surface for an external Peg Stability Module (PSM) that redeems its uAsset
///         into a reserve token.
/// @dev This is a deliberate minimal integration surface for the external PSM, intentionally not the full
///      external PSM ABI: only the uAsset binding, the reserve-token binding, and the redeem action the
///      router's reserve-redemption swap entry needs. Integrations that need the full external surface must
///      import the PSM's own interface; this one must stay limited to those three calls.
interface IPsmReserve {
    /// @notice Returns the uAsset the PSM accepts for redemption.
    /// @return The uAsset token address pulled from the redeem caller.
    function uAsset() external view returns (address);

    /// @notice Returns the reserve token the PSM pays out on redemption.
    /// @return The reserve token address delivered to the redeem recipient.
    function reserveToken() external view returns (address);

    /// @notice Redeems `amountIn` uAsset pulled from `msg.sender` and pays the reserve token out to `to`.
    /// @dev The swap router enforces its reserve-output floor on the amount this function RETURNS, so the
    ///      floor's guarantee is only as trustworthy as the caller-selected PSM: a PSM that reports a passing
    ///      amountOut while paying less weakens it. PSM address selection is the integrator's trust decision.
    /// @param to Recipient of the reserve-token payout.
    /// @param amountIn Amount of uAsset to redeem.
    /// @return amountOut Amount of reserve token paid out to `to`.
    function redeem(address to, uint256 amountIn) external returns (uint256 amountOut);
}
