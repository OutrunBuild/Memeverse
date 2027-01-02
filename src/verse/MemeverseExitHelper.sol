// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {OutrunSafeERC20} from "../common/token/OutrunSafeERC20.sol";
import {IPOLSplitter} from "../polend/interfaces/IPOLSplitter.sol";
import {IMemeverseSwapRouter} from "../swap/interfaces/IMemeverseSwapRouter.sol";
import {IMemeverseUniswapHook} from "../swap/interfaces/IMemeverseUniswapHook.sol";
import {MemeversePoolKeyLib} from "../swap/libraries/MemeversePoolKeyLib.sol";
import {SafeCast} from "../swap/libraries/SafeCast.sol";
import {IMemeverseLauncher} from "./interfaces/IMemeverseLauncher.sol";
import {IMemeverseExitHelper} from "./interfaces/IMemeverseExitHelper.sol";

/// @title MemeverseExitHelper
/// @notice Stateless periphery helper for the one-call post-unlock exit unwind.
/// @dev Non-upgradeable, storage-free except for the immutable launcher reference. The caller-context
///      claims stay with the user (launcher keys them by `msg.sender`); this helper pulls the user's
///      auxiliary-pool LP shares, PT and POL, removes the three auxiliary pools, redeems the exact PT
///      and POL balances it received plus pool proceeds, checks the caller's end-to-end minimums, and
///      forwards the resulting uAsset and memecoin to the caller.
contract MemeverseExitHelper is IMemeverseExitHelper, ReentrancyGuardTransient {
    using OutrunSafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;

    IMemeverseLauncher public immutable LAUNCHER;

    /// @param launcher_ The Memeverse launcher facade that exposes verse and contract configuration.
    constructor(IMemeverseLauncher launcher_) {
        if (address(launcher_) == address(0)) revert ZeroInput();
        LAUNCHER = launcher_;
    }

    /// @inheritdoc IMemeverseExitHelper
    function exitProtection(uint256 verseId, ExitAmounts calldata amounts, ExitLimits calldata limits)
        external
        override
        nonReentrant
        returns (uint256 uAssetOut, uint256 memecoinOut)
    {
        // Caller-chosen wall-clock deadline, mirroring the router's ExpiredPastDeadline rule.
        // forge-lint: disable-next-line(block-timestamp)
        if (limits.deadline < block.timestamp) revert DeadlineExpired();
        if (
            amounts.polUAssetLp == 0 && amounts.ptUAssetLp == 0 && amounts.ptPolLp == 0 && amounts.pt == 0
                && amounts.pol == 0
        ) revert EmptyExit();

        IMemeverseLauncher.Memeverse memory verse = LAUNCHER.getMemeverseByVerseId(verseId);
        if (verse.currentStage != IMemeverseLauncher.Stage.Unlocked) revert NotUnlocked();

        IMemeverseLauncher.LauncherContracts memory contracts = LAUNCHER.getLauncherContracts();
        address swapRouter = contracts.memeverseSwapRouter;
        address polSplitter = contracts.polSplitter;
        address hook = contracts.memeverseUniswapHook;

        address pt = IPOLSplitter(polSplitter).getPT(verseId);

        // Baselines exclude any pre-existing stray balances the helper may hold: only the deltas
        // produced by this call are redeemed, checked against the limits, and forwarded.
        uint256 ptBefore = IERC20(pt).balanceOf(address(this));
        uint256 polBefore = IERC20(verse.pol).balanceOf(address(this));
        uint256 uAssetBefore = IERC20(verse.uAsset).balanceOf(address(this));
        uint256 memecoinBefore = IERC20(verse.memecoin).balanceOf(address(this));

        address polUAssetLp = _liquidityToken(verse.pol, verse.uAsset, hook);
        address ptUAssetLp = _liquidityToken(pt, verse.uAsset, hook);
        address ptPolLp = _liquidityToken(pt, verse.pol, hook);

        _pull(msg.sender, polUAssetLp, amounts.polUAssetLp);
        _pull(msg.sender, ptUAssetLp, amounts.ptUAssetLp);
        _pull(msg.sender, ptPolLp, amounts.ptPolLp);
        _pull(msg.sender, pt, amounts.pt);
        _pull(msg.sender, verse.pol, amounts.pol);

        _removeLiquidity(swapRouter, polUAssetLp, verse.pol, verse.uAsset, amounts.polUAssetLp, limits.deadline);
        _removeLiquidity(swapRouter, ptUAssetLp, pt, verse.uAsset, amounts.ptUAssetLp, limits.deadline);
        _removeLiquidity(swapRouter, ptPolLp, pt, verse.pol, amounts.ptPolLp, limits.deadline);

        // Redeem every PT and POL acquired in this call (pulled leg plus auxiliary-pool proceeds).
        uint256 ptToRedeem = IERC20(pt).balanceOf(address(this)) - ptBefore;
        if (ptToRedeem > 0) {
            if (IPOLSplitter(polSplitter).previewPTToUAsset(verseId, ptToRedeem) > 0) {
                // The redeemed uAsset is measured by the balance delta below, not by the return value.
                // forge-lint: disable-next-line(unused-return)
                IPOLSplitter(polSplitter).redeemPT(verseId, ptToRedeem, address(this));
            } else {
                // Dust PT that floors to zero uAsset would revert in redeemPT; return it instead
                // of failing the whole atomic exit.
                IERC20(pt).safeTransfer(msg.sender, ptToRedeem);
            }
        }

        uint256 polToRedeem = IERC20(verse.pol).balanceOf(address(this)) - polBefore;
        if (polToRedeem > 0) {
            // The launcher proxy burns the helper's POL through MemePol.burn(account, amount),
            // which spends the holder's allowance, so the helper must approve it per call.
            SafeERC20.forceApprove(IERC20(verse.pol), address(LAUNCHER), polToRedeem);
            // The end-to-end minimums below cover the whole exit; zero per-leg minimums are safe
            // because the whole unwind executes atomically at one pool price inside this call.
            // forge-lint: disable-next-line(unused-return)
            LAUNCHER.redeemMemecoinLiquidity(verseId, polToRedeem, true, 0, 0, limits.deadline);
            SafeERC20.forceApprove(IERC20(verse.pol), address(LAUNCHER), 0);
        }

        uAssetOut = IERC20(verse.uAsset).balanceOf(address(this)) - uAssetBefore;
        memecoinOut = IERC20(verse.memecoin).balanceOf(address(this)) - memecoinBefore;
        if (uAssetOut < limits.minUAssetOut || memecoinOut < limits.minMemecoinOut) revert InsufficientOutput();

        if (uAssetOut > 0) IERC20(verse.uAsset).safeTransfer(msg.sender, uAssetOut);
        if (memecoinOut > 0) IERC20(verse.memecoin).safeTransfer(msg.sender, memecoinOut);

        // Guarded by nonReentrant; the event reports only the final forwarded deltas.
        // forge-lint: disable-next-line(reentrancy-events)
        emit ProtectionExit(verseId, msg.sender, uAssetOut, memecoinOut);
    }

    /// @dev Resolves the LP token address for the canonical hook pool of `tokenA`/`tokenB`.
    function _liquidityToken(address tokenA, address tokenB, address hook) internal view returns (address) {
        return
            IMemeverseUniswapHook(hook).liquidityTokenOf(MemeversePoolKeyLib.hookPoolKey(tokenA, tokenB, hook).toId());
    }

    /// @dev Pulls `amount` of `token` from `from` into the helper; a zero amount is a no-op.
    function _pull(address from, address token, uint256 amount) internal {
        if (amount == 0) return;
        IERC20(token).safeTransferFrom(from, address(this), amount);
    }

    /// @dev Removes `liquidity` from the `tokenA`/`tokenB` pool through the router with end-to-end
    ///      slippage checked by the caller of this helper; proceeds land in the helper.
    function _removeLiquidity(
        address swapRouter,
        address lpToken,
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 deadline
    ) internal {
        if (liquidity == 0) return;
        SafeERC20.forceApprove(IERC20(lpToken), swapRouter, liquidity);
        Currency currency0 = Currency.wrap(tokenA);
        Currency currency1 = Currency.wrap(tokenB);
        uint128 lpAmount = liquidity.toUint128();
        // Outputs are measured by helper balance deltas and checked end-to-end by the caller.
        // forge-lint: disable-next-line(unused-return)
        IMemeverseSwapRouter(swapRouter).removeLiquidity(currency0, currency1, lpAmount, 0, 0, address(this), deadline);
    }
}
