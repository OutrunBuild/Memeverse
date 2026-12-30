# Memeverse 集成边界：LayerZero OApp / OFT

## 1. 范围

本文描述 Memeverse 与 LayerZero v2 的边界，不复述 LayerZero 通用协议原理。  
标签：

- `[未知]`

## 2. 使用面总览（代码落点）

- OApp 路径：
 - `MemeverseRegistrationCenterUpgradeable`（中心链 fan-out；基于 LayerZero upgradeable OApp 基座 `OAppUpgradeable`——经 remapping `@layerzerolabs/oapp-evm-upgradeable/=lib/devtools/packages/oapp-evm-upgradeable/` 引入，仅导入其 `contracts/`——`lzEndpoint` 以 immutable 烧入 implementation 构造器，升级侧由 `MemeverseRegistrationCenterUpgradeable.sol::_authorizeUpgrade` 的 endpoint 一致性守卫（`UpgradeEndpointMismatch`）保护）
 - `MemeverseRegistrarOmnichainUpgradeable`（异链向中心链注册）
 - `OutrunOApp*` 初始化基类（peer/delegate）
- OFT 路径：
 - `Memecoin`、`MemePol`（基于 `OutrunOFTInit`）
 - `MemeverseLauncherUpgradeable`（`IOFT.quoteSend/send` 分发 fee）
 - `MemeverseOmnichainInteroperation`（跨链 staking）
 - `YieldDispatcherUpgradeable`、`OmnichainMemecoinStakerUpgradeable`（compose 接收处理；staker 为 plain composer——不基于任何 OApp 基座，仅实现 compose 接收）
 - `GenesisCredit`（credit 冷启动积分桥：直接继承官方 OFT 栈 `lib/devtools/packages/oft-evm`（remapping `@layerzerolabs/oft-evm`）+ `ERC20Pausable`，非仓内 `OutrunOFTInit` 栈，数值与管理面见 §3.5）

以上为当前实现。

## 3. 边界与职责

### 3.1 peer / endpoint 映射边界

- `launcher.registerMemeverse` 时会对 memecoin/POL 执行 `IOAppCore.setPeer`。
- endpointId 通过 `LzEndpointRegistry.lzEndpointIdOfChain` 查询。
- 未配置 endpointId（返回 0）会回退注册。



### 3.2 注册跨链消息边界

- `MemeverseRegistrationCenterUpgradeable` 负责中心链注册参数校验与多链 fan-out。
- 远端回调 `_lzReceive` 要求 `_origin.sender ==` 当前配置的 registrar 指针（owner 可经 `MemeverseRegistrationCenterUpgradeable.sol::setMemeverseRegistrar` 变更的 storage 指针；OApp 基座另在进入 `_lzReceive` 前强制 `peers[srcEid] == origin.sender`，更换 registrar 须与 `setPeer` 成对执行，见 [docs/operations.md §3.1.2](../../operations.md#312-registrar-指针更换与-inbound-解锁-runbook)）。
- `MemeverseRegistrarOmnichainUpgradeable` 负责异链到中心链注册发送，gas 预算由 `registrationGasLimit` 组合。



### 3.2.1 跨链 send 守恒（无二次 mint）

OFT 遵循官方 LayerZero OFTCore 语义：`_lzReceive` mint 即终态 + `endpoint.sendCompose`，token 层不托管 compose 状态。公开 `send` 源端 burn 1X、目的端单次 mint 1X（`to = address(0)` 仅重映射到 `0xdead`），无跨链通胀路径；守恒不变量见 [docs/spec/invariants.md INV-09A](../invariants.md#inv-09a-token-burn-守恒与-oft-公开-send)。



### 3.2.2 OApp owner == delegate 的 endpoint 配置权

- token 合约（`Memecoin`/`MemePol`）继承以下 5 个 `onlyOwner` endpoint 配置 setter，部署后由 owner 直接持有该配置权：
  - `setPeer`（`src/common/omnichain/oapp/OutrunOAppCoreInit.sol::setPeer` onlyOwner）
  - `setDelegate`（`OutrunOAppCoreInit.sol::setDelegate` onlyOwner）
  - `setMsgInspector`（`src/common/omnichain/oft/OutrunOFTCoreInit.sol::setMsgInspector` onlyOwner）
  - `setEnforcedOptions`（`src/common/omnichain/oapp/OutrunOAppOptionsType3Init.sol::setEnforcedOptions` onlyOwner）—— 当前未启用：全仓（src/ + script/）该 setter 仅有定义、零生产调用，初始化器 `__OutrunOAppOptionsType3_init()` 函数体为空从不写入映射，故 `enforcedOptions` 恒空；所有 OFT 发送路径经 `combineOptions`（`OutrunOAppOptionsType3Init.sol::combineOptions`）原样透传 caller `_extraOptions`，不施加接收端选项下限、不在发送路径做 type-3 类型校验。是否启用 enforced options 由产品侧在 verse/interoperation 发送路径另行评估（跨批）。
  - `setPreCrime`（`src/common/omnichain/oapp/OutrunOAppPreCrimeSimulatorInit.sol::setPreCrime` onlyOwner）
- `initialize` 时 owner 与 delegate 均设为 launcher（`Memecoin.sol::initialize` / `MemePol.sol::initialize`），故部署后 launcher 作为 owner == delegate 持有上述 endpoint 配置权。
- 与 §3.1（`launcher.registerMemeverse` 时调 `setPeer`）相区分：§3.1 是 launcher 注册流程的即时调用，本节是 token 自身 owner == delegate 的常态配置面。



### 3.3 收益分发与 staking 边界

- Launcher fee 分发：
 - 本链治理：调用 `YieldDispatcherUpgradeable.distributeSameChain(...)` 本地直达
 - 异链治理：调用 `IOFT.send(...)` 远程发送，目标链由 LayerZero endpoint 调用 `YieldDispatcherUpgradeable.lzCompose(...)`
- Memecoin staking：
 - 本链治理：直接 deposit 到 yieldVault
 - 异链治理：OFT 发送到 `OmnichainMemecoinStakerUpgradeable`，compose 后 deposit/transfer（带委托的 256 字节帧，见 §3.6）



### 3.4 OFT 精度与 dust 边界（通用，含第三方直接 `IOFT::send`；符号锚定仓内 `OutrunOFT*` 栈，credit 路径基于官方 OFT 栈直连，见 §3.5）

- `OutrunOFTCoreInit.sol::sharedDecimals` 固定 6；18 位 `Memecoin`/`MemePol` 的 `OutrunOFTCoreInit.sol::decimalConversionRate = 10**(18-6) = 1e12`（见 `OutrunOFTCoreInit.sol::decimalConversionRate`）。
- `OutrunOFTCoreInit.sol::_removeDust` 按 `(_amountLD / rate) * rate` 截断，`OutrunOFTCoreInit.sol::_toSD` 在 `amountSD > type(uint64).max` 时 revert `AmountSDOverflowed`。`OutrunOFTCoreInit.sol::quoteOFT`/`OutrunOFTCoreInit.sol::quoteSend`/`OutrunOFTCoreInit.sol::send` 均经 `OutrunOFTCoreInit.sol::_debitView` 复用该截断。
- 亚尘 `<rate` 在 OFT 层截断为 0：直接 `IOFT::send` 会以 `amountSentLD=0`/`amountSD=0` 上链，目标链零 mint、费不退；非零 `minAmountLD` 在源端 `OutrunOFTCoreInit.sol::_debitView` 改经 `SlippageExceeded` 前置 revert（先于 burn 与费收取，费未支付）——零投递+费照付仅适用默认 `minAmountLD = 0` 的直接 send（官方栈同款限定见 §3.5）。`MemeverseOmnichainInteroperation.sol::memecoinStaking` 与 `MemeverseSettlementImpl.sol::_sendRedeemedFeesCrossChain` 已分别用 `MemeverseOmnichainInteroperation.sol::_requireNonZeroRemoteDelivery`/`ICrossChainSendErrors::DustAmount` 在源链前置拒绝，第三方直接 `send` 需自检 `amountLD >= rate`（以 `minAmountLD = 0` 调用 `OutrunOFTCoreInit.sol::quoteOFT` 返回 `amountReceivedLD == 0` 即零截断，可作判定；非零 `minAmountLD` 下亚尘 quote 先 revert `SlippageExceeded`、不返回 0）。
- 非整数倍余数尘位在直接 `send` 中不销毁、不跨链交付，留存于发送者本地余额；托管 staking 路径因先全额拉入、同 tx 退回该余数，通用 OFT 路径无借记亦无退款（详见 `docs/spec/interoperation/interoperation-details.md` §4.5-4.6）。
- `to == address(0)` 的 `OutrunOFTInit.sol::_credit` → `address(0xdead)` 重定向为 LayerZero 官方行为（`lib/devtools/packages/oft-evm/contracts/OFT.sol::_credit` 同款），跨链目标为零的资金入死址可视为销毁，见 `docs/spec/events.md`。



### 3.5 GenesisCredit 的 OFT 数值面（官方 OFT 栈直连）

- 栈归属：`GenesisCredit` 直接继承官方 OFT 栈 `lib/devtools/packages/oft-evm` 的 `OFT` 与 OZ `ERC20Pausable`（经 remapping `@layerzerolabs/oft-evm`），不继承仓内 `OutrunOFTInit`/`OutrunOFTCoreInit`；§3.4 的仓内栈符号不适用于 credit 继承链，其同族数值行为锚定官方栈符号（本节官方栈引用一律带 `lib/devtools/packages/oft-evm/contracts/` 全路径前缀）。
- 数值面（与 §3.4 仓内栈同值同族，锚定官方符号）：
 - `sharedDecimals` 默认 6（`lib/devtools/packages/oft-evm/contracts/OFTCore.sol::sharedDecimals`，`GenesisCredit` 无覆写）；18 位 token（`GenesisCredit` 未覆写 `decimals()`）下 `lib/devtools/packages/oft-evm/contracts/OFTCore.sol::decimalConversionRate = 1e12`；运维侧「禁止覆写为 18」的既有记载见 [docs/operations.md §3.12](../../operations.md#312-genesiscredit-冷启动运维)，此处引用不重述。
 - `lib/devtools/packages/oft-evm/contracts/OFTCore.sol::_removeDust` 按 `(_amountLD / rate) * rate` floor 截断；`lib/devtools/packages/oft-evm/contracts/OFTCore.sol::_toSD` 在超出 `type(uint64).max` 时 revert `AmountSDOverflowed`——18 位下即单笔 `amountLD` 达约 1.84e31（2^64 × 1e12）时触发。
 - 亚尘（`amountLD < rate`）直接 `send`：`lib/devtools/packages/oft-evm/contracts/OFTCore.sol::_debitView` 去尘后 `amountSentLD = 0`，源链 burn 0、目的链 mint 0、LayerZero 费照付不退；非零 `minAmountLD` 在同处改经 `SlippageExceeded` 前置 revert——零投递行为仅适用默认 `minAmountLD = 0` 的直接 send。
 - 非整数倍余数不销毁、不跨链交付，留存发送者本地余额（`lib/devtools/packages/oft-evm/contracts/OFT.sol::_debit` 仅 burn 去尘值）。
 - dust 通用语义与第三方自检要求同 §3.4 / `docs/spec/interoperation/interoperation-details.md` §4.6（交叉引用，不重述）；credit 路径无 `MemeverseOmnichainInteroperation.sol::_requireNonZeroRemoteDelivery` / `ICrossChainSendErrors::DustAmount` 封装守卫——该守卫仅覆盖托管 staking 与跨链费用分发路径。
- 两栈 `quoteOFT` 分歧：`quoteOFT` 返回的 `oftLimit.max` 在官方栈（credit）为当前 `totalSupply()` 动态值（`lib/devtools/packages/oft-evm/contracts/OFTCore.sol::quoteOFT`），在仓内栈为常量 `type(uint64).max * decimalConversionRate`（`OutrunOFTCoreInit.sol::quoteOFT`）。集成者做最大额/上限预检时不可假设常量，也不可把仓内栈的静态上限照搬到 credit。
- 管理面分叉：`GenesisCredit` 的 pause 为全挡——paused 时源端 `lib/devtools/packages/oft-evm/contracts/OFT.sol::_debit` burn 与目的端 `lib/devtools/packages/oft-evm/contracts/OFT.sol::_credit` mint 双向 revert（OZ `ERC20Pausable._update` 是 `_transfer`/`_mint`/`_burn` 公共 `_update` 收口上的 `whenNotPaused` 门，`GenesisCredit.sol::_update` 经 `super` 派发到它），即桥接双向皆停；owner 由 `GenesisCredit.sol` 构造器显式 `Ownable(delegate_)` 注入（plain 合约、无 initialize），与仓内栈 token initialize 时 owner == launcher 的形态不同。



### 3.6 跨链 staking 委托 compose 帧（staking delegation）

背景：远端 staking 的 compose 帧现仅 `abi.encode(receiver, yieldVault)`（64 字节），治理链 staker 只完成 vault deposit，铸造份额不带委托——vault 份额票权为 opt-in，`delegate` 仅持有人本人可激活。vault 已实现 `OutrunVotesInit.sol::delegateBySig(delegatee, nonce, expiry, v, r, s)`（EIP-712 `Delegation(address delegatee,uint256 nonce,uint256 expiry)`，ECDSA，nonce 与 permit 共享）。本节为该委托设计的唯一权威（canonical home）；摘要与运维视图见 [interoperation-details.md §4](interoperation-details.md#4-跨链-staking-路径) 与 [operations.md §3.5/§3.13.1/§3.13.2](../../operations.md#35-memecoin-staking跨链本链)，引用不重述。

**帧格式**（治理链 `lzCompose` 接受的内层 payload，即 76 字节 OFT compose header 之后的部分）：

| 内层长度 | 布局 | 语义 |
| --- | --- | --- |
| 64 字节（legacy） | `abi.encode(receiver, yieldVault)` | 既有帧，无委托，行为不变 |
| 256 字节（委托帧） | `abi.encode(receiver, yieldVault, delegatee, nonce, expiry, v, r, s)` | 携带 receiver 已签名的委托授权；固定布局、无动态类型，word 按固定偏移原样读取（偏移相对完整 OFT compose 帧，含 76 字节 header）：receiver `[76:108]`、yieldVault `[108:140]`、delegatee `[140:172]`、nonce `[172:204]`、expiry `[204:236]`、v `[236:268]`、r `[268:300]`、s `[300:332]` |

其余长度仍 revert `MalformedComposeMsg`。

**源链入口**（`MemeverseOmnichainInteroperation`）：

- `memecoinStakingWithDelegation(memecoin, receiver, amount, delegatee, nonce, expiry, signature)`（payable）：与 `memecoinStaking` 除 compose 载荷（256 字节委托帧）与 compose gas 预算（下条的独立 `omnichainStakingDelegationGasLimit`）外完全同构的免许可入口——同一路由查找、LayerZero options、exact-fee 规则、零截断 dust 前置守卫、余数同交易退款与 `OmnichainMemecoinStaking` 事件。
- 源链 fail-fast（先于任何 token 移动）：`signature` 必须 65 字节（`InvalidSignatureLength`）、`v` 必须 27 或 28（`InvalidSignatureV`）、`expiry` 必须大于 `block.timestamp`（`DelegationExpired`），外加既有非零输入检查。
- 同链路由 revert `DelegationRequiresRemoteRoute`（同链持有人直接对 vault `delegate`，无需签名）。
- `quoteMemecoinStakingWithDelegation(memecoin, receiver, amount)`：按 256 字节 payload 报价；同链路由与 send 同检查、同样 revert `DelegationRequiresRemoteRoute`（报价只对实际可发起的发送定价）。既有 `memecoinStaking` / `quoteMemecoinStaking` 不变（仍 64 字节帧；quote 同链返回 0 的既有行为不变）。
- 独立 compose gas 预算：新状态 `uint128 public omnichainStakingDelegationGasLimit` 仅用于委托路径的 compose options；由构造器末位新增参数注入默认值（部署脚本基准常量 `MemeverseScript.s.sol::STAKING_DELEGATION_COMPOSE_GAS_LIMIT`），仅 owner 可经新 `setDelegationGasLimit(uint128)` 调整（必须 > 0，emit `SetDelegationGasLimit`）。既有 `setGasLimits`、`oftReceiveGasLimit` 与 `omnichainStakingGasLimit` 不变，legacy 路径费用不变。

**治理链处理**（`OmnichainMemecoinStakerUpgradeable.sol::lzCompose`）：接受内层 64 或 256 字节。256 字节帧的处理顺序：

1. 既有 deposit 落地在前（防御栈不变：CEI 单次解析互斥、精确授权与清零、token↔vault 绑定）。`receiver` 与 `yieldVault` 两个 word 沿用与 64 字节帧完全相同的干净位规则：`receiver` word 高位脏 → `ComposeRejected` 消费并直接返回，不进入委托段、不发任何委托事件；`yieldVault` word 高位脏 → 视同 vault 缺失，走第 5 步的 fallback；两 word 均干净才可能进入委托段，第 3 步的「签名者 == `receiver`」比较使用截断后的干净 `receiver` 地址。
2. deposit 成功后，staker 先自行校验原始委托 word：`delegatee` word 高 160 位必须为零、`v` word 必须恰为 27 或 28、`s` word 不得超过 `secp256k1n / 2`——任一不满足即不委托。随后 staker 用**不 revert 的恢复原语**自行恢复签名者：OZ `ECDSA.tryRecover`，任何 recover error 与 `address(0)` 结果（如 `r == 0` 或不成立的三元组）一律收敛为「签名者 ≠ `receiver`」。staker 自行验签处不得使用会 revert 的 OZ `ECDSA.recover`——它在预编译返回零地址时 revert `ECDSAInvalidSignature`，会把本应 fail-soft 的无效签名变成整笔 compose 回滚。
3. 恢复签名者必须等于 `receiver`（digest 由 vault 的 `IERC20Permit.DOMAIN_SEPARATOR()` 与 `Delegation` typehash 构造）——不等则不委托；相等则 `IVotes(yieldVault).delegateBySig(delegatee, nonce, expiry, v, r, s)`，该调用在 try/catch 内、以常量 `DELEGATION_GAS_CAP` 的有界 gas 津贴执行；`delegateBySig` 内部的 OZ `ECDSA.recover`（会 revert）与 expiry / nonce 检查都落在这个 try/catch 之内。`DOMAIN_SEPARATOR()` 的外部读取同样不得让 compose 回滚：包在 try/catch 内，读取失败按委托失败处理。
4. fail-soft：任何委托失败——签名无效/过期、nonce 已用、签名者 ≠ `receiver`、委托 word 畸形（如 delegatee word 高位脏、v word 非 27/28）、津贴内 OOG——都不回滚、不阻塞已完成的质押结算，emit `OmnichainMemecoinDelegationFailed(bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver)`；成功 emit `OmnichainMemecoinDelegated(bytes32 indexed guid, address indexed memecoin, address yieldVault, address indexed receiver, address delegatee)`。两事件先于同帧的 `OmnichainMemecoinStakingProcessed` 发出。
5. vault 缺失（既有 fallback）：与今日一致释放裸币给 receiver、不委托，随后 emit `OmnichainMemecoinDelegationFailed`（`yieldVault` 报 `address(0)`），再 emit `OmnichainMemecoinStakingProcessed`。

`settlePendingCompose` 不变（仍为受益人本人的裸币释放路径）。staker 仅以帧内 receiver 自己签名的授权提交委托——不验签不委托、验签人必须是 receiver。

**接口与部署**：

- `IMemeverseOmnichainInteroperation` 新增上述两函数、错误 `InvalidSignatureLength` / `InvalidSignatureV` / `DelegationExpired` / `DelegationRequiresRemoteRoute` 与事件 `SetDelegationGasLimit`；`IOmnichainMemecoinStaker` 新增 `OmnichainMemecoinDelegated` / `OmnichainMemecoinDelegationFailed` 两事件与帧描述；`IMemecoinYieldVault` 不改——staker 经 vault 已实现的 OZ 接口触达既有函数：`IVotes.delegateBySig`（`@openzeppelin/contracts/governance/utils/IVotes.sol`，与 `OutrunVotesInit.sol::delegateBySig` 同签名）与 `IERC20Permit.DOMAIN_SEPARATOR`（`@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol`）。
- 部署脚本 `MemeverseScript.s.sol` 新增命名常量 `STAKING_DELEGATION_COMPOSE_GAS_LIMIT` 与新构造器实参。interoperation 为构造器部署（非可升级），该行为以新部署代际发布；**升级顺序规则：任何源链发送 256 字节帧之前，治理链 staker 必须先完成升级/重部署**——旧 staker 对非 64 字节帧 revert `MalformedComposeMsg`，消息滞留 endpoint 队列直到受益人经 `settlePendingCompose` 释放。
- staker 侧改动不新增存储槽：`outrun.storage.OmnichainMemecoinStaker` ERC-7201 命名空间的布局不变（`localEndpoint` 与 `composeStates` 两个字段原样），UUPS 升级布局安全；`DELEGATION_GAS_CAP`、`secp256k1n / 2` 与 `Delegation` typehash 均为常量、不占存储。
- 实现位置：`src/interoperation/MemeverseOmnichainInteroperation.sol::memecoinStakingWithDelegation` / `::quoteMemecoinStakingWithDelegation` / `::setDelegationGasLimit` / `::_remoteStake` / `::_buildStakingSendParam`；`src/interoperation/OmnichainMemecoinStakerUpgradeable.sol::lzCompose` / `::_delegateAfterDeposit`；常量 `OmnichainMemecoinStakerUpgradeable.sol::DELEGATION_GAS_CAP`、`MemeverseScript.s.sol::STAKING_DELEGATION_COMPOSE_GAS_LIMIT`。

## 4. 安全与执行约束

- compose 回调授权：
 - 见 [docs/spec/access-control.md §3](../access-control.md#3-边界矩阵源码锚点)（`YieldDispatcherUpgradeable.distributeSameChain` 仅 `memeverseLauncher`；远端 `YieldDispatcherUpgradeable.lzCompose` 由 LayerZero endpoint 调用且仅 `localEndpoint`；`OmnichainMemecoinStakerUpgradeable.lzCompose` 仅 `localEndpoint`）
- compose 回调授权精确额度（无无限授权）：
 - `OmnichainMemecoinStakerUpgradeable.lzCompose` deposit 分支对 message 解码出的 `yieldVault` 仅授予精确 `amount` 的 memecoin 授权（`_safeApprove(memecoin, yieldVault, amount)`），不授无限额度——与 `YieldDispatcherUpgradeable._settleToContract` 的精确授权模式一致（其 MEMECOIN 分支与 staker 防御栈同构，见下条）；精确授权封顶仅对真实桥接帧有语义——伪造帧（`sendCompose` 按 msg.sender 键控）的 amountLD 由攻击者自选、可至 `type(uint256).max`（`approve(max)` 无限授权），但伪造帧 token 键恒为攻击者自有地址、无限授权只覆盖其自有资产，无第三方暴露；fallback（vault 无 code 直接 transfer）与 `settlePendingCompose`（push 给 receiver）路径不涉及 vault 授权。
 - 防御对象：compose message 由免许可 OFT send 构造，`yieldVault` 地址虽经下述 token-vault 绑定校验（`asset() == memecoin`），但恶意合约可谎报 `asset()` 绕过该校验，故 vault 地址仍不可信；无限授权会把 staker 托管余额（含他人滞留资金）暴露给任意 message 指定地址，精确额度把损失封顶为本次 `amount`——与绑定校验构成两层防御（绑定拦截配对错误，精确授权封顶谎报资产的恶意 vault）。
 - 锚点：`src/interoperation/OmnichainMemecoinStakerUpgradeable.sol::lzCompose`、`src/common/token/TokenHelper.sol::_safeApprove`、`src/verse/YieldDispatcherUpgradeable.sol::_settleToContract`。
- deposit 分支 token↔vault 绑定（新增）：
 - `OmnichainMemecoinStakerUpgradeable.lzCompose` deposit 分支在授权/存款前校验 `require(IMemecoinYieldVault(yieldVault).asset() == memecoin, TokenVaultMismatch())`——投递 token 必须等于 vault 自身资产，伪造 (token, vault) 配对（如伪造 token + 真实 vault）在资金移动前 revert，伪造 token 无法驱动真实 vault 从 staker 拉取真实资产。
 - 防御对象：compose 消息可被免许可构造、`_from`/`yieldVault` 由消息全权决定；绑定把“消息命名什么”与“vault 实际拉取什么”强制一致，与精确授权（封顶单次 pull）构成两层防护。
  - dispatcher 同款：`YieldDispatcherUpgradeable._settleToContract` MEMECOIN 分支在 approve 前同样校验 `require(IMemecoinYieldVault(receiver).asset() == token, TokenVaultMismatch())`（同 selector）——与 staker 构成同构两层防御（绑定 + 精确授权），防御栈分化已消除（dispatcher 侧不再依赖“预存授权”不变量，伪造 (fakeToken, realVault) 帧在资金移动前具名 revert）。
 - 锚点：`src/interoperation/OmnichainMemecoinStakerUpgradeable.sol::lzCompose`、`src/verse/YieldDispatcherUpgradeable.sol::_settleToContract`、`src/yield/interfaces/IMemecoinYieldVault.sol::asset`、`src/interoperation/interfaces/IOmnichainMemecoinStaker.sol` 与 `src/verse/interfaces/IYieldDispatcher.sol`（均 `TokenVaultMismatch`）。
- 已投递未执行 compose 的兜底结算（token 层不再托管 compose 状态，兜底结算由 composer 自托管）：
 - OFT 合约 `_lzReceive` 遵循官方 LayerZero OFTCore 语义：mint 即终态 + `endpoint.sendCompose`，token 层不托管 compose 状态。
 - 每个 composer（`YieldDispatcherUpgradeable` / `OmnichainMemecoinStakerUpgradeable`）维护 `ComposeState{None,Settled,Released}` 互斥状态 + `settlePendingCompose(token, guid, message)` 入口，权限分列：`YieldDispatcherUpgradeable.settlePendingCompose` permissionless（接收方从 `message` 解码、不可篡改）；`OmnichainMemecoinStakerUpgradeable.settlePendingCompose` 仅接收人可调（`msg.sender == receiver`，receiver 从 hash 绑定的 `message` 解码），防第三方在 `lzCompose` 前 front-run 抢占导致用户 stake 无法入 vault 的 DoS。
 - `settlePendingCompose` 用 endpoint 公开 `composeQueue` 证明投递真实性（非零 = 已投递，`!= RECEIVED_MESSAGE_HASH` = lzCompose 未执行）+ `keccak256(message) == queueHash` 证明 message 真实性；接收方从 message 显式解码，调用者不可篡改。
 - `settlePendingCompose` / `MemecoinYieldVault.reAccumulateYields` 的 `message` 参数与目标链 composer 的 `ComposeSent` 事件 `message` 字段逐字节一致（由 `OutrunOFTCoreInit::_lzReceive` 经 `endpoint.sendCompose` 触发，即 `OFTComposeMsgCodec::encode` 的完整字节，布局 `[nonce(8)][srcEid(4)][amountLD(32)][composeFrom(32)][composeMsg]`）；恢复操作按 `guid` 过滤 `ComposeSent` 事件（`to` = 对应 composer、`from` = asset OFT、`index` = 0），原样拷贝 `message` 字段传入即可（注意：`ComposeSent` 字段均非 indexed，raw RPC 无法按 guid/to/from 做 topic 过滤，检索细节见 [docs/operations.md §3.13 步骤 1](../../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)）；`ComposeSent` 的 `to` 即 compose 实际投递的 dispatcher（`reAccumulateYields` 的 `dispatcher` 参数取该值；vault 不存储 dispatcher，launcher `setYieldDispatcher` 旋转后须传 compose 实际所在的历史/当前 dispatcher），无需逐字段手工重组。
 - `YieldDispatcherUpgradeable.settlePendingCompose` 结算直接复用正向 `_settle`（单一事实源）：非合约 receiver（EOA / 未部署地址，含 `address(0)`）不按 tokenType 分流（旧：MEMECOIN → burn、UASSET → `protocolTreasury`），非零金额在 `_settleToContract` 直接调用处 fail closed revert（无具名错误；MEMECOIN 经 `asset()` 空返回 ABI-decode revert、UASSET 经 `_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 EXTCODESIZE 检查 revert）——整笔交易回滚、CEI 写入回滚、`composeStates` 保持 `None`、endpoint 队列 pinned，receiver 落码后重试走 `_settleToContract` 正常结算（帧可愈，不终态消费）；越界 TokenType 在 `abi.decode` 解码边界即被拒绝（空数据回退，先于 `_settle`）；`_settle` 内的 `InvalidTokenType` 分支为当前不可达防御性 backstop——三个入口均前置过滤（`lzCompose` 经 `_parseCompose` 以 `ComposeRejected` 消费、`distributeSameChain` 经外部 calldata 解码、`settlePendingCompose` 经 `abi.decode`）；合约 receiver 按 tokenType 走 approve+pull（UASSET→governor `receiveTreasuryIncome`（pull + `treasuryBalances` 记账）、MEMECOIN→yieldVault `accumulateYields`（pull + `totalAssets` 记账））；`OmnichainMemecoinStakerUpgradeable.settlePendingCompose` 原币直接 push 给 receiver（`_transferOut`）。
 - `lzCompose` 与 `settlePendingCompose` 经 `composeStates`（按 (token, guid) 键控）单向迁移互斥（None→Settled 或 None→Released，不可逆）；键控绑定真实桥接 token，防止攻击者用伪造 token 地址写自己的 `composeQueue` 槽后烧毁真实 guid 的互斥锁；endpoint 的 `RECEIVED_MESSAGE_HASH` 作纵深防御（`AlreadyExecuted` 分支在正常路径下不可达——`composeStates` 先于它拦截，仅理论窗口覆盖）；`composeStates` 置位先于外部调用（CEI）；`composeStates == Released` 后 `lzCompose` 幂等放行（no-op），使 endpoint 状态机收敛到 `ComposeDelivered` 终态。
- replay 防护：
 - composer `composeStates` 互斥（权威）+ endpoint 原生 `lzCompose` 的 `LZ_ComposeNotFound` 防重放。
- 费用约束：
 - 跨链分发与跨链 staking 要求 `msg.value` 与 quote 精确相等（不是"大于等于"），见 [docs/spec/invariants.md INV-06](../invariants.md#inv-06-远端分发与远端-staking-要求-msgvalue-精确匹配报价)；注册路径有意为 `>=`：`MemeverseRegistrationCenterUpgradeable.registration`（center 侧 `MemeverseRegistrationCenterUpgradeable.sol::_omnichainSend` `msg.value >= totalFee`，按报价精确花费、多付滞留 center、可经 `removeGasDust` 回收，退款地址 `address(this)`）与 `MemeverseRegistrarOmnichainUpgradeable.registerAtCenter`（spoke 侧 `MemeverseRegistrarOmnichainUpgradeable.sol::registerAtCenter` `msg.value >= lzFee`，多付由 endpoint 以 `refundAddress=msg.sender` 直退），hub 经 `MemeverseRegistrarAtLocal.registerAtCenter`（`MemeverseRegistrarAtLocal.sol::registerAtCenter` `msg.value == value` 转发，残差按其 NatSpec 作 gas dust 处理）

以上均为当前实现。

## 5. 与本仓库外系统的边界

- DVN、消息库、endpoint 级配置由链外部署与 LayerZero 基础设施决定。`[未知]`
- 各链实际 endpoint 地址、EID 与 peer 配置最终值不在仓库内固定。`[未知]`

## 6. 注册时间单位语义

- 注册“天数”换算：`RegistrarAtLocal.quoteRegister` 读取 `RegistrationCenter.DAY`；最终写入以中心链为准，中心写入固定 `unlockTime = endTime + FIXED_LOCKUP_DURATION`（时间权威不变量见 [docs/spec/invariants.md](../invariants.md#inv-11-注册时间权威值来自注册中心写入) INV-11；DAY / FIXED_LOCKUP_DURATION 数值见 [docs/spec/verse/config-matrix.md §3](../verse/config-matrix.md#3-代码常量不可变面常被当作默认配置)）。
