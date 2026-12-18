// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {OrdinarySwapMath} from "../../src/swap/libraries/OrdinarySwapMath.sol";

/// @notice Symbolic properties for the ordinary swap execution target rules.
contract OrdinarySwapMathFormal is Test {
    /// @notice A referral discount reduces the pool target only for an exact-output swap whose protocol fee is on
    ///         the output leg; every other path executes its undiscounted target.
    function check_PoolExecutionTargetDiscountPlacement(uint128 coreInput, uint128 coreOutput, uint128 discount)
        external
        pure
    {
        vm.assume(discount <= coreOutput);

        OrdinarySwapMath.SettlementPlan memory plan = OrdinarySwapMath.SettlementPlan({
            coreInputTarget: coreInput,
            coreOutputTarget: coreOutput,
            knownLpInputFee: 0,
            knownProtocolInputFee: 0,
            discount: discount
        });

        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(1), false, plan),
            uint256(coreOutput) - uint256(discount),
            "exact-output output-fee target must subtract the discount"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(int256(1), true, plan),
            uint256(coreOutput),
            "exact-output input-fee target must stay undiscounted"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(-int256(1), true, plan),
            uint256(coreInput),
            "exact-input input-fee target must stay undiscounted"
        );
        assertEq(
            OrdinarySwapMath.poolExecutionTarget(-int256(1), false, plan),
            uint256(coreInput),
            "exact-input output-fee target must stay undiscounted"
        );
    }
}
