# POLendUpgradeable Genesis

本文件覆盖 POLendUpgradeable 创世流程：普通创世、Preorder、门槛与杠杆上限、杠杆创世、Genesis→Locked 迁移与初始 YT claim。POLendUpgradeable 子系统整体导航见 [polend/README.md](README.md)。

## 1. 普通创世状态

普通创世资金由 `Memeverse` 的聚合账本保存：

```text
totalNormalFunds
```

`totalNormalFunds` 表示普通创世用户支付的 `uAsset` 总额，不包含 preorder，不包含杠杆利息，不包含杠杆债务。

用户侧只保存：

```text
userGenesisFund
```

`userGenesisFund` 是用户普通创世权益的唯一账本。

`genesis(verseId, amount, user)`：

- `amount` 使用 `uint256`
- 只接受该 verse 的 `uAsset`
- 只在 `Genesis` 阶段开放
- 累加 `totalNormalFunds += amount`
- 累加 `userGenesisFund += amount`
- `Genesis` 事件为 `Genesis(verseId, payer, user, amount)`：`payer` 为 `msg.sender`/资金来源，`user`（`Genesis.depositer`）为积分受益人，代付场景二者分离

普通退款：

- 只在 `Refund` 状态开放
- 按 `userGenesisFund` 全额退回该 verse 的 `uAsset`
- 一次性领取
- 不清零 `userGenesisFund`，用 `isRefunded` 标记
- `userGenesisFund = 0` 或重复领取 revert `InvalidClaim`

## 2. Preorder

`preorder` 是独立于普通创世与杠杆创世的资金池。

`preorder` 资金：

- 只接受该 verse 的 `uAsset`
- 托管在 `Launcher`
- 不参与四池部署本金
- 与 `genesis` 是独立账本
- 同一地址可以同时参与 `genesis` 和 `preorder`

`preorder(verseId, amount, user)`：

- `amount` 使用 `uint256`
- `amount > 0`
- `user != address(0)`
- 只在 `Genesis` 阶段开放
- 只要仍处于 `Genesis`，即使已经满足 flash lock 条件，也仍可继续参与

`preorder` 容量只基于主池 memecoin 侧资金计算：

```text
preorderCap = (totalNormalFunds + totalLeveragedDebt) * 7 / 10 * preorderCapRatio / BPS_BASE
```

`preorderCap` 不把辅助池 30% 纳入容量。

`preorderCapRatio` 必须满足 `0 < preorderCapRatio <= BPS_BASE`。

`preorder` 写入前必须满足：

```text
totalPreorderFunds + amount <= preorderCap
```

超出容量时 revert cap exceeded 语义错误。`preorderCap` 与容量预检必须使用全精度乘除或等价的 overflow-safe 计算顺序，不允许依赖不安全的普通中间乘法。

`totalLeveragedDebt` 使用该 market 固定利率和当前 `totalLeveragedInterest` 推导；market 为 `None` 时视为 0。

`preorder` 在 `Locked` 建池后的行为：

- `Launcher` 先部署 `memecoin/uAsset` 主池
- 所有初始 `memecoin` 都在主池
- `Launcher` 使用托管 preorder `uAsset` 执行主池第一笔交易，买出 `memecoin`
- 买出的 `memecoin` 进入 `Launcher` 托管
- 用户按 `userPreorderFunds / totalPreorderFunds` 分配
- vesting 从首笔交易完成时间开始

`Refund` 状态下，preorder 用户按 `userPreorderFunds` 一次性退回 `uAsset`。`userPreorderFunds = 0` 或重复 refund revert `InvalidClaim`。

launcher 无组合原子入口，仅保留独立 `genesis` 与 `preorder`（uAsset 直充，语义同上），preorder 容量由 `preorder` 步按其调用时刻的基数独立校验（genesis 步不做 preorder 容量校验；其聚合创世上限见 §3）；OutStake 的 `OutrunRouter` 提供普通与真实杠杆组合及两个独立 Credit 组合入口（见 [verse/accounting.md §2.3](../verse/accounting.md#23-preorder-入账)）。`_genesis` / `_preorder` 内部函数保留，独立入口的事件与容量口径不变（两仓 pre-deployment，无兼容约束）。

## 3. 成功门槛与杠杆上限

`Genesis -> Locked` 成功门槛采用真实资金 A2 加总口径（排除 `GenesisCredit`）：

```text
totalRealLeveragedInterest = totalLeveragedInterest - totalCreditInterest
totalRealFunds             = totalNormalFunds + totalRealLeveragedInterest
meetMinTotalFund           = (totalRealFunds >= minTotalFund)
```

状态迁移规则：

- `Genesis -> Locked`：`(flashGenesis && meetMinTotalFund) || (currentTime > endTime && meetMinTotalFund)`
- `Genesis -> Refund`：`currentTime > endTime && !meetMinTotalFund`（若 `totalLeveragedDebt != 0`，含纯 Credit 参与情形，仍调用 `markRefundable` 保证 Credit 参与者 100% 退回托管 `GenesisCredit`）

杠杆侧计入成盘门槛的是真实杠杆利息 `totalRealLeveragedInterest`，不是 `totalLeveragedInterest`（含 Credit）也不是 `totalLeveragedDebt`。
这只是 `Genesis -> Locked` 的 launch gate；成功后的部署、容量和分账资金口径继续使用 `totalGenesisFunds = totalNormalFunds + totalLeveragedDebt`（含 Credit 推导债务；因 `0 < interestRate <= 1e18`，恒有 `totalGenesisFunds >= totalRealFunds >= minTotalFund`）。只读查询 `getGenesisLaunchProgress(verseId)` 语义见 [verse/accounting.md §2.4](../verse/accounting.md#24-公开预览接口)。

`minTotalFund` 按该 verse 的 18-decimal `uAsset` raw-unit 解释（Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`，见 [config-matrix.md §2](../verse/config-matrix.md#2-代码可配置面当前真实生效)）：

- 普通侧计入 `uAsset` 本金总额 `totalNormalFunds`
- 杠杆侧仅计入真付 `uAsset` 利息总额 `totalRealLeveragedInterest`（`GenesisCredit` 抵扣部分不计入）

`flashGenesis=true` 只表示允许提前 `changeStage`，不会自动进入 `Locked`；若 `totalCreditInterest > 0` 且对应 `GenesisCredit` 处于暂停态，`changeStage` 进入 `Locked` 仍受 [INV-27](../invariants.md#inv-27-genesiscredit-暂停开关不变量) 约束。

只有真正离开 `Genesis` 后，`genesis / leveragedGenesis / leveragedGenesisWithCredit / leveragedGenesisWithCreditFor / preorder` 才关闭。

杠杆上限：

```text
debtCapBase = max(totalNormalFunds, minTotalFund)
rawDebtCap = fullPrecisionMulDiv(leveragedDebtFactor, debtCapBase, 1e18)
debtCap = min(rawDebtCap, MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - totalNormalFunds)
totalLeveragedDebt <= debtCap
```

`debtCapBase` 不得纳入 `totalRealLeveragedInterest`（在 `leveragedDebtFactor * interestRate >= 1e36` 下会形成正反馈自激循环，架空杠杆上限）。`minTotalFund` 经 `MemeverseLauncherUpgradeable.sol::getDebtCapBaseByVerseId` 按交易实时读取当前配置（活读，非注册时快照）；Genesis 期间 owner 变更 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 立即改变杠杆债务上限（调高 `minTotalFund` 扩大上限、调低收窄；因 `creditDebtCap = Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, BPS_BASE)`，亦同步缩放 `creditDebtCap` 与 `remainingAdditionalCreditInterest`），为预期语义。

单 Verse Credit 债务子上限（锚定钳制后有效杠杆上限 `effectiveDebtCap = debtCap`，零参与顺序依赖）：

```text
creditDebtCap = Math.mulDiv(debtCap, creditDebtCapRatio, BPS_BASE)
previewCreditDebt = Math.mulDiv(totalCreditInterest + creditAmount, 1e18, market.interestRate)
previewCreditDebt <= creditDebtCap
```

- `creditDebtCapRatio` 单位 bps（`BPS_BASE = 10000`），合法域 `[0, 10000]`（超出 revert `InvalidConfig`；推荐部署默认值 `5000` = 50%），经 `initialize` 显式传入并由 `onlyOwner` `setCreditDebtCapRatio` 非追溯调整（只影响 `None / Genesis` 且 Launcher 仍处 `Genesis` 的 market 后续两个 Credit 入口的写入与容量预览）。
- `creditDebtCapRatio == 0` 暂停全市场新增 Credit 入金（不影响真实 `leveragedGenesis`、`claimRefund` 与 `finalizeLeveragedGenesis`）；`creditDebtCapRatio == 10000` 等价于不设独立子上限。
- 即使 `totalNormalFunds == 0`，因 `debtCapBase >= minTotalFund > 0`，`creditDebtCapRatio > 0` 时 Credit 从第 0 区块即可投入至 `creditDebtCap`；`creditDebtCapRatio < 10000` 时真实 `leveragedGenesis` 始终享有至少 `(BPS_BASE - creditDebtCapRatio) / BPS_BASE` 的受保护 `debtCap` 空间。
- `remainingAdditionalCreditInterest` 精确公式见 [core.md §7](core.md#7-债务推导)。

`leveragedDebtFactor` 是全局杠杆债务上限系数，所有 verse 共享，不是单用户倍数。对单个 verse 而言，factor 推导出的原始杠杆债务上限为 `fullPrecisionMulDiv(leveragedDebtFactor, max(totalNormalFunds, minTotalFund), 1e18)`，实际有效上限还必须受 aggregate genesis funds 剩余容量限制。

约束：`fullPrecisionMulDiv(leveragedDebtFactor, interestRate, 1) >= 1e36`。该条件是纯真实杠杆创世独立达到成功门槛的前提。`leveragedDebtFactor` 无独立下限，只与 `interestRate` 联合约束。market 注册在复制当前默认配置前校验该约束；全局配置 setter 也必须保持同一约束，保证后续注册可用。

`fundBasedAmount` 的地址排序最紧分支（`memecoin > uAsset`）要求 `fundBasedAmount <= 2^64 - 1`，该上界只服务 launcher bootstrap 初始价格参数，不用于约束 `minTotalFund`、`totalNormalFunds` 或其他 fund-size 变量。

`MAX_LEVERAGED_DEBT_FACTOR = uint128.max * 1e18` 是 `leveragedDebtFactor` 的技术有效上限，不是经济最优值。aggregate genesis funds 支持域已按 `uint128.max` 封顶，更大的 `leveragedDebtFactor` 不会增加任何 verse 的可用 `debtCap` 或 `remainingAdditionalInterest`（及 `creditDebtCap` / `remainingAdditionalCreditInterest`），因此 `initialize` 与 `setLeveragedDebtFactor` 都必须按 `InvalidConfig` 拒绝。所有 `leveragedDebtFactor` 相关计算都必须使用全精度 `mulDiv` 或等价 overflow-safe 实现安全完成，该上限校验不能依赖把 `minTotalFund`、`totalNormalFunds` 或 `totalLeveragedInterest` 预先限制到 `2^64 - 1` 这一错误前提。

`setLeveragedDebtFactor(newFactor)` 只影响仍可新增杠杆创世的未来 `debtCap` / `remainingAdditionalInterest` 计算（并因 `creditDebtCap = Math.mulDiv(effectiveDebtCap, creditDebtCapRatio, BPS_BASE)` 同步缩放 `creditDebtCap` 与 `remainingAdditionalCreditInterest`），即 market 为 `None / Genesis` 且 Launcher verse 仍处于 `Genesis` 的情形。setter 不改变已注册 market 的固定 `interestRate`，不改变已 mint 债务，不改变 `Locked / Settled / Refund` 的结算或 claim 语义。降低 `leveragedDebtFactor` 后，若已有 Genesis market 的累计债务已达到或超过新 cap，后续 `leveragedGenesis` / `leveragedGenesisWithCredit` 可能被阻止，但既有利息不会被追溯 revert。`finalizeLeveragedGenesis` 仍不重复检查 debt cap。

`MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 固定为：

```text
type(uint128).max
```

成功路径的创世总资金口径为：

```text
totalGenesisFunds = totalNormalFunds + totalLeveragedDebt
```

`totalGenesisFunds` 不包含 preorder。

成功 `genesis` / `leveragedGenesis` 写入后都必须保持：

```text
totalGenesisFunds <= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS
```

即使普通资金为 0，杠杆债务上限也仍受 aggregate MAX 约束，实际可达到的上限为：

```text
min(fullPrecisionMulDiv(leveragedDebtFactor, minTotalFund, 1e18), MAX_SUPPORTED_TOTAL_GENESIS_FUNDS)
```

`leveragedGenesis` 写入前必须用本次新增利息后的总利息做预检：

```text
nextTotalLeveragedInterest = totalLeveragedInterest + interestAmount
previewDebt = nextTotalLeveragedInterest * 1e18 / market.interestRate
rawDebtCap = fullPrecisionMulDiv(leveragedDebtFactor, max(totalNormalFunds, minTotalFund), 1e18)
previewDebt <= rawDebtCap
totalNormalFunds + previewDebt <= MAX_SUPPORTED_TOTAL_GENESIS_FUNDS
```

预检必须基于累计 `nextTotalLeveragedInterest -> previewDebt`，不能只检查当前调用新增 delta。

成功门槛比较 `totalRealFunds = totalNormalFunds + totalRealLeveragedInterest`（排除 `GenesisCredit`）与 `minTotalFund`（见 [verse/accounting.md §3.1](../verse/accounting.md#31-genesis---locked-资金口径)），而四池部署资金口径使用 `totalGenesisFunds = totalNormalFunds + totalLeveragedDebt`（包含 Credit 推导的债务本金，`debt = interest × 1e18 / interestRate`）。因 `0 < interestRate <= 1e18`，恒有 `totalLeveragedDebt >= totalLeveragedInterest >= totalRealLeveragedInterest`，故成盘时 `totalGenesisFunds >= totalRealFunds >= minTotalFund`。

## 4. 杠杆创世

`leveragedGenesis(verseId, interestAmount, user)`：

- 只允许 Launcher 已注册的 verse
- 只允许 Launcher verse 处于 `Genesis`
- market 为 `None` 时，本次调用成功后进入 `Genesis`
- market 为 `Genesis` 时，继续累计利息
- market 为其他状态时 revert
- `interestAmount` 必须大于 0
- 要求该 verse 的 `uAsset` 已完成全局 reserve 配置：`settlementDustStates[uAsset].maxReserve > 0`
- `msg.sender` 是 payer（uAsset 资金来源），`user` 是头寸受益人，二者可分离（支持代付）；头寸与后续 claim 权利均归 `user`，`user == address(0)` 时 revert `ZeroInput`
- 从 payer（`msg.sender`）转入该 verse 的 `uAsset` 到 `POLendUpgradeable`
- 只累计 `leveragedInterestPaid[verseId][user]`（按受益人 `user` 记账）
- 只累计 `market.totalLeveragedInterest`
- 不 mint `uAsset`
- 不存储 `borrowedAmount`
- 不存储 `totalLeveragedDebt`

事件：

```solidity
event LeveragedGenesis(uint256 indexed verseId, address indexed payer, address indexed user, uint256 interestAmount);
```

`payer` 为出资的 `msg.sender`，`user` 为头寸受益人（代付场景二者分离）。

### 4.1 GenesisCredit 抵扣杠杆创世

GenesisCredit 与该 verse 的 `uAsset` 按 raw-unit 1:1 抵扣杠杆利息。两个入口均由 `user` 出券，头寸和后续领取权归 `user`。仅真实 `uAsset` 路径 `leveragedGenesis` 允许代付（见 §4）。

- 直连 `leveragedGenesisWithCredit(verseId, creditAmount, user)` 依次检查 `whenNotPaused`、金额与用户非零（`ZeroInput`）、`msg.sender == user`（`CreditPayerMismatch`）。
- 转发 `leveragedGenesisWithCreditFor(verseId, creditAmount, user)` 依次检查 `whenNotPaused`、`creditRouter != address(0) && msg.sender == creditRouter`（`PermissionDenied`）、金额与用户非零（`ZeroInput`）。受信 Router 须将其调用者原样传为 `user`，包括合约钱包。POLend 只校验 Router 身份，无法独立验证外层用户意图，见 [安全边界 §4.3](../../SECURITY_AND_APPROVALS.md#43-genesiscredit-安全边界)。

上述检查通过后，两入口共用 `_enterCredit` 的市场校验、额度预检、账务与托管。

Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`（revert `InvalidUAssetDecimals`，见 [config-matrix.md §2](../verse/config-matrix.md#2-代码可配置面当前真实生效)），与固定 18 decimals 的 GenesisCredit 同标度。作为纵深防御，`POLendUpgradeable.sol::setCredit` 在绑定时要求非零 `uAsset` 与 `newCredit` 均为 18 decimals（不满足时 revert `CreditDecimalsMismatch`；`newCredit == address(0)` 解绑仅要求 `uAsset != address(0)`），`POLendUpgradeable.sol::_enterCredit` 在该 verse 首次解析 credit token 的流程内（经内部 `creditOf(uAsset)` 映射取得地址后、写入 `market.creditToken` 缓存前）再次校验 `uAsset` 与 GenesisCredit 均为 18 decimals（不满足时 revert `CreditDecimalsMismatch`）。

- 只允许 Launcher 已注册的 verse
- 只允许 Launcher verse 处于 `Genesis`
- market 为 `None` 时，本次调用成功后进入 `Genesis`
- market 为 `Genesis` 时，继续累计
- `creditAmount > 0`
- 要求该 verse 的 `uAsset` 已完成全局 reserve 配置
- 两入口优先读同一 `market.creditToken`，首次经 POLend 内部 `uAsset -> credit` 绑定映射（`creditOf(uAsset)`）查该 `uAsset` 对应的 GenesisCredit 地址并缓存，之后 owner `setCredit` 解绑或替换映射不改变该 verse 币种。首次解析无对应代币则 revert `NoCreditForUAsset`（credit 是可选路径，不影响正常 `leveragedGenesis`）
- `user` 授权 POLend 代理，POLend 调用 `GenesisCredit.transferFrom(user, POLendUpgradeable, creditAmount)` 直接托管（finalize 时统一 burn）。Router 不收券、不获 Credit 授权、不得注册为 sink
- `creditInterestPaid[verseId][user] += creditAmount`（按受益人 `user` 记账）
- `market.totalCreditInterest += creditAmount`
- `market.totalLeveragedInterest += creditAmount`（real + credit 合计，用于 D 推导 + debt cap 预检；不计入成盘门槛）
- 不 mint `uAsset`（与正常路径一致，mint 发生在 finalize）
- emit `LeveragedGenesisWithCredit(verseId, user, user, creditAmount)`，返回 `borrowedAmount = Math.mulDiv(creditAmount, 1e18, market.interestRate)`
- sink-only 转移门：`GenesisCredit.sol::_update` 要求每笔非 mint/burn 的非零移动至少一侧是已注册 sink（`GenesisCredit.sol::isCreditSink`），用户↔用户（含自转）非零 `transfer` / `transferFrom` 一律 revert `NonSinkTransfer`，无可用额度或白名单豁免；零值移动不转移任何价值，豁免该门（ERC20 零值转账语义不变）；burn（`to == address(0)`）与 OFT 源端 debit 不受该门阻断，POLend 托管入账 / 退款出账 / finalize burn 均经 sink 一侧通过
- OFT 跨链自桥：`GenesisCredit.sol::send` 要求 `SendParam.to == msg.sender`，收款人非发送人本人 revert `OFTRecipientMismatch`（校验在 burn 之前，失败时源端余额不变；目的端无对应校验，实现依赖各链同版本字节码，见 [operations.md §3.12](../../operations.md#312-genesiscredit-冷启动运维)）
- 空 sink 集发行开放：`creditSinkCount == 0` 时非零 mint（含分发器领券 mint 与 OFT 入站 `_credit`）与 burn 仍允许，空投期可独立部署并发行 credit 而无需先注册 sink；用户↔用户非零 `transfer` / `transferFrom` 始终 revert `NonSinkTransfer`。产品对接时由 owner 分别调用 `POLendUpgradeable.setCredit(uAsset, credit)`（如尚未绑定）与 `GenesisCredit.setCreditSink(POLendUpgradeable, true)` 后，信用抵扣与 POLend sink 一侧转移才可达（register-after-issue 单向接线，不影响既有空投与自领）。
- 分发器领券绑定本人：`claimMerkle` / `claimVoucher` 均要求 `to == msg.sender`，否则 revert `RecipientMismatch`，credit 只能 mint 给领券人本人（签名摘要与函数签名不变，前端不得代指定收款地址）
- 受托铸币者：持有 mint 额度（`mintCap`）的地址为受托方，部署清单须逐 credit token 记录额度持有者；受托方临时直铸属运营信任面，不在反 farming 范围内
- 捐赠语义：两个 Credit 入口之外向 sink（`POLendUpgradeable`）直接 `transfer` 的 credit 不入 `creditInterestPaid` 账本、不产生任何退款或 burn 权益、不可恢复（无 rescue 入口），按捐赠处理，不影响既有 verse 账本的精确 burn / 退款量

预检与错误优先级：先执行与 `leveragedGenesis` 相同的聚合预检（`actualNormalFunds > MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` 或 `previewTotalDebt > MAX_SUPPORTED_TOTAL_GENESIS_FUNDS - actualNormalFunds` revert `InvalidConfig`；`previewTotalDebt > rawDebtCap` revert `DebtCapExceeded`），通过后再校验单 Verse Credit 债务子上限（`previewCreditDebt <= creditDebtCap`，见 §3；超出 revert `IPOLend.CreditDebtCapExceeded`）。GenesisCredit 抵扣的利息同时受总 `debtCap` 与 `creditDebtCap` 约束，不引入额外 uAsset 通胀上限放松。

**成盘门槛与子上限政策**：GenesisCredit 抵扣的利息**不计入 `minTotalFund` 启动门槛**，纯靠 `GenesisCredit` 无法把 Verse 推到 `Locked`（必须由 `totalRealFunds = totalNormalFunds + totalRealLeveragedInterest >= minTotalFund` 达标，见 §3）。到期未达标进入 `Refund` 时，只要 `totalLeveragedDebt != 0`（含纯 Credit 参与），Launcher 仍调用 `markRefundable`，Credit 参与者可全额退回托管的 `GenesisCredit`。若某 Verse 靠普通创世达标（`totalNormalFunds >= minTotalFund`）且杠杆侧仅有 Credit（`realInterest == 0, totalCreditInterest > 0`，满足子上限），仍可合法进入 `Locked`（跳过 treasury 转账、按合计利息推导债务 mint 并 burn 托管 Credit）。

事件：

```solidity
event LeveragedGenesisWithCredit(uint256 indexed verseId, address indexed payer, address indexed user, uint256 creditAmount);
```

GenesisCredit pause 开关与 credit 路径的交互：GenesisCredit 提供 owner-only 转账暂停开关（`src/credit/GenesisCredit.sol::pause` / `::unpause`，继承 OZ `ERC20Pausable`，override `_update` 的标准全挡模式；与 `setMintCap` 复用同一 OZ Ownable 权限面，不新增角色；`paused()` view 查询状态）。pause 期间该 GenesisCredit 的所有 ERC20 状态变更路径 revert OZ `EnforcedPause`，对 POLend 侧 credit 路径的影响：

- 两个 Credit 入口的 `GenesisCredit.transferFrom` 托管 revert，新 credit 抵扣被阻断（真付 `uAsset` 的 `leveragedGenesis` 路径不受影响）
- Refund 终态 `claimRefund` 双腿解耦（real 腿与 credit 腿独立 pending）：credit 腿转移在暂停期间失败时不回滚整笔——emit `CreditRefundPending`、credit 仍托管、credit 腿位不消费，unpause（或重新注册 sink）后再次调用 `claimRefund` 只补 credit 腿完成（资金不丢）。零 credit 路径：real-only 参与者（`creditInterestPaid == 0`）只执行 real `uAsset` 腿，不受 pause 影响；mixed 参与者（real 与 credit 两栏均非零）pause 期间 real 腿照常付至 `to`（emit `ClaimRefund`），仅 credit 腿 defer 到重试调用——不再整笔延迟。同一 deferral 适用于 POLendUpgradeable 已被摘除 sink 的情形（credit 腿 sink 一侧失效、转移失败）
- `finalizeLeveragedGenesis` 的 `GenesisCredit.burn`（烧托管 credit）revert，finalize 被阻断——burn 仅在 `market.totalCreditInterest != 0` 时调用（`POLendUpgradeable.sol::finalizeLeveragedGenesis`）；real-only 市场（`totalCreditInterest == 0`）不触碰 credit token，finalize 不受 pause 影响
- OFT 语义：send 侧 `_burn` 与 receive 侧 `_mint` 同受全挡；单链 pause 期间 LayerZero 消息 delivery 失败转为 retryable/storeable，不丢失。`send` 的 pause 检查先于自桥收款人校验，暂停态恒 revert `EnforcedPause`
- sink 管理不受 pause 阻断：`GenesisCredit.sol::setCreditSink`（owner-only）与 `setMintCap` 同口径，暂停态下仍可注册 / 移除 sink，owner 无需先 unpause 即可修复 sink 配置
- 每个链上 GenesisCredit 部署的 pause 状态互相独立，由各自 owner 控制；单链 pause 不影响其他链部署。另 `GenesisCreditDistributor` 的全局/单活动/单池暂停隔离范围仅覆盖领券 `mint`（claim-mint only）：不影响已流通 GenesisCredit 的 POLend 路径（sink 一侧托管 / 退回）与 OFT 跨链；用户↔用户 credit 转账恒被 sink gate 阻断，与分发器暂停无关（分发器未暂停时同样不可转）

unpause 后上述路径全部恢复。约束收口见 [invariants.md INV-27](../invariants.md#inv-27-genesiscredit-暂停开关不变量) 与 [INV-33](../invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量)。

如果最终进入 `Refund`：

- 杠杆用户只取回自己支付的利息
- 不存在 `uAsset` 本金退款
- 因为 `uAsset` 从未在 `Genesis` 阶段 mint

`Genesis -> Refund` 时，只有 `getTotalLeveragedDebt(verseId) > 0`（包含纯 Credit 参与情形）才调用：

```text
POLendUpgradeable.markRefundable(verseId)
```

无杠杆参与时，market 保持 `None`，不记录 `Refund`，因为没有杠杆利息可退。

`markRefundable`：

- 只由 `Launcher` 调用
- 只允许 market 处于 `Genesis`
- 不需要推导或保存债务
- 只把 market 状态改成 `Refund`
- 状态翻转时 emit `MarketRefundable(verseId)`

`claimRefund`：

- 只允许 `Refund`
- 权益和领取标记基于 `msg.sender`
- `to != address(0)`；`to` 仅接收 real 部分，credit 部分恒退调用者本人（与 `to` 无关）
- 双腿独立解耦：real 腿与 credit 腿各由独立领取位门控（real 腿 `CLAIM_REFUND` 位、credit 腿 `CLAIM_CREDIT_REFUND` 位），一腿 pending 只完成该腿、已完成腿的位不再消费；两腿可在同一次调用完成，也可在 credit 腿 defer 后由第二次调用只补 credit 腿
- real 部分：按 `leveragedInterestPaid[verseId][msg.sender]` 退回该 verse 的 `uAsset` 至 `to`，退回成功消费 real 腿位并 emit `ClaimRefund(verseId, user, to, amount)`；后续 credit-only 重试调用不再 emit `ClaimRefund`
- credit 部分：按 `creditInterestPaid[verseId][msg.sender]` 从 POLendUpgradeable 托管余额 `GenesisCredit.transfer(msg.sender, amount)` 退回 GenesisCredit token 至调用者本人（不凭空 materialize uAsset）；同一笔调用中 real 部分去向 `to` 与 credit 部分去向调用者本人可以不同，两个事件各自携带实际收款人、互不相等是正常形态。该腿转移失败（GenesisCredit 暂停、或 POLendUpgradeable 已被摘除 sink）不回滚整笔：emit `CreditRefundPending(verseId, user, amount)`，credit 腿位不消费、托管余额保留，调用者待恢复（unpause / 重新注册 sink）后再次调用 `claimRefund` 只重试 credit 腿完成退款
- credit 腿待处理且缓存 credit token 为零地址（正常入账路径不可达的损坏态）：在任一腿支付之前原子 revert `NoCreditForUAsset`，不走 defer
- 不清零 `leveragedInterestPaid` / `creditInterestPaid`
- 用 `claimFlags` 的双腿位标记（real 腿位在 real transfer 前消费，credit 腿位仅在 credit transfer 成功后消费）
- `InvalidClaim` 仅当两腿均不 pending 时 revert（两栏均为零、或所有正金额腿均已领取完成）；单腿已完成后的重复调用若另一腿仍 pending 不 revert
- credit 退回成功后 emit `CreditRefunded(verseId, user, msg.sender, amount)`：该事件 `to` 恒为调用者本人（`user == msg.sender` 为权益主体），与同笔 `ClaimRefund` 的 `to` 参数可不一致，索引器须分别按各事件实际收款人入账；`CreditRefundPending` 仅表示本次 credit 腿 defer、未退款成功，须与 `CreditRefunded` 区分入账
- 返回值 `refundedAmount` 仅承载本次调用的 real-uAsset 退款额（credit-only 参与者、real 腿已领取后的 credit-only 重试均为 0）；credit 退款额只由 `CreditRefunded` 事件承载。credit-only 参与者一次成功调用返回 0 且不 emit `ClaimRefund`——索引器/前端必须以 `ClaimRefund` 或 `CreditRefunded` 判定各腿退款成功、以 `CreditRefundPending` 判定 credit 腿待重试，不可单看 `refundedAmount > 0` 或仅监听 `ClaimRefund`

real 用户退 uAsset、credit 用户退 GenesisCredit，两条物理隔离；退的是托管中的真实 token，不凭空 materialize uAsset。

普通 refund、preorder refund、杠杆 `claimRefund` 三套账本独立，同一用户可分别领取自己参与过的部分。

## 5. Genesis -> Locked

`Launcher.changeStage` 从 `Genesis` 进入 `Locked` 时：

1. 若 `getTotalLeveragedDebt(verseId) > 0`，调用 `POLendUpgradeable.finalizeLeveragedGenesis(verseId)`
2. 调用 `POLSplitterUpgradeable.initializeVerse(verseId, pol, memecoin, uAsset, name, symbol)`
3. 部署 `memecoin/uAsset` 主池
4. 执行 preorder 首笔交易
5. Router 主池执行完成、主池实际消耗 `uAsset` 与主池 LP/POL raw amount 已知后，调用 `POLSplitterUpgradeable.recordPTBackingRatio(verseId, mainPoolUAssetUsed, mainPoolPOLAmount)`
6. split 用于辅助池的 `POL`，部署三个辅助池
7. 若 `getTotalLeveragedDebt(verseId) > 0`，转移杠杆初始 `YT` 给 `POLendUpgradeable`
8. 若 `getTotalLeveragedDebt(verseId) > 0`，调用 `POLendUpgradeable.recordLeveragedYT(verseId, yt, totalLeveragedYT)`

`POLSplitterUpgradeable.initializeVerse` 无论有没有杠杆参与都必须调用。PT/YT 是 POL 拆分体系，与是否有杠杆创世无关。

纯普通创世时：

- 不调用 `finalizeLeveragedGenesis`
- 不调用 `recordLeveragedYT`
- 所有初始 `YT` 都归普通初始 claim 池
- POLendUpgradeable 不托管 `YT`
- market 保持 `None`

### 5.1 finalizeLeveragedGenesis

`finalizeLeveragedGenesis`：

- 只允许 `Launcher` 调用
- 只允许 `Genesis -> Locked` 流程调用一次
- 只允许 market 处于 `Genesis`
- 只在 `getTotalLeveragedDebt(verseId) > 0` 时调用
- 先把 market 状态设为 `Locked`
- mint `totalLeveragedDebt` 数量的该 verse `uAsset` 到 `Launcher`（基于合计 `totalLeveragedInterest`，real + credit 一同推导）
- 把真付部分 realInterest 全额清扫至 `protocolTreasury`：`realInterest = market.totalLeveragedInterest - market.totalCreditInterest`，该 `uAsset` 全额转给 `POLendUpgradeable.protocolTreasury`，不做 reserve 拆分。settlement dust reserve 仅由 Launcher bootstrap unused `uAsset`（`_handleBootstrapResiduals` → `fundSettlementDustReserve`）与手动 `fundSettlementDustReserve` 注入。credit 部分无 token 流入，跳过 treasury 清扫（普通创世已达标且杠杆侧仅 Credit 时，即 `realInterest == 0, totalCreditInterest > 0`，仍合法成盘并跳过 treasury 转账）
- 若 `market.totalCreditInterest > 0`：**burn 托管的 GenesisCredit** `GenesisCredit.burn(market.totalCreditInterest)`（POLendUpgradeable 烧自己托管的 credit 余额，permissionless 自烧，无需 burner 权限模型），并 emit `CreditBurned(verseId, uAsset, totalCreditInterest)`。`totalCreditInterest == 0` 的 real-only finalize 跳过 burn 与事件——`GenesisCredit.burn(0)` 会 `revert ZeroInput()`，且无销毁发生不应发审计事件
- 无论 credit 与否,函数尾无条件 emit `LeveragedGenesisFinalized(verseId, uAsset, debt, realInterestSwept, creditBurned)`(real-only 时 `creditBurned == 0`;credit-only 时 `realInterestSwept == 0` 且无 treasury 转账)
- `globalDebtByUAsset[market.uAsset] += totalLeveragedDebt`

mint 数量：

```text
mintedUAsset = totalLeveragedInterest * 1e18 / market.interestRate
```

`finalizeLeveragedGenesis` 不重复检查 debt cap。

混池 burn 安全性：POLendUpgradeable 对某 uAsset 的 GenesisCredit 托管余额是该 uAsset 所有 verse 的 credit 利息合计（混池），finalize 仍能按 verse 精确 burn；`markRefundable` / `finalizeLeveragedGenesis` 状态机互斥的完整论证见 [core.md §6.3](core.md#63-用户杠杆状态)。

`finalizeLeveragedGenesis` 完成成功路径的利息 treasury 清扫后，`claimRefund` 不可用。

### 5.2 四池部署

四池部署先汇总普通创世资金与杠杆债务：

```text
totalGenesisFunds = totalNormalFunds + totalLeveragedDebt
```

再统一按 `70/30` 拆分：

```text
totalMemecoinFunds = totalGenesisFunds * 7 / 10
totalAuxiliaryFunds = totalGenesisFunds - totalMemecoinFunds
```

其中：

- `70%` 进入 `memecoin/uAsset` 主池
- `30%` 进入后续三个辅助池路径

不分别拆普通侧和杠杆侧。

`totalGenesisFunds` 只用于成功部署资金口径，不等于用户可 refund 的资金池，也不包含 preorder。

主池铸造 `POL`。主池 LP token 即为 POL。POL mint 数量由主池部署时的 uAsset 存入量和初始价格决定，初始价格由 `fundBasedAmount` 参数定义。`fundBasedAmount` 配置语义见 [docs/spec/verse/config-matrix.md](../verse/config-matrix.md)。

`ptBackingNumerator / ptBackingDenominator` 的唯一权威写入点是 `POLSplitterUpgradeable.recordPTBackingRatio(verseId, numerator, denominator)`。`Launcher` 必须在主池 LP/POL 实际 mint 后、任何 `split` 或 PT 相关辅助池创建前调用一次；之后不可变。

记录参数：

- `mainUAssetFunds` 仅表示主池 bootstrap budget / 计划投入额，不表示实际 backing
- `numerator = mainPoolUAssetUsed`
- `denominator = mainPoolPOLAmount`

PT backing ratio 的实际额约束见 [INV-19](../invariants.md#inv-19-pt-backing-ratio-实际额约束)：必须基于主池 Router / AMM 实际执行结果（而非期望预算），未使用 bootstrap 资金的处置规则（`uAsset` 走 [core.md §6.7](core.md#67-settlement-dust-reserve) dust/treasury、`memecoin` burn）亦由 INV-19 收口。

`denominator` 必须使用 launch 实际 mint 出来的 main pool LP/POL raw amount，不能使用预估值。

`POL` 统一按：

- `2/7` 进入 `POL/uAsset`
- `3/7` 进入 `split(POL)` 得到 `PT + YT`
- `2/7` 进入 `PT/POL`

split 得到的 `PT` 再按：

- `1/3` 进入 `PT/uAsset`
- `2/3` 进入 `PT/POL`

PT 切分的整数取整差额归 PT/POL 侧（`ptForPtUAsset = totalPT / 3`，`ptForPtPol = totalPT - ptForPtUAsset`）。

辅助池 uAsset 侧分配（`totalAuxiliaryFunds` = `totalGenesisFunds * 30%`）：

- `POL/uAsset`: `totalAuxiliaryFunds * 2/3`（与 2/7 POL 等值配对）
- `PT/uAsset`: `totalAuxiliaryFunds * 1/3`（与 1/7 PT 按固定 backing ratio 对应的 `uAsset` 配对）
- `PT/POL`: 无 uAsset 侧

四池：

| 池子 | 组成 |
|---|---|
| `memecoin/uAsset` | 主池 |
| `POL/uAsset` | 辅助池 |
| `PT/uAsset` | 辅助池 |
| `PT/POL` | 辅助池 |

三个辅助池 LP 总量由 `Launcher` 记录：

- `polUAssetLpAmount`
- `ptUAssetLpAmount`
- `ptPolLpAmount`

不在部署时分别存普通 LP / 杠杆 LP。后续按资金占比切分。

### 5.3 初始 YT

四池部署时统一 split 得到的 `YT`，再按资金占比切初始 claim 池：

```text
totalNormalClaimableYT = totalYT * totalNormalFunds / totalGenesisFunds
totalLeveragedYT = totalYT - totalNormalClaimableYT
```

取整差额归杠杆侧。所有涉及普通侧 / 杠杆侧按比例切分的场景，统一使用减法得到一侧，floor 除法得到另一侧；本文档中每个切分公式会显式声明取整差额归属。

普通初始 `YT` 托管在 `Launcher`。

杠杆初始 `YT` 必须先转给 `POLendUpgradeable`，再调用：

```text
POLendUpgradeable.recordLeveragedYT(verseId, yt, totalLeveragedYT)
```

`recordLeveragedYT`：

- 只由 `Launcher` 调用
- 必须在同一笔 `Genesis -> Locked` 交易内完成
- 只允许 market 处于 `Locked`
- 用 `market.yt != address(0)` 防重复
- 只记录 `yt` 与 `totalLeveragedYT`
- 不转 token
- 不改变 market 主状态
- 记录时 emit `LeveragedYTRecorded(verseId, yt, totalLeveragedYT)`

## 6. PT / YT 生命周期

PT/YT 生命周期（`initializeVerse` / `recordPTBackingRatio` / `split`-`merge` / `redeem` / `preview`）的 canonical home 在 [pt-yt-splitter.md §1](pt-yt-splitter.md#1-pt--yt-生命周期)。

## 7. 初始 YT claim

普通和杠杆初始 `YT` 都是一人一次性领取全部应得初始 `YT`，重复领取 revert `InvalidClaim`，领取后拿到的是同一个 verse 的同一个 `YT token`。

普通初始 `YT`：

- 依赖 `Launcher` 成功路径
- verse 成功进入 `Locked` 后永久可领
- verse 处于 `Locked` 或 `Unlocked` 后均可补领
- `Unlocked` 后补领也允许，补领后可立即 `redeemYT`

杠杆初始 `YT`：

- 依赖 `POLendUpgradeable` market 成功路径
- 只在 market 处于 `Locked` 或 `Settled` 状态时可领取
- `None / Genesis / Refund` 时 revert `InvalidState`
- `Unlocked` 后补领也允许，补领后可立即 `redeemYT`

```text
normalYT = totalNormalClaimableYT * userGenesisFund / totalNormalFunds
```

`userGenesisFund = 0` revert `InvalidClaim`。

```text
userInterestPaid = leveragedInterestPaid[verseId][msg.sender] + creditInterestPaid[verseId][msg.sender]
leveragedYT = totalLeveragedYT * userInterestPaid / totalLeveragedInterest
```

`totalLeveragedDebt` 含 credit 部分（mint 基于合计），故杠杆 YT 份额随之增大，credit 用户按合计切 YT 与 real 用户等价。

`leveragedInterestPaid == 0 && creditInterestPaid == 0` revert `InvalidClaim`。

`claimLeveragedYT` 的权益和领取标记基于 `msg.sender`；`to != address(0)`，`YT` 转给 `to`。

不存在独立的“claim 权资产”。只有领取规则：初始参与地址可以领取其应得初始 `YT`；领取后的 `YT token` 可自由转让。
