// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {IMemeverseLauncher} from "../../../src/verse/interfaces/IMemeverseLauncher.sol";

/// @notice Launcher stand-in occupying the POL-redemption execution point that both settlement
///         consumers (POLendUpgradeable global settlement and POLSplitterUpgradeable settle) reach
///         through the shared balance-delta measurement helper.
/// @dev Boundary: this mock stands in ONLY for the redemption execution point. It pulls the
///      POL the caller approved, then delivers four configurable legs to the caller — the two
///      legitimate recovery legs plus two "donation" legs pushed mid-window (simulating a
///      hook-bearing token firing during the measurement window) — and finally attempts a
///      recorded reentry into a configurable settlement entrypoint, catching the revert.
///      It must NOT be used to prove anything about the real launcher's hook-freeness,
///      slippage handling, or LP accounting: those properties are pinned by the real-stack
///      launcher integration tests. Its purpose is to show the consumers' measured accounting
///      stays equal to delivered assets even when the redemption point misbehaves, and that
///      their reentrancy protections hold against mid-window reentry.
contract DonatingSettlementLauncher {
    /// @notice Per-verse recovery amounts minted to the redeeming caller inside the window.
    struct RedemptionLegs {
        uint256 legitUAsset;
        uint256 legitMemecoin;
        uint256 donationUAsset;
        uint256 donationMemecoin;
    }

    /// @notice Figures returned by `settleLeveragedAuxiliaryLiquidity` (POLendUpgradeable reads them).
    struct SettlementResult {
        uint256 polAmount;
        uint256 ptAmount;
        uint256 lpUAsset;
    }

    mapping(uint256 verseId => IMemeverseLauncher.Stage) internal verseStages;
    mapping(uint256 verseId => MockERC20) internal uAssets;
    mapping(uint256 verseId => MockERC20) internal memecoins;
    mapping(uint256 verseId => MockERC20) internal pols;
    mapping(uint256 verseId => RedemptionLegs) internal redemptionLegs;
    mapping(uint256 verseId => SettlementResult) internal settlementResults;

    address internal polendAddress;

    // Reentry probe: armed by the test, fired once per redemption call, outcome recorded.
    address internal reentryTarget;
    bytes internal reentryCallData;
    uint256 public reentryAttempts;
    bool public lastReentrySucceeded;
    bytes public lastReentryReturnData;

    /// @notice Wires the per-verse token triple the redemption path pulls and mints.
    function setVerse(uint256 verseId, MockERC20 uAsset_, MockERC20 memecoin_, MockERC20 pol_) external {
        uAssets[verseId] = uAsset_;
        memecoins[verseId] = memecoin_;
        pols[verseId] = pol_;
    }

    /// @notice Sets the launcher stage reported for a verse (defaults to Genesis).
    function setVerseStage(uint256 verseId, IMemeverseLauncher.Stage stage) external {
        verseStages[verseId] = stage;
    }

    /// @notice Configures the POL/PT/LP figures POLendUpgradeable reads at settlement.
    function setSettlementResult(uint256 verseId, uint256 polAmount, uint256 ptAmount, uint256 lpUAsset) external {
        settlementResults[verseId] = SettlementResult({polAmount: polAmount, ptAmount: ptAmount, lpUAsset: lpUAsset});
    }

    /// @notice Configures the recovery legs delivered inside the redemption window.
    /// @param legitUAsset Legitimate uAsset recovery minted to the caller.
    /// @param legitMemecoin Legitimate memecoin recovery minted to the caller.
    /// @param donationUAsset Extra uAsset pushed mid-window on top of the legitimate recovery.
    /// @param donationMemecoin Extra memecoin pushed mid-window on top of the legitimate recovery.
    function setRedemptionLegs(
        uint256 verseId,
        uint256 legitUAsset,
        uint256 legitMemecoin,
        uint256 donationUAsset,
        uint256 donationMemecoin
    ) external {
        redemptionLegs[verseId] = RedemptionLegs({
            legitUAsset: legitUAsset,
            legitMemecoin: legitMemecoin,
            donationUAsset: donationUAsset,
            donationMemecoin: donationMemecoin
        });
    }

    /// @notice Arms a one-shot reentry probe; the next redemption attempts `callData` on `target`
    ///         and records whether it succeeded.
    function armReentry(address target, bytes calldata callData) external {
        reentryTarget = target;
        reentryCallData = callData;
    }

    /// @notice POLendUpgradeable pointer the splitter resolves at initialize.
    function setPolend(address polend_) external {
        polendAddress = polend_;
    }

    function polend() external view returns (address) {
        return polendAddress;
    }

    function getStageByVerseId(uint256 verseId) external view returns (IMemeverseLauncher.Stage) {
        return verseStages[verseId];
    }

    function getUAssetByVerseId(uint256 verseId) external view returns (address) {
        return address(uAssets[verseId]);
    }

    function settleLeveragedAuxiliaryLiquidity(uint256 verseId)
        external
        view
        returns (uint256 polAmount, uint256 ptAmount, uint256 uAssetAmount)
    {
        SettlementResult storage result = settlementResults[verseId];
        return (result.polAmount, result.ptAmount, result.lpUAsset);
    }

    /// @notice Pulls the approved POL, then delivers the legitimate and donation legs to the caller
    ///         and fires the armed reentry probe — all inside the caller's measurement window.
    function redeemMemecoinLiquidity(uint256 verseId, uint256 amountInPOL, bool, uint256, uint256, uint256)
        external
        returns (uint256 amountInLP)
    {
        // Legitimate leg: take the POL the caller approved to this launcher.
        require(pols[verseId].transferFrom(msg.sender, address(this), amountInPOL), "POL pull failed");

        MockERC20 uAsset = uAssets[verseId];
        MockERC20 memecoin = memecoins[verseId];
        RedemptionLegs memory legs = redemptionLegs[verseId];

        // Legitimate recovery: the configured amounts a well-behaved launcher would unwrap to.
        if (legs.legitUAsset != 0) uAsset.mint(msg.sender, legs.legitUAsset);
        if (legs.legitMemecoin != 0) memecoin.mint(msg.sender, legs.legitMemecoin);

        // Mid-window donation: extra tokens pushed on top, as a hook-bearing token callback firing
        // during the measurement window would. The caller's balance delta absorbs it together with
        // the legitimate legs.
        if (legs.donationUAsset != 0) uAsset.mint(msg.sender, legs.donationUAsset);
        if (legs.donationMemecoin != 0) memecoin.mint(msg.sender, legs.donationMemecoin);

        // Reentry probe: attempt the consumer's settlement entrypoint mid-window and record the
        // outcome; the low-level call never propagates the revert so the leg delivery completes.
        if (reentryTarget != address(0)) {
            (bool succeeded, bytes memory returnData) = reentryTarget.call(reentryCallData);
            reentryAttempts += 1;
            lastReentrySucceeded = succeeded;
            lastReentryReturnData = returnData;
        }

        return amountInPOL;
    }
}

/// @notice Plain value sink whose every token-callback entry point reverts.
/// @dev Boundary: `tokensReceived` (ERC-777 receiver), `onTokenTransfer` (ERC-677 receiver), and
///      the fallback/receive paths all revert. It exists to prove a token's transfer path fires no
///      receiver callbacks: any callback the token attempted would revert the whole transfer. It
///      must NOT be used to test the callbacks themselves or any protocol receiver logic.
contract NoCallbacksReceiver {
    function tokensReceived(address, address, address, uint256, bytes calldata, bytes calldata) external pure {
        revert("tokensReceived");
    }

    function onTokenTransfer(address, uint256, bytes calldata) external pure {
        revert("onTokenTransfer");
    }

    receive() external payable {
        revert("receive");
    }

    fallback() external payable {
        revert("fallback");
    }
}
