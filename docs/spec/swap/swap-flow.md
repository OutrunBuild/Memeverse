# Memeverse Swap 流程图

本文档聚焦当前 `swap`、`preorder settlement` 与 LP 主路径的执行与资金流，不展开治理、部署与链下流程。
其中资金准备既可来自常规 approve 路径，也可来自 `*WithPermit2(...)`。

相关实现主要位于：

- `src/swap/MemeverseSwapRouter.sol`
- `src/swap/MemeverseUniswapHookUpgradeable.sol`
- `src/swap/SwapFacet.sol` / `src/swap/DynamicFeeFacet.sol` / `src/swap/SettlementFacet.sol`（diamond facet，经 Router entry `delegatecall` 分发，共享 hook storage；详见 §1.1 / §3）

---

## 1. 总体交易执行流

Router 调用 PoolManager、PoolManager 回调 Hook 的入口顺序，以及图中普通动态 Swap 的一次选费与最终用户 delta 结算，均为当前实现事实。图中选费入口的静态模式分支（见 §1.1 池费率模式门）已随实现落地，同为当前实现。

### 1.0 Smart EOA transient session 交易流

```mermaid
sequenceDiagram
    participant A as 合约账户 A
    participant H as Hook
    participant R as 任意单一经济账户 Router
    participant PM as PoolManager

    A->>H: beginAccountSession()
    H->>H: principal = msg.sender (A)
    A->>R: swap / swapWithPermit2
    R->>PM: swap
    PM->>H: beforeSwap / afterSwap
    H->>H: 只读取 active session principal A
    A->>H: endAccountSession()
```

- `begin -> Router -> end` 必须由 `A` 在同一不可捕获、全成全败的执行 frame 内完成；Hook callback 只使用 session context 的 principal。
- 普通未升级 EOA、外部 `BatchExecutor` 与多用户 batch Router 不在支持范围内。

```mermaid
flowchart TD
    A[用户调用 Router.swap / swapWithPermit2] --> B[Router 基础校验]
    B --> B1{currency0 或 currency1 是否为 address(0)?}
    B1 -- 是 --> BX[revert NativeCurrencyUnsupported]
    B1 -- 否 --> C[准备 ERC20 输入资金]
    C --> B2{recipient 是否为 address(0)?}
    B2 -- 是 --> BY[revert InvalidRecipient]
    B2 -- 否 --> D[调用 PoolManager.swap]
    D --> E[Hook.beforeSwap]
    E --> F{"poolDynamicFeeDisabled[poolId] 为 true?"}
    F -- "true（静态费率模式池）" --> F1["静态费率 = max(FEE_BASE_BPS, launchFeeBps(t))，跳过全部动态分量与动态状态读写"]
    F -- "false（动态费率模式池）" --> F2[按原始用户请求一次选择动态费]
    F1 --> G[PoolManager 完成 swap]
    F2 --> G[PoolManager 完成 swap]
    G --> H[Hook.afterSwap]
    H --> I[Router 做 minOut / maxIn 校验]
    I --> K[返回 BalanceDelta]
```

说明：

- 普通 swap 采用单路径结算，execute-or-revert（V10 定义见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#4-启动保护语义) §4）。
- swap 栈只支持 ERC20/ERC20 pair；native 拒绝规则与收费/币种边界见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3。
- 启动期保护通过 Hook 内的 `launch fee window` 费率逻辑体现。

### 1.1 普通动态 Swap 的费用与 delta 流

> **非规范流程摘要。** 精确的一次选费、四路径、raw `sqrtPriceLimitX96`、全范围容量、核心/最终用户 delta 与拒绝规则均以 [uniswap-v4.md §3.1–§3.2](uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) 为唯一 canonical；本节与其发生任何不一致时，以该 canonical 为准。

对流程读者而言，`beforeSwap` 在普通动态路径开始时准备本笔 swap 的费用与核心执行上下文；PoolManager 完成核心 swap 后将实际核心 delta 交给 `afterSwap` 进行后续结算；Hook 调整后的最终用户 delta 返回 Router，由 Router 完成用户侧预算检查并返回结果。固定 fee 与 preorder settlement 不复用此普通动态流程。

**池费率模式门**：`beforeSwap` 的选费入口（`DynamicFeeFacet.sol::prepareSwapFee`）首先读取建池时落盘的每池费率模式 `poolDynamicFeeDisabled[poolId]`。动态费率模式池（主池 `memecoin/uAsset`）按上图一次动态选费；静态费率模式池（三个辅助池 `POL/uAsset`、`PT/uAsset`、`PT/POL`）在入口短路，直接返回静态费率 `max(FEE_BASE_BPS, launchFeeBps(t))`，跳过全部动态分量（adverse per-address、volatility、short）与动态状态读写（volatility anchor 刷新、`addressBatchState` 累积、`updateAfterSwap` 写入）；`DynamicFeeFacet.sol::quote` 与执行同门收敛，保证 preview == 执行。模式由建池参数 `disableDynamicFee`（`MemeverseSwapRouter.sol::createPoolAndAddLiquidity`，launcher-only）一次定型：建池交易内经 `MemeverseUniswapHookUpgradeable.sol::authorizePoolInitialization` 携带授权、`SwapFacet.sol::beforeInitializeLogic` 落盘，无 setter、建池后不可变。

### 1.2 推荐返佣资金流（Referral）

`MemeverseReferralRegistryUpgradeable`（下称 Registry）承载绑定、档位、返佣账本与领取，hook 只做结算、返佣 custody、`payRebate` 与本地 cache；每一笔公开 swap 都经 `SwapFacet.sol::_decodeReferrer` 解码版本化 `hookData` 推荐信封（v1 为 `0x01 || bytes20(referrer)`，见 [referral/README.md §5.1](../referral/README.md#51-hookdata-的推荐人地址)）——有效时这一笔的推荐人就是该地址，无效时是调用者在该链绑定里的推荐人——绑定只在该链首次公开 swap 写入一次，返佣与折扣只从协议费出。规则正文（这一笔的推荐人、四路径结算资金流、返佣账本与 custody/claim）唯一 canonical 见 [referral/README.md §5、§9、§10](../referral/README.md#5-swap-的推荐人地址首笔与-hookdata)，本节只给调用顺序，与其不一致时以该 canonical 为准。

调用顺序（只写顺序；参与条件、金额规则与各步前置条件均见上文所链 canonical）：

- **首笔公开 swap**：hook 调 `Registry.onFirstSwap`（写 `firstTradeAt`；调用者尚未绑定时按 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的有效地址绑定）→ 同一笔再按下一条的规则决定是否调 `Registry.onReferredSwap(principal, referrerHint, currency, P)` → 结算（国库 take、返佣 custody take）。
- **后续 swap**（首笔在 `onFirstSwap` 之后走同一条规则）：这一笔有推荐人——cache 的 referrer 非零，或 cache 未绑定而这一笔 `hookData` 的地址有效——时调 `Registry.onReferredSwap(principal, referrerHint, currency, P)` → 结算（按这一笔的推荐人算，不写绑定）；cache 未绑定且地址无效时不调 `onReferredSwap`，协议费全额进国库。
- **领取**：推荐人调 `Registry.claimRebate` → Registry 清零 pending → `hook.payRebate` 从 custody 转账。

非规范提示：输入侧费用 take 在本笔用户输入 settle 进 PoolManager 之前执行，资金来自 PoolManager 该输入币的全局余额，因此单笔 swap 的费腿合计超过该余额时，交易在该 take 处整笔原子回滚；大额订单可拆单或待费衰减后重试，canonical 边界表述见 [uniswap-v4.md §3.3](uniswap-v4.md#33-当前实现收费币种与回调边界)。

### 1.3 PSM 储备卖出资金流（swapExactInToReserve）

`MemeverseSwapRouter.sol::swapExactInToReserve` 在一笔交易内完成 memecoin → uAsset 的内部 exact-input swap 与外部 PSM 赎回（uAsset → 储备 token）。入口语义、参数、方向推导与错误规则以 [swap-integration.md §3.4](swap-integration.md#34-psm-储备卖出入口-swapexactintoreserve) 为准，本节只给资金流。

```mermaid
sequenceDiagram
    participant U as Caller(msg.sender)
    participant R as Router(MemeverseSwapRouter)
    participant PM as PoolManager
    participant H as Hook
    participant P as PSM(外部合约)
    participant RC as Recipient

    U->>R: swapExactInToReserve(key, amountIn, minUAssetOut, psm, reserveToken, minReserveOut, recipient, deadline, hookData)
    R->>R: 前置校验：psm/recipient 非零、amountIn 非零
    R->>P: uAsset() / reserveToken() view 读（方向推导 + 储备币一致性校验）
    P-->>R: 返回 uAsset / reserveToken
    R->>U: _pullCurrency transferFrom 精确拉取 amountIn memecoin
    R->>R: swap 腿入口强制 deadline（beforeDeadline）与 hook 绑定（InvalidHook）：先拉后退，原子回滚，与普通 swap 路径一致
    R->>PM: 内部 _swap exact-input（memecoin→uAsset，sqrtPriceLimit 钉方向边界，recipient = Router）
    PM->>H: beforeSwap / afterSwap（普通动态费）
    R->>R: 以 Router uAsset balanceOf 前后差值度量 uAssetOut
    R->>R: uAssetOut >= minUAssetOut，否则回退
    R->>P: forceApprove(psm, uAssetOut)（按笔精确额度）
    R->>P: IPsmReserve(psm).redeem(recipient, uAssetOut)
    P->>RC: 交付 reserveOut 储备 token
    R->>R: reserveOut >= minReserveOut，否则回退
    R->>P: forceApprove(psm, 0)（下限通过后撤销残留额度）
    R-->>U: return reserveOut
```

说明：

- 该入口仅 exact-in，滑点保护只由 `minUAssetOut` 与 `minReserveOut` 两道下限承担。
- **原子回滚**：swap 腿或赎回腿任一失败——含 PSM 侧 stock cap 耗尽、PSM 储备不足、PSM 暂停、尘埃量级 `uAssetOut` 被 PSM 以 ZeroInput 拒绝——整笔交易原子回滚，caller 的 memecoin 余额不变。
- **入口级重入锁**：仅该入口带重入保护（Router 在 swap 腿后持有 uAsset，随后调用外部 PSM / 储备 token）；其余既有入口语义保持不变。
- session 契约与 hookData 语义与普通 swap 完全一致：session 契约见 [swap-integration.md §1.1](swap-integration.md#11-smart-eoa-transient-session-集成契约)，hookData（每一笔公开 swap 的推荐人地址）见 [swap-integration.md §3.1](swap-integration.md#31-router-交易入口)，此处不重述。

---

## 2. 启动期费率窗口

```mermaid
flowchart TD
    A[PoolInitialized] --> B[记录 poolLaunchTimestamp]
    B --> C{当前时间是否仍在 decayDurationSeconds 内?}
    C -- 是 --> D[动态模式池：launch fee floor 约束动态费结果<br/>静态模式池：launch fee 即唯一费率]
    C -- 否 --> E[动态模式池：回到正常动态费 / 最小费逻辑<br/>静态模式池：恒 max(FEE_BASE_BPS, 当前 minFeeBps)]
```

说明：

- 新池初始化后会记录 `poolLaunchTimestamp`。
- 在衰减窗口内，fee 从 `startFeeBps` 逐步下降到 `minFeeBps`。
- 动态费率模式池（主池）窗口结束后回到常规动态费与最小费逻辑。
- 静态费率模式池（三个辅助池，建池参数 `disableDynamicFee=true` 定型）把窗口内的 launch fee 作为唯一费率：`fee = max(launchFeeBps(t), FEE_BASE_BPS)`；窗口结束后恒为 `max(FEE_BASE_BPS, 当前 defaultLaunchFeeConfig.minFeeBps)`（默认配置下即 100 bps），全部动态分量关闭。

---

## 3. Preorder Settlement 显式通道

> typed unlock payload、raw discriminator 路由、typed returndata 与 v4 self-call callback skip 均已实现。

```mermaid
sequenceDiagram
    participant L as Launcher
    participant H as Hook (Router)
    participant SF as SettlementFacet
    participant PM as PoolManager

    L->>H: executePreorderSettlement(params)
    H->>H: 校验 msg.sender == launcher (Router 层 modifier)
    H->>SF: entry shell delegatecall executeSettlementLogic(params)
    SF->>SF: Phase 1 计算固定 1% fee, 收取 input 费用
    SF->>PM: unlock(abi.encode(Settlement, SettlementCallbackData))
    PM->>H: unlockCallback(data) (Router entry)
    H->>H: 读取 raw kind，仅接受 ModifyLiquidity / Settlement
    H->>SF: selector||rawData[32:] delegatecall settlementUnlockCallback
    SF->>PM: swap(..., hookData=bytes(""))
    Note over SF,PM: caller 是 hook，真实 v4 跳过 beforeSwap 与 afterSwap
    PM-->>SF: 返回 BalanceDelta
    SF->>SF: settle + take（含 output-side protocol fee）
    SF-->>H: 返回 typed SettlementResult ABI returndata
    H-->>PM: 原样返回 facet returndata
    PM-->>SF: 返回 unlock returndata
    SF->>SF: 一次解码 SettlementResult + Phase 3 _updateAfterSwap + output fee 对账
    SF-->>H: 返回 adjustedDelta
    H-->>L: 返回 adjustedDelta
```

说明：

- 这条路径不是普通用户路径。
- 启动结算直接进入 Hook Router，由 typed discriminator 路由到 SettlementFacet；不经过 `MemeverseSwapRouter` 普通 swap 通道。
- Settlement logic 经 Router entry `delegatecall` SettlementFacet 执行。unlock payload 直接使用 `abi.encode(UnlockCallbackKind.Settlement, SettlementCallbackData)`；Router 只对当前支持的 raw discriminator 分支，未知值回退 `InvalidUnlockCallbackKind(rawKind)`。因 `SettlementCallbackData` 当前全静态，kind 校验后用 `bytes.concat(settlementUnlockCallback.selector, rawData[32:])` 前缀转发到 facet（跳过 memory decode + 二次 encode）。typed facet returndata 由 Router 原样返回，外层 settlement logic 只解码一次。若 `SettlementCallbackData` 未来引入动态字段，须回到 `abi.encodeCall`。
- settlement swap 是 hook self-call，真实 v4 同时跳过 `beforeSwap` / `afterSwap`；不需要 settlement transient routing flag。回调型 token 发起的**跨池**外部重入 swap 不是 hook self-call，仍执行普通 callbacks 并走 public fee 正常收费；**同池**生命周期重入（公开 swap 路径下由 outer `beforeSwapLogic` 持有该池 per-pool transient lock，回调内再次进入同池 `beforeSwapLogic` 触发 `SwapLifecycleReentrant`）被阻断，防止 callback token 在 outer 报价固定后推进动态费 state 造成费率失真；settlement self-call 因 v4 跳过 `beforeSwap`/`afterSwap` 不进这两个函数的 acquire/release 路径，故 settlement 路径下改由 `SettlementFacet.executeSettlementLogic` 在 Phase 1 `transferFrom` 前 acquire、Phase 3 `_updateAfterSwap` 后的函数末尾 release 同一 per-pool lock，覆盖 callback token 在 transferFrom 窗口（Phase 1/2，pre-unlock）与 settle/take transfer 期间对同池发起的 reentrant swap（见 [docs/spec/invariants.md](../invariants.md#inv-04a-预购结算-swap-路径完整性保障) INV-04A）。需注意在 no-session settlement 路径上该重入 swap 进入 `beforeSwapLogic` 后先命中 INV-23 session 门（`activePrincipal() == address(0)` 即回退 `AccountSessionNotActive`，早于 `_revertIfPublicSwapBlocked` 与 `acquireSwapLifecycleLock`），故前述 `SwapLifecycleReentrant` 选择子仅在「重入 swap 发生时 session 已 active」的公开 swap 路径下成立，settlement 无 session 路径由该 session 门更早阻断（只是选择子更早、不同）。
- 该路径使用固定总费（数值定义见 [docs/spec/verse/accounting.md §7.4](../verse/accounting.md#74-preorder-settlement-的固定费率)）；caller 约束见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04。不复用普通动态费结果。
- **资金与 approve 路径**：Preorder 结算路径无常驻授权——结算前对 Hook 授予精确 `totalFunds` 的 uAsset 额度、结算后撤销为零（`MemeverseLiquidityImpl.sol::_settlePreorder`）。Hook 作为 `transferFrom` 的 spender，拉取 protocol fee 到 treasury，并把 netInput 与 LP fee 合并一次 `transferFrom` 拉到 hook proxy custody（同源同收款人，省一次 ERC20 transferFrom）；SettlementFacet 用 hook proxy 余额直接 `transfer` 给 PoolManager，不需要任何 approve。详见 [docs/spec/swap/swap-integration.md §5.1](swap-integration.md#51-资金流与-approve-路径)。

---

## 4. Permit2 并行资金流

```mermaid
flowchart TD
    A[用户调用 swapWithPermit2 / addLiquidityWithPermit2 / removeLiquidityWithPermit2] --> B[Router 校验 Permit2 payload]
    B --> C[Permit2 将 ERC20 拉到 Router]
    C --> D[进入普通 Router 执行逻辑]
    D --> E[swap / addLiquidity / removeLiquidity]
```

说明：

- Permit2 只改变 ERC20 资金准备方式；Permit2 入口语义见 [docs/spec/swap/permit2.md](permit2.md)。
- 一旦资金到达 Router，后续业务语义与普通入口完全一致。
- native 拒绝见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3。

---

## 5. Add Liquidity 主路径

```mermaid
sequenceDiagram
    participant U as 用户
    participant R as Router
    participant H as Hook

    U->>R: addLiquidity(...)
    R->>R: 校验 deadline / minAmount / pair 为 ERC20/ERC20
    R->>R: 准备 ERC20 输入资金
    R->>R: 要求目标 pool 已预先完成初始化
    R->>H: addLiquidityCore(...)
    H->>H: 计算 full-range liquidity
    H->>H: mint LP token
    H-->>R: 返回 liquidity 与 delta
    R-->>U: 返回 liquidity
```

说明：

- `addLiquidity(...)` / `addLiquidityCore(...)` 不负责初始化 pool，调用前目标 pool 必须已经存在且已初始化。
- 初始建池路径为 `Launcher -> Router.createPoolAndAddLiquidity(...)`。
- bootstrap 由 `Launcher` 先给出 desired budgets，再由 Router 执行 `createPoolAndAddLiquidity(...)`；对外记账真源是实际执行后的 actual spend / actual liquidity。

### 5.1 Bootstrap Execution

- 集成契约：Router 从 Launcher 提交的 desired budgets 执行 `createPoolAndAddLiquidity(...)`，并把 actual spend / actual liquidity 返回给 Launcher 做后续 accounting（bootstrap 不返回 preview-equality 结果）。
- 四池 bootstrap 的记账语义、`memecoin/uAsset` 主池 PT backing ratio 口径、auxiliary underspend 处置、unused bootstrap `uAsset` / `memecoin` 处置见 [docs/spec/verse/accounting.md](../verse/accounting.md#32-四池部署) §3.2 与 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04；PT backing ratio 的记录与 split 操作语义 home 在 [docs/spec/polend/pt-yt-splitter.md §1](../polend/pt-yt-splitter.md#1-pt--yt-生命周期)，不变量锚点见 [docs/spec/invariants.md](../invariants.md#inv-14-polendupgradeable-pt-raw-与-uasset-backing-必须分离) INV-14 / INV-19；unused bootstrap `uAsset` 进入的 settlement dust reserve 结构与处置 home 在 [docs/spec/polend/core.md §6.7](../polend/core.md#67-settlement-dust-reserve)，该 reserve 与杠杆侧 PT fee 预兑付的关联见 [docs/spec/polend/settlement-and-fees.md §5](../polend/settlement-and-fees.md#5-pt-fee-预兑付与分发)。

---

## 6. Remove Liquidity 与 Claim Fee 主路径

```mermaid
flowchart TD
    A[用户调用 removeLiquidity / removeLiquidityWithPermit2] --> B[Router 校验 deadline 与最小输出]
    B --> C[Router 准备 LP token]
    C --> D[Hook.removeLiquidityCore]
    D --> E[销毁 LP 并返回底层资产]
    E --> F[Router 校验 recipient 非零并把资产发给 recipient]

    G[fee owner 调用 Hook.claimFeesCore] --> H[Hook 由 msg.sender 推导 owner]
    H --> I[Hook 结算 pending fees]
    I --> J[校验 recipient 非零后把 fee 发给 recipient]
```

说明：

- 上图中两条路径的 `recipient` 非零 fail-close 规则（V7）见 [docs/spec/invariants.md](../invariants.md#inv-07-关键业务动作受阶段机约束) INV-07，不在本文档重述。

---

## 7. 超简版摘要

```mermaid
flowchart TD
    A[普通 swap] --> B[Router 校验]
    B --> C{存在 EWVWAP 历史且交易回归 EWVWAP?}
    C -- 是 --> C1[跳过全部动态费组件<br/>effectiveFee = max(baseFee, launchFee)]
    C -- 否 --> C2[Hook 动态费<br/>adverse per-address + vol per-pool + short per-pool<br/>取 max(dynamicFee, launchFee)]
    C1 --> D[成功则返回 delta，失败则回退]
    C2 --> D

    E[preorder settlement] --> F[Launcher 调 Hook.executePreorderSettlement]
    F --> G[Hook 校验 launcher 绑定]
    G --> H[SettlementFacet delegatecall 执行：收取 input 费用 + unlock/swap/take]
    H --> I[固定 1% 结算]
```

一句话概括：

- 普通 swap：execute-or-revert，启动期靠费率衰减保护
- 静态费率模式池（三个辅助池）不经 EWVWAP 判定：fee = max(baseFee, launchFee)。
- 特殊启动结算：显式 `Launcher -> Hook -> SettlementFacet`（Router entry `delegatecall`），固定费率（数值见 [docs/spec/verse/accounting.md §7.4](../verse/accounting.md#74-preorder-settlement-的固定费率)）

---

## 8. YT Flash Swap 资金流

YT Flash Swap 由独立的 `MemeverseYTFlashSwapRouter` 承载，与 `MemeverseSwapRouter` 相互独立。它复用同一 PT/POL v4 池与 Hook 费率/account-session，但不复用普通 Router 的 Permit2/quote/退款分支。完整 canonical 以 [yt-flash-swap.md](yt-flash-swap.md) 为准；本节给出两条路径的资金流摘要。PT/POL 池不参与返佣/折扣，首笔 PT/POL flash swap 仍照常写 `firstTradeAt`（见 [referral/README.md §5.4](../referral/README.md#54-这一笔的推荐人与结算路径)）。

**核心约束**：真实 `BalanceDelta` 是唯一结算依据，不预拉 `maxPOLIn`，无退款分支；`FlashDeltaMismatch` 只校验真实 delta 的币种/符号/完整成交结构，绝不比较历史 quote。

### 8.1 买入：POL → 精确 YT（一次普通 exact-input PT→POL swap）

设 \(y=exactYTOut\)。底层是普通 exact-input `y PT -> R_actual POL`，真实 delta 必须恰好 `PT=-y, POL=+R_actual`，再 split 补 PT 债务。

```mermaid
sequenceDiagram
    participant U as Payer(msg.sender)
    participant R as YTFlashSwapRouter
    participant PM as PoolManager
    participant H as Hook
    participant S as POLSplitterUpgradeable
    participant RC as Recipient

    U->>R: swapPOLForExactYT(verseId, y, maxPOLIn, ...)
    R->>R: 前置：deadline/int128/recipient + activePrincipal==msg.sender + canonical dependency
    R->>PM: unlock(contextHash)
    PM->>R: unlockCallback
    R->>PM: swap(y PT -> POL, exact-input)
    PM->>H: beforeSwap/afterSwap（普通费率/account-session）
    Note over R,PM: 校验真实 delta: PT=-y, POL=+R_actual（否则 FlashDeltaMismatch）
    R->>R: 验证 0<R_actual<y, actualPOLIn=y-R_actual<=maxPOLIn
    R->>PM: take R_actual POL（清正 POL delta）
    R->>U: transferFrom actualPOLIn POL（只拉实际成本）
    Note over R: Router 本次 POL 增量 = R_actual+actualPOLIn = y
    R->>S: approve(y) + split(y)
    R->>R: 校验 Router->Splitter POL allowance == 0
    Note over S: 产出 y PT + y YT
    R->>PM: settle y PT（清 -y PT delta）
    R->>RC: transfer y YT
    PM-->>R: unlock 返回 + decode actualPOLIn
    R->>R: post: contextHash 清零 + PT/YT/POL baseline 精确恢复
    R-->>U: emit YTFlashSwapPOLForYT + return polInUsed
```

要点（只拉 `actualPOLIn`、`R_actual` 边界 fail-closed、split 后 allowance 归零、费率只收一次）唯一权威见 [yt-flash-swap.md §8](yt-flash-swap.md#8-pol--精确-yt一次普通-swap-的资金流) 与 [INV-24](../invariants.md#inv-24-yt-flash-swap-结算不变量)。

### 8.2 卖出：精确 YT → POL（一次普通 exact-output POL→PT swap + flash merge）

设 \(y=exactYTIn\)。底层是普通 exact-output `Q_actual POL -> y PT`，真实 delta 必须恰好 `PT=+y, POL=-Q_actual`，再 merge 消掉 PT 并结清 POL 债务。

```mermaid
sequenceDiagram
    participant U as Payer(msg.sender)
    participant R as YTFlashSwapRouter
    participant PM as PoolManager
    participant H as Hook
    participant S as POLSplitterUpgradeable
    participant RC as Recipient

    U->>R: swapExactYTForPOL(verseId, y, minPOLOut, ...)
    R->>R: 前置：deadline/int128/recipient + activePrincipal==msg.sender + canonical dependency
    R->>PM: unlock(contextHash)
    PM->>R: unlockCallback
    R->>PM: swap(POL -> y PT, exact-output)
    PM->>H: beforeSwap/afterSwap（普通费率/account-session）
    Note over R,PM: 校验真实 delta: PT=+y, POL=-Q_actual（否则 FlashDeltaMismatch）
    R->>R: 验证 0<Q_actual<y, polOut=y-Q_actual>=minPOLOut（否则在 take/pull/merge 前回滚）
    R->>PM: take y PT（清正 PT delta）
    R->>U: transferFrom y YT
    Note over R,S: POLSplitterUpgradeable.merge 直接 burn Router 持有的 PT/YT，不走 ERC20 approval/transferFrom
    R->>S: merge(y)（产出 y POL）
    R->>PM: settle Q_actual POL（清 -Q_actual POL delta）
    R->>RC: transfer polOut POL
    PM-->>R: unlock 返回 + decode polOut
    R->>R: post: contextHash 清零 + PT/YT/POL baseline 精确恢复
    R-->>U: emit YTFlashSwapYTForPOL + return polOut
```

要点（`Q_actual` 边界回滚、`polOut < minPOLOut` 在资金动作前回滚、merge 不经 approval、费率只收一次）唯一权威见 [yt-flash-swap.md §9](yt-flash-swap.md#9-精确-yt--pol一次普通-swap-的-flash-merge-资金流) 与 [INV-24](../invariants.md#inv-24-yt-flash-swap-结算不变量)。
