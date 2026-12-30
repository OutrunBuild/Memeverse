// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {IMemeverseUniswapHook} from "../../../src/swap/interfaces/IMemeverseUniswapHook.sol";
import {IMemeverseSwapRouter} from "../../../src/swap/interfaces/IMemeverseSwapRouter.sol";

/// Buy direction against the deployed BSC Testnet stack: reserve -> PSM mint -> exact-in swap.
/// Mirrors the DApp batch leg for leg (approve reserve, mint, approve uAsset, swap).
contract PsmReserveBuyForkTest is Test {
    address internal constant ROUTER = 0x416315158C6779DCbAFc14869FF55921D30DE7fa;
    address internal constant PSM = 0xa2E795029E6dFF01d106FDa30fd2096c24714353;
    address internal constant USDC = 0xd6d4d629d1AAe5ac82Bd614199E625A23CAc681D;
    address internal constant UUSD = 0x1D8A1DD4622b63F3A4b28556C4f0d100c6899134;
    address internal constant OSMK = 0xb5D4E6Ff5195B1A6Aa10774FeeFaee8a7926aa28;
    address internal constant HOOK = 0x56eDfD9077f78aaEc23B9BcF6883E718B9f428cc;

    function test_BuyMemecoinWithReserve() public {
        if (bytes(vm.envOr("BSC_TESTNET_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork("bsc_testnet");

        address trader = makeAddr("trader");
        // Code-presence stub for the hook's session check only; not a realistic EIP-7702 delegation — the etched bytes are never executed.
        vm.etch(trader, hex"ef0100000000000000000000000000000000000000000f");
        uint256 usdcIn = 10e6; // 10 USDC at 6 decimals
        deal(USDC, trader, usdcIn);

        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(UUSD),
            currency1: Currency.wrap(OSMK),
            fee: 8388608,
            tickSpacing: 200,
            hooks: IHooks(HOOK)
        });

        vm.startPrank(trader);
        // 1) fund the mint, 2) mint uAsset, 3) approve the swap leg, 4) swap inside the session.
        IERC20(USDC).approve(PSM, usdcIn);
        (bool ok,) = PSM.call(abi.encodeWithSignature("mint(address,uint256)", trader, usdcIn));
        require(ok, "PSM mint failed");
        uint256 minted = IERC20(UUSD).balanceOf(trader);

        IERC20(UUSD).approve(ROUTER, minted);
        IMemeverseUniswapHook(HOOK).beginAccountSession();
        IMemeverseSwapRouter(ROUTER)
            .swap(
                key,
                SwapParams({
                    zeroForOne: true, amountSpecified: -int256(minted), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                trader,
                block.timestamp + 1000,
                1,
                0,
                ""
            );
        IMemeverseUniswapHook(HOOK).endAccountSession();
        vm.stopPrank();

        uint256 memecoinOut = IERC20(OSMK).balanceOf(trader);
        emit log_named_uint("usdc in", usdcIn);
        emit log_named_uint("uAsset minted", minted);
        emit log_named_uint("memecoin out", memecoinOut);

        assertEq(minted, 9_990_000, "mint output must be par minus the 0.1% fee");
        assertGt(memecoinOut, 0, "swap must deliver memecoin");
        assertEq(IERC20(UUSD).balanceOf(trader), 0, "no uAsset left behind");
    }
}
