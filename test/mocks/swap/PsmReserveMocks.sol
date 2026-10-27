// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IPsmReserve} from "../../../src/swap/interfaces/IPsmReserve.sol";

/// @title MockPsmReserve
/// @notice Standalone mock of the external Peg Stability Module integration surface, modeling the behaviors
///         the reserve-redemption swap entry must survive: a configurable conversion rate, a cumulative
///         redeem cap, a funded reserve balance, a pause flag, a zero-output guard, and a redeem-time
///         reentrancy hook.
/// @dev Does not inherit any production contract. The redeem guard order mirrors a conservative PSM:
///      pause, zero-amount, stock cap, then the uAsset pull, the zero-output floor, and the funded payout.
contract MockPsmReserve is IPsmReserve {
    error PsmPaused();
    error ZeroInput();
    error StockCapExceeded(uint256 requested, uint256 cap);
    error InsufficientReserve(uint256 required, uint256 available);

    IERC20 internal immutable U_ASSET;
    IERC20 internal immutable RESERVE_TOKEN;

    /// @dev Conversion rate: redeem payout = amountIn * redeemNumerator / redeemDenominator (default 1:1).
    uint256 public redeemNumerator = 1 ether;
    uint256 public redeemDenominator = 1 ether;
    /// @dev Cumulative cap on redeemed uAsset; a redeem that would push the total past it reverts.
    uint256 public stockCap = type(uint256).max;
    uint256 public totalRedeemed;
    bool public paused;
    /// @dev Under-pull scripting: when non-zero, `redeem` transfers `amountIn - pullShortfall` from the
    ///      caller while still returning the full quote for `amountIn`, leaving a residual router allowance.
    uint256 public pullShortfall;
    uint256 public lastRedeemPulled;

    /// @dev Redeem-time reentrancy hook. Fires before the uAsset pull while the router still holds the swap
    ///      output; the result is recorded but NOT bubbled, so the outer redeem completes and tests can
    ///      assert both that the router's lock engaged and that the outer flow was unaffected.
    address public reenterTarget;
    bytes public reenterData;
    bool public reenterOnRedeem;
    bool public lastReenterCallSuccess;
    bytes public lastReenterCallReturnData;

    address public lastRedeemCaller;
    address public lastRedeemRecipient;
    uint256 public lastRedeemAmountIn;
    uint256 public lastRedeemAmountOut;

    constructor(IERC20 uAsset_, IERC20 reserveToken_) {
        U_ASSET = uAsset_;
        RESERVE_TOKEN = reserveToken_;
    }

    function uAsset() external view override returns (address) {
        return address(U_ASSET);
    }

    function reserveToken() external view override returns (address) {
        return address(RESERVE_TOKEN);
    }

    /// @notice Expected reserve payout for a uAsset redeem amount under the configured rate.
    /// @param amountIn uAsset amount whose redemption is being quoted.
    /// @return Expected reserve-token payout.
    function quoteRedeem(uint256 amountIn) public view returns (uint256) {
        return (amountIn * redeemNumerator) / redeemDenominator;
    }

    /// @notice Configures the redemption conversion rate.
    /// @param numerator_ Rate numerator.
    /// @param denominator_ Rate denominator.
    function setRedeemRate(uint256 numerator_, uint256 denominator_) external {
        redeemNumerator = numerator_;
        redeemDenominator = denominator_;
    }

    /// @notice Configures the cumulative redeem cap.
    /// @param stockCap_ New cumulative cap on redeemed uAsset.
    function setStockCap(uint256 stockCap_) external {
        stockCap = stockCap_;
    }

    /// @notice Pauses or resumes redemptions.
    /// @param paused_ New pause state.
    function setPaused(bool paused_) external {
        paused = paused_;
    }

    /// @notice Scripts an under-pulling redeem: the pull falls short by `shortfall_` while the returned
    ///         payout still covers the full quote.
    /// @param shortfall_ Amount subtracted from the uAsset pull inside `redeem`.
    function setPullShortfall(uint256 shortfall_) external {
        pullShortfall = shortfall_;
    }

    /// @notice Arms the redeem-time reentrancy hook. Every armed `redeem` calls `target` with `data`.
    /// @param target Call target invoked at the top of `redeem`.
    /// @param data Calldata passed to `target`.
    function setReenterOnRedeem(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
        reenterOnRedeem = true;
    }

    /// @notice Disarms the redeem-time reentrancy hook.
    function clearReenter() external {
        reenterOnRedeem = false;
    }

    /// @notice Redeems uAsset pulled from the caller and pays the reserve token out to `to`.
    /// @param to Recipient of the reserve-token payout.
    /// @param amountIn Amount of uAsset to redeem.
    /// @return amountOut Amount of reserve token paid out to `to`.
    function redeem(address to, uint256 amountIn) external override returns (uint256 amountOut) {
        if (paused) revert PsmPaused();
        if (amountIn == 0) revert ZeroInput();
        uint256 newTotalRedeemed = totalRedeemed + amountIn;
        if (newTotalRedeemed > stockCap) revert StockCapExceeded(newTotalRedeemed, stockCap);

        lastRedeemCaller = msg.sender;
        _reenter();

        uint256 pullAmount = amountIn > pullShortfall ? amountIn - pullShortfall : 0;
        lastRedeemPulled = pullAmount;
        require(U_ASSET.transferFrom(msg.sender, address(this), pullAmount), "psm uAsset pull");

        amountOut = quoteRedeem(amountIn);
        if (amountOut == 0) revert ZeroInput();
        uint256 available = RESERVE_TOKEN.balanceOf(address(this));
        if (amountOut > available) revert InsufficientReserve(amountOut, available);

        totalRedeemed = newTotalRedeemed;
        require(RESERVE_TOKEN.transfer(to, amountOut), "psm reserve payout");

        lastRedeemRecipient = to;
        lastRedeemAmountIn = amountIn;
        lastRedeemAmountOut = amountOut;
    }

    /// @dev Invokes the armed hook and records (does not bubble) the outcome so the outer redeem completes.
    function _reenter() internal {
        if (!reenterOnRedeem || reenterTarget == address(0)) return;
        (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
        lastReenterCallSuccess = ok;
        lastReenterCallReturnData = ret;
    }
}

/// @title ReentrantReserveToken
/// @notice Minimal ERC20 reserve token with an ERC777-style transfer hook: while armed, every transfer
///         re-enters an attacker-supplied target and bubbles any revert, so the payout frame reverts
///         atomically if the router's reentrancy guard blocks the attack.
/// @dev Standalone token (no production inheritance); balances only, no metadata beyond the basics.
contract ReentrantReserveToken is IERC20 {
    string public constant NAME = "Reentrant Reserve";
    string public constant SYMBOL = "RRS";
    uint8 public constant DECIMALS = 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public reenterTarget;
    bytes public reenterData;
    bool public reenterOn;

    /// @notice Mints tokens to an account.
    /// @param to Recipient of the minted tokens.
    /// @param amount Amount to mint.
    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
    }

    /// @notice Arms the transfer-time reentrancy hook. Every armed transfer re-enters `target` with `data`.
    /// @param target Call target invoked after balances move.
    /// @param data Calldata passed to `target`.
    function setReenter(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
        reenterOn = true;
    }

    /// @notice Disarms the transfer-time reentrancy hook.
    function clearReenter() external {
        reenterOn = false;
    }

    function approve(address spender, uint256 amount) external override returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _move(from, to, amount);
        return true;
    }

    /// @dev Moves balances, then fires the armed hook; a failing hook bubbles its revert reason so the
    ///      payout frame (and the whole router entry) reverts atomically.
    function _move(address from, address to, uint256 amount) private {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        if (reenterOn && reenterTarget != address(0)) {
            (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }
}

/// @title FeeOnTransferUAsset
/// @notice Solmate mock ERC20 that skims a fee on every `transfer`, so the router receives less than the
///         pool's take amount and the balance-delta floor can be distinguished from the swap-leg floor.
/// @dev `transferFrom` is deliberately NOT overridden: the fee must hit only the payout leg.
contract FeeOnTransferUAsset is MockERC20 {
    uint256 internal constant FEE_NUMERATOR = 9999;
    uint256 internal constant FEE_DENOMINATOR = 10_000;

    constructor() MockERC20("FeeOnTransfer UAsset", "FOT", 18) {}

    /// @notice Transfers `amount` minus a 0.01% fee to `to`.
    /// @param to Recipient of the net transfer.
    /// @param amount Requested gross transfer amount.
    /// @return True when the transfer succeeded.
    function transfer(address to, uint256 amount) public virtual override returns (bool) {
        return super.transfer(to, (amount * FEE_NUMERATOR) / FEE_DENOMINATOR);
    }
}
