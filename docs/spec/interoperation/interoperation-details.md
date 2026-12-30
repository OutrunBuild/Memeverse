# Memeverse 跨链互操作细化说明

## 1. 目标

本文解释治理收益跨链投递与 memecoin 跨链 staking 两条主路径的角色分工、消息方向和安全约束。

## 2. 主要模块

- `YieldDispatcherUpgradeable`
  - 处理治理收益路由
  - 接收 OFT（Omnichain Fungible Token，跨链同质化代币）`compose`（组合回调：OFT 在目标链完成 `lzReceive` 后，由 LayerZero endpoint 另行调用 `lzCompose` 处理附带 payload）或 launcher 通过 `distributeSameChain` 进入本地 fast path
- `MemeverseOmnichainInteroperation`
  - 用户侧 memecoin staking 入口
  - 根据治理链位置决定本链或异链路径
- `OmnichainMemecoinStakerUpgradeable`
  - 治理链侧接收跨链 staking compose
  - 把 memecoin 存入 yieldVault；异链 compose 时若目标 vault 不存在，走 `fallback`（回退路径），直接把到账 memecoin 转给 receiver
  - UUPS（`ERC1967Proxy`）部署：地址稳定、可经升级修复；`localEndpoint` 与 `composeStates` 互斥锁位于 ERC-7201 namespace `outrun.storage.OmnichainMemecoinStaker`，升级保留（namespace 字段只允许尾部追加）；`lzCompose`（仅 endpoint）与 `settlePendingCompose`（仅受益人）权限面不变；owner 持升级授权（`_authorizeUpgrade` onlyOwner）与 native gas-dust 回收（`removeGasDust`），升级权等同对滞留 bridged memecoin 的托管权（与 `YieldDispatcherUpgradeable` 同一接受的 residual）。见 `OmnichainMemecoinStakerUpgradeable.sol`

## 3. 治理收益分发路径

### 3.1 本链治理

当治理链就是当前链时：

- launcher 先把 token 转给 `YieldDispatcherUpgradeable`
- 再由 launcher 直接调用 `YieldDispatcherUpgradeable.distributeSameChain`

因此本链场景并不一定经过真正的跨链 message round-trip。

### 3.2 异链治理

当治理链在远端时：

- launcher 先构造 OFT send 参数
- token 通过 OFT 发送到治理链
- 治理链先在 `lzReceive` 阶段接收 OFT，再由 LayerZero endpoint 调用 `YieldDispatcherUpgradeable` 的 `lzCompose` compose 回调完成最终路由

### 3.3 两类 token 的终点

跨链 payload 中的 `amount` 使用 `asset-denominated`（资产计价）口径：数值表示该 token 自身的 OFT `amountLD`/underlying 数量，不转换成法币、另一种 token 或 share 数量。`amountLD` 是该 token 在该链本地 decimals 表示下的 raw amount（原始 token 数量），不是 share 数量，也不是跨 token unit。跨链传输和终点记账必须保持同一资产单位。

- `TokenType.MEMECOIN`
  - receiver 为合约时 -> `YieldVault.accumulateYields`
  - receiver 不是合约时 -> 在 `_settleToContract` 直接调用处 fail closed revert（无具名错误；MEMECOIN 经 `asset()` 空返回 ABI-decode revert、UASSET 经 `_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 EXTCODESIZE 检查 revert；整笔交易回滚、净资金零移动，帧保持可重试）
- `TokenType.UASSET`
  - receiver 为合约时 -> `Governor.receiveTreasuryIncome`
  - receiver 不是合约时 -> 与 MEMECOIN 同类在 `_settleToContract` 直接调用处 fail closed revert（无具名错误；不再路由 `protocolTreasury`；整笔回滚、帧保持可重试）

> no-code receiver（EOA / 未部署地址）不按 `tokenType` 分流（旧分流已删除：MEMECOIN→`IBurnable.burn`（`isBurned = true`）、UASSET→`_transferOut` 到 `protocolTreasury`）；`_settle` 直接进入 `_settleToContract`，无码 receiver 在直接调用处 fail closed revert（无具名错误，原具名错误及 `IYieldDispatcher.sol` 对应错误声明已删除）：MEMECOIN 分支的 `asset()` 绑定读回因空返回 ABI-decode revert，UASSET 分支的 `_safeApprove` 后 void `receiveTreasuryIncome` 调用经编译期 EXTCODESIZE 检查 revert；整笔交易回滚使 CEI 写入回滚、帧保持可重试、净资金零移动滞留 dispatcher 可对账，receiver 落码后经 `settlePendingCompose` 免许可重试走 `_settleToContract` 正常结算（可愈帧不终态消费，与 `IComposeState` 哲学及 `NonTreasuryToken` 分支同型）；完整机制、重试步骤与协议路径动机（治理链 Locked 前跨链 fee 送无码 CREATE2 预测地址，该时序为活性前提而非损失前提）唯一权威见 [operations.md §3.13](../../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)。不变项：零金额早退（`Settled` + `OFTProcessed(amount=0)`）不变；自引用消费（`ComposeRejected`）不变；`OFTProcessed`/`ComposeSettled` 的 `isBurned`/`burnedAtDispatcher` 字段保留兼容但此后恒为 `false`；`protocolTreasury` 仅保留配置面（`initialize` 参数 + `onlyOwner` 的 `setProtocolTreasury`（非零校验）+ `ProtocolTreasuryChanged` 事件），不再作为任何结算路径的资金去向。

因此 `YieldDispatcherUpgradeable` 不是只处理 memecoin yield，而是统一处理 yield / treasury 两类协议收入。

### 3.4 Compose 失败后的 retry

这里的 `retry`（重试）是重新执行尚未成功的目标链处理，不是重新发起一次源链 send。源链 OFT send 成功后，目标链 `lzReceive` / `lzCompose` 失败不会回滚源链状态。对未执行的 memecoin yield compose，`MemecoinYieldVault.reAccumulateYields(dispatcher, guid, message)` 是 permissionless 恢复入口：内部委托 `IYieldDispatcher(dispatcher).settlePendingCompose` 完成全部结算（settle 在 approve 前做 token↔vault 的 `asset()` 绑定校验，空 vault 按既有规则 burn；零金额 payload 在 settle 入口以 `ZeroInput` 拒绝）。

关键边界：`dispatcher` 必须取 endpoint `ComposeSent` 事件的 `to` 字段（vault 不存储 dispatcher，launcher 旋转后可能是历史 dispatcher）；`message` 从同一事件原样拷贝；入口按序校验 message 长度（<108 字节 revert `ComposeMessageTooShort`）、内层 receiver 为本 vault（`NotComposeBeneficiary`）与 settle 返回非零（`ComposeSettlementFailed`）。完整恢复步骤、错传 dispatcher/staker 的失败矩阵与畸形帧边界唯一权威见 [operations.md §3.13](../../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)；`verifySettle` 投递证明机制见 [layerzero-oapp-oft.md §4](layerzero-oapp-oft.md#4-安全与执行约束)。

该入口只处理仍未结算（`ComposeState.None`）的 compose transfer；它是 destination accumulation 的 retry path，不会撤销已成功的 source send。

## 4. 跨链 staking 路径

### 4.1 本链治理

若治理链在本链：

- 用户直接经 `MemeverseOmnichainInteroperation` 把 memecoin 存入 yieldVault
- `msg.value` 必须为 0
- 若 `yieldVault` 为零地址或无 deployed code，随后的 vault `deposit(amount, receiver)` 外调 fail closed（ABI-decode / 空返回回滚），整笔源交易回滚、不转给 receiver；本链 staking 不使用缺失 vault 的 fallback transfer
- vault 存在时，直接调用 vault `deposit(amount, receiver)`，不经过 LayerZero
- 本链分支对 verse vault 仅授精确额度（`MemeverseOmnichainInteroperation.sol::memecoinStaking` 本地分支 `_safeApprove(memecoin, yieldVault, amount)`）——vault `deposit` 经 `transferFrom` 拉款的授权机制；与目标链 staker 的精确授权纪律一致（staker `lzCompose` 仅授精确 `amount`，见 [layerzero-oapp-oft.md](layerzero-oapp-oft.md)）
- 委托入口：`MemeverseOmnichainInteroperation.sol::memecoinStakingWithDelegation` 与 `::quoteMemecoinStakingWithDelegation` 同为免许可；源链发送前 fail-fast（签名 65 字节 / `v` ∈ {27,28} / `expiry` 未过），同链路由两入口均 revert `DelegationRequiresRemoteRoute`。帧格式、治理链 fail-soft 处理与独立 compose gas 预算唯一权威见 [layerzero-oapp-oft.md §3.6](layerzero-oapp-oft.md#36-跨链-staking-委托-compose-帧staking-delegation)。

### 4.2 异链治理

若治理链在远端：

- 用户先 quote
- `msg.value` 必须精确匹配报价
- memecoin 通过 OFT 发到治理链
- `OmnichainMemecoinStakerUpgradeable` 在 compose 中完成最终 deposit / fallback transfer：vault 有 code 时调用 `deposit(amount, receiver)`，vault 无 code 时直接把到账数量转给 receiver
- 非整数倍金额（`amount % decimalConversionRate != 0`）：OFT `send` 只烧掉截断后的 `amountSentLD`，同一交易内把未烧余数（`amount - amountSentLD`）经 `_transferOut` 退回 `msg.sender`（源链），无滞留；退款量以 `amountSentLD`（实际烧毁量，守恒推导）为准而非 `amountReceivedLD`——默认 memecoin OFT 两者相等（`OutrunOFTCoreInit.sol::_debitView`），未来 fee-taking OFT 使其相异时需重审
- 亚尘金额（`amount < decimalConversionRate`，OFT 截断到零）在 `_transferIn` 之前即被 `_requireNonZeroRemoteDelivery` 以 `DustAmount()` 拒绝——被拒金额零资金移动、零跨链费损失

### 4.3 本链/异链失败矩阵

| 路径/阶段 | 条件 | 结果 |
| --- | --- | --- |
| 本链 staking | `msg.value != 0` | 以 `InvalidLzFee(0, msg.value)` 回滚源交易，不执行 deposit。 |
| 本链 staking | vault 无 code（零地址或 codeless） | 随后 vault `deposit(amount, receiver)` 外调 fail closed（ABI-decode / 空返回回滚），整笔源交易回滚，不转给 receiver。 |
| 异链 staking 源链 | `msg.value` 不等于精确报价，或 OFT `send` 失败 | 源交易回滚；同一交易内的 token pull/状态变化不保留。 |
| 异链 destination | 源链 send 已成功，但 destination `lzReceive` 失败 | 不回滚源链状态；LayerZero 重新尝试目标消息。 |
| 异链 destination compose | `lzReceive` 已成功，但 `lzCompose` 失败 | 不回滚源链状态；compose 通过 LayerZero 重试，未执行的 yield compose 可经 `MemecoinYieldVault.reAccumulateYields(dispatcher, guid, message)` 恢复（`dispatcher`/`message` 取自 endpoint `ComposeSent` 事件，见 §3.4；分步操作见 operations.md §3.13）。 |
| 异链 staking compose | vault 有 code | `lzCompose` 置 Settled（CEI）后完成 deposit；失败整体回滚，guid 保持 None 可重试。 |
| 异链 staking compose | vault 有 code 但 `amount` 映射 0 份额 | `deposit` revert `ZeroSharesDeposit()`；资金由 staker（composer）托管、compose 消息滞留 endpoint 队列，`settlePendingCompose(token, guid, message)` 兜底结算，释放滞留资金给 message 编码的接收方。receiver==staker 帧除外：settle 因 `NotBeneficiary` 恒不可达（`msg.sender` 永不为 staker 合约自身），归自伤边界（见 operations.md §3.13.1「自伤自负」bullet）。staker 侧另对非零金额 deposit 返回值做非零校验（amount 门控、豁免零金额），vault 变体「返回 0 不 revert」同样在 staker 侧 revert ZeroSharesDeposit 并走同一兜底路径。(receiver==staker 帧仍归上句自伤边界、不适用兜底路径) |
| 异链 staking compose | vault 无 code | 走 fallback，置 Settled（CEI）后直接转给 receiver；失败整体回滚，guid 保持 None 可重试。 |
| 异链 staking 源链 | 亚尘金额（`amount < decimalConversionRate`，OFT 截断到零） | 前置 `DustAmount()` 回滚，先于 `_transferIn`，调用方代币零移动。 |

### 4.4 阶段与 vault 部署状态

跨链 staking 无 verse 阶段门控：`MemeverseOmnichainInteroperation.sol::memecoinStaking`、`::quoteMemecoinStaking` 与委托入口 `::memecoinStakingWithDelegation`、`::quoteMemecoinStakingWithDelegation`（同规则）的异链/远端分支均不检查 verse 阶段或 gov 链 vault 部署状态（本链分支的零/无代码 vault 由 `deposit` 外调 fail closed，见 §4.1 与 §4.3）。compose 消息编码的 vault word 取源链本地 `verse.yieldVault`（`MemeverseOmnichainInteroperation.sol::_buildStakingSendParam` 编码 composeMsg；该字段的唯一赋值点 `MemeverseLaunchImpl.sol::_deployAndSetupMemeverse` 内 `verse.yieldVault = yieldVault` 仅在源链完成 Genesis→Locked 后执行）。`MemeverseLauncherUpgradeable.sol::changeStage` 为 per-chain、permissionless 的本地执行（无跨链同步），故 vault-absent fallback 的触发面包含两种情形：① 源链未完成 Genesis→Locked——compose 的 vault word 取源链本地 `verse.yieldVault`，此时为零地址，即使 gov 链 vault 已部署（部署顺序完全正确），远端 staking 仍静默降级；② gov 链未进入 Locked——gov 链仍在 Genesis 或进入 Refund 终态（Refund 后 vault 永不部署）时，其 yieldVault 未部署。两种情形下远端 staking 的 compose 均在 `OmnichainMemecoinStakerUpgradeable.sol::lzCompose` 命中 vault-absent fallback（含脏/零 vault word 处理），到账 memecoin 直接转给 receiver——非质押、无 vault 份额/投票权。`quoteMemecoinStaking` 仅返回 LZ fee，不反映目标链 vault 部署状态，调用方无法在发送前得知该降级。多链 verse 应确保 gov 链与所有可能发起 staking 的源链均先完成 Genesis→Locked，避免静默降级。

### 4.5 金额截断、余量退款与源链事件语义

异链 staking 的 OFT 发送把 `amountLD` 截断为 `decimalConversionRate` 的整数倍：源链实际烧毁额 = `amountSentLD`，目的链到账/质押额 = `amountReceivedLD`（默认实现两者相等，fee-taking OFT 例外及退款机制见 §4.2）。

`OmnichainMemecoinStaking` 事件仅在异链分支 emit，字段语义：`amount` 为用户原始输入额；`amountSentLD` 为源链实际烧毁/质押额（截断后）；`remainder` 为同交易退款额。索引器/对账方核对「质押 + 退款」完整性直接使用 `amountSentLD + remainder == amount`，无需再依赖 OFT 的 `OFTSent` 事件或自行复算 rate。本链分支（§4.1）不 emit 本事件、不发生截断/退款。

### 4.6 通用 OFT dust 边界（第三方直接 `Memecoin`/`MemePol` `IOFT::send`）

本节为 §4.5 的通用化补充：`OutrunOFTCoreInit.sol::sharedDecimals` 固定 6、`OutrunOFTCoreInit.sol::decimalConversionRate` 在 18 位 memecoin/MemePol 下为 `1e12`，`OutrunOFTCoreInit.sol::_removeDust`/`OutrunOFTCoreInit.sol::_toSD`/`OutrunOFTCoreInit.sol::_debitView`/`OutrunOFTCoreInit.sol::send` 的截断语义对**所有** OFT 路径生效，不限于 `MemeverseOmnichainInteroperation.sol::memecoinStaking`。

- 亚尘（`amountLD < decimalConversionRate`，18 位下 `<1e12`）：`OutrunOFTCoreInit.sol::_removeDust` 截断为 0，`OutrunOFTCoreInit.sol::send` 中 `OutrunOFTInit.sol::_debit` 仅 `burn 0`、编码 `amountSD=0`，目标链 `OutrunOFTCoreInit.sol::_toLD` 兑回 0、`OutrunOFTInit.sol::_credit` mint 0，零到账但已付全额 `MessagingFee.nativeFee`，LayerZero 无自动退款——该结局仅适用默认 `minAmountLD = 0` 的直接 send；非零 `minAmountLD` 在源端 `OutrunOFTCoreInit.sol::_debitView` 先于 burn 与费收取前置 revert `SlippageExceeded`，费未支付。托管路径由 `MemeverseOmnichainInteroperation.sol::_requireNonZeroRemoteDelivery` 在 `MemeverseOmnichainInteroperation.sol::memecoinStaking` 的 `_transferIn` 前以 `DustAmount()` 前置拒绝；直接 `IOFT::send` 无此守卫，调用方需自检。
- 非整数倍（`amountLD >= rate` 但 `amountLD % rate != 0`）：源链仅烧 `amountSentLD = OutrunOFTCoreInit.sol::_removeDust(amountLD)`，`amountLD - amountSentLD` 的余数不销毁、不跨链交付，留存于发送者本地余额（`OutrunOFTInit.sol::_debit` 仅 burn 去尘值，`send` 全程无其他余额变动）。托管 staking 路径先全额拉入、同 tx 经 `MemeverseOmnichainInteroperation.sol::memecoinStaking` 退回该余数；直接 `send` 从未借记余数、亦无退款动作，余数由持有者自行处置。跨链费用分发路径 `MemeverseSettlementImpl.sol::_sendRedeemedFeesCrossChain` 同样不退余数——发送者为该合约自身，余数滞留合约余额。
- 集成要求：第三方/SDK/前端在构造 `SendParam.amountLD` 前校验 `amountLD >= OutrunOFTCoreInit.sol::decimalConversionRate` 且建议校验 `amountLD % OutrunOFTCoreInit.sol::decimalConversionRate == 0`（避免部分送达与余数处置的困惑）或向用户明示余数不跨链送达、留存于本地钱包（可自行处置，非损失）；`OutrunOFTCoreInit.sol::quoteOFT` 的 `amountReceivedLD == 0` 可作零截断预检的精确判定（前提 `SendParam.minAmountLD = 0`：非零 `minAmountLD` 下亚尘 quote 先 revert `SlippageExceeded` 而非返回 0；`OutrunOFTCoreInit.sol::quoteSend` 仅返回 `MessagingFee`、无 `amountReceivedLD` 返回值，不作判定面），与 `MemeverseOmnichainInteroperation.sol::_requireNonZeroRemoteDelivery` 同款——该路径经 `MemeverseOmnichainInteroperation.sol::_buildStakingSendParam` 构造 `SendParam`，`minAmountLD: 0` 硬编码。

> 本边界继承自 LayerZero OFT 官方共享精度设计（`lib/devtools/packages/oft-evm/contracts/OFTCore.sol::_removeDust` 同款），非本仓新增限制；上游 `OFT.sol::_credit` 对 `to == address(0)` 的 `0xdead` 重定向亦同理见 `OutrunOFTInit.sol::_credit`。

## 5. 为什么要求 exact fee

规则本体（`msg.value` 严格等于 quote，远端分发与远端 staking 都不是”至少足额”）见 [docs/spec/invariants.md INV-06](../invariants.md#inv-06-远端分发与远端-staking-要求-msgvalue-精确匹配报价)。

这条规则的作用是：

- 让脚本与调用方先 quote 再执行
- 降低跨链费用处理中的不确定性
- 避免把 fee 误差变成隐含状态

## 6. compose 回调与 replay 防护

`YieldDispatcherUpgradeable` 和 `OmnichainMemecoinStakerUpgradeable` 都依赖 compose 回调处理跨链到账。

replay 防护规则本体（endpoint 路径检查 `guid` 未执行、置 Settled（CEI）后结算，`Released` 态幂等放行）见 [docs/spec/invariants.md INV-10](../invariants.md#inv-10-oft-compose-回调具备-replay-防护) 与 [docs/spec/interoperation/layerzero-oapp-oft.md §4](layerzero-oapp-oft.md#4-安全与执行约束)。

这样做的目的，是避免重复到账、重复记账或重复 staking。

## 7. fallback 语义

在治理收益或异链 staking 到达治理链时，如果目标 receiver / yieldVault 不存在：

- 不会既不可恢复又不可对账地滞留资金（默认可愈：receiver 落码后重试；部署错配的不可愈残余见 [deployment.md §6](../verse/deployment.md#6-create3-uups-proxy-部署顺序)）：非合约 receiver 帧在 `_settleToContract` 直接调用处 fail closed revert 并保持可重试，无静默终态消费
- 治理收益的非合约 receiver 不终态分流（旧：MEMECOIN → burn；UASSET → `_transferOut` 到 `protocolTreasury`），现非零金额在 `_settleToContract` 直接调用处 fail closed revert（无具名错误；整笔交易回滚、净资金零移动）——CEI 写入回滚、`composeStates` 保持 `None`、资金滞留 dispatcher 可对账，receiver 落码后经 `settlePendingCompose` 免许可重试（统一 fail-closed 语义与协议路径动机见 §3.3）
- 异链 staking 的缺失 yieldVault 直接 fallback transfer 给 receiver

本链 staking 的缺失 yieldVault 是 fail-closed 回滚条件（`deposit` 外调 decode/空返回回滚），不属于 fallback。

因此跨链互操作不是“最佳努力存放”，而是有明确失败出口的。

## 8. 当前实现提醒

- 本链 fast path 和异链 compose path 共享同一个高层收益路由语义
- `YieldDispatcherUpgradeable` 是当前业务语义名称，应作为跨链收益路由模块的正式称呼
- 互操作路径里的安全关键点不是 UI 或脚本，而是链上 exact fee 与 replay 防护

## 9. 相关真源与证据

- [docs/spec/interoperation/layerzero-oapp-oft.md](layerzero-oapp-oft.md)
- [docs/spec/verse/accounting.md](../verse/accounting.md)
- [docs/spec/access-control.md](../access-control.md)
- [docs/spec/invariants.md](../invariants.md)
- [docs/spec/verse/deployment.md](../verse/deployment.md)
