// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {MemeverseSwapRouter} from "../../src/swap/MemeverseSwapRouter.sol";
import {IMemeverseSwapRouter} from "../../src/swap/interfaces/IMemeverseSwapRouter.sol";

contract MemeverseSwapRouterInterfaceTest is Test {
    /// @notice Verifies the simplified swap selector no longer includes a refund-recipient parameter.
    /// @dev This guards the router-surface simplification that always refunds unused budgets back to the caller.
    function testSwapSelector_DropsRefundRecipientParameter() external pure {
        assertEq(
            IMemeverseSwapRouter.swap.selector,
            bytes4(
                keccak256(
                    "swap((address,address,uint24,int24,address),(bool,int256,uint160),address,uint256,uint256,uint256,bytes)"
                )
            )
        );
    }

    /// @notice Verifies the simplified Permit2 swap selector no longer includes a refund-recipient parameter.
    /// @dev Permit2 swaps now share the same caller-refund semantics as regular swaps.
    function testSwapWithPermit2Selector_DropsRefundRecipientParameter() external pure {
        bytes4 oldSelector = bytes4(
            keccak256(
                "swapWithPermit2(((address,uint256),uint256,uint256,(address,uint256),bytes),(address,address,uint24,int24,address),(bool,int256,uint160),address,address,uint256,uint256,uint256,bytes)"
            )
        );
        assertNotEq(IMemeverseSwapRouter.swapWithPermit2.selector, oldSelector);
        assertEq(IMemeverseSwapRouter.swapWithPermit2.selector, MemeverseSwapRouter.swapWithPermit2.selector);
    }

    /// @notice Verifies the detailed add-liquidity selector is pinned on the shared router surface.
    /// @dev Locks the new exact-spend reporting entrypoint without changing the legacy add-liquidity selector.
    function testAddLiquidityDetailedSelector_IsStable() external pure {
        assertEq(
            IMemeverseSwapRouter.addLiquidityDetailed.selector,
            bytes4(keccak256("addLiquidityDetailed(address,address,uint256,uint256,uint256,uint256,address,uint256)"))
        );
        assertEq(IMemeverseSwapRouter.addLiquidityDetailed.selector, MemeverseSwapRouter.addLiquidityDetailed.selector);
    }

    function testQuoteExactAmountsForLiquiditySelector_IsStable() external pure {
        assertEq(
            IMemeverseSwapRouter.quoteExactAmountsForLiquidity.selector,
            bytes4(keccak256("quoteExactAmountsForLiquidity(address,address,uint128)"))
        );
        assertEq(
            IMemeverseSwapRouter.quoteExactAmountsForLiquidity.selector,
            MemeverseSwapRouter.quoteExactAmountsForLiquidity.selector
        );
    }
}
