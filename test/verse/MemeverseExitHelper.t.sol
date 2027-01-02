// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {MemeverseExitHelper} from "../../src/verse/MemeverseExitHelper.sol";
import {IMemeverseExitHelper} from "../../src/verse/interfaces/IMemeverseExitHelper.sol";
import {IMemeverseLauncher} from "../../src/verse/interfaces/IMemeverseLauncher.sol";
import {MemeversePoolKeyLib} from "../../src/swap/libraries/MemeversePoolKeyLib.sol";

/// @dev POL-like burn mock: third-party burns spend allowance, mirroring MemePol.burn.
contract AllowanceBurnERC20 is MockERC20 {
    constructor(string memory name_, string memory symbol_, uint8 decimals_) MockERC20(name_, symbol_, decimals_) {}

    function burn(address from, uint256 value) public override {
        require(value != 0, "zero");
        if (msg.sender != from) {
            uint256 allowed = allowance[from][msg.sender];
            require(allowed >= value, "allowance");
            if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - value;
        }
        _burn(from, value);
    }
}

/// @dev Narrow stub matching the selectors `MemeverseExitHelper` calls on the hook.
contract MockExitHook {
    using PoolIdLibrary for PoolKey;

    mapping(PoolId => address) internal _liquidityTokens;

    function setLiquidityToken(address tokenA, address tokenB, address token) external {
        _liquidityTokens[MemeversePoolKeyLib.hookPoolKey(tokenA, tokenB, address(this)).toId()] = token;
    }

    function liquidityTokenOf(PoolId poolId) external view returns (address) {
        return _liquidityTokens[poolId];
    }
}

/// @dev Narrow stub matching `IMemeverseSwapRouter.removeLiquidity`; each queued pool pulls its LP
///      token from the caller and mints the configured underlying outputs to `to`.
contract MockExitRouter {
    struct PoolOut {
        address lpToken;
        address out0Token;
        address out1Token;
        uint256 out0;
        uint256 out1;
    }

    PoolOut[] internal _queue;
    uint256 internal _cursor;
    uint256 public removeCalls;

    function queuePool(address lpToken, address out0Token, address out1Token, uint256 out0, uint256 out1) external {
        _queue.push(PoolOut(lpToken, out0Token, out1Token, out0, out1));
    }

    function removeLiquidity(
        Currency,
        Currency,
        uint128 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (BalanceDelta delta) {
        PoolOut storage pool = _queue[_cursor++];
        removeCalls++;
        require(deadline >= block.timestamp, "deadline");
        require(amount0Min == 0 && amount1Min == 0, "unexpected per-leg mins");
        require(MockERC20(pool.lpToken).transferFrom(msg.sender, address(this), liquidity), "lp pull");
        MockERC20(pool.out0Token).mint(to, pool.out0);
        MockERC20(pool.out1Token).mint(to, pool.out1);
        delta = toBalanceDelta(int128(int256(pool.out0)), int128(int256(pool.out1)));
    }
}

/// @dev Narrow stub matching `IPOLSplitter.getPT` and `redeemPT`.
contract MockExitSplitter {
    address public immutable pt;
    MockERC20 public immutable uAsset;
    uint256 public uAssetPerPt;

    constructor(address pt_, MockERC20 uAsset_) {
        pt = pt_;
        uAsset = uAsset_;
        uAssetPerPt = 1e18;
    }

    function setRate(uint256 rate) external {
        uAssetPerPt = rate;
    }

    function getPT(uint256) external view returns (address) {
        return pt;
    }

    function previewPTToUAsset(uint256, uint256 ptAmount) external view returns (uint256 uAssetAmount) {
        return (ptAmount * uAssetPerPt) / 1e18;
    }

    function redeemPT(uint256, uint256 ptAmount, address to) external returns (uint256 uAssetAmount) {
        MockERC20(pt).burn(msg.sender, ptAmount);
        uAssetAmount = (ptAmount * uAssetPerPt) / 1e18;
        require(uAssetAmount != 0, "InvalidClaim");
        uAsset.mint(to, uAssetAmount);
    }
}

/// @dev Narrow stub matching the launcher getters and `redeemMemecoinLiquidity` selector.
contract MockExitLauncher {
    IMemeverseLauncher.Memeverse internal _verse;
    IMemeverseLauncher.LauncherContracts internal _contracts;
    uint256 public uAssetPayout;
    uint256 public memecoinPayout;
    uint256 public lastPolAmount;
    uint256 public redeemCalls;

    function setVerse(IMemeverseLauncher.Memeverse calldata verse_) external {
        _verse = verse_;
    }

    function setContracts(IMemeverseLauncher.LauncherContracts calldata contracts_) external {
        _contracts = contracts_;
    }

    function setPayout(uint256 uAssetPayout_, uint256 memecoinPayout_) external {
        uAssetPayout = uAssetPayout_;
        memecoinPayout = memecoinPayout_;
    }

    function getMemeverseByVerseId(uint256) external view returns (IMemeverseLauncher.Memeverse memory) {
        return _verse;
    }

    function getLauncherContracts() external view returns (IMemeverseLauncher.LauncherContracts memory) {
        return _contracts;
    }

    function redeemMemecoinLiquidity(uint256, uint256 amountInPOL, bool unwrap, uint256, uint256, uint256 deadline)
        external
        returns (uint256)
    {
        require(deadline >= block.timestamp, "deadline");
        require(unwrap, "unwrap");
        lastPolAmount = amountInPOL;
        redeemCalls++;
        MockERC20(_verse.pol).burn(msg.sender, amountInPOL);
        MockERC20(_verse.uAsset).mint(msg.sender, uAssetPayout);
        MockERC20(_verse.memecoin).mint(msg.sender, memecoinPayout);
        return amountInPOL;
    }
}

contract MemeverseExitHelperTest is Test {
    event ProtectionExit(uint256 indexed verseId, address indexed account, uint256 uAssetOut, uint256 memecoinOut);

    uint256 internal constant VERSE_ID = 1;

    MockERC20 internal uAsset;
    MockERC20 internal memecoin;
    AllowanceBurnERC20 internal pol;
    MockERC20 internal pt;
    MockERC20 internal polUAssetLp;
    MockERC20 internal ptUAssetLp;
    MockERC20 internal ptPolLp;

    MockExitHook internal hook;
    MockExitRouter internal router;
    MockExitSplitter internal splitter;
    MockExitLauncher internal launcher;
    MemeverseExitHelper internal helper;

    function setUp() external {
        uAsset = new MockERC20("uAsset", "UASSET", 18);
        memecoin = new MockERC20("Memecoin", "MEME", 18);
        pol = new AllowanceBurnERC20("POL", "POL", 18);
        pt = new MockERC20("PT", "PT", 18);
        polUAssetLp = new MockERC20("POL/uAsset LP", "LP1", 18);
        ptUAssetLp = new MockERC20("PT/uAsset LP", "LP2", 18);
        ptPolLp = new MockERC20("PT/POL LP", "LP3", 18);

        hook = new MockExitHook();
        router = new MockExitRouter();
        splitter = new MockExitSplitter(address(pt), uAsset);
        launcher = new MockExitLauncher();

        hook.setLiquidityToken(address(pol), address(uAsset), address(polUAssetLp));
        hook.setLiquidityToken(address(pt), address(uAsset), address(ptUAssetLp));
        hook.setLiquidityToken(address(pt), address(pol), address(ptPolLp));

        IMemeverseLauncher.Memeverse memory verse;
        verse.uAsset = address(uAsset);
        verse.memecoin = address(memecoin);
        verse.pol = address(pol);
        verse.currentStage = IMemeverseLauncher.Stage.Unlocked;
        launcher.setVerse(verse);

        IMemeverseLauncher.LauncherContracts memory contracts;
        contracts.memeverseSwapRouter = address(router);
        contracts.polSplitter = address(splitter);
        contracts.memeverseUniswapHook = address(hook);
        launcher.setContracts(contracts);

        helper = new MemeverseExitHelper(IMemeverseLauncher(address(launcher)));
    }

    function test_ExitProtection_UnwindsAllLegsAndSweepsOutputs() external {
        uint256 polUAssetLpAmount = 10 ether;
        uint256 ptUAssetLpAmount = 20 ether;
        uint256 ptPolLpAmount = 30 ether;
        uint256 ptAmount = 5 ether;
        uint256 polAmount = 2 ether;

        polUAssetLp.mint(address(this), polUAssetLpAmount);
        ptUAssetLp.mint(address(this), ptUAssetLpAmount);
        ptPolLp.mint(address(this), ptPolLpAmount);
        pt.mint(address(this), ptAmount);
        pol.mint(address(this), polAmount);

        _approveAll();

        // Pool-removal proceeds: (POL, uAsset), (PT, uAsset), (PT, POL).
        router.queuePool(address(polUAssetLp), address(pol), address(uAsset), 5 ether, 3 ether);
        router.queuePool(address(ptUAssetLp), address(pt), address(uAsset), 7 ether, 2 ether);
        router.queuePool(address(ptPolLp), address(pt), address(pol), 4 ether, 1 ether);

        // PT redemption: pulled 5 + pool proceeds 7 + 4 = 16 PT at 1.5 uAsset each = 24 uAsset.
        splitter.setRate(1.5 ether);
        // POL redemption: pulled 2 + pool proceeds 5 + 1 = 8 POL.
        launcher.setPayout(9 ether, 11 ether);

        uint256 uAssetBefore = uAsset.balanceOf(address(this));
        vm.expectEmit(true, true, false, true, address(helper));
        emit ProtectionExit(VERSE_ID, address(this), 38 ether, 11 ether);
        (uint256 uAssetOut, uint256 memecoinOut) = helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts({
                polUAssetLp: polUAssetLpAmount,
                ptUAssetLp: ptUAssetLpAmount,
                ptPolLp: ptPolLpAmount,
                pt: ptAmount,
                pol: polAmount
            }),
            IMemeverseExitHelper.ExitLimits({
                minUAssetOut: 38 ether, minMemecoinOut: 11 ether, deadline: block.timestamp
            })
        );

        assertEq(uAssetOut, 38 ether, "uAsset output");
        assertEq(memecoinOut, 11 ether, "memecoin output");
        assertEq(uAsset.balanceOf(address(this)) - uAssetBefore, 38 ether, "uAsset forwarded");
        assertEq(memecoin.balanceOf(address(this)), 11 ether, "memecoin forwarded");
        assertEq(router.removeCalls(), 3, "three pool removals");
        assertEq(launcher.lastPolAmount(), 8 ether, "POL redeemed");
        assertEq(launcher.redeemCalls(), 1, "one POL redemption");
        assertEq(pt.balanceOf(address(helper)), 0, "helper holds no PT");
        assertEq(pol.balanceOf(address(helper)), 0, "helper holds no POL");
        assertEq(polUAssetLp.balanceOf(address(helper)), 0, "helper holds no LP");
    }

    function test_RevertWhen_DeadlineExpired() external {
        vm.expectRevert(IMemeverseExitHelper.DeadlineExpired.selector);
        helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(1 ether, 0, 0, 0, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp - 1)
        );
    }

    function test_RevertWhen_EmptyExit() external {
        vm.expectRevert(IMemeverseExitHelper.EmptyExit.selector);
        helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(0, 0, 0, 0, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp)
        );
    }

    function test_RevertWhen_NotUnlocked() external {
        IMemeverseLauncher.Memeverse memory verse;
        verse.uAsset = address(uAsset);
        verse.memecoin = address(memecoin);
        verse.pol = address(pol);
        verse.currentStage = IMemeverseLauncher.Stage.Locked;
        launcher.setVerse(verse);

        vm.expectRevert(IMemeverseExitHelper.NotUnlocked.selector);
        helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(1 ether, 0, 0, 0, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp)
        );
    }

    function test_RevertWhen_OutputBelowMinimum() external {
        pt.mint(address(this), 1 ether);
        pt.approve(address(helper), 1 ether);
        splitter.setRate(1 ether);

        vm.expectRevert(IMemeverseExitHelper.InsufficientOutput.selector);
        helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(0, 0, 0, 1 ether, 0),
            IMemeverseExitHelper.ExitLimits(1 ether + 1, 0, block.timestamp)
        );
    }

    function test_ExitProtection_SkipsZeroLegs() external {
        pt.mint(address(this), 4 ether);
        pt.approve(address(helper), 4 ether);
        splitter.setRate(2 ether);

        (uint256 uAssetOut, uint256 memecoinOut) = helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(0, 0, 0, 4 ether, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp)
        );

        assertEq(uAssetOut, 8 ether, "PT-only uAsset output");
        assertEq(memecoinOut, 0, "PT-only memecoin output");
        assertEq(router.removeCalls(), 0, "no pool removals");
        assertEq(launcher.redeemCalls(), 0, "no POL redemption");
    }

    function test_ExitProtection_ReturnsUnredeemablePtDust() external {
        pt.mint(address(this), 1);
        pt.approve(address(helper), 1);
        splitter.setRate(0);

        (uint256 uAssetOut, uint256 memecoinOut) = helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(0, 0, 0, 1, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp)
        );

        assertEq(uAssetOut, 0, "dust PT yields no uAsset");
        assertEq(memecoinOut, 0, "dust PT yields no memecoin");
        assertEq(pt.balanceOf(address(this)), 1, "dust PT returned to caller");
        assertEq(pt.balanceOf(address(helper)), 0, "helper keeps no dust PT");
        assertEq(launcher.redeemCalls(), 0, "no POL redemption for PT-only dust");
    }

    function test_ExitProtection_LeavesPreexistingDustInPlace() external {
        pt.mint(address(this), 4 ether);
        pt.approve(address(helper), 4 ether);
        splitter.setRate(1 ether);
        uAsset.mint(address(helper), 5 ether);

        (uint256 uAssetOut, uint256 memecoinOut) = helper.exitProtection(
            VERSE_ID,
            IMemeverseExitHelper.ExitAmounts(0, 0, 0, 4 ether, 0),
            IMemeverseExitHelper.ExitLimits(0, 0, block.timestamp)
        );

        assertEq(uAssetOut, 4 ether, "only the call delta is forwarded");
        assertEq(memecoinOut, 0, "no memecoin");
        assertEq(uAsset.balanceOf(address(helper)), 5 ether, "dust stays untouched");
    }

    function _approveAll() internal {
        polUAssetLp.approve(address(helper), type(uint256).max);
        ptUAssetLp.approve(address(helper), type(uint256).max);
        ptPolLp.approve(address(helper), type(uint256).max);
        pt.approve(address(helper), type(uint256).max);
        pol.approve(address(helper), type(uint256).max);
    }
}
