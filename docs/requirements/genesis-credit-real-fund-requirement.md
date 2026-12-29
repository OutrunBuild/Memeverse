# 需求规格：GenesisCredit 成盘真实资金约束与单 Verse 信用额度子上限

> 状态：已实现（需求定稿记录；当前行为以 `docs/spec/**` 与合约实现为准）
>
> 迁移说明（2026-12-29）：`OutrunBackend` 开发阶段已合并为单基线 `migrations/001_init.sql`，下文 `019_credit_interest.sql` 仅作为当时的实现记录保留。

## 1. 背景与问题

当前 Memeverse 创世阶段（`Genesis -> Locked`）的达标条件为：

- `totalNormalFunds >= minTotalFund || totalLeveragedInterest >= minTotalFund`（见 `docs/spec/polend/genesis.md`、`docs/spec/verse/state-machines.md`、`docs/spec/verse/accounting.md`）。
- `POLendUpgradeable::leveragedGenesisWithCredit` 允许用户使用 `GenesisCredit` 1:1 抵扣杠杆利息，并与真实 `uAsset` 利息合并累加至 `market.totalLeveragedInterest`；当前规范策略允许纯 `GenesisCredit` 独立把 Verse 推到 `Locked`。

在多链冷启动运营规划中，协议将面向外部生态用户分期发放较大规模的 `GenesisCredit`（追溯空投、动态激励、社区白名单、Solana 绑定等）。由于 `GenesisCredit` 属于无许可通用 ERC-20/OFT 凭证，在现有规则下存在两类经济风险：

1. **零成本纯 Credit 刷盘**：攻击者或工作室可归集免费 `GenesisCredit`（或二级市场折价收购），在不投入任何真实 `uAsset` 的情况下自建垃圾 Verse，仅凭 Credit 填满 `minTotalFund` 强制触发 `Genesis -> Locked`，导致协议为无真实社区共识的死池铸造杠杆债务 `uAsset`、污染生态发现流并放大解锁结算阶段触及 `settlementDustStates` 边界的风险。
2. **仅排除成盘门槛后的共享 `debtCap` 挤占与零损期权风险**：若仅将 Credit 排除出成盘门槛而不约束单 Verse 的 Credit 债务占比，由于创世失败时 Credit 100% 退回，大户归集（或热门盘散户蜂拥投入）免费 Credit 可在 `totalNormalFunds <= minTotalFund` 期间一次性填满整个 `debtCap`，导致真实 `leveragedGenesis` 全部 `revert DebtCapExceeded()`，并让攻击者以零 Credit 烧毁风险白嫖锁死热门盘全部初始杠杆份额。

## 2. 核心目标与设计原则

- **保持去中心化与无许可**：不对 `GenesisCredit` 增设人工 Verse 白名单或中心化审核，所有 Verse 继续适用统一的链上规则。
- **禁止纯 Credit 启动成盘**：任何 Verse 从 `Genesis` 进入 `Locked`（含 `flashGenesis` 提前成盘）必须有真实 `uAsset` 资金参与并达到 `minTotalFund` 门槛；纯 `GenesisCredit` 无法单独成盘。
- **零参与顺序依赖且防 Credit 独占 `debtCap`**：单 Verse 的 Credit 额度子上限锚定有效杠杆上限 `effectiveDebtCap`（而非当前已进场真实资金），保证从第 0 区块起即可自由投入 `GenesisCredit`（不阻塞早期冷启动体验），同时永久为真实 `leveragedGenesis` 保留独立额度；创世失败进入 `Refund` 时，真实资金、Preorder 与 `GenesisCredit` 继续按分栏原路全额退回。
- **pre-deployment 最佳实践接口**：在 `POLendUpgradeable` 与 `MemeverseLauncherUpgradeable` 暴露对称、完整、单一真源的只读查询接口，确保链上执行与链下预览（`preview == execution`）逐 wei 对齐、永不漂移。

## 3. 已定稿方案

### 3.1 整体约束架构（Launch Gate 真实资金门槛 + 挂钩 `effectiveDebtCap` 的 Credit 子上限）

采用两道正交、互补且无参与顺序依赖的链上约束：

1. **成盘门槛排除 `GenesisCredit`**：`Genesis -> Locked`（含 `flashGenesis` 提前成盘）仅统计真实 `uAsset` 资金（普通创世本金 + 真实杠杆利息），`totalCreditInterest` 不计入成盘门槛。
2. **单 Verse Credit 债务子上限（`creditDebtCapRatio`）**：在 `POLendUpgradeable` 维护 owner 可配比例 `creditDebtCapRatio`（bps，范围 `[0, 10000]`），限制单 Verse 经 Credit 推导出的杠杆债务不得超过当前有效总杠杆上限 `effectiveDebtCap` 的该比例。
   - 因 `debtCapBase = max(totalNormalFunds, minTotalFund) >= minTotalFund > 0`，即使盘内尚无任何真实资金（`totalNormalFunds == 0`），Credit 从第 0 区块即可投入至 `creditDebtCap`，**彻底规避传统「挂钩实时真实资金比例」方案的先后顺序阻塞**；
   - 当 `creditDebtCapRatio < 10000`（如默认 `5000` = 50%）时，真实 `leveragedGenesis` 始终享有至少 `(1 - creditDebtCapRatio)` 的受保护 `debtCap` 空间，彻底消除免费 Credit 占满 `debtCap` 导致的真实杠杆通道 DoS 与 100% 初始杠杆垄断；
   - 运维弹性：`creditDebtCapRatio == 0` 可一键暂停全市场新增 Credit 入金（不影响 `claimRefund` / `finalizeLeveragedGenesis` 与真实 `leveragedGenesis`）；`creditDebtCapRatio == 10000` 等价于不设独立子上限，无需合约升级即可平滑调整。

### 3.2 真实资金成盘门槛口径（A2 加总口径）

定义真实杠杆利息与真实创世资金如下（均为 18-decimal `uAsset` raw-unit）：

```text
totalRealLeveragedInterest = totalLeveragedInterest - totalCreditInterest
totalRealFunds             = totalNormalFunds + totalRealLeveragedInterest
meetMinTotalFund           = (totalRealFunds >= minTotalFund)
```

状态迁移规则统一收口为：

- **`Genesis -> Locked`**：`(verse.flashGenesis && meetMinTotalFund) || (currentTime > verse.endTime && meetMinTotalFund)`
- **`Genesis -> Refund`**：`currentTime > verse.endTime && !meetMinTotalFund`（即 `totalRealFunds < minTotalFund`）；若 `totalLeveragedDebt != 0`（包含纯 Credit 参与情形），仍调用 `IPOLend::markRefundable(verseId)`，保证 Credit 参与者可通过 `claimRefund` 全额取回托管的 `GenesisCredit`。
- **`minTotalFund` 活读语义不变**：仍在 `changeStage` 执行时刻读取 `fundMetaDatas[uAsset].minTotalFund`。

**选择 A2（加总口径）而非 A1（OR 口径）的决定性理由**：

1. **消除紧配置下 Credit 挤占锁死杠杆成盘轨道的悬崖效应**：在紧配置（`leveragedDebtFactor * interestRate == 1e36`）且 `totalNormalFunds <= minTotalFund` 时，杠杆总利息上限恰为 `minTotalFund`；若采用 A1（OR），只要投入 `1 wei` Credit 就会令真实杠杆利息上限跌破 `minTotalFund` 并永久锁死杠杆达标轨道，强迫靠普通创世凑满整笔 `minTotalFund`。在 A2（加总）下，`c` 额度 Credit 仅需 `c` 额度普通创世补齐，无悬崖效应；叠加 `creditDebtCapRatio` 后，真实杠杆通道始终保留确定可用空间。
2. **消除真实社区混合参与的边界割裂**：避免出现普通创世 `0.6x minTotalFund` + 真实杠杆利息 `0.6x minTotalFund`（用户真实投入 `1.2x`、建池深度远超 `1x`）却因双边单侧均未满 `1x` 而创世失败的反直觉结果。
3. **防刷门槛与下游数学不变量全部成立**：
   - 任何强行成盘的真实资金门槛恒为 `minTotalFund`（普通创世本金需锁仓 365 天，真实杠杆利息成盘即全额划转至 `protocolTreasury`）；
   - 因 `0 < interestRate <= 1e18`，恒有 `totalLeveragedDebt = floor(totalLeveragedInterest * 1e18 / interestRate) >= totalLeveragedInterest >= totalRealLeveragedInterest`，故成盘时必有 `totalGenesisFunds = totalNormalFunds + totalLeveragedDebt >= totalRealFunds >= minTotalFund`，主池最小深度与 `virtualAssets` 缓冲（`0.7% * minTotalFund * fundBasedAmount`）全部自动成立；
   - 因 `totalNormalFunds` 与 `totalRealLeveragedInterest` 均受 `MAX_SUPPORTED_TOTAL_GENESIS_FUNDS = type(uint128).max` 约束，二者相加在 `uint256` 下无溢出风险。

### 3.3 杠杆上限、Credit 子上限与 Preorder 口径

#### 3.3.1 总杠杆上限（`effectiveDebtCap`）与 `totalLeveragedDebt`（保持不变）

- `MemeverseLauncherUpgradeable::getDebtCapBaseByVerseId` 继续为 `max(totalNormalFunds, minTotalFund)`。不得将 `totalRealLeveragedInterest` 纳入 `debtCapBase`（因 `leveragedDebtFactor * interestRate >= 1e36`，纳入真实利息会形成正反馈自激循环，架空杠杆上限）。
- `totalLeveragedDebt`、`rawDebtCap`、`effectiveDebtCap = min(rawDebtCap, MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - totalNormalFunds)` 与聚合上限 `MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 继续按 `real + credit` 合计计算；`MIN_LEVERAGED_DEBT_PRODUCT` 联合校验保持不变。
- `POLendUpgradeable::finalizeLeveragedGenesis` 维持既有分流逻辑：当某 Verse 靠普通创世达标（`totalNormalFunds >= minTotalFund`）且杠杆侧仅有 Credit（`realInterest == 0, totalCredit > 0`）时，继续合法成盘——跳过国库转账、按合计利息 mint 杠杆债务并 burn 托管 Credit，且 `finalizeLeveragedGenesis` 仍不重复检查任何 debt cap。

#### 3.3.2 单 Verse Credit 债务子上限（新增）

- **配置与权限**：
  - `POLendStorage` 新增 `uint256 creditDebtCapRatio`（单位 bps，`BPS_BASE = 10000`，合法域 `0 <= creditDebtCapRatio <= 10000`；超出 `10000` revert `InvalidConfig()`）。
  - `POLendUpgradeable::initialize` 新增 `uint256 creditDebtCapRatio_` 显式初始化参数（与 `interestRate_`、`leveragedDebtFactor_` 一致，拒绝 `> 10000`；部署期默认推荐值 `5000` = 50%）。
  - 新增 `onlyOwner` setter：`setCreditDebtCapRatio(uint256 newRatio)`，校验 `newRatio <= BPS_BASE`（允许 `0` 与 `10000`），更新存储并触发 `event CreditDebtCapRatioChanged(uint256 oldRatio, uint256 newRatio)`。
  - **非追溯语义（与 `setLeveragedDebtFactor` 一致）**：调整 `creditDebtCapRatio` 仅影响处于 `None / Genesis` 且 Launcher 仍处 `Genesis` 的 market 后续 `leveragedGenesisWithCredit` 写入与容量预览，不追溯回滚已托管 Credit，不影响 `Locked / Settled / Refund` 的结算、退款或 claim。
- **计算与预检公式（防溢出且逐 wei 对齐）**：
  - 必须基于**钳制后的 `effectiveDebtCap`**（恒 `<= type(uint128).max`）计算，不得直接用可能饱和到 `type(uint256).max` 的 `rawDebtCap` 做乘法：
    ```text
    effectiveDebtCap          = min(rawDebtCap, MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - actualNormalFunds)
    creditDebtCap             = Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, BPS_BASE)
    nextTotalCreditInterest   = market.totalCreditInterest + creditAmount
    previewCreditDebt         = Math.mulDiv(nextTotalCreditInterest, 1e18, rate)
    require(previewCreditDebt <= creditDebtCap, CreditDebtCapExceeded())
    ```
  - **错误优先级**：`leveragedGenesisWithCredit` 先执行既有聚合预检（`actualNormalFunds > MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 或 `previewTotalDebt > MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - actualNormalFunds` revert `InvalidConfig()`；`previewTotalDebt > rawDebtCap` revert `DebtCapExceeded()`），通过后再执行 Credit 子上限预检（`previewCreditDebt > creditDebtCap` revert 新增错误 `CreditDebtCapExceeded()`），保持两条入口既有错误优先级一致，同时让调用方明确区分「总杠杆满额」与「仅 Credit 份额满额」。
  - **剩余可用 Credit 利息精确公式（与 `previewCreditDebt <= creditDebtCap` 逐 wei 等价）**：
    ```text
    maxTotalCreditInterest         = ((creditDebtCap + 1) * rate - 1) / 1e18
    remainingCreditSubCapInterest  = maxTotalCreditInterest > totalCreditInterest
                                     ? maxTotalCreditInterest - totalCreditInterest
                                     : 0
    remainingAdditionalCreditInterest = min(remainingAdditionalInterest, remainingCreditSubCapInterest)
    ```
    （因 `creditDebtCap <= type(uint128).max` 且 `1 <= rate <= 1e18`，`(creditDebtCap + 1) * rate` 恒在 `[1, 2^128 * 1e18]` 内，无下溢亦无溢出；当 `creditDebtCap == 0` 时 `maxTotalCreditInterest == 0`。）

#### 3.3.3 Preorder 容量（`preorderCap`，保持不变）

- `preorderCap` 继续基于 `totalNormalFunds + totalLeveragedDebt`（含 Credit 推导债务）计算，严格对齐成盘后主池 `70% * totalGenesisFunds` 实际 `uAsset` 深度。
- 若 Verse 最终因真实资金不足进入 `Refund`，Preorder 资金通过 `refundPreorder` 全额原路退回 `uAsset`，无坏账风险；前端与后端需在 Preorder 入口显眼展示真实资金成盘进度，避免用户被纯 Credit 撑出的预购额度误导。

### 3.4 链上接口与单一真源设计

#### 3.4.1 `POLendUpgradeable` / `IPOLend`

- **底层 `LendMarket` 存储不变**：继续存储 `(totalLeveragedInterest, totalCreditInterest)`，保持所有热点路径单次 SLOAD 最优，延续 `INV-21` 守恒约束 `totalLeveragedInterest >= totalCreditInterest`；`POLendStorage` 仅新增 `creditDebtCapRatio` 字段（合约尚在 pre-deployment，无存量升级包袱）。
- **新增配置 getter / setter / 事件 / 错误**：
  - `function creditDebtCapRatio() external view returns (uint256);`
  - `function setCreditDebtCapRatio(uint256 newRatio) external;`（`onlyOwner`）
  - `event CreditDebtCapRatioChanged(uint256 oldRatio, uint256 newRatio);`
  - `error CreditDebtCapExceeded();`
- **补齐对称利息三件套**：新增只读接口：
  ```solidity
  function getTotalRealLeveragedInterest(uint256 verseId) external view returns (uint256);
  ```
  内部返回 `market.totalLeveragedInterest - market.totalCreditInterest`（未注册 verse 与现有 `getTotalLeveragedInterest` / `getTotalCreditInterest` 一致返回 `0`），将 real/credit 差值推导单一收口在 `POLendUpgradeable` 内部。
- **扩展 `LeveragedDebtInfo` 一站式快照结构体**：
  ```solidity
  struct LeveragedDebtInfo {
      uint256 totalLeveragedInterest;
      uint256 totalRealLeveragedInterest;
      uint256 totalCreditInterest;
      uint256 totalLeveragedDebt;
      uint256 interestRate;
      uint256 debtCap;
      uint256 remainingAdditionalInterest;
      uint256 creditDebtCap;
      uint256 remainingAdditionalCreditInterest;
  }
  ```
  **`getLeveragedDebtInfo(verseId)` 状态语义矩阵**：
  - **未注册 market**（`market.interestRate == 0`）：保持 `revert InvalidState()`；
  - **所有已注册 `MarketState`**（`None` / `Genesis` / `Locked` / `Settled` / `Refund`，**无论 `settlementDustStates[uAsset].maxReserve` 是否为 `0`**）：
    - `totalLeveragedInterest = market.totalLeveragedInterest`（`None` 时为 `0`）；
    - `totalCreditInterest = market.totalCreditInterest`（`None` 时为 `0`）；
    - `totalRealLeveragedInterest = market.totalLeveragedInterest - market.totalCreditInterest`（`None` 时为 `0`）；
    - `totalLeveragedDebt = _totalLeveragedDebt(market)`（`None` 时为 `0`）；
    - `interestRate = market.interestRate`；
  - **四个容量字段**（`debtCap`、`remainingAdditionalInterest`、`creditDebtCap`、`remainingAdditionalCreditInterest`）：
    - 当且仅当 `(state == None || state == Genesis) && maxReserve > 0 && launcher.getStageByVerseId(verseId) == Stage.Genesis && actualNormalFunds < MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 时按 §3.3.1 / §3.3.2 实时计算；
    - 其他所有状态（`Locked` / `Settled` / `Refund`、Launcher 已离开 `Genesis`、`maxReserve == 0` 或 `actualNormalFunds >= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS`）下四个容量字段均返回 `0`。

#### 3.4.2 `MemeverseLauncherLib` / `MemeverseLaunchImpl` / `MemeverseLauncherUpgradeable` / `IMemeverseLauncher`

- **共享判定单一真源**：在 `MemeverseLauncherLib` 抽取统一的纯计算成盘进度与达标判定 helper（使用 Solidity 0.8 checked `+`，不复用带 `MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 上限 revert 的 `checkedTotalGenesisFunds`），同时供 `MemeverseLaunchImpl::_handleGenesisStage` 与 `MemeverseLauncherUpgradeable::getGenesisLaunchProgress` 复用，确保 `Stage.Genesis` 下链上执行与链下预览永不漂移。
- **Launcher 聚合进度只读接口**：在 `IMemeverseLauncher` 与 `MemeverseLauncherUpgradeable` 新增结构体与 view 函数：
  ```solidity
  struct GenesisLaunchProgress {
      uint256 totalNormalFunds;
      uint256 totalRealLeveragedInterest;
      uint256 totalRealFunds;
      uint256 minTotalFund;
      bool meetMinTotalFund;
  }

  function getGenesisLaunchProgress(uint256 verseId)
      external
      view
      returns (GenesisLaunchProgress memory progress);
  ```
  **分阶段行为语义**：
  - 未注册 `verseId`：经 `_versIdValidate(verseId)` `revert InvalidVerseId()`；
  - **所有已注册阶段（`Genesis` / `Locked` / `Refund` / `Unlocked`）**：均为**阶段无关的实时累计计算**（与 `previewPreorderCapacity`、`getDebtCapBaseByVerseId` 一致）——读取累计 `totalNormalFunds`、单次调用 `IPOLend::getTotalRealLeveragedInterest(verseId)` 并活读当前 `fundMetaDatas[uAsset].minTotalFund`，经 `MemeverseLauncherLib` 计算 `totalRealFunds = totalNormalFunds + totalRealLeveragedInterest` 与 `meetMinTotalFund = (totalRealFunds >= minTotalFund)`；
  - **非 `Genesis` 阶段语义说明**：因 `totalNormalFunds` 与 `totalRealLeveragedInterest` 为只增累计量且 `minTotalFund` 为全局活读配置，当 Verse 已离开 `Genesis` 且 owner 后续变更 `setFundMetaData` 时，`minTotalFund` 与 `meetMinTotalFund` 反映的是**当前全局配置下的实时比较值**，而非冻结的历史成盘结果；消费方判断历史终态须以 `getStageByVerseId(verseId)` 为准。
- **`MemeverseLaunchImpl::_handleGenesisStage`**：改为调用 `IPOLend::getTotalRealLeveragedInterest(verseId)` 并通过共享 helper 判定 `meetMinTotalFund`；同时继续读取 `getTotalLeveragedDebt(verseId)` 用于 `finalizeLeveragedGenesis` / `markRefundable` 与四池部署。

#### 3.4.3 事件面

- 创世参与、成盘、退款与烧毁的既有业务事件（`Genesis`、`LeveragedGenesis`、`LeveragedGenesisWithCredit`、`ChangeStage`、`LeveragedGenesisFinalized`、`CreditBurned`、`CreditRefunded`）保持签名不变；
- 仅在 `IPOLend` 新增配置变更事件 `CreditDebtCapRatioChanged(uint256 oldRatio, uint256 newRatio)`。

## 4. 关键不变量与验收边界

1. **纯 Credit 不可成盘不变量**：无论 `totalCreditInterest` 多大（即使 `creditDebtCapRatio == 10000` 且填满 `debtCap`），只要 `totalNormalFunds + totalRealLeveragedInterest < minTotalFund`，`changeStage` 在 `endTime` 前必 revert `StillInGenesisStage`（含 `flashGenesis == true`），在 `endTime` 后必进入 `Refund`。
2. **纯 Credit 失败全额可退**：上述纯 Credit Verse 在 `endTime` 后经 `changeStage` 进入 `Refund` 时，因 `totalLeveragedDebt != 0`，Launcher 必须调用 `POLendUpgradeable::markRefundable`，Credit 参与者可通过 `claimRefund` 100% 取回托管的 `GenesisCredit`。
3. **A2 真实资金加总达标**：
   - 纯普通创世（`totalNormalFunds >= minTotalFund, totalRealLeveragedInterest == 0`）可成盘；
   - 纯真实杠杆创世（`totalNormalFunds == 0, totalRealLeveragedInterest >= minTotalFund`）可成盘；
   - 混合真实资金（`totalNormalFunds < minTotalFund && totalRealLeveragedInterest < minTotalFund && totalNormalFunds + totalRealLeveragedInterest >= minTotalFund`）可成盘（含 `flashGenesis == true` 提前触发）；
   - 混合真实资金 + 合法额度 Credit（满足总 `debtCap`、聚合上限与 `creditDebtCap`）可成盘，且 `realInterest` 清扫国库、`totalCreditInterest` 执行 burn、`totalLeveragedDebt` 按合计 mint。
4. **纯 Normal 达标 + 纯 Credit 杠杆合法成盘**：`totalNormalFunds >= minTotalFund`、`totalRealLeveragedInterest == 0`、`totalCreditInterest > 0`（满足 `creditDebtCap`）时，可正常进入 `Locked`，`finalizeLeveragedGenesis` 跳过国库转账、按 `totalCreditInterest` 推导债务 mint 并精确 burn 托管 Credit。
5. **Credit 子上限不变量（零顺序依赖、防挤占 DoS、逐 wei 预览对齐）**：
   - `totalNormalFunds == 0` 时，只要 `creditDebtCapRatio > 0`，`leveragedGenesisWithCredit` 可立即投入至 `creditDebtCap`，不依赖真实资金先行入场；
   - 任意时刻新增 `leveragedGenesisWithCredit` 必满足 `floor((totalCreditInterest + creditAmount) * 1e18 / rate) <= Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, BPS_BASE)`，超出时 revert `CreditDebtCapExceeded()`（聚合上限 / 总 `debtCap` 违例仍按既有优先级先 revert `InvalidConfig()` / `DebtCapExceeded()`）；
   - 当 `creditDebtCapRatio < 10000` 且 Credit 填满 `creditDebtCap` 时，真实 `leveragedGenesis` 仍可继续投入剩余 `(effectiveDebtCap - creditDebtCap)` 对应的真实利息，不会被 Credit DoS；
   - `creditDebtCapRatio == 0` 拒绝一切新增 Credit 入金但不影响真实 `leveragedGenesis`、`claimRefund` 与 `finalizeLeveragedGenesis`；下调 `creditDebtCapRatio` 低于已有 Credit 债务时不追溯 revert，后续 `finalizeLeveragedGenesis` 正常放行；
   - 逐 wei 对齐：在任意活跃 `Genesis` 状态下，传入 `creditAmount == remainingAdditionalCreditInterest`（非零时）必满足所有容量预检，传入 `remainingAdditionalCreditInterest + 1` 必按优先级因 `InvalidConfig()`（聚合上限）、`DebtCapExceeded()`（总杠杆上限）或 `CreditDebtCapExceeded()`（Credit 子上限）之一回滚。
6. **只读接口一致性与定义域边界（`preview == execution`）**：
   - 任意 `verseId` 上，`POLendUpgradeable::getTotalRealLeveragedInterest(verseId) == getTotalLeveragedInterest(verseId) - getTotalCreditInterest(verseId)`（未注册时三者均返回 `0`）；
   - **对已注册 market（`market.interestRate != 0`）**，`getLeveragedDebtInfo(verseId)` 返回的 `totalRealLeveragedInterest`、`totalCreditInterest` 与上述 getter 恒等（未注册时 `getLeveragedDebtInfo` 保持 `revert InvalidState()`）；
   - **在 `Stage.Genesis` 状态下**，`MemeverseLauncherUpgradeable::getGenesisLaunchProgress(verseId).meetMinTotalFund` 与 `changeStage(verseId)`（`_handleGenesisStage`）内部的资金达标判定完全一致（实际 `changeStage` 进入 `Locked` 另受 `flashGenesis || block.timestamp > endTime` 以及 `totalCreditInterest > 0` 时的 `INV-27` `GenesisCredit` 暂停状态约束）。
7. **下游口径回归隔离**：`getDebtCapBaseByVerseId`、总 `debtCap`、`remainingAdditionalInterest`、`totalLeveragedDebt` 与 `previewPreorderCapacity` / `preorder` 的既有公式与边界行为保持不变。

## 5. 跨仓联动与落地清单

### 5.1 本仓（`Memeverse`）落地范围

- **合约与接口**：
  - `src/polend/interfaces/IPOLend.sol`、`src/polend/POLendUpgradeable.sol`：
    - `POLendStorage` 新增 `creditDebtCapRatio`，`initialize` 新增 `creditDebtCapRatio_` 参数，新增 `creditDebtCapRatio()`、`setCreditDebtCapRatio(uint256)`、`CreditDebtCapRatioChanged` 与 `CreditDebtCapExceeded`；
    - `leveragedGenesisWithCredit` 接入基于 `effectiveDebtCap` 的 Credit 子上限预检；
    - 新增 `getTotalRealLeveragedInterest(uint256)`，扩展 `LeveragedDebtInfo` 结构体（含 `totalRealLeveragedInterest`、`totalCreditInterest`、`creditDebtCap`、`remainingAdditionalCreditInterest`）与 `getLeveragedDebtInfo(uint256)` 实现。
  - `src/verse/libraries/MemeverseLauncherLib.sol`：抽取共享的纯计算真实创世资金汇总与达标判定 helper。
  - `src/verse/interfaces/IMemeverseLauncher.sol`、`src/verse/MemeverseLauncherUpgradeable.sol`：新增 `GenesisLaunchProgress` 结构体与 `getGenesisLaunchProgress(uint256)` 只读接口。
  - `src/verse/MemeverseLaunchImpl.sol`：`_handleGenesisStage` 改用 `IPOLend::getTotalRealLeveragedInterest(verseId)` 与共享 helper 判定 `meetMinTotalFund`。
- **部署脚本与环境配置**：
  - `script/MemeverseScript.s.sol` 与 `.env.example`：为 `POLendUpgradeable.initialize` 传入 `POLEND_CREDIT_DEBT_CAP_RATIO`（默认推荐 `5000` bps = 50%），并补充部署就绪校验。
- **测试更新与新增**：
  - 翻转 `test/polend/POLendCreditPOLendIntegration.t.sol` 中旧策略用例（含更新其本地 `IntegrationLauncher.changeStage` 为 A2 加总 + `getTotalRealLeveragedInterest` + `markRefundable`）；
  - 重构两条受新规则直接影响的核心回归测试（严禁删减覆盖）：
    - `test/verse/MemeverseLauncherTripleAbsentSettlement.t.sol`：原 `_lockWithCreditOnly()` 路径不再可达，重构为纯真实 `leveragedGenesis` 建池（真实利息 100% 清扫至国库、`settlementDustStates` 仍获 0 注入），完整保留 settlement dust 缺口回归覆盖；
    - `test/verse/MemeverseLauncherGenesisThresholdRegression.t.sol`：调整夹具（使 `normal + realInterest < minTotalFund` 而 `normal + debt >= minTotalFund`），保留「推导债务不可充当成盘门槛」回归语义；
  - 同步更新 `test/verse/MemeverseLauncherViews.t.sol`（71 → 72 runtime selector 基线与 `MockPOLendForViews`）、`test/polend/POLend.t.sol`（含 `initialize` 新参数、`_getLeveragedDebtInfo` 9 元组解码与 `creditDebtCapRatio` 单测/fuzz）以及全部 POLend mock（`LauncherPOLendIntegrationMocks.sol`、`LauncherInvariantStubs.sol`、`LauncherLifecycleMocks.sol`、`LauncherPreorderIntegrationMocks.sol` 等）；
  - 新增成盘与子上限集成/不变量测试：覆盖 A2 混合达标（含 `flashGenesis`）、纯 Credit 拒盘与退款、纯 Normal + 纯 Credit 合法成盘、`creditDebtCapRatio` 边界（`0` / `5000` / `10000` / 下调不追溯 / Credit 满额时真实杠杆不阻塞）、`remainingAdditionalCreditInterest` 逐 wei 精确性，以及 `getGenesisLaunchProgress` 与 `changeStage` 的 `Stage.Genesis` 一致性。
- **生效规范同步（`docs/spec/**`、根文档与 ADR，按 harness doc-round 流程执行）**：
  - `docs/spec/polend/genesis.md`：更新 §3 成盘门槛公式为 A2 加总口径、补充 `creditDebtCapRatio` 子上限规则；撤销 §4.1 旧策略「Credit 计入启动门槛且可纯靠 Credit 推到 Locked」，替换为禁止纯 Credit 成盘与 Credit 子上限规则。
  - `docs/spec/polend/core.md`：更新 §6.2 `Genesis -> Refund` 条件、§6.3（移除「差值推导仅在 finalize treasury 清扫时用」）、§6.6（移除 Credit「参与 launch gate」）、§7（`LeveragedDebtInfo` 新结构体、子上限与 `remainingAdditionalCreditInterest` 精确公式及状态语义）与 §8（补充 `CreditDebtCapExceeded` 与 `setCreditDebtCapRatio` 的 `InvalidConfig` 错误语义）。
  - `docs/spec/polend/settlement-and-fees.md`：同步 `IPOLend` 运行时接口清单（含 `initialize` 新签名、`creditDebtCapRatio`、`setCreditDebtCapRatio`、`getTotalRealLeveragedInterest`）。
  - `docs/spec/verse/state-machines.md`：更新 §2.1 `Genesis -> Locked` / `Genesis -> Refund` 迁移条件表。
  - `docs/spec/verse/accounting.md`：更新创世门槛公式，并在 §2.4 公开预览接口补充 `getGenesisLaunchProgress(uint256)` 规范。
  - `docs/spec/verse/config-matrix.md`：更新 §2 `MemeverseLauncherUpgradeable.polend` 依赖行（改为 `getTotalRealLeveragedInterest`）、`fundMetaDatas` 活读列表（补充 `getGenesisLaunchProgress`），并新增 `POLendUpgradeable.creditDebtCapRatio` 配置行。
  - `docs/spec/invariants.md`：更新 `INV-21`（移除 Credit 参与 launch gate 的旧描述，补充「GenesisCredit 不计入成盘门槛、仅真实资金加总满足 `minTotalFund`，且单 Verse Credit 推导债务受 `creditDebtCapRatio` 约束」不变量条款）。
  - `docs/spec/events.md`、`docs/spec/access-control.md`、`docs/spec/upgradeability.md`：补充 `CreditDebtCapRatioChanged` 事件、`setCreditDebtCapRatio` 的 `onlyOwner` 权限边界及 `POLendUpgradeable.initialize` 新签名。
  - `docs/operations.md`：更新 §3.12（移除 credit 混栏导致 `launch gate` 错算的旧表述）及新增 `POLEND_CREDIT_DEBT_CAP_RATIO` 运维配置说明。
  - 其余命中 `.harness/policy.json` `spec_ownership` 与根文档清单的文件在 doc-round 时逐项给出 `update` / `no-update` 结论，并在 `docs/adr/` 新增一篇 ADR 记录本次不可逆经济规则与关键取舍（A2 加总 vs A1 OR、`debtCapBase` 排除真实利息防正反馈、挂钩 `effectiveDebtCap` 的 `creditDebtCapRatio` 无顺序依赖子上限）。

### 5.2 下游跨仓联动清单（分仓后续推进）

- **`OutrunBackend`（索引与进度口径，最小改动面）**：
  - `OutrunDapp` 子图 `Verse` 新增 `totalCreditInterest`（`handleLeveragedGenesisWithCredit` 单独累加）；`OutrunBackend` 同步 GraphQL 读取与 readiness probe 字段，不涉及合约 ABI 文件或直接调用 POLend / Launcher 新接口；
  - `verse_metrics` 仅新增 `credit_interest numeric(78,0) NOT NULL DEFAULT 0`（新迁移 `019_credit_interest.sql`）；创世进度切换为 `(genesis_raised + leverage_interest - credit_interest) / minTotalFund`，同步 `metrics/derive.ts`、`structure/thresholds.ts` 与写入、回填、对账链路；`price` lane、`verse_totals` 结构、`size_uasset` / `omni_raised` 公式保持不变；
  - 不新增 `totalRealFunds`、`meetMinTotalFund`、`remainingAdditionalCreditInterest` 或 `verse_totals.credit_interest` 持久化列：`totalRealFunds` 与 `meetMinTotalFund` 由下游 Dapp 从 `credit_interest` 与阈值派生，`remainingAdditionalCreditInterest` 由下游 Dapp 实时读 POLend `getLeveragedDebtInfo`；纯 Credit 行进度恒为 0，不会进入接近成盘推荐流。
- **`OutrunDapp`（前端展示与交互提示）**：
  - 同步新 ABI，创世主进度条切换为单一**真实资金成盘进度**（`totalRealFunds / minTotalFund`，明细拆解展示「普通创世本金 + 真实杠杆利息」），将 `GenesisCredit` 单独标注为「杠杆加速额度（不计入成盘门槛）」；
  - 杠杆创世输入面板读取 `getLeveragedDebtInfo(verseId)`：真付 `uAsset` 路径展示 `remainingAdditionalInterest`，Credit 路径展示 `remainingAdditionalCreditInterest`（及 `creditDebtCap` 占比上限）；
  - `flashGenesis` 按钮与倒计时提示以 `getGenesisLaunchProgress(verseId).meetMinTotalFund` **替换原有资金达标谓词**（继续配合现有 `stage == Stage.Genesis`、`verse.flashGenesis` 与 `endTime` 门控使用；注意若 `totalCreditInterest > 0` 且 `GenesisCredit` 处于 `INV-27` 应急暂停态，`changeStage` 会 revert）；
  - Preorder 参与面板保留现有 `previewPreorderCapacity` 容量读取，并在 `totalRealFunds < minTotalFund` 时提示当前真实资金尚未达标（若到期未达标将全额退回 `uAsset`）。
- **`OutrunBook`（对外文档）**：
  - 更新 Memeverse 创世机制与 `GenesisCredit` 说明：明确「成盘门槛仅统计真实 `uAsset` 投入（普通创世本金 + 真实杠杆利息），`GenesisCredit` 仅用于放大杠杆规模且单 Verse 受 `creditDebtCapRatio` 上限保护（为真实杠杆参与者保留空间）、不可单独触发成盘，创世失败全额原路退回」。
