# Memeverse 集成边界：Uniswap v4

## 1. 范围

本文描述 Memeverse 与 Uniswap v4 的集成边界（Router/Hook/PoolManager）。  
标签：

- `[目标规范]`
- `[未知]`

## 2. 组件边界

### 2.1 Periphery（推荐公开入口）

- `MemeverseSwapRouter` 负责对外 `quote/swap/addLiquidity/removeLiquidity` 与可选 Permit2 拉资（swap 与流动性操作）。
- Router 的 `previewClaimableFees(...)` 仅是只读 preview-only helper，不执行 fee claim。
- Router 的 quote/preview 只读路径委托给构造绑定的 `MemeverseUniswapHookLens`；Lens `poolManager` 必须与 Router 构造注入的 PoolManager 一致。`MemeverseSwapRouter.sol::constructor` 仅对 `_manager`/`_hook`/`_hookLens`/`_permit2` 四个构造依赖执行零地址校验：任一为零地址时回滚 `ZeroAddress`；constructor 不读取 deployed code（predict-first 部署移除了构造器期的链上状态读取），也不存在 `PoolManagerCodeNotReady` / `HookCodeNotReady` / `Permit2CodeNotReady` 错误（这些 dead code-length error 声明已移除）。依赖 readiness 与 Lens↔PoolManager 对角校验由 `MemeverseScript.s.sol` 在 swap-router 部署批次执行——对 hook/router/facet/lens/referralRegistry 等 `_requireSwapReady`/`_readAddress` 实际调用 getter 的目标，readiness 不做代码存在性预检，无代码或错误目标在 getter staticcall 读回处 fail closed，并对读回值做相等校验（如 `lens.poolManager()` 与 Router 的 PoolManager 一致）；pinned PoolManager / Permit2 地址不在该 fail-closed getter 读回覆盖内：二者仅在构造器做零地址校验，hook/router/facet/lens 的 `poolManager()` 等 getter 读回的是这些已部署合约自身的 immutable，而不是对 PoolManager 或 Permit2 地址调用 getter。PoolManager / Permit2 的地址正确性仍属部署清单人工/链下核对责任（构造期仅零地址校验；首次真实调用处 fail closed），不由 readiness getter 相等校验验证。`SafeCallback(_manager)` 在构造器 body 之前即完成 immutable 绑定，零地址校验不能解除该绑定，只把零地址错误部署转为部署期命名 revert，而非推迟到首次运行时外部调用的不透明回滚；Router↔Hook 的 PoolManager 对角校验仍由 readiness（`_requireSwapReady`）承担，不在构造器内。Router 与 Hook 也必须共享同一个 PoolManager——Router 在自身 immutable PoolManager 上发起 unlock/initialize，该 PoolManager 回调 Hook 的 `onlyPoolManager` 回调（比对 Hook 的 poolManager immutable），不一致则 `NotPoolManager` 让所有 swap/池初始化 revert（DoS）；readiness（`_requireSwapReady`）在开闸前校验 `router.poolManager() == hook.poolManager()`（错误串 `ROUTER_POOL_MANAGER_NOT_READY`），并校验 hook flags、router/hook/launcher wiring、facet poolManager 对角与 Lens poolManager 一致，与 3 facet 的 `_requireFacetPoolManager` 对称。`MemeverseUniswapHookLens.sol::poolDynamicFeeState` 调用 hook getter `MemeverseUniswapHookUpgradeable::dynamicFeeStateOf(poolId)` 读取 Router storage 的 `DynamicFeeState`（尾部包含 `uint40 volLastRefreshTs`，与 `shortImpactPpm`/`shortLastTs` 复用同一 storage slot 4；波动率刷新规则见 [accounting.md §7.1](../verse/accounting.md#71-概述)）；该 getter 为 `view`，直接读取 `dynamicFeeState[poolId]`，不经 facet delegatecall，对称于 `addressBatchStateOf`，故 `Lens.poolDynamicFeeState` 亦为 `view`。公开的 `MemeverseUniswapHookLens.quoteSwap` 与 `MemeverseSwapRouter.quoteSwap` 保持 `view`：Lens 对 non-view Hook bridge `quoteSwapFeeWithContext` 发起 `STATICCALL`，Hook bridge 再经 `DELEGATECALL` 路由到 `DynamicFeeFacet.quote`。只有 Hook bridge 因 solc 0.8.35 Error 8961（`view` 函数内禁止 `delegatecall`）保持 non-view；EIP-214 的静态上下文会穿过后续 `DELEGATECALL` 传播到 facet，任何状态写入都会回滚。只读保证来自该 EVM 静态上下文，而非 `eth_call` 不提交状态的 RPC 行为；函数 selector 不变。`SwapQuote` 尾部追加 `referralRebateAmount` 与 `referralDiscountAmount` 两个字段，Lens 新增 `quoteSwapWithReferrer`（见 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)）。`MemeverseUniswapHookUpgradeable::addressBatchStateOf(trader, poolId)` 同为 `view`，直接读取 Router storage 的 `addressBatchState`。
- Router 的 ERC20 payout helper 对 `recipient == address(0)` fail-close；remove-liquidity 出款不会把资产发送到零地址。
- 池创建只允许 Launcher 调用 `createPoolAndAddLiquidity(...)`，建池必须经 `Launcher -> Router`，由 Launcher 提供 desired budgets，再由 Router 执行实际建池与首笔加池；池创建不支持 Permit2。建池入口末位参数 `disableDynamicFee` 在建池交易内定型每池费率模式并落盘 `poolDynamicFeeDisabled[poolId]`（经 `MemeverseUniswapHookUpgradeable.sol::authorizePoolInitialization` 携带一次性授权、`SwapFacet.sol::beforeInitializeLogic` 消费落盘），无 setter、建池后不可变，`PoolInitialized` 事件以 `dynamicFeeDisabled` 参数回显。launcher bootstrap 为主池 `memecoin/uAsset` 传 `false`（动态费率模式），为三个辅助池 `POL/uAsset`、`PT/uAsset`、`PT/POL` 传 `true`（静态费率模式）。PoolKey 仍固定 `DYNAMIC_FEE_FLAG`——静态语义完全在 hook 内部，不改池 key。
- Router 对 bootstrap 的集成契约是“实际执行后返回 actual spend / actual liquidity”（非 preview-equality 契约）；Launcher 的 post-bootstrap accounting 与记账语义见 [docs/spec/verse/accounting.md](../verse/accounting.md#32-四池部署) §3.2 与 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04；unused bootstrap `uAsset` 进入的 settlement dust reserve 结构与处置 home 在 [docs/spec/polend/core.md §6.7](../polend/core.md#67-settlement-dust-reserve)。
- Router 内部固定构造 pool key（`fee = DYNAMIC_FEE_FLAG`、固定 `tickSpacing`、`hooks = configured hook`）；具体固定值与 Hook 侧约束见 [docs/spec/invariants.md](../invariants.md#inv-08-routerhook-只操作动态费池且固定-tickspacing) INV-08（V23）。
- exact-output 强制 `amountInMaximum`；所有 swap 为 execute-or-revert（V10，见 §4）。



### 2.2 Core 引擎（Hook）

- `MemeverseUniswapHookUpgradeable` 负责：
 - 按池费率模式的费率计算与启动窗口费率下限（动态费率模式池：动态费 + launch floor；静态费率模式池：仅 `max(FEE_BASE_BPS, launchFeeBps(t))`。）
 - protocol fee 与 LP fee 归集
 - LP token per pool + fee per share 记账
 - `addLiquidityCore/removeLiquidityCore/claimFeesCore` 低层能力；其中 fee claim 执行入口是 `claimFeesCore(...)`，fee owner 由 `msg.sender` 推导，`recipient` 可指定，当前不支持 relayed/signature-based claim
- 内部架构为 diamond：callback / fee 分账 / LP per-share accounting 经 Router entry `delegatecall` 到 SwapFacet，动态费 state 读写经 `delegatecall` DynamicFeeFacet，preorder settlement 经 `delegatecall` SettlementFacet；三 facet 共享 Router storage，对外 ABI 统一在 hook 地址。
- `removeLiquidityCore(...)` 要求 `recipient != address(0)`，否则回退 `ZeroAddress()`（recipient 非零规则见 [docs/spec/invariants.md](../invariants.md#inv-07-关键业务动作受阶段机约束) INV-07）。
- Hook 强制池约束（动态费 + 固定 `tickSpacing`）见 [docs/spec/invariants.md](../invariants.md#inv-08-routerhook-只操作动态费池且固定-tickspacing) INV-08（V23）。



### 2.2.1 Smart EOA account session

- Hook ABI 增加 `beginAccountSession()` 与 `endAccountSession()`；Hook 自己持有 transient active session context，并在 begin 时从 `msg.sender` 捕获 principal。`msg.sender.code.length != 0` 只拒绝传统 EOA，不是认证或白名单；EIP-7702 delegated account 仍可被接受。
- `beforeSwap` 与 `afterSwap` 只可读取 active session context 的 principal，并将其作为 `DynamicFeeFacet` 的执行 trader。Router、`hookData`、PoolManager callback caller、`tx.origin` 与 Universal Router `msgSender` 均不得充当 principal 来源。

### 2.2.2 资产结算与转账 helper

- `_settleDeltas`：向 PoolManager settle 负 delta（用户欠池子的资金）；swap 栈语义下仅处理 ERC20/ERC20 pair，任一侧为 `address(0)` 直接 `revert NativeCurrencyUnsupported`。（`MemeverseUniswapHookUpgradeable.sol::_settleDeltas`）
- `_takeDeltas`：从 PoolManager take 正 delta（池子欠用户的资金）到 recipient。（`MemeverseUniswapHookUpgradeable.sol::_takeDeltas`）
- `transferWithGuard`：ERC20 转账 helper，Hook 与 Router 共用（两侧均 `using CurrencySettler for Currency;`）——guards（`amount == 0` 早退、`to == address(0)` revert）+ `OutrunSafeERC20.safeTransfer` 处理非合规 ERC20 返回值（返回 `false` 或非 bool 数据），失败抛 `OutrunSafeERC20.SafeERC20FailedOperation(address token)`。`CurrencySettler` 库的 `take` 经 `PoolManager.take` 透传，native 与 ERC20 均可；`settle` 与 `transferWithGuard` 均为 ERC20-only，native 输入必 revert（swap 栈只允许 ERC20 结算）。`[文档已对齐实现]`（`src/swap/libraries/CurrencySettler.sol::transferWithGuard`）

### 2.3 Preorder settlement 显式结算通道

- 启动结算调用链是 `MemeverseLauncherUpgradeable -> MemeverseUniswapHookUpgradeable.executePreorderSettlement(...)`。
- Launcher bootstrap pool creation 采用集成契约“desired budgets -> actual Router spend -> post-bootstrap accounting”（Router 返回 actual spend）。
- bootstrap 记账语义、auxiliary underspend 处置见 [docs/spec/verse/accounting.md](../verse/accounting.md#32-四池部署) §3.2 与 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04；unused bootstrap `uAsset` 进入的 settlement dust reserve 结构与处置 home 在 [docs/spec/polend/core.md §6.7](../polend/core.md#67-settlement-dust-reserve)。
- Hook 仅接受已绑定 launcher 的直接调用（caller 约束完整规则见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04），并将 `unlock/swap` 逻辑经 Router entry `delegatecall` 委托给 SettlementFacet。SettlementFacet 用 `abi.encode(UnlockCallbackKind.Settlement, SettlementCallbackData)` 发起 unlock；Router 读取首个 ABI word 的 raw `uint256`，仅对 `ModifyLiquidity` 与 `Settlement` 两个当前支持值分支，其他值回退 `InvalidUnlockCallbackKind(rawKind)`。
- `SettlementCallbackData` 与 `SettlementResult` 定义在 `ISettlementFacet`；`settlementUnlockCallback` 使用 typed calldata / typed return。因 `SettlementCallbackData` 当前全静态，Router 在 kind 校验后用 `bytes.concat(ISettlementFacet.settlementUnlockCallback.selector, rawData[32:])` 前缀转发到 SettlementFacet（跳过 memory decode + 二次 encode；与 `abi.encodeCall` 字节等价）。Router 把 `_facetDelegatecall` 的原始 returndata 直接作为 `unlockCallback(bytes)` 返回内容交还 PoolManager，`executeSettlementLogic` 只解码一次。若 `SettlementCallbackData` 未来引入动态字段，须回到 `abi.encodeCall`。外部 v4 `unlockCallback(bytes)` ABI 不变。
- settlement swap 在 hook 地址下发起，是 v4 hook self-call；pinned v4-core 在 `msg.sender == address(key.hooks)` 时同时跳过 `beforeSwap` 与 `afterSwap`，固定 settlement fee 由 settlement 路径自处理。外部 callback-token 重入 swap 不是 self-call：跨池的仍执行普通 callback 与 public fee 路径；同池生命周期重入被 `SwapFacet` per-pool transient lock 阻断（`beforeSwapLogic` 入口 acquire / `afterSwapLogic` 出口 release，同 poolId 重入触发 `SwapLifecycleReentrant`），防止 outer swap 报价固定后 callback token 推进动态费 state 造成费率失真（见 [docs/spec/invariants.md](../invariants.md#inv-04a-预购结算-swap-路径完整性保障) INV-04A）。
- 该路径使用固定总费率（数值定义见 [docs/spec/verse/accounting.md §7.4](../verse/accounting.md#74-preorder-settlement-的固定费率)）。
- 进入该路径前，Launcher / POLendUpgradeable 的部署资金口径只统计 `totalNormalFunds + totalLeveragedDebt`，不统计 preorder，且该口径必须保持 `<= type(uint128).max`。



## 3. 收费/币种/native 边界

本节是 swap 栈收费语义、币种配置与 native 拒绝规则的 canonical home。其它 swap 文档（`swap-flow.md`、`swap-integration.md`、`permit2.md`、`common/common-foundations.md`）只引用本节，不重述这些规则本体。

### 3.1 普通动态 Swap 的一次选费与四路径

普通动态 Swap 保留 exact-input 与 exact-output。动态费只按原始用户请求选择一次：exact-input 使用 `requestedGrossInput`，exact-output 使用 `requestedNetOutput`。原始价格限制只限制可执行性；协议费币腿、费后核心目标、任一费用和本笔 fee-induced flow 都不能重新选择费率。因此没有 fee-on-fee、递归收费或多轮费率估算。

设 `totalFeeBps = lpFeeBps + protocolFeeBps`。四条路径必须按下面的资产归属结算：

| 请求 | 协议费币腿 | 核心目标 | 最终结算 |
| --- | --- | --- | --- |
| exact-input | 输入侧 | `floor(requestedGrossInput × (BPS_BASE - totalFeeBps) / BPS_BASE)` 输入 | 用户支付原始输入；已取整总输入费按费率拆为 protocol 与 LP。 |
| exact-input | 输出侧 | `floor(requestedGrossInput × (BPS_BASE - lpFeeBps) / BPS_BASE)` 输入 | LP 费在输入侧；protocol fee 从实际核心毛输出扣除，用户取得净输出。 |
| exact-output | 输入侧 | `requestedNetOutput` 输出 | 用户输入由实际核心输入按总费生存率向上反推；输入侧总费拆分。 |
| exact-output | 输出侧 | 按 LP/总费生存率向上反推的核心毛输出 | protocol fee 固定为毛输出减请求净输出；用户输入由实际核心输入按 LP 生存率向上反推。 |

有折扣时，路径 1（exact-input 且协议费在输入侧，即本表第一行）的核心输入目标、路径 2（exact-output 且协议费在输出侧，即本表第四行）的核心输出目标与各路径的协议费实收按 [referral/README.md §9.2](../referral/README.md#92-四路径表) 调整，本表及下文 exact-output / 输出侧的固定毛额公式为折扣为 0 的基准；四条路径的 LP fee 都与无折扣时逐 wei 相等，包括跨刻度位图字边界及恰好填满交易者内部价格限制的情形（见 [referral/README.md §21.3](../referral/README.md#213-报价可执行性与路径-2-回放的-v4-等构多段步进已解决)）。

输出侧 protocol fee 按总费/LP 费生存率之比从核心毛输出扣除：`protocolFee = coreGrossOutput − floor(coreGrossOutput × (BPS_BASE − totalFeeBps) / (BPS_BASE − lpFeeBps))`，即输出侧有效率 = `protocolFeeBps / (BPS_BASE − lpFeeBps)`（grossed-up，非裸 `protocolFeeBps / BPS_BASE`）。

上式只适用于 `exact-input / 输出侧`。非零 `exact-output` 在 `totalFeeBps == BPS_BASE` 时由 `OrdinarySwapMath.deriveSettlementPlan` 提前回退 `ExactOutputAtFullFee`；仅当 `totalFeeBps < BPS_BASE` 时，`exact-output / 输出侧` 才适用 `coreOutputTarget = ceil(requestedNetOutput × (BPS_BASE - lpFeeBps) / (BPS_BASE - totalFeeBps))` 及固定 `protocolFee = coreOutputTarget - requestedNetOutput`。`userNetOutput = actualCoreGrossOutput - protocolFee`；`overfill = actualCoreGrossOutput - coreOutputTarget` 全部归用户，不再收 protocol fee。pinned v4 正常完整成交通常 `actualCoreGrossOutput == coreOutputTarget`，仍须记录这一定义的防御性/adapter 结算语义。

输入侧已取整总费中的 protocol share 向下取整，余数归 LP。不同币种 amount 不得相加；protocol fee / rebate / discount / treasury share 必须同币种，且 `rebate + discount <= actualProtocolFee`（推荐规则以 [referral/README.md §9](../referral/README.md#9-资金流与-hook-四路径结算) 为准）。`FeeMath.feeOnAmount` 只用于固定费，普通动态路径由 `OrdinarySwapMath` 实现。

PoolManager 传入 `afterSwap` 的 `BalanceDelta` 是实际核心 delta：它决定完整成交、费用与动态历史。Hook 返回 charging delta 后的 Router 返回值是最终用户 delta：`amountOutMinimum` 与 `amountInMaximum` 只能基于它检查。失败交易必须使全部收费与状态更新回滚。

### 3.2 原始价格限制、全范围容量与报价

非零请求必须有活跃流动性，且事前价格在全范围下端点（允许 equality）与上端点（严格小于）之间。原始限制必须在全局方向边界内并严格位于事前价格的正确一侧；有效停止价再裁入全范围边界。若有效停止价是用户内部限制，核心目标可等于容量；若有效停止价是全范围端点，成交必须严格完成在全范围区间内部、不得抵达或耗尽全范围端点（`postSqrtPriceX96 != endpoint`），否则（含目标超容、抵达端点，或 V4 `SwapMath` 输出取整将 post-swap 价格推到全范围端点）必须回滚 `FinalTargetNotExecutable`。对 exact-input（以及邻近端点的最末位图字具有非零输出容量的 exact-output），核心目标等于全范围容量会抵达端点并回滚；当活跃流动性较小、使邻近端点的末尾一个或多个位图字向下取整后的 exact-output 容量为 0 时，等于多字 `outputCapacity` 的 exact-output 目标严格在内部字边界完成成交、不触及端点且保持活跃流动性完整，因此仍可执行。零/错误方向 raw limit、零流动性、不可完整成交、抵达全范围端点和不可表示金额都必须 revert。

在 Hook 链上强制的单一全范围仓位（`[-887200, 887200]`、`tickSpacing = 200`，见 `SwapFacet.sol::beforeInitializeLogic`、`SwapFacet.sol::beforeAddLiquidityLogic` 与 `MemeverseUniswapHookUpgradeable.sol::_addLiquidityCore` / `::_removeLiquidityCore`）下，`OrdinarySwapMath.sol` 按 `256 × tickSpacing` 刻度位图字边界分段步进（各步起止边界裁入 `[FULL_RANGE_LOWER_TICK, FULL_RANGE_UPPER_TICK]` 与交易者裁切后的有效停止价 `effectiveSqrtPriceStopX96`），与 Uniswap v4 `Pool.swap` 等构。数学入口按职责分层：热路径入口以 O(1) 有效停止价解析校验流动性、事前价格、方向敏感 raw limit 与全范围裁切，替代全范围多字容量求和；目标有界分段步进用于可执行性检查（`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable`，在目标填满或抵达有效停止价时即停止）、最终报价曲线（`OrdinarySwapMath.sol::calculateFinalQuoteCurve`）与路径 2 未打折核心输入回放（`OrdinarySwapMath.sol::calculateUndiscountedExactOutCoreInput`）；显式全范围多字容量求和由 `OrdinarySwapMath.sol::calculateCapacity` 承担；`OrdinarySwapMath.sol::calculateOriginalRequestCurve` 刻意保留单段且与价格限制无关的形态，专供 `DynamicFeeFacet.sol::prepareSwapFee` 与 `DynamicFeeFacet.sol::quote` 共享的动态费 PIF 估算。

因此，`quoteSwapFeeWithContext`、Lens 与执行对同一非零完整上下文执行相同的一次选费、四路径和可执行性判断，在跨刻度位图字边界及恰好填满交易者内部价格限制时同样一致成功或失败并给出逐 wei 相同的最终用户金额。推荐折扣叠加后：该三方报价一致性只对无折扣 swap 成立，bridge 返回的估算金额为折前口径；preview == execution 在报价入口的 `referrerHint` 与执行 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的推荐人地址一致（v1 信封 `0x01 || bytes20(referrer)`）时成立（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 [referral/README.md §5.1、§12、§13.3、§21.3](../referral/README.md#51-hookdata-的推荐人地址)）。报价始终只读：即使外层 bridge 为 non-view，Lens 的 `STATICCALL` 与传播的静态上下文也禁止状态写入、`settle`、`take` 和可写外部调用，也无法观测 PoolManager 在 unlock 中途持有的某币种原始 ERC20 余额，因此 §3.3 记录的输入侧费用 take 因该余额不足触发的回退不在本一致性承诺覆盖范围内。零金额报价是兼容预览，不代表可执行交易。

零金额报价不参与上述非零一致性承诺，其与公开 swap 保护窗口（§4）的组合按入口分流，两侧均为有意的兼容预览语义：经 `MemeverseSwapRouter.sol::quoteSwap` 或 `MemeverseUniswapHookLens.sol::quoteSwap` 的零金额报价仍执行公开 swap 保护门(orphan 流动性门在两条路径均按金额条件跳过)，窗口内回退 `PublicSwapDisabled`（`SwapGuardMath.sol::revertIfPublicSwapBlocked`，与执行路径同向 fail-closed）；直接调用 `MemeverseUniswapHookUpgradeable.sol::quoteSwapFeeWithContext` 的零金额报价跳过其全部金额条件门（公开 swap 保护门与 orphan 流动性门），窗口内成功返回费率预览（分别由 `MemeverseQuoteReadOnly.t.sol` 钉死）。

### 3.3 当前实现收费、币种与回调边界

- `LP fee` 永远在输入侧。
- `Protocol fee` 币种由 `supportedProtocolFeeCurrencies` 决定：输入侧优先，输入不支持再看输出侧；若两侧均未注册（普通池），protocol fee 仍落在输入侧，swap 正常成交、不回退。
  - 解析式：`protocolFeeOnInput = inputSupported || !outputSupported`。真值表：输入侧注册→input；仅输出侧注册→output；两侧注册→input；两侧均未注册→input（普通池按输入侧收 protocol fee）。
- Exact-output swap 必须用实际核心输出与本条路径的核心输出目标比较；不足时 Hook 回退 `ExactOutputPartialFill()`。
- Exact-input swap 必须用实际核心输入与变换后的核心输入目标比较；不相等时 Hook 回退 `ExactInputPartialFill()`。
- `FeeMath.PROTOCOL_FEE_SHARE_BPS = 3500`；shared fee math 将 `feeBps` 按 35% protocol / 65% LP 拆分。
- 公开 swap 始终使用正常费率路径，费率按建池时定型的池费率模式分流：动态费率模式池 `feeBps = max(current launch fee, dynamic fee, FEE_BASE_BPS)`；静态费率模式池（三个辅助池，建池参数 `disableDynamicFee=true`）`feeBps = max(current launch fee, FEE_BASE_BPS)`，全部动态分量（adverse per-address、volatility、short，含 per-address batch 放大）关闭，并跳过全部动态状态读写（volatility anchor 刷新、`addressBatchState` 累积、`updateAfterSwap` 写入），`DynamicFeeFacet.sol::quote` 与 `prepareSwapFee` 同门收敛（preview == 执行）。dynamic fee 故障仍通过 `setFacet(DYNAMIC_FEE_FACET_ROLE, newAddr)` 升级/修复处理，不提供 bypass mode。动态与静态模式分流均已随实现落地并通过判别性测试。
- 推荐返佣（referral rebate）：每一笔公开 swap 都经 `SwapFacet.sol::_decodeReferrer` 解码版本化 `hookData` 推荐信封（v1 为 `0x01 || bytes20(referrer)`，完整解码与 fail-closed 规则见 [referral/README.md §5.1](../referral/README.md#51-hookdata-的推荐人地址)）——有效时这一笔的推荐人就是该地址，无效时是调用者在该链绑定里的推荐人；绑定只在该链首次公开 swap 写入一次，之后传地址只管这一笔；返佣与交易者折扣只从协议费出，LP 费率恒为毛费的 65%，总费率不降。绑定状态机、这一笔的推荐人、分账与四路径结算资金流的唯一 canonical 见 [referral/README.md §4、§5、§8、§9](../referral/README.md#4-绑定状态机)；hook 只做结算、返佣 custody、`payRebate` 与本地 cache，返佣账本与领取入口在 `MemeverseReferralRegistryUpgradeable`。旧机制（全局 `referrerRebateBps` 比率切返佣、无绑定无折扣）已删除，清单见 [referral/README.md §20](../referral/README.md#20-旧推荐机制删除清单)。
- native 拒绝：swap 栈只支持 ERC20/ERC20 pair；`key.currency0` / `key.currency1` 任一侧为 `address(0)` 直接 `revert NativeCurrencyUnsupported`。swap 栈不接受 `msg.value`，Permit2 也不为 native 提供任何兜底路径。
- 非 standard 余额语义 token（fee-on-transfer / rebasing / 其它使名义 `amount` 与实到余额不一致的 token）不在支持范围内：swap 栈（含 preorder settlement 路径）一律按名义 `amount` 执行 `transferFrom` / `settle` / `take`。FoT token 下 settle 因余额不足而整笔原子回滚，不产生资金损失；准入应排除此类 token，运行时不做 FoT 检测。
- 输入侧费用 take 的余额边界：exact-input `beforeSwap` 的合并 take 与 exact-output `afterSwap` 的输入侧 take 都发生在本笔用户输入 settle 进 PoolManager 之前（`poolManager.swap` 返回后才 settle 用户输入），资金来源是 PoolManager 该输入币的**全局 ERC20 原始余额**（不低于本池该币储备，多池共享同币种时为各池储备之和；hook 的 delta credit 仅为记账，不注入代币）；回退条件：输入侧费腿合计 = 原始输入 × inputFeeBps/10000（inputFeeBps = 协议费币腿在输入侧时取 totalFeeBps，在输出侧时取 lpFeeBps = 65%·totalFeeBps）；有折扣且协议费币腿在输入侧时（exact-input / 输入侧与 exact-output / 输入侧），输入侧费腿合计低于该式，该等式退化为上界；协议费币腿在输出侧时（exact-input / 输出侧与 exact-output / 输出侧）输入侧只收 LP fee，该 take 与无折扣时相同（exact-output / 输出侧有折扣时核心输出目标与实际核心输入减小，LP fee take 仍按未打折核心输入分段回放计算、与无折扣时逐 wei 相同，含跨刻度位图字边界与恰好填满交易者内部价格限制，见 [referral/README.md §21.3](../referral/README.md#213-报价可执行性与路径-2-回放的-v4-等构多段步进已解决)）；调整规则见 [referral/README.md §9.2](../referral/README.md#92-四路径表)。费腿合计超过 PoolManager 该币全局余额时，take 的 ERC20 transfer 失败，整笔交易原子回滚（包裹的 ERC20 transfer 失败错误，非命名 hook 错误），无资金损失。费腿上界受容量门约束：容量门只约束费后核心目标（`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable`），原始输入不受该余额约束，故费腿上界 = 剩余输入容量 × inputFeeBps/(10000 − inputFeeBps)（剩余输入容量由 `OrdinarySwapMath.sol::calculateCapacity` 按当前价到有效停止价计算）。full-range 池的剩余输入容量与当前输入币储备是当前价两侧的不同价格带，内部价位下容量/储备比 ≈ 1.8e19（随价格位置指数变化：token0 输入靠近下端点趋 0、靠近上端点无界；token1 输入方向相反，靠近下端点无界、靠近上端点趋 0；推导锚：token0 量 = L·(1/√P_lower − 1/√P_upper)，full-range tick ±887200），因此触发不依赖高费率：任何正费率下，原始输入达到该币全局余额约 10000/inputFeeBps 倍（仍可执行）即可触发；高费只缩小触发所需规模：owner 可配 launch fee 至 10000bps，交易者自身 3 秒 batch 窗口内连续大额逆向 swap 累积的 adverse 费（per-(trader,pool)，自致；基础费 100bps + vol ≤50bps + short ≤200bps，共享分量合计上限 350bps）同理，不构成跨用户共享高费窗口；默认 5000bps launch 窗（900s 衰减）与公开 swap（24h 解锁保护）在标准生命周期不重叠。`MemeverseYTFlashSwapRouter.sol` 的 take 是 swap 输出腿全额（buy 取 POL、sell 取 PT），有输出币储备背书，不属于输入侧费腿失败模式；preorder 结算的输入侧费用走 `transferFrom`，不经 PoolManager take。报价只读、无法观测该 mid-unlock 原始余额，故 §3.2 的一致性承诺不覆盖此前提；缓解：拆单或待费衰减后重试，小额 swap 不受影响。
- 同池 swap 生命周期重入保护：`SwapFacet.beforeSwapLogic` 在 `_revertIfPublicSwapBlocked(poolId)` 之后经 `MemeverseTransientState.acquireSwapLifecycleLock(poolId)` acquire（故仍在保护期内的同池重入优先回退 `PublicSwapDisabled`，保护期外的同池生命周期重入才回退 `SwapLifecycleReentrant`）per-pool transient lock，`afterSwapLogic` 出口 release；同一 poolId 在 outer `beforeSwap → _swap → afterSwap` 未完成期间再次进入 `beforeSwapLogic` 触发 `SwapLifecycleReentrant` revert。transient storage 事务结束自动清除，revert 不留脏 lock；settlement self-call 因 v4 跳过 callback 不进这两个函数的 acquire/release 路径，但 `SettlementFacet.executeSettlementLogic` 在 Phase 1 `transferFrom` 前 acquire、Phase 3 `_updateAfterSwap` 后的函数末尾 release 同一 per-pool lock，覆盖 Phase 1 transferFrom → Phase 3 `_updateAfterSwap` 全窗口（含 settle/take 窗口）；settlement self-call 不重复 acquire，无死锁（见 [docs/spec/invariants.md](../invariants.md#inv-04a-预购结算-swap-路径完整性保障) INV-04A）；跨池嵌套 swap 因 per-pool key 互不影响。加流动性路径 `MemeverseUniswapHookUpgradeable.sol::_addLiquidityCore` 同样持锁：在接收人 fee 快照（`MemeverseUniswapHookUpgradeable.sol::_updateUserSnapshotViaFacet`）之前 acquire、在 LP mint 与 `cachedLpTotalSupply` 更新之后 release，覆盖快照→settle `transferFrom`→mint 全窗口。



## 4. 启动保护语义

- 当前普通 swap 路径为 execute-or-revert。
- 启动保护语义体现为 launch fee 衰减窗口与显式 preorder settlement 结算通道。
- preorder settlement 只消费 preorder 托管的 `uAsset`，不消费普通 genesis 本金；preorder 容量口径由 launcher 侧 `totalNormalFunds + totalLeveragedDebt` 决定。
- 解锁后的公开 swap 保护由 launcher 在 `Locked -> Unlocked` 迁移的 settlement 调用完成后写入各受保护池的 `publicSwapResumeTime`，再由 `hook.beforeSwap` 执行；hook-side public swap protection 在该写入后生效。
- `Locked -> Unlocked` 同交易 settlement 顺序与公开 swap 恢复时间写入约束见 [docs/spec/invariants.md](../invariants.md#inv-07a-locked---unlocked-结算与公开-swap-保护必须同交易落地) INV-07A / INV-12（窗口数值见 [docs/spec/verse/config-matrix.md §3](../verse/config-matrix.md#3-代码常量不可变面常被当作默认配置)）。
- v4 LP fee 的代码结构事实是：新池初始化为零、当前没有 `updateDynamicLPFee`、普通 `beforeSwap` 不返回 fee override。它们不增加 runtime、deployment 或 governance check。PoolManager protocol fee 是外部 controller 的行为，不受 Memeverse 权限或保证，也不属于本任务的 protocol fee 模型。
- swap API 保持单路径结算语义。

## 5. LP 总量与零供给语义

- 加/减流动性路径在 LP token `mint` / `burn` 后直接同步 `cachedLpTotalSupply[poolId]`，保持缓存总量与实际 LP token `totalSupply()` 一致；fee per-share 以全部已发行 LP token 为分母，不设置永久锁定或排除分账的 LP 份额；不要求额外的一行转发 helper。
- LP token 转账（`transfer` / `transferFrom`）先经 `UniswapLP.sol::_update` 对 `from` / `to` 调用 `MemeverseUniswapHookUpgradeable.sol::updateUserSnapshot(poolId, ...)`，结晶 fee 快照：将可 claim fee 累入 `pendingFee0` / `pendingFee1` 并推进 offset（`SwapFacet.sol::updateUserSnapshotLogic`）。
  - `mint` / `burn` 不经该钩子：hook 内部加/减流动性路径直接经 `MemeverseUniswapHookUpgradeable.sol::_updateUserSnapshotViaFacet` 完成同一结晶。
  - add-liquidity 的快照→mint 窗口持 lifecycle lock：`MemeverseUniswapHookUpgradeable.sol::_addLiquidityCore` 在接收人 fee 快照之前 acquire、在 LP mint 与 `cachedLpTotalSupply` 更新之后 release，保证快照 offset 与 mint 时点 feePerShare 一致；remove-liquidity 的快照与 burn 先于 take 窗口、窗口后无份额发行，无需持锁。
  - 自转（`from == to` 非零）只结晶一次：`updateUserSnapshot` 在同一交易内按地址幂等（SwapFacet 零增长 fast path）。
- LP token 支持 ERC-2612 `permit` 免交易授权（`UniswapLP` 继承 `OutrunERC20PermitInit`），无票权面；签名域构造与边界语义的 canonical 见 [docs/spec/common/common-foundations.md §4](../common/common-foundations.md#4-token-签名扩展基面)。
- swap 路径使用 `_activeLpSupplyForSwap` 作为有效 LP 供应量的业务入口：`cachedLpTotalSupply == 0` 时 fallback 到 `poolManager.getLiquidity(poolId)`。
  - 两者均为 0 → 非零普通动态报价与公开 swap 都必须拒绝；不能以零输出、partial fill 或费用预估伪装为可执行。
  - 缓存为 0 但 pool liquidity > 0 → revert `NoActiveLiquidityShares`（不一致状态，不应出现）。
- LP 全部移除后（drained pool：`cachedLpTotalSupply == 0` 且 `poolManager.getLiquidity() == 0`），三种路径行为如下：
  - **非零 quote 与公开 swap**：两者都因缺少活跃流动性拒绝。quote 不应用 `BeforeSwapDelta`、不移动资金，但仍必须在返回报价前完成同一可执行性检查；执行路径也不得在 v4 返回零 delta 后继续收取费用。
  - **preorder settlement**：`effectiveSupply == 0`（drained 池，无 LP 可接收 fee 分配）时 fail-closed。具体 selector 随 lpFee 是否非零分两种：当 `lpFeeInputAmount > 0`（常规输入）时入口 revert `NoActiveLiquidityShares`；当 gross 输入极小使 `feeOnAmount(gross, 65)` 下取整为 0 时，`NoActiveLiquidityShares` 检查被跳过，但因零流动性 swap 返回 delta=0，函数末尾的 `actualInputAmount != netInputAmount` 守卫 revert `ExactInputPartialFill`——同样 fail-closed，且该 dust 区间下 protocol fee（需 `gross >= 286`）亦为 0，无任何费用收取代入。
- LP fee 可领额度 view：`MemeverseUniswapHookLens::claimableFees(hook, key, owner)` 返回已记录 `pendingFee0/1` 加上尚未 snapshot 的增量（LP 余额 × (`feePerShare` − offset)，Q128 向下取整、保守不超领；零 owner 或未建池返回 0，零 LP 余额只返回已记录 pending）；Router 的 `previewClaimableFees(...)` 经该 Lens view 实现。
- LP fee 的收取与 claim 遵循 CEI：fee take 前先经 `_accrueLpFee` 入账（`MemeverseSwapFeeBase::_accrueLpFee` 纯记账、不转账）；`claimFeesCore` 执行链为快照结晶（经 `SwapFacet::updateUserSnapshotLogic`）→ 清零 pending → `CurrencySettler.transferWithGuard` 转账 → `FeesClaimed`。

普通动态 Swap 的零金额报价可保留兼容行为：它跳过 raw limit、流动性、容量与曲线检查，但只返回费率预览，不代表 PoolManager 的零金额执行可通过。该跳过清单不涵盖公开 swap 保护门的入口分流：保护窗口内 Lens/Router 路径的零金额报价仍回退 `PublicSwapDisabled`，hook bridge 直调则跳过保护门（分流语义见 §3.2）。

## 6. 运维配置边界

- Hook owner 可改：
 - `treasury`
 - protocol fee 币种支持
 - `defaultLaunchFeeConfig`
 - 以上为非穷举子集；Hook owner 完整 onlyOwner setter 清单（共 6 项，含 `setPoolInitializer` / `setLpTokenImplementation` / `setFacet`；`setReferrerRebateBps` 已随旧返佣机制删除，见 [referral/README.md §20](../referral/README.md#20-旧推荐机制删除清单)）以 [docs/spec/access-control.md](../access-control.md#3-边界矩阵源码锚点) §3 边界矩阵 MemeverseUniswapHookUpgradeable 行为唯一来源。
- Launcher owner 配置 router / hook 时的 set-time 三重校验与 launcher 侧 `memeverseUniswapHook` write-once 约束见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04（权限视角见 [docs/spec/access-control.md](../access-control.md#5-与当前规则文档的对齐) §5）。
- `launcher` 由 hook `initialize` 一次性固化（initializer write-once），不可 retarget，不视为额外越权模型。
- Router 的 `hook/permit2` 为构造不可变参数。
- 建池可用性依赖 router/hook/launcher 五个配置指针同时一致（含 INV-04 三重校验），`Genesis -> Locked` launch-time preflight 复核与完整约束见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04。
- Launcher pause 不会直接阻断 `changeStage(...)` 驱动的建池，因为 `changeStage(...)` 不是 `whenNotPaused`；但 Router/Hook 指针不一致或 `poolInitializer` 漂移会阻断新池创建（`launcher` binding 由 initialize 固化，运行时不可偏离）。



## 7. 已知缺口与外部依赖

- Router 不发业务事件，索引主要依赖 Hook 事件与 token transfer。
- PoolManager 实例地址、Factory/部署策略属于部署环境，不在仓库固定。`[未知]`
