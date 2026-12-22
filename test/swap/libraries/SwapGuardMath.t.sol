// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {SwapGuardMath} from "../../../src/swap/libraries/SwapGuardMath.sol";
import {IMemeverseUniswapHook} from "../../../src/swap/interfaces/IMemeverseUniswapHook.sol";

/// @notice Harness exposing the library's internal helpers so a Solidity test can call them.
contract SwapGuardMathHarness {
    function exposed_revertIfPublicSwapBlocked(uint40 resumeTime) external view {
        SwapGuardMath.revertIfPublicSwapBlocked(resumeTime);
    }

    function exposed_revertIfOrphanedLiquidity(uint128 liquidity) external pure {
        SwapGuardMath.revertIfOrphanedLiquidity(liquidity);
    }

    function exposed_revertIfNativeCurrencyUnsupported(Currency currency0, Currency currency1) external pure {
        SwapGuardMath.revertIfNativeCurrencyUnsupported(currency0, currency1);
    }

    function exposed_revertIfReferralAmountsExceedProtocolFee(uint256 rebate, uint256 discount, uint256 protocolFee)
        external
        pure
    {
        SwapGuardMath.revertIfReferralAmountsExceedProtocolFee(rebate, discount, protocolFee);
    }
}

/// @notice Focused tests for the shared public-swap revert gates.
contract SwapGuardMathTest is Test {
    SwapGuardMathHarness internal harness = new SwapGuardMathHarness();

    // -----------------------------------------------------------------
    // revertIfPublicSwapBlocked
    // -----------------------------------------------------------------

    /// @notice resumeTime==0 means "never paused" — must not revert.
    function testPublicSwapBlock_NeverPaused_DoesNotRevert() external {
        harness.exposed_revertIfPublicSwapBlocked(0);
    }

    /// @notice resumeTime in the future is "still paused" — must revert.
    function testPublicSwapBlock_ResumeTimeInFuture_Reverts() external {
        uint40 future = uint40(block.timestamp) + 600;
        vm.expectRevert(SwapGuardMath.PublicSwapDisabled.selector);
        harness.exposed_revertIfPublicSwapBlocked(future);
    }

    /// @notice resumeTime in the past is "already resumed" — must not revert.
    function testPublicSwapBlock_ResumeTimeInPast_DoesNotRevert() external {
        // Foundry's default block.timestamp is 0, so warp forward before computing a past resume time.
        vm.warp(1_700_000_000);
        uint40 past = uint40(block.timestamp) - 600;
        harness.exposed_revertIfPublicSwapBlocked(past);
    }

    /// @notice At exactly resumeTime the gate is open (block.timestamp < resumeTime is false).
    function testPublicSwapBlock_AtResumeTime_DoesNotRevert() external {
        // Foundry's default block.timestamp is 0; warp forward first so nowTs != 0 and the gate's
        // `resumeTime != 0` early-return cannot hide the block.timestamp == resumeTime boundary.
        vm.warp(1_700_000_000);
        uint40 nowTs = uint40(block.timestamp);
        harness.exposed_revertIfPublicSwapBlocked(nowTs);
    }

    // -----------------------------------------------------------------
    // revertIfOrphanedLiquidity
    // -----------------------------------------------------------------
    // Every call site checks `cachedLpTotalSupply` and returns early when `cached != 0` before calling this
    // helper. Integration tests cover that caller precheck; these unit tests cover the helper's two branches:
    // liquidity==0 (drained pool, do not revert) and liquidity>0 (orphaned pool, revert).

    /// @notice No v4 liquidity — fully drained pool — must not revert (quote path returns 0).
    function testNoActiveShares_NoLiquidity_DoesNotRevert() external {
        harness.exposed_revertIfOrphanedLiquidity(0);
    }

    /// @notice Live v4 liquidity but the caller already passed the cached-supply precheck — orphaned pool, must revert.
    function testNoActiveShares_OnlyV4Liquidity_Reverts() external {
        vm.expectRevert(SwapGuardMath.NoActiveLiquidityShares.selector);
        harness.exposed_revertIfOrphanedLiquidity(5_000 ether);
    }

    // -----------------------------------------------------------------
    // revertIfNativeCurrencyUnsupported
    // -----------------------------------------------------------------

    /// @notice Both pool sides are ERC20 (non-zero) — gate passes, no revert.
    function testNativeCurrency_BothErc20_DoesNotRevert() external {
        harness.exposed_revertIfNativeCurrencyUnsupported(Currency.wrap(address(0x1)), Currency.wrap(address(0x2)));
    }

    /// @notice currency0 being native (zero-address) must trip the gate.
    function testNativeCurrency_Currency0Native_Reverts() external {
        vm.expectRevert(SwapGuardMath.NativeCurrencyUnsupported.selector);
        harness.exposed_revertIfNativeCurrencyUnsupported(Currency.wrap(address(0)), Currency.wrap(address(0x2)));
    }

    /// @notice currency1 being native (zero-address) must trip the gate.
    function testNativeCurrency_Currency1Native_Reverts() external {
        vm.expectRevert(SwapGuardMath.NativeCurrencyUnsupported.selector);
        harness.exposed_revertIfNativeCurrencyUnsupported(Currency.wrap(address(0x1)), Currency.wrap(address(0)));
    }

    // -----------------------------------------------------------------
    // revertIfReferralAmountsExceedProtocolFee
    // -----------------------------------------------------------------
    // The helper enforces `rebate + discount <= protocolFee`. These tests cover each branch of the two
    // comparisons plus the overflow-adjacent max-uint256 inputs.

    /// @notice Exact conservation boundary `rebate + discount == protocolFee` must not revert.
    function testReferralAmounts_ExactConservationBoundary_DoesNotRevert() external {
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(400, 600, 1000);
    }

    /// @notice Zero rebate and zero discount never exceed any protocol fee and must not revert.
    function testReferralAmounts_ZeroAmounts_DoesNotRevert() external {
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(0, 0, 1000);
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(0, 0, 0);
    }

    /// @notice Rebate larger than the protocol fee must trip the first comparison.
    function testReferralAmounts_RebateExceedsProtocolFee_Reverts() external {
        vm.expectRevert(SwapGuardMath.ReferralAmountExceedsProtocolFee.selector);
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(1001, 0, 1000);
    }

    /// @notice Rebate within fee but discount exceeding the remaining fee must trip the second comparison.
    function testReferralAmounts_DiscountExceedsRemainingProtocolFee_Reverts() external {
        vm.expectRevert(SwapGuardMath.ReferralAmountExceedsProtocolFee.selector);
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(600, 401, 1000);
    }

    /// @notice Max-uint256 rebate and discount must revert with the custom error, never a 0x11 overflow Panic.
    function testReferralAmounts_MaxUintInputs_RevertsWithCustomErrorNotPanic() external {
        vm.expectRevert(SwapGuardMath.ReferralAmountExceedsProtocolFee.selector);
        harness.exposed_revertIfReferralAmountsExceedProtocolFee(type(uint256).max, type(uint256).max, 1000);
    }

    // -----------------------------------------------------------------
    // Selector consistency — library and interface definitions MUST have identical 4-byte selectors so
    // callers, tests, and indexers observe the same revert identifiers.
    // -----------------------------------------------------------------

    /// @notice PublicSwapDisabled has the same stable 4-byte selector in the library and interface.
    function testSelector_PublicSwapDisabled_UnchangedAcrossDefinitions() external pure {
        bytes4 libSelector = SwapGuardMath.PublicSwapDisabled.selector;
        bytes4 ifaceSelector = IMemeverseUniswapHook.PublicSwapDisabled.selector;
        assertEq(libSelector, ifaceSelector, "PublicSwapDisabled selector must match interface definition");
        // Literal pin guards against symmetric drift: if both definitions gain the same parameter,
        // lib==iface still holds while off-chain consumers decoding the selector would break.
        assertEq(libSelector, bytes4(0xa6700c86), "PublicSwapDisabled selector must stay 0xa6700c86");
    }

    /// @notice NoActiveLiquidityShares has the same stable 4-byte selector in the library and interface.
    function testSelector_NoActiveLiquidityShares_UnchangedAcrossDefinitions() external pure {
        bytes4 libSelector = SwapGuardMath.NoActiveLiquidityShares.selector;
        bytes4 ifaceSelector = IMemeverseUniswapHook.NoActiveLiquidityShares.selector;
        assertEq(libSelector, ifaceSelector, "NoActiveLiquidityShares selector must match interface definition");
        // Literal pin against symmetric drift (see testSelector_PublicSwapDisabled_* for rationale).
        assertEq(libSelector, bytes4(0xc0eac340), "NoActiveLiquidityShares selector must stay 0xc0eac340");
    }

    /// @notice NativeCurrencyUnsupported has the same stable 4-byte selector in the library and interface.
    function testSelector_NativeCurrencyUnsupported_UnchangedAcrossDefinitions() external pure {
        bytes4 libSelector = SwapGuardMath.NativeCurrencyUnsupported.selector;
        bytes4 ifaceSelector = IMemeverseUniswapHook.NativeCurrencyUnsupported.selector;
        assertEq(libSelector, ifaceSelector, "NativeCurrencyUnsupported selector must match interface definition");
        // Literal pin against symmetric drift (see testSelector_PublicSwapDisabled_* for rationale).
        assertEq(libSelector, bytes4(0x708b8d6a), "NativeCurrencyUnsupported selector must stay 0x708b8d6a");
    }

    /// @notice ReferralAmountExceedsProtocolFee has the same stable 4-byte selector in the library and interface.
    function testSelector_ReferralAmountExceedsProtocolFee_UnchangedAcrossDefinitions() external pure {
        bytes4 libSelector = SwapGuardMath.ReferralAmountExceedsProtocolFee.selector;
        bytes4 ifaceSelector = IMemeverseUniswapHook.ReferralAmountExceedsProtocolFee.selector;
        assertEq(
            libSelector, ifaceSelector, "ReferralAmountExceedsProtocolFee selector must match interface definition"
        );
        // Literal pin against symmetric drift (see testSelector_PublicSwapDisabled_* for rationale).
        assertEq(libSelector, bytes4(0xb5b02e23), "ReferralAmountExceedsProtocolFee selector must stay 0xb5b02e23");
    }
}
