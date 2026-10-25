// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {IMemeverseUniswapHook} from "../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {RealisticSwapIntegrationBase} from "./helpers/RealisticSwapManagerHarness.sol";
import {MockPermit2ForRouterTest} from "../mocks/swap/Permit2Mocks.sol";

/// @title MemeverseUniswapHookDrainedPoolSettlementTest
/// @notice Covers the settlement path against a fully drained pool.
/// @dev `MemeverseUniswapHookDrainedPool.t.sol` covers the *quote* path only. Settlement is a different
///      entry (`executePreorderSettlement` -> `SettlementFacet`, launcher-gated) with its own
///      active-liquidity guard at `SettlementFacet.sol:330`: when the LP fee is non-zero but the effective
///      supply is zero, accruing per-share fee growth would divide by zero, so the call must revert with
///      `NoActiveLiquidityShares` instead of silently dropping the LP fee.
///
///      The integration base already binds the hook's launcher to this test contract, so the launcher-only
///      gate is satisfied and the drained-pool guard is the only thing left to trip.
contract MemeverseUniswapHookDrainedPoolSettlementTest is RealisticSwapIntegrationBase {
    using StateLibrary for IPoolManager;

    function setUp() public {
        _setUpIntegration(IPermit2(address(new MockPermit2ForRouterTest())));
    }

    /// @dev Removes all LP liquidity so both `poolManager.getLiquidity(poolId)` and `cachedLpTotalSupply`
    ///      reach zero. Asserting both keeps a future setup change from silently masking the guard.
    function _drainPool() internal {
        (address liquidityToken,,) = hook.poolInfo(poolId);
        uint256 lpBalance = IERC20(liquidityToken).balanceOf(address(this));
        assertGt(lpBalance, 0, "setup: LP balance present before drain");

        hook.removeLiquidityCore(
            IMemeverseUniswapHook.RemoveLiquidityCoreParams({
                currency0: key.currency0,
                currency1: key.currency1,
                liquidity: uint128(lpBalance),
                recipient: address(this)
            })
        );

        assertEq(IPoolManager(address(manager)).getLiquidity(poolId), 0, "drained: pool liquidity is zero");
        assertEq(hook.cachedLpTotalSupply(poolId), 0, "drained: cached LP supply is zero");
    }

    /// @notice Settling a swap into a drained pool reverts instead of accruing LP fees against zero supply.
    /// @dev The 100 bps settlement fee always yields a non-zero LP slice for a non-zero gross input, so the
    ///      guard is reached on every drained-pool settlement attempt. Without it, `_accrueLpFee` would divide
    ///      by the zero effective supply.
    function test_RevertWhen_ExecutePreorderSettlementOnDrainedPool() external {
        _matureLaunchWindow();
        _drainPool();

        // Fund the launcher (this test contract) so the fee pull is not what fails.
        token0.mint(address(this), 100 ether);
        token0.approve(address(hook), type(uint256).max);

        IMemeverseUniswapHook.PreorderSettlementParams memory params = IMemeverseUniswapHook.PreorderSettlementParams({
            key: key,
            params: SwapParams({
                zeroForOne: true, amountSpecified: -int256(10 ether), sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            recipient: address(this)
        });

        vm.expectRevert(IMemeverseUniswapHook.NoActiveLiquidityShares.selector);
        hook.executePreorderSettlement(params);
    }

    /// @notice Control group: the same settlement call on the same pool succeeds while liquidity exists.
    /// @dev Proves the revert above is caused by the drained state and not by an unrelated settlement
    ///      precondition (launcher gate, hook-address check, or fee configuration). Amount assertions are
    ///      included because "did not revert" alone would pass even if the settlement completed without
    ///      moving any value.
    function test_ExecutePreorderSettlement_SucceedsWhileLiquidityExists() external {
        _matureLaunchWindow();

        token0.mint(address(this), 100 ether);
        token0.approve(address(hook), type(uint256).max);

        uint256 recipient1Before = token1.balanceOf(address(this));
        uint256 treasury0Before = token0.balanceOf(treasury);

        IMemeverseUniswapHook.PreorderSettlementParams memory params = IMemeverseUniswapHook.PreorderSettlementParams({
            key: key,
            params: SwapParams({
                zeroForOne: true, amountSpecified: -int256(10 ether), sqrtPriceLimitX96: _validExecutionPriceLimit(true)
            }),
            recipient: address(this)
        });

        hook.executePreorderSettlement(params);

        // Settlement is a hook self-call, so the manager skips hook callbacks and the pool delta is realized
        // as tokens: the recipient must receive output and the treasury must collect the protocol slice.
        assertGt(token1.balanceOf(address(this)), recipient1Before, "recipient received settlement output");
        assertGt(token0.balanceOf(treasury), treasury0Before, "treasury collected the protocol fee");
    }
}
