# Memeverse 规格文档索引

本文档是 `docs/spec/` 的入口索引：按 region 列出全部规格文档及其职责，供编辑者快速定位"每类规则在哪个文件"。每条原子规则的权威主页见 §2 OCLPAR canonical-home 表。

文档分层（Harness Contract / Product Truth / Implementation Evidence / Decision）与冲突状态机见 [docs/ARCHITECTURE.md §2](../ARCHITECTURE.md#2-文档分层与真源规则)，本文不重定义层级。术语定义见 [docs/GLOSSARY.md](../GLOSSARY.md)。

规范语言与代码引用约定见 §4。

## 1. 文档地图（按 region）

### 跨模块（`docs/spec/` 根）

| 文件 | 职责 |
| --- | --- |
| [protocol.md](protocol.md) | 协议总览、组件清单（文档分层见 docs/ARCHITECTURE.md §2） |
| [access-control.md](access-control.md) | 访问控制边界（authority / evidence） |
| [events.md](events.md) | 事件面（用户 / 索引器 / 运维） |
| [invariants.md](invariants.md) | 跨模块不变量 |
| [upgradeability.md](upgradeability.md) | 升级性与初始化约束 |

### 公共基础（`common/`）

| 文件 | 职责 |
| --- | --- |
| [common/common-foundations.md](common/common-foundations.md) | 公共基础层说明 |

### Verse 生命周期（`verse/`）

| 文件 | 职责 |
| --- | --- |
| [verse/accounting.md](verse/accounting.md) | 记账与资金语义 |
| [verse/state-machines.md](verse/state-machines.md) | 状态机 |
| [verse/lifecycle-details.md](verse/lifecycle-details.md) | 生命周期细化说明 |
| [verse/registration-details.md](verse/registration-details.md) | 注册链路细化说明 |
| [verse/deployment.md](verse/deployment.md) | 部署拓扑与初始化事实 |
| [verse/config-matrix.md](verse/config-matrix.md) | 配置矩阵（可配置面 / 常量面） |

### Swap（`swap/`）

| 文件 | 职责 |
| --- | --- |
| [swap/swap-flow.md](swap/swap-flow.md) | Swap 流程图 |
| [swap/swap-integration.md](swap/swap-integration.md) | Swap 集成说明 |
| [swap/uniswap-v4.md](swap/uniswap-v4.md) | Uniswap v4 集成边界 |
| [swap/permit2.md](swap/permit2.md) | Permit2 集成边界 |
| [swap/yt-flash-swap.md](swap/yt-flash-swap.md) | YT Flash Swap canonical（POL↔YT 复用 PT/POL 池） |

### 推荐返佣（`referral/`）

| 文件 | 职责 |
| --- | --- |
| [referral/README.md](referral/README.md) | 推荐返佣规范（按笔归因 / 绑定 / 档位 / 分账与折扣 / custody 与领取 / 期限与升级）；文档状态见该文 §1，规范语言与代码引用约定见本文 §4 |

### 跨链互操作（`interoperation/`）

| 文件 | 职责 |
| --- | --- |
| [interoperation/interoperation-details.md](interoperation/interoperation-details.md) | 跨链互操作细化说明 |
| [interoperation/layerzero-oapp-oft.md](interoperation/layerzero-oapp-oft.md) | LayerZero OApp / OFT 集成边界 |

### 治理与收益（`governance/`）

| 文件 | 职责 |
| --- | --- |
| [governance/governance-yield-details.md](governance/governance-yield-details.md) | 治理与收益细化说明 |

### POLendUpgradeable（`polend/`）

| 文件 | 职责 |
| --- | --- |
| [polend/README.md](polend/README.md) | POLendUpgradeable 规格（四池模型 + PT/YT + settlement + 杠杆创世）聚合入口，下含 core/genesis/pt-yt-splitter/settlement-and-fees |
| [polend/core.md](polend/core.md) | POLendUpgradeable 模块边界 / 状态 / 债务推导 / 错误语义 / 互斥关系（§1-9） |
| [polend/genesis.md](polend/genesis.md) | POLendUpgradeable 创世流程（§1-7） |
| [polend/pt-yt-splitter.md](polend/pt-yt-splitter.md) | POLendUpgradeable PT/YT 生命周期 / POLSplitterUpgradeable settle / PT-YT 兑付（§1-3） |
| [polend/settlement-and-fees.md](polend/settlement-and-fees.md) | POLendUpgradeable fee 归集 / 结算编排 / 收益分发 / 权限配置 / Target ABI（§1-11） |

## 2. OCLPAR canonical-home 表

下表是"每条规则/概念权威主页"索引——**索引，不重述语义本体**。同名规则在其他文档出现均为引用，编辑应改 home。`polend/` 类目 canonical home 为 `polend/README.md`（子文件清单见 §1 POLendUpgradeable 区）。

### 2.1 常量群

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| `DAY`（1 天秒数） | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | 时间常量权威值 |
| `unlockTime`（FIXED_LOCKUP_DURATION） | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | 锁定期长度 |
| `UNLOCK_PROTECTION_WINDOW`（24h） | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | 解锁保护窗口 |
| `MAX_SUPPORTED_TOTAL_GENESIS_FUNDS` | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | 创世总资金聚合上限 |
| `PREORDER_SETTLEMENT_FEE_BPS`（1%） | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | preorder 结算费率 |
| `tickSpacing` | [config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) | 池固定 tick 间距 |

### 2.2 不变量群（每条一行）

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| INV-01 注册单入口 | [invariants.md](invariants.md#inv-01-注册写入链路是单入口) | 注册写入链路单入口 |
| INV-02 memecoin→verseId 映射 | [invariants.md](invariants.md#inv-02-memecoin---verseid-映射在注册时建立且后续不重写) | 注册时建立且不重写 |
| INV-03 治理链取 `omnichainIds[0]` | [invariants.md](invariants.md#inv-03-治理链统一取-omnichainids0) | 治理链统一取首元素 |
| INV-04 启动结算显式路径 | [invariants.md](invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) | 必须 Launcher→Hook |
| INV-04A 预购结算 swap 路径完整性 | [invariants.md](invariants.md#inv-04a-预购结算-swap-路径完整性保障) | typed unlock 路由 + v4 self-call 语义 |
| INV-05 Locked 费用分发恒等式 | [invariants.md](invariants.md#inv-05-locked-费用分发恒等式) | 费用分发恒等约束 |
| INV-06 远端 msg.value 精确匹配 | [invariants.md](invariants.md#inv-06-远端分发与远端-staking-要求-msgvalue-精确匹配报价) | 远端分发/staking 报价精确匹配 |
| INV-07 阶段机约束 | [invariants.md](invariants.md#inv-07-关键业务动作受阶段机约束) | 关键业务动作受阶段机约束 |
| INV-07A Locked→Unlocked 同交易结算 | [invariants.md](invariants.md#inv-07a-locked---unlocked-结算与公开-swap-保护必须同交易落地) | 结算与公开 swap 保护同交易落地 |
| INV-08 动态费池 + 固定 tickSpacing | [invariants.md](invariants.md#inv-08-routerhook-只操作动态费池且固定-tickspacing) | Router/Hook 操作约束 |
| INV-09 代币增发权限集中 | [invariants.md](invariants.md#inv-09-代币增发权限集中在-launcher) | 增发权限集中在 Launcher |
| INV-09A token burn 守恒与 OFT 公开 send | [invariants.md](invariants.md#inv-09a-token-burn-守恒与-oft-公开-send) | 单通道供给守恒，OFT send 无二次 mint |
| INV-10 OFT compose replay 防护 | [invariants.md](invariants.md#inv-10-oft-compose-回调具备-replay-防护) | compose 回调具备 replay 防护 |
| INV-11 注册时间权威值 | [invariants.md](invariants.md#inv-11-注册时间权威值来自注册中心写入) | 来自注册中心写入 |
| INV-12 解锁保护窗口优先 | [invariants.md](invariants.md#inv-12-解锁后必须先经过保护窗口再恢复公开-swap) | 解锁后先经保护窗口再恢复 swap |
| INV-13 POLendUpgradeable 全局结算 bounded reserve | [invariants.md](invariants.md#inv-13-polendupgradeable-全局结算只能用-bounded-reserve-覆盖-dust) | 全局结算只能用 bounded reserve 覆盖 dust |
| INV-14 POLendUpgradeable PT raw / uAsset backing 分离 | [invariants.md](invariants.md#inv-14-polendupgradeable-pt-raw-与-uasset-backing-必须分离) | 必须分离 |
| INV-15 预兑付 PT fee 真实 supply 结清 | [invariants.md](invariants.md#inv-15-预兑付-pt-fee-必须由真实-pt-supply-结清) | fee 由真实 PT supply 结清 |
| INV-16 normal fee entitlement / zero-backing dust | [invariants.md](invariants.md#inv-16-normal-fee-entitlement-与-zero-backing-dust-不得被错误标记为已领取) | 不得被错误标记为已领取 |
| INV-17 创世总资金累计上限 | [invariants.md](invariants.md#inv-17-创世总资金聚合上限必须保持累计且排除-preorder) | 累计且排除 preorder |
| INV-18 PT settlement backing 偿还 | [invariants.md](invariants.md#inv-18-pt-settlement-backing-偿还不变量) | backing 偿还不变量 |
| INV-19 PT backing ratio 实际额约束 | [invariants.md](invariants.md#inv-19-pt-backing-ratio-实际额约束) | backing ratio 实际额约束 |
| INV-20 推荐返佣偿付能力、protocol fee 拆分守恒与关系不变量 | [invariants.md](invariants.md#inv-20-推荐返佣偿付能力protocol-fee-拆分守恒与关系不变量) | custody 偿付 + 拆分守恒 + 绑定/档位/期限 |
| INV-21 GenesisCredit 利息分栏与混池 burn 会计 | [invariants.md](invariants.md#inv-21-genesiscredit-利息分栏与混池-burn-会计不变量) | real/credit 分栏 + 排除成盘门槛与单 Verse 子上限 + 混池 burn 量 |
| INV-22 普通动态 Swap 一次选费四路径结算 | [invariants.md](invariants.md#inv-22-普通动态-swap-一次选费四路径结算报价与容量) | 一次选费、四路径、真实 BalanceDelta 唯一结算 |
| INV-23 Smart EOA transient session 动态费隔离 | [invariants.md](invariants.md#inv-23-smart-eoa-transient-session-的动态费隔离) | principal 替换 trader + 地址批次隔离 |
| INV-24 YT Flash Swap 结算不变量 | [invariants.md](invariants.md#inv-24-yt-flash-swap-结算不变量) | 恰好一次 swap + 真实 delta + baseline 恢复 |
| INV-25 OFT compose 兜底结算单一解析 | [invariants.md](invariants.md#inv-25-oft-compose-兜底结算单一解析与记账一致性) | 每 (token,guid) 至多解析一次，互斥+幂等+纵深防御 |
| INV-26 资产计价投票 checkpoint 三 trace 配对 | [invariants.md](invariants.md#inv-26-资产计价投票的-checkpoint-三条-trace-必须配对一致) | 三条 trace 任意历史 timepoint 配对一致 |
| INV-27 GenesisCredit 暂停开关不变量 | [invariants.md](invariants.md#inv-27-genesiscredit-暂停开关不变量) | owner-only pause/unpause 全挡 ERC20 状态变更（transfer/mint/burn/OFT），错误事件复用 OZ Pausable；Distributor 暂停仅阻断领券 |
| INV-28 主池 memecoin 供给侧上限 | [invariants.md](invariants.md#inv-28-主池-memecoin-供给侧上限bootstrap-锚定) | bootstrap 供给上限 + 唯一净增铸入口 → 主池 uAsset 腿结构性下限，settle 覆盖率不被市场交易推破 |
| INV-31 跨链 staking 委托失败不回滚、不阻塞质押结算 | [invariants.md](invariants.md#inv-31-跨链-staking-委托失败不回滚不阻塞质押结算) | 委托失败 fail-soft，质押结算终态不变 |
| INV-32 staker 仅以帧内 receiver 自己签名的授权提交委托 | [invariants.md](invariants.md#inv-32-staker-仅以帧内-receiver-自己签名的授权提交委托) | 签名者 == receiver 才 `delegateBySig` |
| INV-33 GenesisCredit 双层铸币上限与 Distributor 分发隔离不变量 | [invariants.md](invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量) | 单调 minter cap（OFT 跨链不占 cap）+ 不可变 credit/requireSigner + 资产绑定 EIP-712 + 两级暂停免阻断管理员修复 |

### 2.3 权限边界

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| lzCompose 授权 | [access-control.md §3](access-control.md#3-边界矩阵源码锚点) | lzCompose 调用授权 |
| Governor reward path | [access-control.md §4](access-control.md#4-governance-reward-path-边界) | Governor 收益路径权限 |
| preorder settlement 权限 | [access-control.md §5](access-control.md#5-与当前规则文档的对齐) | preorder 结算权限边界 |

### 2.4 记账语义

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| actual spend（实际花费） | [accounting.md §3.2](verse/accounting.md#32-四池部署) | 实际花费记账语义 |
| preorder settlement fee | [accounting.md §7.4](verse/accounting.md#74-preorder-settlement-的固定费率) | preorder 结算费记账 |

### 2.5 swap 边界

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| 收费/币种/native | [uniswap-v4.md §3](swap/uniswap-v4.md#3-收费币种native-边界) | swap 栈收费语义、币种配置与 native 拒绝边界 |
| 普通动态 Swap 的一次选费、四路径、价格限制、容量、核心/最终用户 delta | [uniswap-v4.md §3.1–§3.2](swap/uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) | 普通动态 Swap 的唯一 canonical |
| execute-or-revert | [uniswap-v4.md §4](swap/uniswap-v4.md#4-启动保护语义) | 普通 swap 的执行边界 |
| Permit2 入口 | [permit2.md](swap/permit2.md) | Permit2 token 入口边界 |
| YT Flash Swap POL↔YT 复用 PT/POL 池 | [yt-flash-swap.md](swap/yt-flash-swap.md) | 无 YT AMM 的 POL↔YT flash swap 唯一 canonical（两入口、真实 BalanceDelta 结算、split/merge baseline、无 Permit2/quote 入参） |
| Transient storage 布局与 Smart EOA account session 架构 | [ARCHITECTURE.md §4](../ARCHITECTURE.md#4-transient-storage-eip-1153-在-hook-swap-流程中的使用) | swap callback 状态传递、session 生命周期与槽位布局的唯一 canonical |

### 2.6 跨链/interop

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| exact fee（精确费用） | [INV-06](invariants.md#inv-06-远端分发与远端-staking-要求-msgvalue-精确匹配报价) | msg.value 精确匹配报价 |
| compose replay 防护 | [INV-10](invariants.md#inv-10-oft-compose-回调具备-replay-防护) | OFT compose 回调 replay 防护 |
| LayerZero OApp/OFT 集成边界 | [layerzero-oapp-oft.md §4](interoperation/layerzero-oapp-oft.md#4-安全与执行约束) | OApp/OFT 集成边界 |
| 跨链 staking 委托 compose 帧 | [layerzero-oapp-oft.md §3.6](interoperation/layerzero-oapp-oft.md#36-跨链-staking-委托-compose-帧staking-delegation) | 64/256 字节帧格式、源链 fail-fast、治理链 fail-soft 委托 |

### 2.7 governance custody

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| vault burn | [governance-yield-details.md §5](governance/governance-yield-details.md#5-为什么-totalsupply--0-时要-burn-yield) | vault 销毁路径 |
| Governor custody + ledger | [governance-yield-details.md §7](governance/governance-yield-details.md#7-governor-treasury-语义) | Governor 托管与账本 |
| token 准入 | [governance-yield-details.md §7](governance/governance-yield-details.md#7-governor-treasury-语义) | 治理 token 准入规则 |

### 2.8 POLendUpgradeable 规则

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| POLendUpgradeable 四池/PT/YT/settlement/杠杆创世 | [polend/README.md](polend/README.md) | POLendUpgradeable 聚合入口（四池模型 + PT/YT + settlement + 杠杆创世） |
| POLendUpgradeable 模块边界 / 状态 / 债务推导 / 错误语义 / 互斥 | [polend/core.md](polend/core.md) | §1-9 |
| 创世流程（普通 / Preorder / 杠杆 / Genesis→Locked） | [polend/genesis.md](polend/genesis.md) | §1-7 |
| PT/YT 生命周期 / POLSplitterUpgradeable settle / PT-YT 兑付 | [polend/pt-yt-splitter.md](polend/pt-yt-splitter.md) | §1-3 |
| fee 归集 / 结算编排 / 收益分发 / 权限配置 / Target ABI | [polend/settlement-and-fees.md](polend/settlement-and-fees.md) | §1-11 |

### 2.9 注册/状态机权威

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| registerMemeverse 7 步执行序列 | [registration-details.md §10](verse/registration-details.md#10-launcher-侧执行顺序) | launcher 侧注册执行顺序权威 |
| Symbol 注册状态生命周期 | [state-machines.md §3.1](verse/state-machines.md#31-symbol-注册状态registrationcenter) | symbol 状态迁移（Available/Active/Historical）权威 |

### 2.10 升级/部署事实

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| deployment salt label / canonical 地址推导 | [verse/deployment.md §6](verse/deployment.md#6-create3-uups-proxy-部署顺序) | §6 所载 artifact 的 salt 唯一事实表；未载、由 `script/MemeverseScript.s.sol` 部署的 artifact 以该脚本的 `SALT_*` 常量声明区为唯一真相源 |
| storage namespace / 共享 storage 兼容规则 | [upgradeability.md §2](upgradeability.md#2-升级面分类) | 升级面分类与 namespace 归属 |
| setFundMetaData 活读决策点 | [verse/config-matrix.md §2](verse/config-matrix.md#2-代码可配置面当前真实生效) | 四处决策点与方向性影响 |

### 2.11 token 签名面

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| token 签名扩展基面（EIP-712 域构造 / ERC-2612 permit / delegateBySig） | [common-foundations.md §4](common/common-foundations.md#4-token-签名扩展基面) | 签名域规则、免交易授权与免交易票权委托的唯一 canonical |

### 2.12 推荐返佣

| 规则/概念 | canonical home | 说明 |
| --- | --- | --- |
| 推荐返佣绑定状态机 | [referral/README.md §4](referral/README.md#4-绑定状态机) | `UNBOUND` / `TRADED_UNBOUND` / `LOCAL` 三态，按链独立；已有绑定不被任何路径替换 |
| swap 的推荐人地址、首笔与 hookData | [referral/README.md §5](referral/README.md#5-swap-的推荐人地址首笔与-hookdata) | 这一笔的推荐人、`onFirstSwap`、`referrerHint`、hook cache |
| 外部 registrar | [referral/README.md §6](referral/README.md#6-外部-registrar-绑定) | `bindReferral` 白名单写入 |
| 活跃 / 档位 / A / epoch | [referral/README.md §7](referral/README.md#7-活跃档位与-epoch) | 30 天 epoch、`activeCount`、T1/T2/T3 |
| 分账与折扣 | [referral/README.md §8](referral/README.md#8-分账折扣与期限) | 总让利 C、clamp、两个期限独立 |
| 四路径结算资金流 | [referral/README.md §9](referral/README.md#9-资金流与-hook-四路径结算) | 折扣落点、Registry 调用回调、守恒 |
| 返佣账本 / custody / claim | [referral/README.md §10](referral/README.md#10-返佣账本custody-与领取) | `pendingRebate`、`rebateCustody`、`payRebate` |
| 跨链同步 | [referral/README.md §11](referral/README.md#11-跨链同步) | 不含跨链同步：绑定按链独立，合约没有跨链通道 |
| Lens 预览 | [referral/README.md §12](referral/README.md#12-lens-与预览) | `previewFirstSwap` / `previewReferral` 路由；`quoteSwap` 与 `quoteSwapWithReferrer` 按是否带地址分工，对全部用户状态成立 |
| 接口 / 事件 / 错误 | [referral/README.md §13–§15](referral/README.md#13-接口面) | Registry 接口、hook 新增函数、事件签名、分组错误表 |
| 权限矩阵 | [referral/README.md §16](referral/README.md#16-权限矩阵) | registrar / hook / Registry / owner / 推荐人本人 |
| 推荐返佣不变量 | [referral/README.md §17](referral/README.md#17-不变量) | 对应清单；自包含条目在 INV-20 |
| 存储 / 升级 / 期限延长 | [referral/README.md §18](referral/README.md#18-存储升级与期限延长) | Registry ERC-7201 存储、hook 新增字段、`setHook`、期限延长 |
| 部署与配置 | [referral/README.md §19](referral/README.md#19-部署与配置) | 系统级全新部署顺序与部署断言 |
| 旧机制删除清单 | [referral/README.md §20](referral/README.md#20-旧推荐机制删除清单) | 旧字段 / 函数 / 事件 / 错误 / 测试与 harness |

## 3. 相关真源

- 分层与冲突规则：[docs/ARCHITECTURE.md §2](../ARCHITECTURE.md#2-文档分层与真源规则)
- 术语：[docs/GLOSSARY.md](../GLOSSARY.md)
- 控制文件与产物位置：[docs/TRACEABILITY.md](../TRACEABILITY.md)
- 实现证据（规则落地）：`src/**`、`test/**`

## 4. 规范语言与代码引用约定

- 规范正文默认是规范性要求，采用「必须 / 不得 / 应当 / 可以」表述（语义对齐 RFC 2119 / RFC 8174）。
- 目标、未知与缺口可使用 `[目标规范]`、`[未知]`、`[已知缺口]` 标注；不得使用行内证据标签。
- 代码引用采用 `File.sol::symbol` / `*.t.sol::test` 形式，仅作可追溯性用途，其可解析性由 `script/harness/check-spec-anchors.sh` 校验。
- 实现证据见 `docs/IMPLEMENTATION_EVIDENCE.md`，架构决策见 `docs/adr/README.md`；`docs/adr/` 纳入 Git 版本控制（`local_only: false`），随代码历史、CI 与外部审计共享。ADR 编写三问判据、格式与 gate 行为见 [docs/adr/README.md](../adr/README.md) 与 [docs/ARCHITECTURE.md §2.4](../ARCHITECTURE.md#24-架构决策记录adr)。
- ADR 是 Decision 层决策记录，不是规范正文，也不能绕过 [docs/ARCHITECTURE.md §2.3](../ARCHITECTURE.md#23-冲突状态机fail-closed) 的规范修订流程；ADR 可以引用代码（文件、路径、合约、脚本、符号）以保持决策具体可读。开源代码隔离是单向强制的：Solidity 注释、NatSpec、error string 不得引用 ADR 编号、ADR 路径或 `docs/**` 路径（由 `script/harness/check-code-containment.sh` 强制）。`script/harness/check-adr.sh` 仅校验命名格式、重号、symlink 越界、H1、必填节与已声明状态。
