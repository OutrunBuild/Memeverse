// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {
    MemeverseReferralRegistryCore,
    MemeverseReferralRegistryUpgradeable
} from "../../../src/referral/MemeverseReferralRegistryUpgradeable.sol";
import {IMemeverseReferralRegistry} from "../../../src/referral/interfaces/IMemeverseReferralRegistry.sol";
import {IMemeverseUniswapHook} from "../../../src/swap/interfaces/IMemeverseUniswapHook.sol";

import {ReferralRegistrarMock} from "../../mocks/referral/ReferralRegistrarMock.sol";
import {MemeverseSwapForkBase} from "../../swap/fork/MemeverseSwapForkBase.sol";
import {CoreSwapStepper} from "../ReferralEndToEnd.t.sol";

/// @title ReferralSwapForkTest
/// @notice Referral swaps, rebate custody and claims on the real Ethereum mainnet v4 PoolManager, with the
///         production hook bound to the production Registry.
/// @dev The test contract is the only referee: every swap runs in its own account session, so its first swap
///      binds the referrer its hook data carries. Every later swap with a valid address is attributed to
///      that address for that swap alone, and a swap without one falls back to the binding. A swap that goes
///      through proves on the real singleton that the rebate custody, the treasury take and the trader's
///      deltas all close inside the unlock.
contract ReferralSwapForkTest is MemeverseSwapForkBase {
    /// @dev The test contract's referrer when a discount is wanted. With its 200 bps setting it rebates 300 bps
    ///      of the total swap fee and discounts 200.
    address internal constant REFERRER = address(0xCAFE0001);
    /// @dev The test contract's referrer when no discount is wanted: the default setting rebates its whole
    ///      tier-1 carve-out.
    address internal constant REBATE_ONLY_REFERRER = address(0xCAFE0002);
    /// @dev Payout destination a claim names.
    address internal constant PAYOUT_RECIPIENT = address(0xFEE0);

    /// @dev Protocol fee one referee must generate in an epoch to count as active, in either token.
    uint256 internal constant ACTIVITY_THRESHOLD = 1e15;
    uint256 internal constant SWAP_AMOUNT = 10 ether;
    uint256 internal constant EXACT_OUT_AMOUNT = 5 ether;
    /// @dev Sizes of the one-swap-per-shape test. Its binding swap of `SHAPE_SWAP_AMOUNT` leaves the price
    ///      inside the last tick spacing of a tick-bitmap word, where a swap in either direction stays within
    ///      one step of the quote math; see `_assertSingleStep`.
    uint256 internal constant SHAPE_SWAP_AMOUNT = 1 ether;
    uint256 internal constant SHAPE_EXACT_OUT_AMOUNT = 0.5 ether;
    uint16 internal constant REFERRER_DISCOUNT_BPS = 200;

    IMemeverseReferralRegistry internal registry;

    /// @notice Stands up the production Registry behind its proxy, bound to nothing yet. The fork base hands
    ///         this address to the hook's `initialize`; the owner configuration follows in `setUp`.
    function _referralRegistry() internal override returns (address registryProxy) {
        MemeverseReferralRegistryUpgradeable implementation = new MemeverseReferralRegistryUpgradeable();
        registryProxy = address(
            new ERC1967Proxy(
                address(implementation), abi.encodeCall(MemeverseReferralRegistryCore.initialize, (address(this)))
            )
        );
    }

    function setUp() public {
        _setUpBase(IPermit2(V4_PERMIT2));
        registry = IMemeverseReferralRegistry(_hook().referralRegistry());
        registry.setHook(address(_hook()));
        // The Registry accepts a non-zero threshold only for a currency the bound hook supports.
        _hook().setProtocolFeeCurrency(key.currency0, true);
        _hook().setProtocolFeeCurrency(key.currency1, true);
        registry.setActivityThreshold(address(token0), ACTIVITY_THRESHOLD);
        registry.setActivityThreshold(address(token1), ACTIVITY_THRESHOLD);
        _matureLaunchWindow();
    }

    // ── Referral swaps ───────────────────────────────────────────────────────────────────────

    /// @notice A swap that carries a referrer binds it on the spot and accrues a rebate, taken into the hook's
    ///         custody, and a discount for the trader.
    function test_FirstSwapWithAReferrer_AccruesRebateAndDiscount() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        SwapParams memory params = _swapParams(true, true, SWAP_AMOUNT);
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(_hook(), key, params, address(this), REFERRER);
        assertGt(quote.referralRebateAmount, 0, "a rebate is due");
        assertGt(quote.referralDiscountAmount, 0, "a discount is due");

        _swapChecked(params, REFERRER);

        assertEq(registry.referrerOf(address(this)), REFERRER, "bound by the first swap");
        assertTrue(registry.hasTraded(address(this)), "the trade clock started");
        assertGt(registry.pendingRebate(REFERRER, address(token0)), 0, "rebate accrued to the referrer");
        assertEq(registry.activeCount(REFERRER, 0), 1, "the swap counted the referee as active");
    }

    /// @notice Without a referrer the swap accrues nothing and the whole protocol fee reaches the treasury.
    function test_SwapWithoutAReferrer_SendsTheWholeProtocolFeeToTheTreasury() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        SwapParams memory params = _swapParams(true, true, SWAP_AMOUNT);
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(_hook(), key, params, address(this), address(0));
        assertEq(quote.referralRebateAmount, 0, "no rebate is quoted");
        assertEq(quote.referralDiscountAmount, 0, "no discount is quoted");
        uint256 treasuryBefore = token0.balanceOf(treasury);

        _swapInSession(key, params, 0, SWAP_AMOUNT, "");

        assertEq(
            token0.balanceOf(treasury) - treasuryBefore, quote.estimatedProtocolFeeAmount, "the whole protocol fee"
        );
        assertEq(registry.referrerOf(address(this)), address(0), "nothing was bound");
        assertTrue(registry.hasTraded(address(this)), "the trade clock started all the same");
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "no rebate");
        assertEq(_hook().rebateCustodyOf(key.currency0), 0, "no custody");
    }

    /// @notice A referrer that is the referee itself is no referrer: the swap goes through and binds nothing.
    ///         A registrar cannot even record such a binding.
    function test_SelfReferral_BindsNothingAndEarnsNothing() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);

        _swapChecked(_swapParams(true, true, SWAP_AMOUNT), address(this));

        assertEq(registry.referrerOf(address(this)), address(0), "the own address is not a referrer");
        assertTrue(registry.hasTraded(address(this)), "the trade clock started all the same");
        assertEq(registry.pendingRebate(address(this), address(token0)), 0, "no rebate to oneself");
        assertEq(_hook().rebateCustodyOf(key.currency0), 0, "no custody");

        ReferralRegistrarMock registrar = new ReferralRegistrarMock(address(registry));
        registry.setRegistrar(address(registrar), true);
        vm.expectRevert(IMemeverseReferralRegistry.SelfReferral.selector);
        registrar.bind(address(0xBEEF0001), address(0xBEEF0001));
    }

    /// @notice All four paths, in both directions, settle exactly what was quoted and close the hook's delta on the
    ///         real PoolManager. The binding swap comes first. Each later shape then starts from the state right
    ///         after it, so each is one later swap of a bound referee whose hook data carries no referrer at all.
    function test_EveryPathAndDirection_SettlesItsQuoteAndClosesTheHookDelta() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        _swapChecked(_swapParams(true, true, SHAPE_SWAP_AMOUNT), REFERRER);
        uint256 afterBinding = vm.snapshotState();
        // The binding swap charged its fee on token0.
        bool accruedInToken1 = false;

        for (uint8 shape = 1; shape < 8; shape++) {
            bool zeroForOne = shape % 2 == 0;
            bool exactIn = shape < 4;
            bool feeOnInput = shape % 4 < 2;

            vm.revertToState(afterBinding);
            _configureFeeSide(zeroForOne, feeOnInput);
            SwapParams memory params =
                _swapParams(zeroForOne, exactIn, exactIn ? SHAPE_SWAP_AMOUNT : SHAPE_EXACT_OUT_AMOUNT);
            _swapChecked(params, address(0));
            accruedInToken1 = accruedInToken1 || address(_feeToken(zeroForOne)) == address(token1);
        }
        assertTrue(accruedInToken1, "a later shape charged its fee on token1");
    }

    // ── Claim ────────────────────────────────────────────────────────────────────────────────

    /// @notice A claim pays the referrer's pending balance out of the hook's real token balance and zeroes it.
    function test_Claim_TransfersTheCustodyAndZeroesThePendingBalance() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        _swapChecked(_swapParams(true, true, SWAP_AMOUNT), REFERRER);
        uint256 pending = registry.pendingRebate(REFERRER, address(token0));
        assertGt(pending, 0, "rebate accrued");

        vm.prank(REFERRER);
        uint256 claimed = registry.claimRebate(address(token0), PAYOUT_RECIPIENT);

        assertEq(claimed, pending, "the whole pending balance");
        assertEq(token0.balanceOf(PAYOUT_RECIPIENT), pending, "the tokens left the hook for the recipient");
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "pending zeroed");
        assertEq(_hook().rebateCustodyOf(key.currency0), 0, "custody released");
    }

    /// @notice Paying a rebate out to the PoolManager's address is a plain ERC20 transfer: it leaves no
    ///         pending v4 delta behind, so the next swap settles as usual.
    function test_Claim_ToThePoolManager_DoesNotBreakALaterSwap() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        _swapChecked(_swapParams(true, true, SWAP_AMOUNT), REFERRER);
        uint256 pending = registry.pendingRebate(REFERRER, address(token0));
        uint256 managerBefore = token0.balanceOf(address(manager));

        vm.prank(REFERRER);
        uint256 claimed = registry.claimRebate(address(token0), address(manager));

        assertEq(claimed, pending, "the whole pending balance");
        assertEq(token0.balanceOf(address(manager)) - managerBefore, pending, "the PoolManager received a transfer");
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "pending zeroed");

        _swapChecked(_swapParams(true, true, SWAP_AMOUNT), address(0));
    }

    // ── Accumulation and solvency ────────────────────────────────────────────────────────────

    /// @notice Swaps accumulate into one pending balance that the hook's custody and token balance keep
    ///         backing, and a claim clears it without disturbing the next accrual.
    function test_ManySwapsAccumulate_TheHookStaysSolvent_AndAClaimClearsTheBalance() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        _configureFeeSide(true, true);
        SwapParams memory params = _swapParams(true, true, SWAP_AMOUNT);
        _swapChecked(params, REFERRER);
        uint256 pendingAfterOne = registry.pendingRebate(REFERRER, address(token0));
        uint256 hookBalanceBefore = token0.balanceOf(address(_hook()));

        _swapChecked(params, address(0));
        uint256 pendingAfterTwo = registry.pendingRebate(REFERRER, address(token0));
        assertGt(pendingAfterTwo, pendingAfterOne, "the second swap grew the balance");
        assertEq(_hook().rebateCustodyOf(key.currency0), pendingAfterTwo, "custody backs the ledger");
        assertGe(
            token0.balanceOf(address(_hook())) - hookBalanceBefore,
            pendingAfterTwo - pendingAfterOne,
            "the hook holds the rebates it took since"
        );
        assertGe(token0.balanceOf(address(_hook())), pendingAfterTwo, "the hook is solvent for the accumulated rebates");

        vm.prank(REFERRER);
        assertEq(registry.claimRebate(address(token0), PAYOUT_RECIPIENT), pendingAfterTwo, "the claim pays all");
        assertEq(registry.pendingRebate(REFERRER, address(token0)), 0, "zeroed by the claim");
        assertEq(_hook().rebateCustodyOf(key.currency0), 0, "custody released by the claim");

        _swapChecked(params, address(0));
        assertGt(registry.pendingRebate(REFERRER, address(token0)), 0, "re-accrued after the claim");
        assertEq(
            _hook().rebateCustodyOf(key.currency0),
            registry.pendingRebate(REFERRER, address(token0)),
            "custody backs the ledger again"
        );
    }

    // ── Exact-out with the fee on the output ────────────────────────────────────────────────

    /// @notice With no discount due, this shape settles the rebate like any other.
    function test_ExactOutWithFeeOnOutputAndNoDiscountDue_SettlesTheRebate() external {
        _configureFeeSide(true, false);
        SwapParams memory params = _swapParams(true, false, EXACT_OUT_AMOUNT);

        _swapChecked(params, REBATE_ONLY_REFERRER);

        uint256 pending = registry.pendingRebate(REBATE_ONLY_REFERRER, address(token1));
        assertGt(pending, 0, "the rebate accrued on this shape");
        assertEq(_hook().rebateCustodyOf(key.currency1), pending, "the rebate is in custody");
    }

    /// @notice With a discount due, the shape settles exactly what was quoted on the real PoolManager: the trader
    ///         receives the output it asked for, pays the reduced input, the treasury gets the gross protocol fee
    ///         less the rebate and the discount, and the hook's delta closes. As a later swap of the bound referee
    ///         and as the first swap that binds it.
    function test_ExactOutWithFeeOnOutputAndADiscountDue_SettlesItsQuote() external {
        _setDiscount(REFERRER, REFERRER_DISCOUNT_BPS);
        uint256 atStart = vm.snapshotState();

        // The first swap binds the referrer and takes the discount in the same settlement.
        _configureFeeSide(true, false);
        SwapParams memory params = _swapParams(true, false, SHAPE_EXACT_OUT_AMOUNT);
        IMemeverseUniswapHook.SwapQuote memory firstQuote =
            lens.quoteSwapWithReferrer(_hook(), key, params, address(this), REFERRER);
        assertGt(firstQuote.referralDiscountAmount, 0, "a discount is due on the first swap");
        _swapChecked(params, REFERRER);
        assertEq(registry.referrerOf(address(this)), REFERRER, "bound by the first swap");

        // Back to the start: a later swap of a referee bound earlier.
        vm.revertToState(atStart);
        _configureFeeSide(true, true);
        _swapChecked(_swapParams(true, true, SWAP_AMOUNT), REFERRER);

        _configureFeeSide(true, false);
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(_hook(), key, params, address(this), address(0));
        assertGt(quote.referralDiscountAmount, 0, "a discount is due");
        assertGt(quote.referralRebateAmount, 0, "a rebate is due");

        _swapChecked(params, address(0));

        assertGt(registry.pendingRebate(REFERRER, address(token1)), 0, "the rebate accrued on this shape");
        assertEq(
            _hook().rebateCustodyOf(key.currency1),
            registry.pendingRebate(REFERRER, address(token1)),
            "the rebate is in custody"
        );
    }

    // ── Helpers ──────────────────────────────────────────────────────────────────────────────

    /// @notice Balances and counters read right before a swap.
    struct Before {
        uint256 traderIn;
        uint256 traderOut;
        uint256 treasury;
        uint256 custody;
        uint256 pending;
    }

    function _swapParams(bool zeroForOne, bool exactIn, uint256 amount)
        internal
        pure
        returns (SwapParams memory params)
    {
        params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
    }

    /// @dev Registers exactly one pool leg as the protocol-fee currency, which pins the fee side of the
    ///      `zeroForOne` direction.
    function _configureFeeSide(bool zeroForOne, bool feeOnInput) internal {
        bool registerToken0 = zeroForOne == feeOnInput;
        _setFeeLegSupported(key.currency0, registerToken0);
        _setFeeLegSupported(key.currency1, !registerToken0);
    }

    /// @dev Changes one leg's protocol-fee currency flag while keeping the cross-contract invariant: a
    ///      currency can be unregistered only after its Registry threshold is zero, and a re-registered
    ///      currency gets its threshold back.
    function _setFeeLegSupported(Currency currency, bool supported) internal {
        address token = Currency.unwrap(currency);
        if (!supported) {
            if (registry.activityThreshold(token) != 0) registry.setActivityThreshold(token, 0);
            if (_hook().supportedProtocolFeeCurrencies(token)) _hook().setProtocolFeeCurrency(currency, false);
            return;
        }
        if (!_hook().supportedProtocolFeeCurrencies(token)) {
            _hook().setProtocolFeeCurrency(currency, true);
            registry.setActivityThreshold(token, ACTIVITY_THRESHOLD);
        }
    }

    function _setDiscount(address referrer, uint16 discountBps) internal {
        vm.prank(referrer);
        registry.setReferrerDiscountBps(discountBps);
    }

    /// @notice The token the protocol fee of a `zeroForOne` swap is charged in.
    function _feeToken(bool zeroForOne) internal view returns (MockERC20) {
        MockERC20 tokenIn = zeroForOne ? token0 : token1;
        MockERC20 tokenOut = zeroForOne ? token1 : token0;
        bool feeOnInput = _hook().supportedProtocolFeeCurrencies(address(tokenIn))
            || !_hook().supportedProtocolFeeCurrencies(address(tokenOut));
        return feeOnInput ? tokenIn : tokenOut;
    }

    /// @notice Swaps as the test contract, with `referrer` in the hook data, and checks the swap against a quote
    ///         taken right before it and against the Registry's own preview. Zero in the hook data offers no
    ///         referrer, so a trader that is already bound still earns for the referrer it is bound to; a
    ///         valid address earns for that address on this swap alone, whether or not it is the bound one.
    function _swapChecked(SwapParams memory params, address referrer) internal {
        IMemeverseUniswapHook.SwapQuote memory quote =
            lens.quoteSwapWithReferrer(_hook(), key, params, address(this), referrer);
        _assertSingleStep(params, quote);
        MockERC20 tokenIn = params.zeroForOne ? token0 : token1;
        MockERC20 tokenOut = params.zeroForOne ? token1 : token0;
        MockERC20 feeToken = _feeToken(params.zeroForOne);
        // The rebate follows the referrer of this swap: the address the hook data carries when valid,
        // otherwise the trader's binding. The binding is only written on a first swap with a valid address.
        bool hintIsValid = referrer != address(0) && referrer != address(this);
        address swapReferrer = hintIsValid ? referrer : registry.referrerOf(address(this));
        Before memory before_;
        before_.traderIn = tokenIn.balanceOf(address(this));
        before_.traderOut = tokenOut.balanceOf(address(this));
        before_.treasury = feeToken.balanceOf(treasury);
        before_.custody = _hook().rebateCustodyOf(Currency.wrap(address(feeToken)));
        before_.pending = registry.pendingRebate(swapReferrer, address(feeToken));

        // exact-in pays its specified input; exact-out is given exactly the quoted input as its ceiling.
        uint256 inputBudget =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : quote.estimatedUserInputAmount;
        _swapInSession(key, params, 0, inputBudget, abi.encodePacked(uint8(1), referrer));

        assertEq(
            before_.traderIn - tokenIn.balanceOf(address(this)), quote.estimatedUserInputAmount, "input paid as quoted"
        );
        assertEq(
            tokenOut.balanceOf(address(this)) - before_.traderOut,
            quote.estimatedUserOutputAmount,
            "output received as quoted"
        );
        uint256 toTreasury = feeToken.balanceOf(treasury) - before_.treasury;
        assertEq(
            toTreasury,
            quote.estimatedProtocolFeeAmount - quote.referralRebateAmount,
            "treasury = protocol fee borne - rebate"
        );
        uint256 custody = _hook().rebateCustodyOf(Currency.wrap(address(feeToken)));
        assertEq(custody - before_.custody, quote.referralRebateAmount, "the rebate is taken into custody");
        uint256 pending = registry.pendingRebate(swapReferrer, address(feeToken));
        assertEq(pending - before_.pending, quote.referralRebateAmount, "the rebate is credited as pending");
        assertEq(custody, pending, "the custody backs the pending balance");
        assertGe(feeToken.balanceOf(address(_hook())), custody, "the hook holds what it owes");

        // The Registry's own preview, asked afterwards for the swap's gross protocol fee, names the amounts.
        uint256 grossProtocolFee = quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount;
        (, uint256 previewedRebate, uint256 previewedDiscount,) =
            registry.previewReferral(address(this), referrer, address(feeToken), grossProtocolFee);
        assertEq(quote.referralRebateAmount, previewedRebate, "rebate as the Registry previews it");
        assertEq(quote.referralDiscountAmount, previewedDiscount, "discount as the Registry previews it");
        assertEq(
            toTreasury + quote.referralRebateAmount + quote.referralDiscountAmount,
            grossProtocolFee,
            "treasury + rebate + discount = gross protocol fee"
        );
    }

    // ── Single-step pool state ─────────────────────────────────────────────────────────────

    /// @notice Fails if the PoolManager would run the core swap of `params` as more than one curve step.
    /// @dev The fee bridge, and with it the Lens, replays a swap as ONE `computeSwapStep`. The core steps to
    ///      the next initialized tick within the current bitmap word, or to that word's edge when there is
    ///      none, so a swap that leaves its word is computed in two steps and differs from the quote by
    ///      rounding dust. This pool starts at par, on such an edge, so the check matters for every swap after
    ///      the first; a violation is made loud instead of a mysterious wei.
    function _assertSingleStep(SwapParams memory params, IMemeverseUniswapHook.SwapQuote memory quote) internal view {
        assertEq(_coreStepCount(params, _coreAmount(params, quote)), 1, "single-step pool state");
    }

    /// @dev The amount the core swap itself is given: the core input, negative, for an exact-in request, where
    ///      a fee-on-input discount rides the core input; the core output target, positive, for an exact-out one.
    function _coreAmount(SwapParams memory params, IMemeverseUniswapHook.SwapQuote memory quote)
        private
        pure
        returns (int256)
    {
        if (params.amountSpecified < 0) {
            return -int256(
                quote.estimatedUserInputAmount - quote.estimatedLpFeeAmount
                    - (quote.protocolFeeOnInput ? quote.estimatedProtocolFeeAmount : 0)
            );
        }
        // The protocol fee the quote still charges is net of the discount.
        uint256 grossProtocolFee = quote.estimatedProtocolFeeAmount + quote.referralDiscountAmount;
        return int256(
            quote.protocolFeeOnInput
                ? quote.estimatedUserOutputAmount
                : quote.estimatedUserOutputAmount + grossProtocolFee
        );
    }

    /// @notice How many curve steps the PoolManager takes for the core swap of `params` from the pool's current
    ///         state, replayed with the core's own stepping rule at zero pool fee.
    /// @dev `coreAmount` is negative for an exact-in core input and positive for an exact-out core output.
    function _coreStepCount(SwapParams memory params, int256 coreAmount) internal view returns (uint256 steps) {
        return CoreSwapStepper.countSteps(manager, poolId, key.tickSpacing, params, coreAmount);
    }
}
