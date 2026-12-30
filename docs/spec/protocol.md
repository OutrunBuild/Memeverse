# Memeverse 协议总览（产品真相层）

## 1. 文档目的与来源边界

本文档描述 Memeverse “产品真相层”规则，不做逐行代码注释。

本文不重定义文档分层：文档分层与冲突状态机（fail-closed）见 [docs/ARCHITECTURE.md §2](../ARCHITECTURE.md#2-文档分层与真源规则)；规范唯一 home 见 §2，模块域 canonical-home 见 [docs/spec/README.md §2](README.md#2-oclpar-canonical-home-表)；证据为 `src/**`、`test/**`、gate 与部署产物。

## 2. 系统目标

- 建立从注册、募资、初始流动性、治理接入到退出的统一生命周期入口。
- 把同一 verse 的资金与状态集中在 `MemeverseLauncherUpgradeable` 编排，降低模块分散状态。
- 在 swap 层提供统一 Router 入口、动态费与启动期费用保护能力。
- 支持治理链本地与异链两种收益投递路径（Governor / Yield Vault）。

## 3. 当前范围（In Scope）

| 模块 | 主要职责 | 对用户可见影响 | 规则状态 |
| --- | --- | --- | --- |
| `MemeverseRegistrationCenterUpgradeable` | 注册参数校验、symbol 占用与历史、多链分发 | 是否能注册、注册费与跨链分发成功与否 | 当前规则 |
| `MemeverseRegistrarAtLocal` / `MemeverseRegistrarOmnichainUpgradeable` | 把注册结果写入 Launcher | 本地/异链注册路径差异 | 当前规则 |
| `MemeverseLauncherUpgradeable` | verse 状态机与资金主编排 | Genesis/Refund/Locked/Unlocked 行为、领取/退款/赎回/分发 | 当前规则 |
| `MemeverseProxyDeployer` | memecoin/POL/vault/governor/incentivizer 部署或地址预测 | Locked 时治理与收益组件是否就绪 | 当前规则 |
| `MemeverseSwapRouter` + `MemeverseUniswapHookUpgradeable` | swap/liquidity 统一入口与费用引擎 | 交易费率、LP 记账、启动期费用曲线、preorder settlement 特权路径 | 当前规则 |
| `MemeverseYTFlashSwapRouter` | 无独立 YT AMM 的 POL↔YT flash swap，复用 PT/POL v4 池 + Hook fee/referral/account-session + POLSplitterUpgradeable split/merge；PT/POL 池不参与推荐返佣/折扣（详见 [referral/README.md §5.4](referral/README.md#54-这一笔的推荐人与结算路径)） | 是否能直接用 POL 买精确 YT 或卖精确 YT 换 POL；两入口、真实 BalanceDelta 结算、无 Permit2/quote 入参 | 当前规则（详见 [swap/yt-flash-swap.md](swap/yt-flash-swap.md)） |
| `MemeverseReferralRegistryUpgradeable` | 推荐返佣 Registry（UUPS，继承 `OutrunOwnableUpgradeable`：按笔归因与绑定 / 档位 / 返佣账本 / 领取；无跨链同步）；规则以 [referral/README.md](referral/README.md) 为准 | 是否能绑定被推荐人、是否按档位切分协议费、被推荐人是否获得手续费折扣、推荐人能否领取返佣 | 当前规则（详见 [referral/README.md](referral/README.md)） |
| `Memecoin` / `MemePol` | 发行与销毁权限边界 | 谁可 mint、如何 burn、POL 与 LP 的关系 | 当前规则 |
| `MemecoinYieldVault` | memecoin 收益累积、份额化与延迟赎回 | 质押收益、请求赎回与延迟执行 | 当前规则 |
| `MemecoinDaoGovernorUpgradeable` + `GovernanceCycleIncentivizerUpgradeable` | DAO treasury 与投票激励周期 | 国库收入记录、周期奖励结算 | 当前规则 |
| `YieldDispatcherUpgradeable` / `MemeverseOmnichainInteroperation` / `OmnichainMemecoinStakerUpgradeable` | 跨链收益与跨链 staking 路径 | 异链 fee 要求、到帐目标（Governor / Vault） | 当前规则 |
| `POLendUpgradeable` / `POLSplitterUpgradeable` | 杠杆创世、PT/YT、辅助池、settlement、残值领取 | 杠杆 YT、PT/YT 兑付、辅助池退出、杠杆残值 | 当前规则 |

**`MemePol` 双 burn 重载区分**（当前规则）：
- `burn(address,uint256)`（`MemePol.sol::burn(address,uint256)`）：第三方可调用，`msg.sender != account` 时先 `_spendAllowance`（需 allowance）再 `_burn`；自烧（`msg.sender == account`）跳过 allowance 分支。
- `burn(uint256)`（`MemePol.sol::burn(uint256)`）：仅自烧，无 allowance 分支。
- `Memecoin.burn(uint256)`（`Memecoin.sol::burn`）：仅自烧。

**token 层 mint/burn 零值拒绝边界**（当前规则）：
- 五条外部入口 `Memecoin.sol::mint`、`Memecoin.sol::burn`、`MemePol.sol::mint`、`MemePol.sol::burn(address,uint256)`、`MemePol.sol::burn(uint256)` 在 `amount == 0` 时一律 revert `ZeroInput`；该边界与权限边界正交——mint 仅 launcher 可调（外部调用不可达），burn 侧对外部调用者直接可达。
- 对照：ERC20 `transfer` 0 值仍允许（零额跳过惯例见 [common/common-foundations.md §2](common/common-foundations.md#2-native--erc20-统一资金语义)）；OFT send 的跨链 burn/mint 走内部供给通道，不经这五条外部入口的 `ZeroInput` 检查，亚尘 send 的源链 burn 0 / 目的链 mint 0 为合法行为（见 [interoperation/layerzero-oapp-oft.md §3.4](interoperation/layerzero-oapp-oft.md#34-oft-精度与-dust-边界通用含第三方直接-ioftsend符号锚定仓内-outrunoft-栈credit-路径基于官方-oft-栈直连见-35)）。

**POL token 命名约定**（当前规则）：
- POL token 的 name/symbol 固定使用 `POL-` + verse name/symbol 前缀（`MemeverseLaunchImpl.sol::_deployAndInitializeVerseTokens`）。
- 同族固定前缀：`PT-`/`YT-`（PT/YT token，`POLSplitterUpgradeable.sol::initializeVerse`）、`Staked `（name）/`s`（symbol）（yield vault，`MemeverseLaunchImpl.sol::_deployGovernanceComponents`）。
- 这是固定命名约定，集成者可据此识别与展示各 token。

## 4. 用户可见主流程

### 4.1 注册流程
- 用户经注册中心提交参数，中心校验并生成 `uniqueId`，然后本地/跨链分发至 registrar。
- registrar 调用 launcher 注册并补写外部信息（`uri/desc/communities`）。
- 外部信息后续也可由 governor 更新；当前更新语义是增量覆盖，不会自动清空未提供字段。

### 4.2 Genesis 与 Preorder
- Genesis 入金 token 为 uAsset；普通创世与杠杆创世资金统一汇总后按 `70/30` 拆分到主池与辅助池路径（四池模型）。
- 部署资金口径为 `totalNormalFunds + totalLeveragedDebt`，不包含 preorder，并且成功写入后必须保持 `<= type(uint128).max`；Launcher `genesis` 在外部 uAsset 拉取前先更新普通创世账本，使 callback-capable token 重入时 POLendUpgradeable 读取到累计普通资金。
- Preorder 仅在 Genesis 可入金，容量受 `preorderCapRatio` 限制。
- POLendUpgradeable/POLSplitterUpgradeable 的四池、杠杆、PT/YT、settlement 详细规则由 [docs/spec/polend/README.md](polend/README.md) 管辖。

### 4.3 阶段推进
- `changeStage` 把 `Genesis -> Locked/Refund`，以及解锁后推进到退出阶段。
- `flashGenesis=true` 且达最小募资时可提前进入 Locked。

### 4.4 Locked 后行为
- 普通创世参与者可通过 `claimNormalYT` 领取初始 YT。
- 杠杆创世参与者可通过 POLendUpgradeable `claimLeveragedYT` 领取初始 YT。
- `mintPOLToken` 仅用于 Locked 后用户主动用 `uAsset + memecoin` 加池并 mint 新 POL。
- 可触发 LP fee 赎回与分发（含执行者奖励）。
- preorder 份额按线性解锁领取 memecoin。

### 4.5 Unlocked 后退出
- 从产品安全要求看，`unlockTime` 到达后不能立即恢复无限制公开 swap。
- 该保护窗口必须优先保障：
  - POL 持有人通过主池 POL burn 退出 `memecoin/uAsset` 主池权益
  - 普通创世参与者按 POLendUpgradeable 规则领取辅助池 LP 权益
  - 依赖 POL 全局结算窗口的上层模块（如 POL Lend）按一致基准结算
- 当前接受的产品规则是：有效的公开 swap 恢复时刻锚定在实际 `changeStage()` 完成 `Locked -> Unlocked` 的交易时间，再加上固定保护窗口（数值与配置面见 [docs/spec/verse/config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置) `UNLOCK_PROTECTION_WINDOW`；结算顺序与保护窗口的不变量见 [docs/spec/invariants.md](invariants.md#inv-07a-locked---unlocked-结算与公开-swap-保护必须同交易落地) INV-07A 与 INV-12）。
- 当前实现把这套语义落在 `Locked -> Unlocked` 同交易 settlement 顺序 + pool-level `publicSwapResumeTime` 写入 + `hook.beforeSwap` 阻断公开 swap；机械口径见 [docs/spec/invariants.md](invariants.md#inv-07a-locked---unlocked-结算与公开-swap-保护必须同交易落地) INV-07A / INV-12。
- 保护窗口在正常 `Locked -> Unlocked` 时按固定 24 小时写入。`launcher` 由 hook initialize 固化（initializer write-once），不可 retarget，binding 运行时不可偏离真实 Launcher proxy；详见 INV-12 / operations §3.8。

## 5. 模块矩阵（按生命周期）

| 生命周期阶段 | 关键模块 | 可执行动作 |
| --- | --- | --- |
| 注册前 | RegistrationCenter / Registrar | 参数校验、symbol 可用性检查、报价 |
| Genesis | Launcher | `genesis`、`preorder`、`changeStage` |
| Refund | Launcher | `refund`、`refundPreorder` |
| Locked | Launcher + POLendUpgradeable + POLSplitterUpgradeable + Swap + Governance/Yield | `claimNormalYT`、`claimLeveragedYT`、`mintPOLToken`、`redeemAndDistributeFees`、preorder 线性领取 |
| Unlocked | Launcher + POLendUpgradeable + POLSplitterUpgradeable + Swap | `redeemMemecoinLiquidity`、`redeemAuxiliaryLiquidity`、`POLSplitterUpgradeable.redeemPT`、`POLSplitterUpgradeable.redeemYT`、POLendUpgradeable leveraged residual claims；保护窗口内优先退出 / 结算，窗口结束后恢复公开 swap |
| 全程跨链 | Interoperation / YieldDispatcherUpgradeable | 跨链 staking、跨链收益投递 |

## 6. 非目标（当前文档与协议范围外）

- 前端交互、钱包引导与运营文案。
- 部署脚本与 CI 流程本身。
- 非 EVM 链适配。

## 7. 当前实现提醒

### 7.1 Swap 的启动期语义
- `swap` 路径采用 execute-or-revert。
- 启动期保护语义体现为 `launch fee` 衰减窗口与显式 `preorder settlement` 路径（固定费率，见 [accounting.md §7.4](verse/accounting.md#74-preorder-settlement-的固定费率)）。
- unlock 后的流动性保护则由解锁迁移时写入的 pool-level `publicSwapResumeTime` 与 `hook.beforeSwap` 实现。

### 7.2 Preorder 能力
- launcher 已实现 preorder 入金、退款、启动时结算与线性解锁领取。
- 这部分属于当前用户可见行为。

### 7.3 注册时间单位
- 注册链路的时间权威不变量与数值见 [docs/spec/invariants.md](invariants.md#inv-11-注册时间权威值来自注册中心写入) INV-11（注册时间权威）与 [docs/spec/verse/config-matrix.md §3](verse/config-matrix.md#3-代码常量不可变面常被当作默认配置)（`DAY` / `FIXED_LOCKUP_DURATION` 等配置事实）。
- 因此“天数”在当前实现里由 registration center 的 `DAY` 语义决定。
