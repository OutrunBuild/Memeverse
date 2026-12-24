// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {MemeverseUniswapHookUpgradeable} from "../../src/swap/MemeverseUniswapHookUpgradeable.sol";
import {IDynamicFeeFacet} from "../../src/swap/interfaces/IDynamicFeeFacet.sol";
import {MemeverseUniswapHookLens} from "../../src/swap/MemeverseUniswapHookLens.sol";
import {FeeMath} from "../../src/swap/libraries/FeeMath.sol";
import {MemeversePoolKeyLib} from "../../src/swap/libraries/MemeversePoolKeyLib.sol";

import {HookStorageHelper} from "../mocks/swap/HookStorageHelper.sol";
import {AtomicSessionAccount} from "../mocks/swap/AccountSessionMocks.sol";
import {ReferralRegistryMock} from "../mocks/referral/ReferralRegistryMock.sol";
import {RealV4SwapIntegrator} from "../swap/helpers/RealV4SwapIntegrator.sol";

/// @title ReferralSwapTestBase
/// @notice Shared fixture and helpers of the referral swap suites (swap settlement, differential, hook
///         referral): the real v4 PoolManager, the real hook, a stub Registry and the common account-session
///         swap plumbing.
/// @dev Every swap runs in an account session of its principal, so the hook attributes it as in production.
///      Each suite sets its own pool up in its own `setUp`, from these fields.
abstract contract ReferralSwapTestBase is Test, HookStorageHelper {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant REFERRER = address(0xCAFE);
    /// @dev A second, equally valid referrer: the hint a principal's existing binding must ignore.
    address internal constant OTHER_REFERRER = address(0xBEEF);
    /// @dev Rebate share the Registry mock answers: 1000 bps out of the 3500 protocol share of the fee.
    uint256 internal constant REBATE_BPS = 1_000;
    /// @dev Discount share the Registry mock answers: 1000 bps out of the 3500 protocol share of the fee.
    uint256 internal constant DISCOUNT_BPS = 1_000;
    /// @dev Bits a measured swap has to keep away from both edges of its tick-bitmap word.
    uint256 internal constant WORD_EDGE_MARGIN = 16;

    IPoolManager internal manager;
    MemeverseUniswapHookUpgradeable internal hook;
    ReferralRegistryMock internal registry;
    RealV4SwapIntegrator internal integrator;
    MemeverseUniswapHookLens internal lens;
    MockERC20 internal token0;
    MockERC20 internal token1;
    PoolKey internal key;
    PoolId internal poolId;
    address internal treasury = address(0xFEE);

    function _poolKey(address currencyA, address currencyB) internal view returns (PoolKey memory) {
        (address currency0, address currency1) = currencyA < currencyB ? (currencyA, currencyB) : (currencyB, currencyA);
        return PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0x800000,
            tickSpacing: 200,
            hooks: IHooks(address(hook))
        });
    }

    /// @dev Path index: 0 = exact-in / fee on input, 1 = exact-in / fee on output,
    ///      2 = exact-out / fee on input, 3 = exact-out / fee on output.
    function _path(uint8 index) internal pure returns (bool exactIn, bool feeOnInput) {
        exactIn = index < 2;
        feeOnInput = index % 2 == 0;
    }

    /// @dev Registers exactly one leg of the zero-for-one swap direction, so the protocol fee lands on
    ///      the wanted side.
    function _configureFeeLeg(bool feeOnInput) internal {
        _configureFeeLegForDirection(feeOnInput, true);
    }

    /// @dev Registers exactly one leg of the swap direction, so the protocol fee lands on the wanted side.
    function _configureFeeLegForDirection(bool feeOnInput, bool zeroForOne) internal {
        Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
        Currency outputCurrency = zeroForOne ? key.currency1 : key.currency0;
        hook.setProtocolFeeCurrency(inputCurrency, feeOnInput);
        hook.setProtocolFeeCurrency(outputCurrency, !feeOnInput);
    }

    /// @dev Makes the launch-fee floor a flat rate, so the chosen rate drives the pool fee.
    function _setFlatLaunchFee(uint256 feeBps) internal {
        hook.setDefaultLaunchFeeConfig(
            IDynamicFeeFacet.LaunchFeeConfig({
                startFeeBps: uint24(feeBps), minFeeBps: uint24(feeBps), decayDurationSeconds: 1
            })
        );
    }

    /// @dev Runs one public swap as `principal`'s session with `principal` as payer and recipient. This
    ///      contract drives its own session; any other principal is a smart account running the integrator
    ///      inside its `executeSession` frame.
    function _swapAs(address principal, SwapParams memory params, bytes memory hookData) internal {
        if (principal == address(this)) {
            hook.beginAccountSession();
            integrator.swap(key, params, address(this), hookData);
            hook.endAccountSession();
            return;
        }
        vm.prank(principal);
        AtomicSessionAccount(principal)
            .executeSession(
                hook, address(integrator), abi.encodeCall(RealV4SwapIntegrator.swap, (key, params, principal, hookData))
            );
    }

    /// @dev Deploys a smart account that can pay the integrator in both pool currencies. The hook only opens
    ///      a session for a caller with code, so a second principal has to be a contract.
    function _newFundedAccount() internal virtual returns (AtomicSessionAccount account) {
        account = new AtomicSessionAccount();
        token0.mint(address(account), 1_000_000 ether);
        token1.mint(address(account), 1_000_000 ether);
        vm.startPrank(address(account));
        token0.approve(address(integrator), type(uint256).max);
        token1.approve(address(integrator), type(uint256).max);
        vm.stopPrank();
    }

    function _poolState() internal view returns (uint128 liquidity, uint160 sqrtPriceX96) {
        liquidity = manager.getLiquidity(poolId);
        (sqrtPriceX96,,,) = manager.getSlot0(poolId);
    }

    /// @dev Asserts the three fields of a principal's referral cache.
    function _assertCache(address principal, address referrer, uint64 firstTradeAt, bool resolved) internal view {
        (address cachedReferrer, uint64 cachedFirstTradeAt, bool isResolved) = hook.referralCacheOf(principal);
        assertEq(cachedReferrer, referrer, "cache referrer");
        assertEq(uint256(cachedFirstTradeAt), uint256(firstTradeAt), "cache trade clock");
        assertEq(isResolved, resolved, "cache resolution");
    }

    /// @dev Unpacks the v4 wrapper around a hook-callback revert.
    function _unwrapHookRevert(bytes memory wrapped)
        internal
        view
        returns (bytes memory innerReason, bytes4 callbackSelector)
    {
        assertEq(bytes4(wrapped), CustomRevert.WrappedError.selector, "hook-callback revert is wrapped");
        bytes memory body = new bytes(wrapped.length - 4);
        for (uint256 i = 0; i < body.length; i++) {
            body[i] = wrapped[i + 4];
        }
        (address target, bytes4 callback, bytes memory reason,) = abi.decode(body, (address, bytes4, bytes, bytes));
        assertEq(target, address(hook), "revert raised by the hook");
        innerReason = reason;
        callbackSelector = callback;
    }

    /// @dev Core input the pool needs to deliver `coreOutputTarget`, replayed word-by-word with v4's own
    ///      swap step toward the full-range endpoint. Independent of the settlement math under test.
    function _coreInputForExactOut(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint256 coreOutputTarget
    ) internal pure returns (uint256 coreInput) {
        uint160 rawLimitX96 = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        return _coreInputForExactOut(liquidity, preSqrtPriceX96, zeroForOne, rawLimitX96, coreOutputTarget);
    }

    /// @dev Core input the pool needs to deliver `coreOutputTarget`, replayed word-by-word with v4's own
    ///      swap step up to `rawLimitX96` (clamped into the full-range endpoints). Independent of the
    ///      settlement math under test.
    function _coreInputForExactOut(
        uint128 liquidity,
        uint160 preSqrtPriceX96,
        bool zeroForOne,
        uint160 rawLimitX96,
        uint256 coreOutputTarget
    ) internal pure returns (uint256 coreInput) {
        uint160 endpoint = TickMath.getSqrtPriceAtTick(
            zeroForOne ? MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK : MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK
        );
        uint160 stopX96 = zeroForOne
            ? (rawLimitX96 > endpoint ? rawLimitX96 : endpoint)
            : (rawLimitX96 < endpoint ? rawLimitX96 : endpoint);
        uint160 sqrtPriceX96 = preSqrtPriceX96;
        int24 tick = TickMath.getTickAtSqrtPrice(preSqrtPriceX96);
        uint256 remaining = coreOutputTarget;

        while (remaining != 0 && sqrtPriceX96 != stopX96) {
            int24 compressed = TickBitmap.compress(tick, MemeversePoolKeyLib.DEFAULT_TICK_SPACING);
            int24 tickNext;
            if (zeroForOne) {
                (, uint8 bitPos) = TickBitmap.position(compressed);
                tickNext = (compressed - int24(uint24(bitPos))) * MemeversePoolKeyLib.DEFAULT_TICK_SPACING;
                if (tickNext < MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK) {
                    tickNext = MemeversePoolKeyLib.FULL_RANGE_LOWER_TICK;
                }
            } else {
                unchecked {
                    ++compressed;
                }
                (, uint8 bitPos) = TickBitmap.position(compressed);
                tickNext =
                    (compressed + int24(uint24(type(uint8).max - bitPos))) * MemeversePoolKeyLib.DEFAULT_TICK_SPACING;
                if (tickNext > MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK) {
                    tickNext = MemeversePoolKeyLib.FULL_RANGE_UPPER_TICK;
                }
            }
            uint160 sqrtPriceNextX96 = TickMath.getSqrtPriceAtTick(tickNext);
            if (sqrtPriceX96 == sqrtPriceNextX96) {
                unchecked {
                    tick = zeroForOne ? tickNext - 1 : tickNext;
                }
                continue;
            }
            uint160 stepTargetX96 = SwapMath.getSqrtPriceTarget(zeroForOne, sqrtPriceNextX96, stopX96);
            uint256 stepIn;
            uint256 stepOut;
            (sqrtPriceX96, stepIn, stepOut,) =
                SwapMath.computeSwapStep(sqrtPriceX96, stepTargetX96, liquidity, int256(remaining), 0);
            coreInput += stepIn;
            remaining -= stepOut;
            if (remaining == 0 || sqrtPriceX96 == stopX96) break;
            unchecked {
                tick = zeroForOne ? tickNext - 1 : tickNext;
            }
        }
    }

    /// @dev Input-side LP fee by its standard formula, written out here.
    function _inputLpFee(uint256 coreInput, uint256 lpFeeBps) internal pure returns (uint256) {
        return FullMath.mulDivRoundingUp(coreInput, FeeMath.BPS_BASE, FeeMath.BPS_BASE - lpFeeBps) - coreInput;
    }

    /// @dev Loud guard in front of every wei-for-wei comparison. The pool core runs one curve step per
    ///      tick-bitmap word and rounds the price at the end of each, so a replay of one curve step equals
    ///      the core only while the price path stays inside one word, away from its edges.
    function _assertSingleWordPathTicks(int24 preTick, int24 postTick, string memory what) internal view {
        int24 tickSpacing = key.tickSpacing;
        (int16 preWord, uint8 preBit) = TickBitmap.position(TickBitmap.compress(preTick, tickSpacing));
        (int16 postWord, uint8 postBit) = TickBitmap.position(TickBitmap.compress(postTick, tickSpacing));
        string memory whereTo = string(
            abi.encodePacked(
                " [",
                what,
                ": pre tick ",
                vm.toString(int256(preTick)),
                " in word ",
                vm.toString(int256(preWord)),
                " at bit ",
                vm.toString(uint256(preBit)),
                " -> post tick ",
                vm.toString(int256(postTick)),
                " in word ",
                vm.toString(int256(postWord)),
                " at bit ",
                vm.toString(uint256(postBit)),
                "]"
            )
        );
        assertEq(preWord, postWord, string(abi.encodePacked("price path left its tick-bitmap word", whereTo)));
        assertTrue(
            preBit >= WORD_EDGE_MARGIN && preBit <= 255 - WORD_EDGE_MARGIN,
            string(abi.encodePacked("pre price too close to a word edge", whereTo))
        );
        assertTrue(
            postBit >= WORD_EDGE_MARGIN && postBit <= 255 - WORD_EDGE_MARGIN,
            string(abi.encodePacked("post price too close to a word edge", whereTo))
        );
    }
}
