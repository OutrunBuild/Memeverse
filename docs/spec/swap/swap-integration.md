# Memeverse Swap 集成说明

本文档面向前端、路由层、SDK 与第三方集成方，说明如何使用：

- `MemeverseSwapRouter`
- `MemeverseSwapRouter.quoteSwap(...)`
- `MemeverseSwapRouter` 的可选 Permit2 入口

完成 Memeverse 池子的报价、下单与 LP 管理。

fee claim 需要单独区分两类能力：

- `MemeverseSwapRouter.previewClaimableFees(...)`：只读预览 helper，仅返回 claimable fee 估算值
- `MemeverseUniswapHookUpgradeable.claimFeesCore(...)`：可执行 self-claim 的 Hook Core 入口

当前推荐的分层是：

- `MemeverseSwapRouter`：公开 Periphery / 普通交易与流动性统一入口
- `MemeverseUniswapHookUpgradeable`：Core 引擎 / 低层 API / 可执行 fee claim
- 启动期建池与首笔流动性：收敛到 `MemeverseSwapRouter.createPoolAndAddLiquidity(...)`

推荐理解为：

- **普通集成方 / 链上 SDK：只认 `MemeverseSwapRouter`**
- **fee claim 执行路径：直接认 `MemeverseUniswapHookUpgradeable.claimFeesCore(...)`**
- **高级集成方 / 自定义 Router：可直接接 `MemeverseUniswapHookUpgradeable` 的 Core API**

另外还有一个重要运维约束：

- `treasury` 必须是**被动收款地址**
- swap 栈的 protocol fee settlement currency 只允许 ERC20
- `treasury` 的 `receive()` / `fallback()` 不得继续触发 swap、加减流动性或其他重入式链上交易逻辑

---

## 1. 总体架构

当前推荐的交易入口不是直接调用 `PoolManager.swap`，而是调用：

- `MemeverseSwapRouter.swap(...)`

同样，当前推荐的 LP 入口也不是直接调用 Hook Core，而是调用：

- `MemeverseSwapRouter.addLiquidity(...)`
- `MemeverseSwapRouter.removeLiquidity(...)`
- `MemeverseSwapRouter.createPoolAndAddLiquidity(...)`（仅 Launcher 可调用的 bootstrap 入口）
- 可选：对应 `*WithPermit2(...)` 入口

原因：

1. Router 统一处理 `deadline`、`amountOutMinimum`、`amountInMaximum`
2. Router 对 swap 栈执行 fail-close 输入约束（native 拒绝、收费/币种边界 V4）见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3
3. Router 提供 pair 级 helper，如 `lpToken(...)`、`quoteAmountsForLiquidity(...)`
4. Router 对普通用户路由保持公开 surface；`createPoolAndAddLiquidity(...)` 明确划为仅 `Launcher` 可调用的启动期建池/首笔流动性入口，普通集成方无需感知专用 bootstrap / settlement 接线

当前普通 swap 语义是：

- 所有 swap 都是 execute-or-revert（V10 定义见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#4-启动保护语义) §4）
- 公开交易入口集中在 Router

如果需要直接接入 Hook，应把它理解为：

- `MemeverseSwapRouter` = **Recommended Public Entry Points**
- `MemeverseUniswapHookUpgradeable` 的 Core 接口 = **Low-level Core APIs**

### 1.1 Smart EOA transient session 集成契约

- 合约账户或其 SDK 必须自行编排 `A.beginAccountSession() -> 单一经济账户 Router -> A.endAccountSession()`；Hook 只从 active session context 取得 principal。
- 第三方 Router（包括 Universal Router）无需改造、无需携带 trader，也不进入 Router allowlist 或 trust boundary。多跳可在这一次经济账户 Router 调用中完成；同一外层的多用户 batch 不受支持。
- `quoteSwap(...)` 仍是无 session 的只读预览；其显式 `trader` 只作为 preview 输入，不认证或提供执行 principal。

---

## 2. 当前收费语义与目标普通动态规则

### 2.1 LP fee

- `LP fee` 永远在 **输入币** 上收取
- 不会因为协议收费币配置变化而改变结算币种

### 2.2 Protocol fee

- Protocol fee 币种选择规则（V4：输入侧优先、支持列表、两侧均未注册时落输入侧不回退）见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3。
- 协议费代币（`supportedProtocolFeeCurrencies`）只控制收费腿、**不门控是否收费**（规则见上一行 §3）；注册的代币应是标准 ERC20；`treasury` 必须是被动收款方，不在收款期间发起协议操作。
- 推荐返佣（referral rebate）切流：普通 swap 这一笔有推荐人（`hookData` 带有效地址，或调用者已绑定）时，hook 向 `MemeverseReferralRegistryUpgradeable`（下称 Registry）取返佣额与折扣额，`toTreasury = protocolFee - rebate - discount`；折扣体现为协议费少收 `discount`（下单时指定的一侧不变、另一侧改善：exact-in 输出增加，exact-out 少付输入），返佣进 hook custody 与 Registry 账本，推荐人经 Registry `claimRebate` 领取。规则唯一 canonical 见 [referral/README.md §8–§10](../referral/README.md#8-分账折扣与期限)。旧机制（全局 `referrerRebateBps` 比率切返佣、无绑定无折扣）已删除，清单见 [referral/README.md §20](../referral/README.md#20-旧推荐机制删除清单)。
- `ProtocolFeeCollected.amount`（on hook）始终是 treasury 实收；对账式为 `ProtocolFeeCollected.amount + ReferralRebateAccrued.amount + RefereeDiscountApplied.amount = protocolFee`（后两者为 Registry 事件），索引器统计 protocol 总收入按该式求和，不要仅凭「是否带 referrer」推断国库金额。

### 2.3 两者是分开结算的

正确理解是：

- `LP fee`：输入侧
- `Protocol fee`：池中存在协议费代币时收该代币（输入侧优先），否则收输入侧（普通池，不回退）；这一笔有推荐人（`hookData` 带有效地址，或调用者已绑定）时切返佣到 hook custody 并给交易者折扣（见 [referral/README.md](../referral/README.md)）

### 2.3.1 普通动态 Swap 的结算导览

> **非规范集成摘要。** 精确的一次选费、四路径、raw `sqrtPriceLimitX96`、全范围容量、核心/最终用户 delta 与拒绝规则均以 [uniswap-v4.md §3.1–§3.2](uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) 为唯一 canonical；本节与其发生任何不一致时，以该 canonical 为准。

集成方应通过 Router 提交普通 swap，并将 Router 返回的最终用户结果用于自身的展示与后续处理；PoolManager 与 Hook 的核心执行和费用结算属于底层实现流程。需要预估普通动态 swap 时，使用 `quoteSwap(...)`，并以 canonical 中定义的相同完整上下文解释其成功或拒绝结果。大额订单提示——极端高费态下（owner 配置的高 launch fee，或同一交易者短窗口内连续大额逆向 swap 自致累积），单笔大额 swap 可能因 PoolManager 输入币余额不足以覆盖费用 take 而整笔回滚，quote 无法预测该回退（报价只读）；可拆单或待费衰减后重试，canonical 见 [uniswap-v4.md §3.3](uniswap-v4.md#33-当前实现收费币种与回调边界)。

### 2.4 启动期收费语义

当前启动期保护语义是：

- 普通路径：`launch fee window` 费率衰减；费率计算按建池时定型的池费率模式分流——动态费率模式池（主池）为动态费叠加 launch floor，静态费率模式池（三个辅助池，建池参数 `disableDynamicFee=true`）费率恒为 `max(launchFeeBps(t), FEE_BASE_BPS)`，动态分量关闭
- 特殊路径：`MemeverseLauncherUpgradeable -> MemeverseUniswapHookUpgradeable.executePreorderSettlement(...)` 固定费率（数值定义见 [docs/spec/verse/accounting.md §7.4](../verse/accounting.md#74-preorder-settlement-的固定费率)）

---

## 3. 关键接口

### 3.1 Router 交易入口

```solidity
function swap(
    PoolKey calldata key,
    SwapParams calldata params,
    address recipient,
    uint256 deadline,
    uint256 amountOutMinimum,
    uint256 amountInMaximum,
    bytes calldata hookData
) external returns (BalanceDelta delta);
```

参数含义：

- `key`：池子 key（`currency0` / `currency1` 的 ERC20-only 与 native 拒绝规则见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3）
- `params`：Uniswap v4 swap 参数
- `recipient`：最终接收输出币的地址；为零地址时 `MemeverseSwapRouter.sol::_swap` 入口回退 `InvalidRecipient(recipient)`（recipient 非零规则见 [docs/spec/invariants.md](../invariants.md#inv-07-关键业务动作受阶段机约束) INV-07）
- `deadline`：过期时间
- `amountOutMinimum`：
  - exact-input 时用于最小输出保护
  - exact-output 时通常可传 `0`
- `amountInMaximum`：
  - exact-input 时可传 `0`
  - exact-output 时必须传
  - 输入预拉-退款语义：Router 在进入任何池交互之前先从 caller 全额预拉输入币（`MemeverseSwapRouter.sol::_pullCurrency`，`transferFrom`），swap 结算后按实际输入把未用差额退还 caller（`MemeverseSwapRouter.sol::_refundUnusedInput`）。预拉口径 exact-output 为 `amountInMaximum`、exact-input 为 `|amountSpecified|`；exact-input 被价格上限提前截断致实际输入小于预拉时同样退差额。因此 ERC20 allowance 与 Permit2 拉资额度必须按预拉口径准备，而不是按报价实际输入定额授权——按 `quoteSwap` 估得的输入定额授权、而 `amountInMaximum` 高于该估值（正常滑点余量配置）时，exact-output 预拉 `amountInMaximum` 的 `transferFrom` 会因 allowance 不足确定性失败
- `hookData`：采用版本化可扩展信封由 `SwapFacet.sol::_decodeReferrer` 解码——无推荐人传空 `bytes("")`，携带推荐人须用 `abi.encodePacked(uint8(1), referrer)`（长度 `>= 21`，尾随字节保留忽略；禁止使用 `abi.encode(referrer)`，首字节 `0x00` 或 `0x01` 且不足 21 字节将回滚 `InvalidHookData()`，其它非零非 `0x01` 首字节视为非推荐载荷返回 `address(0)`），完整规则与按笔归因/首笔绑定语义见 [referral/README.md §5](../referral/README.md#5-swap-的推荐人地址首笔与-hookdata)。preorder settlement 使用 `Launcher -> Hook.executePreorderSettlement(...) -> SettlementFacet` 的 typed Router 路径，不经过公开 swap `hookData`，也不写 `firstTradeAt`、不参与返佣与折扣。

返回值含义：

- `delta`：最终 swap delta

返回值聚焦最终 `delta` 结算结果。

---

### 3.2 Router 报价入口

```solidity
function quoteSwap(PoolKey calldata key, SwapParams calldata params, address trader)
    external
    view
    returns (SwapQuote memory quote);
```

`quoteSwap` 是公开的只读入口，前端、SDK、链上 Router 与聚合器可按普通 `view` 函数直接调用，无需手动构造 `staticcall`。Lens 会在内部以 `STATICCALL` 进入 non-view Hook bridge，再由 Hook 路由到报价 facet；函数 selector 不变；`SwapQuote` 返回结构与 `estimatedProtocolFeeAmount` 口径见 §4 与 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)。

上述公开入口、Lens 的 `STATICCALL` bridge 与 ABI 结构是当前实现事实。

Router `quoteSwap` 不带推荐人地址，是「不传地址的那笔交易」的报价，只对不带地址的执行成立；它对带地址的执行不是保守报价——执行按所传地址的档位与折扣设置结算，该地址的有效折扣更低时，报价承诺的金额优于成交。传了推荐人地址的集成方必须用 Lens 的 `quoteSwapWithReferrer` 报同一个地址，对每一种用户状态都成立；`SwapQuote` 尾部有两个推荐字段（见 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)）。

**`trader` 参数契约**：`quoteSwap` 的 `trader` 是无 session 的只读 preview 输入——合约侧不对其做认证，也不提供执行 principal（与 §1.1 一致）。但**为使报价费率与实际执行一致，`trader` 必须等于即将执行该 swap 的 session principal**。原因：动态费率的地址批累积 `addressBatchState[trader][poolId]`（`MemeverseUniswapHookStorage` 命名空间）由 `DynamicFeeFacet.sol::quote` → `DynamicFeeMath.sol::selectDynamicFee` 读入 `effectivePifPpm`，经 Michaelis-Menten 饱和 + dff 缩放进最终 `feeBps`，以 `trader` 为 key；执行路径以 `activePrincipal()` 为 key（见 `SwapFacet.sol::beforeSwapLogic`）。若 `trader != 执行 principal`（例如用一个全新地址报价、另一地址执行 swap），报价不含执行者的批累积，**返回费率会低于实际执行费率**，据此设的 `amountOutMinimum` / `amountInMaximum` 滑点保护可能不足。`feeBps` 与 amount 估算仅在与执行同一 principal 时保证一致。本段约束仅适用于动态费率模式池（主池 `memecoin/uAsset`）；静态费率模式池（三个辅助池，建池 `disableDynamicFee=true` 定型）的费率与 `trader` 无关，principal 一致性对费率无影响。

以下仅为面向集成方的非规范报价 API 导览：通常直接调用 `quoteSwap(...)` 获取报价；需要通过 Lens 接入时使用其 `STATICCALL` bridge。非零报价精确的一次选费、四路径、raw limit、容量、可执行性、报价一致性、只读和零金额边界，均以 [uniswap-v4.md §3.1–§3.2](uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) 为唯一 canonical。

当前推荐把 Router 视为普通用户路由的统一公开入口；公开入口包含可执行用户路由与只读 helper：

- `quoteSwap(...)`
- `previewClaimableFees(...)`
- `getHookPoolKey(...)`
- `lpToken(...)`
- `quoteAmountsForLiquidity(...)`
- `quoteExactAmountsForLiquidity(...)`
- `swap(...)`
- `swapWithPermit2(...)`
- `swapExactInToReserve(...)`（单笔 exact-in 卖出至 PSM 储备 token 的组合入口，见 §3.4）
- `addLiquidity(...)`
- `addLiquidityDetailed(...)`：同 `addLiquidity(...)` 路径，额外返回实际结算的两侧 token spend `(amount0Used, amount1Used)`（caller 参数序，受 `amount*Desired` 上限约束）；通用公开入口中唯一返回 minted liquidity 与 actual spend 的加流动性入口，Launcher POL token 铸造路径调用此入口（见 `MemeverseLiquidityImpl.sol::_mintPOLTokenWithAutoLiquidity` / `::_mintPOLTokenWithExactLiquidity`）
- `addLiquidityWithPermit2(...)`
- `removeLiquidity(...)`
- `removeLiquidityWithPermit2(...)`

add 流程输入侧同构：`addLiquidity(...)` 系列在加流动性前从 caller 全额预拉两侧 `amount*Desired` 预算，结算后把两侧未用部分退还 caller；ERC20 allowance 与 Permit2 批量拉资额度必须覆盖两侧 desired 预算，而不是按报价估得的实际花费定额授权。

启动期 bootstrap 单独入口：

- `createPoolAndAddLiquidity(...)`（launcher-only bootstrap）

`createPoolAndAddLiquidity(..., bool disableDynamicFee)` 的末位参数在建池交易内定型每池费率模式：`true` = 静态费率池（swap 费率恒为 `max(FEE_BASE_BPS, launchFeeBps(t))`，全部动态分量关闭），`false` = 动态费率池。模式经 `MemeverseUniswapHookUpgradeable.sol::authorizePoolInitialization` 携带、`SwapFacet.sol::beforeInitializeLogic` 落盘，无 setter、建池后不可变；`PoolInitialized` 事件以 `dynamicFeeDisabled` 参数回显。launcher bootstrap 为主池 `memecoin/uAsset` 传 `false`、为三个辅助池传 `true`。普通集成方不调用该入口（launcher-only），无需感知该参数。

其中 `previewClaimableFees(...)` 是只读 preview-only helper，用于查询当前可领取 fee 估算值，不执行任何结算。

当前 fee claim 执行入口是 `MemeverseUniswapHookUpgradeable.claimFeesCore(...)`。

- 调用方必须是 fee owner；owner 严格由 `msg.sender` 推导
- 参数中的 `recipient` 可指定实际收款地址
- 当前无 `owner` 显式参数
- 当前不支持 `nonce` / `deadline` / signature
- 当前不支持第三方 relayed claim，也不支持 EIP-712 signature-based fee claim

对只知道 token pair、不想感知 `PoolKey` / Hook 细节的集成方，当前只读 helper 可以这样理解：

- `lpToken(tokenA, tokenB)`：返回该 pair 对应的 Hook LP token 地址
- `quoteAmountsForLiquidity(tokenA, tokenB, liquidityDesired)`：按当前池价返回目标 LP liquidity 需要的两侧 token 数量；返回值带防低报取整补偿（锚定 `MemeverseSwapRouter.sol::quoteAmountsForLiquidity`）：以 `LiquidityAmounts.getAmountsForLiquidity` 的 floor 量为底，`liquidityDesired` 非零时按价格区间各 +1——`sqrtPriceX96 <= LiquidityQuote.sol::MIN_SQRT_PRICE_X96` 时 `amount0` +1，`LiquidityQuote.sol::MIN_SQRT_PRICE_X96 < sqrtPriceX96 < LiquidityQuote.sol::MAX_SQRT_PRICE_X96` 时两侧各 +1，`sqrtPriceX96 >= LiquidityQuote.sol::MAX_SQRT_PRICE_X96` 时 `amount1` +1，使报价不低报为达成 `liquidityDesired` 所需的 token 数量（conservative padding）。
- `quoteExactAmountsForLiquidity(...)`：面向已初始化池，使用当前 `slot0` 为目标 liquidity 报价。
- bootstrap 集成契约：Router 从 Launcher 提交的 desired budgets 执行，并把 actual execution / actual spend 返回给 Launcher 做 post-bootstrap accounting（集成真源不是 preview/equality）。
- bootstrap 记账语义、auxiliary underspend 处置、unused bootstrap `uAsset` / `memecoin` 处置见 [docs/spec/verse/accounting.md](../verse/accounting.md#32-四池部署) §3.2 与 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04；unused bootstrap `uAsset` 进入的 settlement dust reserve 结构与处置 home 在 [docs/spec/polend/core.md §6.7](../polend/core.md#67-settlement-dust-reserve)。

---

### 3.3 Permit2 入口要点

Permit2 入口是并行路径，不替代现有 approve 路径。集成时应注意：

- `permit2()` 可用于确认 Router 绑定的 Permit2 合约地址
- `swapWithPermit2(...)` / `addLiquidityWithPermit2(...)` / `removeLiquidityWithPermit2(...)` 只负责签名拉资
- 池创建仅走 `Launcher -> Router.createPoolAndAddLiquidity(...)`，Router 侧受 `onlyLauncher` 限制，不是 Permit2 路径
- Permit2 拉资后，deadline、slippage、Hook 语义与普通入口一致
- `removeLiquidity(...)` / `removeLiquidityWithPermit2(...)` 的最终 `recipient` 不能为 `address(0)`；共享 Router payout helper 会 fail-close（recipient 非零 V7 见 [docs/spec/invariants.md](../invariants.md#inv-07-关键业务动作受阶段机约束) INV-07）
- Permit2 只处理 ERC20；swap 栈不接受 native 资产，也不接受 `msg.value`（native 拒绝见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3；Permit2 入口语义见 [docs/spec/swap/permit2.md](permit2.md)）
- 签名里的 `spender` 必须是 Router 地址，`transferDetails.to` 必须是 Router

---

### 3.4 PSM 储备卖出入口 `swapExactInToReserve(...)`

`swapExactInToReserve(...)` 是 Router 的单笔交易组合卖出入口：先在池内做 memecoin → uAsset 的内部 exact-input swap，再把 uAsset 经外部 PSM（OutStake Peg Stability Module，外部合约，非仓内合约）赎回为其储备 token（如 USDC，以 `psm.reserveToken()` 为准）并交付 `recipient`。接口声明于 `src/swap/interfaces/IMemeverseSwapRouter.sol`，实现于 `src/swap/MemeverseSwapRouter.sol`。

```solidity
function swapExactInToReserve(
    PoolKey calldata key,
    uint256 amountIn,
    uint256 minUAssetOut,
    address psm,
    address reserveToken,
    uint256 minReserveOut,
    address recipient,
    uint256 deadline,
    bytes calldata hookData
) external returns (uint256 reserveOut);
```

参数含义：

- `key`：池子 key（`currency0` / `currency1` 的 ERC20-only 与 native 拒绝规则见 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3）
- `amountIn`：exact-in 卖出的 memecoin 数量
- `minUAssetOut`：swap 腿（memecoin→uAsset）的最小输出下限
- `psm`：外部 PSM 合约地址
- `reserveToken`：caller 声明的 PSM 储备 token
- `minReserveOut`：赎回腿（uAsset→储备 token）的最小输出下限
- `recipient`：最终接收储备 token 的地址
- `deadline`：过期时间
- `hookData`：语义与普通 swap 完全一致（按笔归因与首笔绑定，语义见 §3.1 `hookData` 条目，不在此重述）

返回值含义：

- `reserveOut`：赎回腿实际交付 `recipient` 的储备 token 数量

行为规则：

- **前置校验先于资金拉取**：`psm` 为零地址回退 `InvalidPsm(psm)`（新增自定义错误）；`recipient` 为零地址回退既有 `InvalidRecipient(recipient)`；`amountIn` 为 0 回退既有 `SwapAmountCannotBeZero`；PSM 绑定校验（`psm.uAsset()` / `psm.reserveToken()`，错误语义见方向推导条）同样在拉款前完成。`deadline` 与 hook 绑定（`InvalidHook`）则在 swap 腿入口强制——先拉后退、同一原子回滚面，时序与既有 `swap(...)` / `swapWithPermit2(...)` 一致。
- **仅 exact-in（硬产品规则）**：该入口只提供精确输入卖出，不存在也不提供任何 exact-out 变体。滑点保护只由 `minUAssetOut` 与 `minReserveOut` 两道下限承担；内部 `_swap` 的 `sqrtPriceLimitX96` 固定钉在该方向的边界（`TickMath.MIN_SQRT_PRICE + 1` / `TickMath.MAX_SQRT_PRICE - 1`，沿仓内内部 swap 约定），不作为用户可调的滑点参数。
- **方向推导**：PSM 的 `uAsset()` 必须等于池两侧币种之一——该侧即 swap 输出腿（uAsset），另一侧即 memecoin 输入腿；`zeroForOne` 由该推导得出（输入腿 = `zeroForOne ? key.currency0 : key.currency1`，输出腿取另一侧）。若 `psm.uAsset()` 与池两侧均不匹配，回退 `PsmUAssetMismatch(expected, actual)`（新增自定义错误；expected = 推导得到的池输出侧地址，actual = `psm.uAsset()` 返回值）。若 `psm.reserveToken()` 与 `reserveToken` 参数不一致，回退 `PsmReserveMismatch(expected, actual)`（新增自定义错误；expected = caller 传入的 `reserveToken`，actual = `psm.reserveToken()` 返回值）。
- **资金流与双重下限**：`MemeverseSwapRouter.sol::_pullCurrency` 从 msg.sender 精确拉取 `amountIn` → 内部 `_swap`（memecoin→uAsset，recipient = Router 自身）→ 以 swap 前后 Router 的 uAsset `balanceOf` 差值度量 `uAssetOut`（隔离 Router 既有 uAsset 尘埃余额；刻意不从 `BalanceDelta` 推导）→ 第一道下限 `uAssetOut >= minUAssetOut`，不足回退既有 `OutputAmountBelowMinimum` → `forceApprove(psm, uAssetOut)`（按笔精确额度）→ `IPsmReserve(psm).redeem(recipient, uAssetOut)` → 第二道下限 `reserveOut >= minReserveOut` 针对 PSM redeem 的返回值 `amountOut` 校验，不足回退 `ReserveOutBelowMinimum(actual, minimum)`（新增自定义错误）→ 下限通过后 `forceApprove(psm, 0)` 撤销任何残留 PSM 额度——按笔精确授权，调用结束后不留下常驻额度 → 返回 `reserveOut`；该下限的可信度上限即 caller 所选 PSM 本身，选择 `psm` 地址是集成方自己的信任决策。与 §3.1 的预拉-退款语义不同：本入口 exact-in 输入全额消耗，无退款分支；caller 的 ERC20 allowance 只需覆盖 `amountIn`。资金流图见 [swap-flow.md §1.3](swap-flow.md#13-psm-储备卖出资金流swapexactintoreserve)。
- **原子失败面**：swap 腿或赎回腿任一失败都使整笔交易原子回滚——含 PSM 侧 stock cap 耗尽、PSM 储备不足、PSM 暂停、尘埃量级的 `uAssetOut` 被 PSM 以 ZeroInput 拒绝——用户的 memecoin 余额不变。
- **入口级重入锁**：仅该入口带重入保护（Router 在 swap 腿后持有 uAsset，随后调用外部 PSM 与储备 token）；其余既有入口的语义保持不变。
- **无事件**：Router 不 emit 任何业务事件，该入口也不新增事件。
- **session 契约**：与普通 swap 完全一致（`beginAccountSession -> Router 入口 -> endAccountSession` 同一原子 frame；无 active session 时 Hook 拒绝），契约本体见 §1.1，不在此重述。
- **PSM 外部边界**：Router 只依赖最小外部接口 `IPsmReserve`（`uAsset()` / `reserveToken()` / `redeem(address to, uint256 amountIn) external returns (uint256 amountOut)`，`src/swap/interfaces/IPsmReserve.sol`）；不导入、不镜像 OutStake 的完整 `IPSM` 接口。
- swap 腿即一次普通动态 swap，费率、收费与启动保护语义以 [docs/spec/swap/uniswap-v4.md](uniswap-v4.md#3-收费币种native-边界) §3 / §4 为 canonical，不在此重述。

---

## 4. `SwapQuote` 字段说明

`SwapQuote` 当前 ABI 包含这些核心字段。

- `feeBps`
- `estimatedUserInputAmount`
- `estimatedUserOutputAmount`
- `estimatedProtocolFeeAmount`
- `estimatedLpFeeAmount`
- `protocolFeeOnInput`
- `referralRebateAmount`
- `referralDiscountAmount`

末尾两个字段 `referralRebateAmount` 与 `referralDiscountAmount` 是该笔报价的推荐返佣与折扣金额；`estimatedProtocolFeeAmount` 口径为交易者实付协议费（毛协议费减去 `referralDiscountAmount`；见 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)）。

### 4.1 输入/输出金额字段

- `estimatedUserInputAmount`
  - 用户最终总共要支付的输入数量
  - 这是实际支付口径的估算值，不是授权口径：exact-output 的 allowance / Permit2 额度须按 `amountInMaximum` 准备（预拉-退款语义见 §3.1 `amountInMaximum` 条目）
- `estimatedUserOutputAmount`
  - 用户最终净到手的输出数量

### 4.2 手续费字段

- `estimatedLpFeeAmount`
  - LP fee 金额
  - 永远在输入侧计价
- `estimatedProtocolFeeAmount`
  - protocol fee 金额
  - 输入币优先，输入不支持时再看输出币；两侧均未注册（普通池）时落输入侧不回退（见 uniswap-v4.md §3）
  - 输出侧路径以最终核心毛输出或 exact-output 的固定毛输出推导；不能把输入侧 LP fee 与它相加
  - 口径为交易者实付协议费，见本节顶部注记与 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)

### 4.3 `protocolFeeOnInput`

- `true`：本次 protocol fee 在输入侧收
- `false`：本次 protocol fee 在输出侧收

---

## 5. Preorder Settlement 集成注意事项

- 这是启动结算专用通道，不是普通用户交易接口。
- `MemeverseLauncherUpgradeable` 直接调用 `MemeverseUniswapHookUpgradeable.executePreorderSettlement(...)`，Hook Router delegatecall `SettlementFacet` 并使用 typed settlement unlock callback。
- Hook 侧 caller 约束（`msg.sender == launcher`）见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04（权限视角见 [docs/spec/access-control.md §5](../access-control.md#5-与当前规则文档的对齐)）。
- 该路径使用固定总费率（数值定义见 [docs/spec/verse/accounting.md §7.4](../verse/accounting.md#74-preorder-settlement-的固定费率)）。
- `MemeverseLauncherUpgradeable` 接入 Router 时的 set-time 三重校验与 `Genesis -> Locked` launch-time preflight 见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04（权限视角见 [docs/spec/access-control.md](../access-control.md#5-与当前规则文档的对齐) §5）。

### 5.1 资金流与 approve 路径

Preorder settlement 的资金流分三步：

1. **Hook 从 Launcher 收取 input 费用**：LP fee 经 `_accrueLpFee` 记入 per-share 累计（纯记账，token 拉款合并到第 2 步），protocol fee 经 `transferFrom` 直接转给 treasury。
2. **Hook 从 Launcher 拉取 netInput 与 LP fee 到 hook proxy custody**：一次 `transferFrom(launcher, address(this), netInputAmount + lpFeeInputAmount)`（同源同收款人合并，省一次 ERC20 transferFrom）。Settlement logic 经 Router entry `delegatecall` SettlementFacet 执行（SettlementFacet 持有 unlock 回调上下文，负责 swap、settle、take 与 output-side protocol fee 扣减）。
3. **Hook proxy 余额 settle 给 PoolManager**：`CurrencySettler.settle` 中 `payer == address(this)`（delegatecall 下即 hook proxy）走 `transfer` 分支，不需要 approve。

Preorder 结算路径无常驻授权：结算前对 **Hook 地址**授予精确 `totalFunds` 的 uAsset 额度，结算完成后撤销为零（`MemeverseLiquidityImpl.sol::_settlePreorder`）。所有 `transferFrom` 的 spender 都是 hook，to 可以是 hook 自身或 treasury，不需要额外 approve PoolManager。

普通集成方不应自行构造这条路径。

---

## 6. Hook Core 的定位

Hook 仍保留（LP 与池操作低层入口）：

- `addLiquidityCore(...)`
- `removeLiquidityCore(...)`
- `claimFeesCore(...)`

报价（quote）不在 Hook Core：普通集成方走 `MemeverseSwapRouter.quoteSwap`，链上自定义 Router / 聚合器走 `MemeverseUniswapHookLens.quoteSwap`（两个公开入口均为 `view`；Lens 内部以 `STATICCALL` 进入 Hook 的 `quoteSwapFeeWithContext`，Hook 再 `DELEGATECALL` 到 `DynamicFeeFacet.quote`，详见 [uniswap-v4.md §2.1](uniswap-v4.md#21-periphery推荐公开入口)）。Hook 没有名为 `quoteSwap` 的 selector。

这些低层接口主要面向：

- 官方 Router
- 其他链上自定义 Router / 聚合器
- 高级集成场景

但应注意：

- 当前 Hook Core 面向 `DYNAMIC_FEE_FLAG` 池（池 key 层全部携带 dynamic-fee flag）；费率模式是 hook 内的每池事实——主池为动态费率模式，三个辅助池为静态费率模式（见 §2.4）
- 普通集成方优先走 Router，而不是自己拼 `PoolManager.swap`

---

## 7. 最终理解方式

把当前 Memeverse Swap 理解成：

- `Router`：统一公开入口、预算与退款管理层
- `Hook`（diamond Router）：admin/view/liquidity 入口直接实现，callback / 动态费计算 / 协议收费分账 / LP 记账 / preorder settlement 经 Router entry `delegatecall` 分发到 SwapFacet / DynamicFeeFacet / SettlementFacet（三 facet 共享 Router storage，对外 ABI 统一在 hook 地址）
- `preorder settlement`：`Launcher -> Hook` 的受限专用结算通道（SettlementFacet 执行 unlock/swap/settle/take）

其中普通交易、启动期费率、LP 记账和结算专用通道都在同一套 Router + Hook（diamond）语义下协同完成。

---

## 8. YT Flash Swap Router 集成边界

YT Flash Swap 是与 `MemeverseSwapRouter` **相互独立**的公开入口，由单独的 `MemeverseYTFlashSwapRouter` 承载，不属于本节前面描述的 `MemeverseSwapRouter` ABI 面。完整产品规则以 [yt-flash-swap.md](yt-flash-swap.md) 为唯一 canonical；本节仅给出集成方需要知道的边界差异。

- **两个用户入口**：`swapPOLForExactYT(verseId, exactYTOut, maxPOLIn, sqrtPriceLimitX96, recipient, deadline, referrer)` 与 `swapExactYTForPOL(verseId, exactYTIn, minPOLOut, sqrtPriceLimitX96, recipient, deadline, referrer)`。两者都是 PoolManager 的正常 swap 调用者，底层 PT/POL 腿与普通 swap 走同一条 v4 + Hook 路径，只在外层用 split/merge 把 POL 与 YT 互换。`referrer` 参数只在调用者在该链的首次公开 swap 时参与绑定（见 [referral/README.md §5](../referral/README.md#5-swap-的推荐人地址首笔与-hookdata)）。

- **无 Permit2**：YT Flash Swap Router 明确不提供 `*WithPermit2(...)` 入口，也不复用 `MemeverseSwapRouter` 的 Permit2 拉资路径。付款只用 allowance + `transferFrom`：买入只从 payer 拉取 `actualPOLIn`（不预拉 `maxPOLIn`，无退款分支），卖出从 payer 拉取 `exactYTIn` YT。这是与 `MemeverseSwapRouter`（§3.1 / §3.3）刻意不同的边界。

- **不接收 quote / Lens / 搜索参数**：Router 入参里没有 quote、`R`、搜索边界或 Lens 结果。SDK 用 `MemeverseUniswapHookLens` 在固定 EIP-1898 `blockHash` 上报价并保留 headroom，但 Router 只按执行时真实 `BalanceDelta` 结算，不与历史 quote 比较，也不要求两者相等。Lens trader 必须等于建立 session 的执行 principal；Router 看不到也不验证历史 Lens 参数。

- **SDK 报价操作序列**：Router 不接收 quote，因此 SDK 必须自行驱动报价。下列步骤与 Router 执行逻辑同构，并与 yt-flash-swap.md §5 互补——§5 定义数学语义（公式 C=y-R、O=y-Q），本节给出落地操作序列。

  - **Step 1 — 解析 verse 三件套**：调用 `IPOLSplitter.getPTAndYTAndPOL(verseId)` view，得到 `(pt, yt, pol)`。splitter 地址从 `hook.launcher().getLauncherContracts().polSplitter` 读取（链下集成可继续用全量 bundle）；Router 运行时经定向 getter `getCanonicalSwapDependencies()` 读取同一 launcher 存储源。

  - **Step 2 — 离线构建 PT/POL `PoolKey`**：复现 `MemeversePoolKeyLib.hookPoolKey` 语义——`currency0 = min(pt, pol)`、`currency1 = max(pt, pol)`；`fee` 取 v4-core `LPFeeLibrary.DYNAMIC_FEE_FLAG`（`hookPoolKey` 内部引用的就是它），`tickSpacing` 取 `MemeversePoolKeyLib.DEFAULT_TICK_SPACING`，`hooks` 取 Router 的 hook 地址。**常量值不写字面数值，按上述出处引用**，避免漂移。

  - **Step 3 — 构建 `SwapParams`**：direction/sign 推导与 Router 执行逻辑一致。下文 `y` 统一指用户指定的 exact YT 数量（买入即 `exactYTOut`，卖出即 `exactYTIn`，与 yt-flash-swap.md §4 的 `y` 同义）——
    - 买入（对应 `swapPOLForExactYT`）：`zeroForOne = pt < pol`，`amountSpecified = -int256(y)`（负值，exact-input）。
    - 卖出（对应 `swapExactYTForPOL`）：`zeroForOne = !(pt < pol)`（源码字面表达式；在 `pt != pol` 时等价于 `pt > pol`，而 `pt == pol` 已被 Router 的 canonical-asset 检查 `InvalidCanonicalVerseAssets` 排除），`amountSpecified = +int256(y)`（正值，exact-output）。

  - **Step 4 — 调用 Lens 报价**：调用 `MemeverseUniswapHookLens.quoteSwap(hook, key, params, trader)` view，返回 `SwapQuote` 结构体。

  - **Step 5 — 推导用户实际金额**：用 `y` 与 `SwapQuote` 字段做减法（公式来源 yt-flash-swap.md §5）——
    - 买入的 POL 成本：`estimatedPOLIn = y - quote.estimatedUserOutputAmount`（`estimatedUserOutputAmount` 即底层 PT→POL exact-input 的 POL 输出 R）。
    - 卖出的 POL 输出：`estimatedPOLOut = y - quote.estimatedUserInputAmount`（`estimatedUserInputAmount` 即底层 POL→PT exact-output 的 POL 输入 Q）。

  - **字段映射（消除方向混用 footgun）**：买入读 `SwapQuote.estimatedUserOutputAmount`（= R）；卖出读 `SwapQuote.estimatedUserInputAmount`（= Q）。两个方向不可混用——混用会得到语义相反的错误值，且无显式回滚保护。

  - **工程约束（必须遵守）**：
    - **全程整数 / BigInt**：所有代币金额必须使用大整数（viem `bigint` / ethers v6 `bigint`），禁止 IEEE-754 浮点或 JS `Number`——1e18 量级会精度溢出。
    - **blockHash 一致性**：Step 1（`getPTAndYTAndPOL`）与 Step 4（`quoteSwap`）应绑定同一 EIP-1898 `blockHash`（§5.1 明确要求 Lens 报价固定 blockHash；此处将其延伸到地址解析，以防 verse 资产解析与报价跨 verse 启动边界），否则两次 view 可能跨 block，导致 `PoolKey`/余额与 quote 失配。
    - **trader 一致性**：Lens quote 的 `trader` 必须等于执行 session principal（已在本节「不接收 quote」与「session 复用」覆盖，此处仅引用，不展开）。
    - **费用展示**：`SwapQuote` 的 `feeBps` / `estimatedProtocolFeeAmount` / `estimatedLpFeeAmount` 可直接用于前端费率分项展示；这些字段与底层普通 PT/POL swap 同源（经同一 `DynamicFeeFacet.quote` 路径）。`SwapQuote` 尾部推荐字段与 `estimatedProtocolFeeAmount` 口径、`quoteSwapWithReferrer`、以及不带地址的 Router `quoteSwap` 对带地址的执行不是保守报价（传了地址必须用 `quoteSwapWithReferrer` 报同一个地址），见 [referral/README.md §12、§13.3](../referral/README.md#12-lens-与预览)。

- **入口前置（任何资金动作前）**：deadline / int128 边界与 recipient 校验、`hook.activeAccountSessionPrincipal() == msg.sender`、canonical dependency 一致性、构造期 PoolManager 对角（部署期不可变约束，运行时不触发）——完整前置条件唯一权威见 [yt-flash-swap.md §7](yt-flash-swap.md#7-共用入口前置条件与不变量) 与 [INV-24](../invariants.md#inv-24-yt-flash-swap-结算不变量)。

- **session 复用**：Router 不自行 `beginAccountSession`/`endAccountSession`；它复用 smart-account/Safe/EIP-7702 原子 frame 内同一 active session principal（session 边界见 §1.1）。报价与执行必须使用同一 principal。

普通 PT/POL swap 的费率、容量、价格限制与 execute-or-revert 规则全部复用，以 [uniswap-v4.md §3.1–§3.2](uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) 与本文 §2 为准；PT/POL 池不产生返佣/折扣/活跃，首笔 PT/POL swap 仍写 `firstTradeAt`（见 [referral/README.md §5.4](../referral/README.md#54-这一笔的推荐人与结算路径)）。资金流详见 [swap-flow.md §8](swap-flow.md#8-yt-flash-swap-资金流)；结算不变量见 [invariants.md INV-24](../invariants.md#inv-24-yt-flash-swap-结算不变量)；访问控制见 [access-control.md §3](../access-control.md#3-边界矩阵源码锚点)。
