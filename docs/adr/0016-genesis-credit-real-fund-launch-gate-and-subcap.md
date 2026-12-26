# ADR 0016: GenesisCredit real-fund launch gate and effectiveDebtCap-anchored sub-cap

- Status: accepted
- Date: 2026-12-26

## Context

In large-scale cold-start distributions, `GenesisCredit` is distributed permissionlessly across external communities as a general ERC-20/OFT voucher. Previously, the `Genesis -> Locked` launch gate accepted `totalNormalFunds >= minTotalFund || totalLeveragedInterest >= minTotalFund`, where `totalLeveragedInterest` aggregated real `uAsset` interest and `GenesisCredit` interest, allowing pure `GenesisCredit` to push a verse into `Locked` without any real `uAsset` commitment.

That design introduced two structural economic failures under large-scale `GenesisCredit` distribution:

1. **Zero-cost pure-Credit verse launching:** Attackers or farmers could aggregate free or discounted `GenesisCredit`, open low-consensus spam verses, force `Genesis -> Locked`, mint leveraged debt `uAsset` without real liquidity commitment, pollute discovery feeds, and increase settlement dust-boundary exposure.
2. **Shared `debtCap` starvation and zero-loss option risk:** Removing `GenesisCredit` from the launch gate alone still leaves a single verse's `debtCap` fully consumable by free Credit. Because failed verses refund 100% of escrowed `GenesisCredit`, large holders or rushed retail participants could fill `debtCap` during `totalNormalFunds <= minTotalFund`, causing real `leveragedGenesis` calls to revert with `DebtCapExceeded()` at zero burn risk.

Three coupled design choices are hard to reverse once `POLendUpgradeable` / `MemeverseLauncherUpgradeable` ABIs, off-chain indexers, and frontend flows integrate with them, and each carries concrete tradeoffs that a future maintainer could accidentally undo without this record.

## Decision

Adopt two orthogonal, permissionless on-chain constraints implemented across `POLendUpgradeable`, `IPOLend`, `MemeverseLauncherLib`, `MemeverseLaunchImpl`, `MemeverseLauncherUpgradeable`, and `IMemeverseLauncher` (with `docs/requirements/genesis-credit-real-fund-requirement.md` as the locked requirement input):

1. **Exclude `GenesisCredit` from the launch gate using the A2 sum formula (instead of A1 OR):**
   Define `totalRealLeveragedInterest = totalLeveragedInterest - totalCreditInterest`, `totalRealFunds = totalNormalFunds + totalRealLeveragedInterest`, and `meetMinTotalFund = (totalRealFunds >= minTotalFund)`. Both normal and `flashGenesis` `Genesis -> Locked` transitions require `meetMinTotalFund`. `Genesis -> Refund` triggers when `currentTime > endTime && !meetMinTotalFund`, and still calls `IPOLend::markRefundable(verseId)` whenever `totalLeveragedDebt != 0` so pure-Credit participants recover 100% of their escrowed `GenesisCredit`.
2. **Keep `totalRealLeveragedInterest` out of `debtCapBase`:**
   `MemeverseLauncherUpgradeable::getDebtCapBaseByVerseId` remains `max(totalNormalFunds, minTotalFund)`. `rawDebtCap`, `effectiveDebtCap`, `totalLeveragedDebt`, `preorderCap`, `MIN_LEVERAGED_DEBT_PRODUCT`, and `finalizeLeveragedGenesis` remain unchanged (a verse meeting `minTotalFund` via `totalNormalFunds` with Credit-only leverage stays valid: treasury transfer is skipped and escrowed Credit is burned).
3. **Anchor the single-verse Credit debt sub-cap (`creditDebtCapRatio`) to clamped `effectiveDebtCap`:**
   Add `creditDebtCapRatio` (bps in `[0, 10000]`, initialized via `POLendUpgradeable::initialize` with recommended deploy default `5000` from `POLEND_CREDIT_DEBT_CAP_RATIO`, updated non-retroactively via `onlyOwner` `setCreditDebtCapRatio` emitting `CreditDebtCapRatioChanged`). Enforce `previewCreditDebt <= Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, BPS_BASE)` in `leveragedGenesisWithCredit`, reverting `CreditDebtCapExceeded()` strictly after existing aggregate `InvalidConfig()` and total `DebtCapExceeded()` checks. Expose symmetric read APIs (`getTotalRealLeveragedInterest`, 9-field `LeveragedDebtInfo` with exact `remainingAdditionalCreditInterest`, and `getGenesisLaunchProgress` sharing a pure helper in `MemeverseLauncherLib` with `MemeverseLaunchImpl::_handleGenesisStage`).

## Consequences

- Pure-Credit verses can never transition to `Locked`, while failed pure-Credit verses still route through `markRefundable` and refund 100% of escrowed `GenesisCredit`.
- Because `0 < interestRate <= 1e18`, `totalGenesisFunds = totalNormalFunds + totalLeveragedDebt >= totalRealFunds >= minTotalFund`, preserving main-pool minimum depth and `virtualAssets` buffer assumptions automatically.
- From block 0 (`totalNormalFunds == 0`), `debtCapBase >= minTotalFund > 0` lets `GenesisCredit` enter immediately up to `creditDebtCap` with zero participation-order dependency, while `creditDebtCapRatio < 10000` permanently reserves `(10000 - creditDebtCapRatio) / 10000` of `effectiveDebtCap` for real `leveragedGenesis`.
- Setting `creditDebtCapRatio = 0` gives an immediate non-retroactive kill switch for new Credit deposits without blocking real `leveragedGenesis`, `claimRefund`, or `finalizeLeveragedGenesis`; setting `10000` disables the independent sub-cap without upgrading.
- Anchoring `creditDebtCap` to `effectiveDebtCap` (clamped to `<= type(uint128).max`) prevents overflow even when `rawDebtCap` saturates to `type(uint256).max`, and keeps `((creditDebtCap + 1) * rate - 1) / 1e18` exact and overflow-free for `1 <= rate <= 1e18`.
- Breaking ABI changes (`POLendUpgradeable::initialize` parameter and 9-field `IPOLend.LeveragedDebtInfo`) and the additive view addition (`IMemeverseLauncher.GenesisLaunchProgress` / `getGenesisLaunchProgress`) require synchronized updates across deployment scripts, mocks, `OutrunBackend`, `OutrunDapp`, and `OutrunBook` before mainnet `GenesisCredit` claims open.
- `preorderCap` continues to include `totalLeveragedDebt` (including Credit-derived debt) to match actual `70% * totalGenesisFunds` main-pool liquidity on launch; frontends must display real-fund launch progress prominently next to Preorder so users are not misled by Credit-boosted preorder capacity.

## Alternatives considered

- **A1 OR launch gate (`totalNormalFunds >= minTotalFund || totalRealLeveragedInterest >= minTotalFund`):** Rejected for two reasons: (1) under tight config (`leveragedDebtFactor * interestRate == 1e36`) with `totalNormalFunds <= minTotalFund`, total leveraged interest is capped at `minTotalFund`, so even `1 wei` of Credit drops max real leveraged interest below `minTotalFund` and permanently kills the leveraged launch track (a 1-wei cliff DoS); (2) mixed real participation (e.g., `0.6x` normal + `0.6x` real leveraged interest = `1.2x` real funds) would counterintuitively fail to launch. A2 sum eliminates both defects without weakening the real-fund threshold.
- **Include `totalRealLeveragedInterest` in `debtCapBase`:** Rejected because `leveragedDebtFactor * interestRate >= 1e36` creates a positive-feedback self-excitation loop where real leveraged interest raises `debtCapBase`, which permits more leveraged interest, effectively bypassing the leverage cap.
- **Anchor `creditDebtCap` to live real funds (`totalNormalFunds` or `totalRealFunds`) instead of `effectiveDebtCap`:** Rejected because it creates a cold-start ordering dependency (blocking Credit users until real funds arrive) and complicates preview/execution UX. Anchoring to `effectiveDebtCap` works from block 0 while guaranteeing reserved capacity for real `leveragedGenesis` whenever `creditDebtCapRatio < 10000`.
- **Compute `creditDebtCap` directly from unsaturated `rawDebtCap`:** Rejected because `rawDebtCap` can saturate to `type(uint256).max` under extreme configs, causing overflow or mismatch between `creditDebtCap` and the clamped aggregate cap.
- **Centralized verse whitelist for `GenesisCredit`:** Rejected because it breaks permissionless, uniform on-chain rules.
