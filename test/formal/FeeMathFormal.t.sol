// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";

import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";

/// @notice Symbolic properties for `FeeMath` pure primitives.
/// @dev Run with Halmos. Each property quantifies over symbolic inputs; `vm.assume` records the
///      production domain where a primitive is only meaningful for a subset of uint256.
contract FeeMathFormal is Test {
    /// @notice The LP and protocol shares always sum to the total fee rate and never exceed it.
    function check_ProtocolFeeSplitConservesTotalFee(uint256 feeBps) external pure {
        vm.assume(feeBps <= FeeMath.BPS_BASE);

        uint256 protocolFeeBps_ = FeeMath.protocolFeeBps(feeBps);
        (uint256 lpFeeBps_, uint256 splitProtocolFeeBps_) = FeeMath.splitFeeBps(feeBps);

        assertEq(splitProtocolFeeBps_, protocolFeeBps_, "split protocol fee differs from protocolFeeBps");
        assertEq(lpFeeBps_ + protocolFeeBps_, feeBps, "split parts must sum to the total fee");
        assertLe(lpFeeBps_, feeBps, "LP share exceeds total fee");
        assertLe(protocolFeeBps_, feeBps, "protocol share exceeds total fee");
    }

    /// @notice Zero amount or a zero rate always produces a zero fee.
    function check_FeeOnAmountZeroOperands(uint256 value) external pure {
        assertEq(FeeMath.feeOnAmount(0, value), 0, "zero amount must charge zero");
        assertEq(FeeMath.feeOnAmount(value, 0), 0, "zero rate must charge zero");
    }

    /// @notice Equal per-share and offset values crystallize zero claimable fees for every balance.
    function check_ClaimableFeeZeroWithoutGrowth(uint256 balance, uint256 feePerShare) external pure {
        assertEq(FeeMath.claimableFee(balance, feePerShare, feePerShare), 0, "zero growth must crystallize zero");
    }

    /// @notice A zero balance always crystallizes zero claimable fees when growth is non-negative.
    function check_ClaimableFeeZeroBalance(uint256 feePerShare, uint256 feeOffset) external pure {
        vm.assume(feePerShare >= feeOffset);

        assertEq(FeeMath.claimableFee(0, feePerShare, feeOffset), 0, "zero balance must crystallize zero");
    }
}
