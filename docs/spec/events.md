# Memeverse 事件面（用户 / 索引器 / 运维）

## 1. 说明

本文覆盖“对用户、索引器、运维有直接价值”的已发出事件，以及明确标注为目标事件规格的 target-only 条目。
标签语义与声明状态见 [docs/ARCHITECTURE.md §2.2](../ARCHITECTURE.md#22-规范文本与代码引用校验)。`[已知缺口]` 表示业务动作存在但没有对应事件或难以完整重建。

## 2. 用户与索引主事件

### 2.1 注册与生命周期

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `Registration(uint256 indexed uniqueId, RegistrationParam param)` | `MemeverseRegistrationCenterUpgradeable` | 中心链注册成功后 | 跟踪 symbol 占用与参数快照 |
| `RegistrationFailed(bytes32 indexed guid, address refundee, uint256 refundAmount, bytes reason, string symbol)` | `MemeverseRegistrationCenterUpgradeable` | hub 侧 `_lzReceive` 吸收确定性必败的注册投递（decode 失败，或执行段非重打名单错误） | 注册失败结局与退款对账：`refundee` 为退款收款人（消息内包裹的 spoke 侧付款人；sender 段不可解时 `address(0)`），`refundAmount` 为实际退款额（= 本次投递携带 value；仅事件分支为 0），`reason` 为原始 revert 字节（sender 段失败为空串），`symbol` 为注册 symbol（decode 失败为空串）；`guid` 供关联 LayerZero 消息；吸收时零状态残留、包正常清除；空 reason 与重打名单 `{InsufficientLzFee, EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput}` 不发本事件（rethrow 保留重投救援）。`[目标规范]` |
| `RegisterMemeverse(verseId,verse)` | `MemeverseLauncherUpgradeable` | launcher 完成新 verse 写入 | 建立 verse 主索引 |
| `MemeverseReplicationFailed(bytes32 indexed guid, bytes reason, string symbol)` | `MemeverseRegistrarOmnichainUpgradeable` | spoke 侧 `_lzReceive` 吸收 fan-out 复制失败（默认吸收；fan-out 消息不附带 value，无退款） | 远端复制失败结局索引：`reason` 为原始 revert 字节（含陈旧送达 `RegistrationExpired`——endTime 冻结在 `MemeverseParam`），`symbol` 为注册 symbol；`guid` 供关联 LayerZero 消息；包正常清除；重打名单 `{EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput, InvalidOmnichainId}` 与空 reason 不发本事件（rethrow 保留重投救援）。`[目标规范]` |
| `Genesis(verseId,payer,user,amount)` | `MemeverseLauncherUpgradeable` | Genesis 入金成功 | 跟踪募资累计；区分 payer 与 user 覆盖 relayer 场景（`Genesis.payer` 为 `msg.sender`/资金来源，`Genesis.depositer` 为积分对象，与 `Preorder` 双字段对称） |
| `Preorder(verseId,caller,user,amountInUAsset)` | `MemeverseLauncherUpgradeable` | Preorder 入金成功 | preorder 资金流入与累计索引；区分 caller 与 user 覆盖 relayer 场景 |
| `ChangeStage(verseId,currentStage)` | `MemeverseLauncherUpgradeable` | `changeStage` 每次成功执行 | 生命周期状态索引 |
| `Refund(verseId,receiver,amount)` | `MemeverseLauncherUpgradeable` | Genesis 退款成功 | 退款账本 |
| `RefundPreorder(uint256 indexed verseId,address indexed receiver,uint256 refundAmount)` | `MemeverseLauncherUpgradeable` | Preorder 退款成功 | preorder 退款账本；|
| `ClaimNormalYT(...)` | `MemeverseLauncherUpgradeable` | 普通创世初始 YT 领取成功 | 初始 YT claim 索引 |
| `ClaimNormalFees(verseId,receiver,uAssetAmount,ptAmount)` | `MemeverseLauncherUpgradeable` | 普通侧辅助池手续费领取成功 | 普通侧 uAsset/PT fee claim 索引；settled 后 PT 已兑换为 uAsset，ptAmount=0；settled 且 preview==0 的 dust 分支 ptAmount 为本次仍未兑现的 PT fee（不表示已实际转给用户） |
| `ClaimPreorderMemecoin(verseId,user,amount)` | `MemeverseLauncherUpgradeable` | Locked 起 preorder memecoin 领取成功（settlement 后按 `preorderVestingDuration` 线性解锁） | preorder memecoin vested claim 索引 |
| `MintPOLToken(...)` | `MemeverseLauncherUpgradeable` | Locked 后用户主动加池并 mint POL 成功 | 加池 POL 头寸变动；不代表 Genesis 初始 POL claim |
| `RedeemMemecoinLiquidity(...)` | `MemeverseLauncherUpgradeable` | unlock 后主池退出成功 | 主池退出路径索引 |
| `RedeemAuxiliaryLiquidity(verseId,user,polUAssetLpAmount,ptUAssetLpAmount,ptPolLpAmount)` | `MemeverseLauncherUpgradeable` | Unlocked 后辅助池 LP 退出成功 | 辅助池退出路径索引；携带三类 LP 精确金额 |
| `ProtectionExit(uint256 indexed verseId,address indexed account,uint256 uAssetOut,uint256 memecoinOut)` | `MemeverseExitHelper` | 一键退出外围完成三辅助池撤池、PT/POL 兑付与端到端最小输出校验后 | 一键退出路径索引；`account` 为收到 uAsset/memecoin 的调用者，金额为本次调用转发给调用者的 uAsset/memecoin 增量 |
| `BootstrapUnusedAssetsHandled(uint256 indexed verseId,address indexed uAsset,address indexed memecoin,uint256 unusedUAsset,uint256 creditedSettlementDustReserve,uint256 treasuryExcess,uint256 burnedMemecoin)` | `MemeverseLauncherUpgradeable` | Locked 流动性部署后处理未进入池的 bootstrap 资产 | 将 Launcher unused bootstrap 来源与 POLendUpgradeable 全局 reserve funding / memecoin burn 结果关联；|
| `RedeemAndDistributeFees(...)` | `MemeverseLauncherUpgradeable` | 费用赎回分发成功 | 执行者奖励与收益分账。字段语义：`polFee` 是被永久 burn 的 POL 数量（POL fee 在 `src/verse/MemeverseSettlementImpl.sol::collectAndDistributeFees` 内 burn，不分发给任何接收方）；`govFee` / `memecoinFee` 经 yieldDispatcher 分发（同链 `distributeSameChain`）或跨链 `IOFT.send`；`executorReward` 发给 `rewardReceiver` |
| `SetExternalInfo(...)` | `MemeverseLauncherUpgradeable` | 外部元数据更新 | 前端展示元数据刷新 |

除标注为目标事件规格的条目外，以上均为当前实现。

**组合入口事件**由 OutStake 的 `OutrunRouter` 在同一交易内触发，Launcher 仍通过独立入口发出 `Genesis` 和 `Preorder`。普通、真实杠杆和两个 [Credit 专用组合入口](verse/accounting.md) 分别先发出 `Genesis`、`LeveragedGenesis`、`LeveragedGenesisWithCredit`，再发出 `Preorder`，任一步失败均不保留日志。

### 2.2 POLendUpgradeable / POLSplitterUpgradeable 目标事件面

本节事件面由 [docs/spec/polend/README.md](polend/README.md) 的目标事件规格驱动、现已全部落地；current vs target 缺口已清零。

| 事件 | 触发模块 | 触发时机 | 用途 | 状态 |
| --- | --- | --- | --- | --- |
| `LeveragedGenesis(uint256 indexed verseId,address indexed payer,address indexed user,uint256 interestAmount)` | `POLendUpgradeable` | 用户在 Genesis 支付杠杆利息成功 | 杠杆创世参与与利息累计索引；`payer` 为出资的 `msg.sender`，`user` 为头寸受益人（代付场景二者分离） | |
| `ClaimLeveragedYT(uint256 indexed verseId,address indexed user,address indexed to,uint256 amount)` | `POLendUpgradeable` | 杠杆创世初始 YT 领取成功 | leveraged YT claim 索引 | |
| `ClaimResidual(uint256 indexed verseId,address indexed user,address indexed to,uint256 uAssetAmount,uint256 memecoinAmount)` | `POLendUpgradeable` | 全局结算后杠杆残值领取成功 | leveraged residual claims 索引 | |
| `PreRedeemPTFee(uint256 indexed verseId,address indexed uAsset,uint256 ptAmount,uint256 uAssetBacking,address mintTo)` | `POLendUpgradeable` | settle 前杠杆侧 PT fee 预兑付 | PT fee 预兑付、债务增加与后续 backing 对账 | |
| `DefaultInterestRateChanged(uint256 oldRate,uint256 newRate)` | `POLendUpgradeable` | owner 修改默认利率 | 新注册 market 利率参数索引；不影响已注册 market | |
| `LeveragedDebtFactorChanged(uint256 oldFactor,uint256 newFactor)` | `POLendUpgradeable` | owner 修改全局杠杆债务上限系数 | 新增杠杆创世 debt cap 参数索引；不影响已 mint 债务 | |
| `CreditDebtCapRatioChanged(uint256 oldRatio,uint256 newRatio)` | `POLendUpgradeable` | owner 修改单 Verse Credit 债务子上限比例（bps `[0, 10000]`） | 新增 `GenesisCredit` 子上限参数变更审计；非追溯，不影响已托管 Credit 或终态市场 | |
| `ProtocolTreasuryChanged(address indexed oldTreasury,address indexed newTreasury)` | `POLendUpgradeable` | owner 修改 POLendUpgradeable protocol treasury | 杠杆利息 treasury 变更索引；与 Memeverse DAO governor treasury 不同 | |
| `SettlementDustReserveConfigured(address indexed uAsset,uint128 oldMaxReserve,uint128 newMaxReserve)` | `POLendUpgradeable` | owner 配置某 `uAsset` 的全局 reserve 上限 | reserve 上限变更审计 | |
| `SettlementDustReserveFunded(address indexed uAsset,address indexed funder,uint256 amount,uint256 credited,uint256 excess)` | `POLendUpgradeable` | 手动 fund 或 Launcher 注入 bootstrap unused `uAsset` | reserve 注入、over-capacity excess 审计；非 Launcher 成功事件中 `excess == 0`；Launcher bootstrap 来源由 `BootstrapUnusedAssetsHandled` 携带 `verseId` | |
| `SettlementDustReserveConsumed(uint256 indexed verseId,address indexed uAsset,uint256 consumed,uint256 reserveAfter)` | `POLendUpgradeable` | `executeGlobalSettlement` 消耗全局 reserve 补足 bounded deficit | reserve 消耗审计 | |
| `GlobalSettlementExecuted(uint256 indexed verseId,address indexed uAsset,uint256 verseDebt,uint256 recoveredUAsset,uint256 consumedSettlementDustReserve,uint256 settlementDustReserveAfter,uint256 residualUAsset,uint256 residualMemecoin)` | `POLendUpgradeable` | `executeGlobalSettlement` 成功完成 | 债务偿还、reserve 消耗后余额、residual 记账审计 | |
| `RedeemPT(uint256 indexed verseId,address indexed from,address indexed to,uint256 ptAmount)` | `POLSplitterUpgradeable` | settle 后 PT 兑付 | PT 兑付流水索引 | |
| `RedeemYT(uint256 indexed verseId,address indexed from,address indexed to,uint256 ytAmount,uint256 uAssetAmount,uint256 memecoinAmount)` | `POLSplitterUpgradeable` | settle 后 YT 兑付 | YT 兑付流水索引 | |
| `VerseInitialized(uint256 indexed verseId,address indexed pt,address indexed yt)` | `POLSplitterUpgradeable` | `initializeVerse` 成功 | verseId↔PT/YT 地址映射锚点，索引 PT/YT 流通面与兑付事件的前提 | |
| `Split(uint256 indexed verseId,address indexed user,uint256 polAmount,uint256 ptAmount,uint256 ytAmount)` | `POLSplitterUpgradeable` | `split` 成功 | per-verse POL 抵押品流入与 PT/YT 增发索引 | |
| `Merge(uint256 indexed verseId,address indexed user,uint256 amount,uint256 polAmount)` | `POLSplitterUpgradeable` | `merge` 成功 | per-verse POL 抵押品流出与 PT/YT 回收索引 | |
| `BackingRatioRecorded(uint256 indexed verseId,uint256 numerator,uint256 denominator)` | `POLSplitterUpgradeable` | `recordPTBackingRatio` 成功 | 每单位 PT 赎回价值参数记录索引；一次性写入（二次调用 revert） | |
| `VerseSettled(uint256 indexed verseId,uint256 settlementUAsset,uint256 settlementMemecoin)` | `POLSplitterUpgradeable` | `settle` 成功 | 结算池终值锚点(settlementUAsset 为扣 pre-redeemed uAsset backing 后金额),settled 状态翻转索引 | |
| `TokenImplementationsUpdated(address oldPrincipalToken,address oldYieldToken,address newPrincipalToken,address newYieldToken)` | `POLSplitterUpgradeable` | owner 成对替换 PT/YT 克隆模板指针 | 模板换代审计：仅影响此后 initializeVerse 创建的 verse，已存在 PT/YT clone 不受影响（EIP-1167 固化模板地址） | |
| `LeveragedGenesisWithCredit(uint256 indexed verseId,address indexed payer,address indexed user,uint256 creditAmount)` | `POLendUpgradeable` | 用户在 Genesis 用 GenesisCredit 抵扣杠杆利息成功 | 杠杆创世 credit 抵扣参与与 credit 利息累计索引；直连和转发均记录实际出券人 `payer == user`，转发时 POLend 的 `msg.sender` 为 Router；`creditInterestPaid` 与 `market.totalCreditInterest` 同步累加 | |
| `CreditBurned(uint256 indexed verseId,address indexed uAsset,uint256 totalCreditInterest)` | `POLendUpgradeable` | `finalizeLeveragedGenesis` 烧毁该 verse 托管的 GenesisCredit（量 = 该 verse `market.totalCreditInterest`） | 杠杆 finalize 的 GenesisCredit 销毁审计；承载 credit 部分证据（`CreditBurned.totalCreditInterest` 是 credit 部分；real 部分为 `totalLeveragedInterest - totalCreditInterest`，由 finalize 全额清扫至 `protocolTreasury`，二者合起来对应 `market.totalLeveragedInterest`） | |
| `LendMarketRegistered(uint256 indexed verseId,address indexed uAsset,uint256 interestRate)` | `POLendUpgradeable` | `registerLendMarket` 成功注册 verse 杠杆市场 | 市场注册锚点：uAsset 绑定与注册时利率快照索引；后续 state 迁移起点 | |
| `MarketRefundable(uint256 indexed verseId)` | `POLendUpgradeable` | `markRefundable` 把 Genesis 市场迁至 `Refund` 终态 | 失败 verse 退款资格翻转索引；`claimRefund` 触发前提 | |
| `LeveragedGenesisFinalized(uint256 indexed verseId,address indexed uAsset,uint256 debt,uint256 realInterestSwept,uint256 creditBurned)` | `POLendUpgradeable` | `finalizeLeveragedGenesis` 把 Genesis 市场迁至 `Locked` 并锁债 | 成功 verse 锁债(debt mint)与 treasury 清扫审计；无条件发射(real-only 市场 `creditBurned==0`)；credit-only 市场 `realInterestSwept==0` | |
| `LeveragedYTRecorded(uint256 indexed verseId,address indexed yt,uint256 totalLeveragedYT)` | `POLendUpgradeable` | `recordLeveragedYT` 记录锁定 verse 的 YT 与分发总量 | YT 绑定与 pro-rata 分发总量索引 | |
| `ClaimRefund(uint256 indexed verseId,address indexed user,address indexed to,uint256 refundedAmount)` | `POLendUpgradeable` | `claimRefund` 在 Refund 终态把 real-uAsset 利息退回给用户 | Refund 终态的 real `uAsset` 退回流水索引；与 credit 部分 GenesisCredit 退回物理隔离；credit-only 参与者不触发（`realPaid==0`）；real 腿位独立消费，credit 腿 defer 后的第二次 `claimRefund` 重试只补 credit 腿、返回 0 且不重复 emit 本事件 | |
| `CreditRefunded(uint256 indexed verseId,address indexed user,address indexed to,uint256 amount)` | `POLendUpgradeable` | `claimRefund` 在 Refund 终态把 GenesisCredit 托管余额退回给 credit 用户 | Refund 终态的 GenesisCredit 退回流水索引；与 real 部分 `uAsset` 退回物理隔离；`to` 恒为发起 `claimRefund` 的调用者本人（`msg.sender`），与 real 部分 `ClaimRefund.to` 可不同，索引器须分别按实际收款人入账；credit 腿曾 defer（`CreditRefundPending`）时，第二次 `claimRefund` 重试成功补齐 credit 腿才 emit 本事件（该次调用返回 0、不重复 emit `ClaimRefund`） | |
| `CreditRefundPending(uint256 indexed verseId,address indexed user,uint256 amount)` | `POLendUpgradeable` | `claimRefund` 本次调用中 credit 腿转移失败（GenesisCredit 暂停、或 POLendUpgradeable 已被摘除 sink）时 | credit 腿 defer 信号：同笔调用不回滚已完成的 real 腿，credit 仍托管、credit 腿位不消费；调用者待恢复后再次 `claimRefund` 只补 credit 腿（成功才 emit `CreditRefunded`），索引器须将本事件与 `CreditRefunded` 区分、不得按已退款入账 | |
| `CreditTokenChanged(address indexed uAsset,address indexed oldCredit,address indexed newCredit)` | `POLendUpgradeable` | owner 经 `setCredit` 绑定、替换或解绑 `uAsset -> credit` 映射（`newCredit == address(0)` 为解绑） | uAsset 级 credit token 绑定变更审计；仅影响此后新进入的冷 Verse 首次解析，已缓存 `market.creditToken` 的 Verse 与正常 `leveragedGenesis` 不受影响 | |
| `CreditRouterChanged(address indexed oldRouter,address indexed newRouter)` | `POLendUpgradeable` | owner 经 `setCreditRouter` 变更受信地址 | 记录启用、轮换和撤销，`newRouter == address(0)` 表示禁用转发 | |

目标事件面必须覆盖 `POLendUpgradeable.executeGlobalSettlement(...)` 产生的 leveraged residual 与 settlement dust reserve 记账结果，以及 GenesisCredit 抵扣路径（`leveragedGenesisWithCredit` / `leveragedGenesisWithCreditFor` / `finalizeLeveragedGenesis` burn / Refund 退 credit / `setCredit` / `setCreditRouter`）产生的会计与配置变化。若实现只依赖 token transfer 或内部状态变化，则属于事件面缺口。

### 2.3 GenesisCredit 冷启动层

| 事件 | 触发模块 | 触发时机 | 用途 | 状态 |
| --- | --- | --- | --- | --- |
| `MintCapUpdated(address indexed minter,uint256 oldCap,uint256 newCap)` | `GenesisCredit` | owner 调 `setMintCap` 成功后 | 每链 minter 累计铸币硬顶变更审计（含上调扩容、下调封顶与团队临时直铸额度） | |
| `CreditSinkUpdated(address indexed sink,bool enabled)` | `GenesisCredit` | owner 调 `setCreditSink` 且 sink 标志实际变更时（重复设置同一标志不发） | sink 注册/移除审计：`enabled == true` 为该地址成为已注册 sink、`false` 为移除；空 sink 集允许 mint/burn（空投发行不依赖 sink），sink 注册仅决定用户↔用户非零转账是否可经该侧放行，与 `MintCapUpdated` 同属 owner 配置审计 | |
| `Minted(address indexed minter,address indexed to,uint256 amount)` | `GenesisCredit` | minter 调 `mint` 成功后 | 按需增发流水审计；与 LayerZero OFT `_credit` 跨链入账（仅发 `Transfer(0x0, to, amount)`）明确区分 | |
| `Paused(address account)` | `GenesisCredit`（来源 OZ Pausable） | owner 调 `pause` 成功后 | owner 应急暂停开关审计：pause 生效锚点，此后全部 ERC20 状态变更路径 revert `EnforcedPause` | |
| `Unpaused(address account)` | `GenesisCredit`（来源 OZ Pausable） | owner 调 `unpause` 成功后 | owner 应急暂停开关审计：暂停解除锚点，token 移动恢复（含 mint / 桥 / finalize burn / refund transfer 的阻断解除） | |
| `MerkleCampaignCreated(uint256 indexed campaignId,address indexed credit,bytes32 merkleRoot,bool requireSigner,address signer,uint64 startTime,uint64 endTime,uint256 cap)` | `GenesisCreditDistributor` | owner 调 `createMerkleCampaign` 成功后 | 通道 A 静态快照活动建档审计（记录不可变 `credit` 与 `requireSigner` 认证模式） | |
| `MerkleCampaignUpdated(uint256 indexed campaignId,bytes32 merkleRoot,address signer,uint64 startTime,uint64 endTime,uint256 cap,bool paused)` | `GenesisCreditDistributor` | owner 调 `updateMerkleCampaign` 或单字段 setter（root/signer/cap/paused）成功后 | 通道 A 活动配置变更、热签轮换、额度扩容与单活动暂停审计 | |
| `MerkleClaimed(uint256 indexed campaignId,address indexed credit,address indexed account,address to,uint256 amount)` | `GenesisCreditDistributor` | 用户调 `claimMerkle` 成功后 | 通道 A 领券流水（同时记录权益主体 `account` 与收款地址 `to`） | |
| `VoucherPoolCreated(uint256 indexed poolId,address indexed credit,address signer,uint64 startTime,uint64 endTime,uint256 cap,uint256 maxClaimAmount)` | `GenesisCreditDistributor` | owner 调 `createVoucherPool` 成功后 | 通道 B 动态凭证池建档审计（记录不可变 `credit`、`signer`、单笔上限与池硬顶） | |
| `VoucherPoolUpdated(uint256 indexed poolId,address signer,uint64 startTime,uint64 endTime,uint256 cap,uint256 maxClaimAmount,bool paused)` | `GenesisCreditDistributor` | owner 调 `updateVoucherPool` 或单字段 setter（signer/cap/paused）成功后 | 通道 B 凭证池配置变更、热签轮换、额度扩容与单池暂停审计 | |
| `VoucherClaimed(uint256 indexed poolId,bytes32 indexed voucherId,address indexed credit,address account,address to,uint256 amount)` | `GenesisCreditDistributor` | 用户调 `claimVoucher` 成功后 | 通道 B 动态凭证领券流水（记录 `voucherId`、权益主体 `account` 与收款地址 `to`） | |
| `Paused(address account)` | `GenesisCreditDistributor`（来源 OZ Pausable） | owner 调 `pause` 成功后 | 分发器全局领券暂停生效锚点（仅阻断 `claimMerkle` / `claimVoucher` 的领券 mint，不阻断管理员修复；用户↔用户转账恒被 sink gate 阻断，与分发器暂停无关） | |
| `Unpaused(address account)` | `GenesisCreditDistributor`（来源 OZ Pausable） | owner 调 `unpause` 成功后 | 分发器全局领券暂停解除锚点 | |

`GenesisCreditDistributor` 领券签名域为 `EIP712("GenesisCreditDistributor", "1")`（`name = "GenesisCreditDistributor"`、`version = "1"`），primary type `MerkleClaim` / `VoucherClaim`；typehash 与只读 `domainSeparator()` 的 canonical 记载见 [polend/core.md §8.1](polend/core.md#81-genesiscreditdistributor-eip-712-域与签名类型canonical) 与 [invariants.md INV-33](invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量)。通道 A `claimMerkle` 仅在创建时锁定的 `requireSigner == true` 时校验 `MerkleClaim` EIP-712 签名（`requireSigner == false` 时跳过 `deadline`/`signature` 校验，仍可 emit `MerkleClaimed`）；通道 B `claimVoucher` 始终校验 `VoucherClaim` EIP-712 签名。

### 2.4 Swap 与 LP

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `PoolInitialized(PoolId indexed poolId, address indexed liquidityToken, Currency indexed currency0, Currency currency1, bool dynamicFeeDisabled)` | `MemeverseUniswapHookUpgradeable` | 池初始化 | poolId 与 LP token 建档；末位 `dynamicFeeDisabled` 回显建池时一次定型的每池费率模式（`true` = 静态费率池：费率恒为 `max(FEE_BASE_BPS, launchFeeBps(t))`，动态分量关闭；`false` = 动态费率池），可与 hook 只读 view `MemeverseUniswapHookUpgradeable::poolDynamicFeeDisabled(poolId)` 互校。`dynamicFeeDisabled` 参数已随实现落地（`PoolInitializationAuthorized` 事件保持不变） |
| `LiquidityAdded(PoolId indexed poolId, address indexed provider, address indexed to, uint128 liquidity, uint256 amount0, uint256 amount1)` | `MemeverseUniswapHookUpgradeable` | Core 加减池 | LP 头寸变动 |
| `LiquidityRemoved(PoolId indexed poolId, address indexed provider, uint128 liquidity, uint256 amount0, uint256 amount1)` | `MemeverseUniswapHookUpgradeable` | Core 加减池 | LP 头寸变动 |
| `LPFeeCollected(PoolId indexed poolId, Currency indexed currency, uint256 amount, uint256 feePerShare)` | `MemeverseUniswapHookUpgradeable` | fee 归集时 | LP 每份额费用累计跟踪。可按 pool/currency 直接 filter |
| `ProtocolFeeCollected(PoolId indexed poolId, Currency indexed currency, address indexed treasury, uint256 amount)` | `MemeverseUniswapHookUpgradeable` | fee 归集时 | 协议费归集跟踪。可按 treasury 直接 filter 做 per-treasury 对账 |
| `FeesClaimed(PoolId indexed poolId, address indexed user, Currency indexed currency0, Currency currency1, uint256 fee0Amount, uint256 fee1Amount)` | `MemeverseUniswapHookUpgradeable` | LP 提取收益时 | 已领取 fee 对账 |
| `PublicSwapResumeTimeUpdated(PoolId indexed poolId, uint40 oldResumeTime, uint40 newResumeTime)` | `MemeverseUniswapHookUpgradeable` | pool-level 公开 swap 恢复时间更新 | unlock 后公开 swap 保护窗口可观测性 |
| `YTFlashSwapPOLForYT(uint256 indexed verseId, address indexed payer, address indexed recipient, uint256 exactYTOut, uint256 polInUsed, address referrer)` | `MemeverseYTFlashSwapRouter` | `swapPOLForExactYT` 全部 delta/余额/allowance 结清并 baseline 恢复后 | POL→精确 YT flash swap 成交流水；`payer` 恒为 `msg.sender`。|
| `YTFlashSwapYTForPOL(uint256 indexed verseId, address indexed payer, address indexed recipient, uint256 exactYTIn, uint256 polOut, address referrer)` | `MemeverseYTFlashSwapRouter` | `swapExactYTForPOL` 全部 delta/余额结清并 baseline 恢复后 | 精确 YT→POL flash swap 成交流水；`payer` 恒为 `msg.sender`。|

以上均为当前实现。

**旧推荐机制事件（已删除）**：旧机制的三个 hook 事件——旧签名（无 referee）的 `ReferralRebateAccrued(address indexed referrer, Currency indexed currency, uint256 amount)`、hook 版 `ReferralRebateClaimed(address indexed referrer, address indexed recipient, Currency indexed currency, uint256 amount)`、`ReferrerRebateBpsUpdated(uint256 oldBps, uint256 newBps)`——已随旧机制整体删除，现行代码不再发出，不在本文事件面内（删除清单见 [referral/README.md §20](referral/README.md#20-旧推荐机制删除清单)）；本段只为读取历史日志的索引器保留区分说明。同名的 `ReferralRebateAccrued` / `ReferralRebateClaimed` 由 Registry 发出，签名见 §2.7；历史日志里的旧事件与 Registry 的新事件按发射合约地址区分。其中新 `ReferralRebateClaimed` 与旧 hook 版事件参数类型相同，topic0 相同。indexed 参数的 topic 位置不同：旧版 topic2 为 `recipient`、topic3 为 `currency`，新版相反。`ReferralRebateAccrued` 因新增 `referee` 参数，签名与 topic0 均不同。

**返佣对 `ProtocolFeeCollected.amount` 语义的影响**：`ProtocolFeeCollected.amount`（on hook）是国库实收，等于 `protocolFee − 推荐返佣金额 − 折扣金额`（`protocolFee` 即 [referral/README.md](referral/README.md) 的记号 `P`：折扣前的毛协议费金额）。同一笔 swap 内的对账式为 `ProtocolFeeCollected.amount + ReferralRebateAccrued.amount + RefereeDiscountApplied.amount = protocolFee`；后两者是 Registry 事件（§2.7），该笔金额为 0 时不发事件、按 0 计。「有绑定关系」不等于「国库金额变小」：返佣或折扣为 0 的情形（未绑定、币种不合格、窗口外、比例或取整为 0）见 [referral/README.md §9.3](referral/README.md#93-结算规则)、[§10.1](referral/README.md#101-结算入账规则onreferredswap)，对应事件不发、份额归国库。其中这一笔没有推荐人（hook cache 未绑定且这一笔 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的地址无效，版本化信封规则见 [referral/README.md §5.1](referral/README.md#51-hookdata-的推荐人地址)）不调 `MemeverseReferralRegistryUpgradeable.sol::onReferredSwap`（首笔仍调 `MemeverseReferralRegistryUpgradeable.sol::onFirstSwap`），国库拿完整 `protocolFee`；preorder settlement 路径两个入口都不调，`ProtocolFeeCollected.amount` 同样为完整 `protocolFee`。

**`ReferralRebateAccrued` 的 CEI 与触发边界**：返佣累计是 Registry 在 `MemeverseReferralRegistryUpgradeable.sol::onReferredSwap` 内的 effect（累加 `pendingRebate`，`amount > 0` 才 emit），先于 hook 的国库 take 与 custody take；`ProtocolFeeCollected` 在两者之后发出。exact-out 输出侧路径的 Registry 记账在 beforeSwap、take 在 afterSwap，先后顺序不变。规则正文见 [referral/README.md §9.3](referral/README.md#93-结算规则)、[§10.1](referral/README.md#101-结算入账规则onreferredswap)。

**`ReferralRebateClaimed` 的 CEI**：领取入口是 Registry 的 `MemeverseReferralRegistryUpgradeable.sol::claimRebate`：先把 `pendingRebate` 清零并 emit，再调 hook 的 `MemeverseUniswapHookUpgradeable.sol::payRebate` 从 custody 转账；转账失败整笔回滚，清零与事件一并回滚。规则正文见 [referral/README.md §10](referral/README.md#10-返佣账本custody-与领取)。

### 2.4.1 Token 模块（Memecoin / MemePol / GenesisCredit）

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `Transfer(address indexed from, address indexed to, uint256 value)` | `Memecoin` / `MemePol`（经 `OutrunERC20Init._update`，`src/common/token/OutrunERC20Init.sol::_update`）；`GenesisCredit`（经 vendored OZ `lib/openzeppelin-contracts-upgradeable/lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol::_update`（`GenesisCredit.sol::_update` pause 门后 super 链），同签名同 topic0） | mint 为 `Transfer(0x0, account)`、burn 为 `Transfer(account, 0x0)`、转账为 `Transfer(from, to)` | token 供给变更的见证事件；mint/burn 由零地址方向标识。可按 from/to 直接 filter |
| `OFTSent(bytes32 indexed guid, uint32 dstEid, address indexed fromAddress, uint256 amountSentLD, uint256 amountReceivedLD)` | `Memecoin` / `MemePol`（经 `OutrunOFTCoreInit.sol::send`）；`GenesisCredit`（经 vendored `lib/devtools/packages/oft-evm/contracts/OFTCore.sol::send`/`::_send`，同签名同 topic0） | 源端跨链发出成功 | 源端跨链转出流水；可按 `fromAddress` 直接 filter |
| `OFTReceived(bytes32 indexed guid, uint32 srcEid, address indexed toAddress, uint256 amountReceivedLD)` | `Memecoin` / `MemePol`（经 `OutrunOFTCoreInit.sol::_lzReceive`）；`GenesisCredit`（经 vendored `lib/devtools/packages/oft-evm/contracts/OFTCore.sol::_lzReceive`，同签名同 topic0） | 目的端到账成功 | 目的端跨链到账流水；可按 `toAddress` 直接 filter |

以上均为当前实现。

**`Transfer` 的全仓发射面**：仓内（`src/**`）其余 `Transfer` 发射合约全部汇入 `src/common/token/OutrunERC20Init.sol::_update` 唯一 emit 位——`UniswapLP.sol`（swap 模块 LP token，经 `OutrunERC20PermitInit.sol`）、`SplitterToken.sol` / `PrincipalToken.sol` / `YieldToken.sol`（polend 模块，经 `OutrunERC20Init.sol`，PT/YT 继承 `SplitterToken`）与 `MemecoinYieldVault.sol` 份额（yield 模块，经 `OutrunERC20PermitInit.sol` / `OutrunERC20VotesInit.sol`）——每次供给变更（mint/burn）与转账均 emit 同签名（同 topic0）的 `Transfer`。按 §2.4.1 建 `Transfer` 发射源清单的索引器须将上述合约与表内 `Memecoin` / `MemePol` / `GenesisCredit` 一并纳入；各合约 mint/burn 的业务语义以各模块事件表（§2.2 polend、§2.4 swap、§2.5 yield）为准。本段不展开各发射方的供给守恒——token 模块守恒语义见下方「`Transfer` 与供给守恒」段与 INV-09A，此处只做发射面归因。

**`Transfer` 与供给守恒**：mint（`from = address(0)`）与 burn（`to = address(0)`）是 token 单通道供给变更的见证；守恒语义见 [docs/spec/invariants.md INV-09A](invariants.md#inv-09a-token-burn-守恒与-oft-公开-send)。公开 send 路径源端 burn 1X、目的端单次 mint 1X，无跨链通胀例外（见 INV-09A）。

**`OFTReceived` 的 to=0 语义**：`send` 传 `to = bytes32(0)` 时，事件 `toAddress` 参数与 `endpoint.sendCompose` 路由均使用重映射前的 `address(0)`（`OutrunOFTCoreInit.sol::_lzReceive` 直接使用消息解码出的 `toAddress`），而余额经 `OutrunOFTInit.sol::_credit` 重映射后实际 mint 至 `0xdead` 哨兵；事件 toAddress 与余额落点不一致，按 `toAddress` 过滤的监控需知悉该分叉。（`GenesisCredit` 官方 OFT 栈同款 0xdead 重定向见 [layerzero-oapp-oft.md §3.4](interoperation/layerzero-oapp-oft.md#34-oft-精度与-dust-边界通用含第三方直接-ioftsend符号锚定仓内-outrunoft-栈credit-路径基于官方-oft-栈直连见-35) / [INV-09A](invariants.md#inv-09a-token-burn-守恒与-oft-公开-send)）同时该路由在 endpoint 队列留下**永久 pending 槽**：`MessagingComposer.sendCompose` 对 `to` 无守卫，照写 `composeQueue[token][0][guid][0] = keccak256(message)` 并 emit `ComposeSent`；该槽无收敛路径——`MessagingComposer.lzCompose` 对无代码目标（0 地址/普通 EOA）的高层调用经 solc 0.8.x EXTCODESIZE 前置检查 revert（`RECEIVED_MESSAGE_HASH` 写入随整笔交易回滚），executor 投递同样 revert（`LzComposeAlert` + 重试恒失败），同槽重写 `sendCompose` 报 `LZ_ComposeExists`，故槽位永久停留 `keccak256(message)`，监控信号为 `ComposeSent` 恒无对应 `ComposeDelivered`（预期终态，不可修复）。同族一般化：`to` 为任意无 composer 代码地址（含普通 EOA——用户普通 OFT 转账误带非空 composeMsg 即触发，非自伤）时机制相同。operations.md §3.13 步骤 4 的免许可 `lzCompose` 重驱动仅对实现 `lzCompose` 的 composer 目标（dispatcher/staker）成立，对无代码目标不适用。

### 2.5 Yield / Governance / Cross-chain

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)` | `MemecoinYieldVault` | `deposit` / `mint` 存入（同步，类 ERC-4626） | vault 份额存入流水；签名已与 ERC-4626 标准 `Deposit` 逐字节一致 |
| `Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares)` | `MemecoinYieldVault` | `redeem` / `withdraw`（claim）转出成熟队列锁定的 assets 时 | vault claim 流水；类 ERC-7540 claim 模式（见 [governance-yield-details.md §6.2](governance/governance-yield-details.md#62-类-erc-7540-claim-模式与-erc-4626-语义偏离声明)）。`Withdraw.shares` 语义：claim 下它取**本次 claim 实际转出 assets 对应的、`requestRedeem` 时已烧的份额**（按 request 锁定率回算），**非** claim 时刻的 burn 量（claim 不触碰份额，份额已在 request 时烧）。|
| `RedeemRequest(...)` | `MemecoinYieldVault` | `requestRedeem`（request：烧份额 + 锁定 assets + 入队）时 | vault 赎回请求流水；类 EIP-7540（完整签名锚定 `MemecoinYieldVault.sol::RedeemRequest` 声明；描述 controller / owner / sender / shares / lockedAssets 维度）。`lockedAssets`（未索引 `uint256`）= `requestRedeem` 时按当时汇率锁定的资产值（由 `MemecoinYieldVault.sol::_convertToAssets` 算），索引器可直接从 event log 观察 request 时的锁定价值，无需读 storage；该值即同笔 request 写入 `RedeemRequestEntry.lockedAssets` 并作为后续 `redeem`/`withdraw` claim 的 per-entry floor-payout 基数。事件已 emit（含 `lockedAssets` 字段，已落地）。 |
| `AccumulateYields(address indexed yieldSource, uint256 yield, uint256 exchangeRate)` | `MemecoinYieldVault` | `MemecoinYieldVault.sol::_accumulateYield` 非空仓分支收益入账后 | vault 收益流水；`exchangeRate` 为 yield 入账后的快照 = `1e18 * (totalAssets + virtualAssets) / (totalSupply() + virtualAssets)`（永久虚拟资产缓冲（`virtualAssets`）阻尼，口径见 [governance-yield-details.md §4.1](governance/governance-yield-details.md#41-虚拟资产缓冲virtualassets)），即每 1e18 份额的资产价值；`yieldSource` 为收益入账发起方（`msg.sender`，协议路径为 yield dispatcher） |
| `DelegateChanged(address indexed delegator, address indexed fromDelegate, address indexed toDelegate)` | `MemecoinYieldVault`（仓内唯一 votes token 消费方；声明源自 OZ `lib/openzeppelin-contracts-upgradeable/lib/openzeppelin-contracts/contracts/governance/utils/IVotes.sol`（经 `IERC5805` 继承），经仓内 vendored port `OutrunVotesInit.sol::_delegate` emit） | `OutrunVotesInit.sol::delegate` / `::delegateBySig` 委托变更时；每次成功 `_delegate` 无条件 emit——含票权为零的委托激活/变更（此时**仅** emit 本事件、不伴随 `DelegateVotesChanged`，因 `_moveDelegateVotes` 的 `from != to && amount > 0` 门不满足） | 委托关系审计与票权激活锚点：份额本身不产生票权，持有人须先委托激活 checkpoint 才产生票权，未 delegate 时 `getPastVotes` 恒为零（canonical 语义见 [governance-yield-details.md §2.2](governance/governance-yield-details.md#22-票权激活前提与归属)）；`delegate(self)` 零 token 移动即可改变票权归属，`Transfer` 对委托状态零信息量。 |
| `DelegateVotesChanged(address indexed delegate, uint256 previousVotes, uint256 newVotes)` | `MemecoinYieldVault`（emit 位 `OutrunVotesInit.sol::_moveDelegateVotes`，声明源同上行 OZ `IVotes` 接口） | 两条路径：①显式委托路径——`delegate` / `delegateBySig` 引起非零票权在 delegate 间迁移；②份额移动路径——份额 mint/burn/transfer 经 `OutrunERC20VotesInit.sol::_update` → `OutrunVotesInit.sol::_transferVotingUnits` 移动**已委托**账户的票权（未 delegate 的一侧解析为 `address(0)`、永不 emit；双方 delegate 相同的转账（含双方均未委托）与零值移动整体不 emit）。边界：`_moveDelegateVotes` 仅在 `from != to` 且 `amount > 0` 时 emit，且每侧仅非零地址 emit（mint 的 to 侧、burn 的 from 侧；`address(0)` 腿本身不 emit） | 委托票权 checkpoint 的逐事件流重建（票权历史对账的唯一可订阅信号源）；`AccumCycleVotes` 参与率监控的上游锚点（委托激活是票权存在的前提）。事件值为原始份额投票单位（`_delegateCheckpoints` checkpoint 原值），非资产计价票权——`getVotes` / `getPastVotes` 经 `MemecoinYieldVault.sol::_convertVotes` / `::_convertPastVotes` override 按 vault 汇率换算（口径见 [governance-yield-details.md §4.1](governance/governance-yield-details.md#41-虚拟资产缓冲virtualassets)），对账须先换算。 |
| `CycleStarted(uint128 indexed cycleId, uint128 startTime, uint128 endTime, address[] tokens, uint256[] balances)` | `GovernanceCycleIncentivizerUpgradeable` | 初始化（cycle 1）与每次 `finalizeCurrentCycle` 开启新周期时 | 周期开启锚点；`tokens/balances` 为周期起始 treasury ledger 快照（双 emit 位同源：initialize 位 `balances` 取 `__GovernanceCycleIncentivizer_init` 中 `_registerTreasuryToken` 写入 storage 的初始入账种子，finalize 位取 `finalizeCurrentCycle` 回填后的结转值，两者口径一致）；canonical 部署流下 `Governor` 零余额，故 initialize 位 `balances` 恒为 0（等于初始入账种子 0） |
| `CycleFinalized(uint128 indexed cycleId, uint128 endTime, address[] treasuryTokens, uint256[] balances, address[] rewardTokens, uint256[] rewards)` | `GovernanceCycleIncentivizerUpgradeable` | `finalizeCurrentCycle` 成功时 | 周期终结与划拨结果：treasury ledger 终值 + reward ledger 划拨明细；`endTime` 字段为 finalize 执行时刻时间戳 |
| `RewardClaimed(address indexed user, uint128 indexed cycleId, address indexed token, uint256 amount)` | `GovernanceCycleIncentivizerUpgradeable` | `claimReward` 成功发放时 | 用户奖励领取流水 |
| `TreasuryIncomeRecorded(uint256 indexed cycleId, address indexed token, address indexed sender, uint256 amount)` | `GovernanceCycleIncentivizerUpgradeable` | `recordTreasuryIncome` 记账时（纯账本动作，无 token transfer） | treasury 入账流水 |
| `TreasuryBalanceSynced(uint256 indexed cycleId, address indexed token, uint256 balance)` | `GovernanceCycleIncentivizerUpgradeable` | `syncTreasuryBalance` 成功时（纯账本动作，无 token transfer；permissionless） | treasury ledger 整额对账流水（balance 为 sync 后的 ledger 值） |
| `TreasuryAssetSpendRecorded(uint256 indexed cycleId, address indexed token, address indexed receiver, uint256 amount)` | `GovernanceCycleIncentivizerUpgradeable` | `recordTreasuryAssetSpend` 记账时（纯账本动作，无 token transfer） | treasury 支出流水 |
| `AccumCycleVotes(uint256 indexed cycleId, address indexed user, uint256 votes)` | `GovernanceCycleIncentivizerUpgradeable` | Governor 投票后回调 `accumCycleVotes` 时；cycleId 为 cast 时刻的当前周期 | 周期内投票权累计；reward 公式（userVotes / totalVotes）的分子数据源 |
| `TreasuryTokenRegistered(address indexed token)` | `GovernanceCycleIncentivizerUpgradeable` | `registerTreasuryToken` 成功时；治理组件初始化部署路径亦对每个 init token 触发一次 | treasury token 注册审计；`Governor.recordTreasuryTokenRegistration` 回调的配套信号 |
| `TreasuryTokenUnregistered(address indexed token)` | `GovernanceCycleIncentivizerUpgradeable` | `unregisterTreasuryToken` 成功时（该 token 同时是 reward token 时连带撤销其 reward 注册与当期 reward 记账，但**不**触发 `RewardTokenUnregistered`——该事件仅由显式 `unregisterRewardToken` 触发） | treasury token 注销审计 |
| `RewardTokenRegistered(address indexed token)` | `GovernanceCycleIncentivizerUpgradeable` | `registerRewardToken` 成功时 | reward token 注册审计 |
| `RewardTokenUnregistered(address indexed token)` | `GovernanceCycleIncentivizerUpgradeable` | `unregisterRewardToken` 成功时 | reward token 注销审计 |
| `RewardRatioUpdated(uint256 oldRatio, uint256 newRatio)` | `GovernanceCycleIncentivizerUpgradeable` | `updateRewardRatio` 成功时 | treasury→reward 划拨比例变更审计；比例在 `finalizeCurrentCycle` 时取最新值 |
| `OFTProcessed` | `YieldDispatcherUpgradeable` | OFT compose 到账处理（`lzCompose`，真实 compose guid）；同链费用分发 `distributeSameChain`（guid 恒为 `bytes32(0)`，launcher 同链分支调用） | 收益路由结果；no-code receiver（EOA / 未部署地址，含 `address(0)`）不按 tokenType 分流（旧：MEMECOIN → burn、UASSET → `protocolTreasury`）；非零金额在 `_settleToContract` 的直接调用处 fail closed revert（无具名错误：MEMECOIN 经 `asset()` 空返回 ABI-decode revert、UASSET 经 `_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 EXTCODESIZE 检查 revert）——整笔交易回滚、CEI 写入回滚、`composeStates` 保持 `None`、endpoint 队列 pinned、帧保持可重试；`burnedAtDispatcher` 字段保留兼容但此后恒为 `false`（`_settle` 局部 `isBurned` 同）；对账语义（fallback 吸收、零金额/自引用分支）见 [operations.md §3.13](../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)。|
| `ComposeSettled(bytes32 indexed guid, address indexed token, address indexed receiver, TokenType tokenType, uint256 amount, bool burnedAtDispatcher)` | `YieldDispatcherUpgradeable` | 已投递未执行 compose 兜底结算完成 | `settlePendingCompose` 成功时触发；`tokenType` 为消息解码的结算类型（MEMECOIN→yieldVault / UASSET→governor），对账可直接按事件字段分账、无需 receiver 角色映射。`burnedAtDispatcher` 现恒为 `false`（no-code receiver 分支移除、改由 `_settleToContract` 直接调用 fail closed revert，字段保留兼容），其余语义与伪造帧边界（`token` 键不保证真实桥接 token，对账须按已知 token 地址过滤）见 [operations.md §3.13](../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)。|
| `ComposeRejected(bytes32 indexed guid,address indexed token,uint256 amount)` | `YieldDispatcherUpgradeable` / `OmnichainMemecoinStakerUpgradeable` | 畸形 compose payload 被消费（无资金移动） | 畸形 compose payload 被消费（置 `Settled`、不结算、无资金移动）的信号；两个 composer 同签名发出，`amount` 语义按 composer 分流（dispatcher 短帧报 0、staker 恒为可读 amountLD）。完整触发面、帧长分叉与自伤边界见 [operations.md §3.13 / §3.13.1](../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)。|
| `ProtocolTreasuryChanged(address indexed oldTreasury, address indexed newTreasury)` | `YieldDispatcherUpgradeable` | `setProtocolTreasury` 成功时（owner 旋转协议金库，`onlyOwner`） | `YieldDispatcherUpgradeable.sol::setProtocolTreasury` 在 owner 旋转 `protocolTreasury` 后 emit；`oldTreasury` = 旧金库，`newTreasury` = 新设的非零金库。对账：标识 owner 旋转协议金库配置——该地址保留为部署/配置面（`initialize` 参数与 `onlyOwner` setter），不再作为任何结算路径的资金去向（no-code receiver 帧在 `_settleToContract` 直接调用处 fail closed revert、可重试，见 [operations.md §3.13](../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)），索引器据此追踪可配置协议金库旋转。 |
| `StakingComposeSettled(bytes32 indexed guid, address indexed memecoin, address indexed receiver, uint256 amount)` | `OmnichainMemecoinStakerUpgradeable` | 已投递未执行 compose 兜底结算完成 | `settlePendingCompose` 成功时触发；事件不含 `yieldVault`（release 路径刻意只读 composeMsg 首 word、不触碰 vault，见 IOmnichainMemecoinStaker 接口 MalformedComposeMsg @dev）；意图 vault 需从目的链 endpoint `ComposeSent` message 重解码（operations.md §3.13.1 步骤 1）；事件身份即「裸币释放、未建仓」信号——份额/治理票让渡属 §3.13.1 语义分叉，对账须按事件身份入账（裸币转账），勿按「本应建仓」补记。|
| `OmnichainMemecoinStaking` / `OmnichainMemecoinStakingProcessed` | interoperation/staker | 发起远端 staking / 远端处理完成 | 跨链 staking 追踪。对账注意：①receiver 为 staker 自身或无出口合约时 `Processed` 事件可自伤伪造、资金零移动，须按 receiver 过滤后核对余额；②截断时实际质押 = `amountSentLD`、余量同交易退回（核对 `amountSentLD + remainder == amount`）；③`yieldVault == address(0)` 有合规无 vault 与 vault word 脏位降级两源，须重解码 message 判别。完整机制见 [operations.md §3.13.1](../operations.md#3131-跨链-staking-compose-的人工重试omnichainmemecoinstakerupgradeable) / [interoperation-details §4.5](interoperation/interoperation-details.md#45-金额截断余量退款与源链事件语义)。 |
| `OmnichainMemecoinDelegated(bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver, address delegatee)` | `OmnichainMemecoinStakerUpgradeable` | 256 字节委托帧的 vault deposit 成功且 `delegateBySig` 委托生效时（先于同帧的 `OmnichainMemecoinStakingProcessed`） | 跨链 staking 委托成功流水：份额票权已按帧内 receiver 自己签名的授权委托给 `delegatee`。|
| `OmnichainMemecoinDelegationFailed(bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver)` | `OmnichainMemecoinStakerUpgradeable` | 256 字节委托帧的委托段任何失败（签名无效/过期、nonce 已用、签名者 ≠ receiver、委托 word 畸形、vault `DOMAIN_SEPARATOR()` 读取失败、委托段 gas 津贴内 OOG）或 vault 缺失 fallback（`yieldVault` 报 `address(0)`）时（先于同帧的 `OmnichainMemecoinStakingProcessed`） | 「质押成功、委托缺席」降级信号（fail-soft：质押结算不受影响、帧不回滚不消费），运维按本事件监控委托缺席、勿按失败质押处理。|

**`AccumulateYields` 的空仓静默面**：非零收益且 `totalSupply() == 0` 时 `MemecoinYieldVault.sol::_accumulateYield` 直接 burn 收益、不发本事件，对账须以底层 token 的 `Transfer(to=0)` 核对销毁；`yield == 0` 时 `_accumulateYield` 早退（不 burn、不 emit、账本不变），任何仓态下均无本事件；dispatcher 结算路径的对应提示见本表 `OFTProcessed` / `ComposeSettled` 行与 [governance-yield-details.md §5](governance/governance-yield-details.md#5-为什么-totalsupply--0-时要-burn-yield)。

**`Deposit` / `Withdraw` / `RedeemRequest` 与 ERC-4626 / 类 ERC-7540 对齐**：`Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)` 签名已与 ERC-4626 标准 `Deposit` 逐字节一致，`deposit` / `mint`（同步）复用同一事件、不新增 `Deposit` 变体。类 ERC-7540 claim 模式已落地（见 [governance-yield-details.md §6.2](governance/governance-yield-details.md#62-类-erc-7540-claim-模式与-erc-4626-语义偏离声明)）：`requestRedeem` emit `RedeemRequest(...)`（类 EIP-7540，完整签名锚定 `MemecoinYieldVault.sol::RedeemRequest` 声明），`redeem` / `withdraw`（claim）emit ERC-4626 标准 `Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares)`。`Withdraw` / `RedeemRequest` 已由代码 emit；`RedeemRequest` 含未索引 `lockedAssets`（`uint256`，= `requestRedeem` 时按当时汇率由 `MemecoinYieldVault.sol::_convertToAssets` 锁定的资产值，索引器可直接观察 request 时锁定价值、无需读 storage；已落地）。

### 2.6 组件部署（MemeverseProxyDeployer）

verse 组件部署阶段（Launcher `Locked` → 部署治理组件）由 `MemeverseProxyDeployer` 发出的部署信号，是索引器建立 verse 组件地址映射与部署监控面的关键锚点：

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `DeployMemecoin(uint256 indexed uniqueId, address memecoin)` | `MemeverseProxyDeployer` | `deployMemecoin` 成功部署 memecoin clone | verseId↔memecoin 地址映射 |
| `DeployPOL(uint256 indexed uniqueId, address pol)` | `MemeverseProxyDeployer` | `deployPOL` 成功部署 POL clone | verseId↔POL 地址映射 |
| `DeployYieldVault(uint256 indexed uniqueId, address yieldVault)` | `MemeverseProxyDeployer` | `deployYieldVault` 成功部署 yield vault clone | verseId↔yieldVault 地址映射 |
| `DeployGovernorAndIncentivizer(uint256 indexed uniqueId, address governor, address incentivizer)` | `MemeverseProxyDeployer` | `deployGovernorAndIncentivizer` 成功部署并初始化 governor/incentivizer 代理对 | verseId↔governor/incentivizer 地址映射；治理组件上线锚点 |

以上均为当前实现。

### 2.7 推荐返佣 Registry 事件面（MemeverseReferralRegistryUpgradeable）

本节事件面与 [docs/spec/referral/README.md §14](referral/README.md#14-事件) 对应；绑定、首笔、活跃/档位、分账、账本与领取的规则正文以该文为准，本节只做索引式目录（签名 + 一句话触发时机）。12 个事件全部由 `MemeverseReferralRegistryUpgradeable` 发出：所有地址参数一律 `indexed`（每条事件不超过 3 个），其余参数为 data。

| 事件 | 触发模块 | 触发时机 | 用途 |
| --- | --- | --- | --- |
| `ReferralBound(address indexed referee, address indexed referrer, uint64 boundAt)` | `MemeverseReferralRegistryUpgradeable` | 白名单 registrar 经 `MemeverseReferralRegistryUpgradeable.sol::bindReferral` 在空槽写入 `LOCAL`，或首笔经 `MemeverseReferralRegistryUpgradeable.sol::onFirstSwap` 在未绑定地址上写入 `LOCAL` 时 | 绑定关系（Friends 表）重建锚点；每链独立 |
| `RefereeFirstTrade(address indexed referee, address indexed referrer, uint64 firstTradeAt)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::onFirstSwap` 写入该链首次公开 swap 的 `firstTradeAt` 时（含零费与 PT/POL）；`referrer` = 首笔这一笔的推荐人：地址有效则是该地址，否则是交易前的绑定，可能为 0 | 首次公开 swap 时钟锚点（返佣与折扣两个期限的共同起点） |
| `ReferralRebateAccrued(address indexed referee, address indexed referrer, address indexed currency, uint256 amount)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::onReferredSwap` 每笔返佣入 pending 且 `amount > 0` 时；`referrer` = 这一笔的推荐人 | 推荐收益累计流水；`ProtocolFeeCollected` 对账项（见 §2.4） |
| `ReferralRebateClaimed(address indexed referrer, address indexed currency, address indexed recipient, uint256 amount)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::claimRebate` 领取成功时 | 推荐收益领取流水；可按 referrer / recipient / currency 直接 filter |
| `RefereeDiscountApplied(address indexed referee, address indexed referrer, address indexed currency, uint256 amount, uint8 tier)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::onReferredSwap` 每笔即时折扣且 `amount > 0` 时；`referrer` = 这一笔的推荐人；`tier` 为该笔所用档位 | 被推荐人折扣流水；`ProtocolFeeCollected` 对账项（见 §2.4）；可按 currency 直接 filter |
| `RefereeActive(address indexed referee, address indexed referrer, uint64 epoch)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::onReferredSwap` 中该被推荐人在本 epoch 首次达到 `A`（币种活跃门槛）时；`referrer` = 这一笔（第一笔达到门槛的 swap）的推荐人 | 活跃达标记录 |
| `ReferrerTierChanged(address indexed referrer, uint8 oldTier, uint8 newTier, uint64 epoch)` | `MemeverseReferralRegistryUpgradeable` | 档位变化时：结算时实时档位不等于 `lastTier`，或活跃达标使档位变化（下一笔生效） | 档位历史 |
| `ReferrerSplitUpdated(address indexed referrer, uint16 oldDiscountBps, uint16 newDiscountBps)` | `MemeverseReferralRegistryUpgradeable` | 推荐人经 `MemeverseReferralRegistryUpgradeable.sol::setReferrerDiscountBps` 改折扣比例时 | 推荐人折扣比例变更审计 |
| `ActivityThresholdUpdated(address indexed currency, uint256 oldThreshold, uint256 newThreshold)` | `MemeverseReferralRegistryUpgradeable` | owner 经 `MemeverseReferralRegistryUpgradeable.sol::setActivityThreshold` 改某币种的 `A` 时 | 币种活跃门槛 `A` 变更审计 |
| `RegistrarUpdated(address indexed registrar, bool allowed)` | `MemeverseReferralRegistryUpgradeable` | owner 经 `MemeverseReferralRegistryUpgradeable.sol::setRegistrar` 改 registrar 白名单时 | registrar 白名单变更审计 |
| `HookUpdated(address indexed hook)` | `MemeverseReferralRegistryUpgradeable` | owner 经 `MemeverseReferralRegistryUpgradeable.sol::setHook` 一次性设置 hook 时 | Registry 到 hook 的接线审计 |
| `EpochStarted(uint64 epochStart)` | `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryUpgradeable.sol::setHook` 设置 `epochStart` 时，与 `HookUpdated` 同一次调用发出 | epoch 起点锚点 |

以上均为当前实现。

- 返佣累计与领取的 CEI、`ProtocolFeeCollected` 对账式见 §2.4 的同名段落。
- Registry 继承 `OutrunOwnableUpgradeable`（与 `MemeverseUniswapHookUpgradeable` / `MemeverseLauncherUpgradeable` 同族；owner 存于 `outrun.storage.Ownable`，只能经 `transferOwnership` 转移，合约上没有 `renounceOwnership` 入口）：基座事件 `OwnershipTransferred`（`initialize` 位与 `transferOwnership` 时发出）不在上表 12 个事件之内，家族归并见 §5。

## 3. 运维配置事件

重点配置事件：

- Launcher：`SetMemeverseSwapRouter`、`SetFundMetaData`、`SetExecutorRewardRate`、`SetPreorderConfig`、`SetGasLimits`、`SetLaunchImpl`、`SetSettlementImpl`、`SetLiquidityImpl`、`SetFeePreviewReader`、`SetMemeverseUniswapHook`、`SetMemeverseProxyDeployer`、`SetYieldDispatcher` 等
  - `SetLaunchImpl(address indexed launchImpl)`：launch sibling 实现指针替换事件，owner-level；脚本单角色模式部署期与 owner `setLaunchImpl(...)` 替换时均以新接线地址 `(launchImpl)` 单值触发。事件不携带旧值，旧值需通过历史日志或 `getLauncherContracts()` 快照对比获取。
  - `SetSettlementImpl(address indexed settlementImpl)`：settlement sibling 实现指针替换事件，owner-level；脚本单角色模式部署期与 owner `setSettlementImpl(...)` 替换时触发，单值不携带旧值。
  - `SetLiquidityImpl(address indexed liquidityImpl)`：liquidity sibling 实现指针替换事件，owner-level；脚本单角色模式部署期与 owner `setLiquidityImpl(...)` 替换时触发，单值不携带旧值。
  - `SetFeePreviewReader(address indexed feePreviewReader)`：fee-preview reader 地址替换事件，owner-level；脚本单角色模式部署期与 owner `setFeePreviewReader(...)` 替换时触发，单值不携带旧值。
  - `SetMemeverseUniswapHook(address memeverseHook)`：hook 地址替换事件，owner-level；`MemeverseLauncherUpgradeable.sol::setMemeverseUniswapHook` 成功后触发，单值不携带旧值，write-once（`HookAlreadyConfigured` 守卫，已配置后恒 revert），零地址具名拒绝并校验与 `memeverseSwapRouter` 的结算接线一致性。
  - `SetMemeverseProxyDeployer(address memeverseProxyDeployer)`：proxy deployer 地址替换事件，owner-level；`MemeverseLauncherUpgradeable.sol::setMemeverseProxyDeployer` 成功后触发，单值不携带旧值，零地址具名拒绝。
  - `SetYieldDispatcher(address yieldDispatcher)`：yield dispatcher 地址替换事件，owner-level；`MemeverseLauncherUpgradeable.sol::setYieldDispatcher` 成功后触发，单值不携带旧值，零地址具名拒绝，跨链费用分发 `SendParam.to` 目标（源链值须与治理链实际地址一致，否则费用进黑洞无回收路径）。
- RegistrationCenter：`SetSupportedUAsset`、`SetDurationDaysRange`、`SetRegisterGasLimit`、`SetMemeverseRegistrar`
  - `SetMemeverseRegistrar(address indexed oldRegistrar, address indexed newRegistrar)`：registrar 指针替换事件，owner-level；`MemeverseRegistrationCenterUpgradeable.sol::setMemeverseRegistrar` 成功后触发，携带旧值与新值（`newRegistrar` 零值被 setter 具名拒绝）。与 launcher 侧同名单参数事件 `SetMemeverseRegistrar(address memeverseRegistrar)`（`MemeverseLauncherUpgradeable.sol::setMemeverseRegistrar`）非同一事件：两签名参数数与 indexed 均不同、topic0 不同，按事件名键控的消费者须以发射合约或完整签名消歧。
- Registrar：`SetRegistrationCenter`、`SetRegistrationGasLimit`
  - `SetRegistrationCenter(address registrationCenter)`：local registrar 注册中心指针替换事件，owner-level；`MemeverseRegistrarAtLocal.sol::setRegistrationCenter` 成功后触发，单值不携带旧值，零地址具名拒绝。
  - `SetRegistrationGasLimit(RegistrationGasLimit registrationGasLimit)`：omnichain registrar 气费调度替换事件，owner-level；`MemeverseRegistrarOmnichainUpgradeable.sol::setRegistrationGasLimit` 成功后触发，携带完整 `RegistrationGasLimit` 结构体（`baseRegistrationGasLimit`/`localRegistrationGasLimit`/`omnichainRegistrationGasLimit`）。
- Hook（Router）：`TreasuryUpdated`、`ProtocolFeeCurrencySupportUpdated`、`LauncherUpdated`、`PoolInitializerUpdated`、`PoolInitializationAuthorized`、`DefaultLaunchFeeConfigUpdated`、`LPTokenImplementationUpdated`、`FacetUpdated`
  - `PoolInitializationAuthorized`：一次性授权消费事件，记录单次池初始化授权。
  - `LauncherUpdated`：hook `initialize` 时以 `(address(0), launcher_)` 触发一次（initializer write-once，运行期无 `setLauncher` 路径，见 [upgradeability.md §3.5](upgradeability.md#35-hook-uups-初始化事实) / [access-control.md §3](access-control.md#3-边界矩阵源码锚点)）。
  - `LPTokenImplementationUpdated`：LP token clone 模板替换事件；`initialize` 时以 `(address(0), impl)` 触发，`setLpTokenImplementation` 时以 `(old, new)` 触发。
  - `FacetUpdated`：`initialize` 时为初始 3 facet 绑定各 emit 一次 `FacetUpdated(role, address(0), facet)`（部署时建立基线，索引器可重建初始绑定）；此后 `setFacet(bytes32 role, address facet)` 成功后 emit，记录 swap / dynamicFee / settlement 三类 facet 地址替换（owner-level）。
- 推荐返佣 Registry：`ReferralBound`、`RefereeFirstTrade`、`ReferralRebateAccrued`、`ReferralRebateClaimed`、`RefereeDiscountApplied`、`RefereeActive`、`ReferrerTierChanged`、`ReferrerSplitUpdated`、`ActivityThresholdUpdated`、`RegistrarUpdated`、`HookUpdated`、`EpochStarted`；完整签名、触发时机与索引用途见 §2.7 的事件目录，规则以 [referral/README.md §14](referral/README.md#14-事件) 为准。
- Interoperation：`SetGasLimits`；`SetDelegationGasLimit`（owner 经 `setDelegationGasLimit` 调整 staking 委托路径 compose gas 预算成功后触发）
- ProxyDeployer：`SetQuorumNumerator`、`SetMinQuorumNumerator`、`SetBootstrapPeriod`、`SetMaxTreasurySpendRatio`、`SetUpgradeSupermajorityRatio`（均 owner-level、仅影响后续新部署 governor 初始化、不回溯既有实例；其中 `SetMinQuorumNumerator` 的 setter 另要求 `<=100` 见 `InvalidMinQuorumNumerator`，其余仅非零校验）
- Incentivizer：`TreasuryTokenRegistered`、`TreasuryTokenUnregistered`、`RewardTokenRegistered`、`RewardTokenUnregistered`、`RewardRatioUpdated`（均仅能经 Governor 治理操作触发，`onlyGovernance`；其中 `TreasuryTokenRegistered` 在治理组件初始化部署路径亦对每个 init token 触发一次）
- 跨链适配层（owner-level）：`PeerSet`、`SetLzEndpointIds`、`EnforcedOptionSet`、`MsgInspectorSet`、`PreCrimeSet`
  - `PeerSet(uint32 eid, bytes32 peer)`：`OutrunOAppCoreInit::setPeer` 后触发，记录跨链可信 peer 路径变更（误配可致伪源链消息被接受）；覆盖 `Memecoin`/`MemePol`（OApp/OFT clone 系，经 `OutrunOAppInit` 继承）；`GenesisCredit` 以同签名（同 topic0）经 `lib/devtools/packages/oapp-evm/contracts/oapp/OAppCore.sol::setPeer` emit；`MemeverseRegistrationCenterUpgradeable` 与 `MemeverseRegistrarOmnichainUpgradeable`（均经 `OutrunOAppUpgradeable` 基座）以同签名（同 topic0）经 `lib/devtools/packages/oapp-evm-upgradeable/contracts/oapp/OAppCoreUpgradeable.sol::setPeer` emit
  - `SetLzEndpointIds(LzEndpointIdPair[] pairs)`：`LzEndpointRegistry::setLzEndpointIds` 批量更新 chainId↔endpointId 路由映射后触发
  - `EnforcedOptionSet(EnforcedOptionParam[] enforcedOptions)`：`OutrunOAppOptionsType3Init::setEnforcedOptions` 批量更新跨链消息强制执行参数（type-3 options）后触发；覆盖 `Memecoin`/`MemePol`；`GenesisCredit` 以同签名（同 topic0）经 `lib/devtools/packages/oapp-evm/contracts/oapp/libs/OAppOptionsType3.sol::setEnforcedOptions` emit
  - `MsgInspectorSet(address inspector)`：`OutrunOFTCoreInit::setMsgInspector` 更新出站消息拦截器地址/开关后触发；覆盖 `Memecoin`/`MemePol`；`GenesisCredit` 以同签名（同 topic0）经 `lib/devtools/packages/oft-evm/contracts/OFTCore.sol::setMsgInspector` emit
  - `PreCrimeSet(address preCrimeAddress)`：`OutrunOAppPreCrimeSimulatorInit::setPreCrime` 更新 preCrime 模拟器接线后触发；覆盖 `Memecoin`/`MemePol`；`GenesisCredit` 以同签名（同 topic0）经 `lib/devtools/packages/oapp-evm/contracts/precrime/OAppPreCrimeSimulator.sol::setPreCrime` emit
  - GenesisCredit 的上述同族事件发射面来自 vendored 官方 OFT 栈（`lib/devtools/packages/{oapp,oft}-evm`），非仓内 `src/common/omnichain` clone 栈；按 topic0 订阅会同时收到仓内栈与 vendored 栈两类发射方，归因须按发射合约地址区分

运维清理事件（均）：

- Launcher：`RemoveGasDust(address indexed receiver,uint256 dust)`，owner-only 清理 Launcher native gas dust 时发出。
- `MemeverseRegistrationCenterUpgradeable`：同签名 `RemoveGasDust(address indexed receiver,uint256 dust)`，owner-only 清理 registration center native gas dust 时发出（`MemeverseRegistrationCenterUpgradeable.sol::removeGasDust`）。
- `YieldDispatcherUpgradeable`：同签名 `RemoveGasDust(address indexed receiver,uint256 dust)`，owner-only 清理 yield dispatcher native gas dust 时发出（`YieldDispatcherUpgradeable.sol::removeGasDust`）。
- `OmnichainMemecoinStakerUpgradeable`：同签名 `RemoveGasDust(address indexed receiver,uint256 dust)`，owner-only 清理 staker native gas dust 时发出（`OmnichainMemecoinStakerUpgradeable.sol::removeGasDust`）。

## 4. 已知事件缺口与解释

- `burnPreRedeemedBacking` 不要求专用事件。
- `MemeverseSwapRouter` 不发业务事件；swap、流动性与资金变动的链上索引依赖 Hook 事件和 token `Transfer`。
- `MemeverseYTFlashSwapRouter` 与 `MemeverseSwapRouter` 不同：它直接 emit `YTFlashSwapPOLForYT` / `YTFlashSwapYTForPOL` 业务事件（见 §2.4），因为它的两入口资金流不被普通 Hook 的 swap/LP 事件完整覆盖（涉及 split/merge 与 baseline 恢复）。
- `changeStage` 在 `Locked` 且未到 `unlockTime` 时也会发 `ChangeStage(..., Locked)`；索引器不能仅凭事件判断“是否真的迁移”。`[已知缺口]`
- 当前实现没有“保护窗口开始/结束”的专用阶段或专用事件，也没有 dedicated event 单独标记 `publicSwapResumeTime` 的激活或到期；索引器需要结合 stage、实际 `Locked -> Unlocked` 迁移交易时间、固定保护窗口（`UNLOCK_PROTECTION_WINDOW`，数值见 [docs/spec/verse/config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置)）与 swap 成败联合判断“unlock 后保护中”与“完全开放交易”的状态。`[已知缺口]`
- `SetExternalInfo` 事件携带的是本次传入数组；合约内 `communitiesMap` 为按索引覆盖，旧尾部数据可能保留，事件本身无法单独重建完整当前快照。`[已知缺口]`
- `lzCompose` 的 `Released` 吸收分支（`YieldDispatcherUpgradeable.sol::lzCompose`、`OmnichainMemecoinStakerUpgradeable.sol::lzCompose`）不发任何事件：该 (token, guid) 已由 `settlePendingCompose` 兜底结算并 emit `ComposeSettled`（dispatcher）/ `StakingComposeSettled`（staker），吸收分支是 no-op（无状态变更、无资金移动），故不再 emit。推论：消费者不能仅订阅正向事件（`OFTProcessed` / `OmnichainMemecoinStakingProcessed`）做入账——在「兜底先于正向」时序下（受益人先 `settlePendingCompose`，endpoint 晚到重投 `lzCompose` 被吸收），该 guid 永不 emit 正向事件，只 emit `ComposeSettled`（dispatcher）/ `StakingComposeSettled`（staker）。必须同时订阅 `ComposeSettled`（dispatcher）/ `StakingComposeSettled`（staker）并按 (token, guid) 去重，才能覆盖该时序。吸收分支补发正向事件是错误方向（会谎称发生了一次并未发生的到账处理，并触发消费者重复入账）。**事件序注记（settle 先胜时序）**：该时序下 endpoint 仍会独立 emit `ComposeDelivered`（endpoint 事件，不在本仓库定义，见 §5；其 emit 位在 composer `lzCompose` 正常返回之后，吸收 no-op `return` 即满足），但 `ComposeDelivered` **不蕴含** composer 已处理该消息——composer 侧为 no-op、零事件；上文的 `ComposeSettled`（dispatcher）/ `StakingComposeSettled`（staker）按 (token, guid) 去重规则在该时序生效，索引器不可仅凭 `ComposeDelivered` 入账。endpoint 侧终态收敛机制见 operations.md §3.13。`[已知缺口]`
- LayerZero endpoint / PoolManager 等外部协议事件不在本仓库定义。`[未知]`
- `unregisterTreasuryToken` 连带撤销 reward token 注册与当期 reward 记账时静默（不触发 `RewardTokenUnregistered`，该事件仅由显式 `unregisterRewardToken` 触发）；维护 reward allowlist 的索引器须按 `TreasuryTokenUnregistered` 对账该移除。`[已知缺口]`

## 5. 确定性边界

- 除明确标注为目标事件规格或 target-only 的条目外，本文只覆盖仓库 `src/**` 明确 `emit` 的事件；GenesisCredit 经 vendored 官方 OFT 栈 emit 的同族 LayerZero 事件（§2.4.1 / §3）已按发射合约归因列入，不展开新事件族。
- `Paused`/`Unpaused` 已在 §2.3 分别作为 `GenesisCredit`（OZ `ERC20Pausable`，代币级全挡暂停）与 `GenesisCreditDistributor`（OZ `Pausable`，分发器全局领券暂停）的应急暂停开关审计行展开，不在本文其他位置展开。`DelegateChanged`/`DelegateVotesChanged` 已在 §2.5 作为 vault 票权委托行展开，不在本文其他位置展开。其余继承自 OpenZeppelin 的通用事件（如 `OwnershipTransferred`）存在，但未作为 Memeverse 业务主索引面展开。其中 `OwnershipTransferred` 分五个家族（三个 ERC7201 槽位家族 + 两个普通槽家族）emit。两个 Outrun Ownable 家族共享同一 ERC7201 owner 槽（`outrun.storage.Ownable`，`0x7f241041…f00`）但基类不同：`OutrunOwnableInit`（自定义 Initializable 基）由 `__OutrunOwnable_init` / `transferOwnership` emit，覆盖 OApp/OFT clone 系（最小代理 clone，不可升级）；`OutrunOwnableUpgradeable`（OZ Initializable 基）同样由 `__OutrunOwnable_init` / `transferOwnership` emit，覆盖 `MemeverseLauncherUpgradeable` / `MemeverseUniswapHookUpgradeable` / `POLendUpgradeable` / `POLSplitterUpgradeable` / `YieldDispatcherUpgradeable` / `OmnichainMemecoinStakerUpgradeable` / `MemeverseReferralRegistryUpgradeable`（UUPS 可升级）的 owner 迁移面。第三个家族：`MemeverseRegistrationCenterUpgradeable` 与 `MemeverseRegistrarOmnichainUpgradeable` 的 owner 落在 OZ `OwnableUpgradeable` 槽（ERC7201 namespace `openzeppelin.storage.Ownable`，`0x9016d09d…9300`，经 LayerZero `OAppUpgradeable` 基座内建；不叠 `OutrunOwnableUpgradeable` 以避免双 owner 槽的偏离见 [access-control.md §3](access-control.md#3-边界矩阵源码锚点) / [upgradeability.md §2](upgradeability.md#2-升级面分类)），其 `OwnershipTransferred` 由 initialize 位显式调用的 `__Ownable_init`（`MemeverseRegistrationCenterUpgradeable.sol::initialize`、`MemeverseRegistrarOmnichainUpgradeable.sol::initialize`——LayerZero `__OApp_init` 链路刻意不初始化 Ownable，该显式调用不可删）与 `transferOwnership` emit（`renounceOwnership` 经 `OutrunOAppUpgradeable` 基座覆盖为恒 revert，renounce 路径永不 emit）；该事件与两 Outrun 家族同签名同 topic0，按 topic0 订阅会同时收到五族事件，owner 地址语义须按发射合约对应的槽位解释。第四个家族：`UniswapLP`（`src/swap/tokens/UniswapLP.sol`）继承 solmate `Owned`（`lib/solmate/src/auth/Owned.sol`），其同签名 `OwnershipTransferred(address indexed,address indexed)` 与上述三族同 topic0、来自非 ERC7201 的普通 `owner` 槽，clone 初始化（owner=hook 代理）即 emit、随每个池创建发生（`src/swap/SwapFacet.sol`）（impl 部署时 constructor 亦以 owner=address(1) emit 一次，非池创建事件）。第五个家族：vendored OZ v5 plain `Ownable`（`address private _owner` 普通槽，非 ERC7201），其同签名 `OwnershipTransferred(address indexed,address indexed)` 与上述四族同 topic0，emit 位为部署时 constructor 与 owner `transferOwnership`；成员 6 叶：`LzEndpointRegistry` / `GenesisCredit`（构造器显式 `Ownable(delegate_)`，随每次 credit 部署 emit 一次）/ `GenesisCreditDistributor`（经共享 `NeverRenounceable` 继承 OZ `Ownable`，构造器传 `owner_`，部署时 emit `OwnershipTransferred(address(0), owner_)` 一次）/ `MemeverseProxyDeployer` / `MemeverseOmnichainInteroperation` / `MemeverseRegistrarAtLocal`（经 `MemeverseRegistrarAbstract` 继承）；全员 `renounceOwnership` override 恒 revert（共享 `NeverRenounceable` 基座或叶本地覆盖），renounce 路径永不 emit。`SplitterToken` / `PrincipalToken` / `YieldToken` 不继承任一家族，不 emit 该事件，不降级为业务主索引。
