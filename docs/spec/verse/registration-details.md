# Memeverse 注册链路细化说明

## 1. 目标

本文细化 V2 的注册链路，解释注册中心、local registrar、omnichain registrar 与 launcher 之间的职责分工、时间权威与副作用顺序。

## 2. 角色分工

- `MemeverseRegistrationCenterUpgradeable`
  - 注册参数校验
  - symbol 占用管理
  - `uniqueId/endTime/unlockTime` 生成
  - 本链/异链 fan-out
- `MemeverseRegistrarAtLocal`
  - 本链报价与本链注册入口
  - 接收 center 的本地注册调用
- `MemeverseRegistrarOmnichainUpgradeable`
  - 异链向中心链发起注册
  - 负责跨链 quote/send
- `MemeverseLauncherUpgradeable`
  - 接收最终注册结果
  - 记录 verse 主状态与资产地址

## 3. 注册参数校验顺序

center 当前负责检查：

- `durationDays` 是否落在允许区间
- `name/symbol/uri/desc` 长度是否合法
- `uri` 非空且 ≤ 512 字节；`communities` ≤ 6 条且每条 ≤ 64 字节（上限为代码常量，非 owner 配置）——超限 revert `InvalidLength`，确定性失败在跨链路径落入吸收退款（§8）、本地路径同步 revert
- `uAsset` 是否在支持列表内
- `omnichainIds` 长度是否合法
- `omnichainIds` 去重后再继续分发

launcher 侧入口另有送达新鲜度校验：`MemeverseLaunchImpl.sol::registerMemeverse` 要求送达时刻 `endTime > block.timestamp`，`endTime <= block.timestamp` 时 revert `RegistrationExpired`。

因此注册中心不是简单转发器，而是时间与参数的权威入口。

## 4. Symbol 生命周期

一个 symbol 在中心链上的语义状态（`Available` / `Active` / `Historical`）、迁移条件与归档规则以 [docs/spec/verse/state-machines.md §3.1](state-machines.md#31-symbol-注册状态registrationcenter) 迁移表为 canonical 真源；registration 流程下如何触发这些迁移见本文档 §7 / §8。

## 5. uniqueId 与 nonce

当前实现会使用 symbol 的历史 nonce 与当前参数生成新的 `uniqueId`。

关键含义：

- symbol 可被重复使用，但每次成功注册都是新的 verse 实例
- `uniqueId` 不是单纯的 symbol hash，而是带有注册序列含义

## 6. 时间权威来源

注册链路最容易误解的部分是时间语义。

当前 V2 的权威时间来源是注册中心写入值（`endTime` / `unlockTime`）：

- launcher 不自行重算 endTime/unlockTime，以注册中心写入值为准（center 由 `durationDays` 派生 `endTime`/`unlockTime` 并写入，registrar 向 center 上送的 `RegistrationParam` 不含时间字段（时间由 center 派生后经 `MemeverseParam` 下发 launcher））；本地报价读取中心 `DAY`，中心写入为最终来源，并写入固定 `unlockTime = endTime + FIXED_LOCKUP_DURATION`。权威语义完整约束见 [docs/spec/invariants.md](../invariants.md#inv-11-注册时间权威值来自注册中心写入) INV-11；`DAY` / `FIXED_LOCKUP_DURATION` 数值与配置面见 [docs/spec/verse/config-matrix.md §3](config-matrix.md#3-代码常量不可变面常被当作默认配置)。

## 7. 本链注册路径

本链路径的核心步骤是：

1. 用户或上层入口先做 quote
2. 调用 center 的 `registration`
3. center 生成 `uniqueId/endTime/unlockTime`
4. center 直接调用 `MemeverseRegistrarAtLocal.localRegistration`
5. local registrar 调用 launcher：
   - `registerMemeverse`
   - `setExternalInfo`

这个路径中，center 是时间和 symbol 状态的唯一权威。

### 7.1 registrar 指针可变性与 inbound 解锁耦合

center 为 UUPS（`ERC1967Proxy`）部署，registrar 是 owner 可变的 storage 指针（`MemeverseRegistrationCenterUpgradeable.sol::setMemeverseRegistrar`，onlyOwner、零值具名拒绝、emit `SetMemeverseRegistrar(old, new)`）。origin 校验不变量绑定**当前配置的** registrar 指针：`_lzReceive` 校验 `_origin.sender ==` 当前 storage 指针，OApp 基座在进入 `_lzReceive` 之前另强制 `peers[srcEid] == origin.sender`；本链路径换指针立即生效，异链 inbound 须逐相关 eid 成对 `setPeer` 才恢复，中间态 fail-closed（`OnlyPeer`）。完整更换 runbook 见 [docs/operations.md §3.1.2](../../operations.md#312-registrar-指针更换与-inbound-解锁-runbook)；不变量口径见 [INV-01](../invariants.md#inv-01-注册写入链路是单入口)。

- center 自有配置的显式小写 getter：`memeverseRegistrar()`、`lzEndpointRegistry()`、`minDurationDays()`、`maxDurationDays()`、`registerGasLimit()`、`symbolRegistry(string)`、`symbolHistory(string,uint256)`、`supportedUAssets(address)`；`lzEndpointRegistry` 为 `initialize` 写入的 storage 且无 setter，`DAY` 保持 public constant。

## 8. 异链注册路径

异链路径的核心步骤是：

1. 用户在异链调用 omnichain registrar 相关入口
2. omnichain registrar 向中心链发送注册请求
3. center 完成校验与时间生成
4. center 对目标链执行 fan-out
5. 目标链 registrar 最终把结果落库到 launcher

这里的关键边界是：

- 中心链负责决定 symbol 是否可注册
- 中心链负责决定 `unlockTime`
- 异链 registrar 不拥有最终时间解释权

跨链消息格式与失败路由：

- spoke → hub 的注册消息为 `abi.encode(msg.sender, param)`（`msg.sender` = spoke 侧付款人，作为 hub 侧吸收退款的收款人）。包裹点在 quote/send 共享单源 `MemeverseRegistrarOmnichainUpgradeable.sol::_registrationGasOptions`——`quoteRegister` 签名不变、返回费用按含 sender 的新消息长度计，报价与实发 payload 永远同源。本变更随 DEPLOYMENT_NONCE 递增的全量重部署交付，单一消息格式、无旧格式兼容负担（spoke registrar 自身已 UUPS 化：本次交付后其逻辑演化走原地升级、家族地址不再变动，涉及消息格式的演化须与 center 协调升级）。本地路径（§7）不包裹：`MemeverseRegistrarAtLocal.registerAtCenter` 直调 center，失败同步 revert，用户由交易回滚天然收回 msg.value。
- hub 侧 `MemeverseRegistrationCenterUpgradeable.sol::_lzReceive` 两段式解包：sender 段字节直查（消息长度 < 32 时 sender 不可解——仅发 `RegistrationFailed` 事件、value 留账）；param 段经仅合约自身可调用的外部自调用 `lzDecodeParam` 做全量 `abi.decode(message, (address, RegistrationParam))`——禁止任何 `[32:]`/`[64:]` 切片解码（1-tuple 偏移语义下必错位）；param 段 decode 失败 → 退款给字节直查得到的 sender（必败包、零状态）。
- hub 侧执行段经外部自调用 `try this.registration{value: msg.value}` 隔离执行；catch 按重打名单路由：空 reason（OOG 嫌疑）或名单 `{InsufficientLzFee, EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput}` 原样上抛（保留补 gas/补条件重投救援）；其余错误（含未知 selector、`Panic`）吸收——`emit RegistrationFailed(bytes32 indexed guid, address refundee, uint256 refundAmount, bytes reason, string symbol)` 并退还本次投递的 msg.value，吸收时零状态残留（外部调用隔离），包正常清除。
- spoke 侧对称（`MemeverseRegistrarOmnichainUpgradeable._lzReceive` 经仅合约自身可调用的外部自调用 `registerMemeverseFromLz(MemeverseParam calldata)`）：默认吸收仅事件 `MemeverseReplicationFailed(bytes32 indexed guid, bytes reason, string symbol)`（fan-out 消息不附带 value，无退款）；重打名单 `{EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput, InvalidOmnichainId}` 与空 reason → rethrow。

迟到/滞留送达的语义：陈旧送达（`RegistrationExpired`）只在 spoke 侧可达——hub 侧 `endTime` 每次执行现算，同笔交易内进入 launcher 新鲜度检查时恒为未来值。spoke 侧 center fan-out 的注册消息若滞留或迟到（executor gas 误配进入 LayerZero failed message 后被任何人重试），落地时 `endTime` 已过则 `MemeverseLaunchImpl.sol::registerMemeverse` revert `RegistrationExpired`，该错误不属 spoke 重打名单，由吸收路径接住——emit `MemeverseReplicationFailed`、包正常清除，无需 endpoint 侧 clear/nilify 清账；该链不再注册该 verse（部分部署，fail-closed），不再产出「注册即过期」的退化 Genesis verse；endTime 过后该 symbol 可再注册（center 以 nonce+1 生成新 uniqueId）。本链路径（§7）的 endTime 由 center 在同一交易内派生、恒为未来值，不受该界影响（前提 `minDurationDays >= 1` 的已配置态，见 [docs/spec/verse/config-matrix.md §2](config-matrix.md#2-代码可配置面当前真实生效)；durationDays 为 0 的未配置态本就属部署误配）。

## 9. fan-out 与 fee

`MemeverseRegistrationCenterUpgradeable.quoteSend` 负责累计所有目标链 fan-out 的 native fee。

规则要点：

- 本链目标 fee 为 0
- 异链目标按 LayerZero quote 累加
- 任一目标链没有 endpoint 映射会直接回退

因此一次注册成功，不只是参数合法，还要求所有目标链的 fan-out 前提成立。

### Registration gas dust semantics

`quoteRegister` / `quoteSend` 返回的是最低或预估 native fee 需求，不是所有路径都必须精确支付的统一规则。

路径差异：

- spoke/source omnichain registrar -> hub：source 链 LayerZero send 使用 `refundAddress = user/caller`，source 侧超额 native fee 可退回 caller。
- local registrar -> center：`msg.value` 必须等于转发给 center 的 `value` 参数；该转发预算可以高于 center quote。
- hub/center -> other spokes fan-out：center 要求 `msg.value >= totalFee`；每个 outbound send 使用对应目标链的 `fee`；LayerZero `refundAddress` 是 center 自身；剩余或退回 native 作为 center gas dust 留在 center。
- spoke 侧 `registerAtCenter(param, value)` 的 `value`：经 `addExecutorLzReceiveOption(gasLimit, value)` 编码为 executor native drop，成为 center 链 `lzReceive` 的 `msg.value`，即 hub 侧 fan-out 费用预算（center 要求 `msg.value >= totalFee` 的资金来源）。集成方须按 center quote 为 `value` 足额预算；`value` 过低时 center 侧以 `InsufficientLzFee` 失败——该错误属 hub 重打名单、不被吸收，包滞留待补值重投救援。
- hub 侧吸收失败时的退款闭包：退款额 = 本次投递 `lzReceive` 实际携带的 `msg.value`，收款人 = 消息内包裹的 spoke 侧付款人（hub 链 native，EVM 地址跨链相同）；退款转账被拒收时整笔回滚，包退回「已验证未执行」（fail-safe 等效 rethrow）。
- 退款额不是发包侧编码 native drop 的等价保证：LayerZero 允许任何人以任意 value 重投，注定吸收的包可被以 0 value 前跑清包——此时 `RegistrationFailed.refundAmount ≈ 0` 且无前置正常投递记录（监控形态），用户发送侧预付的 drop 不可追回。

center gas dust 不可由用户认领，只能由 owner 通过 `removeGasDust(receiver)` 清理。

前端默认应使用 quote 的精确值；只有明确需要 hub gas buffer 时才额外加 buffer，且 hub 残余不保证退回原用户。

hub → spoke fan-out 的远端执行预算由 center `registerGasLimit` 承载，定值公式为 `ceil(实测全字段封顶向量 × 1.15)`（向量：name=31B、symbol=31B、desc=255B、uri=512B、communities=6×64B、omnichainIds=31 去重后），初值 2,000,000（原 1,300,000）；尺寸上限（§3）若未来上调，本预算须按同一算术联动。

## 10. launcher 侧执行顺序

注册成功后，launcher 侧目标产品执行顺序应是：

1. 校验 `registrar` 权限，且 `polend` 与 `polSplitter` 已配置，并校验送达时刻 `endTime > block.timestamp`（过期 revert `RegistrationExpired`）
2. 通过 deployer 部署并初始化 memecoin / POL
3. 按 `omnichainIds` 配置 peer
4. 写入 verse 基础信息与反向索引
5. 在同一笔 `registerMemeverse(...)` 交易内调用 `POLendUpgradeable.registerLendMarket(verseId)`，注册 lend market，并记录 / 复制该 verse 的 `uAsset`、利率和初始状态
6. 发出 `RegisterMemeverse`
7. registrar 后续再调用 `setExternalInfo` 写入 `uri/desc/communities`

这样设计意味着：

- 注册并不是“只写一个数据库记录”
- 它会同时完成 memecoin / POL 部署初始化和 lend market 注册
- `polend` / `polSplitter` 是注册前必备前置配置
- `POLSplitterUpgradeable.initializeVerse(...)` 不在注册时执行，而是在 `Genesis -> Locked` 流程中由 launcher 调用
- `external info` 不在 `registerMemeverse(...)` 同一次函数体内写入，而是由 registrar 在后续调用中补写

## 11. POLendUpgradeable 注册 ABI 与初始化边界

POLendUpgradeable 目标产品规范以 [docs/spec/polend/README.md](../polend/README.md) 为准：

- `Launcher.registerMemeverse(...)` 同交易内只调用 `POLendUpgradeable.registerLendMarket(verseId)`
- `registerLendMarket` 从 launcher 读取 verse 的 `uAsset` 并复制当前 `defaultInterestRate`
- 注册阶段不初始化 `PT / YT`
- `POLSplitterUpgradeable.initializeVerse(...)` 只在 `Genesis -> Locked` 的四池部署流程中执行

## 12. 当前实现提醒

- 时间权威语义见 §6（已收口到 INV-11）
- Agent 在分析注册和解锁行为时，必须优先相信 center 写入值

## 13. 相关真源与证据

- [docs/spec/verse/state-machines.md](state-machines.md)
- [docs/spec/protocol.md](../protocol.md)
- [docs/spec/verse/deployment.md](deployment.md)
- [docs/spec/invariants.md](../invariants.md)
- [docs/TRACEABILITY.md](../../TRACEABILITY.md)
