// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import {IMemeverseUniswapHook} from "../../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseSwapRouter} from "../../../src/swap/interfaces/IMemeverseSwapRouter.sol";

/// Live-state probe for the exact-in reserve leg against the deployed BSC Testnet stack.
contract PsmReserveForkTest is Test {
    address internal constant ROUTER = 0x416315158C6779DCbAFc14869FF55921D30DE7fa;
    address internal constant PSM = 0xa2E795029E6dFF01d106FDa30fd2096c24714353;
    address internal constant USDC = 0xd6d4d629d1AAe5ac82Bd614199E625A23CAc681D;
    address internal constant UUSD = 0x1D8A1DD4622b63F3A4b28556C4f0d100c6899134;
    address internal constant OSMK = 0xb5D4E6Ff5195B1A6Aa10774FeeFaee8a7926aa28;
    address internal constant HOOK = 0x56eDfD9077f78aaEc23B9BcF6883E718B9f428cc;

    function test_SellMemecoinToReserve() public {
        if (bytes(vm.envOr("BSC_TESTNET_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork("bsc_testnet");

        address trader = makeAddr("trader");
        uint256 amountIn = 100e18;
        deal(OSMK, trader, amountIn);
        vm.prank(trader);
        IERC20(OSMK).approve(ROUTER, amountIn);

        // The hook only accepts a session principal with code — an EIP-7702-delegated EOA or a
        // deployed account. Give the test trader a minimal delegation stub so the begin/end
        // session window behaves exactly as it does for a real Kernel account.
        vm.etch(trader, hex"ef0100000000000000000000000000000000000000000f");

        uint256 usdcBefore = IERC20(USDC).balanceOf(trader);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(UUSD),
            currency1: Currency.wrap(OSMK),
            fee: 8388608,
            tickSpacing: 200,
            hooks: IHooks(HOOK)
        });

        // The hook gates every swap on an active account session keyed by the caller.
        vm.startPrank(trader);
        IMemeverseUniswapHook(HOOK).beginAccountSession();
        uint256 out = IMemeverseSwapRouter(ROUTER)
            .swapExactInToReserve(key, amountIn, 1, PSM, USDC, 1, trader, block.timestamp + 1000, "");
        IMemeverseUniswapHook(HOOK).endAccountSession();
        vm.stopPrank();

        emit log_named_uint("reserveOut", out);
        emit log_named_uint("usdc delta", IERC20(USDC).balanceOf(trader) - usdcBefore);
        emit log_named_uint("router uAsset dust", IERC20(UUSD).balanceOf(ROUTER));

        assertGt(out, 0, "reserve output must be positive");
        assertEq(IERC20(USDC).balanceOf(trader) - usdcBefore, out, "payout must equal returned amount");
        assertEq(IERC20(UUSD).balanceOf(ROUTER), 0, "router must hold no residual uAsset");
    }
}
