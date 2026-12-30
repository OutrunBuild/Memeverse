# Security And Approvals

## 1. 安全审阅的职责

安全审阅可以输出：

- 风险
- 触发条件
- 后果
- 证据
- 可选修复方案
- 建议补充的测试

安全审阅不能直接输出：

- 新的产品需求
- 未经确认的业务规则改写
- “必须这样设计”的产品结论

## 2. 明确禁止

以下行为一律禁止：

- 以 review 名义修改产品需求
- 把“审阅建议”直接写成仓库规则
- 在没有人工确认的情况下改变资金流约束
- 在没有人工确认的情况下改变权限边界
- 在没有人工确认的情况下扩大 keeper、treasury、admin 或其他 privileged role 的职责

## 3. 必须升级为决策点的改动

如果某个建议会改变以下任一项，必须先由 `main-orchestrator` 或人工确认：

- 业务语义
- 资金流约束
- claim / settlement / queue / liquidity 等产品规则
- 收益归属或收益领取规则
- 权限边界
- 升级模型
- 外部协议依赖边界

在确认前，reviewer 只能把它写成：

- 风险描述
- 原因
- 后果
- 可选方案
- 待确认决策点

## 4. 常见判定示例

### 4.1 允许直接修复

- 明确的算术错误
- 明确的访问控制漏洞
- 与既有 spec / 当前实现明显冲突的行为错误
- 存储布局冲突
- 事件缺失导致既有对外行为不可观测

### 4.2 不允许直接落地

- “为了更安全，把协议规则改成更保守的资金流约束”
- “为了未来扩展，先预留一套新的状态机”
- “为了用户体验，把延迟路径改成即时路径”
- “为了统一实现，顺手扩大 keeper / treasury / admin 职责”

这些都属于产品规则变化，不是纯安全修复。

### 4.3 GenesisCredit 安全边界

GenesisCredit 是 per-uAsset ERC20+OFT 凭证（用于抵扣杠杆利息），其权限模型、双层铸币上限与多链 Mint-on-claim 拓扑是安全敏感面，任何改动触及以下任一项都必须先经人工确认（§3 规则同样适用）。以下均为已批准产品规则，规则本体见各 canonical home，此处只记录审阅判定边界：

- **代币层受限铸币（单调 `mintCap` + 单一入口）**：`GenesisCredit.mint(to, amount)` 仅允许在 `minted[msg.sender] + amount <= mintCap[msg.sender]` 内铸造（`setMintCap` 为 owner-only，不限制 `minter` 必须为合约地址，团队临时直铸复用同一入口，不设无上限 `ownerMint`）；LayerZero OFT `_credit` 跨链不占用 `mintCap`。移除 `mintCap` 硬顶、允许 `burn` 回补 `minted` 或新增无上限增发口属于产品规则变化。见 [docs/spec/invariants.md INV-33](spec/invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量)。
- **多链自选分发与职责解耦（`GenesisCreditDistributor`）**：已移除单 home 链 `homeChainEid` 门控；多链 Mint-on-claim 由每链不可升级单例 `GenesisCreditDistributor` 承载双原语——`MerkleCampaign`（通道 A，创建锁定不可变 `credit` 与 `requireSigner`；`requireSigner == true` 强制 `signer != address(0)` + EIP-712 绑定 `credit` 防跨链双花与错币种铸造）与 `VoucherPool`（通道 B，不可变 `credit` + 非零 `signer` + `maxClaimAmount > 0` + `usedVoucher[poolId][voucherId]` 防重）。将 `requireSigner` 或 `credit` 改为可变、或移除 EIP-712 `credit` 绑定属于安全边界变化。
- **受信 Credit 转发**。仅 POLend owner 可配置、轮换或清零唯一的 `creditRouter`。POLend 无法独立验证外层用户意图，误配或恶意地址可使用用户已有的 POLend allowance 为该用户在可用市场开仓。启用前须核对 Router 代码、管理权限、与 POLend 的双向绑定及 Launcher 一致性，确认两个专用入口仅转发调用者且无任意转发路径。Router 不得注册为 sink。用户按本次金额授权 POLend 扣券，预购 ERC20 单独授权 Router。撤销 Router 不会清除用户对 POLend 的授权。见 [创世 §4.1](spec/polend/genesis.md#41-genesiscredit-抵扣杠杆创世)。
- **真实资金成盘门槛与单 Verse Credit 债务子上限（`creditDebtCapRatio`）**：`GenesisCredit` 抵扣的利息不计入 `minTotalFund` 成盘门槛（成盘仅统计 `totalNormalFunds + totalRealLeveragedInterest`），且单 Verse 信用推导债务受 `creditDebtCapRatio` 子上限（bps，合法域 `[0, 10000]`，默认推荐 `5000`，非追溯）约束，超限 revert `CreditDebtCapExceeded`；设置 `0` 暂停全市场新增 Credit 入金。放宽成盘门槛口径、移除子上限或让 Credit 计入成盘门槛属于产品规则变化。见 [docs/spec/polend/genesis.md §3 / §4.1](spec/polend/genesis.md#3-成功门槛与杠杆上限)。
- **burn 路径（标准自烧）**：`burn(uint256)` 是持币人标准 ERC20 自烧路径，`finalizeLeveragedGenesis` 烧毁托管余额走同一路径；引入 burner 白名单或改 owner-only 属于产品规则变化。见 [docs/spec/polend/genesis.md §4.1](spec/polend/genesis.md#41-genesiscredit-抵扣杠杆创世)。
- **全链多签一致性与 owner-only 入口**：独立空投部署脚本的 `OUTRUN_DEPLOYER` / `OWNER`、`GenesisCredit.setMintCap` 与 `GenesisCreditDistributor` 全部配置/暂停入口均为 owner-only（无独立 `pauser` 角色）；所有目标链的 `GenesisCredit` `delegate`/`owner` 必须统一配置同级多签，产品绑定 `POLendUpgradeable.setCredit` 同为 owner-only。见 [docs/operations.md §3.12](operations.md#312-genesiscredit-冷启动运维)。
- **地址确定性边界**：CREATE3 保证同一 `(OutrunDeployer, deployCaller, DEPLOYMENT_NONCE, salt)` 本链确定性地址；独立空投 Season 1 使用固定 salt `GenesisCredit:crUUSD` 与 `GenesisCreditDistributor`；跨链同址仅在三元组一致时成立，非合约保证，`setPeer` 与后端 `verifyingContract`/`credit` 配置须逐链按实际地址核验。见 [docs/ARCHITECTURE.md §1.7](ARCHITECTURE.md#17-genesiscredit-冷启动层)。
- **credit / uAsset decimals 一致性**：Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`（`InvalidUAssetDecimals`），`POLendUpgradeable`（`setCredit` / `_enterCredit` 的 `CreditDecimalsMismatch`）保留 18-decimal 校验作为纵深防御；放宽 18-decimal `uAsset` 不变量或将 GenesisCredit 改为可变 decimals 属于产品规则变化。见 [docs/spec/verse/config-matrix.md §2](spec/verse/config-matrix.md#2-代码可配置面当前真实生效) 与 [docs/spec/polend/genesis.md §4.1](spec/polend/genesis.md#41-genesiscredit-抵扣杠杆创世)。
- **两级暂停隔离（代币全挡 vs 分发器仅挡领券）**：`GenesisCredit.pause()` / `unpause()` 沿用 owner-only 全挡开关（OZ `ERC20Pausable`，每链独立，不阻断 `setMintCap`）；`GenesisCreditDistributor` 的全局 `pause()` 与单活动/单池 `paused` 仅阻断 `claimMerkle`/`claimVoucher` 领券（不阻断管理员修复操作；隔离仅覆盖领券 mint，不影响 POLend sink 一侧路径与 self-recipient OFT 跨链，用户↔用户转账恒被 sink gate 阻断、与分发器暂停无关）。放开权限、引入独立 pauser 角色或破坏两级隔离属于权限边界变化。约束见 [docs/spec/invariants.md INV-27](spec/invariants.md#inv-27-genesiscredit-暂停开关不变量)、[INV-33](spec/invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量) 与 [docs/operations.md §3.12](operations.md#312-genesiscredit-冷启动运维)。

### 4.4 普通 Swap 动态费与 v4 费用边界

已批准规则本体见 [docs/spec/swap/uniswap-v4.md §3.1–§3.2](spec/swap/uniswap-v4.md#31-普通动态-swap-的一次选费与四路径)（唯一 canonical）与 [INV-22](spec/invariants.md#inv-22-普通动态-swap-一次选费四路径结算报价与容量)。审阅判定边界：一次选费只以原始用户请求为输入；必须区分实际核心 delta 与最终用户 delta；跨币种金额不得相加；返佣不得超过本笔实际 protocol fee；四条请求/协议费币腿路径属产品规则；原始价格限制仅决定可执行性、不影响已选 `feeBps`；抵达或耗尽全范围端点（`postSqrtPriceX96 == endpoint`）必须拒绝。审阅不得把 fee-on-fee、自递归、多轮估算或部分成交作为安全修复重新引入；固定费路径与动态路径不能互相替代。v4 LP fee 的源码结构事实（新池初始化为零、当前无 `updateDynamicLPFee`、普通 `beforeSwap` 不返回 fee override）与 PoolManager protocol fee 的外部 controller 边界，不得被“补 runtime / 治理检查”类建议改写。

### 4.5 Smart EOA transient session 审阅边界

已批准规则本体见 [docs/spec/access-control.md §3.1](spec/access-control.md#31-smart-eoa-transient-session-权限边界)、[docs/ARCHITECTURE.md §4.6](ARCHITECTURE.md#46-smart-eoa-transient-session) 与 [INV-23](spec/invariants.md#inv-23-smart-eoa-transient-session-的动态费隔离)。审阅判定边界：`DynamicFeeFacet` 的执行 trader 必须是 Hook 捕获的 session principal，绝不得使用 `tx.origin` 或 outer submitter；`begin -> Router -> end` 的不可 catch、全成全败 frame 边界，以及 missing session、nested session、missing end、unauthorized end 的拒绝面必须逐项覆盖。Router identity、`hookData`、Universal Router `msgSender`、签名、EIP-712、ERC-1271 与 Router allowlist 都不是本方案的一部分，也不引入 persistent state 或 session Event——把它们作为“加固”重新提出属产品规则变化。

### 4.6 YT Flash Swap 审阅边界 `[目标规范]`

以下约束 YT Flash Swap（POL↔YT 复用 PT/POL 池，唯一 canonical 见 [docs/spec/swap/yt-flash-swap.md](spec/swap/yt-flash-swap.md)）的审阅边界。这些是**已批准的产品规则**，审阅不得改写：

- **产品规则（不是审阅可改写的）**：无 Permit2、无 quote 入参、无 Lens/搜索参数、无管理员、无退款循环；付款只用 allowance + transferFrom，买入只拉 `actualPOLIn`、不预拉 `maxPOLIn`；SDK 负责固定 EIP-1898 `blockHash` 报价与 headroom。把「Router 接收并校验 quote」「引入 Permit2」「预拉 `maxPOLIn` 再退款」「加管理员审批 flash」「把求根/二分搬上链」作为安全修复重新提出，属产品规则变化（§3），须先经人工确认。
- **真实 `BalanceDelta` 是唯一结算依据**：`FlashDeltaMismatch` 只校验真实 delta 的币种、符号与完整成交结构，绝不比较历史 quote；审阅不得要求 Router 与离线 quote 相等、或把「真实结果偏离历史报价」当 revert 条件。
- **principal 绑定与 canonical dependency 在资金动作前**：每个入口在任何转账、take、settle、split、merge 前须同时通过 `hook.activeAccountSessionPrincipal() == msg.sender` 与 `getCanonicalSwapDependencies()` 一致性校验（Router 自身接口与 Hook 同名 error 的区分见 yt-flash-swap.md §11）；审阅不得把它们后置到 callback 内或移除。
- **dust 不可消费、baseline 必须精确恢复、买入 Splitter POL allowance 残留必须为 0、失败原子回滚**：完整约束集见 [INV-24](spec/invariants.md#inv-24-yt-flash-swap-结算不变量)；审阅不得把「用 Router 自有余额补差」「消费 dust 容忍误差」「残留 allowance」作为修复建议，不得放宽 fail-closed 语义。
- **与普通 swap 共享费率规则**：底层 PT/POL 腿就是一次普通动态 swap，§4.4 的费率/容量/价格限制审阅边界完全适用；PT/POL 池不参与推荐返佣与折扣（审阅边界见 §4.7）；审阅不得要求 Router 重复收费、二次「修正 swap」或第二套 fee/referral 状态机。

### 4.7 推荐返佣审阅边界

以下约束推荐返佣（绑定 / 档位 / 返佣与折扣 / 领取，唯一 canonical 见 [docs/spec/referral/README.md](spec/referral/README.md)）的审阅边界。以下是产品规则（代码已实现并有测试覆盖），规则本体只在上述 spec、本文件不复述。全部规则已定稿，审阅不得改写；其中 D1–D6 已于 2026-12-12、D7 已于 2026-12-13 获用户批准（见 [docs/spec/referral/README.md §23.1](spec/referral/README.md#231-d1d7-取值表)）：

- **信任边界（hook ↔ Registry）**：组件、双向调用面与存储归属见 [docs/spec/referral/README.md §2](spec/referral/README.md#2-组件角色与信任边界)；放开 Registry 侧 `onlyHook` 或 hook 侧 `onlyRegistry` 的调用方校验、在 hook 与 Registry 之间搬移账本 / 返佣 custody 的归属，不得作为安全修复重新提出。
- **claim 与返佣 custody**：`MemeverseReferralRegistryUpgradeable.sol::claimRebate` 的 CEI 与 custody 不变量见 [docs/spec/referral/README.md §10](spec/referral/README.md#10-返佣账本custody-与领取)；放宽 CEI 顺序或让 custody 计数与账本脱钩，不得作为安全修复重新提出。
- **按链独立的代价**：用户换了设备或浏览器、用了不带该地址的其它前端、或集成方保存的地址已过期时，用户在其它链的首笔不会绑定原推荐人；合约不提供补救通道（规则见 [docs/spec/referral/README.md §4.3](spec/referral/README.md#43-按链独立)）。
- **权限**：权限矩阵（含外部 registrar 白名单）见 [docs/spec/referral/README.md §16](spec/referral/README.md#16-权限矩阵)；改写权限归属或 registrar 白名单语义，不得作为安全修复重新提出。
- **升级与期限延长**：规则见 [docs/spec/referral/README.md §18](spec/referral/README.md#18-存储升级与期限延长)；让期限窗口可缩短、可重置或可补空档，或绕开 UUPS 升级改常量，不得作为安全修复重新提出。
- **必须升级为决策点的改动（§3）**：分账常量（总让利 / 折扣下限 / 推荐返佣下限 / T2 / T3）、A 的初始值、期限常量、权限与 registrar 白名单、`setHook` 一次性语义、升级与期限延长、外部输入（外部 registrar）、返佣 custody 与 claim 资金流，以及改动 D1、D2、D4–D7 的已批准取值（见 [docs/spec/referral/README.md §23.1](spec/referral/README.md#231-d1d7-取值表)）：hook `initialize` 签名与部署前置条件（D1）、Router 报价入口不带推荐人地址的报价语义（D2；不带地址的报价对带地址的执行不是保守报价，传了地址必须用 `quoteSwapWithReferrer` 报同一个地址，见 [docs/spec/referral/README.md §12](spec/referral/README.md#12-lens-与预览)）、事件 indexed（D4）、Lens 报价入口与 `SwapQuote` 字段及 `estimatedProtocolFeeAmount` 口径（D5）、四路径折扣落点与 `onReferredSwap` 调用时机（D6）、按笔归因与「绑定只在首笔交易时写一次、之后任何路径不改」（D7）。以上任一项的改动在确认前，reviewer 只能写成风险描述 / 原因 / 后果 / 可选方案 / 待确认决策点。
- **报价数学与路径 2 回放的多段等构改造（已批准并采纳）**：在 Hook 链上强制的单一全范围仓位（`[-887200, 887200]`、`tickSpacing = 200`）前提下，用户已批准并采纳 `OrdinarySwapMath.sol` 的 v4 等构多段位图字步进方案（按裁切后的交易者有效停止价分段推进报价曲线、容量、可执行性与路径 2 未打折核心输入回放），原跨刻度位图字边界与恰好填满交易者内部价格限制的偏差已消除，见 [docs/spec/referral/README.md §21.3](spec/referral/README.md#213-报价可执行性与路径-2-回放的-v4-等构多段步进已解决) 与 §23.3；审阅不得重新引入单段近似，亦不得将价格限制无关的动态费 PIF 估算（`calculateOriginalRequestCurve`）改为依赖价格限制。

## 5. 审阅输出格式建议

审阅结论应尽量包含：

- `Finding`
- `Severity`
- `Where`
- `Why`
- `Impact`
- `Evidence`
- `Options`
- `Needs decision`

如果 `Needs decision = yes`，实现型角色不得默认落地。

## 6. 与流程文档的关系

当 [docs/SECURITY_AND_APPROVALS.md](SECURITY_AND_APPROVALS.md) 与某条 review 建议冲突时，以本文件和 [AGENTS.md](../AGENTS.md) 为准，而不是以 review 建议为准。
