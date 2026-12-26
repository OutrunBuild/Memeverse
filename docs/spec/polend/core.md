# POLendUpgradeable Core

## 1. 文档定位

`polend/` 目录是 `POLendUpgradeable` 与 Memeverse 集成后的唯一产品真源（导航见 [polend/README.md](README.md)）。本文件承载整体定义：模块边界、POLendUpgradeable 状态、债务推导、错误语义、互斥关系；具体流程由同目录 genesis.md / pt-yt-splitter.md / settlement-and-fees.md 分担。

POLendUpgradeable 定义产品语义、资金流、状态边界、结算规则和接口职责。实现、测试、计划与开发辅助文档都必须服从 POLendUpgradeable 规格。

本文档不描述“当前代码已实现”的状态。

## 2. 核心目标

`POLendUpgradeable` 的核心目标是给 `Memeverse` 创世增加杠杆创世能力。

杠杆创世不是通用借贷。用户在 `Genesis` 阶段支付利息，协议在成功进入 `Locked` 时按该 verse 固定利率 mint 对应 `uAsset` 参与创世。若创世失败进入 `Refund`，杠杆用户只取回自己支付的利息，不发生 `uAsset` mint。

每个 verse 独立绑定自己的 `uAsset`。该 verse 的利息收取、杠杆 mint、退款、fee、PT 兑付、YT 兑付、全局结算都只能使用该 verse 绑定的 `uAsset`。

## 3. 核心术语

| 术语 | 含义 |
|---|---|
| `uAsset` | 统一记账资产，也是利息、mint、债务偿还和 PT 兑付的计价资产 |
| `memecoin` | verse 的项目代币 |
| `POL` | Proof of Liquidity，创世流动性证明 |
| `PT` | Principal Token，本金凭证，按 verse 固定 backing ratio 兑付 `uAsset` |
| `YT` | Yield Token，收益凭证 |

关键关系：

- raw-unit identity：`POL raw = main pool LP raw`，`PT raw = POL raw`，`YT raw = POL raw`
- `1 raw PT` 不等于 `1 raw uAsset`。每个 verse 在 `Locked` / 四池初始化时由 `Launcher` 一次性记录固定 PT backing ratio：
  - `mainUAssetFunds` 是主池 bootstrap budget，不是 PT backing truth
  - `ptBackingNumerator = actualMainUAssetUsed`
  - `ptBackingDenominator = main pool LP / POL raw amount actually minted at launch`
  - `uAssetBacking = Math.mulDiv(ptAmount, actualMainUAssetUsed, mainPoolPOLAmount)`
- `YT` 代表 `Splitter` 结算池内对应 `POL collateral` 的收益权益：兑付时按比例获得 `settlementUAsset` 中扣除 PT 准备金后的剩余 `uAsset` 以及全部 `settlementMemecoin`，不覆盖 `POLendUpgradeable` 残值，也不天然代表全部创世剩余资产
- `POL` 被 split 后成为 `Splitter` 托管的 `POL collateral`
- `Unlocked` 后，`POL collateral` 统一结算成 `settlementUAsset + settlementMemecoin`

## 4. 模块边界

`POLendUpgradeable` 与 `POLSplitterUpgradeable` 是四池模式的必配模块。

`Launcher` 不支持 `polend=0`、`polSplitter=0` 或任何未接入 `POLendUpgradeable / POLSplitterUpgradeable` 的降级模式。

### 4.1 Launcher

`Launcher` 负责：

- verse 生命周期编排
- 普通创世资金托管与退款
- preorder 资金托管、首笔交易与 vesting
- 四池部署
- 普通初始 `YT` 托管与发放
- 普通辅助池 LP 领取
- 普通辅助池 fee 记账与领取
- 辅助池 fee 捕获与 DAO governor 分发编排
- `Locked -> Unlocked` 编排以 [settlement-and-fees.md §4](settlement-and-fees.md) 为唯一权威顺序
- 本链与异链 `YieldDispatcherUpgradeable / OFT` 分发路径

### 4.2 POLendUpgradeable

`POLendUpgradeable` 负责：

- 杠杆创世 market 注册
- 固定 market 利率
- 杠杆利息托管（包括真付 `uAsset` 利息与 GenesisCredit 抵扣的 credit 利息）
- 成功时 mint 杠杆 `uAsset`
- 成功时把真付部分（realInterest = `totalLeveragedInterest - totalCreditInterest`）的杠杆利息全额清扫至 `protocolTreasury`；credit 部分无 token 流入，跳过 treasury 清扫
- 成功时 burn 托管的该 verse 对应 GenesisCredit（量 = 该 verse `totalCreditInterest`）
- 杠杆退款（real 用户退 `uAsset`、credit 用户退 GenesisCredit，两套账本隔离）
- 杠杆初始 `YT` 托管与发放（real 与 credit 参与合计切分）
- 杠杆残值记账与领取
- settlement dust reserve 预留与手动注入
- 按 `uAsset` 维度记录系统债务
- 杠杆侧全局结算与债务偿还
- settle 前杠杆侧 PT fee 预兑付
- settle 时预兑付 PT fee backing 的 repay
- 维护 `GenesisCreditRegistry` 地址指针（用于按 `uAsset` 查 GenesisCredit 地址）

`POLendUpgradeable.protocolTreasury` 接收全部真付部分杠杆利息（realInterest = `totalLeveragedInterest - totalCreditInterest`）、Launcher over-capacity funding excess 以及其他明确归 treasury 的杠杆利息收入。该产品术语映射到当前实现 getter/storage `treasury()` / `treasury`，不要求 ABI 重命名。它不是 Memeverse DAO governor，不是 `yieldVault`，也不接收主池 fee 或辅助池 fee。

`POLendUpgradeable` 维护按 `uAsset` 维度复用的全局 settlement dust reserve。该 reserve 主要用于 `executeGlobalSettlement` 中补足有上限的整数舍入缺口（INV-07A Accepted Risk 下 `MemeverseLiquidityImpl._removeLeveragedAuxiliaryLiquidity` 固定 `0,0` 产生的有界价格缺口亦由该 reserve 有界覆盖，仍受 `maxReserve` 与 `deficit <= reserveBeforeSettlement` 约束），不是无界坏账兜底池，不参与用户残值分配；成功 settlement 后只扣减实际消耗量，未消耗余额继续留在全局池中。

### 4.3 POLSplitterUpgradeable

`POLSplitterUpgradeable` 负责：

- per-verse 初始化 `PT / YT`
- `split / merge`
- `settle`
- `preRedeemPTFee` 的 PT burn 与 `preRedeemedPT` 记录
- `redeemPT / redeemYT`

`POLSplitterUpgradeable` 不负责普通创世、杠杆退款、杠杆残值、preorder 或跨链发送。

## 5. 市场注册与利率

`POLendUpgradeable` 有全局默认利率：

```text
defaultInterestRate
```

约束：

```text
0 < defaultInterestRate <= 1e18
```

`defaultInterestRate` 是一次性创世利息比例，不是年化利率。

`setDefaultInterestRate(newRate)` 只影响未来新注册 verse，不影响任何已注册 market。setter 必须用当前 `leveragedDebtFactor` 与 `newRate` 校验默认配置仍满足杠杆约束，保证后续注册可用。

`Launcher.registerMemeverse` 必须在同一交易内调用：

```text
POLendUpgradeable.registerLendMarket(verseId)
```

`registerLendMarket` 只能由 `Launcher` 调用，每个 `verseId` 只能调用一次。

已注册判断使用 `market.uAsset != address(0)`。注册时从 `Launcher` 读取的 verse `uAsset` 必须非零；若为零，`registerLendMarket` revert `ZeroInput`，不创建 market。

`registerLendMarket` 还必须要求该 `uAsset` 已完成全局 reserve 配置：

```text
settlementDustStates[uAsset].maxReserve > 0
```

未配置 reserve 的 launch-supported `uAsset` 不是有效运行态，必须在 market 注册阶段直接拒绝，而不是延后到杠杆创世或 settlement 流程。

注册时：

- 从 `Launcher` 读取该 verse 的 `uAsset`
- 复制当前 `defaultInterestRate` 到 `market.interestRate`
- 设置 `market.state = None`
- 不初始化 `PT / YT`
- 不记录 `POL`
- 不记录 `PT`
- 不存储 `totalLeveragedDebt`

`market.interestRate` 注册后固定不变。

## 6. POLendUpgradeable 状态

### 6.1 Market

`getLendMarket(verseId)` 返回的 market 字段为：

```solidity
struct LendMarket {
    address uAsset;
    address yt;
    uint256 interestRate;
    uint256 totalLeveragedInterest;  // real + credit 合计（见 §6.3）
    uint256 totalCreditInterest;     // credit 利息累计（见 §6.3）
    uint256 totalLeveragedYT;
    MarketState state;
    address creditToken;             // 缓存 verse uAsset 对应的 GenesisCredit 地址（见 INV-21 约束 8）
}
```

`POLendUpgradeable` 不在 `LendMarket` 中保存：

- `pt`
- `pol`
- `totalLeveragedDebt`
- `availableLaunchLiquidity`

### 6.2 Market 状态

```solidity
enum MarketState {
    None,
    Genesis,
    Locked,
    Settled,
    Refund
}
```

`None` 表示 market 已注册但无人参与杠杆创世。

第一笔 `leveragedGenesis` 或 `leveragedGenesisWithCredit` 成功存入利息后，market 从 `None` 进入 `Genesis`。

纯普通创世成功后，market 保持 `None`，不进入 `Locked / Settled / Refund`。

`claimRefund / claimLeveragedYT / claimResidual` 对 `state == None` revert `InvalidState`。

`Genesis → Refund` 的触发条件：创世阶段结束时 `totalRealFunds = totalNormalFunds + (totalLeveragedInterest - totalCreditInterest) < minTotalFund`（A2 真实资金加总口径，见 [genesis.md §3](genesis.md)），且 `market.state == Genesis`（有人参与杠杆创世，含纯 `GenesisCredit` 参与情形）。`Launcher.changeStage` 在此条件下调用 `POLendUpgradeable.markRefundable(verseId)`（确保纯 Credit 参与者亦可通过 `claimRefund` 全额退回托管的 `GenesisCredit`）。若 `market.state == None`（无杠杆参与），不调用 `markRefundable`。

### 6.3 用户杠杆状态

用户级杠杆利息按来源分两栏存储：

```solidity
mapping(uint256 verseId => mapping(address user => uint256)) leveragedInterestPaid;    // leveragedGenesis 路径真付的 uAsset 利息
mapping(uint256 verseId => mapping(address user => uint256)) creditInterestPaid;  // GenesisCredit 抵扣利息（leveragedGenesisWithCredit 路径）
```

real 与 credit 两栏独立累加，不互相扣减；同一用户对同一 verse 可同时累积两栏。

market 级累计字段：

```solidity
uint256 totalCreditInterest;  // 该 verse 累计的 credit 利息（creditInterestPaid 在 market 维度的合计）
```

`market.totalLeveragedInterest` 存储 real + credit 合计；real 部分用差值推导：

```text
realInterest = market.totalLeveragedInterest - market.totalCreditInterest
```

`totalCreditInterest` / `totalLeveragedInterest` 都是只增累计量，refund 路径不扣减，并用 `refundClaimed` 防重复。`markRefundable` 与 `finalizeLeveragedGenesis` 都 `require market.state == Genesis` 并分别迁移到 `Refund` / `Locked` 终态（状态机互斥），同一 verse 的 refund 与 finalize 不会都发生，故 `totalCreditInterest` 在 finalize 时刻仍精确等于该 verse 未退走的 GenesisCredit 托管量。

`leveragedInterestPaid` 存储 real 部分，与 `creditInterestPaid` 分栏；对外 view `totalInterestPaid(verseId, user)` 返回 real+credit 合计，与 `getUserLeveragedDebt` 合计口径一致。real 部分用 `totalLeveragedInterest - totalCreditInterest` 差值推导，统一收口在 `POLendUpgradeable.sol::getTotalRealLeveragedInterest` 与 `LeveragedDebtInfo.totalRealLeveragedInterest` 中，用于成盘门槛判定（A2 加总口径）与 finalize treasury 清扫。

per-verse `totalCreditInterest` 必须独立记账的原因：POLendUpgradeable 对某 uAsset 的 GenesisCredit 托管余额是该 uAsset 所有 verse 的 credit 利息合计（混池），finalize verse X 时 burn 的量必须精确等于 verse X 的 `totalCreditInterest`，不能动 verse Y 的份额。

用户杠杆位置由两栏累计利息推导；用户可多次参与杠杆创世，两栏各自持续累加。

### 6.4 残值状态

`ResidualState` 只保存初始总残值：

```solidity
struct ResidualState {
    uint256 residualUAsset;
    uint256 residualMemecoin;
}
```

用户 claim 后不递减这两个基数，只用 `residualClaimed` 防止重复领取。

### 6.5 Claim 状态

语义上保留三类独立 claim 状态：

- `refundClaimed`
- `leveragedYTClaimed`
- `residualClaimed`

三类状态在本文档中视为独立 bool 语义；实现层可将其压缩为位图等内部表示，只要对外行为与三个独立 bool 等价即可。

### 6.6 按 uAsset 维度的系统债务

`POLendUpgradeable` 必须按 `uAsset` 维度保存系统债务：

```text
globalDebtByUAsset[uAsset]
```

不保留单一 `globalTotalDebt` 产品语义，不把不同 `uAsset` 的债务混成名义总数。

对外 view：

```text
getTotalDebtByUAsset(uAsset)
```

不需要 `getTotalDebt()` 返回所有 `uAsset` 债务的名义总和。

`globalDebtByUAsset[uAsset]` 与 `uAsset.mintingStatusTable[POLendUpgradeable].amountInMinted` 保持一致口径：

- POLendUpgradeable mint 增加对应 `uAsset` 债务
- POLendUpgradeable repay 减少对应 `uAsset` 债务

`Genesis` 阶段的推导债务不计入 `globalDebtByUAsset`。

D mint 量始终基于 `totalLeveragedInterest`（real + credit 合计）按固定利率推导，credit 路径与正常路径口径一致；`globalDebtByUAsset[uAsset]` 在 `finalizeLeveragedGenesis` 时按合计债务增加，不区分来源。credit 利息同样受 `debtCap` + aggregate `MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 约束（见 §7），并另受单 Verse Credit 债务子上限 `creditDebtCapRatio` 约束（见 [genesis.md §3 / §4.1](genesis.md)），不引入额外 uAsset 通胀上限放松。

单位一致性前提：`market.totalCreditInterest` 能与真付 `uAsset` 利息 raw-unit 同栏并入 `totalLeveragedInterest`、参与 debt 推导 / YT / residual 分配（注意：Credit 不计入成盘门槛，见 [genesis.md §3](genesis.md)），前提是 GenesisCredit 与该 verse `uAsset` 同为 18-decimal raw-unit 会计口径。Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`（revert `IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`，见 [config-matrix.md §2](../verse/config-matrix.md)）。作为纵深防御，`GenesisCreditRegistry.sol::deployCredit` 继续校验 `uAsset.decimals() == 18`（revert `InvalidUAssetDecimals`），`POLendUpgradeable.sol::leveragedGenesisWithCredit` 在该 verse 首次解析 credit token 的流程内（经 `creditOf(uAsset)` 取得地址后、写入 `market.creditToken` 缓存前）继续校验 `uAsset` 与 GenesisCredit 均为 18 decimals，不满足时 revert `CreditDecimalsMismatch`（见 §8）。

### 6.7 Settlement dust reserve

`POLendUpgradeable` 必须按 `uAsset` 维度维护全局 settlement dust reserve：

```solidity
struct SettlementDustState {
    uint128 reserve;
    uint128 maxReserve;
}

mapping(address uAsset => SettlementDustState) settlementDustStates;
```

其中：

- `reserve` 是 `POLendUpgradeable` 当前持有、可用于 bounded settlement deficit 的该 `uAsset` 全局 reserve 余额
- `maxReserve` 是该 `uAsset` 全局 reserve 总上限，不是单 verse 上限，不是单次 settlement 上限

本文中的 launch-supported `uAsset` 指注册中心允许用于新 verse 注册 / launch 的 supported `uAsset`。治理 / 运维不得把某 `uAsset` 开放为 launch-supported，除非 Launcher 募资参数和 POLendUpgradeable settlement dust reserve 都已配置完成。

所有 launch-supported `uAsset` 都必须先配置 `maxReserve > 0`。POLendUpgradeable 不通过 `fundMetaDatas` 等募资参数推断 supported 状态；owner 必须显式调用：

```text
setMaxSettlementDustReserve(address uAsset, uint128 maxReserve)
```

setter 规则：

- `uAsset != address(0)`
- `maxReserve > 0`
- 若下调上限，必须满足当前 `reserve <= maxReserve`

生命周期约束（运维 / 治理须知）：

- `maxReserve` 不允许归零或禁用：`maxReserve == 0` 在 `POLendUpgradeable.sol::setMaxSettlementDustReserve` 中被 `ZeroInput` 拒绝，并被 `POLendUpgradeable.sol::registerLendMarket`、`POLendUpgradeable.sol::_debtCapacity` 与 `POLendUpgradeable.sol::fundSettlementDustReserve` 复用为「该 uAsset 未完成 reserve 配置」哨兵；不存在「已配置但禁用」状态。
- 下调上限允许，但不得低于当前已存 reserve（revert `InvalidConfig`）。
- reserve 余额是单向池：只经 `POLendUpgradeable.sol::fundSettlementDustReserve` 增加（Launcher bootstrap unused uAsset 自动注资或任意地址手动注入），只在 `POLendUpgradeable.sol::executeGlobalSettlement` 的 bounded deficit 消耗中减少；不存在主动取回 / sweep 路径，退役 uAsset 的未消耗 reserve 余额永久留在 `POLendUpgradeable`，唯一回收通道是协议升级。
- Launcher bootstrap 路径的 unused uAsset 自动注入无 opt-out：只要 bootstrap 残留非零即全额路由至 `fundSettlementDustReserve`，容量内进 reserve、超容部分进 treasury；excess 只覆盖新增资金，不回流存量。

`finalizeLeveragedGenesis` 必须把真付部分（realInterest）的杠杆利息全额清扫至 `protocolTreasury`。GenesisCredit 抵扣的 credit 利息没有对应 `uAsset` token 流入，不进入 treasury 清扫：

```text
realInterest = market.totalLeveragedInterest - market.totalCreditInterest
treasuryInterest = realInterest
```

`realInterest` 全额转入 `POLendUpgradeable.protocolTreasury`。该清扫不 mint，不增加 debt，不创建任何用户债权，不进 reserve。`realInterest` 是 real 部分；`CreditBurned.totalCreditInterest` 承载 credit 部分，二者合起来对应 `market.totalLeveragedInterest`。settlement dust reserve 的注入路径只有 Launcher bootstrap unused `uAsset`（`_handleBootstrapResiduals` → `fundSettlementDustReserve`）与手动 `fundSettlementDustReserve`，与 finalize treasury 清扫解耦。

`finalizeLeveragedGenesis` 还必须 burn POLendUpgradeable 托管的该 verse 对应 GenesisCredit，burn 量精确等于该 verse `market.totalCreditInterest`（混池 burn 安全性见 §6.3）。

唯一 public funding 入口为：

```text
fundSettlementDustReserve(address uAsset, uint256 amount)
```

规则：

- permissionless，任何地址都可调用
- `amount > 0`
- `settlementDustStates[uAsset].maxReserve > 0`
- 必须在 token transfer 前先读取 `capacity = maxReserve - reserve`
- 若 `msg.sender != Launcher`，必须在 transfer 前要求 `amount <= capacity`
- 若 `msg.sender == Launcher`，允许 over-capacity；credited 进入 reserve，`excess` 同交易转入 `protocolTreasury`
- 成功 funding 不产生 claim 权利，不进入残值
- 不受 pause 阻断；该入口只注入 `uAsset`，不产生 claim 权利，属于 unlock / repay 安全出口

Launcher 在 bootstrap liquidity deployment 后若发现 auxiliary pool actual spend 低于 desired budget 而留下 unused `uAsset`，必须调用该统一入口把该部分 unused `uAsset` 注入全局 reserve；若 reserve 已满，则 excess 进入 treasury。unused `memecoin` 必须 burn，不进入 reserve。该处理直接以实际执行结果为准，不依赖单独文档化的 bootstrap rounding-envelope accept/reject 规则，也不要求 auxiliary underspend 先满足额外的 backing / equality guard。Launcher 必须 emit `BootstrapUnusedAssetsHandled` 记录该 `verseId` 的 unused `uAsset` 与 burned `memecoin` 来源；POLendUpgradeable 的 `SettlementDustReserveFunded` 记录实际 reserve credited / treasury excess 结果。

## 7. 债务推导

每个 market 的总杠杆债务不存储，始终由固定利率和累计利息推导：

```text
totalLeveragedDebt = totalLeveragedInterest * 1e18 / market.interestRate
```

用户债务也不存储：

```text
userLeveragedDebt = userInterestPaid * 1e18 / market.interestRate
```

对称利息只读三件套：`getTotalLeveragedInterest(verseId)`、`getTotalCreditInterest(verseId)`、`POLendUpgradeable.sol::getTotalRealLeveragedInterest`（返回 `market.totalLeveragedInterest - market.totalCreditInterest`）。未注册 market（`interestRate == 0`）时三者均返回 `0`；`getLeveragedDebtInfo(verseId)` 未注册时仍 revert `InvalidState`。

debt view 状态矩阵：

| Market 状态 | `getTotalLeveragedDebt` | `getUserLeveragedDebt` | `debtCap` / `creditDebtCap` | `remainingAdditionalInterest` / `remainingAdditionalCreditInterest` |
| --- | --- | --- | --- | --- |
| 未注册（`interestRate == 0`） | revert | revert | revert | revert |
| `None` 且 Launcher verse 仍处于 `Genesis` | `0` | `0` | 正常计算 | 正常计算 |
| `None` 且 Launcher verse 已离开 `Genesis` | `0` | `0` | `0` | `0` |
| `Genesis` 且 Launcher verse 仍处于 `Genesis` | 推导值 | 推导值 | 正常计算 | 正常计算 |
| `Genesis` 且 Launcher verse 已离开 `Genesis` | 推导值 | 推导值 | `0` | `0` |
| `Locked` | 推导值 | 推导值 | `0` | `0` |
| `Settled` | 推导值 | 推导值 | `0` | `0` |
| `Refund` | 理论推导值 | 理论推导值 | `0` | `0` |

所有已注册 `MarketState`（`None / Genesis / Locked / Settled / Refund`，无论 `settlementDustStates[uAsset].maxReserve` 是否为 `0`），`getLeveragedDebtInfo(verseId)` 均填充 5 个累计与利率字段（`totalLeveragedInterest`、`totalRealLeveragedInterest`、`totalCreditInterest`、`totalLeveragedDebt`、`interestRate`；`None` 时各累计量为 `0`）。

四个容量字段（`debtCap`、`remainingAdditionalInterest`、`creditDebtCap`、`remainingAdditionalCreditInterest`）当且仅当 `(state == None || state == Genesis) && maxReserve > 0 && launcher.getStageByVerseId(verseId) == Stage.Genesis && actualNormalFunds < MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 时实时计算；其他所有情形下四个容量字段均返回 `0`，避免 view 层展示实际运行态会拒绝的可用容量。

`Refund` 状态下的 `getTotalLeveragedDebt(verseId)` 仍只是理论推导值，不代表真实已 mint 债务。只有成功执行 `finalizeLeveragedGenesis` 后，该 verse 的债务才进入真实系统债务。

`getLeveragedDebtInfo(verseId)` 只查询该 verse 的债务信息，与全局债务无关。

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

其中：

```text
rawDebtCap = fullPrecisionMulDiv(leveragedDebtFactor, max(totalNormalFunds, minTotalFund), 1e18)
aggregateDebtCap = MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - totalNormalFunds
debtCap = min(rawDebtCap, aggregateDebtCap)
totalRealLeveragedInterest = totalLeveragedInterest - totalCreditInterest
totalLeveragedDebt = totalLeveragedInterest * 1e18 / market.interestRate
creditDebtCap = Math.mulDiv(debtCap, creditDebtCapRatio, BPS_BASE)
```

`debtCap`（即有效杠杆上限 `effectiveDebtCap`）是当前可新增杠杆创世状态下的有效上限，已包含 aggregate genesis funds 上限；`rawDebtCap` 只表示 `leveragedDebtFactor` 推导出的原始上限。`creditDebtCap` 必须基于钳制后的 `debtCap`（恒 `<= type(uint128).max`）计算，不得直接乘以可能饱和至 `type(uint256).max` 的 `rawDebtCap`。`remainingAdditionalInterest` 表示在当前 `Genesis` 状态下还能新增的最大利息，使新增后的推导债务仍满足 `totalLeveragedDebt <= debtCap`；`remainingAdditionalCreditInterest` 表示还能通过 `leveragedGenesisWithCredit` 新增的最大 Credit 利息（同时受总上限与 Credit 子上限约束）。

精确计算：

```text
maxTotalLeveragedInterest = ((debtCap + 1) * market.interestRate - 1) / 1e18
if maxTotalLeveragedInterest <= totalLeveragedInterest:
    remainingAdditionalInterest = 0
else:
    remainingAdditionalInterest = maxTotalLeveragedInterest - totalLeveragedInterest

maxTotalCreditInterest = ((creditDebtCap + 1) * market.interestRate - 1) / 1e18
remainingCreditSubCapInterest = maxTotalCreditInterest > totalCreditInterest
    ? maxTotalCreditInterest - totalCreditInterest
    : 0
remainingAdditionalCreditInterest = min(remainingAdditionalInterest, remainingCreditSubCapInterest)
```

以上容量计算只在前述四项活跃条件同时成立时执行；否则四个容量字段均返回 `0`。

该公式与 `totalLeveragedInterest * 1e18 / market.interestRate` 及 `totalCreditInterest * 1e18 / market.interestRate` 的向下取整语义严格匹配（与 `previewCreditDebt <= creditDebtCap` 逐 wei 等价）。实现按 `((cap + 1) * rate - 1) / 1e18` 直接计算（等价于 `ceil((cap + 1) * rate / 1e18) - 1`，`X >= 1` 时恒等）；`rawDebtCap` 的饱和路径（`POLendUpgradeable.sol::_mulDiv1e18Saturating` 在精确商 ≥ `type(uint256).max` 时返回 `type(uint256).max`）在极端配置（如 `MemeverseLauncherUpgradeable.sol::minTotalFund > uint128.max`）下可触发，但该结果随后在 `POLendUpgradeable.sol::_debtCapacity` 中被 aggregate 钳制，最终 `creditDebtCap <= debtCap <= POLendUpgradeable.sol::MAX_SUPPORTED_TOTAL_GENESIS_FUNDS = uint128.max < uint256.max`，且 `1 <= rate <= 1e18`，故 `(cap + 1) * rate ≤ 2^128 * 1e18 < 2^256`，直接乘除无下溢亦无溢出（`creditDebtCap == 0` 时 `maxTotalCreditInterest == 0`），无需 `debtCap == type(uint256).max` 特殊分支；任何放宽 aggregate 上限的改动必须先重推本公式。

## 8. 错误语义

`InvalidState`：状态前置条件不满足。

`InvalidConfig`：配置前置条件不满足。

`POLendUpgradeable` 侧 `InvalidConfig` 使用场景：

- `registerLendMarket`：对应 `uAsset` 未完成全局 reserve 配置
- `fundSettlementDustReserve`：`uAsset` 未完成全局 reserve 配置
- `initialize / setLeveragedDebtFactor`：`leveragedDebtFactor > uint128.max * 1e18`
- `POLendUpgradeable.sol::initialize / POLendUpgradeable.sol::setCreditDebtCapRatio`：`creditDebtCapRatio > 10000`（`BPS_BASE`；允许 `0` 与 `10000`）
- `setMaxSettlementDustReserve`：下调上限低于当前已存 reserve（`state.reserve > maxReserve`）
- `POLendUpgradeable.sol::initialize / POLendUpgradeable.sol::setDefaultInterestRate`：`interestRate > 1e18`（利率上限）
- `POLendUpgradeable.sol::initialize / POLendUpgradeable.sol::setDefaultInterestRate / POLendUpgradeable.sol::setLeveragedDebtFactor`：`leveragedDebtFactor < minDebtFactor`（`factor == 0` 时先被 `ZeroInput` 拒绝——与 `setMaxSettlementDustReserve` 零值同约定，见 ZeroInput 清单）（`POLendUpgradeable.sol::_validateLeverageConfig` 守卫，即 `factor · rate < 1e36`；`registerLendMarket` 处调用同为防御性守卫，正常流程不可触发）
- `POLendUpgradeable.sol::leveragedGenesis / POLendUpgradeable.sol::leveragedGenesisWithCredit`：累计聚合上限预检条件见 [settlement-and-fees.md §10.2](settlement-and-fees.md)；违反聚合上限时 revert `InvalidConfig`（超出 `rawDebtCap` 另 revert `DebtCapExceeded`；`leveragedGenesisWithCredit` 通过上述两项后再超出 `creditDebtCap` 时 revert `IPOLend.CreditDebtCapExceeded`）

`POLendUpgradeable` 侧 `InvalidState` 使用场景：

- `registerLendMarket`：market 已注册；Launcher 返回的 verse `uAsset == address(0)` 时 `ZeroInput`
- `leveragedGenesis`：market 未注册或非 None/Genesis，Launcher verse 非 Genesis，`interestAmount == 0 || user == address(0)` 时 `ZeroInput`
- `leveragedGenesisWithCredit`：POLendUpgradeable 自身 `whenNotPaused` 修饰器先于函数体执行——暂停态下本入口恒 revert POLend 侧 `EnforcedPause`，优先于 `ZeroInput` 与 `CreditPayerMismatch`；函数体内 market 未注册或非 None/Genesis，Launcher verse 非 Genesis，`creditAmount == 0 || user == address(0)` 时 `ZeroInput`，`msg.sender != user` 时 revert `CreditPayerMismatch`（在 `ZeroInput` 之后、状态与 credit 子上限校验之前优先），该 `uAsset` 在 `GenesisCreditRegistry` 未部署对应 GenesisCredit（revert `NoCreditForUAsset`），或该 verse `uAsset` / 缓存的 GenesisCredit decimals 非 18（revert `CreditDecimalsMismatch`，仅在该 verse 首次解析 credit token 时触发）
- `markRefundable`：market 非 Genesis
- `finalizeLeveragedGenesis`：market 非 Genesis
- `recordLeveragedYT`：market 非 Locked 或已记录，`yt == address(0) || totalLeveragedYT == 0` 时 `ZeroInput`
- `preRedeemPTFee`：market 非 Locked，`ptAmount == 0 || mintTo == address(0)` 时 `ZeroInput`
- `executeGlobalSettlement`：market 非 Locked
- `claimRefund`：market 非 Refund，`to == address(0)` 时 `ZeroInput`
- `claimLeveragedYT`：market 非 Locked/Settled，`to == address(0)` 时 `ZeroInput`
- `claimResidual`：market 非 Settled，`to == address(0)` 时 `ZeroInput`
- `getLeveragedDebtInfo`：market 未注册
- `getUserLeveragedDebt`：market 未注册；`user == address(0)` 时 `ZeroInput`
- `getTotalDebtByUAsset`：`uAsset == address(0)` 时 `ZeroInput`

`POLendUpgradeable` 侧 `ZeroInput` 使用场景：

- `POLendUpgradeable.sol::setLeveragedDebtFactor`：`leveragedDebtFactor == 0`（先于 `InvalidConfig` 分支执行）
- `POLendUpgradeable.sol::setDefaultInterestRate`：`newRate == 0`
- `POLendUpgradeable.sol::setMaxSettlementDustReserve`：`uAsset == 0 || maxReserve == 0`
- `POLendUpgradeable.sol::preRedeemPTFee`：`ptAmount == 0 || mintTo == address(0)`
- `POLendUpgradeable.sol::burnPreRedeemedBacking`：`amount == 0`
- `POLendUpgradeable.sol::leveragedGenesis`：`interestAmount == 0 || user == address(0)`
- `POLendUpgradeable.sol::leveragedGenesisWithCredit`：`creditAmount == 0 || user == address(0)`
- `POLendUpgradeable.sol::initialize`：`interestRate_ == 0 || treasury_ == address(0) || launcher_ == address(0) || splitter_ == address(0) || creditFactory_ == address(0)`（`leveragedDebtFactor` 零值经 `_validateLeverageConfig` 拒绝，已由 `setLeveragedDebtFactor` 条目覆盖）
- `POLendUpgradeable.sol::setProtocolTreasury`：`newTreasury == address(0)`
- `POLendUpgradeable.sol::setCreditFactory`：`newFactory == address(0)`
- `POLendUpgradeable.sol::recordLeveragedYT`：`yt == address(0) || totalLeveragedYT == 0`
- `POLendUpgradeable.sol::fundSettlementDustReserve`：`amount == 0`（`uAsset` reserve 未配置分支为 `InvalidConfig`）
- `POLendUpgradeable.sol::claimRefund`：`to == address(0)`
- `POLendUpgradeable.sol::claimLeveragedYT`：`to == address(0)`
- `POLendUpgradeable.sol::claimResidual`：`to == address(0)`

`POLSplitterUpgradeable` 侧 `InvalidState` 等价错误：

- `recordPTBackingRatio`：verse 未 initialize（`InvalidClaim`）、已 settled（`AlreadySettled`）、存在 split 产生的未合并回零 collateral（`totalPOLCollateral != 0` → `InvalidClaim`）或 ratio 已记录（`InvalidClaim`）
- `split / preRedeemPTFee / redeemPT / redeemYT`（及 `ptAmount > 0` 的 `previewPTToUAsset`）：ratio 未记录；`previewPTToUAsset` 在 `ptAmount == 0` 时短路返回 0、不触 ratio 门（与下行 `previewRedeemYTUAsset` 的短路先例同构）
- `POLSplitterUpgradeable.sol::previewRedeemYTUAsset`：settle 前恒返回 0、不触 ratio；settle 后 ratio 未记录 → `InvalidClaim`
- `AlreadyUnlocked`：split/merge 时 verse 已 Unlocked 或 settle 已完成
- `NotUnlocked`：settle 时 verse 尚未 Unlocked
- `AlreadySettled`：重复 settle，或 preRedeemPTFee 时已 settled
- `NotSettled`：redeemPT/redeemYT 时尚未 settled
- `AlreadyDeployed`：`initializeVerse` 重复调用

`recordPTBackingRatio` 的 settled 与已有 split 检查均为防御性守卫：正常流程中不会触发（Launcher 在 Genesis→Locked 建池流程中于任何 split 前调用一次；`split / merge` 被 `_requirePTBackingRatio` 门控，ratio 未记录时即 revert，故先 split 后 record 不可达）；其作用是在 Launcher 调用逻辑异常时阻止对已 settled 或存在未合并回零 split collateral 的 verse 重复记录 backing ratio。

`GenesisCredit` / `GenesisCreditRegistry` / `GenesisCreditDistributor` 侧错误语义（受限 `mint`、owner-only 部署与双通道分发）：

GenesisCredit 侧（受限 `mint` + permissionless 自烧）：

- `ZeroAddress()`：`setMintCap` 时 `minter == address(0)`、`setCreditSink` 时 `sink == address(0)`，或 `mint` 时 `to == address(0)`。
- `ZeroInput()`：`mint(amount == 0)` 或 `burn(amount == 0)`。
- `MintCapExceeded(address minter, uint256 requested, uint256 remaining)`：`mint` 请求额超过调用方当前剩余累计铸币额度（`mintCap[msg.sender] > minted[msg.sender] ? mintCap[msg.sender] - minted[msg.sender] : 0`）；支持 `mintCap == 0` 与 `newCap <= minted` 封顶且无下溢/溢出。
- `EnforcedPause()`：GenesisCredit 处于 pause 状态时，所有 ERC20 状态变更路径（`transfer` / `transferFrom` / `mint` / `burn` / OFT send 侧 `_burn` 与 receive 侧 `_mint`，经 `_update` 全挡）revert；未 pause 时 `unpause` revert `ExpectedPause()`。`pause()` / `unpause()` 为 owner-only（继承 OZ `ERC20Pausable`，与 `setMintCap` / `setCreditSink` 同一权限面；`setMintCap` 与 `setCreditSink` 均不受 pause 阻断），pause 期间对 POLend credit 路径（`leveragedGenesisWithCredit` 托管 / `claimRefund` 退 credit / `finalizeLeveragedGenesis` burn）的阻断见 [genesis.md §4.1](genesis.md)。
- `CreditSinksNotConfigured()`：mint（含 `mint` 与 OFT 入站 `_credit`）时 sink 集为空（`creditSinkCount == 0`）；部署须先注册 sink（register-before-issue），空 sink 集时一切发行停机。暂停态下该错误不出现（`EnforcedPause` 优先）。
- `NonSinkTransfer(address from, address to)`：未暂停时，非 mint/burn 的非零移动两侧均非已注册 sink 时 revert（覆盖 `transfer` / `transferFrom`，含同地址自转）；零值移动与 burn（`to == address(0)`）豁免，POLend 托管/退回经 sink 一侧通过。
- `OFTRecipientMismatch(address sender, address recipient)`：`GenesisCredit.sol::send` 时 `SendParam.to != msg.sender`（burn 之前 revert，源端余额不变；暂停态下 `EnforcedPause` 优先）。
- `transferOwnership(address newOwner)`（覆盖 OZ `Ownable`）：非 `owner` 调用 revert `OwnableUnauthorizedAccount`，`newOwner == address(0)` revert `OwnableInvalidOwner`；成功时除调用 `super.transferOwnership(newOwner)` 外，同时原子执行 `endpoint.setDelegate(newOwner)`（LayerZero EndpointV2），使合约 `owner` 与该 endpoint delegate 保持一致（owner == delegate）。

GenesisCreditRegistry 侧（owner-only 部署）：

- `ZeroAddress()`：构造时 `lzEndpoint_` 为零地址（`owner_` 由 OZ Ownable 内部零地址校验）。
- `ZeroUAsset()`：`deployCredit` 时 `uAsset == address(0)`。
- `ZeroDelegate()`：`deployCredit` 时 `delegate == address(0)`。delegate 是 GenesisCredit 初始 owner / LayerZero admin delegate，零值时构造链由 OZ Ownable v5 构造器零地址校验先于 OAppCore 的 delegate 检查 revert `OwnableInvalidOwner(address(0))`；入口校验使失败清晰化（否则 owner 看到的是晦涩的 CREATE3 `INITIALIZATION_FAILED`）。
- `AlreadyDeployed()`：`deployCredit` 时该 `uAsset` 已部署（`registry[uAsset] != address(0)`）。
- `InvalidUAssetDecimals(uint8 actual, uint8 expected=18)`：`deployCredit` 时 `uAsset.decimals() != 18`。Launcher 已在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 18-decimal `uAsset`（`IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`），`GenesisCreditRegistry` 侧此校验与 `POLendUpgradeable` 侧 `CreditDecimalsMismatch` 一并保留作为纵深防御，保证固定 18-dec 的 credit 与 `uAsset` raw-unit 1:1 记账成立。

GenesisCreditDistributor 侧（双原语分发 + 两级暂停）：

- `createMerkleCampaign` / `createVoucherPool` 创建前均校验 `credit`：`credit != address(0)`（否则 `ZeroAddress()`）；`IERC20Metadata(credit).decimals() == 18`（否则 `InvalidCredit()`）；并以 `IGenesisCredit(credit).mintCap(address(this))`、`minted(address(this))`、`remainingMintCap(address(this))` 做接口探针，要求与饱和公式 `remaining == (cap > minted ? cap - minted : 0)` 一致（不一致 revert `InvalidCredit()`；无代码/返空目标在 `abi.decode` 处空数据 revert）。校验通过后 `credit` 永久锁定不可更改。
- `ZeroAddress()`：创建活动/池时 `credit == address(0)`、或领券时 `to == address(0)`。
- `RecipientMismatch(address account, address recipient)`：领券时 `to != msg.sender`（`to == address(0)` 先于本错误 revert `ZeroAddress()`）；两通道均适用，`to` 不在任一 EIP-712 签名摘要内。
- `InvalidCredit()`：`createMerkleCampaign` / `createVoucherPool` 时 `credit` 的 `decimals() != 18`，或 `mintCap(address(this))` / `minted(address(this))` / `remainingMintCap(address(this))` 接口探针失败或与饱和公式 `remaining == (cap > minted ? cap - minted : 0)` 不一致（无代码目标或调用返空导致 `abi.decode` 失败时为空数据 revert）。
- `ZeroInput()`：领券时 `amount == 0`、通道 B `voucherId == bytes32(0)`，或创建/更新通道 B 凭证池时 `maxClaimAmount == 0`。
- `InvalidTimeWindow(uint64 startTime, uint64 endTime)`：`startTime != 0 && endTime != 0 && startTime > endTime`。
- `InvalidSignerConfig()`：通道 A `requireSigner == true` 时 `signer == address(0)`、`requireSigner == false` 时 `signer != address(0)`，或通道 B `signer == address(0)`。
- `CampaignAlreadyExists(uint256 campaignId)` / `CampaignNotFound(uint256 campaignId)`：创建覆写已有 `campaignId`（`credit != address(0)`）或更新/领取不存在的活动。
- `CampaignPaused(uint256 campaignId)` / `CampaignNotStarted(uint256 campaignId, uint64 startTime)` / `CampaignEnded(uint256 campaignId, uint64 endTime)` / `MerkleRootNotSet(uint256 campaignId)` / `AlreadyClaimed(uint256 campaignId, address account)` / `InvalidProof()`：通道 A 活动暂停、未开窗、已过期、零根、重复领取或 Merkle Proof 校验失败。
- `PoolAlreadyExists(uint256 poolId)` / `PoolNotFound(uint256 poolId)`：创建覆写已有 `poolId` 或更新/领取不存在的凭证池。
- `PoolPaused(uint256 poolId)` / `PoolNotStarted(uint256 poolId, uint64 startTime)` / `PoolEnded(uint256 poolId, uint64 endTime)` / `VoucherAlreadyUsed(uint256 poolId, bytes32 voucherId)` / `ClaimAmountExceedsMax(uint256 amount, uint256 maxClaimAmount)`：通道 B 凭证池暂停、未开窗、已过期、凭证重放或单笔超限。
- `CapExceeded(uint256 requested, uint256 remaining)`：通道 A/B 请求额超过该活动/该池剩余 `cap`。
- `SignatureExpired(uint256 deadline)` / `InvalidSignature()`：EIP-712 签名已过期（`block.timestamp > deadline`）或签名恢复地址不等于当前 `signer`。
- 继承 OZ `ECDSA` 错误（经 `ECDSA.recoverCalldata`）：`ECDSAInvalidSignatureLength(uint256 length)`（签名长度非 65 字节）、`ECDSAInvalidSignatureS(bytes32 s)`（`s` 位于高位半区）、`ECDSAInvalidSignature()`（恢复地址为零地址）。malformed / 错误长度 / high-s / 零恢复地址签名按该三类错误 revert；`deadline` 过期或恢复地址不等于当前 `signer` 仍分别 revert `SignatureExpired` / `InvalidSignature`。
- `EnforcedPause()` / `ExpectedPause()`（OZ `Pausable`）：全局暂停态下 `claimMerkle`/`claimVoucher` revert `EnforcedPause()`（`onlyOwner` 配置/轮换/单池暂停不受全局暂停阻断）。

`SettlementDustReserveExceeded(uint256 amount, uint256 capacity)`：`fundSettlementDustReserve(address,uint256)` 的非 `Launcher` 调用者在 transfer 前请求金额超过剩余 capacity。

`SettlementDustInsufficient(uint256 deficit, uint256 availableReserve)`：`executeGlobalSettlement` 中 `recoveredUAsset < verseDebt`，且实际缺口超过当前 `uAsset` 全局 reserve 余额。该缺口超出可补偿 dust 边界，结算必须 revert。

统一使用 `InvalidClaim` 覆盖无份额或重复领取：

- `claimRefund`
- `claimNormalYT`
- `claimLeveragedYT`
- `claimResidual`
- `redeemAuxiliaryLiquidity`
- 普通 refund
- preorder refund
- `redeemYT`：`outstandingYT == 0`

统一 revert `InvalidClaim`。

`POLendUpgradeable` 与 `POLSplitterUpgradeable` 的重入锁使用 `ReentrancyGuardReentrantCall` 错误。

`ptAmount = 0` 时 `Launcher` / `POLendUpgradeable` 不应调用下游 `Splitter.preRedeemPTFee`；若直接触发 Splitter-only 防御路径，因换算 backing 为 0 而 revert `InvalidClaim`。

settled 后不应再走 `preRedeemPTFee`，而应由 `Launcher` 路由到 `redeemPT`。`preRedeemPTFee` 的 settled 检查不作为正常业务分支设计。`POLSplitterUpgradeable` 侧的 `AlreadySettled` 检查是防御性安全防线：正常流程中该检查不会触发（Launcher 在 `Locked` 时走 `preRedeemPTFee`，`Unlocked` 后走 `redeemPT`）；其作用是在 Launcher 路由逻辑异常时阻止 post-settle PT burn，防止不可逆资金损失。

### 8.1 GenesisCreditDistributor EIP-712 域与签名类型（canonical）

`GenesisCreditDistributor.sol` 使用 OZ `EIP712("GenesisCreditDistributor", "1")` 构造域：domain `name = "GenesisCreditDistributor"`、`version = "1"`，`chainId = block.chainid`、`verifyingContract = address(this)`。公开只读视图 `GenesisCreditDistributor.sol::domainSeparator` 返回当前域分隔符（与签名摘要所用域一致）。

Primary type 与 typehash 常量：

```text
MERKLE_CLAIM_TYPEHASH = keccak256("MerkleClaim(uint256 campaignId,address credit,address account,uint256 deadline)")
VOUCHER_CLAIM_TYPEHASH = keccak256("VoucherClaim(uint256 poolId,bytes32 voucherId,address credit,address account,uint256 amount,uint256 deadline)")
```

通道 A `claimMerkle` 仅在创建时锁定的 `requireSigner == true` 时校验 `MerkleClaim` 签名（`requireSigner == false` 时跳过签名与 `deadline` 校验）；通道 B `claimVoucher` 始终校验 `VoucherClaim` 签名。签名摘要为 EIP-712 `_hashTypedDataV4(structHash)`，由 `ECDSA.recoverCalldata` 恢复签名者；不合法签名错误见 §8 GenesisCreditDistributor 错误语义。

`requireSigner == false`（纯 Merkle 模式）的 `MerkleCampaign` 无 `chainId` / EIP-712 域绑定，`claimMerkle` 仅校验 `merkleRoot` 的 Merkle Proof 与本地 `claimed` 记账，因此**严格限定单链部署**：运维不得在多条链上以相同 `campaignId` / `merkleRoot` 配置纯 Merkle 活动（否则同一合格账户可在各链各领一次）；任何多链自选/多链分发活动**必须**使用 `requireSigner == true`（EIP-712 域绑定 `chainId` 与 `verifyingContract`，签名结构体绑定 `credit`、`campaignId` 与 `account = msg.sender`）。该边界为部署纪律并由 `requireSigner` 永久不可变约束；**失效闭合守卫（fail-closed）**：当同一 `campaignId` / `merkleRoot` 已在任一其他链上激活/登记，或本次配置后将出现在多于一条链上时，`OutrunBackend` 配置门禁与部署清单的人工核验项（`MemeverseScript.s.sol` 仅部署 registry/distributor，不校验 campaign/pool 配置；仓内无自动部署检查）**MUST** 拒绝配置 `requireSigner == false` 的纯 Merkle 活动（配置/部署清单侧硬拒绝，不依赖链上强制），详见 [INV-33](../invariants.md)。

**`merkleRoot` 原地替换不撤销旧许可**：同一 `campaignId` 经 `setMerkleCampaignRoot` 原地替换 `merkleRoot` 后，此前已签发的 EIP-712 `MerkleClaim` 许可对未变更的 `(account, amount)` 在 `deadline` 内仍有效（新 `merkleRoot` 仅决定 Merkle Proof 集合）；如需使旧许可失效，必须轮换 `signer`（`setMerkleCampaignSigner`）或改用新的 `campaignId` 创建活动。

## 9. 互斥关系

普通侧：

- `refund` 只在 `Refund`
- 初始 `YT` claim 只在成功路径
- `redeemAuxiliaryLiquidity` 只在 `Unlocked` 及之后成功路径
- `refund` 与成功路径 claim / redeem 互斥

杠杆侧：

- `claimRefund` 只在 `Refund`
- `claimLeveragedYT` 只在成功路径
- `claimResidual` 只在 `Settled`
- `claimRefund` 与 `claimLeveragedYT / claimResidual` 互斥

Preorder：

- 成功路径：主池首笔交易后按比例 vesting 领取 `memecoin`
- Refund 路径：原路退回 `uAsset`
