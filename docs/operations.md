# Memeverse 运维语义（Operator / Keeper Runbook）

## 1. 说明

本文是 Product Truth 层内的 approved 运维规则与操作手册（Operator / Keeper Runbook），规定应然的运维操作口径，不定义链下组织流程。文中显式标注为“描述性背景（context/rationale）”的实现观测与实测数据仅作背景与可追溯性引用，不构成规范要求；实现现状与验证证据见 [docs/IMPLEMENTATION_EVIDENCE.md](IMPLEMENTATION_EVIDENCE.md)。  
文档分层、规范文本与代码引用校验、冲突状态机与 ADR 机制见 [docs/ARCHITECTURE.md §2](ARCHITECTURE.md)。

## 2. 角色与职责边界

- `owner`：改配置、地址指针调整。
- `keeper/executor`：推进阶段、触发 fee 分发并领取执行奖励。
- 任意用户：参与 Genesis/Preorder、领取、赎回、staking。
- registrar/center：注册链路入口与跨链 fan-out。

## 3. 核心操作语义

### 3.1 注册（本地或异链发起）

1. 先 quote，再提交：
 - 本地路径：`MemeverseRegistrarAtLocal.quoteRegister(...)` -> `registerAtCenter(...)`
 - 异链路径：`MemeverseRegistrarOmnichainUpgradeable.quoteRegister(...)` -> `registerAtCenter(...)`
2. 中心链 `registration(...)` 成功后会：
 - 校验参数与 symbol 锁
 - 生成 `uniqueId/endTime/unlockTime`
 - 对目标链本地调用或 LZ 发送
3. 成功信号：
 - `Registration`
 - 目标链完成后 `RegisterMemeverse` + `SetExternalInfo`

补充说明：

- `SetExternalInfo` 中 `uri` 和 `description` 采用增量覆盖语义（空字符串不覆盖旧值）。`communities` 数组中，空数组不触发任何操作，但数组内的空字符串会删除对应索引的条目——调用时需确保非目标位置传入现有值而非空字符串。

失败要点：本地路径失败同步 revert（symbol 未解锁、uAsset 未支持、`msg.value` 不足、目标链 endpointId 未配置、`uri`/`communities` 尺寸超限），用户由交易回滚天然收回 `msg.value`；跨链 hub 侧失败按选择性 catch 路由——空 reason（OOG 嫌疑）与重打名单 `{InsufficientLzFee, EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput}` 原样上抛、包滞留待补 gas/补条件重投救援，其余错误（含尺寸超限 `InvalidLength`、decode 失败、未知 selector、`Panic`）吸收——emit `RegistrationFailed` + 退款本次投递 value 给 spoke 侧付款人 + 包清除；远端 fan-out 送达时 endTime 已过（revert `RegistrationExpired`）由 spoke 侧吸收（emit `MemeverseReplicationFailed`，无退款），见 §3.1.1 runbook。

#### 3.1.1 新 uAsset 冷启动（onboarding）

新 uAsset 接入需要四个登记面，顺序敏感；统一入口为部署脚本 `MemeverseScript.s.sol::onboardUAsset`，脚本按 fail-closed 顺序写入并在每步后断言，任一漏配在部署/注册前失败，而不是用户注册时才 revert。

1. launcher 面：`MemeverseLauncherUpgradeable.sol::setFundMetaData`（onlyOwner，先校验 `_uAsset != address(0)` 否则 `ZeroInput`，再调用 `IERC20Metadata(_uAsset).decimals() == 18` 否则 `IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`，无代码地址在 `decimals()` 外调处 fail closed；并校验 `minTotalFund` / `fundBasedAmount` 的 `ZeroInput` / `FundBasedAmountTooHigh` / `VirtualAssetsTooLow`）。漏配 → 注册路径 `MemeverseLaunchImpl.sol::registerMemeverse` 在 `fundMetaData.minTotalFund/fundBasedAmount` 为 0 时 revert `ZeroInput`，注册事务注册前 fail-fast。
2. POLendUpgradeable 面：`POLendUpgradeable.sol::setMaxSettlementDustReserve`（onlyOwner；`maxReserve == 0` 被 setter 以 `ZeroInput` 拒绝，其"未配置"哨兵语义由 `POLendUpgradeable.sol::registerLendMarket` / `_debtCapacity` / `fundSettlementDustReserve` 复用，不存在"已配置但禁用"状态）。漏配 → `POLendUpgradeable.sol::registerLendMarket` revert `InvalidConfig`，该调用发生在 `MemeverseLaunchImpl.sol::registerMemeverse` 内 token 部署之后、同一条注册事务里，注册事务本身（含已部署 token 克隆）原子回滚成立，但后果分两支——本链分支（`MemeverseRegistrationCenterUpgradeable.sol::_omnichainSend` 的 eid==0 同步回调 `MemeverseRegistrarAtLocal.sol::localRegistration`，与 center 侧 symbol/nonce 写同事务）任一 revert 整笔回滚、零残留、可干净重试；远端 fan-out 分支 center 事务已独立提交（nonce 已消耗、symbol 锁定至 endTime、该目标链 fan-out native 费已付且 LayerZero `refundAddress` 为 center 自身），远端投递 revert `InvalidConfig` 不属 spoke 重打名单——投递即吸收：emit `MemeverseReplicationFailed`、包清除，无重试落地路径，补配只惠及后续新注册（恢复路由详见下方远端注册失败恢复 runbook）。
3. 可选 credit 面：`GenesisCreditRegistry.sol::deployCredit`（onlyOwner，per-uAsset CREATE3，同 uAsset 重复部署 revert）——仅启用 credit path 时执行；`deployCredit` 后同一步内须注册 `POLendUpgradeable` 为该 credit 的 sink（`GenesisCredit.sol::setCreditSink(POLEND, true)`，owner-only）并读回断言（`isCreditSink(POLEND) == true` 且 `creditSinkCount > 0`）。脚本路径前置条件：credit owner（`deployCredit` 的 `delegate` / 后续 owner）必须等于脚本 broadcaster（`owner`），不等时 fail-closed（`CREDIT_SINK_OWNER_NOT_READY`），由 credit owner 手动补注册 sink 后重跑 `onboardUAsset`（该步幂等：重复注册同一标志不发事件、计数不变）。漏配后果分两层：未部署 credit 时 `leveragedGenesisWithCredit` revert `NoCreditForUAsset`（普通 genesis 路径不受影响）；已部署但未注册 sink 时空 sink 集使一切 mint（含分发领券与 OFT 入站）revert `CreditSinksNotConfigured`，credit 路径整体停机直至补注册。
4. center 面（**最后**开启，完成标志）：`MemeverseRegistrationCenterUpgradeable.sol::setSupportedUAsset(uAsset, true)`（onlyOwner）。漏配 → 注册参数校验 `MemeverseRegistrationCenterUpgradeable.sol::_registrationParamValidation` 在 `supportedUAssets[uAsset]` 未配置时 revert `InvalidUAsset`，注册直接被拒；前三步 readiness 断言通过前不得开启。

补充说明：

- **描述性背景（context/rationale）**：四个面全是 onlyOwner setter，无任何自动接线，遗漏只能在部署/注册时暴露；原子回滚与零残留仅本链分支成立，远端 fan-out 分支 center 侧残留为 nonce 消耗 + symbol 锁至 endTime + 该目标链 fan-out 费，恢复路径见下方 per-chain readiness 闸门与重试条目。
- **描述性背景（context/rationale）**：脚本 readiness 断言复用 canonical 对（UETH/UUSD）的 `_requireFundMetaDataReady` / `_requireReserveReady` 语义，泛化到任意 uAsset；`setMaxSettlementDustReserve` 仅经 `onboardUAsset` 脚本路径写入，带外部署易漏配，是冷启动漏配的高发面。
- swap readiness 前置：`MemeverseScript.s.sol::onboardUAsset` 在 owner / registration-center 检查之后、任何 onboarding 写入（fund metadata、dust reserve、credit、whitelist）之前调用 `MemeverseScript.s.sol::_requireSwapReady(MEMEVERSE_SWAP_ROUTER, MEMEVERSE_UNISWAP_HOOK)`，因此 hook / router / facets / lens / Referral Registry 绑定未就绪时新 uAsset 无法被白名单（保留的具名错误含 `HOOK_FLAGS_NOT_READY` / `LAUNCHER_ROUTER_NOT_READY` / `LAUNCHER_HOOK_NOT_READY` / `ROUTER_HOOK_NOT_READY` / `HOOK_LAUNCHER_NOT_READY` / `HOOK_POOL_INITIALIZER_NOT_READY` / `ROUTER_POOL_MANAGER_NOT_READY` / `SWAP_FACET_POOL_MANAGER_NOT_READY` / `DYNAMIC_FEE_FACET_POOL_MANAGER_NOT_READY` / `SETTLEMENT_FACET_POOL_MANAGER_NOT_READY` / `LENS_POOL_MANAGER_NOT_READY` / `FACETS_NOT_DISTINCT` / `REFERRAL_REGISTRY_HOOK_NOT_READY` 等；（描述性背景（context/rationale）：代码存在性不再单独预检，codeless 合约地址在 `_readAddress` 读回/接口探针（对其发起调用）处 fail closed）；仅做地址等值比较的配置项须由部署清单人工保证）；`MEMEVERSE_SWAP_ROUTER` 与 `MEMEVERSE_UNISWAP_HOOK` 两个可选 env pin 由该入口的 `_loadReadinessEnv` 装载。owner / registration-center 检查中的 `MemeverseScript.s.sol::_requireRegistrationCenterReady` 在该路径新增最小 registry 接口探针（`MemeverseScript.s.sol::_readLzEndpointIdOfChain(uint32(block.chainid))` 对 registry 的 `lzEndpointIdOfChain(uint32)` 直接 staticcall，要求成功且返回 >= 32 字节，失败错误串 `REGISTRY_PROBE_CALL_FAILED`；（描述性背景（context/rationale）：不是 `address.code.length` 预检，不新增具名错误）），因此 codeless / revert / 缺 selector 的 registry 在任何 onboarding 写入前即 fail closed；完整 registry 全链对内容探针与本地 EID 锚点（`MemeverseScript.s.sol::_requireRegistryPairsReady`）、endpoint 能力探针与五个 implementation 指针码检/读回仍为 `_requireDeploymentReady` 侧 carve-out，不在该路径触发。
- per-chain readiness 闸门：`MemeverseScript.s.sol::checkPerChainRegistrationReadiness(address[] calldata uAssets)` 只读入口，可在任意 fan-out 目标链独立运行（不经 `MemeverseScript.s.sol::_requireRegistrationCenterReady`，center 单链部署不影响其可用性），断言 canonical UETH/UUSD 与入参数组并集中每个 uAsset 的 `POLendUpgradeable.sol` settlementDust maxReserve 非零与 launcher fundMetaData 可用（远端链上没有 supportedUAssets 白名单的链上枚举真源，可查集恰是该并集），并复用 `MemeverseScript.s.sol::_requireDeploymentReady` 的 registry 全链对内容探针（与部署就绪侧共享 helper `MemeverseScript.s.sol::_requireRegistryPairsReady`，共享探针镜像部署就绪侧对应项），并对 launcher 接线做全量身份读回——`memeverseRegistrar` / `memeverseProxyDeployer` / `yieldDispatcher` / `polSplitter` / `lzEndpointRegistry` 五个指针经 `getLauncherContracts()` typed decode 读回，`polend` 经保留 direct getter `polend()` 读回（polend 不在 `LauncherContracts` 内），六个指针逐一与对应 env pin 比对（错误串族 `LAUNCHER_*_NOT_READY`，与 `MemeverseScript.s.sol::_requireDeploymentReady` 共享 helper `MemeverseScript.s.sol::_requireLauncherWiringReady`，共享探针镜像部署就绪侧对应项），其中 registrar 指针在该 per-chain 闸门另保留 registrar 地址码检（`REGISTRAR_CODE_NOT_READY`）——（描述性背景（context/rationale）：该检查是正当的语义/存在性闸门，并非仅把既有 revert 改名的 label-only 预检：registrar 是 payable 注册入口（`MemeverseRegistrarOmnichainUpgradeable.registerAtCenter`），launcher ACL 消费 registrar 地址，该 per-chain 路径没有后续 registrar staticcall 读回（不同于 `_requireDeploymentReady` 依赖后续 registrar `MEMEVERSE_LAUNCHER()` staticcall 读回 fail closed 覆盖）；若无此存在性检查，「launcher 接线 + env pin 同指 codeless 预测地址」会穿透 per-chain 闸门并允许白名单打开，用户对该 codeless 地址发起 payable 注册调用在 EVM 中静默成功（无代码执行、不发送注册、`msg.value` 滞留）而非 revert，该检查阻止开放该静默成功态；`_requireDeploymentReady` 侧的重复 registrar 码检已移除，部署就绪由后续 registrar `MEMEVERSE_LAUNCHER()` staticcall 读回覆盖）。探针范围差异：镜像对应关系仅限共享 helper——registry 全链对内容探针与本地锚点（`MemeverseScript.s.sol::_requireRegistryPairsReady`）、五个烘焙 implementation 指针（`MemeverseScript.s.sol::_requireBakedImplementationPointersReady`）、canonical 对（`MemeverseScript.s.sol::_requireCanonicalPairReady`）与六指针 launcher 接线（`MemeverseScript.s.sol::_requireLauncherWiringReady`），外加 per-chain 闸门保留的上述 registrar 存在性检查；部署闸门专属、不在 per-chain 闸门内的探针包括 staker / dispatcher `localEndpoint()` 读回、launcher `owner()` 读回、interoperation `LZ_ENDPOINT_REGISTRY()` 读回、registrar / proxyDeployer / yieldDispatcher 的 launcher 反向指针、POLEND / POLSPLITTER 反向指针、endpoint 能力探针与 swap readiness。六个指针全部在该链被注册路径（registrar ACL、polend 的 registerLendMarket）或启动生命周期接线（克隆派生、Locked 后 fee 分发、launch 接线、eid 解析）真实消费，身份读回闭环 launcher/pin 跨会话漂移，同时断言五个烘焙 implementation 指针经 `MemeverseScript.s.sol::_requireBakedImplementationPointer` 读回校验（实现指针码检错误串 `MEMECOIN_IMPLEMENTATION_CODE_NOT_READY` / `POL_IMPLEMENTATION_CODE_NOT_READY` / `VAULT_IMPLEMENTATION_CODE_NOT_READY` / `GOVERNOR_IMPLEMENTATION_CODE_NOT_READY` / `INCENTIVIZER_IMPLEMENTATION_CODE_NOT_READY` 前置 + 身份读回错误串族 `PROXY_DEPLOYER_*_IMPLEMENTATION_NOT_READY`；（描述性背景（context/rationale）：codeless template 会允许 void delegatecall 静默成功，码检保留））——（描述性背景（context/rationale）：launcher sibling（`launchImpl` / `settlementImpl` / `liquidityImpl` / `feePreviewReader`，经 `getLauncherContracts()` 读回）不再做代码存在性码检，launcher sibling 码检 helper 及对应具名错误已删除，改由部署清单人工保证地址正确性、运行时/调用点 fail closed）——即 gate-green 覆盖该链「注册配置 + 启动生命周期接线」两面前置；入口内部经 `MemeverseScript.s.sol::_loadReadinessEnv` 装载 env 并经 `MemeverseScript.s.sol::_chainsInit` 填充链表，standalone 运行须提供 readiness 条目所列全部必需 env（含四链（四组）endpoint/EID env 与五个 implementation pin）；顺序契约：该闸门针对远端 fan-out 目标链；center 链自身由 `MemeverseScript.s.sol::onboardUAsset` 的逐步读回断言与 `MemeverseScript.s.sol::openSupportedUAssetsAfterReadiness` 的 readiness 覆盖（含 canonical 对 reserve/fundMetaData 检查）；所有 fan-out 目标链该入口全绿后，才允许在 center 链开 `MemeverseRegistrationCenterUpgradeable.sol::setSupportedUAsset` 白名单（`MemeverseScript.s.sol::onboardUAsset` 的 whitelist-last 完成标志语义在多链维度的推广）。
- 远端注册失败恢复 runbook：远端 fan-out 落点（`MemeverseRegistrarOmnichainUpgradeable.sol::_lzReceive` 经仅合约自身可调用的外部自调用 `registerMemeverseFromLz` 调 `MemeverseLaunchImpl.sol::registerMemeverse`）revert 按选择性 catch 路由分两支。重打名单 `{EnforcedPause, LaunchImplNotSet, PermissionDenied, ZeroInput, InvalidOmnichainId}` 与空 reason（OOG 嫌疑）→ 原样上抛，失败以 LayerZero failed message 滞留、可重投救活：owner 补条件（unpause / `setLaunchImpl` 补接线 / launcher ACL 与 fundMetaData 补配置 / endpoint registry 补链映射）后，任何人可带足 gas/value 经 LayerZero 重试令该消息落地。其余错误（含 `InvalidConfig`、未知 selector、`Panic`）→ 默认吸收：emit `MemeverseReplicationFailed(bytes32 indexed guid, bytes reason, string symbol)`、包正常清除（fan-out 消息不附带 value，无退款），补配只惠及后续新注册。若送达时 `endTime <= block.timestamp`（已过或恰到期），`MemeverseLaunchImpl.sol::registerMemeverse` revert `RegistrationExpired`（endTime 冻结在 `MemeverseParam`），该错误属 spoke 吸收集——吸收发事件、包正常清除，无需 endpoint 侧 clear/nilify 清账，该链不注册该 verse（部分部署，fail-closed），也不产出「注册即过期」的退化 Genesis verse；endTime 后该 symbol 可再注册（`MemeverseRegistrationCenterUpgradeable.sol::registration` 以 nonce+1 生成新 uniqueId）。hub 侧对称吸收（`RegistrationFailed` + 退款）的监控：退款额 = 本次投递实际携带 value，注定吸收的包可被任何人以 0 value 前跑清包——`RegistrationFailed.refundAmount ≈ 0` 且无前置正常投递记录即为该形态，用户预付 native drop 不可追回，按事件监控告警。
- 升级约束（fan-out 消息格式兼容）：任何改动 `MemeverseRegistrationCenterUpgradeable.sol::_omnichainSend` 消息格式（`MemeverseParam` 布局或编码方式）的 UUPS 升级，必须与 spoke 侧 `MemeverseRegistrarOmnichainUpgradeable` 的协调升级同批评估——spoke 侧 `_lzReceive` 的 decode 在 try 之外，decode 失败整包上抛而非吸收，格式不兼容的 fan-out 消息会在 spoke 侧永久滞留（只能 clear/nilify 逐条清账）；spoke registrar 自身已 UUPS 化（原地升级、家族地址不变），格式变更必须同批升级两侧或保持向后兼容，不得单侧先行。
- credit 面（`deployCredit`）与费分发 revert 无因果：费分发要求的是治理 incentivizer 的 treasury token 登记（`GovernanceCycleIncentivizerUpgradeable.sol::recordTreasuryIncome` revert `NonTreasuryToken`），属独立第五个登记面，不在本 checklist 顺序内。
- 18-dec 约束：Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`（revert `IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`）；`GenesisCreditRegistry.sol::deployCredit`（`InvalidUAssetDecimals`）与 `POLendUpgradeable.sol::leveragedGenesisWithCredit`（`CreditDecimalsMismatch`）保留各自 18-decimal 校验作为纵深防御（见 [docs/spec/verse/config-matrix.md §2](spec/verse/config-matrix.md)）。
- `setFundMetaData` 为全局活读配置：owner 调整立即影响 Genesis 期 verse 的启动门槛、铸币比、V 缓冲与杠杆上限（已 `Locked` verse 不受影响）；四处决策点与方向性影响见 [docs/spec/verse/config-matrix.md §2 注](spec/verse/config-matrix.md)。

#### 3.1.2 registrar 指针更换与 inbound 解锁 runbook

center（`MemeverseRegistrationCenterUpgradeable`）的 registrar 是 owner 可变的 storage 指针（`MemeverseRegistrationCenterUpgradeable.sol::setMemeverseRegistrar`，onlyOwner、零值具名拒绝、emit `SetMemeverseRegistrar(old, new)`）。更换 registrar（registrar 合约损坏/密钥事件后的 deadlock 解锁）时必须成对操作：

1. owner 调 `setMemeverseRegistrar(newRegistrar)`：本链路径（`registration` -> `MemeverseRegistrarAtLocal.localRegistration`）立即跟随新指针，仅此一步即恢复本链注册。
2. 逐个相关 eid 调 `setPeer(eid, bytes32(newRegistrar))`：OApp 基座在进入 `MemeverseRegistrationCenterUpgradeable.sol::_lzReceive` **之前**强制 `peers[srcEid] == origin.sender`，peer 未换时 inbound（异链 registrar -> center 的跨链注册）在 peer 校验即失败（`OnlyPeer`），到不了 `_lzReceive` 的 origin 校验。
3. 中间态（指针已换、peer 未换）下 inbound 恒 fail-closed，但两侧错误不同——新 origin → `OnlyPeer`（peer 检查先拦截）；旧 origin → 先过 peer 检查、在 `MemeverseRegistrationCenterUpgradeable.sol::_lzReceive` origin 校验处 `PermissionDenied`。监控仅盯 `OnlyPeer` 会漏判旧 origin 流量。无绕过面，但异链注册保持不可用直到步骤 2 完成；每个会向 center 发送注册消息的远端链各需一次 `setPeer`。
4. 验证：`memeverseRegistrar()` 读回 == 新地址；对每个相关 eid 确认 peer 已更新；`SetMemeverseRegistrar` 事件与各 `PeerSet` 事件均已上链。



### 3.2 阶段推进（keeper 高频）

入口：`MemeverseLauncherUpgradeable.changeStage(verseId)`。  
语义：

- `Genesis -> Locked`：满足募资条件（`flashGenesis` 可提前）并执行部署/建池/preorder 结算
- `Genesis -> Refund`：到期未达标
- `Locked -> Unlocked`：需要 `block.timestamp > unlockTime`，并在该次 `changeStage()` 交易里把受保护公开 swap 的恢复时刻写成 `block.timestamp + 24 hours`

补充说明：

- 不新增独立阶段：通过解锁迁移时写入 pool-level `publicSwapResumeTime`，把保护窗口叠加在 `Unlocked` 状态上
- 因此 keeper 推进到 `Unlocked` 后，仍需按窗口语义理解“赎回已开放，但受保护公开 swap 可能仍被阻断”
- 这是显式接受的产品规则；保护窗口现为固定 `24 hours` 产品常量

注意：`Locked` 且未到解锁时间时，调用不回退，但事件仍是 `ChangeStage(..., Locked)`。

### 3.3 费用分发（keeper）

入口：`quoteDistributionLzFee(verseId)`（经 `MemeverseFeePreviewReader`，地址取 `getLauncherContracts().feePreviewReader`）与 `redeemAndDistributeFees(verseId,rewardReceiver)`（仍调 Launcher）。  
语义：

- 先从 `memecoin/uAsset` 主池与三个辅助池捕获 fee；目标分流规则见 [docs/spec/polend/README.md](spec/polend/README.md)
- 主池 `memecoin/uAsset` fee：`memecoin` fee 进入 yield 路径；`uAsset` fee 拆成 `executorReward + govFee`
- 辅助池 `POL/uAsset`、`PT/uAsset`、`PT/POL` fee：POL fee burn；普通侧 `uAsset/PT` fee 进入普通 fee 领取账本；杠杆侧 `uAsset` fee 进入 governor treasury 路径；杠杆侧 `PT` fee 在 settle 前 `preRedeemPTFee` 预兑付，settle 后 `redeemPT` 后分发；settle 前捕获但未主动分发的杠杆侧 PT fee 作为 pending，后续 settled 后再 `redeemPT` 分发
- 本链治理：经 `yieldDispatcher.distributeSameChain` 分发到 governor / yieldVault（amount 为持币转账桶 + PT 赎回直达桶的合计，对账口径见 [settlement-and-fees.md §8](spec/polend/settlement-and-fees.md)）
- 异链治理：走 OFT `send`，目标链由 LayerZero endpoint 调用 `yieldDispatcher.lzCompose`，`msg.value` 必须精确等于总报价

失败要点：未到 `Locked`、`rewardReceiver=0`、跨链费用不精确、外部依赖回退。

### 3.4 Preorder 相关

- 参与：`preorder(...)`（仅 Genesis）
- 退款：`refundPreorder(...)`（仅 Refund）
- 领取：`claimUnlockedPreorderMemecoin(...)`（至少 Locked，按线性释放）

建议：先读 `previewPreorderCapacity(...)` 与 `claimablePreorderMemecoin(...)`。

### 3.5 Memecoin staking（跨链/本链）

入口：`MemeverseOmnichainInteroperation.quoteMemecoinStaking(...)` 与 `memecoinStaking(...)`。  
委托入口：`quoteMemecoinStakingWithDelegation(...)` 与 `memecoinStakingWithDelegation(memecoin, receiver, amount, delegatee, nonce, expiry, signature)`——免许可、同路由/同 exact-fee/同 dust 守卫/同余数退款语义，emit 256 字节委托帧；源链发送前 fail-fast：`signature` 65 字节（`InvalidSignatureLength`）、`v` ∈ {27,28}（`InvalidSignatureV`）、`expiry` 未过（`DelegationExpired`）；同链路由两入口均 revert `DelegationRequiresRemoteRoute`。帧格式与治理链处理唯一权威见 [docs/spec/interoperation/layerzero-oapp-oft.md §3.6](spec/interoperation/layerzero-oapp-oft.md)。
语义：

- 治理链在本链：`msg.value` 必须为 0，直接存入 yieldVault
- 治理链在异链：先 quote，`msg.value` 必须精确匹配，走 OFT 到 `OmnichainMemecoinStakerUpgradeable`

成功信号：`OmnichainMemecoinStaking`（发起侧）与 `OmnichainMemecoinStakingProcessed`（治理链接收侧）；256 字节委托帧另发 `OmnichainMemecoinDelegated` / `OmnichainMemecoinDelegationFailed`（fail-soft，先于 `Processed`）

### 3.6 Swap/LP 运维配置

- Hook owner 可改：`treasury`、protocol fee 币种支持、launch fee 衰减参数。
- protocol fee 币种支持（`MemeverseUniswapHookUpgradeable.sol::setProtocolFeeCurrency`）是推荐返佣资格的硬依赖：uAsset 未注册为协议费币种时协议费按输入币计（含 memecoin），与规则不符。必须逐链注册，并逐链同步设置推荐返佣 Registry 的活跃门槛 `A`（`setActivityThreshold`）；配置期互检强制 `A > 0 ⇒ supported == true`：`setActivityThreshold(amount > 0)` 要求已 `setHook` 且该币种已注册（否则 revert `HookNotBound` / `ActivityThresholdCurrencyUnsupported`），`setProtocolFeeCurrency(currency, false)` 要求 `activityThreshold(currency) == 0`（否则 revert `ActivityThresholdSet`）；`setActivityThreshold` 仍 `onlyOwner` 且 `currency != 0`，`setProtocolFeeCurrency` 仍 `onlyOwner` 且统一拒绝零地址 / native；在此基础上 `amount = 0` 与 `supported = true` 不设跨合约互检条件。`setHook` 不遍历阈值，部署顺序为先注册协议费币种、再 `setHook`、最后写非零 `A`（`referralwire` 批次）；升级前遗留 `(supported=false, A>0)` 状态的运行期守卫与残余风险见 §3.10.1、§3.11.1。见 §3.10.1 与 [spec/referral/README.md §9.3、§19](spec/referral/README.md)。
- Hook owner 可通过 `setLpTokenImplementation` 替换 LP token 克隆模板，但替换仅影响后续新建的 pool。已部署 pool 的 LP token 是 EIP-1167 minimal proxy（clone），实现地址在部署时固化，无法迁移或升级。（描述性背景（context/rationale）：如果旧 LP 实现被发现漏洞，已部署池的 LP token 永久运行旧代码，只能引导流动性迁移到新池；这是 clone 模式的固有局限性，非 bug）
- 公开 swap 始终使用正常费率路径，费率按建池时定型的池费率模式分流：动态费率模式池（主池 `memecoin/uAsset`）`feeBps = max(current launch fee, dynamic fee, FEE_BASE_BPS)`；静态费率模式池（三个辅助池 `POL/uAsset`、`PT/uAsset`、`PT/POL`，经建池参数 `disableDynamicFee=true` 一次定型）`feeBps = max(current launch fee, FEE_BASE_BPS)`，全部动态分量与动态状态读写关闭。dynamic fee 故障仍通过 `setFacet(DYNAMIC_FEE_FACET_ROLE, newAddr)` 升级/修复处理，不提供 bypass mode。
- Launcher owner 配置 router / hook 时，会同时校验 `router.hook()==hook`、`hook.launcher()==launcher`、`hook.poolInitializer()==router`，配置不一致会直接拒绝；其中 `memeverseUniswapHook` 仅允许首次设置。
- `launcher` 由 hook `initialize` 一次性固化（initializer write-once），不可 retarget，与 set-time 三重校验共同保证 binding 一致。
- `createPoolAndAddLiquidity(...)` 的 `onlyLauncher` 是有意设计；建池要求 `Launcher -> Router` 调用链，并要求 Hook 的 `poolInitializer` 授权 Router。部署或配置变更后必须复核：`launcher.memeverseSwapRouter()==router`、`launcher.memeverseUniswapHook()==hook`、`router.hook()==hook`、`hook.launcher()==launcher`、`hook.poolInitializer()==router`；`Genesis -> Locked` 建池前也会做 launch-time preflight 复核，避免配置漂移到运行建池时才失败。
- **描述性背景（context/rationale）**：Launcher pause 不会直接阻断 `changeStage(...)` 驱动的建池，因为 `changeStage(...)` 不是 `whenNotPaused`；但 Router/Hook/Initializer 配置漂移会阻断后续新池创建（`launcher` binding 由 initialize 固化，运行时不可偏离）。

### 3.7 POLendUpgradeable / POLSplitterUpgradeable 运维边界

- Launcher proxy 初始化时保存 `POLendUpgradeable` 与 `POLSplitterUpgradeable` 的 proxy 地址；地址级替换与降级为零地址模式不受支持；如需支持，必须先给出显式迁移设计。
- **描述性背景（context/rationale）**：这不等于实现不可升级：`POLendUpgradeable` 与 `POLSplitterUpgradeable` 是 UUPS proxy，`_authorizeUpgrade(...)` 为 `onlyOwner`。
- POLSplitterUpgradeable owner 可经 `setTokenImplementations` 成对替换 PT/YT 克隆模板指针，但替换仅影响此后 `initializeVerse` 创建的 verse。已存在 verse 的 PT/YT 是 EIP-1167 clone，模板地址在克隆时固化，无法迁移；若旧模板被发现漏洞，存量 verse 只能依赖 UUPS 升级 splitter 逻辑层面处置，凭证层无热修通道（描述性背景（context/rationale）：多代并存是设计边界）。链上校验只覆盖非零与有代码（描述性背景（context/rationale）：EIP-1167 clone/delegatecall 到无代码模板会静默成功/空返回，故保留克隆模板代码存在性校验），新模板 ABI 兼容是 owner 责任；执行该操作的 owner 应为多签。
- `POLendUpgradeable.setLeveragedDebtFactor` 的技术上限为 `uint128.max * 1e18`；该值是有效上限，不代表运营最优值。普通创世与杠杆创世的累计部署资金必须保持 `totalNormalFunds + totalLeveragedDebt <= type(uint128).max`。
- `POLEND_CREDIT_DEBT_CAP_RATIO` / `POLendUpgradeable.sol::setCreditDebtCapRatio`：**必填**环境变量，部署脚本通过 `vm.envUint` 读取（未设置或为空将导致部署失败，与 `POLEND_INTEREST_RATE`、`POLEND_LEVERAGED_DEBT_FACTOR` 一致）；单 Verse `GenesisCredit` 债务子上限比例（bps，合法域 `[0, 10000]`，推荐部署值 `5000` = 50%），写入 `POLendUpgradeable.sol::initialize` 的末位参数 `creditDebtCapRatio_`；`onlyOwner` 非追溯调整（emit `CreditDebtCapRatioChanged`），仅影响 `None / Genesis` 且 Launcher 仍处 `Genesis` 的 market 后续 `leveragedGenesisWithCredit` 写入与容量预览。`0` 可一键暂停全市场新增 Credit 入金（不影响真实 `leveragedGenesis`、`claimRefund` 与 `finalizeLeveragedGenesis`），`10000` 等价于不设独立子上限。
- `leveragedDebtFactor` 与 `creditDebtCapRatio` 的紧配置配比约束：当 `creditDebtCapRatio = 5000` 且紧配置 `leveragedDebtFactor * interestRate == 1e36` 时，免费 Credit 可在 `totalNormalFunds == 0` 时占满 50% `debtCap`，使纯真实杠杆通道仅剩 50% `minTotalFund` 额度而无法在无普通创世本金时独立达到 `minTotalFund`；若某 `uAsset` 要求纯真实杠杆创世在无普通资金时仍可独立成盘，必须配置 `leveragedDebtFactor >= 2 * ceil(1e36 / interestRate)`（或下调 `creditDebtCapRatio`）。
- `SettlementDustInsufficient` 出现在回退交易上时，不会留下可用事件日志，不能按失败交易已发事件监控。keeper/monitor 应在目标区块状态用 `eth_call` 或 fork simulation 预执行 `MemeverseLauncherUpgradeable.changeStage(verseId)` 的 `Locked -> Unlocked` 路径；如需单独模拟内部结算步骤，可预执行 `POLendUpgradeable.executeGlobalSettlement(verseId)`。若模拟回退 `SettlementDustInsufficient(uint256 deficit,uint256 availableReserve)`，需先用 `POLendUpgradeable.getLendMarket(verseId).uAsset` 确认目标 uAsset，再计算 `topUpAmount = deficit - availableReserve`，对该 uAsset 完成 approve/transfer 后调用 `fundSettlementDustReserve(uAsset, topUpAmount)`，随后重试 settlement / `changeStage`。补资前还要检查 `settlementDustStates(uAsset)` 的容量：若 `topUpAmount` 超过剩余 capacity，非 Launcher 调用 `fundSettlementDustReserve` 会回退 `SettlementDustReserveExceeded(amount, capacity)`；此时应走告警、升级或配置处理，不能盲目重试。（描述性背景（context/rationale）：当前合约没有暴露完整 side-effect-free preview 来提前得出 `recoveredUAsset`，因为 settlement 会通过移除 LP、POL redemption、PT redemption 路径回收 uAsset）。

reserve 是单向池：`POLendUpgradeable.sol::fundSettlementDustReserve` 只增、`POLendUpgradeable.sol::executeGlobalSettlement` 的 bounded deficit 消耗只减，无主动取回路径；`POLendUpgradeable.sol::setMaxSettlementDustReserve` 不允许归零、下调不得低于当前 reserve。退役 uAsset 的未消耗 reserve 余额永久留在 `POLendUpgradeable`，不提供 sweep，唯一回收通道是协议升级。

#### 3.7.1 Credit 专用组合入口接线与撤销（POLend owner）

适用范围：Memeverse `POLendUpgradeable.sol::setCreditRouter` / `::creditRouter` / `CreditRouterChanged`，OutStake `OutrunRouter.sol::polend` / `::memeverseLauncher` 与两个 Credit 专用组合入口，Launcher `polend()`，以及每个 `GenesisCredit.sol::isCreditSink`。根编排的正向接线只完成本节的 POLend owner 绑定，不修改部署脚本，不向部署脚本、Router owner 或任何其他角色授予额外权限。

**反向失败演练（隔离链，先于任何正向绑定）：**

1. 设 `RPC`、`ROUTER`、`POLEND`、`LAUNCHER`、`CREDIT` 为当链核准值，确认 `cast call "$POLEND" 'creditRouter()(address)' --rpc-url "$RPC"` 返回零地址。路由地址为零时，`leveragedGenesisWithCreditFor` 必须回退 `PermissionDenied`，且不移动用户 Credit 或预购资产。
2. 在 Memeverse 运行 `bash script/harness/forge-serialize.sh test --match-test 'test_CreditRouter_(OnlyCurrentRouter|PauseAndRevoke)' -vv`，要求 2 个用例通过：未授权 Router 与已撤销 Router 均被拒绝，直连 `leveragedGenesisWithCredit` 的本人调用与普通创世、预购、退款路径不被阻断。
3. 在隔离链先用未绑定 Router 调用组合入口，确认交易回退且用户的 Credit/uAsset 余额、给 POLend 的授权、POLend 账务、预购记录与 Router 余额全部保持原值；再进入正向接线。禁止以旧 `source = 3` 的通用组合调用替代该演练或作为回退路径。

**正向接线顺序：**

1. 核对当链 `chainId`、审批通过的 Router 运行时代码与构建产物（提交、ABI、bytecode）、相关 owner，以及下表前四项：Router 的 `polend()`、`memeverseLauncher()`，POLend 的 `launcher()`，Launcher 的 `polend()`，以及每个 Credit 的 `isCreditSink(POLEND)`。任一项缺失、读回失败或不一致时停止该链发布，不得用占位地址或部署表缺失项继续。
2. 由 POLend owner 通过既有治理流程单独提交 `setCreditRouter(ROUTER)`。部署脚本与 Router owner 不持有或代行 POLend owner 权限。
3. 核对收据和 `CreditRouterChanged(oldRouter, newRouter)` 事件，回读 `creditRouter()` 必须等于 `ROUTER`。若当前已等于目标地址，只读确认，不重复提交；若当前为非零异址，停止并要求先完成轮换审批与撤销/恢复演练。
4. 逐链逐项回读并记录证据：

| 调用目标 | getter | 期望值与类型 |
| --- | --- | --- |
| Router | `polend()`、`memeverseLauncher()` | 两个 address，分别为 POLend 代理、Launcher 代理 |
| POLend、Launcher | `launcher()`、`polend()` | 两个 address，互指同一组代理 |
| 每个 Credit | `isCreditSink(POLEND)` | bool 为 true |
| 每个 Credit | `isCreditSink(ROUTER)` | bool 为 false |
| POLend | `creditRouter()` | address 为新 Router |

地址 getter 使用 `cast call "$target" "${getter}()(address)" --rpc-url "$RPC"`；sink 读取示例为 `cast call "$CREDIT" 'isCreditSink(address)(bool)' "$POLEND" --rpc-url "$RPC"`（Router 侧同理，结果须为 false）。任一链缺少授权、代码与地址不符或上表任一项不一致时，停止该链发布，不开放 Credit 组合交易。

**撤销、恢复与轮换演练：**

1. 在隔离链由 POLend owner 调用 `setCreditRouter(address(0))`，核对 `CreditRouterChanged(ROUTER, address(0))` 与 `creditRouter()` 读回为零。撤销后立即调用两个 Credit 专用入口，必须回退 `PermissionDenied`，Credit/uAsset 均不移动。
2. 撤销只关闭 Router 代调用入口：直连 `leveragedGenesisWithCredit` 仍只允许本人调用，普通创世、单腿预购与退款继续工作；用户给 POLend 的既有 Credit 授权不会被撤销自动清零。
3. 重新绑定已审核的同代 Router（`setCreditRouter(ROUTER)`），核对事件、回读和组合入口恢复。若更换为其他 Router，按新 Router 的独立轮换审批重新执行全部前置核验与回读；在已验证的同代 Router、ABI、部署表和前端版本恢复前，不得重新开放组合交易。
4. 已完成的用户头寸继续按既有结算或退款规则处理，无需迁移账本，也不撤销 POLend 的 Credit sink 身份。

### 3.8 unlock 后固定保护窗口语义

- 正常 `Locked -> Unlocked` 路径由 initialize 固化的绑定 Launcher 为既有非零 ERC-20 池写入固定 24 小时 `publicSwapResumeTime` 保护窗口；窗口内不开放普通公开 swap，运维与 keeper 优先支持退出/结算。
- `launcher` 由 hook initialize 固化、不可 retarget，无需恢复操作；resume time 写入仅正常 Locked→Unlocked 路径由真实 Launcher 执行。

### 3.9 Proxy 升级操作步骤

本节覆盖所有 UUPS 可升级合约（含 diamond Router Hook）的升级操作规程。（描述性背景（context/rationale）：升级的本质是让 proxy 指向新的 implementation 合约，proxy 地址不变、storage 数据不变、用户无感知）。部署记录还必须把不可升级但一等返回的 `lpTokenImplementation` 与 3 个 facet（`SwapFacet` / `DynamicFeeFacet` / `SettlementFacet`）作为独立 artifacts 记录。

#### 3.9.1 可升级与可替换实现合约汇总

各合约 proxy / implementation salt label 与 canonical 地址推导的单一事实表见 [spec/verse/deployment.md §6](spec/verse/deployment.md)——该节覆盖其表与拓扑条目所载 artifact，salt label 未在该节记载、由 `script/MemeverseScript.s.sol` 部署的 artifact 以该脚本顶部 `SALT_*` 常量声明区为唯一真相源；本表聚焦升级操作：部署来源、授权门控与特殊约束。

| 合约 | proxy 来源 / proxy salt label | implementation 部署来源 | 当前可证 implementation salt label | 授权门控 | 特殊约束 |
| --- | --- | --- | --- | --- | --- |
| **UUPS 可升级** | | | | | |
| `MemeverseLauncherUpgradeable` | `MemeverseScript._deployMemeverseLauncher`; proxy salt label 见 deployment.md §6 | `MemeverseScript._deployMemeverseLauncher` 内部署 | 见 deployment.md §6 | `onlyOwner` | 存储 `polend`/`polSplitter` proxy 地址，不可运行时替换 |
| `POLendUpgradeable` | `MemeverseScript._deployPOLend`; proxy salt label 见 deployment.md §6 | `MemeverseScript._deployPOLend` 内部署 | 见 deployment.md §6 | `onlyOwner` | 存储 `launcher`/`splitter` 地址；`leveragedDebtFactor` 技术上限 `uint128.max * 1e18`；`creditDebtCapRatio` bps `[0, 10000]` |
| `POLSplitterUpgradeable` | `MemeverseScript._deployPOLSplitter`; proxy salt label 见 deployment.md §6 | `MemeverseScript._deployPOLSplitter` 内部署 | 见 deployment.md §6 | `onlyOwner` | 存储 `launcher`/`polend` 地址；初始化时读 `launcher.polend()` |
| `YieldDispatcherUpgradeable` | `MemeverseScript._deployYieldDispatcher`; proxy salt label 见 deployment.md §6 | `MemeverseScript._deployYieldDispatcher` 内部署 | 见 deployment.md §6 | `onlyOwner`（经 `YieldDispatcherUpgradeable.sol::_authorizeUpgrade`） | `constructor() { _disableInitializers(); }`；CREATE3 两步部署（impl + ERC1967Proxy + `YieldDispatcherUpgradeable.sol::initialize` calldata），proxy 地址 = f(OutrunDeployer, deployer, salt) 与 creationCode 无关 |
| `MemeverseRegistrationCenterUpgradeable` | `MemeverseScript._deployRegistrationCenter`; CREATE3 两步部署（镜像 `_deployYieldDispatcher`：impl + ERC1967Proxy，deploy+initialize 经 proxy constructor data 原子完成） | `MemeverseScript._deployRegistrationCenter` 内部署 | 见 `script/MemeverseScript.s.sol`（以部署脚本为唯一真相源） | `onlyOwner`（经 `MemeverseRegistrationCenterUpgradeable.sol::_authorizeUpgrade`） | impl `constructor(address _lzEndpoint)` 把 endpoint 烧入 implementation immutable（OAppUpgradeable 基座）；升级经 owner `upgradeToAndCall`，`_authorizeUpgrade` 直接校验 `IOAppCore(newImplementation).endpoint() ==` 当前 endpoint（不匹配 revert `UpgradeEndpointMismatch`，guard 拒绝时升级交易 revert 而非静默换绑）；无代码目标或 getter 缺失/调用 revert 时由该外调自身的 ABI-decode/空返回回滚 fail closed（不另设命名错误）；proxy storage（`outrun.storage.MemeverseRegistrationCenter`）跨升级保留、字段只允许尾部追加；owner 基座为 OZ `OwnableUpgradeable`（OApp 基座内建、单 owner 槽），`renounceOwnership` 经共享抽象基座 `OutrunOAppUpgradeable`（`src/common/omnichain/oapp/OutrunOAppUpgradeable.sol`，覆盖为恒 revert `OwnershipRenounceDisabled`，镜像 Outrun ownable 家族的基座级 never-renounceable 编码）恒 revert；implementation 直收 ETH 被 `receive()` 上的 `DelegatecallOnly::onlyDelegatecall` 守卫拒绝（`src/common/access/DelegatecallOnly.sol`，构造期固化自身地址的 immutable mixin——直发 revert `DelegatecallOnlyCall` 原路退回，不会滞留在 owner 恒 0 的 implementation 上；proxy 语境收款不受影响，LayerZero native fee 退款路径不变；selfdestruct 强推不可防御、同既有边界） |
| `OmnichainMemecoinStakerUpgradeable` | `MemeverseScript._deployOmnichainMemecoinStaker`; CREATE3 两步部署（镜像 `_deployYieldDispatcher`：impl + ERC1967Proxy，deploy+initialize 经 proxy constructor data 原子完成） | `MemeverseScript._deployOmnichainMemecoinStaker` 内部署 | 见 `script/MemeverseScript.s.sol`（以部署脚本为唯一真相源） | `onlyOwner`（经 `OmnichainMemecoinStakerUpgradeable.sol::_authorizeUpgrade`） | `constructor() { _disableInitializers(); }`，零值检查在 `initialize(initialOwner, _localEndpoint)`（具名零检查）；升级经 owner `upgradeToAndCall`，无 endpoint guard（`localEndpoint` 是 proxy storage 而非 implementation immutable）；proxy storage（`outrun.storage.OmnichainMemecoinStaker`，含 `composeStates` 互斥锁）跨升级保留、字段只允许尾部追加；owner 持升级授权与 native gas-dust 回收（`removeGasDust`）——升级权等同对滞留 bridged memecoin 的托管权（与 dispatcher 同一接受的 residual） |
| `MemeverseReferralRegistryUpgradeable` | `DeployReferralRegistry` 的 `referral` 批次（`bash script/deploy.sh <chain> referral`）；impl + ERC1967Proxy 经 OutrunDeployer CREATE3 两步部署，deploy + `initialize(owner)` 经 proxy constructor data 原子完成，地址 = f(OutrunDeployer, broadcaster, `DEPLOYMENT_NONCE`) 与 creationCode 无关 | `script/DeployReferralRegistry.s.sol::_deployRegistry` 内部署 | 见 deployment.md §6；salt seeds 见 `script/DeployReferralRegistry.s.sol` 顶部的 `SALT_SEED_REGISTRY_IMPLEMENTATION` / `SALT_SEED_REGISTRY_PROXY` 常量声明区；salt = `keccak256(saltSeed ++ nonce)` | `onlyOwner`（经 `MemeverseReferralRegistryUpgradeable.sol::_authorizeUpgrade`；不设自定义 code 校验，无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误） | 源文件 `src/referral/MemeverseReferralRegistryUpgradeable.sol`（UUPS，继承 `OutrunOwnableUpgradeable`：owner 存于基座命名空间 `outrun.storage.Ownable`、经 Registry 自己的 `owner()` 读取，只能经 `transferOwnership` 转移且发 `OwnershipTransferred`，合约上没有 `renounceOwnership` 入口）；proxy 经 `initialize(owner)` 初始化（多签）；ERC-7201 命名空间存储跨升级保留、字段只允许尾部追加，升级不丢绑定关系；`upgradeToAndCall` 的 `data` 为空（本文件既有惯例）；`hook` 指针经 `setHook` 一次性设置（`referralwire` 批次；阈值写入在 `setHook` 之后，见 §3.10.1） |
| **UUPS 可升级（diamond Router）** | | | | | |
| `MemeverseUniswapHookUpgradeable` | `DeployMemeverseHookProxy.getPredictedProxy(..., nonce, hookOwner, hookTreasury, poolManager, hookLauncher, referralRegistry)`；内部 `_selectProxySalt` 选择 nonce-scoped hook-flag proxy salt，mining salt 公式见 deployment.md §6 注 | `DeployMemeverseHookProxy` 通过 `new MemeverseUniswapHookUpgradeable(poolManager)` 部署 | 见 deployment.md §6 | `onlyOwner`（Hook `owner()`，经 UUPS `_authorizeUpgrade`） | diamond Router：`poolManager` 不在 proxy storage 中，是字节码级绑定；callback/fee/settlement logic 外移到 SwapFacet / DynamicFeeFacet / SettlementFacet（共享 Router storage，经 Router entry `delegatecall`）；3 facet 地址存 Router storage，`setFacet(role, addr)` onlyOwner 独立升级每个 facet；3 facet 部署时必须传与 hook 同一个 `poolManager`；`initialize` 末位参数 `referralRegistry_`（Registry proxy 地址，须非零，否则 revert `ZeroAddress`；（描述性背景（context/rationale）：不再校验代码存在性）；环境变量 `MEMEVERSE_REFERRAL_REGISTRY`）一次性写入 hook storage；（描述性背景（context/rationale）：旧 referral 字段（`referrerRebateBps` / `pendingRebate`）已删除）；该布局变更只能系统级全新部署（见 §3.9.5、§3.10.1） |
| **治理代理可升级** | | | | | |
| `MemecoinDaoGovernorUpgradeable` | `MemeverseProxyDeployer.deployGovernorAndIncentivizer`; proxy salt 公式见 upgradeability.md §4 | `MemeverseScript._deployMemecoinGovernorImplementation` | 见 `script/MemeverseScript.s.sol`（以部署脚本为唯一真相源） | `onlyGovernance` | 需走 OZ Governor 提案流程；`_authorizeUpgrade` 由 Governor 合约内部 `_governanceCall` 放行 |
| `GovernanceCycleIncentivizerUpgradeable` | `MemeverseProxyDeployer.deployGovernorAndIncentivizer`; proxy salt 公式见 upgradeability.md §4 | `MemeverseScript._deployImplementation` | 见 `script/MemeverseScript.s.sol`（以部署脚本为唯一真相源） | `onlyGovernance` | 实际校验 `msg.sender == _governor`（即 Governor proxy 地址） |
| **Facade delegatecall 目标（非 proxy，可替换实现）** | | | | | |
| `MemeverseLaunchImpl` | N/A（非 proxy，Launcher `delegatecall` 目标） | `MemeverseScript` 单角色模式 `new MemeverseLaunchImpl()` | N/A | `setLaunchImpl`（`onlyOwner`） | 与 Launcher 共享 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct；替换方式为部署新 sibling + owner `setLaunchImpl`（非 UUPS `upgradeToAndCall`）；sibling 读 proxy storage；继承 `DelegatecallOnly`，EOA 直调被 `onlyDelegatecall` 守卫显式 revert `DelegatecallOnlyCall` |
| `MemeverseSettlementImpl` | N/A（非 proxy，Launcher `delegatecall` 目标） | `MemeverseScript` 单角色模式 `new MemeverseSettlementImpl()` | N/A | `setSettlementImpl`（`onlyOwner`） | 与 Launcher 共享 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct；替换方式为部署新 sibling + owner `setSettlementImpl`；delegatecall-only by construction（继承 `DelegatecallOnly`，EOA 直调被 `onlyDelegatecall` 守卫显式 revert `DelegatecallOnlyCall`） |
| `MemeverseLiquidityImpl` | N/A（非 proxy，Launcher `delegatecall` 目标） | `MemeverseScript` 单角色模式 `new MemeverseLiquidityImpl()` | N/A | `setLiquidityImpl`（`onlyOwner`） | 与 Launcher 共享 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct；替换方式为部署新 sibling + owner `setLiquidityImpl`；delegatecall-only by construction（空 constructor、无 `Initializable`、自身 storage 永久未初始化；继承 `DelegatecallOnly`，EOA 直调被 `onlyDelegatecall` 守卫显式 revert `DelegatecallOnlyCall`） |
| **Diamond facet（非 proxy，可替换实现，经 hook Router entry `delegatecall`）** | | | | | |
| `SwapFacet` | N/A（非 proxy，hook Router entry `delegatecall` 目标） | `DeployMemeverseHookProxy` 部署 `new SwapFacet(poolManager)` | N/A | `setFacet(SWAP_FACET_ROLE, addr)`（`onlyOwner`，经 hook） | 与 hook Router 共享 ERC-7201 namespace `outrun.storage.MemeverseUniswapHook` 与 `IMemeverseHookStorage` struct；替换方式为部署新 facet + owner `setFacet(SWAP_FACET_ROLE, addr)`；constructor 须传与 hook 同一个 `poolManager`（DELEGATECALL 下 facet 读自己 bytecode 的 immutable）；logic 函数开头检查 `address(this) != __self` 防直接 CALL（`__self` 为 facet 自身地址 immutable） |
| `DynamicFeeFacet` | N/A（非 proxy，hook Router / SwapFacet / SettlementFacet `delegatecall` 目标） | `DeployMemeverseHookProxy` 部署 `new DynamicFeeFacet(poolManager)` | N/A | `setFacet(DYNAMIC_FEE_FACET_ROLE, addr)`（`onlyOwner`，经 hook） | 与 hook Router 共享 ERC-7201 namespace `outrun.storage.MemeverseUniswapHook` 与 `IMemeverseHookStorage` struct；替换方式为部署新 facet + owner `setFacet(DYNAMIC_FEE_FACET_ROLE, addr)`；constructor 须传与 hook 同一个 `poolManager`（fee logic 本身不调 PoolManager，但 `initialize`/`setFacet` 经 `_requireFacetPoolManager` 校验其 immutable 一致性） |
| `SettlementFacet` | N/A（非 proxy，hook Router entry `delegatecall` 目标） | `DeployMemeverseHookProxy` 部署 `new SettlementFacet(poolManager)` | N/A | `setFacet(SETTLEMENT_FACET_ROLE, addr)`（`onlyOwner`，经 hook） | 与 hook Router 共享 ERC-7201 namespace `outrun.storage.MemeverseUniswapHook` 与 `IMemeverseHookStorage` struct；替换方式为部署新 facet + owner `setFacet(SETTLEMENT_FACET_ROLE, addr)`；constructor 须传与 hook 同一个 `poolManager`；Router 与 facet 必须使用同一 `ISettlementFacet` typed callback ABI，升级任一侧都要验证 `SettlementCallbackData` / `SettlementResult` 编解码一致；hook self-call 被 v4 同时跳过 `beforeSwap` / `afterSwap`，非 hook 发起的重入 swap 走普通公开费率路径（INV-04A）。|
| **Staticcall view sibling（非 proxy，可替换实现）** | | | | | |
| `MemeverseFeePreviewReader` | N/A（非 proxy，独立 view 合约；通过 immutable `PROXY` staticcall 读 Launcher 状态） | `MemeverseScript` 单角色模式 `new MemeverseFeePreviewReader(launcherProxy)` | N/A | `setFeePreviewReader`（`onlyOwner`） | 不绑名域、不被 delegatecall、不可写 proxy storage；替换方式为部署新 reader + owner `setFeePreviewReader`；构造时 immutable 绑定 Launcher proxy，部署后无法 retarget 到其他 proxy；§3.9.7 readiness 要求未接线时阻断 registration 打开 |

#### 3.9.2 升级前：Storage 兼容性验证

下表所列合约均使用 ERC7201 名域存储（namespaced storage）。每个合约的自定义数据存在一个由 namespace 字符串计算出的固定槽位起始位置。下表列出各合约的 annotation（`@custom:storage-location`，含 `erc7201:` scheme 前缀）和实际参与 slot hash 的 namespace ID：

| 合约 | annotation（代码注解） | namespace ID（hash 输入） |
|---|---|---|
| `MemeverseLauncherUpgradeable` | `erc7201:outrun.storage.MemeverseLauncher` | `outrun.storage.MemeverseLauncher` |
| `POLendUpgradeable` | `erc7201:outrun.storage.POLend` | `outrun.storage.POLend` |
| `POLSplitterUpgradeable` | `erc7201:outrun.storage.POLSplitter` | `outrun.storage.POLSplitter` |
| `MemeverseUniswapHookUpgradeable` | `erc7201:outrun.storage.MemeverseUniswapHook` | `outrun.storage.MemeverseUniswapHook` |
| `SwapFacet` | `erc7201:outrun.storage.MemeverseUniswapHook` | `outrun.storage.MemeverseUniswapHook`（与 `MemeverseUniswapHookUpgradeable` 相同） |
| `DynamicFeeFacet` | `erc7201:outrun.storage.MemeverseUniswapHook` | `outrun.storage.MemeverseUniswapHook`（与 `MemeverseUniswapHookUpgradeable` 相同） |
| `SettlementFacet` | `erc7201:outrun.storage.MemeverseUniswapHook` | `outrun.storage.MemeverseUniswapHook`（与 `MemeverseUniswapHookUpgradeable` 相同） |
| `MemecoinDaoGovernorUpgradeable` | `erc7201:outrun.storage.MemecoinDaoGovernor` | `outrun.storage.MemecoinDaoGovernor` |
| `GovernanceCycleIncentivizerUpgradeable` | `erc7201:outrun.storage.GovernanceCycleIncentivizer` | `outrun.storage.GovernanceCycleIncentivizer` |
| `YieldDispatcherUpgradeable` | `erc7201:outrun.storage.YieldDispatcher` | `outrun.storage.YieldDispatcher` |
| `MemeverseRegistrationCenterUpgradeable` | `erc7201:outrun.storage.MemeverseRegistrationCenter` | `outrun.storage.MemeverseRegistrationCenter` |
| `OmnichainMemecoinStakerUpgradeable` | `erc7201:outrun.storage.OmnichainMemecoinStaker` | `outrun.storage.OmnichainMemecoinStaker` |
| `MemeverseLaunchImpl` | `erc7201:outrun.storage.MemeverseLauncher` | `outrun.storage.MemeverseLauncher`（与 `MemeverseLauncherUpgradeable` 相同） |
| `MemeverseSettlementImpl` | `erc7201:outrun.storage.MemeverseLauncher` | `outrun.storage.MemeverseLauncher`（与 `MemeverseLauncherUpgradeable` 相同） |
| `MemeverseLiquidityImpl` | `erc7201:outrun.storage.MemeverseLauncher` | `outrun.storage.MemeverseLauncher`（与 `MemeverseLauncherUpgradeable` 相同） |

`MemeverseLaunchImpl`、`MemeverseSettlementImpl` 与 `MemeverseLiquidityImpl` **均为** `MemeverseLauncherUpgradeable` facade 的 delegatecall sibling，共享同一 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct；升级 facade 或任一 sibling 的 storage layout 时，**所有**共享该 namespace 的合约必须用相同 struct 同步重编，否则 facade 经 delegatecall 调 sibling 时读写错位。三行 namespace 均经 `layout at erc7201("outrun.storage.MemeverseLauncher")` 绑定，`@custom:storage-location` 注解实际挂在 `src/verse/interfaces/IMemeverseLauncherStorage.sol::MemeverseLauncherStorage`。

`SwapFacet`、`DynamicFeeFacet` 与 `SettlementFacet` **均为** `MemeverseUniswapHookUpgradeable` diamond Router 的 delegatecall facet，共享同一 namespace `outrun.storage.MemeverseUniswapHook` 与 `IMemeverseHookStorage` struct；升级 Router 或任一 facet 的 storage layout 时，**所有**共享该 namespace 的合约必须用相同 struct 同步重编，否则 Router 经 delegatecall 调 facet 时读写错位。三行 namespace 均经 `layout at erc7201("outrun.storage.MemeverseUniswapHook")` 绑定，`@custom:storage-location` 注解实际挂在 `src/swap/interfaces/IMemeverseHookStorage.sol::IMemeverseHookStorage`。

namespace 与共享 storage 的规则性归属见 [docs/spec/upgradeability.md §2](spec/upgradeability.md)；本表为升级前 storage 兼容性验证的操作辅助。

ERC7201 槽位计算公式：`keccak256(abi.encode(uint256(keccak256(“outrun.storage.XXX”)) - 1)) & ~bytes32(uint256(0xff))`。注意：`erc7201:` 仅是 annotation scheme 前缀，用于标识 struct 使用 ERC7201 存储，**不参与** slot hash 计算。可以用 `cast storage <proxy> <slot>` 直接读链上数据验证。

**验证步骤：**

1. 导出旧 implementation 的 storage layout：
```bash
forge inspect <ContractName> storage-layout --pretty > old-layout.txt
```
2. 导出新 implementation 的 storage layout：
```bash
forge inspect <ContractName> storage-layout --pretty > new-layout.txt
```
3. 对比差异：
```bash
diff old-layout.txt new-layout.txt
```
4. 确认规则：
   - namespace 字符串不变（变了意味着整个 storage 重新映射，所有数据丢失）
   - struct 字段只能在末尾追加（additive），不能删除、不能重排、不能改类型
   - 继承链中的公共 storage（`OutrunOwnableInit`、`OutrunERC20Init` 等）布局不变
   - 如果 diff 显示字段顺序变化或类型变化，**停止升级**，修复 implementation 后重新编译部署



#### 3.9.3 部署新 Implementation

**描述性背景（context/rationale）**：UUPS 模式下，implementation 是一个独立的合约实例，proxy 通过 `delegatecall` 调用它的代码。升级就是让 proxy 的 implementation 指针从旧地址换成新地址。

**操作步骤：**

1. 编译新 implementation：
```bash
forge build
```
2. 部署到目标链。不要默认所有 UUPS 合约都有 implementation salt label；按 3.9.1 的 `implementation 部署来源` 执行：
   - `MemeverseLauncherUpgradeable`：按 deployment.md §6 的 implementation salt label 部署新的 implementation；不要重跑会重新部署同一 proxy salt 的完整 proxy 部署步骤。
   - `MemecoinDaoGovernorUpgradeable`：使用 `MemeverseScript._deployMemecoinGovernorImplementation` 的 deployment source（salt label 以 `script/MemeverseScript.s.sol` 为唯一真相源）。
   - `GovernanceCycleIncentivizerUpgradeable`：使用 `MemeverseScript._deployImplementation` 中的 incentivizer implementation 部署逻辑（salt label 以 `script/MemeverseScript.s.sol` 为唯一真相源）。
   - `MemeverseUniswapHookUpgradeable`：只复用 `DeployMemeverseHookProxy` 的 implementation 部署逻辑，不重跑 proxy 部署分支；必须传入与当前 proxy 一致的 `POOL_MANAGER`。升级 Router implementation 不替换 facet 地址（facet 独立存于 Router storage，经 `setFacet` 升级）；若需单独升级某个 facet，部署新 facet（SwapFacet / DynamicFeeFacet / SettlementFacet 均须传同一 `POOL_MANAGER`）后调 `hook.setFacet(role, newAddr)`；链上 `setFacet` 经 `_requireFacetPoolManager` 对三者统一强制校验，不匹配 revert `FacetPoolManagerMismatch`；facet 无字节码或 `poolManager()` getter 缺失/revert 时由该外调自身的 ABI-decode/空返回回滚 fail closed（不另设命名错误）。
   - `POLendUpgradeable`：使用 `MemeverseScript._deployPOLend` 中的 implementation 部署逻辑，按 deployment.md §6 的对应 implementation salt label。
   - `POLSplitterUpgradeable`：使用 `MemeverseScript._deployPOLSplitter` 中的 implementation 部署逻辑，按 deployment.md §6 的对应 implementation salt label。
3. 记录新 implementation 地址。后续 UUPS `upgradeToAndCall` 会把 proxy 指向这个地址。

**新 implementation 记录模板：**

```text
contract:
proxy:
oldImplementation:
newImplementation:
deploymentSource:
saltLabel:
nonce:
constructorArgs:
codeHash:
deploymentTx:
```

- `contract`：被升级的合约名。
- `proxy`：用户和其它合约继续访问的 proxy 地址。
- `oldImplementation`：升级前 proxy 指向的 implementation 地址。
- `newImplementation`：本次准备切换到的新 implementation 地址，即 `$NEW_IMPL`。
- `deploymentSource`：部署 `$NEW_IMPL` 的脚本或外部流程。
- `saltLabel`：如适用，记录 human-readable salt label；不适用写 `N/A`。
- `nonce`：如 salt 使用 nonce，记录 nonce；不适用写 `N/A`。
- `constructorArgs`：implementation constructor 参数；例如 Hook 必须记录 `POOL_MANAGER`。
- `codeHash`：用 `cast codehash $NEW_IMPL --rpc-url $RPC` 记录链上代码哈希。
- `deploymentTx`：部署 `$NEW_IMPL` 的交易哈希。



#### 3.9.4 执行升级

UUPS 合约通过 `upgradeToAndCall(address newImplementation, bytes memory data)` 升级。它做两件事：
- 把 proxy 的 implementation 指针改成 `newImplementation`
- 可选：在新 implementation 上执行一段初始化调用，编码在 `data` 参数里

**描述性背景（context/rationale）**：当前项目中，可升级合约没有 `reinitialize` 函数，也没有 `__gap` 存储预留模式（ERC7201 不需要）；因此大多数升级场景下 `data` 传空 bytes 即可。

**UUPS 调用方式：**

```bash
# data 为空（最常见的升级场景，不需要额外初始化）
cast send $PROXY "upgradeToAndCall(address,bytes)" \
  $NEW_IMPL 0x \
  --private-key $OWNER_KEY --rpc-url $RPC

# 如果未来新 implementation 增加了 reinitialize，用 abi 编码 data：
# cast calldata "reinitialize(uint8)" 2
# 然后把输出的 hex 作为 data 参数传入
```

**按授权门控分类：**

- `onlyOwner` UUPS 合约（Launcher, POLendUpgradeable, POLSplitterUpgradeable）：owner 地址（通常是多签）直接发起交易。
- `onlyGovernance` 合约（Governor, Incentivizer）：升级必须通过 `propose` -> vote -> `execute`，把 `upgradeToAndCall` 的 calldata 包装成治理提案执行。owner 或多签直接调用不能通过 `onlyGovernance` UUPS 升级授权。（描述性背景（context/rationale）：当前 Governor 没有 Timelock extension，OZ base `queue` 没有实现；如果未来增加 Timelock extension，`queue` 才放在成功投票和 `execute` 之间）
- `MemeverseUniswapHookUpgradeable`（UUPS）：由 Hook `owner()` 直接对 `$HOOK_PROXY` 调用 `upgradeToAndCall(address newImplementation, bytes data)`，授权经 implementation 的 `_authorizeUpgrade => onlyOwner`。

```bash
# Hook owner 直接对 hook proxy 调 upgradeToAndCall（UUPS，无 ProxyAdmin；data 为空 = 无 migration calldata）
# 注意：$NEW_IMPL 需在步骤 2 重设为 Hook 的新实现地址（非上方通用 UUPS 块的 Launcher/POLendUpgradeable/POLSplitterUpgradeable 实现）
cast send $HOOK_PROXY "upgradeToAndCall(address,bytes)" \
  $NEW_IMPL 0x \
  --private-key $HOOK_OWNER_KEY --rpc-url $RPC
```



#### 3.9.5 MemeverseUniswapHookUpgradeable（UUPS）升级检查

Hook implementation 提供 UUPS 升级入口（`_authorizeUpgrade` `onlyOwner`）。`_authorizeUpgrade` 直接内置 on-chain `poolManager` drift 检查：通过 `ImmutableState(newImplementation).poolManager()` 读取新 implementation 的 immutable PoolManager，与当前 `poolManager` 比较，不匹配 revert `UpgradePoolManagerMismatch`。无代码目标或 getter 缺失/调用 revert 时由该外调自身的 ABI-decode/空返回回滚 fail closed（不另设命名错误）。（描述性背景（context/rationale）：这是运维护栏而非安全边界（恶意 owner 可伪造 getter 绕过））。off-chain pre-check 仍建议执行作为双保险。

account-session feature 的 Hook implementation 与 SwapFacet 属于同一兼容 release unit，须成对升级。已上线环境不得将两个 artifact 的两笔顺序升级交易宣称为安全。此类上线变更必须另有明确批准的原子性、回滚与兼容性 runbook。（描述性背景（context/rationale）：该 feature 不需要 persistent state migration，也不新增 Event）。

**Pre-check：**

```bash
cast call $HOOK_PROXY "poolManager()(address)" --rpc-url $RPC
# 记录当前 Hook proxy PoolManager

cast call $NEW_IMPL "poolManager()(address)" --rpc-url $RPC
# 必须等于当前 Hook proxy poolManager()

# 带推荐结算的布局才有的预检：必须返回 Registry proxy 地址（非零；`initialize` 只校验非零，地址正确性由部署清单人工核对）
# 调用失败即停止，不得把旧布局的 hook proxy 升级到带推荐结算的实现
cast call $HOOK_PROXY "referralRegistry()(address)" --rpc-url $RPC
```

**描述性背景（context/rationale）**：`poolManager` 地址不在 proxy storage 中，它是字节码级绑定（在 implementation constructor 中设置的 immutable 或 constructor 参数），故升级守卫经新 implementation 的 getter 与当前值比对；守卫链完整语义（直接读取 → `UpgradePoolManagerMismatch`；无代码目标或 getter 缺失/调用 revert 由外调自身的 ABI-decode/空返回回滚 fail closed、运维护栏定性）见本节上文。若绕过该守卫（如恶意 owner 伪造 getter），hook 回调将指向错误目标，所有 swap 和流动性操作会永久失效。

**Post-check：**

```bash
cast call $HOOK_PROXY "poolManager()(address)" --rpc-url $RPC
# 应仍等于预期 PoolManager

# 3 facet 地址存 Router storage, 经 setFacet 升级后核验指针已更新
cast call $HOOK_PROXY "swapFacet()(address)" --rpc-url $RPC
# 应等于记录的 SwapFacet 地址（非零；代码存在性由人工用 cast codehash 确认）

cast call $HOOK_PROXY "dynamicFeeFacet()(address)" --rpc-url $RPC
# 应等于记录的 DynamicFeeFacet 地址（非零；代码存在性由人工用 cast codehash 确认）

cast call $HOOK_PROXY "settlementFacet()(address)" --rpc-url $RPC
# 应等于记录的 SettlementFacet 地址（非零；代码存在性由人工用 cast codehash 确认）

# facet 部署时 poolManager 一致性（initialize/setFacet 经 _requireFacetPoolManager 对 3 facet 强制）
cast call $SWAP_FACET "poolManager()(address)" --rpc-url $RPC
# 应等于 Hook proxy poolManager()
cast call $SETTLEMENT_FACET "poolManager()(address)" --rpc-url $RPC
# 应等于 Hook proxy poolManager()
cast call $DYNAMIC_FEE_FACET "poolManager()(address)" --rpc-url $RPC
# 应等于 Hook proxy poolManager()

cast call $HOOK_PROXY "lpTokenImplementation()(address)" --rpc-url $RPC
# 应等于记录的 LP token implementation
```

Hook 对 ABI 中不存在的 selector 统一回退 `UnsupportedSelector(selector)`；接线校验使用上文 `swapFacet()` / `dynamicFeeFacet()` / `settlementFacet()`。

**带推荐结算的 hook 存储布局检查**：（描述性背景（context/rationale）：现行布局删除了 hook 的旧 referral 字段，并在 `IMemeverseHookStorage.sol` 尾部追加 `referralCache`、`rebateCustody` 与 `referralRegistry`，相对旧布局属破坏性存储布局变更——现行 hook 存储布局是新部署的初始布局）。旧布局的 hook proxy 不得 `upgradeToAndCall` 到它，只能系统级全新部署（见 §3.10.1）。后续 hook 升级必须保持只在尾部追加，并保留 `referralRegistry` 指针、`referralCache` 与 `rebateCustody`；升级前预检见本节 Pre-check 代码块的最后一条（`$HOOK_PROXY` = hook proxy）；预检不通过就停止，不得把旧布局的 hook proxy 升级到带推荐结算的实现；升级后 post-check 追加：

```bash
cast call $HOOK_PROXY "referralRegistry()(address)" --rpc-url $RPC
# 应仍等于 Registry proxy 地址（非零；`initialize` 只校验非零，地址正确性由部署清单人工核对）
```

完成后执行 swap / liquidity smoke tests，覆盖至少一次 swap 路径和一次 add/remove liquidity 路径。

Hook ownership transfer 即升级授权转移（描述性背景（context/rationale）：UUPS 下只有一个 owner，无 ProxyAdmin 对齐需求）。

#### 3.9.6 POLSplitterUpgradeable 升级顺序约束

**描述性背景（context/rationale）**：POLSplitterUpgradeable 的 storage 中保存了 `launcher` 和 `polend` 的 proxy 地址（在 `initialize` 时从 `launcher.polend()` 读取写入）。这些地址是 POLSplitterUpgradeable 运行时的核心依赖——`split`、`settle`、`redeemPT` 等函数都通过这些地址回调 Launcher 和 POLendUpgradeable。

**升级 POLSplitterUpgradeable 时的约束：**

1. 升级本身**不会**改变 storage 中的 `launcher`/`polend` 地址。`upgradeToAndCall` 只替换 implementation 指针，不碰 proxy storage
2. 确保 `launcher` 和 `polend` proxy 在升级前后都在线且地址未变
3. 如果新 POLSplitterUpgradeable implementation 的 `initialize` 逻辑有变化，不要误触发 re-initialization——`Initializable` modifier 会阻止，但要确认新 implementation 没有绕过 `initializer` 的路径
4. 升级完成后，验证 `launcher.polend()` 和 `launcher.polSplitter()` 返回值仍然正确（见 3.9.7）

**storage 地址不变：** 升级本身不会改变 proxy storage 中的 `launcher`/`polend`/`polSplitter` 地址。`upgradeToAndCall` 只替换 implementation 指针，三个合约的地址引用在升级前后保持一致。

**升级顺序建议：** 如果同时升级 Launcher + POLendUpgradeable + POLSplitterUpgradeable，建议先升级 POLendUpgradeable 和 POLSplitterUpgradeable，最后升级 Launcher。这样在升级窗口期内，Launcher 始终指向已更新的依赖。（描述性背景（context/rationale）：这是防御性运维建议，不是代码强制约束——因为 storage 地址不变，任何顺序都不会破坏运行时回调链。）

#### 3.9.7 升级后 Readiness Checks

升级完成后必须验证 proxy 的功能正常。以下是按合约分类的检查清单：

**通用检查（所有 UUPS 合约）：**

```bash
# 确认 proxy 的 implementation 指针已更新
# ERC1967 implementation slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
cast storage $PROXY \
  0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc \
  --rpc-url $RPC
# 返回值应等于 $NEW_IMPL 地址

# 确认 new implementation 的 UUPS UUID
cast call $NEW_IMPL "proxiableUUID()(bytes32)" --rpc-url $RPC
# 返回值应等于 ERC1967 implementation slot:
# 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc

```

**UUPS guard sanity check（可选，负向验证，不计入 readiness 通过条件）：**

通过 `$PROXY` 调用 `proxiableUUID()` 应因 `notDelegated` guard 以 `UUPSUnauthorizedCallContext()` revert。这是可选诊断的预期成功信号，不是 readiness failure。

自动化脚本必须断言回退错误精确为 `UUPSUnauthorizedCallContext()`；任何其他失败均为运维故障，不能视为通过。

```bash
expected_revert_selector=$(cast sig "UUPSUnauthorizedCallContext()")
if result=$(cast call "$PROXY" "proxiableUUID()(bytes32)" --rpc-url "$RPC" 2>&1); then
  echo "Unexpected success: proxy proxiableUUID() must revert" >&2
  exit 1
fi
if ! printf '%s\n' "$result" | grep -Fq "$expected_revert_selector"; then
  echo "Unexpected revert: expected UUPSUnauthorizedCallContext()" >&2
  printf '%s\n' "$result" >&2
  exit 1
fi
```

**MemeverseLauncherUpgradeable：**

```bash
cast call $LAUNCHER_PROXY "owner()(address)" --rpc-url $RPC
# 应等于预期 owner 地址

# polend 与 getCanonicalSwapDependencies() 是仅有的 direct getter（前者不在 LauncherContracts 内，后者为 router 热路径定向读）
cast call $LAUNCHER_PROXY "polend()(address)" --rpc-url $RPC
# 应等于 POLendUpgradeable proxy 地址

# 其余接线地址经一次 getLauncherContracts() typed decode 读出（12 个 address，按 struct 声明顺序）
# 字段顺序：localLzEndpoint, lzEndpointRegistry, yieldDispatcher, memeverseRegistrar,
#          memeverseProxyDeployer, memeverseSwapRouter, polSplitter, launchImpl,
#          memeverseUniswapHook, settlementImpl, feePreviewReader, liquidityImpl
cast call $LAUNCHER_PROXY \
  "getLauncherContracts()(address,address,address,address,address,address,address,address,address,address,address,address)" \
  --rpc-url $RPC
# 逐字段校验（返回值按上面顺序的第 N 个）：
#   [2] lzEndpointRegistry     == 预期 LzEndpointRegistry 地址
#   [3] yieldDispatcher        == 预期 YieldDispatcher 地址（readiness 错误串 LAUNCHER_YIELD_DISPATCHER_NOT_READY；本链接线校验：env == 本链 launcher 存储值，不校验跨链地址相等）
#   [4] memeverseRegistrar   == 预期 Registrar 地址
#   [5] memeverseProxyDeployer == 预期 ProxyDeployer 地址（readiness 错误串 LAUNCHER_PROXY_DEPLOYER_NOT_READY）
#   [7] polSplitter           == POLSplitterUpgradeable proxy 地址
#   [8] launchImpl            == 当前接线的 MemeverseLaunchImpl（非零；codeless 地址在实际 delegatecall/view 调用处 fail closed）
#   [9] memeverseUniswapHook  == Hook proxy 地址
#  [10] settlementImpl        == MemeverseSettlementImpl（非零；codeless 地址在实际 delegatecall/view 调用处 fail closed）
#  [11] feePreviewReader      == MemeverseFeePreviewReader（非零；codeless 地址在 view 调用处 fail closed）
#  [12] liquidityImpl         == MemeverseLiquidityImpl（非零；codeless 地址在实际 delegatecall/view 调用处 fail closed）
# impl 类字段可用 cast codehash $IMPL --rpc-url $RPC 人工二次确认代码存在
# 人工核对（registry 探针不覆盖的残余）：逐链 *_EID env 对照 LayerZero 官方 EID 表——registrar / center 部署期 setPeer 直消费该 env（MemeverseScript.s.sol::_deployRegistrationCenter / ::_deployMemeverseRegistrar，不经 registry），远端 eid 同源错配漏检；逐链 OMNICHAIN_MEMECOIN_STAKER env 对照该链 MemeverseScript.s.sol::_getDeployedOmnichainMemecoinStaker(nonce) 预测地址，且各链 env 值跨链同址——interoperation 构造烘焙该值作远端 OFT SendParam.to，跨链等价无 readiness 覆盖（拓扑前提与错配后果见 docs/spec/verse/deployment.md §6 staker 层条目）
# 人工核对（跨链预测层等价）：各链 MemeverseProxyDeployer 同址 ∧ MemecoinYieldVault / MemecoinDaoGovernorUpgradeable / GovernanceCycleIncentivizerUpgradeable 三实现 pin 各链同值——治理组件预测地址跨链等价无机器闸门，跨链等价仅此人工核对覆盖（拓扑前提与错配后果见 docs/spec/verse/deployment.md §6 治理组件预测层条目）
```

fee sibling 进 readiness check：`settlementImpl`、`liquidityImpl` 与 `feePreviewReader` 由脚本 `_requireDeploymentReady` 经一次 `getLauncherContracts()` typed decode 后取值（同一次 decode 也读出 `launchImpl`）；（描述性背景（context/rationale）：脚本不再对这些 sibling 做代码存在性预检，launcher sibling 码检 helper 及对应具名 readiness 错误已删除）；地址正确性由部署清单人工核对；它们均为用户路径上使用的 delegatecall/view sibling（`changeStage` Locked→Unlocked 会 delegatecall `settlementImpl`，Genesis→Locked 成功路径会 delegatecall `liquidityImpl`，`feePreviewReader` 供链下预览），未接线/无代码时运行时 `SettlementImplNotSet` / `LiquidityImplNotSet` 守卫与实际 delegatecall/view 调用处的 ABI-decode/空返回回滚 fail closed（描述性背景（context/rationale）：不再有阻断 registration 打开的具名 readiness 错误）。

> readiness 经一次 typed decode `getLauncherContracts()` 读出全部依赖字段（launcher 的 direct config getter 仅有 router 热路径消费的 `getCanonicalSwapDependencies()`（返回 hook/splitter 两字段）与 `polend()`（不在 `LauncherContracts` 内）；`memeverseRegistrar()` / `memeverseProxyDeployer()` / `yieldDispatcher()` / `polSplitter()` 无 direct getter）。

`creditFactory` 进 readiness check：（描述性背景（context/rationale）：POLendUpgradeable 的 `creditFactory` 指针不再由脚本做代码存在性预检，原 creditFactory 读回与码检已删除；用户路径接线指针——`leveragedGenesisWithCredit` 经 `IGenesisCreditRegistry(creditFactory).creditOf(uAsset)` 解析 GenesisCredit）。未设 `CREDIT_FACTORY_PROXY` 时 `_buildPOLendCreationCode` 写入的 owner 兜底占位是无代码 EOA（非零但无代码），须由部署清单人工核对：`cast call $POLEND_PROXY "creditFactory()(address)" --rpc-url $RPC` 应返回已部署的 `GenesisCreditRegistry` 地址；若仍是占位，系统开放后首次 `leveragedGenesisWithCredit` 对无代码地址 staticcall 返空并 `abi.decode` revert（fail closed），credit 路径阻断至 `setCreditFactory`。

`staker` 地址进 readiness check：（描述性背景（context/rationale）：`OMNICHAIN_MEMECOIN_STAKER` 不再由脚本做代码存在性预检，原 staker 码检与具名错误已删除）；staker 的 readiness 检查仅限该地址的 `localEndpoint()` 读回（见下条 `STAKER_ENDPOINT_NOT_READY`），codeless 地址在 `_readAddress` 读回处 fail closed；`memeverseLauncher()` 反向指针读回属于 `MEMEVERSE_YIELD_DISPATCHER`（见下条 `YIELD_DISPATCHER_LAUNCHER_NOT_READY`），staker 无该读回；错配置/错合约与跨链地址等价仍属部署清单人工核对项（`cast call $OMNICHAIN_MEMECOIN_STAKER --rpc-url $RPC` 应可读到预期 getter/代码）。

**描述性背景（context/rationale）**：认识论边界：`STAKER_ENDPOINT_NOT_READY` endpoint 读回与其余本链读回均为本链局部检查——源链 interoperation 构造烘焙的 `OMNICHAIN_MEMECOIN_STAKER` 直接充当远端 OFT `SendParam.to`（`MemeverseOmnichainInteroperation.sol::_buildStakingSendParam`），其跨链地址等价（== gov 链真实 staker proxy）无任何 readiness 覆盖，唯一防线是部署清单人工核对（见上方逐字段校验区人工核对行）；拓扑前提与错配后果的权威条目见 [deployment.md §6 staker 层拓扑事实](spec/verse/deployment.md)。

`staker` endpoint 读回进 readiness check：脚本 `_readAddress(OMNICHAIN_MEMECOIN_STAKER, "localEndpoint()")` 读回值须 `== endpoints[uint32(block.chainid)]`（错误串 `STAKER_ENDPOINT_NOT_READY`）——与 dispatcher 读回对称（`YIELD_DISPATCHER_ENDPOINT_NOT_READY`），拦截 endpoints 配成非零但错误值时 `lzCompose` 恒 `PermissionDenied` 的配置错误。

dispatcher endpoint 读回进 readiness check：脚本 `_readAddress(MEMEVERSE_YIELD_DISPATCHER, "localEndpoint()")` 读回值须 `== endpoints[uint32(block.chainid)]`（错误串 `YIELD_DISPATCHER_ENDPOINT_NOT_READY`）——拦截 endpoints 配成非零但错误值时 `lzCompose` 恒 `PermissionDenied` 的配置错误。

`lzEndpointRegistry` 读回进 readiness check：脚本 typed decode `getLauncherContracts()` 后断言 `launcherContracts.lzEndpointRegistry == LZ_ENDPOINT_REGISTRY`（错误串 `LAUNCHER_REGISTRY_NOT_READY`，预期值由 `_loadReadinessEnv` 从 `LZ_ENDPOINT_REGISTRY` env 装载）——与其余五个依赖 pin 同型，捕获跨会话/双角色部署下 launcher 烧入值与当日 env 漂移（registry 换 nonce 重部署或 env 抄错）；（描述性背景（context/rationale）：该 env pin 不再单独做代码存在性码检，`_requireRegistrationCenterReady` 与部署就绪侧的重复码检同样删除；不做 `address.code.length` 预检，改由功能性接口探针 fail closed）——`MemeverseScript.s.sol::_requireRegistrationCenterReady` 在 `_readAddress(registrationCenter, "lzEndpointRegistry()")` 等值检查之后新增对 registry 的直接接口探针 `MemeverseScript.s.sol::_readLzEndpointIdOfChain(uint32(block.chainid))`：对 `lzEndpointIdOfChain(uint32)` 的 low-level staticcall 必须成功且返回 >= 32 字节，codeless / revert / 缺 selector 的 registry 均以既有错误串 `REGISTRY_PROBE_CALL_FAILED` 失败（不新增具名错误）；该探针在 `::_openSupportedUAssetsAfterReadiness` 的 `_ensureCanonicalPairReserve()` 写入任何 reserve 状态之前、以及 `::onboardUAsset` 的任何 onboarding 写入（fund metadata、dust reserve、credit、whitelist）之前执行。部署就绪/开闸路径另经 `MemeverseScript.s.sol::_requireRegistryPairsReady` 对 `lzEndpointIdOfChain` 做全链对内容探针与本地 EID 锚点读回；launcher/pin 同指错地址的等值穿透仍属部署清单人工核对范围；registry 为 initialize-only（无 setter），错配无法运行时修复、只能重部署，故须在 registration 打开前拦截；受影响运行时路径为 `MemeverseLaunchImpl.sol::_lzConfigure` 远端注册 `lzEndpointIdOfChain`→`setPeer` 与 `MemeverseSettlementImpl.sol::_sendRedeemedFeesCrossChain` 跨链 fee 分发 EID 解析，及 view 报价路径 `MemeverseFeePreviewReader.sol::quoteDistributionLzFee`（读 `contracts.lzEndpointRegistry` 解析 govEndpointId）。覆盖面含 launcher 字段与两个自有 registry 读回：center 侧 `MemeverseScript.s.sol::_requireRegistrationCenterReady` 追加断言：经 `_readAddress(registrationCenter, "lzEndpointRegistry()")` staticcall 读回的值 `== LZ_ENDPOINT_REGISTRY`（错误串 `REGISTRATION_CENTER_REGISTRY_NOT_READY`，与 `DAY()` 读回同型；center 为 proxy 部署（UUPS），`lzEndpointRegistry` 为 `initialize` 写入的 storage 且无 setter，错配运行时不可修复、仍须重部署——fail-closed 结论不变），并在其后对 registry 执行上述 `lzEndpointIdOfChain(uint32(block.chainid))` 直接接口探针（`REGISTRY_PROBE_CALL_FAILED`）；interoperation 侧引入新必需 env `MEMEVERSE_OMNICHAIN_INTEROPERATION`（`_loadScriptEnv` / `_loadReadinessEnv` 双装载，经 `_optionalEnvAddress` 装载、与 POLEND/POLSPLITTER 同型：`run()` 部署 `MemeverseOmnichainInteroperation` 后回写实际地址、同 run 的 readiness 用回写值，无需预填；standalone readiness 必须提供该 env，缺失/无代码地址时 `_requireDeploymentReady` 的 `_readAddress(..., "LZ_ENDPOINT_REGISTRY()")` 读回以 `STATICCALL_ADDRESS_FAILED` fail closed（描述性背景（context/rationale）：不再有独立具名码检错误）；env 值无需等于实际部署地址（回写覆盖）），`_requireDeploymentReady` 断言 `_readAddress(..., "LZ_ENDPOINT_REGISTRY()") == LZ_ENDPOINT_REGISTRY`（错误串 `INTEROPERATION_REGISTRY_NOT_READY`，预期值同源 `LZ_ENDPOINT_REGISTRY` env）；受影响运行时路径相应补 `MemeverseRegistrationCenterUpgradeable.sol::quoteSend` 与 `MemeverseOmnichainInteroperation.sol::memecoinStaking` 治理链在异链时的跨链 OFT send，及 view 报价 `MemeverseOmnichainInteroperation.sol::quoteMemecoinStaking`（治理链在异链时，经共享 `_buildStakingSendParam` 消费同一 immutable）。内容探针把校验面从「registry 地址相等」扩到「registry 内容正确」：脚本 `_requireDeploymentReady` 对 `MemeverseScript.s.sol::_chainsInit` 装载的单源链表（`_chainsInit` 同时吸收 `omnichainIds` 赋值，链表与 `endpointIds` env 装载同源单点）全 4 链逐一断言 `ILzEndpointRegistry(LZ_ENDPOINT_REGISTRY).lzEndpointIdOfChain(chainId) == endpointIds[chainId]`（错误串 `REGISTRY_PAIR_NOT_READY`），并断言本地锚点 `lzEndpointIdOfChain(uint32(block.chainid)) == 本地 endpoint 的 eid() 读回`（错误串 `REGISTRY_LOCAL_EID_NOT_READY`，env 无关的链上真值锚、覆盖本链切片）。三个漂移向量由此覆盖：跨会话 env 分叉（上述各 pin 只验地址相等；registry 内表内容由内容探针另行覆盖）、registry 换 nonce 重部署后旧实例存活（env pin 仍指旧地址、其表内容陈旧）、开闸前 owner 经 `LzEndpointRegistry.sol::setLzEndpointIds` 重指表项。覆盖面 carve-out：完整 registry 全链对内容探针与本地锚点覆盖 `run()`、`::openSupportedUAssetsAfterReadiness` 与 `::checkPerChainRegistrationReadiness` 三条路径（`::checkPerChainRegistrationReadiness` 复用同一共享探针 helper `MemeverseScript.s.sol::_requireRegistryPairsReady`）；`::onboardUAsset` 调 `_requireRegistrationCenterReady` 与 `_requireSwapReady`（见 §3.1.1）、不经 `_requireDeploymentReady`，完整内容探针与本地锚点在该路径不触发，但 `_requireRegistrationCenterReady` 的最小 registry 接口探针仍生效且先于任何 onboarding 写入（规范流程下首次开闸必经 `::openSupportedUAssetsAfterReadiness`——launcher fundMetaDatas UETH/UUSD 检查强制——探针仍先行校验，仅当以 `::onboardUAsset` 非规范地直开 UETH/UUSD 首次白名单、或完全绕过脚本时才绕过完整内容探针；新 uAsset 的 canonical onboard 路径本就不经完整内容探针，仅经最小接口探针（见上句 carve-out））。（描述性背景（context/rationale）：认识论边界：单会话 run() 内探针恒真（`MemeverseScript.s.sol::_deployLzEndpointRegistry` 与探针同源读同一 `endpointIds` env，自洽校验，价值在跨会话 / standalone readiness）；开闸后 owner 重指不在闸门射程（运行时无 registry 内容校验）；远端链同源同错（env 全链抄错同一 eid）仍盲，仅本链切片由锚点覆盖）。（描述性背景（context/rationale）：残余观察：registrar / registration center 部署期 `setPeer` 直接消费 `endpointIds` env、不经 registry（`MemeverseScript.s.sol::_deployRegistrationCenter` / `::_deployMemeverseRegistrar`），远端 eid 同源错配任何 registry 探针不覆盖，属部署清单人工核对步骤（见上方逐字段校验区人工核对行））。部署期另有预测-vs-实际断言闸门：`MemeverseScript.s.sol::_deployLzEndpointRegistry` 在 CREATE3 部署后、`setLzEndpointIds` 写入 pairs 前 `require` 实际部署地址 == `LZ_ENDPOINT_REGISTRY` env pin（错误串 `REGISTRY_DEPLOY_MISMATCH`，先例 `YIELD_DISPATCHER_PROXY_MISMATCH` 同型）；操作前提：执行该部署步骤前，先经 `MemeverseScript.s.sol::_getDeployedLzEndpointRegistry(nonce)` 取当前 nonce 的 CREATE3 预测地址预填该 env；失败形态：forge 全量模拟在 broadcast 前中止整个 run——无链上孤儿实例、无部分 pairs 写入。implementation 侧同型部署闸门：`MemeverseScript.s.sol::_deployImplementation`（覆盖 Memecoin / MemecoinYieldVault / GovernanceCycleIncentivizer 三个 implementation artifact，错误串 `MEMECOIN_IMPLEMENTATION_DEPLOY_MISMATCH` / `MEMECOIN_VAULT_IMPLEMENTATION_DEPLOY_MISMATCH` / `CYCLE_INCENTIVIZER_IMPLEMENTATION_DEPLOY_MISMATCH`）、`MemeverseScript.s.sol::_deployMemecoinPOLImplementation`（MemePol，错误串 `POL_IMPLEMENTATION_DEPLOY_MISMATCH`）与 `MemeverseScript.s.sol::_deployMemecoinGovernorImplementation`（MemecoinDaoGovernor，错误串 `MEMECOIN_GOVERNOR_IMPLEMENTATION_DEPLOY_MISMATCH`）三个函数同样在 CREATE3 `deploy(...)` 返回后断言实际地址 == 对应 env pin（`*_DEPLOY_MISMATCH` 族，implementation 侧共五个断言）；操作前提为先经 `MemeverseScript.s.sol::_getDeployedImplementation(nonce)` 取当前 nonce 的 CREATE3 预测地址预填五个 env，失败形态同 registry 闸门。proxy deployer 本体另设同型闸门：`MemeverseScript.s.sol::_deployMemeverseProxyDeployer` 在 CREATE3 `deploy(...)` 返回后断言实际部署地址 == `MEMEVERSE_PROXY_DEPLOYER` env pin（错误串 `MEMEVERSE_PROXY_DEPLOYER_DEPLOY_MISMATCH`，同属 `*_DEPLOY_MISMATCH` 族）——launcher 接线消费该 pin（`MemeverseScript.s.sol::_deployMemeverseLauncher` 的 initialize 烧入），错 nonce 预填会使 fresh 实例孤儿化而部署事务绿灯，故部署期断言实际地址 == pin、错配在 broadcast 前中止；操作前提为先经 `MemeverseScript.s.sol::_getDeployedMemeverseProxyDeployer(nonce)` 取当前 nonce 的 CREATE3 预测地址预填该 env，失败形态同 registry 闸门（无链上孤儿实例）。yieldDispatcher 本体另设同型闸门：`MemeverseScript.s.sol::_deployYieldDispatcher` 在部署返回后断言实际部署地址 == `MEMEVERSE_YIELD_DISPATCHER` env pin（错误串 `YIELD_DISPATCHER_DEPLOY_MISMATCH`，同属 `*_DEPLOY_MISMATCH` 族）——launcher 接线与 readiness 消费该 pin（`MemeverseScript.s.sol::_requireDeploymentReady` 的 `LAUNCHER_YIELD_DISPATCHER_NOT_READY` 身份读回），错 nonce 预填同理孤儿化；操作前提为先经 `MemeverseScript.s.sol::_getDeployedYieldDispatcher(nonce)` 取当前 nonce 预测地址预填该 env，失败形态同 registry 闸门（无孤儿实例）。staker 本体另设同型闸门：`MemeverseScript.s.sol::_deployOmnichainMemecoinStaker` 在部署返回后断言实际部署地址 == `OMNICHAIN_MEMECOIN_STAKER` env pin（错误串 `OMNICHAIN_MEMECOIN_STAKER_DEPLOY_MISMATCH`，同属 `*_DEPLOY_MISMATCH` 族）——该 pin 被 `MemeverseScript.s.sol::_deployMemeverseOmnichainInteroperation` 作为构造 immutable 烧入（无 setter、部署函数无回写），错 nonce 预填使 fresh staker 孤儿化且 interoperation 不可逆接旧地址，混合 nonce 跨链会话下还可能把陈旧/未落地地址编码进远端 OFT 发送参数；操作前提为先经 `MemeverseScript.s.sol::_getDeployedOmnichainMemecoinStaker(nonce)` 取当前 nonce 预测地址预填该 env，失败形态同 registry 闸门（无孤儿实例）。

五个 implementation 指针进 readiness check：`MemeverseProxyDeployer` 构造烧入的 memecoin / POL / vault / governor / incentivizer 五个 implementation 指针由脚本 `_requireDeploymentReady` 经 `_readAddress(MEMEVERSE_PROXY_DEPLOYER, "memecoinImplementation()")` 等 getter 逐个读回，先做实现指针码检（错误串 `MEMECOIN_IMPLEMENTATION_CODE_NOT_READY` / `POL_IMPLEMENTATION_CODE_NOT_READY` / `VAULT_IMPLEMENTATION_CODE_NOT_READY` / `GOVERNOR_IMPLEMENTATION_CODE_NOT_READY` / `INCENTIVIZER_IMPLEMENTATION_CODE_NOT_READY`），再对照各自 env pin 做身份读回（错误串 `PROXY_DEPLOYER_MEMECOIN_IMPLEMENTATION_NOT_READY` / `PROXY_DEPLOYER_POL_IMPLEMENTATION_NOT_READY` / `PROXY_DEPLOYER_VAULT_IMPLEMENTATION_NOT_READY` / `PROXY_DEPLOYER_GOVERNOR_IMPLEMENTATION_NOT_READY` / `PROXY_DEPLOYER_INCENTIVIZER_IMPLEMENTATION_NOT_READY`）；`_loadReadinessEnv` 相应硬装载五个 env `MEMECOIN_IMPLEMENTATION` / `POL_IMPLEMENTATION` / `MEMECOIN_VAULT_IMPLEMENTATION` / `MEMECOIN_GOVERNOR_IMPLEMENTATION` / `CYCLE_INCENTIVIZER_IMPLEMENTATION`（同 `OMNICHAIN_MEMECOIN_STAKER` 先例：standalone readiness 入口 `MemeverseScript.s.sol::openSupportedUAssetsAfterReadiness` 必须提供）。（描述性背景（context/rationale）：认识论边界与 registry 内容探针同型：单会话 `run()` 内身份读回恒真（两侧同源 env），价值在跨会话/standalone readiness；两拦截面分工——码检在任意会话拦截「预测未落地（codeless）pin」，身份读回拦截跨会话 env 漂移）。覆盖面 carve-out：`MemeverseScript.s.sol::onboardUAsset` 经 `MemeverseScript.s.sol::_requireRegistrationCenterReady` 与 `MemeverseScript.s.sol::_requireSwapReady`（见 §3.1.1）、不经 `_requireDeploymentReady`，五个 implementation 指针探针在该路径不触发（同完整 registry 内容探针的已文档化 carve-out；`_requireRegistrationCenterReady` 的最小 registry 接口探针仍在该路径生效并先于任何 onboarding 写入），但五个 env 硬装载对 `::onboardUAsset` 同样生效——`_loadReadinessEnv` 为 `::openSupportedUAssetsAfterReadiness` / `::onboardUAsset` / `::checkPerChainRegistrationReadiness` 三入口共享，任一缺失即在装载处 revert、探针未及运行。

`endpoint` 能力校验进 readiness check：脚本 `_requireDeploymentReady` 对 `endpoints[uint32(block.chainid)]` 执行 `composeQueue(address,address,bytes32,uint16)` selector staticcall 探针（占位参数，错误串 `ENDPOINT_COMPOSE_QUEUE_NOT_READY`）；（描述性背景（context/rationale）：原 endpoint 代码存在性预检已删除——EOA/无返回数据的地址在该探针处因返回为空 fail closed）。身份读回（staker/dispatcher `localEndpoint()` == `endpoints[chainid]`）两侧同源——部署函数用同一 `endpoints[chainid]` 填构造器——env 配错时同步通过、无法拦截；能力探针把 `endpoint` env 配成非 LZ 合约（EOA/缺 composer 面的合约）在系统打开前转为具名失败。全跨链栈（OFT `sendCompose`/`lzCompose`、两 composer `verifySettle` 的 `composeQueue` 读）共享该假设。

独立入口 `openSupportedUAssetsAfterReadiness` 与 `run()` 流程一致：内部先 `_loadReadinessEnv()` 装载上方各 readiness check 条目所列全部必需 env（枚举不在此复述、以上方条目为准并随其演进，含五个 implementation 指针 env），再 `_chainsInit()` 装载全部 4 链 ENDPOINT/EID env；任一 env 缺失时该入口响亮 revert，而非静默跳过检查。

registration center `DAY` 读回进 readiness check：`MemeverseScript.s.sol::_requireRegistrationCenterReady`（由 `::_openSupportedUAssetsAfterReadiness` 与 `::onboardUAsset` 两条 registration 打开路径调用）断言 `IMemeverseRegistrationCenter(registrationCenter).DAY() == expectedRegistrationDay`（脚本存储变量，`_loadReadinessEnv` 从 `EXPECTED_DAY` env 装载：testnet 部署在 `.env` 设 `EXPECTED_DAY=180` 保留快窗，未设默认生产值 `24 * 3600`；错误串 `REGISTRATION_DAY_NOT_READY`）；（描述性背景（context/rationale）：原 center 代码存在性预检已删除，codeless center 在 `DAY()` 接口读回的 ABI-decode/空返回处 fail closed）；`lzEndpointRegistry()` 读回另经 `_readAddress` fail closed；在 `lzEndpointRegistry()` 等值检查之后，`_requireRegistrationCenterReady` 还对 registry 执行直接功能性接口探针 `MemeverseScript.s.sol::_readLzEndpointIdOfChain(uint32(block.chainid))`（low-level staticcall `lzEndpointIdOfChain(uint32)` 必须成功且返回 >= 32 字节，codeless / revert / 缺 selector 的 registry 以既有错误串 `REGISTRY_PROBE_CALL_FAILED` 失败；不新增具名错误；（描述性背景（context/rationale）：不是 `address.code.length` 预检））——该探针在 `::_openSupportedUAssetsAfterReadiness` 的 `_ensureCanonicalPairReserve()` 写入任何 reserve 状态之前、以及 `::onboardUAsset` 的任何 onboarding 写入之前执行，`::onboardUAsset` 仍不运行完整 registry 内容探针/本地 EID 锚点（`MemeverseScript.s.sol::_requireRegistryPairsReady` carve-out 不变）；`DAY` 为源码级 `constant`，错误值烧入 implementation 字节码、无 setter 可救；该断言把「测试值漏改生产值」从人工记忆转为部署闸门，fail-closed 朝向生产值（mainnet 漏改 180 会被阻断），任一路径失配即阻断 registration 打开。

依赖 launcher back-reference 进 readiness check：脚本 `_requireDeploymentReady` 断言 registrar / proxyDeployer / yieldDispatcher 三个依赖的反向指针各自指回 Launcher proxy——`_readAddress(MEMEVERSE_REGISTRAR, "MEMEVERSE_LAUNCHER()") == MEMEVERSE_LAUNCHER`（错误串 `REGISTRAR_LAUNCHER_NOT_READY`）、`_readAddress(MEMEVERSE_PROXY_DEPLOYER, "memeverseLauncher()") == MEMEVERSE_LAUNCHER`（错误串 `PROXY_DEPLOYER_LAUNCHER_NOT_READY`）、`_readAddress(MEMEVERSE_YIELD_DISPATCHER, "memeverseLauncher()") == MEMEVERSE_LAUNCHER`（错误串 `YIELD_DISPATCHER_LAUNCHER_NOT_READY`），与 `POLEND_LAUNCHER_NOT_READY` 读回同型——在单向 pin（launcher 烧入依赖地址）之外补依赖侧对角校验。

launcher `localLzEndpoint` pin：脚本 `MemeverseScript.s.sol::_checkMemeverseLauncherDeployment` 断言 `getLauncherContracts().localLzEndpoint == localEndpoint`（`endpoints[uint32(block.chainid)]` 装载的本链 endpoint 地址，错误串 `LAUNCHER_ENDPOINT_MISMATCH`，与同函数 `LAUNCHER_OWNER_MISMATCH` / `LAUNCHER_POLEND_MISMATCH` / `LAUNCHER_SPLITTER_MISMATCH` 同型）——launcher 烧入的本链 endpoint 与部署时 endpoint env 的漂移在部署核验即被拦截。

**MemeverseUniswapHookUpgradeable：**

```bash
cast call $HOOK_PROXY "poolManager()(address)" --rpc-url $RPC
# 应等于 Uniswap V4 PoolManager 地址

cast call $HOOK_PROXY "launcher()(address)" --rpc-url $RPC
# 应等于 Launcher proxy 地址

cast call $HOOK_PROXY "owner()(address)" --rpc-url $RPC
# 应等于 Hook owner 地址（UUPS 升级授权人）

# 3 facet 接线 readiness: 地址非零（codeless facet 在 poolManager() 读回处 fail closed；部署时须传与 hook 同一 poolManager）
cast call $HOOK_PROXY "swapFacet()(address)" --rpc-url $RPC
cast call $HOOK_PROXY "dynamicFeeFacet()(address)" --rpc-url $RPC
cast call $HOOK_PROXY "settlementFacet()(address)" --rpc-url $RPC
# 三者均应非零且指向已部署 facet；未接线阻断建池/swap/settlement 路径

# swap-ready 检查（脚本 _requireSwapReady 子检查全集，facet 检查未覆盖的不变量）:
# 注：codeless 地址在 _readAddress 读回探针处 fail closed
# 调用入口：open / openSupportedUAssetsAfterReadiness / onboardUAsset（onboard 在 owner / registration-center 检查后、四步写入前；MEMEVERSE_SWAP_ROUTER / MEMEVERSE_UNISWAP_HOOK 由 _loadReadinessEnv 可选装载）
# - hook flags: hook 的 flags 读回 == MEMEVERSE_HOOK_FLAGS（错误串 HOOK_FLAGS_NOT_READY）
# - launcher.memeverseSwapRouter == swapRouter（错误串 LAUNCHER_ROUTER_NOT_READY）
# - launcher.memeverseUniswapHook == hook（错误串 LAUNCHER_HOOK_NOT_READY）
# - router.hook == hook（错误串 ROUTER_HOOK_NOT_READY）
# - hook.launcher == launcher（错误串 HOOK_LAUNCHER_NOT_READY）
# - hook.poolInitializer == router（错误串 HOOK_POOL_INITIALIZER_NOT_READY）
# - hook.referralRegistry() 读回 Registry 地址且 Registry.hook() == hook（错误串 REFERRAL_REGISTRY_HOOK_NOT_READY；代码存在性不单检，codeless Registry 的 hook() 读回经 _readAddress fail closed）
# - router 与 hook 的 poolManager 对角一致（错误串 ROUTER_POOL_MANAGER_NOT_READY）
# lpTokenImplementation readiness 见 §3.9.5 与 §3.10 codehash 表
cast call $SWAP_ROUTER "poolManager()(address)" --rpc-url $RPC
# 必须等于 $HOOK_PROXY 的 poolManager() 读回；不一致时全部 swap/池初始化 NotPoolManager revert
# （错误串 ROUTER_POOL_MANAGER_NOT_READY）
```

**POLendUpgradeable：**

```bash
cast call $POLEND_PROXY "owner()(address)" --rpc-url $RPC
cast call $POLEND_PROXY "launcher()(address)" --rpc-url $RPC
# 应等于 Launcher proxy 地址

cast call $POLEND_PROXY "splitter()(address)" --rpc-url $RPC
# 应等于 POLSplitterUpgradeable proxy 地址

cast call $POLEND_PROXY "treasury()(address)" --rpc-url $RPC
# 应等于 POLEND_TREASURY 预期值

cast call $POLEND_PROXY "creditDebtCapRatio()(uint256)" --rpc-url $RPC
# 应等于预期 bps 值（合法域 [0, 10000]，部署值同 POLEND_CREDIT_DEBT_CAP_RATIO，推荐 5000）
```

**POLSplitterUpgradeable：**

```bash
cast call $SPLITTER_PROXY "owner()(address)" --rpc-url $RPC
cast call $SPLITTER_PROXY "launcher()(address)" --rpc-url $RPC
# 应等于 Launcher proxy 地址

cast call $SPLITTER_PROXY "polend()(address)" --rpc-url $RPC
# 应等于 POLendUpgradeable proxy 地址（back-reference）
```

**Governor / Incentivizer：**

```bash
# Governor: 这些检查证明当前 proxy 仍连接到预期的治理模型。
cast call $GOVERNOR_PROXY "name()(string)" --rpc-url $RPC
# 返回预期 DAO 名称，证明读到的是目标 Governor proxy。

cast call $GOVERNOR_PROXY "token()(address)" --rpc-url $RPC
# 返回预期投票 token 地址，证明投票权来源未漂移。

cast call $GOVERNOR_PROXY "votingDelay()(uint256)" --rpc-url $RPC
# 返回预期投票延迟，证明提案创建后到投票开始的等待期正确。

cast call $GOVERNOR_PROXY "votingPeriod()(uint256)" --rpc-url $RPC
# 返回预期投票周期，证明投票窗口长度正确。

cast call $GOVERNOR_PROXY "proposalThreshold()(uint256)" --rpc-url $RPC
# 返回预期提案门槛，证明发起提案所需投票权正确。

# 提案创建前：Governor 的 propose 使用 clock() - 1 做 proposer 门槛检查。
GOVERNOR_CLOCK="$(cast call $GOVERNOR_PROXY "clock()(uint48)" --rpc-url $RPC --json | jq -r '.[0]')"
PROPOSER_TIMEPOINT=$((GOVERNOR_CLOCK - 1))
cast call $YIELD_VAULT "getPastVotes(address,uint256)(uint256)" $PROPOSER $PROPOSER_TIMEPOINT --rpc-url $RPC
# 返回值必须不小于 proposalThreshold；这里使用 proposer timepoint，而非 proposal voting snapshot。

# 提案已创建后，先把 proposal id 放入 PROPOSAL_ID，再读取它的投票 snapshot。
: "${PROPOSAL_ID:?set PROPOSAL_ID to an existing proposal id}"
PROPOSAL_SNAPSHOT="$(cast call $GOVERNOR_PROXY "proposalSnapshot(uint256)(uint256)" $PROPOSAL_ID --rpc-url $RPC --json | jq -r '.[0]')"
CURRENT_CLOCK="$(cast call $GOVERNOR_PROXY "clock()(uint48)" --rpc-url $RPC --json | jq -r '.[0]')"
if (( PROPOSAL_SNAPSHOT >= CURRENT_CLOCK )); then
  printf 'proposal snapshot is not past: %s >= %s\n' "$PROPOSAL_SNAPSHOT" "$CURRENT_CLOCK" >&2
  exit 1
fi

# 仅在 proposal snapshot 已成为 past timepoint 后查询 quorum 与历史总票基数。
cast call $YIELD_VAULT "getPastTotalSupply(uint256)(uint256)" $PROPOSAL_SNAPSHOT --rpc-url $RPC
# 返回值必须达到 Governor 的 quorum 下限；低于该值时动态 quorum 也会被固定 minQuorum 覆盖。

cast call $GOVERNOR_PROXY "quorum(uint256)(uint256)" $PROPOSAL_SNAPSHOT --rpc-url $RPC
# 确认实际 quorum（动态资产票权与固定全量供给下限的较大值）。

# 部署后不按 vault 当前余额比例换算治理门槛。当前策略是完整 memecoin 供给提供安全分母、
# vault 质押资产提供投票权；vault 票权达到门槛前，治理处于未准备状态。

cast call $GOVERNOR_PROXY "governanceCycleIncentivizer()(address)" --rpc-url $RPC
# 返回 Incentivizer proxy 地址，证明 Governor 指向正确的激励合约。

cast call $GOVERNOR_PROXY "upgradeSupermajorityRatio()(uint256)" --rpc-url $RPC
# 返回预期升级超级多数比例，证明 Governor 自升级提案的更高通过门槛未漂移。

cast call $GOVERNOR_PROXY "state(uint256)(uint8)" $PROPOSAL_ID --rpc-url $RPC
# Governor 升级提案执行完成后应返回 Executed，即 OpenZeppelin Governor enum 值 7。

# Incentivizer
cast call $INCENTIVIZER_PROXY "governor()(address)" --rpc-url $RPC
# 应等于 Governor proxy 地址
```

**功能性冒烟测试（可选但建议）：**

- 对 FeePreviewReader 调用 `quoteDistributionLzFee(verseId)`（地址取 `getLauncherContracts().feePreviewReader`）确认 fee 计算逻辑正常
- 对 Hook 调用 `getHookPermissions()` 确认 hook 权限配置正确
- 对 Governor 调用 `state(proposalId)` 确认治理状态机正常

**per-uAsset 配置 readiness：**

每个支持的 `uAsset` 须有非零 `fundMetaDatas(uAsset).minTotalFund` 与 `fundBasedAmount`，且派生虚拟资产缓冲 `virtualAssets = minTotalFund × fundBasedAmount × 7 / 1000 > 0`（等价 `minTotalFund × fundBasedAmount >= 143`）；且 `POLendUpgradeable.settlementDustStates(uAsset).maxReserve > 0`。任一为空/为零会让该 `uAsset` 的建池/结算路径在打开后异常，须在 readiness 阶段逐 `uAsset` 校验。



### 3.10 Hook + Facet 部署流程

部署脚本 `script/DeployMemeverseHookProxy.s.sol` 通过 OutrunDeployer（CREATE3）按序部署核心 proxy 与 helper artifacts：

1. LP token implementation（`UniswapLP`，无依赖 helper artifact）
2. SwapFacet（`new SwapFacet(poolManager)`，须传与 hook 同一个 `POOL_MANAGER`）
3. DynamicFeeFacet（`new DynamicFeeFacet(poolManager)`，须传与 hook 同一个 `POOL_MANAGER`）
4. SettlementFacet（`new SettlementFacet(poolManager)`，须传与 hook 同一个 `POOL_MANAGER`）
5. Hook 实现（`MemeverseUniswapHookUpgradeable`，diamond Router）
6. Hook proxy（`ERC1967Proxy` + UUPS，initialize 绑定 owner/treasury/lpTokenImplementation/3 facet 地址/launcher/Registry）

部署必须按以上 6 步与第 6 步的 `initialize` 入参（末位 `referralRegistry_`）执行：Registry proxy 必须先于本流程就绪（环境变量 `MEMEVERSE_REFERRAL_REGISTRY`，取自 `referral` 批次输出的 `MEMEVERSE_REFERRAL_REGISTRY=<address>` 行），脚本在花费任何 CREATE3 salt 之前先探测它（见 §3.10.1）；完整顺序见 §3.10.1。

固定 salt 的 helper artifacts（`hookImplementation`、`lpTokenImplementation`、3 facet）由 `(deployer, DEPLOYMENT_NONCE)` 唯一确定。`hookProxy` 在同一 nonce 下经 hook-flag mining 选型：干净链上通常等于首个 flag candidate；若更早的 flag 候选被无关代码占用（implementation 不匹配），`_selectProxySalt` 会跳过并选用后续候选。同一 nonce 重跑：完整同配置 hook 部署幂等复用；fresh 路径上固定 salt 中间 artifact 已占用时，经 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact` 直接复用该地址并续跑；仅目标地址无代码而其 CREATE3 中间槽已消耗时 revert `ArtifactCreate3SaltConsumed`。

**所需环境变量**：

> 下表 6 个 `EXPECTED_*_CODEHASH` 仅在 **same-nonce 复用部署**（目标 nonce 的 hook proxy 已存在）时必需，任一未设脚本 `revert`（`ExpectedCodehashNotSet(envVar)`，统一 error，`envVar` 字段指明缺失的具体变量名）；fresh 部署可全部省略。其中 `EXPECTED_HOOK_PROXY_CODEHASH` 对应经 hook-flag mining 选址的 proxy，其余 5 个对应经固定 seed + nonce 预测的 artifact（implementation / lpTokenImplementation / 3 facet）。其余非 codehash 变量任何部署模式都必需。

| 变量 | 说明 |
| --- | --- |
| `PRIVATE_KEY` | 部署者私钥 |
| `OUTRUN_DEPLOYER` | 目标链 OutrunDeployer 地址 |
| `POOL_MANAGER` | 目标链 Uniswap v4 PoolManager 地址 |
| `HOOK_OWNER` | Hook proxy owner |
| `HOOK_TREASURY` | protocol fee 接收地址 |
| `MEMEVERSE_REFERRAL_REGISTRY` | 已部署的 Registry proxy 地址（`referral` 批次输出的 `MEMEVERSE_REFERRAL_REGISTRY=<address>` 行原样粘贴）；非零校验与 Registry `hook()` staticcall 探测都在花费 salt 之前；（描述性背景（context/rationale）：脚本不再做代码存在性预检）；codeless Registry 在 `hook()` 探测处以 `ReferralRegistryProbeFailed` 拒绝（见 §3.10.1） |
| `DEPLOYMENT_NONCE` | 部署版本号，首次用 `0`，每次新部署递增 |
| `EXPECTED_HOOK_PROXY_CODEHASH` | 同 nonce 复用部署时校验 Hook proxy runtime 字节码 |
| `EXPECTED_HOOK_IMPLEMENTATION_CODEHASH` | 同 nonce 复用部署时校验 hook 实现字节码 |
| `EXPECTED_SWAP_FACET_CODEHASH` | 同 nonce 复用部署时校验 SwapFacet 字节码 |
| `EXPECTED_DYNAMIC_FEE_FACET_CODEHASH` | 同 nonce 复用部署时校验 DynamicFeeFacet 字节码 |
| `EXPECTED_SETTLEMENT_FACET_CODEHASH` | 同 nonce 复用部署时校验 SettlementFacet 字节码 |
| `EXPECTED_LP_TOKEN_IMPLEMENTATION_CODEHASH` | 同 nonce 复用部署时校验 `lpTokenImplementation` 字节码 |

**`DEPLOYMENT_NONCE` 语义**：

- 嵌入所有 CREATE3 salt：固定 salt artifacts 的地址由 `(deployer, nonce)` 决定；`hookProxy` 还取决于 `_selectProxySalt` 在 flag 候选上的 eligibility（干净链上通常为首个 flag candidate）
- 同 nonce + 完整同配置 hook → 幂等复用（走 `_selectProxySalt` reuse 分支，不重部署中间件）
- 同 nonce + fresh 路径：新部署 proxy 按传入配置初始化，不复用旧 proxy，因此不校验 owner/treasury/launcher/Registry 既有绑定（改这些配置不进复用分支的 `ExistingHook*Mismatch`，需按运维纪律递增 nonce）；固定 salt 中间 artifact 已占用 → 经 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact` 复用该地址并续跑（仅目标地址无代码而 CREATE3 中间槽已消耗 → revert `ArtifactCreate3SaltConsumed`）；hook proxy 候选最终地址无代码而其 CREATE3 中间槽已消耗 → revert `Create3SaltConsumed`；Registry 已绑定其它 hook → revert `ReferralRegistryAlreadyBound`，新旧产物混用时，新 proxy 初始化阶段 hook `initialize` 以 `FacetPoolManagerMismatch` revert（facet 无代码或 getter 缺失/调用 revert 时由外调 ABI-decode/空返回回滚 fail closed）；五个固定 salt 产物全部复用同一旧 poolManager 而 `POOL_MANAGER` env 变更时，初始化通过后由部署校验 `_validateExistingDeployment` 以 `ExistingHookPoolManagerMismatch` revert；codehash 校验（`EXPECTED_*_CODEHASH` / `CodehashMismatch` / `ExpectedCodehashNotSet`）仅在 same-nonce 已有 hook proxy 的复用分支运行，fresh 路径不读取 codehash 钉定；owner/treasury/launcher/Registry 既有绑定不一致（`ExistingHookOwnerMismatch`、`ExistingHookReferralRegistryMismatch` 等）只能在复用分支触发（fresh 路径的 `_validateExistingDeployment` 只比较本次初始化刚写入的入参值）；hook proxy 候选最终地址被无关代码占用且 implementation 与该 nonce 预期 hook 不一致 → 跳过该候选继续 mining，不必然换 nonce（`_selectProxySalt` 的跳过判断不检查中间 artifact / CREATE3 槽）
- 不同 nonce → 全新地址集
- same-nonce 复用验证必须覆盖 `hookImplementation`、`lpTokenImplementation` 与 3 facet 地址：这五者经固定 seed + nonce 预测，必须等于同 nonce 预测地址，并由 codehash 钉定（codeless 地址 codehash 与预期不符 → `CodehashMismatch`）；`hookProxy` 经 `_selectProxySalt` eligibility 选址（eligibility 判定分支见 [deployment.md §6 注](spec/verse/deployment.md)），不适用固定预测地址路径，复用校验由 `_validateExistingImplementationCodehashes`（proxy / implementation / lpToken / 3 facet codehash）与 `_validateExistingDeployment`（implementation 地址 / owner / treasury / poolManager / launcher 绑定 / Registry 指针 / facet 绑定）完成。部署选中地址预测用完整 `getPredictedProxy(..., nonce, hookOwner, hookTreasury, poolManager, hookLauncher, referralRegistry)`，勿用仅返回首个 flag candidate 的三参数 overload。
- `lpTokenImplementation` 与 3 facet 的运行期 codehash 都必须等于预期值（`hookImplementation` 的 codehash 由 `EXPECTED_HOOK_IMPLEMENTATION_CODEHASH` 单独覆盖）；复用校验中各产物要求 codehash 与地址匹配（描述性背景（context/rationale）：部署脚本显式 LP-token / facet 代码存在性检查已删除；lpTokenImplementation 部署期由 hook `initialize` 保留的 `LPTokenImplementationCodeNotReady` 码检覆盖），3 facet 的 `poolManager` immutable 一致性分路径保证：复用路径由 codehash 隐式覆盖（poolManager 构造时以 immutable 烧进字节码，codehash 匹配即必然一致，故复用路径不另跑 `_requireFacetPoolManager`）；部署路径经 `_validateDeployedArtifactCode` 的 facet `_requireFacetPoolManager` 校验（mismatch revert `ExistingHookFacetPoolManagerMismatch`，覆盖 SwapFacet / DynamicFeeFacet / SettlementFacet；codeless facet 在 `poolManager()` 读回处 ABI-decode/空返回 fail closed）；运行期则由 hook 链上 `_requireFacetPoolManager` 在 `initialize`/`setFacet` 独立强制（mismatch revert `FacetPoolManagerMismatch`，facet 无代码或 getter 缺失/调用 revert 时由外调自身的 ABI-decode/空返回回滚 fail closed，不另设命名错误）。

**原子性保证**：

两个部署入口的原子性不同，须区分对待：

- `deployHookProxy(...)`（无 broadcaster 修饰器）：编程/测试入口，6 次 CREATE3 deploy 在单笔交易内部、任一步失败整笔回滚、不耗 salt；它用于在非广播上下文验证 `_executeDeployment`，生产部署不走此入口（见下）。
- `run()`（单入口，内部 `_run(uint256)`，`vm.startBroadcast` 包裹）：`forge script` + `vm.startBroadcast` 下，`_executeDeployment` 中的 6 次 `outrunDeployer.deploy()` 会被 Foundry 当作 6 笔独立交易按 nonce 依次广播（广播语义见 `script/AGENTS.md`），非原子。仿真阶段任一笔失败则零笔上链、不耗 salt；仿真通过后才依次广播，若后续某笔链上失败（mempool/gas/nonce 抢占，或仿真与上链之间的状态漂移），已上链的前序交易不会回滚：已成功部署的 artifact 在同 nonce 重跑时经 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact` 复用并续跑；若某笔 CREATE3 中间槽已消耗但目标地址仍无代码：正常同 nonce 重跑脚本时由 guard 以命名错误停止（固定 salt 中间 artifact 为 `ArtifactCreate3SaltConsumed`；hook proxy 为 `Create3SaltConsumed`）；`--resume` 续发交易不执行脚本/guard，链上可能直接暴露 solmate `DEPLOYMENT_FAILED`；该失败 salt 不可重试，须递增 `DEPLOYMENT_NONCE` 重部。
- 两入口共享 `_executeDeployment`。部署必须严格遵循 `lpTokenImpl → swapFacet → dynamicFeeFacet → settlementFacet → hookImpl → hookProxy`；不得跳过或重排任何步骤。（同 nonce 完整复用分支例外：`reuseExistingProxy==true` 时 `_executeDeployment` 提前 return、仅做 view 校验、广播 0 笔交易，见 §3.10 `DEPLOYMENT_NONCE` 语义中的幂等复用。）

**部署顺序约束**。Hook proxy 在部署时立即以 3 facet 地址与配置初始化。hook 的 `initialize()` 会校验 facet 地址非零，并经 `_requireFacetPoolManager` 校验 poolManager 与 hook 一致（`FacetPoolManagerMismatch`；facet 无字节码或 getter 缺失/调用 revert 时由该外调自身的 ABI-decode/空返回回滚 fail closed，不另设命名错误），因此必须先完成 LP token implementation、3 个 facet 与 Hook implementation 的顺序部署，最后部署 Hook proxy。Hook proxy 地址在部署前已通过 CREATE3 salt 挖矿确定。

**失败恢复**：

两入口失败对 salt 的消耗不同：`deployHookProxy()` 单笔调用失败不耗 salt；`run()` 下仅仿真阶段失败零笔上链不耗 salt，`--broadcast` 后部分链上失败会耗 salt。`run()` + `--broadcast` 多笔广播的部分链上失败是预期/标准行为（非异常），非"手动拆分"所致。操作建议：`--slow` 让 Foundry 逐笔等收据、防 nonce 抢占；`--resume` 从 broadcast log 续发已签名的未完成交易、不重新仿真/不重跑脚本（见 `script/AGENTS.md`）：若仅 timeout/gas 中断、salt 未耗，可成功续发剩余交易；若某笔 salt 已耗，续发该笔时 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact` 与 hook proxy 路径的 `script/DeployMemeverseHookProxy.s.sol::_selectProxySalt` / `::_deployProxy` guard 均不会运行（--resume 不执行脚本），真实失败发生在链上 `outrunDeployer.deploy` 内部 CREATE3（solmate `DEPLOYMENT_FAILED`），仍须递增 `DEPLOYMENT_NONCE` 重部。恢复方式按情形区分：固定 salt 中间 artifact 目标地址无代码且 CREATE3 槽已消耗（`ArtifactCreate3SaltConsumed`）或 hook proxy 最终地址无代码且其 CREATE3 槽已消耗（`Create3SaltConsumed`）→ 该失败 artifact/proxy 的 salt 不可重试，须递增 `DEPLOYMENT_NONCE` 重部，残留地址不会被新 nonce 覆盖，不影响新部署；仅部分前序 artifact 已成功部署、后续某笔失败 → 同 nonce 重跑经 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact` 复用已部署 artifact 并续跑；仅 hook proxy 候选最终地址被无关代码占用且 implementation 不匹配 → 脚本跳过该 dirty candidate 继续 mining，不必换 nonce（中间 artifact / CREATE3 槽状态不参与该跳过判断）。

在正常脚本执行且 guard 会运行的路径（固定 salt 中间 artifact 的 `script/DeployMemeverseHookProxy.s.sol::_deployArtifact`，以及 hook proxy 的 `script/DeployMemeverseHookProxy.s.sol::_selectProxySalt` / `::_deployProxy`），脚本为失败路径提供明确的错误类型（hook proxy 最终地址空而 CREATE3 槽已消耗为 `Create3SaltConsumed`；固定 salt 中间 artifact 目标地址空而 CREATE3 槽已消耗为 `ArtifactCreate3SaltConsumed`；同 nonce 复用校验失败为 `CodehashMismatch` / `ExpectedCodehashNotSet` 等）。`forge script --resume` 不重新执行脚本或 guard；续发交易在链上 CREATE3 失败时可能直接暴露 solmate `DEPLOYMENT_FAILED`。

#### 3.10.1 推荐返佣接线

本小节，规则语义以 [spec/referral/README.md §19](spec/referral/README.md) 为准：Registry（`src/referral/MemeverseReferralRegistryUpgradeable.sol`，UUPS，继承 `OutrunOwnableUpgradeable`：owner 存于基座命名空间 `outrun.storage.Ownable`、经 Registry 自己的 `owner()` 读取，只能经 `transferOwnership` 转移且发 `OwnershipTransferred`，合约上没有 `renounceOwnership` 入口）与 hook 的推荐路径均为全新部署。全新部署是系统级的：不可变绑定除 Launcher 的 hook 绑定（write-once）与 `MemeverseSwapRouter` 的 `hook` 外，还包括 `MemeverseSwapRouter` 的 `hookLens` 与 `MemeverseYTFlashSwapRouter` 的 `hook`（三者均 immutable），且 Lens 不可升级、PoolKey 的 hooks 随 hook 地址变化，因此须连同 Launcher、两个 SwapRouter、Lens 与全部池 / LP token 一并重新部署，不适用于已有 Launcher 的环境。

hook `initialize` 的末位参数是 `referralRegistry_`（Registry proxy 地址，只校验非零，否则 revert `ZeroAddress`；（描述性背景（context/rationale）：不再校验代码存在性）；`MemeverseUniswapHookUpgradeable.sol::initialize`），不存在未配置 Registry 的 hook 运行模式。Registry proxy 必须先于 hook proxy 就绪：Registry 由 `script/DeployReferralRegistry.s.sol` 的 `referral` 批次部署，其输出末行 `MEMEVERSE_REFERRAL_REGISTRY=<address>` 粘贴进 `.env` 之后才跑 hook 批次（§3.10）；部署脚本在花费 salt 之前以 Registry `hook()` staticcall 探测拒绝无代码 Registry（`ReferralRegistryProbeFailed`，见 §3.10.1）。

**部署批次**（`bash script/deploy.sh <chain> <batch>`；脚本 `script/DeployReferralRegistry.s.sol`，以部署脚本为唯一真相源）：

- `referral`：部署 Registry implementation 与 proxy（经 OutrunDeployer CREATE3，地址 = f(OutrunDeployer, broadcaster, `DEPLOYMENT_NONCE`)；`initialize(owner)` 在 proxy constructor 内完成），随后只执行 / 上报必须在任何推荐 swap 之前就位的 owner 配置：registrar 白名单（描述性背景（context/rationale）：不再写活跃阈值，阈值改在 `referralwire` 的 `setHook` 之后写入）。每个产物打印一行 `<name> <deployed|reused> on <address> codehash <0x…>`（链上 implementation 不是本次构建时，implementation 那一行在 `codehash` 前多一段括在圆括号里的提示，见下文「同 nonce 重跑与代码哈希钉定」），最后一行是 `MEMEVERSE_REFERRAL_REGISTRY=<address>`。
- `referralwire`：在 hook 批次之后运行——绑定闸门、`setHook`、在 `setHook` 之后写入未写的活跃阈值与部署校验。Registry 未绑定 hook 之前，hook 上每个 referee 的首笔公开 swap 整笔回滚（`NotHook`），所以必须在 hook 对公众开放之前完成。`open` / `openSupportedUAssetsAfterReadiness` 与 `onboardUAsset` 的 `_requireSwapReady` 在 `Registry.hook() != hook` 时以 `REFERRAL_REGISTRY_HOOK_NOT_READY` 阻断开放；`referralRegistry()` 读回的 codeless Registry 地址在随后的 `hook()` staticcall 读回经 `_readAddress` fail closed（描述性背景（context/rationale）：原 referralRegistry 代码存在性码检已删除）。`onboardUAsset` 在 owner / registration-center 检查之后、任何 onboarding 写入之前调用同一 `_requireSwapReady`（`MEMEVERSE_SWAP_ROUTER` / `MEMEVERSE_UNISWAP_HOOK` 由 `_loadReadinessEnv` 可选装载；见 §3.1.1），因此写白名单前即受该门约束，仍受本批 `setHook` 顺序约束。
- 两个批次只作用于当前 `DEPLOYMENT_NONCE` 下本脚本预测地址上的 Registry（proxy 必须指向预测的 implementation，owner 等于环境变量）；Registry 事后升级过就不会通过，这两个批次不能当作升级后的检查。每个部署、每个配置调用各是一笔链上交易，`--broadcast` 后中途失败不回滚已上链的交易，恢复方式是同 nonce 重跑。

**双角色部署**（`OWNER` 不是广播者 `PRIVATE_KEY`）：Registry 以 `OWNER` 初始化（可以是多签）。广播者不是 owner 时，每个 owner-only 调用都被跳过并上报：一行 `WARNING owner call pending: <description>` 日志加其下的 `target` / `calldata` 两行，以及每个调用一个 `OwnerCallPending` 事件；两个批次都会发 `OwnerCallPending`，被跳过的调用本身不 revert。取 calldata：`script/deploy.sh` 本身以 `-vvvv` 运行 forge script，这些行直接出现在批次输出里，从 `WARNING owner call pending:` 段落下复制 `calldata` 行。`referralwire` 的上报顺序按可执行顺序：registrars → `setHook` → `setActivityThreshold`（阈值不得列在 `setHook` 之前）。`referralwire` 末尾的部署校验仍 fail-closed：绑定闸门通过后先列出仍待 owner 执行的调用，再在第一个剩余未满足的条件上 revert；任何绑定闸门失败都先以对应命名错误 revert，不打印任何数值、不列出任何 owner 调用。因此它在 owner 执行完之前（或绑定前提未满足时）以非零退出。广播者 == owner 时：未绑先要求 registrar 配置已生效，执行 `setHook`，再执行阈值写入；已绑时先要求 registrar 配置已生效，再执行未写的阈值。多签 owner 的顺序：`referral` → owner 提交日志里的 registrar 调用 → `referralwire` → owner 按日志顺序提交其中上报的 `setHook` / `setActivityThreshold` 调用。

**同 nonce 重跑与代码哈希钉定**：

- 目标状态已在链上的写入一律跳过，已在预测地址上的产物不重新部署（产物行写 `reused` 而不是 `deployed`）；一切可由读检查的条件（环境变量、代码存在性、被复用产物的钉定哈希、proxy 尚未上链时预期 implementation 地址上的代码是本次构建、预测地址、一次性 `setHook` 的前提）都在第一笔写入之前检查，配置错误在 dry-run 阶段失败、链上零写入。
- 重跑时链上已有的产物必须通过运行时代码哈希钉定：implementation 对 `EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH`，proxy 对 `EXPECTED_REGISTRY_PROXY_CODEHASH`；变量只在对应产物已在链上时才必填，全新部署两个都不需要。没设 → `RegistryExpectedCodehashNotSet(string)`，不符 → `RegistryCodehashMismatch(address artifact, bytes32 expectedCodehash, bytes32 actualCodehash)`；两者都发生在任何写入之前。
- 哈希只能取自同一份构建首次部署时打印的产物行（`<name> <deployed|reused> on <address> codehash <0x…>`）。钉定只与链上代码比较，钉定的是「操作者知道是对的那次部署」；不要把链上现有的哈希抄进变量来让旧 nonce 通过。（描述性背景（context/rationale）：原因：Registry implementation 的 runtime code 里嵌着自己的部署地址（constructor 把 `address(this)` 写进 runtime code 的两个位置），同一份 creation code 换个地址就是另一份 runtime code，所以钉定不拿本机构建出来的哈希去比；这两个位置来自 OpenZeppelin UUPS 基座的 `__self = address(this)` immutable；Registry 的 runtime code 含 1 个不可变变量、2 处引用。）
- 与本机构建的比较另有一道，只在 proxy 尚未上链、而预期 implementation 地址上已有代码时运行（部署在 implementation 上链之后被中断的情形）：这段代码必须是本次构建，比较的是 runtime code 末尾附带的编译器元数据（只覆盖源码与编译设置，与部署地址无关）。不是本次构建 → `RegistryImplementationBuildMismatch(address implementation, bytes32 expectedMetadataHash, bytes32 actualMetadataHash)`；读不出元数据（不足 2 字节、长度为 0、或长度超出代码长度）→ `RegistryImplementationMetadataUnreadable(address implementation, uint256 metadataLength, uint256 codeLength)`；同样发生在任何写入之前。这种被中断的部署改过源码就换新的 `DEPLOYMENT_NONCE` 重新部署并钉定新输出，不要复用旧 nonce。
- Registry 已完整部署（proxy 已上链）后不做这道构建一致性拒绝：同 nonce 重跑只补上缺失的 owner 配置，从不替换已部署 Registry 的代码（换代码是 owner 的 UUPS 升级）。此时若链上 implementation 不是本次构建，产物行里 implementation 那一行多一段括在圆括号里的提示（`built from a different source state than this run: this batch never replaces the code of a deployed Registry, that is an owner upgrade`），位于 `codehash <0x…>` 之前，`codehash` 仍是最后一个词。

**`OWNER`**：Registry owner 经 `initialize(owner)` 写入，必须是能自己发交易的账户。等于 Registry proxy、Registry implementation、OutrunDeployer 之一时，`referral` 批次在全新部署与重跑上都以 `RegistryOwnerUnusable(address owner)` 拒绝。

**绑定闸门与 `setHook` 上报**：`referralwire` 与独立检查（`script/DeployReferralRegistry.s.sol::checkReferralDeployment` 与接线步骤 `script/DeployReferralRegistry.s.sol::_wireRegistry`）在发送或打印任何 owner 调用或数值之前，先读绑定前提：Registry 已绑定其它 hook 时以 `RegistryHookMismatch` 拒绝；未绑定与已绑定到该 hook 两种状态下都执行 hook 指回校验（`HookRegistryMismatch`）与币种支持校验（环境变量中配置了地址的每个币种，即 `UUSD` / `UETH` / `UBNB` 中配置了地址的币种，都受支持；其阈值由脚本常量按 `decimals()` 换算；不支持则 `CurrencyNotSupportedByHook`），任一失败都在任何数值打印或 owner 调用输出之前以命名错误 revert。所以不会有批次发送或打印一个会把 Registry 绑错的 `setHook`。绑定闸门通过后，广播者 != owner 时按可执行顺序上报：registrars → `setHook` → `setActivityThreshold`（阈值不得列在 `setHook` 之前）；广播者 == owner 时：未绑先要求 registrar 配置已生效，执行 `setHook`，再执行阈值写入；已绑时先要求 registrar 配置已生效，再执行未写的阈值。上报给 owner 的 `setHook` 调用描述带配置指纹 `setHook(<hook>) [registry <r>, hook <h>, implementation <i>, swapFacet <f1>, dynamicFeeFacet <f2>, settlementFacet <f3>, block <n>]`：`implementation` 读的是 hook proxy 的 ERC-1967 实现槽，三个 facet 地址经 hook 的 getter 读；这些字段标识正在被绑定的东西，更换 hook 地址或升级 hook 实现都会改变指纹。这段 calldata 在 `MEMEVERSE_UNISWAP_HOOK` 变更之后仍是合法的 owner 调用，所以变更之前所有 `setHook` 上报作废——多签签名前对照最新一次 `referralwire` 的输出。

**部署校验**（`referralwire` 的最后一步；也可单独只读运行：`forge script script/DeployReferralRegistry.s.sol:DeployReferralRegistry --sig "checkReferralDeployment(address,address)" $REGISTRY $HOOK_PROXY`，期望值取自同一批环境变量）：

- 先跑绑定闸门（上述三种绑定失败以命名错误 revert，先于任何数值打印与 owner 调用输出）；通过后打印每个值、按执行顺序列出仍待 owner 执行的调用（registrars → `setHook` → `setActivityThreshold`，阈值列在 `setHook` 之后；与 `referralwire` 相同），再在第一个剩余未满足的条件上 revert：`Registry.hook()` 等于 hook（未提交 `setHook` 时以 `RegistryHookMismatch` revert）、配置的 registrar 均已进入白名单、已配置的活跃门槛（`activityThreshold`）等于配置值；末尾校验配置的 registrar 与已配置阈值均已生效（脚本不枚举链上额外 registrar，额外项需 owner 人工审计/移除）。
- 部署断言只覆盖环境变量中配置了地址的币种（`UUSD` / `UETH` / `UBNB`，其阈值由脚本常量按 `decimals()` 换算）：它们必须已在 hook 注册为协议费币种（未注册由绑定闸门在任何数值打印与 owner 调用输出之前以 `CurrencyNotSupportedByHook` revert）；在其它币种上设了阈值的，脚本不检查，由 setter 配置期互检（`A > 0` 需已 `setHook` 且已注册；`supported = false` 需 `A == 0`）、运维按下文「执行模板」的 `supportedProtocolFeeCurrencies` 一项人工检查；升级前遗留 `(supported=false, A>0)` 状态不因互检自动消失，残余风险见 §3.11.1 与 [spec/referral/README.md §21.2](spec/referral/README.md)。

**顺序**（逐链；步号同 spec §19.1）：

1. `referral` 批次部署 Registry implementation 与 UUPS proxy（`initialize(owner)`，owner 为多签；implementation `constructor` 后 `_disableInitializers`）。
2. 配置外部 registrar 白名单：`setRegistrar(registrar, true)`（`REFERRAL_REGISTRARS`，逗号分隔地址）。活动合约由活动方部署，绑定由活动方流程触发。`referral` 批次只执行 / 上报此项，不写活跃阈值。
3. 部署 hook 之前，hook 部署脚本（`script/DeployMemeverseHookProxy.s.sol`）先探测 Registry proxy 的 `hook()` 再花 CREATE3 salt：全新部署须调用成功且返回 0（尚未绑定任何 hook），同 nonce 重跑、复用已有 hook proxy 时须调用成功且返回 0 或该已有 proxy。探测是不限 gas 的 staticcall：调用 revert、返回不足 32 字节、或返回的第一个 32 字节字里高 12 字节非零，都是 `ReferralRegistryProbeFailed(address registry)`（Registry getter 异常停机会烧掉转发给它的全部 gas，结果仍是这个错误；codeless Registry 同样因无返回数据落入此错误）；已绑定其它 hook 为 `ReferralRegistryAlreadyBound(address registry, address boundHook)`；第一个 32 字节字之后的字节被忽略。Registry 绑定探测、零地址校验、salt 被占用等检查都在任何部署之前停止；（描述性背景（context/rationale）：脚本不再对 Registry / PoolManager 做代码存在性预检，对应具名错误已删除）；无代码 Registry 由上述 `hook()` 探测拒绝；PoolManager 地址正确性由部署清单人工核对；facet 的 `poolManager()` 一致性在初始化 `_requireFacetPoolManager` 读回处强制（不匹配 revert `FacetPoolManagerMismatch`；codeless facet 在该读回处 fail closed）。随后部署新 hook（`initialize` 带 Registry proxy 地址；系统级全新部署范围见本小节开头），部署并接线 facets；owner 注册 uAsset 协议费币种（`MemeverseUniswapHookUpgradeable.sol::setProtocolFeeCurrency(currency, true)`，`supported = true` 不设跨合约互检条件，仍 `onlyOwner` 且统一拒绝零地址 / native）。属于 hook 部署批次。
4. `Registry.setHook(hook)`（`referralwire` 批次）：校验 `hook.referralRegistry() == Registry`，设 `epochStart`；一次性，不遍历 / 改写已存 `activityThreshold`。
5. 逐链 `setActivityThreshold`（`referralwire` 批次，必须在 `setHook` 之后）：UUSD `35`、UETH `0.02`、UBNB `0.05`，按币种 `decimals()` 向下换算为基础单位（如 `35 × 10^decimals`；UETH / UBNB 小数位少于 2 位时阈值会舍入为 0，脚本拒绝 `CurrencyThresholdRoundsToZero`）；对应币种地址环境变量未设、为空或为零的币种跳过并记日志，其阈值既不写入也不检查。其它 uAsset 由 owner 另行设置；PT/POL 不设。配置期互检：`setActivityThreshold` 仍 `onlyOwner` 且 `currency != 0`，`amount = 0` 不设跨合约互检条件；`amount > 0` 要求 Registry 已 `setHook`（否则 revert `HookNotBound`）且 `hook.supportedProtocolFeeCurrencies(currency) == true`（否则 revert `ActivityThresholdCurrencyUnsupported(hook, currency)`）。`setProtocolFeeCurrency` 仍 `onlyOwner` 且统一拒绝零地址 / native；`supported = true` 不设跨合约互检条件，`supported = false` 要求 `activityThreshold(currency) == 0`（否则 revert `ActivityThresholdSet(currency, threshold)`）。广播者 == owner 时：未绑先要求 registrar 配置已生效，执行 `setHook`，再执行阈值写入；已绑时先要求 registrar 配置已生效，再执行未写的阈值。广播者 != owner 时：按可执行顺序上报待提交调用：registrars → `setHook` → `setActivityThreshold`（阈值不得列在 `setHook` 之前）。
6. 部署校验（`referralwire` 的最后一步）：见上文「部署校验」；也可按下方清单逐项 `cast call`。

**部署注意**：

- 旧 hook 地址不复用；全新部署是系统级的，须连同 Launcher、两个 SwapRouter（`MemeverseSwapRouter`、`MemeverseYTFlashSwapRouter`）、Lens 与全部池 / LP token 一并重新部署，不可变绑定清单见本小节开头。（描述性背景（context/rationale）：hook 的旧 referral 字段已删除，相对旧布局属破坏性存储布局变更（见 §3.9.1、§3.9.5））。
- uAsset 协议费币种注册是硬依赖：未注册时协议费按输入币计（含 memecoin），与规则不符。注册会改变收费腿，必须 fork 测四条路径与报价；`A` 的设置约束见第 5 步。
- `setHook` 一次性（重复调用 revert `HookAlreadySet`），hook 地址错了只能升级 Registry 或部署新 Registry；且必须在 hook 对公众开放 swap 之前完成——Registry 未设 `hook` 时，首笔公开 swap 的 `onFirstSwap` 以 `NotHook` 回滚，整笔 swap 失败，部署后按第 6 步校验 `Registry.hook()` 等于 hook 地址。
- hook 的 `referralRegistry` 没有 setter：部署前由 hook 部署脚本探测 Registry proxy 的 `hook()`——全新部署须返回 0，同 nonce 重跑、复用已有 hook proxy 时返回 0 或该已有 proxy 也通过；`hook()` 调用失败（revert、无返回数据、无法解码；codeless Registry 同样如此）或已绑定其它 hook 时不消耗 salt（第 3 步的两个命名错误 `ReferralRegistryProbeFailed` / `ReferralRegistryAlreadyBound`）。`initialize` 只校验该地址非零（revert `ZeroAddress`；（描述性背景（context/rationale）：不再校验代码存在性））；部署后按第 6 步校验 `hook.referralRegistry()` 等于 Registry proxy 地址。
- 外部 registrar 的权限在活动结束后可移除；移除后其绑定调用 revert，由活动方捕获 / 忽略，或在活动结束前停止调用。
- Lens 与 Router 需随本服务全新部署（Lens 报价读 Registry，见 spec §12）。Lens 在非零 trader、非零金额且 `hook.referralRegistry()` 非零的报价中校验 `Registry.hook() == address(hook)`，不匹配时以 `NotHook` 回滚（与执行同向 fail-closed；零金额报价、`trader == address(0)` 与零 Registry 不触发）。

**执行模板（cast，示意；以部署脚本为唯一真相源）**：

```bash
# $REGISTRY = 本链 Registry proxy；$HOOK_PROXY = 新部署 hook proxy；写操作由对应合约的 owner（多签）签名
# 2) 外部 registrar 白名单（Registry owner；referral 批次）
cast send $REGISTRY "setRegistrar(address,bool)" $REGISTRAR true \
  --private-key $OWNER_KEY --rpc-url $RPC
# 3) uAsset 协议费币种注册（hook owner；hook 批次）——硬依赖，须先于 setHook 与活跃阈值；setProtocolFeeCurrency 仍 onlyOwner 且统一拒绝零地址 / native，supported=true 不设跨合约互检条件
cast send $HOOK_PROXY "setProtocolFeeCurrency(address,bool)" $UASSET true \
  --private-key $HOOK_OWNER_KEY --rpc-url $RPC
# 4) 一次性 hook 指针（Registry owner；referralwire 批次）：传 hook proxy 地址；不遍历阈值
cast send $REGISTRY "setHook(address)" $HOOK_PROXY \
  --private-key $OWNER_KEY --rpc-url $RPC
# 5) 活跃门槛（Registry owner；referralwire 批次，必须在 setHook 之后）：UUSD 35 / UETH 0.02 / UBNB 0.05 按各币种 decimals 换算为基础单位；只设在已 setHook 且已在 hook 注册为协议费币种的币种上（amount>0 未绑定 / 未注册会 revert HookNotBound / ActivityThresholdCurrencyUnsupported）；PT/POL 不设；setActivityThreshold 仍 onlyOwner 且 currency!=0，amount=0 不设跨合约互检条件
# 反向约束：setProtocolFeeCurrency(currency,false) 要求 activityThreshold(currency)==0，否则 revert ActivityThresholdSet
cast send $REGISTRY "setActivityThreshold(address,uint256)" $UASSET $A \
  --private-key $OWNER_KEY --rpc-url $RPC

# 6) 部署后校验（逐链）
cast call $REGISTRY "hook()(address)" --rpc-url $RPC
# 应等于 $HOOK_PROXY（确认 setHook 已完成）
cast call $HOOK_PROXY "referralRegistry()(address)" --rpc-url $RPC
# 应等于 $REGISTRY
cast call $REGISTRY "isRegistrar(address)(bool)" $REGISTRAR --rpc-url $RPC
# 应为 true
cast call $REGISTRY "activityThreshold(address)(uint256)" $UASSET --rpc-url $RPC
# 应等于部署表设定值；PT/POL 应为 0
cast call $HOOK_PROXY "supportedProtocolFeeCurrencies(address)(bool)" $UASSET --rpc-url $RPC
# 应为 true；脚本只对环境变量中配置了地址的币种（UUSD / UETH / UBNB，其阈值由脚本常量按 decimals 换算）做这项断言，其它币种由运维按本命令人工检查
```

### 3.11 推荐返佣（Referral）运维

本节：规则语义（绑定状态机、按笔归因与首笔、活跃与档位、分账公式、接口、错误与权限）的唯一权威是 [spec/referral/README.md](spec/referral/README.md)；本节规定该域的运维操作要求。旧机制（hook 上的全局返佣率 `referrerRebateBps` 与 `pendingRebate` 账本，入口 `setReferrerRebateBps` / `claimRebate` / `pendingRebateOf` / `referrerRebateBps`）不保留、不提供迁移，系统级全新部署的范围见 §3.10.1，删除清单见该 spec §20。

- **职责归属**：Registry（`MemeverseReferralRegistryUpgradeable`，UUPS，基座 `OutrunOwnableUpgradeable`——owner 存于 `outrun.storage.Ownable`、经 Registry 自己的 `owner()` 读取，只能经 `transferOwnership` 转移，合约上没有 `renounceOwnership` 入口；源文件 `src/referral/MemeverseReferralRegistryUpgradeable.sol`）承载绑定、档位、返佣账本（`pendingRebate`）与领取，是绑定 / 档位 / pending 的唯一真源；hook 承载结算、返佣 custody（`rebateCustody`）、`payRebate` 与本地 cache（`referralCache`）；`referralRegistry` 指针、`referralCache`、`rebateCustody` 三项存 hook proxy storage，`SwapFacet` 经共享 ERC-7201 storage 读写。hook → Registry 只有 `onFirstSwap` / `onReferredSwap`（仅 hook 可调，只写 Registry storage 并发事件）；Registry → hook 只有 `payRebate`（仅 Registry 可调），发生在 swap 路径之外。
- **口径**：推荐返佣与被推荐人折扣只从协议份额切，LP 份额不变；两者金额都以该笔折扣前的毛协议费 `P` 为基数，按 `FullMath.mulDiv(P, bps, 3500)` 向下取整（bps 是占毛费 `F` 的名义口径，不是 `P × bps / 10000`），币种 = 该笔协议费币种（in-kind，合约内不换汇）。规则见 spec §8、§9。
- **触发路径**：返佣只在普通 swap（`SwapFacet.sol::beforeSwapLogic` / `SwapFacet.sol::afterSwapLogic`）路径触发。preorder settlement（`SettlementFacet.sol::executeSettlementLogic`，hook 自调用、v4 跳过 beforeSwap/afterSwap 回调）不调 `onFirstSwap`、不写 `firstTradeAt`、不参与返佣。PT/POL 池两侧都不是 uAsset、不设 `A`，不产生返佣、折扣与活跃（首笔落在 PT/POL 时 `firstTradeAt` 照常写入）；`A = 0` 的币种同样无推荐经济效果，国库拿完整协议费。
- **领取返佣（推荐人主动）**：`MemeverseReferralRegistryUpgradeable.sol::claimRebate(currency, recipient)`。caller 即 referrer（pending 按 `msg.sender` 归属），`recipient` 仅为收款地址、必须非零（否则 revert `InvalidRecipient`）；按币种逐一领取，无批量入口；`nonReentrant` + CEI——Registry 先清零 pending，再调 hook `payRebate(currency, recipient, amount)`，token 转账失败整笔回滚（清零一并回滚）。到期后已入账的 pending 仍可领取；pending 为 0 时直接返回 0，不 revert、不发事件（referral §10.3）。前端/SDK 应按 Registry 实际 pending 的币种列出可领项，不写死 uAsset 白名单。规则见 spec §10.3、§10.4。
- **查询未领返佣**：`MemeverseReferralRegistryUpgradeable.sol::pendingRebate(referrer, currency)`（view）。偿付能力：hook 在该币种的余额 ≥ `rebateCustody[currency]`（经 hook `rebateCustodyOf(currency)` 读取），且 `rebateCustody[currency]` 等于 Registry 全部 referrer 的 `pendingRebate` 之和（按币种，INV-20）；LP fee 与返佣 custody 分账，claim 不能动 LP fee。spec 接口面未定义全量汇总 view，Σ 须按 Registry 事件 `ReferralRebateAccrued` / `ReferralRebateClaimed` 链下聚合（见 [spec/invariants.md](spec/invariants.md) 与 [spec/referral/README.md §17](spec/referral/README.md)）。
- **推荐人设置折扣比例**：`MemeverseReferralRegistryUpgradeable.sol::setReferrerDiscountBps(discountBps)`。仅推荐人本人可设，`discountBps <= MAX_DISCOUNT_BPS`（`1500`）否则 revert `InvalidDiscount`；只影响之后的交易。设置值经 `referralSettings(referrer)` 读取，有效值在结算时 clamp，档位变化不改存储的设置值。
- **Owner 运维配置**（Registry `onlyOwner`）：
  - `setRegistrar(registrar, allowed)`：外部活动方合约白名单（不是用户钱包直接写 Registry）。活动结束后可移除；移除后其 `bindReferral` 调用 revert `NotRegistrar`，由活动方处理。
  - `setActivityThreshold(currency, amount)`：活跃门槛 `A`，按链、按币种；`0` = 不参与、不设跨合约互检条件（仍 `onlyOwner` 且 `currency != 0`）；`amount > 0` 要求 Registry 已 `setHook`（否则 revert `HookNotBound`）且币种已在 hook 注册为协议费币种（否则 revert `ActivityThresholdCurrencyUnsupported`）；PT/POL 不设；`amount > 0` 的阈值须在 `setHook` 之后写入（`referralwire` 批次，见 §3.10.1）；配置期互检与遗留状态见 §3.11.1 与 [spec/referral/README.md §9.3 / §21.2](spec/referral/README.md)。
  - `setProtocolFeeCurrency(currency, supported)`（hook owner）：仍 `onlyOwner` 且统一拒绝零地址 / native；`supported = true` 不设跨合约互检条件，`supported = false` 要求 Registry 的 `activityThreshold(currency) == 0`，否则 revert `ActivityThresholdSet(currency, threshold)`。
  - `setHook(hook)`：一次性（重复调用 revert `HookAlreadySet`）；校验 `hook.referralRegistry() == address(this)`，并设 `epochStart`；不遍历 / 改写已存阈值。hook 地址错了只能升级 Registry 或部署新 Registry。
- **升级**：Registry 为 UUPS（基座 `OutrunOwnableUpgradeable`）——`_authorizeUpgrade` 为 `onlyOwner`（不设自定义 code 校验；无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误）；升级不丢绑定关系。所有权只能经 `transferOwnership(newOwner)` 转移（仅 owner，`newOwner != 0`，发 `OwnershipTransferred`；owner 经 Registry 自己的 `owner()` 读取），合约上没有 `renounceOwnership` 入口。返佣 730 天 / 折扣 365 天两个期限是合约常量、无 owner setter：延长 = 一次部署 + 一次 `upgradeToAndCall` + 公告；只向前（升级后仍有效的关系统一延长），过去的空档不补 pending、活跃与档位，无迁移、无逐关系操作。升级 `data` 为空（spec §18.4；与本文件既有惯例一致，见 §3.9.4）。hook 升级保留 `referralRegistry` 指针、cache 与 `rebateCustody`（见 §3.9.5）；facet 替换（`setFacet`）只换实现，账本在 Registry、cache / custody / Registry 指针在 hook storage，均不受影响，`DynamicFeeFacet` 不参与返佣。
- **没有 pause 入口**：出问题靠升级、移除 registrar 或停止前端，不靠暂停开关。

**执行模板（cast，示意；接口以 spec §13 为准）**：

```bash
# $REGISTRY = 本链 Registry proxy；$HOOK_PROXY = hook proxy；多币种未领返佣须逐币种各调一次，无批量入口
cast call $REGISTRY "pendingRebate(address,address)(uint256)" $REFERRER $CURRENCY --rpc-url $RPC
cast call $HOOK_PROXY "rebateCustodyOf(address)(uint256)" $CURRENCY --rpc-url $RPC
# 该币种返佣 custody 计数：应等于全部 referrer 的 pendingRebate 之和，且 hook 该币种余额 ≥ 本值
cast send $REGISTRY "claimRebate(address,address)" $CURRENCY $RECIPIENT \
  --rpc-url $RPC --private-key $REFERRER_KEY   # caller 即 referrer；$RECIPIENT 须非零；pending 为 0 时返回 0、不发事件

# Owner 配置（多签）：外部 registrar 白名单 / 活跃门槛（UUSD 35、UETH 0.02、UBNB 0.05 按币种 decimals 换算为基础单位）；setActivityThreshold(amount>0) 须在 setHook 之后、且该币种已注册为协议费币种
cast send $REGISTRY "setRegistrar(address,bool)" $REGISTRAR true \
  --rpc-url $RPC --private-key $OWNER_KEY
cast send $REGISTRY "setActivityThreshold(address,uint256)" $CURRENCY $AMOUNT \
  --rpc-url $RPC --private-key $OWNER_KEY
```

#### 3.11.1 返佣相关 revert 条件

hook 侧：

- `NotRegistry`：hook `payRebate` 的调用者不是 Registry。
- `InsufficientRebateCustody(Currency currency, uint256 available, uint256 required)`：hook `payRebate` 时该币种的返佣 custody 计数不足。
- `ReferralAmountExceedsProtocolFee()`：hook 侧守恒防御检查——Registry 返回的推荐返佣金额 + 折扣金额超过 `P`，整笔 swap 回滚。Lens 报价对 Registry 预览结果做同一守卫，报价 revert（spec §12）。
- `ReferralCurrencyNotSupported(address currency)`：Registry 返回非零返佣/折扣但该币种未在 hook 注册为协议费币种，整笔 swap 回滚；（描述性背景（context/rationale）：配置期互检使 setter 不再产生 `(supported=false, A>0)`，仅升级前遗留状态可触发）；返回 0 的 dust 不触发回滚且 Registry 仍可能写活跃账本（残余风险，见 §3.10.1 与 [spec/referral/README.md §21.2](spec/referral/README.md)）。
- `ActivityThresholdSet(address currency, uint256 threshold)`：Hook owner 调 `setProtocolFeeCurrency(currency, false)` 时 Registry 的 `activityThreshold(currency)` 非零，配置期互检拒绝（先清零阈值或保持注册）；`setProtocolFeeCurrency` 仍 `onlyOwner` 且统一拒绝零地址 / native，`supported = true` 不设跨合约互检条件。
- `OutrunSafeERC20.SafeERC20FailedOperation(address token)`：经 Registry `MemeverseReferralRegistryUpgradeable.sol::claimRebate(currency, recipient)` → hook `payRebate` → `CurrencySettler.sol::transferWithGuard` → `OutrunSafeERC20.safeTransfer`（`OutrunSafeERC20.sol::_safeTransfer`）执行返佣 token 转账，转账以本错误 revert 时，CEI 下 pending 已先清零，整笔 revert 回滚，账本与 custody 计数同步恢复。触发条件（描述性背景（context/rationale）：该库现行行为），三种情况并列：调用成功但返回 `false`；调用成功、返回数据非空且首个 32 字节字既不是 `true` 也不是 `false`；调用成功、没有返回数据且 token 无代码。low-level call 失败（token 自身 revert）时冒泡 token 的 revert 数据，不是本错误；调用成功、返回数据为空且 token 有代码按成功处理。
- hook `initialize` 的 `ZeroAddress` 见 §3.10.1（仅非零校验；（描述性背景（context/rationale）：原 Registry 代码存在性具名错误已删除）；codeless Registry 由部署脚本 `hook()` 探测以 `ReferralRegistryProbeFailed` 拒绝；本清单非穷举）。

Registry 侧配置期互检（`setActivityThreshold(amount > 0)`）：未 `setHook` 时 revert `HookNotBound()`；已绑定的 hook 的 `supportedProtocolFeeCurrencies(currency)` 为 false 时 revert `ActivityThresholdCurrencyUnsupported(hook, currency)`；`amount = 0` 不设跨合约互检条件（仍 `onlyOwner` 且 `currency == 0` 时 revert `InvalidThreshold`）。

Registry 侧错误（鉴权、参数校验等）以 [spec/referral/README.md §15](spec/referral/README.md) 为准，不在此穷举。

#### 3.11.2 treasury 必须非零配置

- `treasury` 必须在 hook 上非零配置；`MemeverseUniswapHookUpgradeable.sol::setTreasury` 拒绝零地址。

**描述性背景（context/rationale）**：若 treasury 未配置或在运行期被错误 retarget 到零地址（hook 不提供零地址清零路径），普通 swap 在 `SwapFacet.sol::_takeToTreasury` 有显式零地址守卫，treasury 为零时在任何 `poolManager.take` 之前直接 `revert Unauthorized()`，不依赖 token 行为；preorder settlement 在 `SettlementFacet.sol::_collectPreorderSettlementInputFees` 直接 `transferFrom` 到 treasury，无显式零地址守卫，零地址时是否 revert 取决于具体 token（非标返 false 触发 `ERC20TransferFailed`，标准实现通常自身 revert）。

#### 3.11.3 返佣记账（`onReferredSwap`）只在 swap unlock session 内执行

- 返佣记账即 hook 在 swap 结算内调 Registry `onReferredSwap(principal, referrerHint, currency, P)`（第二位入参 `referrerHint` 是这一笔 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的版本化 v1 推荐人地址，编码格式 `abi.encodePacked(uint8(1), referrer)`，见 [spec/referral/README.md §5.1](spec/referral/README.md)：有效时这一笔按该地址算，无效时按用户绑定的推荐人算；该调用不写绑定），只在普通 swap 路径发生，是 swap 路径上唯一的 Registry 记账入口。
- swap 回调调用面：`onFirstSwap` / `onReferredSwap` 的调用点全部位于 PoolManager unlock session 内，`SwapFacet` logic 函数开头检查 `address(this) != __self` 防直接 CALL。
- CEI 顺序：Registry 记账（effect）→ 国库 take → 返佣 custody take → `ProtocolFeeCollected`；`ProtocolFeeCollected.amount` = 国库实收（经 `SwapFacet.sol::_takeToTreasury` 转出）。对账式：`ProtocolFeeCollected.amount + ReferralRebateAccrued.amount + RefereeDiscountApplied.amount = protocolFee`（即折扣前毛协议费 `P`；后两项在该笔金额为 0 时不发事件，按 0 计）。推荐返佣的 CEI 时序、守恒与对账式唯一权威见 [spec/referral/README.md §9.3](spec/referral/README.md)；swap 四路径结算本体见 [spec/swap/uniswap-v4.md](spec/swap/uniswap-v4.md)。

### 3.12 GenesisCredit 冷启动运维

GenesisCredit 是 per-uAsset ERC20+OFT 凭证，固定 18 decimals，与某个 18-dec `uAsset` raw-unit 1:1 对应（符号约定 `cr` + uAsset symbol，如 `crUUSD`）。`leveragedGenesisWithCredit` 用它抵扣杠杆利息，等价"免费借贷参与创世"。成盘门槛仅统计真实 `uAsset` 资金（`totalNormalFunds + totalRealLeveragedInterest >= minTotalFund`），纯 `GenesisCredit` 不可触发成盘；单 Verse Credit 子上限/子比例与 `setCreditDebtCapRatio(0)` 紧急开关见 §3.7，就绪回读见 §3.9.7。

> 精度约束：（描述性背景（context/rationale）：Launcher 在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`，revert `IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`，使所有协议支持的 `uAsset` 与固定 18 decimals 的 GenesisCredit 统一 raw-unit 标度；`GenesisCreditRegistry.sol::deployCredit` 的 `InvalidUAssetDecimals` 与 `POLendUpgradeable.sol::leveragedGenesisWithCredit` 的 `CreditDecimalsMismatch` 保留作为纵深防御，避免不同精度 `uAsset` 与 `1e18` raw credit 混栏导致 debt / YT / residual 数量级错算）。

#### 部署与多链 Fail-Closed 激活时序

- `GenesisCreditRegistry` 必须先于 `POLendUpgradeable` 部署完成（与 `GenesisCreditDistributor` 同在 `BATCH=core` 经 `OutrunDeployer` CREATE3 部署，均无部署期交叉初始化接线）。`_buildPOLendCreationCode` 将本次脚本部署的 registry 地址写入 POLendUpgradeable `initialize` 的 `creditFactory` 参数；未在本次运行部署 registry 时使用 `CREDIT_FACTORY_PROXY` env。`leveragedGenesisWithCredit` 经 `creditOf(uAsset)` 查 GenesisCredit 地址，`setCreditFactory`（owner-only）用于事后修正或迁移。（描述性背景（context/rationale）：readiness 已不再对 `POLendUpgradeable.creditFactory()` 做代码存在性校验，原 creditFactory 代码存在性校验与具名错误已删除）；未设 `CREDIT_FACTORY_PROXY` 时 owner 兜底占位是无代码 EOA，须由部署清单人工核对 `creditFactory()` 指向已部署的 `GenesisCreditRegistry`；若仍是占位，系统开放后首次 `leveragedGenesisWithCredit` 对无代码地址 staticcall 返空、`abi.decode` revert（fail closed），credit 路径阻断至 `setCreditFactory`。
- 无循环依赖：`GenesisCreditRegistry` 与 `GenesisCreditDistributor` 本体均经 `OutrunDeployer` CREATE3 部署（`GenesisCreditRegistry` 仅依赖 LayerZero `lzEndpoint`，已移除 `homeChainEid`；`GenesisCreditDistributor` 仅依赖 `owner`）；其下的 per-uAsset GenesisCredit 由 registry 自身内联 CREATE3 部署（不依赖 `OutrunDeployer`）。
- per-uAsset GenesisCredit 通过 `deployCredit(uAsset, name, symbol, delegate)` 按需部署，`salt = keccak256(abi.encode(uAsset))` 保证本链确定性地址（同链不同 uAsset 不冲突、`predictCredit` 可预测；registry 地址作 CREATE3 namespace）。跨链同址需 `(OutrunDeployer, deployCaller, DEPLOYMENT_NONCE)` 三元组与外部 `uAsset` 地址均跨链一致（部署前提），非合约强制；`setPeer` 与后端 `(verifyingContract, credit)` 配置必须按各链实际地址核验，不得复用单链地址。
- **多链 Fail-Closed 激活顺序**（默认 `mintCap == 0` 保证配置期间零铸造）：
  1. 各目标链经 `MemeverseScript.s.sol` 部署 `GenesisCreditRegistry`（早于 `POLendUpgradeable`）与 `GenesisCreditDistributor`；
  2. 各目标链调用 `GenesisCreditRegistry.deployCredit(localUAsset, name, symbol, creditDelegate)` 部署 `GenesisCredit`（**所有目标链的 `creditDelegate` 必须统一配置同级多签**，禁止任一链使用弱 EOA）；
  3. 各目标链完成全网 `GenesisCredit.setPeer` 跨链配对接线；前置条件（两项均须先满足，任一未满足不得配置 peer / 不得桥接）：(a) 全部目标链均已运行新版 `GenesisCredit` 字节码后再配置 credit OFT peer——自桥强制（收款人必须等于发送人）只在源端 `GenesisCredit.sol::send` 校验，混合版本不得桥接（未升级链不配 peer 即不可桥，不做目的端兜底校验）；(b) 两端链的 credit 均已注册 `POLendUpgradeable` 为 sink（`GenesisCredit.sol::setCreditSink`）后才可桥接 / 跑 smoke——手动 `deployCredit` 不注册任何 sink，空 sink 集时一切 mint（含 OFT 入站）revert，须由 credit owner 补注册（onboarding 路径见 §3.1.1，手动 `deployCredit` 单独执行时须补此注册）；就绪探针联动：`MemeverseScript.s.sol::checkPerChainRegistrationReadiness` 在本链配置了 `CREDIT_FACTORY_PROXY` pin 时，逐 canonical 对（UETH/UUSD）与入参 `uAssets` 列表项探针 `isCreditSink(POLEND)`（该 uAsset 已部署 credit 时要求 POLend 为已注册 sink、未部署时跳过，不配 pin 时整体跳过），未就绪以 `CREDIT_SINK_NOT_READY` 阻断开闸——与本步 register-before-issue 前置条件同源，探针绿不替代手动路径的 sink 注册本身；
  4. 各目标链 `GenesisCreditDistributor` 执行 `createMerkleCampaign` / `createVoucherPool`（通道 A 与不同风险等级的通道 B 池使用独立热签 `signer`），并在 `OutrunBackend` 登记每链 `(verifyingContract, credit, campaignId/poolId)`；
  5. **最后**执行 `GenesisCredit.setMintCap(distributor, chainCap)` 开闸放行铸造；主网向任何分发器授予任意非零 `mintCap` 前，必须确认 `docs/requirements/genesis-credit-real-fund-requirement.md` 的真实资金成盘约束已定稿并在主网生效（默认 `mintCap == 0` 在该约束生效前阻断铸造；见 ADR-0015（`docs/adr/0015-genesis-credit-multichain-distributor.md`）与 `docs/requirements/genesis-credit-multichain-claim-requirement.md` §4 第 8 条/§5.1，以及 `docs/requirements/genesis-credit-real-fund-requirement.md`）。

#### 所有权转移与分发器轮换（运维程序）

- **GenesisCredit 所有权转移（owner == LayerZero delegate）**：`GenesisCredit.transferOwnership(newOwner)` 覆盖 OZ `Ownable`，在调用 `super.transferOwnership(newOwner)` 的同时原子执行 `endpoint.setDelegate(newOwner)`（LayerZero EndpointV2），在每次转移时将合约 `owner()` 与 EndpointV2 delegate 对齐（非 `owner` 调用 revert `OwnableUnauthorizedAccount`；`newOwner == address(0)` revert `OwnableInvalidOwner`）。每次所有权转移后必须核验 `owner()` 与 endpoint delegate 均等于 `newOwner`，确保 LayerZero 管理权限同步交接。注意：继承自 `OAppCore` 的 `onlyOwner` `setDelegate(address)` 仍可单独设置 endpoint delegate 而不改变合约 `owner`，会使 owner 与 delegate 偏离，运维中必须避免单独调用；若已偏离，须通过后续 `transferOwnership` 重新对齐。
- **分发器轮换（Distributor rotation）**：换季改逻辑或部署新 `GenesisCreditDistributor` 时，必须按以下顺序操作（每步完成并核验后再执行下一步）：
  1. 在旧分发器上暂停本链全部领券（`pause()`）并暂停/封存全部旧活动与凭证池（`setMerkleCampaignPaused` / `setVoucherPoolPaused`，或经 `update*` 显式传入保留 `paused = true`），防止旧分发器继续签发/领券；
  2. 调用 `GenesisCredit.setMintCap(oldDistributor, 0)`（或调至 `<= minted[oldDistributor]`），封死旧分发器剩余铸币额度；
  3. 核验 `GenesisCredit.remainingMintCap(oldDistributor) == 0`；
  4. 再调用 `GenesisCredit.setMintCap(newDistributor, chainCap)` 授权新分发器。
  `mintCap` / `minted` 按 `minter` 独立累计：授权新分发器不会回收旧分发器剩余额度，链级总上限由逐个封死旧 minter 维持，因此必须先封死旧分发器（步骤 2–3）再授权新分发器（步骤 4）。

#### `deployCredit(uAsset, name, symbol, delegate)` 流程

- owner-only；`uAsset != address(0)`。
- `delegate != address(0)`：delegate 是 GenesisCredit 初始 owner / LayerZero admin delegate；零值调 `deployCredit` 直接 revert `ZeroDelegate()`（描述性背景（context/rationale）：零 delegate 时构造链由 OZ Ownable v5 构造器零地址校验先于 OAppCore 触发 revert，入口校验保证 fail-fast 与清晰错误）。
- `uAsset.decimals() == 18`：Launcher 已在 `MemeverseLauncherUpgradeable.sol::setFundMetaData` 处（所有 `uAsset` 的必经配置入口）强制 `uAsset.decimals() == 18`（`IMemeverseLauncher.InvalidUAssetDecimals(uint8 actual, uint8 expected)`），`deployCredit` 保留 `InvalidUAssetDecimals` 作为纵深防御，对 `decimals() != 18` 的 `uAsset` 直接 revert，部署前运维必须核验该 `uAsset` decimals。
- CREATE3 部署 GenesisCredit（ERC20+OFT），初始化 `name / symbol / delegate`（不再接受 `homeChainEid`）。
- 成功后返回（或可经 `creditOf(uAsset)` 读到）GenesisCredit 地址；同 `uAsset` 重复部署 revert（salt consumed）。
- 部署后须把目标链设为 peer（OFT `setPeer`），否则跨链桥 revert。
- OFT 精度决策：`decimals() = 18`（全链恒定，跨链不变）；`sharedDecimals()` 用默认 6，禁止覆写为 18（否则单笔跨链上限骤降到 18.4 单位）；链下生成的 Merkle 与 Voucher 金额应量化为 `1e12` wei 整数倍以避免跨链残尘。

#### 执行模板（cast）

```bash
# 1) 按需部署 per-uAsset GenesisCredit（GenesisCreditRegistry owner 私钥）
#    $CREDIT_FACTORY = 脚本部署输出，或 cast call $POLEND_PROXY "creditFactory()(address)" 读回
#    name/symbol 取值：符号约定 "cr" + uAsset symbol（如 crUUSD）；$UASSET 必须为 18 decimals；
#    $DELEGATE = credit 初始 owner / LZ admin delegate（全链统一指向同级多签）
cast send $CREDIT_FACTORY "deployCredit(address,string,string,address)" \
  $UASSET "cr<SYMBOL>" "cr<SYMBOL>" $DELEGATE \
  --rpc-url $RPC --private-key $FACTORY_OWNER_KEY

# 部署后核验：creditOf(uAsset) 返回 GenesisCredit 地址（同 uAsset 重复部署 revert，salt consumed）
cast call $CREDIT_FACTORY "creditOf(address)(address)" $UASSET --rpc-url $RPC

# 1b) 注册 POLend 为本链 credit 的 sink（GenesisCredit owner 私钥；须在 setPeer / 桥接 / mintCap 开闸前完成）
#     手动 deployCredit 不注册任何 sink——空 sink 集时一切 mint（含分发领券与 OFT 入站）revert
#     CreditSinksNotConfigured，漏此步后续开闸静默无铸造/桥接恒失败；
#     $CREDIT_ADDR = 上一步 creditOf(localUAsset) 返回值；$POLEND_PROXY = 本链 POLendUpgradeable proxy 地址
cast send $CREDIT_ADDR "setCreditSink(address,bool)" $POLEND_PROXY true \
  --rpc-url $RPC --private-key $CREDIT_OWNER_KEY

# 部署后核验：isCreditSink(POLEND) == true 且 creditSinkCount >= 1，否则不得进入步骤 2
cast call $CREDIT_ADDR "isCreditSink(address)(bool)" $POLEND_PROXY --rpc-url $RPC
cast call $CREDIT_ADDR "creditSinkCount()(uint256)" --rpc-url $RPC

# 2) 各链把本链 credit 的对端 peer 指向目标链实际 creditOf(localUAsset)（credit owner 多签）
#    $CREDIT_ADDR = 上一步本链 creditOf(localUAsset) 返回值；$REMOTE_EID = 目标链 LayerZero
#    endpoint id（部署 env endpoints[chainid] 同名值，可 cast call <目标链 endpoint> "eid()(uint32)" 核验）；
#    $REMOTE_CREDIT_ADDR = 目标链 creditOf(localUAsset) 实际地址（须在目标链部署该 uAsset credit
#    后、用目标链 RPC 查询，cast call $REMOTE_CREDIT_FACTORY "creditOf(address)(address)" $UASSET；
#    uAsset 跨链同址是部署前提、非合约强制——目标链 uAsset 地址不同时须改用目标链地址查询，
#    否则返回 0 且 setPeer 到 bytes32(0) 等于删除 peer，运行时才 NoPeer 暴露），不得复用本链地址；
#    A↔B 双向互通须两链各自执行一次 setPeer；peer 须为左填充 32 字节地址
#    （bytes32(uint256(uint160(address)))），用 cast abi-encode 'f(address)' 生成
cast send $CREDIT_ADDR "setPeer(uint32,bytes32)" $REMOTE_EID \
  $(cast abi-encode 'f(address)' $REMOTE_CREDIT_ADDR) \
  --rpc-url $RPC --private-key $CREDIT_OWNER_KEY

# 部署后核验：peers(uint32) 须等于左填充地址（0x000...<address>），否则跨链消息无法通过 peer 校验
cast call $CREDIT_ADDR "peers(uint32)(bytes32)" $REMOTE_EID --rpc-url $RPC

# 3a) 配置 GenesisCreditDistributor 活动/凭证池（distributor owner 多签私钥）
#     $GENESIS_CREDIT_DISTRIBUTOR = 本链 distributor 地址（CREATE3 部署输出）；
#     通道 A 活动与不同风险等级的通道 B 池使用独立热签 $CAMPAIGN_SIGNER / $VOUCHER_SIGNER；
#     多链自选/分发活动必须 requireSigner = true（纯 Merkle 单链边界见下方运维规则）；
#     $MERKLE_ROOT 可暂设 bytes32(0)，后续经 setMerkleCampaignRoot 发布；时间窗 0 表示不限
cast send $GENESIS_CREDIT_DISTRIBUTOR \
  "createMerkleCampaign(uint256,address,bytes32,bool,address,uint64,uint64,uint256)" \
  $CAMPAIGN_ID $CREDIT_ADDR $MERKLE_ROOT true $CAMPAIGN_SIGNER \
  $CAMPAIGN_START_TIME $CAMPAIGN_END_TIME $CAMPAIGN_CAP \
  --rpc-url $RPC --private-key $DISTRIBUTOR_OWNER_KEY

cast send $GENESIS_CREDIT_DISTRIBUTOR \
  "createVoucherPool(uint256,address,address,uint64,uint64,uint256,uint256)" \
  $POOL_ID $CREDIT_ADDR $VOUCHER_SIGNER $POOL_START_TIME $POOL_END_TIME \
  $POOL_CAP $MAX_CLAIM_AMOUNT \
  --rpc-url $RPC --private-key $DISTRIBUTOR_OWNER_KEY

# 3b) 最后授权 mintCap 开闸（GenesisCredit owner 私钥；须在 3a 之后执行）
#     $GENESIS_CREDIT_DISTRIBUTOR 为被授权 minter；$CHAIN_MINT_CAP 为链级总铸造上限；
#     主网授予任意非零 mintCap 前须确认 docs/requirements/genesis-credit-real-fund-requirement.md
#     的真实资金成盘约束已定稿并在主网生效（见激活时序第 5 步）
cast send $CREDIT_ADDR "setMintCap(address,uint256)" $GENESIS_CREDIT_DISTRIBUTOR $CHAIN_MINT_CAP \
  --rpc-url $RPC --private-key $CREDIT_OWNER_KEY
```

#### `GenesisCreditDistributor` 配置与 merkle tree 构造格式（链下建树契约）

`createMerkleCampaign` / `setMerkleCampaignRoot` 写入的 `merkleRoot` 必须满足 `GenesisCreditDistributor.sol::claimMerkle` 的链上校验格式；链下建树不按本节契约构造时，root 上链后所有 claim 恒 revert `InvalidProof`（可恢复：owner 重新发布正确格式的 root 即可）：

- leaf 公式（双哈希，second-preimage 防御）：`keccak256(bytes.concat(keccak256(abi.encode(account, amount))))`。
  - `account` 必须是领取者本人（`msg.sender`）的地址，领取时 `to` 必须等于领取者本人（`msg.sender`），指定他人收款 revert `RecipientMismatch`、`to == address(0)` revert `ZeroAddress()`；
  - 编码顺序固定 `(address, uint256)`，标准 ABI 编码；`amount` 为该地址的分配额。
- 内部节点：排序对哈希（等价 OpenZeppelin `Hashes.commutativeKeccak256` / `StandardMerkleTree`，与 `MerkleProof.verifyCalldata` 兼容）。
- 活动与凭证池运维规则：
  - EIP-712 域为 `EIP712("GenesisCreditDistributor", "1")`（`name = "GenesisCreditDistributor"`、`version = "1"`），通道 A primary type `MerkleClaim`、`MERKLE_CLAIM_TYPEHASH = keccak256("MerkleClaim(uint256 campaignId,address credit,address account,uint256 deadline)")`（仅 `requireSigner == true` 时校验签名），通道 B primary type `VoucherClaim`、`VOUCHER_CLAIM_TYPEHASH = keccak256("VoucherClaim(uint256 poolId,bytes32 voucherId,address credit,address account,uint256 amount,uint256 deadline)")`（始终校验签名）；只读 `domainSeparator()` 返回当前域分隔符；不合法签名由 `ECDSA.recoverCalldata` 分别 revert `ECDSAInvalidSignatureLength` / `ECDSAInvalidSignatureS` / `ECDSAInvalidSignature`；canonical 记载见 [docs/spec/polend/core.md §8.1](spec/polend/core.md) 与 [docs/spec/invariants.md INV-33](spec/invariants.md)；
  - `campaignId` / `poolId` 均由调用方显式指定，跨链保持同 ID 对齐；创建后 `credit` 与通道 A `requireSigner` 永久锁定不可更改；
  - `setMerkleCampaignRoot` 替换 `merkleRoot` 不清空 `claimed[campaignId][account]`；清空为 `bytes32(0)` 时剩余领取恒 revert `MerkleRootNotSet`；**原地替换同一 `campaignId` 的 `merkleRoot` 不会使此前已签发的 EIP-712 `MerkleClaim` 许可失效**——未变更 `(account, amount)` 的旧许可在 `deadline` 内仍有效（新 root 仅决定 Merkle Proof 集合）；如需使旧许可失效，必须轮换 `signer`（`setMerkleCampaignSigner`）或改用新的 `campaignId` 创建活动；
  - **纯 Merkle 模式单链边界（`requireSigner == false`）**：无 `chainId` / EIP-712 域绑定，仅靠 `merkleRoot` 与本地 `claimed` 防重，**仅限单链部署**；严禁在多条链上配置相同 `campaignId` / `merkleRoot` 的纯 Merkle 活动（否则同一合格账户可在各链各领一次）。任何多链自选/多链分发活动**必须**使用 `requireSigner == true`（EIP-712 域绑定 `chainId` + `verifyingContract`，签名结构体绑定 `credit` + `campaignId` + `account = msg.sender`）；**失效闭合守卫（fail-closed）**：当同一 `campaignId` / `merkleRoot` 已在任一其他链上激活/登记，或本次配置后将出现在多于一条链上时，`OutrunBackend` 配置门禁与部署清单的人工核验项（`MemeverseScript.s.sol` 仅部署 registry/distributor，不校验 campaign/pool 配置；仓内无自动部署检查）**MUST** 拒绝配置 `requireSigner == false` 的纯 Merkle 活动（多链活动必须 `requireSigner == true`；链下配置/部署清单侧硬拒绝，不依赖链上强制）；详情见 [docs/spec/polend/core.md §8.1](spec/polend/core.md) 与 [docs/spec/invariants.md INV-33](spec/invariants.md)；
  - `setMintCap` 与各活动/池 `cap` 均允许 `newCap <= minted` 立即封顶（`minted` 单调递增），团队临时直铸复用 `GenesisCredit.setMintCap + mint` 单一入口（不另设无上限 `ownerMint`）；
  - 疑似热签泄露时先暂停对应活动/池（或全局暂停分发器），**必须在暂停态下完成 `signer` 轮换后方可恢复**。
  - **事故响应勿用整体更新入口**：`updateMerkleCampaign` / `updateVoucherPool` 会连同可变字段一起覆盖 `paused`；事故响应期间（如先暂停、再轮换 `signer`、后恢复）应改用单字段专属 setter（`setMerkleCampaignSigner` / `setMerkleCampaignPaused` / `setMerkleCampaignCap` / `setMerkleCampaignRoot`，以及 `setVoucherPoolSigner` / `setVoucherPoolPaused` / `setVoucherPoolCap`），或显式传入当前 `paused` 值，避免意外解除生效中的暂停。

#### 两级领券暂停与代币级全挡暂停

- **分发器两级领券暂停（首选日常/热签事故止损）**：`GenesisCreditDistributor.sol::setMerkleCampaignPaused` / `::setVoucherPoolPaused`（单活动/单池隔离）与 `::pause` / `::unpause`（本链全量领券暂停，OZ `Pausable`）均为 `onlyOwner`，仅门控 `claimMerkle` / `claimVoucher`——**不阻断**管理员修复操作（轮换热签、封顶）；隔离范围仅覆盖领券 mint（claim-mint only），不影响 POLend sink 一侧路径（托管/退回/finalize burn）与 self-recipient OFT 跨链；用户↔用户 credit 转账恒被 sink gate 阻断、与分发器暂停无关（分发器未暂停时同样不可转）。
- **代币级全挡暂停（`GenesisCredit.sol::pause` / `::unpause`，仅极端代币级事故）**：`owner-only`（与 `setMintCap` 同一权限面，继承 OZ `ERC20Pausable`），pause 期间全挡所有 ERC20 状态变更路径（`transfer` / `transferFrom` / `mint` / `burn` / OFT 双向桥接 / POLend credit 路径，全部 revert `EnforcedPause`），但 `setMintCap` 不受 pause 阻断；单链 pause 期间 LayerZero 消息 delivery 失败转 retryable/storeable、不丢失，各链 pause 状态独立；`unpause()` 后全部路径立即恢复（不清空账本、不动余额）。分支细节见 [docs/spec/polend/genesis.md §4.1](spec/polend/genesis.md) 与 [docs/spec/invariants.md INV-27/INV-33](spec/invariants.md)。

### 3.13 跨链 compose 失败的人工重试（YieldDispatcherUpgradeable）

入口：`MemecoinYieldVault.reAccumulateYields(dispatcher, guid, message)`（MEMECOIN 路径）或 `YieldDispatcherUpgradeable.settlePendingCompose(token, guid, message)`（MEMECOIN/UASSET 通用）。本节（dispatcher 侧）两个入口都 permissionless——任何地址可执行，不需要 admin 权限；协议有意不提供 onlyOwner 恢复入口。跨链 staking compose 的恢复入口在 `OmnichainMemecoinStakerUpgradeable`，权限与结算语义不同（仅接收人可调、恒释放裸币不建仓），见 §3.13.1。

适用时机（仅处理外部瞬时原因导致的失败；vault/governor 损坏不属本重试范围）：

恢复前提是 payload 金额非零、格式合法——格式合法 = 可解码（内层 ≥ 64 字节、静态元组前两 word 内容有效；尾部忽略，>64 字节可解析帧可经 settle 恢复，见下）。零金额（amountLD=0）与格式非法 payload 均不可经 settle 重试恢复，但 `lzCompose` 路径对这两类都能收敛——完整收敛矩阵见本节末尾「边界——零金额/格式非法 payload 均不可经 settle 重试恢复」条目。

注：本节收敛断言均为 dispatcher 侧——「零金额与格式非法 payload 两类都能收敛」中，格式非法类仅 dispatcher 对全部子类收敛（`_parseCompose` 消费路径）；staker 对 64 字节脏 receiver 帧消费、脏 vault 帧释放，对长度畸形帧（内层长度不在守卫集合内——委托帧已纳入守卫集合，守卫集合为 {64, 256}，其中 256 字节为委托帧、走 fail-soft 委托处理（receiver word 高位脏时除外——同 64 字节帧被 ComposeRejected 消费），见 §3.5 与 [docs/spec/interoperation/layerzero-oapp-oft.md §3.6](spec/interoperation/layerzero-oapp-oft.md)）以 `MalformedComposeMsg` revert（CEI `Settled` 回滚、guid 回 `None`、endpoint 队列 pin、executor 重试恒失败），不收敛，见 §3.13.1「跨 composer 判定」；零金额 × 64 字节帧两 composer 均收敛（staker 侧 vault 无 code 时 `_transferOut(0)` no-op、vault 有 code 且 `asset()` 匹配时 `deposit(0)` 提前返回；命名 `asset()` 不匹配真实 vault 的帧 `TokenVaultMismatch` revert、`asset()` 缺失/主动 revert/OOG 的 vault 帧经空数据/自带错误 revert（无 staker 具名错误，见 §3.13.1「asset() 不可读」边界条目）、receiver==0 且非零金额的帧经零地址守卫 revert（零金额 × receiver=0 因两分支早退同样收敛，见 §3.13.1 receiver=0 边界），见 §3.13.1 畸形条目末注与 receiver=0 边界）。

- 目标链 `lzCompose` 执行失败（如跨链执行 gas 不足、executor 投递中断），且 LayerZero 自动重试未成功
  - 注：该条件可经 endpoint 的 `LzComposeAlert` 事件提前感知：`lzComposeAlert` 为公开 permissionless 入口，`reason` 字段携带失败原因字节——OOG 等耗尽型失败时被调帧 returndata 为空、`reason` 为 0x。该入口免许可、事件可被任意地址伪造，仅作告警信号，投递/失败证明仍以 composeQueue 哈希匹配 / `ComposeDelivered` 为准。
- `settlePendingCompose` 调用过但交易 revert（如调用者给的 gas 不足），资金仍在 dispatcher
- UASSET 路径：`receiveTreasuryIncome` 内部 `recordTreasuryIncome` 要求 token 已注册为 treasury token，分两种情况：
  - 金额非零但 token 未注册 → revert `NonTreasuryToken`——配置时序问题，先完成 token 注册（治理路径）再重试，可恢复。**注意治理周期延迟**：`registerTreasuryToken` 为 `onlyGovernance`（`GovernanceCycleIncentivizerUpgradeable.sol`），唯一路径是治理提案；（描述性背景（context/rationale）：生产 governor 无 timelock extension、`votingDelay=1 days` + `votingPeriod=1 weeks`（`MemeverseProxyDeployer.sol::deployGovernorAndIncentivizer`），故从提交提案到执行完成需约 8 天。）提案执行前 token 仍未注册（`_treasuryTokens[token]` 仍 false），此窗口内任何 settle 重试恒 revert `NonTreasuryToken`，属预期而非恢复失败——资金仍滞留 dispatcher、重试幂等可无限次执行（见下方「为什么失败后直接重试即可恢复」），须待提案执行完成后再重试
  - 零金额（amountLD=0）→ revert `ZeroInput`——settle 路径上该 revert 由 `YieldDispatcherUpgradeable.sol::settlePendingCompose` 自身的 `ZeroInput` 检查在到达 governor 前先抛出（`recordTreasuryIncome` 内同为 `ZeroInput` 先于 `NonTreasuryToken`，selector 一致），注册 token 无法修复；经 settle 不可收敛，但 lzCompose 路径经 `_settle` 零金额短路在到达 recordTreasuryIncome 前即收敛（收敛矩阵见下方边界条目）
- MEMECOIN 路径：`accumulateYields` 因 gas/时序等外部原因失败

为什么失败后直接重试即可恢复：

- 失败交易原子回滚，`composeStates[token][guid]`（按真实桥接 token 键控）在成功前恒为 `None`；重试天然幂等，可无限次执行。仅对可恢复原因（gas 不足、时序、token 未注册）成立；零金额/格式非法 payload 不可经 settle 重试恢复，见下方边界条目
- 与 `lzCompose` 互斥：先成功者定终态（`Settled`/`Released`），重试不会双花；`Released` 后迟到的 `lzCompose` 重试由 composer 幂等放行（no-op），不迁移状态、不二次结算
- `message` 由 endpoint `composeQueue` 哈希绑定、接收方从 message 解码，调用者不可篡改
- 边界——零金额/格式非法 payload 均不可经 settle 重试恢复（超长帧内容可解析类除外，见下）：
  - 格式非法/不可解码 payload（内层 composeMsg <64 字节、receiver 槽高位脏，或 TokenType raw 越界）：`lzCompose` 解析失败即置 `Settled`（不结算、不动资金）并发出 `ComposeRejected(guid, token, amount)`，endpoint 状态机收敛（队列槽→`RECEIVED_MESSAGE_HASH`、`ComposeDelivered`）、executor 停止重试；消息内容对 guid 由 endpoint 队列哈希永久绑定，畸形消息永远无法结算，故消费槽不封堵任何合法结算；资金仍滞留 dispatcher（自伤边界，只能从发送端杜绝）。`settlePendingCompose` 对未消费的畸形 composeMsg 在 `abi.decode` 前显式 revert `MalformedComposeMsg`，而非不可读的 decode 回退——`verifySettle` 在 codec 切片（`amountLD` 切 `[12:44]`、`composeMsg` 切 `[76:]`）前先校验帧长 ≥ 76 字节（OFT compose header 全长 = nonce 8 + srcEid 4 + amountLD 32 + composeFrom 32），header 不完整帧（<76 字节，header 即不完整、内层 composeMsg 切片必然越界；区别于 events.md `ComposeRejected` 行 dispatcher 侧「短帧报 0」所指 amountLD 不可读的 <44 字节帧）在此前置守卫即被具名拒绝，随后再校验内层 composeMsg 长度 >= 64 字节；裸 `abi.decode` 回退边界仅存在于 dispatcher 的 `settlePendingCompose`——它是唯一裸 decode 入口：守卫只有长度校验（>= 64，仅校验 schema 形状），静态元组 `(address, TokenType)` 的 `abi.decode` 忽略 64 字节后的尾部，故 >64 帧经 settle 与正向按前两 word 结算完全一致；receiver 高位脏 / TokenType raw 越界等长度合法但内容非法的 payload 仍会在此入口的 `abi.decode` 处 revert（空数据回退）；staker 侧无此边界：`lzCompose` 消费/释放内容非法帧（见 §3.13.1），`settlePendingCompose` 以 ≥32 长度守卫 + 具名 `MalformedComposeMsg` 拒绝。但 settle 路径与 `lzCompose` 的**结算**语义不同：settle revert 回滚、`composeStates` 保持 `None`，而 `lzCompose` 置 `Settled` + emit `ComposeRejected` 收敛。该 revert 发生在任何结算之前。这类畸形 payload 的消息内容由 endpoint 队列哈希永久绑定、无第三方可触发，唯一恢复入口 `settlePendingCompose` 即因 decode 失败而不可达，资金永久滞留——这是显式记录的自伤边界（持币人用自己发起的畸形 composeMsg 困住自己的资金，只能从发送端杜绝），协议不为此提供 owner 回收入口。对已消费槽 revert `AlreadyResolved`。真实 endpoint 投递的帧长恒 ≥77 字节，[44,76) 短帧类仅覆盖手铸/`setQueue`/测试注入（防御纵深守卫输入），非生产可观测面。
    - 上述 `MalformedComposeMsg` 断言中**内层长度守卫**的部分均指非零金额帧：`settlePendingCompose` 的 `ZeroInput` 检查先于内层长度守卫（`YieldDispatcherUpgradeable.sol::settlePendingCompose`），零金额 × 内层 <64 字节帧（帧 ≥ 76 通过 `verifySettle`）实际 revert `ZeroInput` 而非 `MalformedComposeMsg`；verifySettle 的帧长 ≥ 76 守卫与金额无关、恒先于 `ZeroInput`（仅受 hash 匹配限定，见下）；「<76 字节帧在此前置守卫即被具名拒绝」同样仅对 hash 与队列槽匹配的真实投递帧成立——`verifySettle` 守卫序为 `NotDelivered` → `AlreadyExecuted` → `InvalidProof` → 帧长 ≥ 76，损坏/猜测 message 探测一律先 revert `InvalidProof`（按错误名 grep 的监控须对得上号）。
  - 超长帧类（内层 composeMsg > 64 字节，帧长 > 140 字节）：内容可解析（前两 word 干净、enum 在 0/1 范围、receiver 非自引用）的 >64 帧：`lzCompose` 固定偏移解析、按前两 word 结算、尾部忽略；`settlePendingCompose` 以 >= 64 守卫接受并重跑一致结算——兜底承诺对该子类成立；前两 word 脏/越界的 >64 帧仍归格式非法类（上一条）——`lzCompose` 触发 `ComposeRejected`、settle 在 `abi.decode` 空数据回退。仅自伤帧可达（协议发送端恒编码 64 字节内层，`MemeverseLauncherLib.sol::buildSendParamAndMessagingFee` 的 `abi.encode(receiver, tokenType)`），无资金错配
  - 零金额类（amountLD=0）：`settlePendingCompose` 两条路径仍以 `ZeroInput` 拒绝零金额（YieldDispatcherUpgradeable.sol::settlePendingCompose、OmnichainMemecoinStakerUpgradeable.sol::settlePendingCompose）、不可经 settle 收敛；但 `lzCompose` 路径对除自引用分支外的全部分支收敛（零金额自引用帧被 `lzCompose` 的自引用守卫先于 `_settle` 拦截——守卫无金额检查——emit `ComposeRejected(guid, token, 0)` 而非 `OFTProcessed`，见下条自引用类）——`_settle` 在 amount==0 时短路（不 burn、不记账），槽位→`Settled` + emit `OFTProcessed(amount=0, burnedAtDispatcher=false)`、endpoint 状态机收敛到 `ComposeDelivered`（与 vault 分支的零金额收敛行为一致）
  - 协议发送端已保证非零投递，两条协议 send 路径均在发送前预校验 `quoteOFT` 截断结果，按各自语义拒绝会截断到零的金额（被拒金额永不移动调用方代币/费用）：
    - staking 路径（`MemeverseOmnichainInteroperation.memecoinStaking` / `quoteMemecoinStaking`，远程分支）：在 `_transferIn` 之前校验 `quoteOFT(sendParam).oftReceipt.amountReceivedLD != 0`，拒绝会被 `_removeDust` 截断到零的亚尘金额（`amount < decimalConversionRate`，如 18 位小数 + 6 位共享小数时 `< 1e12`）——此类金额原本会全额拉进合约却零投递、零头寸、全额 LZ 费、dust 永久滞留（合约无 sweep/withdraw）。非零余数（`amount >= decimalConversionRate` 但 `amount % decimalConversionRate != 0`）不 revert：OFT `send` 烧掉截断后的 `amountSentLD` 后，`memecoinStaking` 在同一笔交易内把未烧的余数（`amount - amountSentLD`）经 `_transferOut` 退回 `msg.sender`（源链），无任何滞留；整数倍金额（`amount % rate == 0`，如整数 ether）余数为 0、不退款。
    - 费用分发路径（`MemeverseSettlementImpl._sendRedeemedFeesCrossChain`，govFee/memecoinFee）：在每个 `send` 之前校验 `quoteOFT(sendParam).oftReceipt.amountReceivedLD != 0`，仅拒绝截断到零的亚尘费用（费用 < `decimalConversionRate`）——费用为协议内部计算（swap 手续费累积），要求整数倍会 revert 正常结算，故非零余数（费用 % rate != 0）作为该路径已记录的 dust 滞留取舍保留（滞留在 launcher/dispatcher 而非 router）；预览路径 `MemeverseFeePreviewReader.quoteDistributionLzFee`（view）不加守卫、保持报价语义。
  - 故协议路径不可达零金额 compose；本条零金额收敛矩阵仅对第三方持币人经 permissionless OFT `send` 自行伪造的零金额（自伤）帧成立。
  - 自引用类（receiver == dispatcher 自身地址，非零金额、格式合法 payload；零金额子帧同被守卫拦截，emit `ComposeRejected(guid, token, 0)`，见上条零金额类）：持币人经 permissionless OFT `send` 自行伪造 `encode(dispatcher, TokenType)` 的 composeMsg 投入 dispatcher 队列时（协议发送端 `MemeverseSettlementImpl` 的 receiver 恒为 `verse.governor`（UASSET）或 `verse.yieldVault`（MEMECOIN），正常用户路径不可达，仅自伤），`lzCompose` 在 `_parseCompose` 后、`_settle` 前检测 `receiver == address(this)` 并走与畸形 payload 相同的消费路径（置 `Settled` + emit `ComposeRejected`、不结算、不动资金），endpoint 状态机收敛、executor 停止重试——消费而非 revert 是必要的：`_settleToContract` 会调用 `accumulateYields`/`receiveTreasuryIncome` 于 dispatcher 自身，dispatcher 既不实现这两个函数也无 fallback，故结算恒 revert；若不消费而是 revert，CEI 的 `Settled` 写入回滚、guid 回 `None`、endpoint 队列永久 pending，与本节声明的收敛目标相悖。`settlePendingCompose` 路径无 `ComposeRejected` 等价物，对该 payload 同其它内容非法帧一样 revert（`Released` 写入回滚、guid 保持 `None`），但 settle 是 permissionless 且仅重触发同一失败结算，第三方调用只浪费自己 gas、不放大损害。资金仍滞留 dispatcher（自伤边界，与 §3.13.1 staker `receiver==address(0)` 同哲学：协议不为此提供 owner 回收入口，只能从发送端杜绝）。与上述两类边界的区别：畸形 payload（不可解析）与零金额（可短路）都不进入 `_settleToContract`；自引用是唯一被消费守卫覆盖的"可解析、非零金额、却结算恒 revert"类（代码可静态识别 `receiver == address(this)`，见下一条「结算失败类」），故消费守卫落在 `_settle` 之前。
  - 结算失败类（可解析、非零金额，但结算恒失败——消费守卫未覆盖、队列不收敛的自伤边界）：以下子类经 `lzCompose`/ `settlePendingCompose` 两入口结算恒失败——`_settle` revert 使 CEI 的 `Settled`/ `Released` 写入随整笔交易回滚、`composeStates` 恒 `None`、endpoint 队列槽永久停留 `keccak256(message)`（`ComposeDelivered` 永不触发、executor 重试恒失败），无任何恢复出口（settle 重跑同一 `_settle` 同 revert；协议不提供 owner 回收入口）——(d) 除外：槽位保持 `None`，治理侧修复 incentivizer 指针后重试可恢复，见下（governor 无指针 setter，修复途径为 onlyGovernance 的治理 UUPS 升级）；资金滞留 dispatcher：(a) 合约 receiver 有 code 但不实现 `accumulateYields`/ `receiveTreasuryIncome` 且无 fallback（如 receiver = memecoin token 自身）——`_settleToContract` 回调恒 revert（solc 0.8.x 语义：有 code、无匹配 selector、无 fallback 的调用 revert）；(b) 已并入统一 fail-closed 类——（描述性背景（context/rationale）：旧子类「MEMECOIN-typed 的 EOA receiver + 无 caller-callable 单参 `burn(uint256)` 的 token（EOA 分支 `IBurnable(token).burn(amount)` 恒 revert、队列 pinned）」不再单独成类：EOA 即无码 receiver，`_settle` 直接进入 `_settleToContract` 并在直接调用处 fail closed revert（无具名错误，旧 `burn` 调用已删除），归「no-code receiver 类」可愈重试）；(c) MEMECOIN 帧 receiver = 真实 vault 但 `asset()` ≠ 投递 token——绑定层拦截：`_settleToContract` MEMECOIN 分支在 approve 前 `require(IMemecoinYieldVault(receiver).asset() == token, TokenVaultMismatch())`（与 staker 同 selector），伪造 (fakeToken, realVault) 帧在资金移动前具名 revert；错误从拉取处 `ERC20InsufficientAllowance` 变为 approve 前 `TokenVaultMismatch`，绑定关闭该类、防御不依赖"dispatcher 对该 vault 自身 asset 存在预存授权"的授权不变量。仍属结算失败/不收敛（本条首句 CEI 语义不变：revert 回滚 `Settled`、endpoint 队列不收敛）；(d) receiver = 真实 governor 但 `_governanceCycleIncentivizer` 指针损坏——`recordTreasuryIncome` 恒 revert（与"token 未注册"的 `NonTreasuryToken` 在重试流程中不可区分，但注册无法修复）。子类 (a)/(c) 仅自伤可达（持币人经 permissionless OFT `send` 自行构造；协议发送端在治理链 Locked 前编码的是无码预测地址——no-code 触发面非仅自伤，但一律 revert 可重试、归「no-code receiver 类」，不属本终态失败类；治理链 Locked 后协议帧 receiver 恒为有码 governor/vault），与畸形/零金额/自引用类同哲学：资金滞留 dispatcher 属接受的自伤边界，只能从发送端杜绝；(d) 的暴露帧与真实协议帧同构、仅在指针损坏前提下触发，修复路径是治理侧修复指针而非发送端杜绝。另注：与「超长帧类」条目的交集——>64 字节可解析帧若 receiver 属本类 (a)/(c)/(d)，兜底结算同样恒失败（超长帧可恢复性仅对结算成功类成立；receiver 为无码地址的超长帧改归「no-code receiver 类」——revert 可愈，不终态失败）。solc 0.8.x 高调 void 调用对无代码目标（EOA/address(0)/precompile/空 runtime）经 EXTCODESIZE 前置检查直接 revert（非静默 no-op）——（描述性背景（context/rationale）：dispatcher settle 不再前置命名错误拦截无码 receiver，`_settle` 直接进入 `_settleToContract`，旧 no-code 分流与 `burn` 调用已删除）；无码 receiver 在直接调用处 fail closed——MEMECOIN 分支的 `asset()` 读回因空返回 ABI-decode revert、UASSET 分支的 `_safeApprove` 后 void `receiveTreasuryIncome` 调用经编译期 EXTCODESIZE 检查 revert；整笔交易回滚、净资金零移动、`composeStates` 保持 `None`/pinned，receiver 落码后可重试（同「no-code receiver 类」语义，仅无具名错误）；仅「有 code 且 fallback 放行未知 selector」或空实现回调的目标静默成功（见下一条）。
  - fallback 吸收类（静默成功、零资金移动）：合约 receiver 有 code 且 fallback 放行未知 selector（或空实现回调），`_settleToContract` 的 approve+pull 回调"成功"返回但 receiver 从不 `transferFrom` 拉取 → dispatcher 照常 emit `OFTProcessed`/ `ComposeSettled`（burnedAtDispatcher=false）并终态化槽位（`Settled`/ `Released`），资金永久滞留 dispatcher、残留精确 allowance、无恢复出口——对账若按「false=已转账」会误判；`burnedAtDispatcher=false` 仅表示已发起 approve+pull，不保证实际拉取。无码 receiver 一律在 `_settleToContract` 直接调用处 fail closed revert（无具名错误，见「no-code receiver 类」）；吸收类仅合约 receiver 可达，且仅自伤可达。`test/mocks/verse/AttackComposeToken.sol` 不是本类实证：该 mock 的 `asset()` 恒为 `address(0)`，MEMECOIN 帧将其命名为 receiver 时在绑定处（approve 前）即被拦截（`asset()` 永不等于投递 token，revert `TokenVaultMismatch`），不达回调；吸收类仅对 UASSET 帧（无绑定分支，receiver 为 no-op `receiveTreasuryIncome` 合约）或 `asset()` 自洽（`asset() == 投递 token`）的 absorbing 合约 receiver 实证。
  - 伪造帧事件语义：`ComposeSettled`/ `OFTProcessed` 的 `token` 键不保证是真实桥接 token——endpoint `MessagingComposer.sendCompose` 免许可、按 `msg.sender` 键控，任何人可写自己的队列槽；permissionless `settlePendingCompose` 对该槽仍可走通结算，但伪造 settle 成功仅当 MEMECOIN 帧的合约 receiver 分支满足绑定（receiver 为自洽假 vault：`asset() == 攻击者 token`、空回调 no-op，攻击者无需持有/桥接任何代币）——该分支 receiver 为真实 vault 或未实现 `asset()` 的合约时经绑定校验 revert（真实 vault 具名 `TokenVaultMismatch`；无 `asset()` 合约对该调用的空数据 revert），不能以任意攻击者 token + 空回调成功；绑定只存在于 MEMECOIN 合约 receiver 分支；no-code receiver 帧在 `_settleToContract` 直接调用处 fail closed revert（无具名错误：MEMECOIN 经 `asset()` 空返回 ABI-decode revert、UASSET 经 `_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 EXTCODESIZE 检查 revert；整笔交易回滚、净资金零移动），伪造 settle 不可成功；UASSET 合约 receiver 帧（假 governor 实现 no-op `receiveTreasuryIncome` 时成功）可伪造成功（无真实资产移动、零影响）；可零成本伪造 `ComposeSettled(guid, 攻击者token, 自洽假vault, 任意amount, burnedAtDispatcher)`（amount 可至 `uint256.max`；无真实资产移动；真实槽不受影响——msg.sender 键控使攻击者无法在真实 token 键下写槽）。对账/告警须按已知 token 地址过滤该事件。
  - no-code receiver 类（含 address(0)，统一 fail closed revert、可愈，无具名错误）：当 composeMsg 的 receiver 解码为无码地址（EOA / 未部署地址；干净零 word 同档——`_parseCompose` 放行：`0 >> 160 == 0`、parseable=true、enum 在范围、`0 ≠ address(this)` 故不进 `lzCompose` 的自引用守卫，且 EVM 中 `EXTCODESIZE(address(0)) == 0`，receiver=0 被当作普通 EOA）、金额非零时，`lzCompose`/`settlePendingCompose` 两入口均直达 `_settle` 并进入 `_settleToContract` 对 receiver 的直接调用：MEMECOIN 分支在 approve 前绑定读回 `IMemecoinYieldVault(receiver).asset()`，对无码地址返回空数据并在 `abi.decode` 处 revert；UASSET 分支先 `_safeApprove`（代币授权调用本身可成功）再发起 void `receiveTreasuryIncome` 调用，编译期 EXTCODESIZE 前置检查对无码目标直接 revert；两者均无具名错误（描述性背景（context/rationale）：原具名错误及 `IYieldDispatcher.sol` 对应错误声明已删除），不按 tokenType 分流、不销毁也不改道。整笔交易回滚——`Settled`/`Released` CEI 写入回滚，`composeStates` 保持 `None`、endpoint 队列 pinned（executor 重试恒失败）、净资金零移动滞留 dispatcher 可对账。可愈：receiver 落码后任何人经 permissionless `settlePendingCompose` 重试，走 `_settleToContract` 正常结算（approve+pull 到 vault/governor）；与 `IComposeState`「可愈帧必须可重试、仅永不可结算帧（不可解析/自引用）才终态消费」哲学对齐（同型先例：`NonTreasuryToken` 分支）。协议路径即此类的非自伤触发面：多链部署下非治理链 verse 先 Locked 期间，跨链 fee 的 receiver 是治理组件 CREATE2 预测地址，治理链未 Locked 时无码。revert 使该时序是「活性前提」而非「损失前提」：费用 fail-closed 滞留 dispatcher 可重试、不销毁/不改道，治理链落码后 `settlePendingCompose` 结清。与 §3.13.1 staker 对照：staker 对 receiver=0 非零金额帧本就 revert-pinned（零地址守卫），dispatcher 同样 revert-pinned，两 composer 行为对齐。amount==0 子档：`_settle` 零金额早退（`Settled` + emit `OFTProcessed(amount=0, burnedAtDispatcher=false)`、endpoint 收敛），与 §3.13.1 staker 零金额 × receiver=0 子档一致。对账指引：no-code 非零金额帧无事件（revert、`OFTProcessed`/`ComposeSettled` 均不发），资金滞留 dispatcher 余额、`composeStates == None`、endpoint 队列 pending——按 dispatcher 余额对账（与 §3.13.1 staker 滞留语义同向），不能按销毁去底层 token `Transfer(to=0)` 与总供应量变化核对。可达性：自伤（permissionless OFT 直接 `send` 命名 EOA/零地址；`MemeverseOmnichainInteroperation.sol::memecoinStaking` guard `receiver != address(0)`）与协议路径（治理链 Locked 前跨链 fee 送无码预测地址，拓扑前提见 [deployment.md §6 治理组件预测层条目](spec/verse/deployment.md)）。行为由 `YieldDispatcher.t.sol::test_RevertIf_ReceiverIsZeroAddress`、`YieldDispatcher.t.sol::testSettlePendingComposeSettlesAfterReceiverGainsCode`（receiver 落码后重试 + 防重放断言）与 `YieldDispatcher.t.sol::testLzComposeRevertsAndRetriesWhenReceiverHasNoCode` 钉住。

人工重试步骤：

> 误用警告（dispatcher 地址来源）：vault 不存 dispatcher（无 `yieldDispatcher` getter），恢复用的 `dispatcher` **必须**取自步骤 1 的 `ComposeSent` 事件 `to` 字段；launcher 的 `setYieldDispatcher` 旋转后 compose 可能滞留在历史 dispatcher；按错误地址调用会进错 dispatcher 的空 `composeQueue` 槽 → revert `NotDelivered`（见步骤 3 失败矩阵）。

1. 定位滞留 `message`：拉取目标链 endpoint 的 `ComposeSent` 事件（`to` = YieldDispatcherUpgradeable、`from` = asset OFT、`index` = 0），链下解码 data 区后按 `guid` 匹配，原样拷贝 `message` 字段（布局见 [docs/spec/interoperation/layerzero-oapp-oft.md §4](spec/interoperation/layerzero-oapp-oft.md)）。注意：`ComposeSent` 的 `guid`/`to`/`from`/`index` 字段均非 indexed，raw RPC `eth_getLogs` 无法按这些字段做 topic 过滤，只能按事件签名（topic0）拉取后在链下匹配 guid（或改用解码型索引器如 The Graph）。
2. 以足够 gas 调用 `reAccumulateYields(dispatcher, guid, message)`（MEMECOIN，`dispatcher` 为步骤 1 中 ComposeSent 事件的 `to`）或 `YieldDispatcherUpgradeable.settlePendingCompose(asset, guid, message)`（通用）。两个入口均 permissionless（任何地址可调，结算目标由 message 编码决定，与调用者身份无关），且均**非 payable**——附带 `msg.value` 会 EVM 层 revert（无资金滞留，与步骤 4 的 payable `lzCompose` 风险 profile 不同）
3. 成功信号：`ComposeSettled(guid, token, receiver, tokenType, amount, burnedAtDispatcher)`（`tokenType` 为消息解码的结算类型：MEMECOIN→vault / UASSET→governor）且 `composeStates[token][guid] == Released`；`burnedAtDispatcher` 现恒为 `false`（描述性背景（context/rationale）：no-code receiver 分支移除：`_settle` 直接进入 `_settleToContract`，非零金额在无码 receiver 的直接调用处 fail closed revert（无具名错误；MEMECOIN 经 `asset()` 空返回 ABI-decode revert、UASSET 经 `_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 EXTCODESIZE 检查 revert；整笔交易回滚、净资金零移动）、CEI 回滚、事件不发、帧保持可重试，见上方「no-code receiver 类」边界条目——旧「=true 表示 EOA 分支执行 burn 调用」「UASSET no-code 改走 `_transferOut` 到 `protocolTreasury`」语义随分流删除消失，字段保留兼容）。`false` 仅表示已发起 approve+pull 给合约 receiver（vault/governor），不保证实际拉取（fallback 吸收型 receiver 零移动）——对账时以此区分结算动作，但 burnedAtDispatcher=false 仅表示 dispatcher 发起了转账动作：空 vault 的 MEMECOIN 结算在 vault 内部直接销毁（无 vault 事件），对账须结合底层 token Transfer(to=0) 核对销毁；失败则交易回滚、状态不变，查明原因（gas 不足 / token 未注册）后重试；`reAccumulateYields` 入口另有入口级失败（按代码守卫执行序排列）：message <108 字节 → `ComposeMessageTooShort`；message 内层 receiver ≠ 本 vault → `NotComposeBeneficiary`；dispatcher 无代码（EOA/空合约）→ 空数据 revert（无具名错误，核对地址是否取自 ComposeSent 事件 `to`）；dispatcher 返回零金额（壳/空实现 dispatcher）→ `ComposeSettlementFailed`；误传 staker 地址：真实 staking message → `NotComposeBeneficiary`（内层 receiver=staking 用户 ≠ vault，入口门先触发）、yield message → `NotDelivered`（staker 队列槽空）；`NotBeneficiary` 仅直连 `OmnichainMemecoinStakerUpgradeable.settlePendingCompose` 时出现（§3.13.1）（特例：内层 receiver 恰为 vault 的 staking 帧会经 staker settle 裸转至 vault——staker 的 msg.sender==receiver 被 vault 自洽满足，金额限发送者自身 amountLD、资金惰性滞留 vault，属自伤类）返回非零金额的伪实现 dispatcher 仍会静默成功、无入口信号，对账须以 `ComposeSettled`/`Released` 与实际资金移动为准。receiver word 高位脏但低 160 位恰为本 vault 的自造帧会通过本入口的 receiver 校验、随后在 dispatcher 侧 revert（按帧长落入 `MalformedComposeMsg` 长度守卫或裸 decode 空数据回退），槽位保持 `None` 可重试——按错误名 grep 的监控对此类不应期待 `NotComposeBeneficiary`。
4. 终态核验（可选但建议）：确认目标链 endpoint 的 `composeQueue` 槽位已收敛到 `RECEIVED_MESSAGE_HASH`（`ComposeDelivered` 事件已触发）——executor 若仍在重试窗口会自行收敛；若已放弃，任何人可用步骤 1 拷贝的 `message`（`index` = 0）调用 endpoint 的 `MessagingComposer.lzCompose`（permissionless、校验 `composeQueue[from][to][guid][index]` 与 `message` 哈希一致）驱动同一终态化，队列槽归位终态、executor 停止重试。调用时 `from` 传步骤 1 ComposeSent 事件的 `from`（资产 OFT 地址）、`to` 传 composer 地址（即步骤 1 的 `to` = YieldDispatcherUpgradeable）、`guid` 传步骤 1 匹配值、`index` = 0、`extraData` 传空——`from` 是校验键的一部分，误传非 OFT 地址会恒 revert `LZ_ComposeNotFound`。**调用时 `msg.value` 必须为 0**：`MessagingComposer.lzCompose` 为 payable 且把 `msg.value` 全额转发给 composer 的 payable `lzCompose`（`ILayerZeroComposer(_to).lzCompose{value: msg.value}`），而 `YieldDispatcherUpgradeable`/`OmnichainMemecoinStakerUpgradeable` 的 `lzCompose` 从不消费/退还 value、两合约均无 `receive`/`fallback`，唯一 native 出口是 owner 的 `removeGasDust`（`YieldDispatcherUpgradeable.sol::removeGasDust` / `OmnichainMemecoinStakerUpgradeable.sol::removeGasDust`，onlyOwner，将合约全部 native 余额转至任意非零 `receiver`）——误带或按 executor 惯例附带 value 将滞留 composer 余额，直至 owner 经 `removeGasDust` 回收。**此步骤仅当步骤 3 已成功（`composeStates==Released`）后执行**：若步骤 3 失败（`composeStates==None`）且失败原因已消除（如 UASSET token 完成治理注册），重驱动 endpoint `lzCompose` 会走**正常结算路径**（置 `Settled` + emit `OFTProcessed`、资金按 message 编码 receiver 释放、方向不变）而非仅收敛——`Settled` 为终态，此后步骤 2/3 的 settle 入口恒 revert `AlreadyResolved`，步骤 3 的 `Released`+`ComposeSettled` 成功判据永久不可达；该时序下应改回步骤 2/3 重试，勿直接执行本步骤。若重驱动 revert `LZ_ComposeNotFound`（`composeQueue` 槽已为 `RECEIVED_MESSAGE_HASH`，`keccak256(message) != RECEIVED`），表示槽已收敛到终态（已由 executor 或先前驱动执行），原子无害、无需再驱动。此步骤只补齐 endpoint 状态机终态，不改变资金结果（前提是不带 `msg.value` 且步骤 3 已成功；资金已在步骤 3 兜底结算释放）。

边界：

- `YieldDispatcherUpgradeable.settlePendingCompose` 的兜底结算语义是重跑与正向路径完全一致的结算（approve+pull 到 message 编码的 receiver：vault/governor；非合约 receiver 非零金额在 `_settleToContract` 直接调用处 fail closed revert（无具名错误、整笔交易回滚、净资金零移动）、帧可愈重试，见上方「no-code receiver 类」边界条目——（描述性背景（context/rationale）：旧 MEMECOIN → burn / UASSET → `protocolTreasury` 分流已删除）），不是退回调用者——此“完全一致”仅对 dispatcher 成立；`OmnichainMemecoinStakerUpgradeable.settlePendingCompose` 语义不同（恒释放裸币、不建仓），见 §3.13.1
- 若 `lzCompose` 已成功（`composeStates[token][guid] == Settled`），重试入口 revert `AlreadyResolved`——槽位已定终态不可再次解析；已结算资金不可撤销，畸形消费（见上方边界条目）则不涉及资金移动
- `settlePendingCompose` 成功（`composeStates[token][guid] == Released`）后，若迟到的 endpoint `lzCompose` 重试到达，composer 幂等放行（no-op）：不迁移 `ComposeState`、不二次结算，让 endpoint 状态机走到 `ComposeDelivered` 终态——队列槽从 pending 收敛到 `RECEIVED_MESSAGE_HASH`，executor 停止重试；这是预期终态，资金已在 `settlePendingCompose` 兜底结算释放。若 executor 已放弃重试，任何人也可用 `ComposeSent` 事件里的 `message` 调用 endpoint 的 `lzCompose` 触发同一终态化（endpoint `MessagingComposer.lzCompose` permissionless，仅校验消息哈希；**调用时 `msg.value` 必须为 0**——composer 无 native 取回入口，附带 value 将全额转发并永久滞留，见步骤 4）。
- **描述性背景（context/rationale）**：若外部原因持续，资金滞留 dispatcher 直至重试成功；这是接受的韧性取舍，协议不提供单方 admin 转走资金的能力

#### 3.13.1 跨链 staking compose 的人工重试（OmnichainMemecoinStakerUpgradeable）

入口：`OmnichainMemecoinStakerUpgradeable.settlePendingCompose(memecoin, guid, message)`。权限与 §3.13 的 dispatcher 入口相反：**仅 message 编码的接收人（receiver）本人可调**，其他地址（含运维）调用 revert `NotBeneficiary`——运维不能代办，职责是识别滞留后通知接收人本人执行；协议同样不提供 onlyOwner 恢复入口。

部署期守卫：interoperation 构造器仍拒绝零地址（`ZeroAddress()`）；staker 构造器仅 `_disableInitializers()`，零值检查在 `initialize`（对 `initialOwner` / `_localEndpoint` 具名零检查，镜像 dispatcher 模式）。部署脚本对 `localEndpoint`/`MEMEVERSE_LAUNCHER`/`OMNICHAIN_MEMECOIN_STAKER`/`OUTRUN_DEPLOYER` 零配置以具名错误在部署期失败（`ZERO_LOCAL_ENDPOINT` / `ZERO_MEMEVERSE_LAUNCHER` / `ZERO_OUTRUN_DEPLOYER` / `ZERO_OMNICHAIN_MEMECOIN_STAKER`）——`ZERO_OUTRUN_DEPLOYER` 覆盖由 dispatcher 扩展至 interoperation 与 staker 部署函数（`_deployMemeverseOmnichainInteroperation` / `_deployOmnichainMemecoinStaker` 亦前置 require `OUTRUN_DEPLOYER != address(0)`）；错误配置不会静默产出不可用 composer；恢复入口语义（§3.13/§3.13.1 所述）不变。

适用时机（失败都来自外部瞬时原因，资金滞留 staker（composer）托管；本链 staking 失败是源交易回滚、不产生滞留，不在本节范围）：

- vault 已部署但 `amount` 映射 0 份额：`deposit` revert `ZeroSharesDeposit()`（份额向下取整为 0），endpoint 重试永远无法成功，须 settle 兜底释放滞留资金（见 [docs/spec/interoperation/interoperation-details.md §4.3](spec/interoperation/interoperation-details.md) 失败矩阵）。（staker 侧另对 deposit 调用结果做 amount 门控校验：非零金额 deposit 返回 0 份额（vault 变体不 revert 时）同样在 lzCompose 内 revert ZeroSharesDeposit——防「返回 0 不 revert」变体静默建仓失败、槽 Settled 封死兜底；amount==0 豁免，零金额收敛契约不变，见下方零金额边界）该指引对 receiver==staker 帧不成立：receiver==staker × `deposit` revert 时 CEI 回滚、槽回 `None`、settle 因 `NotBeneficiary` 不可达（`msg.sender` 永不为 staker 合约自身），归自伤边界，见下方「自伤自负」bullet
- 目标链 `lzCompose` 执行失败（跨链执行 gas 不足、executor 投递中断）且 LayerZero 自动重试未成功
  - 注：该条件可经 endpoint 的 `LzComposeAlert` 事件提前感知（入口与伪造风险见 §3.13 对应 bullet 注），仅作告警信号，投递证明仍以 composeQueue 哈希匹配 / `ComposeDelivered` 为准。
- `settlePendingCompose` 调用过但交易 revert（如调用者给的 gas 不足），资金仍在 staker

人工重试步骤：

1. 定位滞留 `message`：拉取目标链 endpoint 的 `ComposeSent` 事件（`to` = OmnichainMemecoinStakerUpgradeable、`from` = memecoin OFT、`index` = 0），链下解码 data 区后按 `guid` 匹配，原样拷贝 `message` 字段（布局同 §3.13 步骤 1）。注意：`ComposeSent` 字段均非 indexed，raw RPC 无法按 guid/to/from 做 topic 过滤，需拉取后链下匹配（见 §3.13 步骤 1 说明）。
2. 由接收人本人（非运维账户）以足够 gas 调用 `OmnichainMemecoinStakerUpgradeable.settlePendingCompose(memecoin, guid, message)`。该入口**非 payable**——附带 `msg.value` 会 EVM 层 revert（无资金滞留，与步骤 4 的 payable `lzCompose` 风险 profile 不同）；权限语义（仅接收人本人可调）见本节入口段
3. 成功信号：`StakingComposeSettled(guid, memecoin, receiver, amount)`（staker 变体 4 字段、无 `burnedAtDispatcher`——staker 兜底恒为转账、从不 burn）且 `OmnichainMemecoinStakerUpgradeable.composeStates(memecoin, guid) == Released`；失败则交易回滚、状态不变，查明原因后由接收人重试
4. 终态核验（可选但建议）：确认目标链 endpoint 的 `composeQueue` 槽位已收敛到 `RECEIVED_MESSAGE_HASH`（`ComposeDelivered` 事件已触发）——executor 若仍在重试窗口会自行收敛；若已放弃，任何人（不限于接收人）可用步骤 1 拷贝的 `message`（`index` = 0）调用 endpoint 的 `MessagingComposer.lzCompose`（permissionless、校验 `composeQueue[from][to][guid][index]` 与 `message` 哈希一致）驱动同一终态化，队列槽归位终态、executor 停止重试。调用时 `from` 传步骤 1 ComposeSent 事件的 `from`（memecoin OFT 地址）、`to` 传 composer 地址（即步骤 1 的 `to` = OmnichainMemecoinStakerUpgradeable）、`guid` 传步骤 1 匹配值、`index` = 0、`extraData` 传空——`from` 是校验键的一部分，误传非 OFT 地址会恒 revert `LZ_ComposeNotFound`。**调用时 `msg.value` 必须为 0**（原因与风险同 §3.13 步骤 4：误带或按 executor 惯例附带 value 将全额转发并滞留 staker 余额，直至 owner 经 `removeGasDust` 回收）。**此步骤仅当步骤 3 已成功（`composeStates==Released`）后执行**：若步骤 3 失败（`composeStates==None`）且失败原因已消除，重驱动 endpoint `lzCompose` 会走**正常结算路径**而非仅收敛——`Settled` 为终态，此后步骤 2/3 的 settle 入口恒 revert `AlreadyResolved`，步骤 3 的 `Released`+`StakingComposeSettled` 成功判据永久不可达；该时序下应改回步骤 2/3（由接收人本人）重试，勿直接执行本步骤。若重驱动 revert `LZ_ComposeNotFound`（`composeQueue` 槽已为 `RECEIVED_MESSAGE_HASH`，`keccak256(message) != RECEIVED`），表示槽已收敛到终态，原子无害、无需再驱动。此步骤只补齐 endpoint 状态机终态，不改变资金结果（前提是不带 `msg.value` 且步骤 3 已成功；资金已在步骤 3 兜底结算释放）；`NotBeneficiary` 权限限制仅作用于 staker 的 `settlePendingCompose` 入口，不适用于 endpoint 驱动。

语义分叉（与 §3.13 dispatcher 兜底的关键差异，对账与用户沟通必须明示）：

- staker settle **恒把裸币转给 receiver，不建仓**：`lzCompose` 正向路径在 vault 有 code 时 approve+deposit 建仓（vault 无 code 才 fallback 转账），而 `settlePendingCompose` 无条件 `_transferOut`——"重跑与正向路径完全一致的结算"仅为 dispatcher 语义，对 staker 不成立
- 一旦 settle 成功（`Released`），迟到的 `lzCompose` 被幂等放行（no-op），deposit 永不发生：该笔金额的份额、治理票（vault 为 ERC20Votes，份额即投票权）与后续收益累积永久让渡为裸余额。治理票前提：governor 按 vault 份额的资产面 votes 计票（`IVotes(yieldVault)` 传入 governor.initialize，计票面接线见 [docs/spec/governance/governance-yield-details.md §2](spec/governance/governance-yield-details.md)，memecoin 自身非 votes token）；份额持有人须先 `delegate(self)` 激活 checkpoint 才产生票权（OZ Votes 默认不自动激活，未 delegate 时 `getPastVotes` 恒为零、对 proposalThreshold/quorum 不计票）；settle 释放的裸 memecoin 非 votes token，不产生任何 governor 票——故本条「让渡」的实质是失去 vault 份额及其（经 delegate 后的）票权
- 接收人如需头寸，治理链上 vault 已部署时**在治理链本地重存零跨链费**：调 `MemeverseOmnichainInteroperation.memecoinStaking`（`govChainId == block.chainid` 走同链分支，`_transferIn` + 本地 `deposit`，不产生跨链费用）或直接向 vault `deposit`；仅当从源链重新发起时才经 `quoteMemecoinStaking` / `memecoinStaking` 重新支付跨链费
- 边界（与 §3.13 有差异）：零金额 payload 在 settle 入口以 `ZeroInput` 拒绝；与 dispatcher 不同，staker 的 `lzCompose` 对零金额不设检查——vault 有 code 且 `asset() == memecoin` 时 `deposit(0)` 提前返回、无 code 时 `_transferOut(0)` no-op，均成功置 `Settled` 并收敛 endpoint 状态机（`asset()` 失配或不可读的命名 vault 不在此列：绑定守卫无金额检查、先于 `deposit`，零金额帧同样 revert、CEI 回滚不收敛，见「vault 有 code 但 `asset()` 不可读」边界条目），故"槽位恒 `None` 且无清理入口"仅在 `lzCompose` 始终未执行时成立；`Settled`/`Released` 后重复结算 revert `AlreadyResolved`；`Released` 后迟到的 endpoint `lzCompose` 由 composer 幂等放行、endpoint 状态机正常收敛到 `ComposeDelivered`
- 边界（畸形 composeMsg，两入口不对称：建仓严格 / 释放宽松）：两入口均先校验帧长 ≥ 76 字节（`OmnichainMemecoinStakerUpgradeable.sol::lzCompose` 帧长守卫、`verifySettle`，OFT compose header 完整、内层 composeMsg 切片不会越界），但对内层 composeMsg 长度的守卫不对称——(1) `lzCompose`（**建仓路径**）对内层长度严格守卫：仅接受恰为 64 字节（legacy 帧）或 256 字节（委托帧），其余长度即 revert `MalformedComposeMsg`，原子回滚 CEI 置位（`Settled` 写入回滚、guid 仍为 `None`），endpoint 可重试或受益人改走 settle（长度 ≥ 32 时受益人可改走 settle；< 32 字节帧两入口均具名拒绝）；对长度恰为 64 字节的帧以固定偏移 word 解析（不裸 `abi.decode`）（receiver = 首 32 字节、yieldVault = 次 32 字节）并显式校验干净 160 位：(i) receiver word 高位脏（`>> 160 != 0`）→ 帧被**消费**：CEI 先写 `Settled`、emit 新的 staker 事件 `ComposeRejected(bytes32 indexed guid, address indexed memecoin, uint256 amount)` 后 return——endpoint 队列收敛、executor 停止重试，资金滞留 staker 托管（自伤边界，与 §3.13 dispatcher 畸形帧消费同哲学；settle 入口对同一脏 receiver 帧也具名拒绝 `MalformedComposeMsg`，故该帧无任何恢复出口）；(ii) receiver word 干净、vault word 高位脏 → 视同 vault 缺失：走 `_transferOut` fallback 释放给干净 receiver（同 vault 未部署分支），emit `OmnichainMemecoinStakingProcessed`（yieldVault = address(0)）；(iii) 两 word 均干净 → 既有 vault 有 code / 无 code fallback 分支不变。对长度恰为 256 字节的委托帧：deposit 仍按既有防御栈先行落地（receiver word 高位脏的帧先被 ComposeRejected 消费，不发生 deposit），其后做 fail-soft 委托处理——staker 先自行校验原始委托 word（`delegatee` word 高位干净、`v` ∈ {27,28}、`s` ≤ `secp256k1n / 2`），再以不 revert 的恢复原语（`ECDSA.tryRecover`）恢复签名者——零地址结果视同签名者 ≠ receiver，恢复签名者须等于 receiver，相等才在 try/catch 有界 gas（常量 `DELEGATION_GAS_CAP`）内 `delegateBySig`；任何委托失败（含委托 word 畸形、津贴内 OOG）不回滚、不消费帧，emit `OmnichainMemecoinDelegated` / `OmnichainMemecoinDelegationFailed`（先于 `OmnichainMemecoinStakingProcessed`）——完整顺序唯一权威见 [docs/spec/interoperation/layerzero-oapp-oft.md §3.6](spec/interoperation/layerzero-oapp-oft.md)。(2) `settlePendingCompose`（**裸币释放路径**）放宽为 `composeMsg.length >= 32`（`OmnichainMemecoinStakerUpgradeable.sol::settlePendingCompose` 的 `composeMsg.length >= 32` 守卫），取 composeMsg 首 32 字节作 receiver、校验干净 address（`receiverWord >> 160 == 0`，防脏高位截断成伪地址）后释放，只解码首 word（`abi.decode(composeMsg, (uint256))`）、丢弃 yieldVault 及尾部字节（首 word 即 receiver slot；无论后续字节是否存在或为多少，一律忽略，仅校验首 word 高 12 字节为零）。（描述性背景（context/rationale）：不对称的语义依据：建仓需 `(receiver, yieldVault)` 双字段才能 deposit 进 vault；而 settle 恒 `_transferOut`、从不碰 yieldVault（settle 以 `abi.decode` 读首 word 作 receiver，从不读取 vault word），只需 receiver 单字段故 `>= 32` 足够——这不是疏漏。）受益人本人可回收：message 经 endpoint `composeQueue` 哈希绑定 guid，第三方无法注入或篡改；`require(msg.sender == receiver, NotBeneficiary())`（`OmnichainMemecoinStakerUpgradeable.sol::settlePendingCompose` 的 `msg.sender == receiver` 检查）保证只有该受益人能取，不影响他人。仍 revert 的子情形（均指非零金额帧——零金额帧在 settle 入口先于长度守卫 revert `ZeroInput`）：内层 composeMsg < 32 字节（首 word 取不到，settle 仍 revert `MalformedComposeMsg`）；receiver == `address(0)`（见下一条边界，`msg.sender` 永不为 0，不可达）；receiver 高位脏（`>> 160 != 0`，settle 仍 revert）。内层 < 32 字节（帧 < 108）是无任何收敛/恢复出口的死类：lzCompose（守卫集合外：∉ {64, 256}）与 settle `>= 32` 两入口均具名拒绝、endpoint 队列槽永久 pending（`ComposeDelivered` 永不触发、executor 重试恒失败）、资金永久滞留 staker 托管（receiver=0 与 receiver 高位脏两子情形同样无恢复出口，见上文与下一条边界）。与 dispatcher 对同一帧类的消费收敛策略相反系有意取舍：staker 对长度畸形帧 revert 而非消费，保住 ≥ 32 内层帧经 settle 恢复裸币的通道（消费置 `Settled` 会以 `AlreadyResolved` 封死该出口），并让自伤类保持 revert 的响亮可观测（receiver=0 同哲学）。注：本条仅指 composeMsg 长度畸形；`lzCompose` 因 `TokenVaultMismatch`（真实 token + 命名 vault 的 `asset()` 不匹配，`OmnichainMemecoinStakerUpgradeable.sol::lzCompose` 的 `asset()` 校验）revert 的帧不受影响——settle 从不校验 `asset()`、恒 `_transferOut`，对该类帧始终成功，与本条的 `>= 32` 放宽无关。安全不变量：放宽不扩大攻击面——只有发送畸形 payload 的受益人本人能取回自己的钱。
- 边界（命名 vault 有 code 但 `asset()` 不可读——缺失/主动 revert/OOG，自伤类）：建仓分支的绑定守卫 `require(IMemecoinYieldVault(yieldVault).asset() == memecoin, TokenVaultMismatch())`（`OmnichainMemecoinStakerUpgradeable.sol::lzCompose`）仅在命名合约**实现了 `asset()` 且返回字可读**时才能给出具名错误 `TokenVaultMismatch`；自伤 `send` 命名任意有 code 合约作为 vault word 时，`asset()` 外部调用失败模式随被命名合约而异，`TokenVaultMismatch` 均不触发：(1) 缺失——合约无 `asset()` selector 且无 fallback 时按 solc 语义以**空 returndata** revert（无具名错误；与 §3.13 dispatcher 侧记录的空数据 revert 语义同源）；(2) 主动 revert——被命名合约自身错误/原因原样上抛（仍非 `TokenVaultMismatch`）；(3) OOG——`asset()` 死循环/超长循环在 EIP-150 下经 STATICCALL 最多转发 63/64 剩余 gas、可将其耗尽后以 OOG 失败（空数据）。三类均使整个 `lzCompose` 回滚：CEI `Settled` 写入回滚、guid 回 `None`、endpoint 队列 pin、executor 重试恒失败，且失败无 staker 具名错误可 grep——运维按本矩阵其它条目无法对号入座，应结合 endpoint 队列 pending 与 `LzComposeAlert` 判定并走本节 settle 兜底。恢复面不受损：`settlePendingCompose` 从不读取 vault word（只取首 word 作 receiver）、恒 `_transferOut` push，对该类帧始终成功（与 `TokenVaultMismatch` 帧同，见上条畸形条目末注）；守卫无金额检查、先于 `_safeApprove`/`deposit`，零金额 × 该类帧同样 revert、不收敛（见零金额边界条目限定语）。

跨 composer 判定：dispatcher 侧对内容可解析的 >64 帧两入口一致结算（尾部忽略，见 §3.13），staker 侧 `lzCompose` 对内层长度严格拒绝：仅接受 {64, 256}，其余长度仍 revert（CEI 回滚、槽 `None`、受益人可经 settle ≥32 恢复裸币）（256 字节为委托帧，fail-soft 委托处理见 §3.5）（描述性背景（context/rationale）：跨 composer 判定不一致为有意保留——staker 建仓需 `(receiver, yieldVault)` 双字段；dispatcher 兜底=重跑正向完整结算），监控/对账须按 composer 区分可观测类：dispatcher >64 帧发 `OFTProcessed`/`ComposeSettled`，staker 守卫集合外的帧 `lzCompose` revert `MalformedComposeMsg`（无事件、槽 `None`）。
- 边界（部分拉取/0 拉取 vault，余量滞留自伤有界）：消息指名的 vault 在 deposit 内只拉取部分（或 0）金额但返回非零份额时，`lzCompose` 照常置 `Settled` 并 emit `OmnichainMemecoinStakingProcessed(guid, memecoin, yieldVault, receiver, amount)`——amount 为投递金额、不保证实际拉取额，对账须以 vault 侧余额/事件变动为准；未被拉取的余量滞留 staker 托管且无恢复出口（槽 `Settled` 封死 `settlePendingCompose` 的 `AlreadyResolved`）。staker 侧在 deposit 后已清零精确 approve 残留（`_safeApprove(..., 0)`），此类 vault 无法借残留额度事后盗取他人滞留资金；单笔拉取有界于该 compose 金额，vault 与 receiver 均为发送者自选（自伤自负，协议不设防），与「自引用帧」「receiver==0」同哲学。
- 边界（receiver == address(0)，自伤永久锁死）：当某笔跨链 staking compose 的 `message` 内层 composeMsg 解码出的 `receiver` 恰为 `address(0)`（协议发送端 `MemeverseOmnichainInteroperation.sol::memecoinStaking` 已 guard `receiver != address(0)`，故正常用户路径不可达；仅持币人经 permissionless OFT `send` 自行伪造 encode(address(0), vault) 的 composeMsg 才会进入 staker 队列，属自伤），该笔资金（非零金额帧）**零出口、永久滞留 staker 托管**：(1) `settlePendingCompose` 的 `require(msg.sender == receiver, NotBeneficiary())` 对 receiver=0 恒不可满足——EVM 中 `msg.sender` 永不为 `address(0)`，故该 auth 永久 revert；(2) 先声明：该断言仅对非零金额帧成立；amount > 0 子档：fallback 分支 `_transferOut(memecoin, 0, amount)` 经外部 `transfer(0)` 触发 `OutrunERC20Init.sol::_transfer` 零地址守卫（`ERC20InvalidReceiver`）；vault 有 code 分支 `deposit(amount, 0)` 先经 `_convertToShares`——金额映射 0 份额（大 vault + 尘额桥接）时先 revert `ZeroSharesDeposit`（先于零地址守卫），映射非零份额时才经 `_mint` 零账户守卫 revert `ERC20InvalidReceiver`。两类均整体回滚：跨链供应量从未减少、CEI `Settled` 写入回滚、guid 回 `None`、endpoint 无限重试恒 revert（不收敛）；amount == 0 子档：fallback 分支 `_transferOut(memecoin, 0, 0)` 在 TokenHelper.sol::_transferOut 早退（先于零地址守卫）、vault 有 code 且 `asset()` 匹配分支的 `deposit(0, address(0))` 在 MemecoinYieldVault.sol::deposit 早退（先于 `_convertToShares` 与 `_mint`）——两子路径均无资金移动、`Settled` 保留、emit `OmnichainMemecoinStakingProcessed`、endpoint 收敛 `ComposeDelivered`（与 §3.13 零金额收敛契约一致）；命名 `asset()` 不匹配真实 vault 的零金额 × receiver=0 帧仍先 revert `TokenVaultMismatch`（该守卫无金额检查、先于 deposit）、CEI 回滚不收敛；链下监控对零金额 × receiver=0 帧（vault 无 code 或 `asset()` 匹配子档）应归零金额收敛类，不应按本条目矩阵判「永久锁死」；(3) 与畸形 composeMsg 自伤边界（上一条）同源，协议**不为此提供 onlyOwner 回收入口**。唯一恢复路径是从发送端杜绝：用户经 `memecoinStaking` 正常入口发送时 `receiver != address(0)` 已被 guard，不会触发。
- 边界（receiver 为 staker 自身地址或任意非零地址，自伤自负）：自引用帧不被守卫拦截——receiver 填 staker 自身地址（或任意非零地址）时，fallback 分支自转 no-op、vault 有 code 分支份额 mint 给该 receiver，均照常置 `Settled` + emit `OmnichainMemecoinStakingProcessed`、endpoint 收敛，与把 receiver 填成任意无出口地址（如 0xdead）同责，协议不设防；仅保留 receiver == `address(0)`（响亮 revert、槽 pinned，见上条）与 receiver 高位脏（`ComposeRejected` 消费）两条硬边界，发送者自选 receiver、自伤自负。另：receiver==staker 且 vault 有 code 时走 deposit 分支，若 deposit revert（如份额向下取整为 0 的 `ZeroSharesDeposit`、伪造 vault 的 `TokenVaultMismatch`、恶意 vault 主动 revert），CEI 的 `Settled` 写入随交易回滚、槽回 `None`、endpoint 队列永久 pending（executor 恒重试恒失败），settle 兜底不可达（`NotBeneficiary` 对 receiver==staker 恒不可满足——`msg.sender` 永不为 staker 合约自身）——归入文档化的「结算失败类」自伤边界（见 §3.13），协议不设防。
- 边界（receiver 为合约，恢复入口要求其自身可发起调用）：`settlePendingCompose` 的 `require(msg.sender == receiver, NotBeneficiary())`（`OmnichainMemecoinStakerUpgradeable.sol::settlePendingCompose`）要求 receiver **自身**发起调用，故合约 receiver 能否兜底恢复取决于其是否具备自调用路径——可自调用合约（Safe 类智能钱包经 owner 授权执行、vault 等实现相关调用面的合约）可正常 settle；无任意调用路径的合约（无 owner 可触发函数的托管/锁定合约等）在 `lzCompose` 永久失败类（如 `ZeroSharesDeposit`，见本节「适用时机」首条）下 settle 恒 `NotBeneficiary`、资金滞留 staker 托管、零恢复出口（协议无 onlyOwner 回收入口）——与 §3.13「结算失败类」(a)（dispatcher 侧合约 receiver 无回调实现 → 结算恒失败）同哲学。正向路径不受影响：合约 receiver 在 `lzCompose` 建仓（vault `deposit` mint 份额）与 vault 缺失 fallback（`_transferOut` 直转）两分支均正常。运维识别滞留后按本节约定通知接收人本人执行时，须先确认该 receiver 具备自调用能力；不具备者归自伤边界（发送者自选 receiver，只能从发送端选择上杜绝，与「自伤自负」条目同哲学），协议不提供代办或代执行入口。

#### 3.13.2 compose 执行 gas 预算与最小推荐值

跨链 compose 的执行 gas 预算由发送端 compose options 注入（staking 路径 `addExecutorLzComposeOption(0, omnichainStakingGasLimit, 0)`，`MemeverseOmnichainInteroperation`；yield 路径 `addExecutorLzComposeOption(0, yieldDispatcherGasLimit, 0)`，`MemeverseSettlementImpl`）。该预算必须覆盖目标链 `lzCompose` 主体（endpoint 哈希校验 + RECEIVED sentinel 写入之后、成功事件之前的全部开销）外加 endpoint wrapper 固定开销 + EVM 21k intrinsic + tx calldata + 首触地址/槽的冷访问附加费；若配低于实际峰值，目标链 `lzCompose` 恒 OOG、executor 重试恒失败、endpoint 队列 pin，受益人被迫走 §3.13/§3.13.1 settle 兜底（staker 恒裸币不建仓、yield 路径 permissionless）成为常态而非异常——无资金损失，但 UX 降级。

与 compose 面不同，**receive 面没有 settle 兜底**：staking 发送路径的 receive 预算由 `addExecutorLzReceiveOption(oftReceiveGasLimit, 0)`（`MemeverseOmnichainInteroperation`，`_buildStakingSendParam`）注入，覆盖治理链 memecoin OFT `lzReceive`（mint）主体；若配低于实际峰值，executor 投递恒 OOG、重试恒失败、endpoint 队列 pin——源链 OFT `_debit` 已 burn、目标链未 mint，且 `settlePendingCompose` / `reAccumulateYields` 只覆盖 compose 面（消息未送达时 compose 不会入队），协议内无自动恢复、无 settle 兜底；**但资金不丢失**——投递本身免许可：`EndpointV2.lzReceive` 无调用者限制（option gas 仅封顶 executor 尝试，`Executor` 调用处注入、链上不强制），任何人可持消息字节（源链 `PacketSent` 事件）以自己的 tx gas 调 `EndpointV2.sol::lzReceive(origin, receiver, guid, message, extraData)` 完成 OFT `lzReceive`（mint + sendCompose；调用时 `msg.value` 必须为 0——`EndpointV2.lzReceive` 会把 value 全额转发给 OFT 的 payable `lzReceive`，OFT 不消费/退还、无 native 取回入口，误带永久滞留，同 §3.13 步骤 4 value 警示），与 §3.13 免许可 `lzCompose` 重驱动同类（同一 (receiver, srcEid, sender) 路径上已通过 DVN 验证的消息可按任意次序投递——`_clearPayload` 仅要求把 `lazyInboundNonce` 前推到目标 nonce 时区间内消息的 payload hash 槽均非空（未验证即槽为空），先投后序会把 lazy 前推、前序之后仍可投递；`LZ_InvalidNonce` 只在区间内存在 payload hash 槽为空的 nonce（即该消息从未验证）时触发，与投递次序无关；被消费（含 OApp `clear`）的消息已随 lazy 前推至区间外，重投只 revert `LZ_PayloadHashNotFound`）。故误配后果 = 滞留至人工介入（可用性/运维负担），非永久丢失。`setGasLimits` 对两参仅校验 `> 0`、不设最小执行预算，故调低 `oftReceiveGasLimit` 属 owner 误配类风险：任何下调必须按与本节相同的实测方法论留足余量（正向路径 receive 主体 + endpoint wrapper 固定开销 + EVM 21k intrinsic + calldata + 冷访问尾；本表仅列 compose 面实测，receive 面主体须按同法另行测量后再定值），不得以低于该和的量配置。yield 路径 receive 预算（`MemeverseLauncherUpgradeable.setGasLimits` 第一参，`MemeverseSettlementImpl` 的 `addExecutorLzReceiveOption`）同构、同样无兜底；其 compose 面（第二参）OOG 则可经 §3.13 settle 恢复（yield 路径 permissionless），无资金损失。gas 预算与最小推荐值评估必须采用暖状态实测方法论（基准测试对 vault/governor 做预结算预热、被测 guid 的 compose-state 槽保持新建等），最小推荐值以本节暖状态实测表为基准，不得以冷态读数作为下调依据。

**描述性背景（context/rationale，不构成规范要求；验证证据归属 Implementation Evidence 层）**：下表记录最小推荐值评估所依据的暖状态实测数据与判定。测量由 `test/interoperation/LzComposeGasBenchmark.t.sol`（`gasleft()` 前后差，仅计 `lzCompose` 主体、不计 endpoint wrapper）给出，采用**暖状态模型**：基准测试在测量前对 vault/governor 做一次预结算以把生产中长期暖的存储槽（`totalAssets`、checkpoint、share 余额、allowance、dispatcher 托管余额）预热至 EIP-2929 暖价，被测 guid 的 compose-state 槽保持新建（与生产每个 guid 仅 resolve 一次一致）。直接对全新 clone vault 测量会因冷槽附加费高估约 3.1×（staker deposit 分支冷测 ~268k vs 暖测 ~86k（当前实现读数），268/86≈3.1；冷测读数未随当前实现重测），暖状态读数更接近生产口径。下表为上述测量方法得到的暖状态实测数据与判定，同属描述性背景（context/rationale），不构成规范要求。

| composer / 分支 | 暖状态实测主体 gas | 脚本默认预算 | 判定 |
|---|---|---|---|
| staker deposit（vault 有 code：`asset()` + `_safeApprove`×2 + `deposit`）| ~86000（实测 86,082，含 ERC1967Proxy delegatecall hop 与 ERC-7201 storage 读开销）| `omnichainStakingGasLimit`=1250000（`MemeverseOmnichainInteroperation` 构造器第 6 参，`script/MemeverseScript.s.sol`）| 足够（余量足够覆盖 endpoint wrapper + 冷访问尾） |
| staker fallback（vault 无 code：`_transferOut` 直转）| ~70600 | 1250000 | 足够 |
| staker delegation（256 字节委托帧：deposit 主体 + 域读取 + EIP-712 自验签 + 有界 `delegateBySig`）| 暖态 ~177000（实测 177,175（Ethereum Sepolia 分叉）；冷态整笔 371,197、冷态 `delegateBySig` 直接调用 55,341、最坏分支（首次 nonce + 首次 delegatee 槽 + 两条 checkpoint trace 均 push）98,531（重委托分支 38,457），`test/interoperation/LzComposeGasBenchmark.t.sol::test_Gas_StakerDelegationBranch` / `::test_Gas_StakerDelegationBranchCold`）| `omnichainStakingDelegationGasLimit`=1500000（`MemeverseOmnichainInteroperation` 构造器末位参数，`MemeverseScript.s.sol::STAKING_DELEGATION_COMPOSE_GAS_LIMIT`）| 足够（冷态整笔 371,197 约为 1500000 的 1/4；最坏路径含 200000 委托上限仍约 521000，余量覆盖 executor 序言与 EIP-150 转发损耗） |
| dispatcher MEMECOIN（`asset()` 绑定 + `accumulateYields` pull）| ~61000 | `yieldDispatcherGasLimit`=500000（`MemeverseLauncherUpgradeable.initialize` 第 11 参）| 足够（见下保真度注；mock 下界，真实 vault 主体约 +25-35k checkpoint 写，仍 < 500000） |
| dispatcher UASSET（`receiveTreasuryIncome` pull）| ~60000 | 500000 | 足够（见下保真度注；mock 下界，真实 governor 主体约 +15-25k incentivizer 转发，仍 < 500000） |
| dispatcher no-code receiver（非合约 receiver 在 `_settleToContract` 直接调用处 fail closed revert，无具名错误）| ~31500（实测 31,511，`test/interoperation/LzComposeGasBenchmark.t.sol::test_Gas_DispatcherNoCodeReceiverRevertBranch`，断言上限 45k 含余量；口径：`gasleft()` 差，含 endpoint RECEIVED 哨兵写入与回滚）| 500000 | 足够（整笔回滚、净资金零移动，主体开销低于全部结算分支）|

**描述性背景（context/rationale）**：保真度注（dispatcher 行 vs staker 行）：staker deposit 行用**真实** `MemecoinYieldVault` minimal-proxy clone 测量，主体 gas 准确反映生产（`deposit` 内部 `_writeTotalAssetCheckpoint` + `_mint` 全计入）。dispatcher MEMECOIN/UASSET 两行用 **mirror mock receiver**（`GasVault.accumulateYields`/`GasGovernor.receiveTreasuryIncome` 仅做 `transferFrom` + 轻量记账，见 `test/interoperation/LzComposeGasBenchmark.t.sol`），**不含**真实 vault 的 `_accumulateYield` → `_writeTotalAssetCheckpoint`（OZ checkpoint push：length SLOAD + 数据 SSTORE + clock SLOAD + SafeCast，约 +25-35k）与真实 governor 的 `recordTreasuryIncome` 外部转发到 incentivizer（2×require + SLOAD + SSTORE + emit，约 +15-25k）。故 dispatcher 行是 mock 下界，真实 dispatcher 主体比表中高约该量；即便按保守上沿（MEMECOIN ~96k / UASSET ~85k）仍 < 500000 默认预算，结论不变；no-code fail-closed revert 行（旧 EOA-burn 行随 no-code 分流删除替换）已实测（31,511，`gasleft()` 差口径，含 endpoint RECEIVED 哨兵写入与回滚），无 mock 保真度折损。若需 dispatcher 行直接反映生产，可后续把 mirror mock 换成真实 vault + 真实 governor（需 incentivizer fixture）重测。

**描述性背景（context/rationale）**：部署 readiness 方面，脚本默认值（`omnichainStakingGasLimit`=1250000、`yieldDispatcherGasLimit`=500000）在暖状态下均覆盖实测主体（含 dispatcher 行 mock 下界的保守上沿修正）且有舒适余量；当前默认值无需上调。

运行时调参两入口均 onlyOwner：staking 路径 `MemeverseOmnichainInteroperation.setGasLimits`（第一参 `oftReceiveGasLimit` 为 receive 面预算——调低无协议内兜底、消息滞留需免许可手工重放投递恢复，见本节上方警告；第二参 `omnichainStakingGasLimit` 为 compose 面预算）、yield 路径 `MemeverseLauncherUpgradeable.setGasLimits`（第一参 receive 面同构无兜底；第二参 `yieldDispatcherGasLimit` 为 compose 面预算）——若未来代码改动使某分支主体接近预算上限（基准测试 `assertLt` 失败即信号），必须经对应入口上调部署 gas 值，不得在未重测下放宽上限；本表数字须随代码变更重测后更新。

委托路径 compose 预算：`memecoinStakingWithDelegation` 的 compose options 注入独立预算 `omnichainStakingDelegationGasLimit`（`MemeverseOmnichainInteroperation`，仅委托路径使用；构造器末位参数注入默认值 = 部署脚本常量 `MemeverseScript.s.sol::STAKING_DELEGATION_COMPOSE_GAS_LIMIT` = 1500000（描述性背景（context/rationale）：冷态实测 371,197，见上表）），须覆盖既有 deposit 主体 + 委托段（恢复签名者 + 有界 `delegateBySig`，后者由 staker 常量 `DELEGATION_GAS_CAP` 封顶）。预算须先覆盖既有 deposit 段；低于 deposit 段需求时整笔 compose 在 executor 侧 OOG、队列 pin，形态与 legacy 路径相同；委托段 gas 不足被 try/catch 吸收（fail-soft）：降级形态是「质押成功、委托缺席」（emit `OmnichainMemecoinDelegationFailed`），不 pin 队列、不走 settle 兜底——与上方 legacy 路径 compose OOG 形态（恒 OOG、队列 pin）不同。owner 调参入口 `setDelegationGasLimit(uint128)`（必须 > 0，emit `SetDelegationGasLimit`）；既有 `setGasLimits` / `oftReceiveGasLimit` / `omnichainStakingGasLimit` 不变，legacy 路径费用不变。

部署/升级顺序：interoperation 为构造器部署（非可升级），委托行为以新部署代际发布（部署脚本新增常量与构造器实参）；**任何源链发送 256 字节委托帧之前，治理链 staker（UUPS）必须先升级/重部署**——（描述性背景（context/rationale）：旧 staker 对非 64 字节内层 revert `MalformedComposeMsg`（CEI 回滚、队列 pin、重试恒失败），消息滞留 endpoint 队列直到受益人经 §3.13.1 `settlePendingCompose` 释放裸币）。顺序：先治理链 staker，后各源链 interoperation。

边界（自伤 forge 路径的不可信 `asset()` 消耗面）：staker deposit 分支的 `asset()` STATICCALL 位于协议发送端恒编码真实 `verse.yieldVault` 的正向路径，故正常跨链 staking 不可达不可信 vault；但持币人经 permissionless OFT `send` 自伤伪造（命名任意有 code 合约为 vault word）可达——此时被命名合约的 `asset()` 在 EIP-150 下经 STATICCALL 最多转发 63/64 剩余 gas、可耗尽后以 OOG 失败。该面**不可由任何静态 gas 快照给出上界**（消耗由被命名合约控制），已作为自伤类边界记录于 §3.13.1「命名 vault 有 code 但 `asset()` 不可读」条目；恢复面不受损（`settlePendingCompose` 从不读 vault word、恒 `_transferOut` push）。脚本默认预算的余量覆盖正向路径（vault 协议控制，`asset()` 恒为真实 vault 的轻量 view）；该自伤对抗面不构成跨用户风险（自伤发送者只能困住自己的钱），故最小推荐值不为该面额外上调，部署方亦不应据此下调。

## 4. 治理周期相关操作语义

- `finalizeCurrentCycle()` 是对外开放入口，时间到即可执行，不要求 `onlyGovernance`。
- `syncTreasuryBalance()` 是对外开放的整额对账入口，把当前周期 treasury ledger 重设为 `max(governor 实际托管余额 - 上一周期未领 reward 储备, 0)`；synced 值由真值确定性导出，调用者无法控制，不转移 token，不要求 `onlyGovernance`。
- `claimReward()` 是用户自领入口，以 `msg.sender` 为 reward owner，不要求 `onlyGovernance`。
- `accumCycleVotes()`、token 注册/注销、reward ratio 修改等由 governor 路径调用（`onlyGovernance`）。

## 5. 观察与告警建议（最小集）

- 阶段机：`ChangeStage` + `RegisterMemeverse`
- 资金分发：`RedeemAndDistributeFees`、`OFTProcessed`
- 跨链 staking：`OmnichainMemecoinStaking`、`OmnichainMemecoinStakingProcessed`；委托帧结果 `OmnichainMemecoinDelegated` / `OmnichainMemecoinDelegationFailed`（fail-soft——Failed 仅表示委托缺席，质押已结算、帧不回滚，告警不触发 settle 动作）
- 兜底结算（compose 失败人工重试，§3.13）：`ComposeSettled`（YieldDispatcherUpgradeable）/ `StakingComposeSettled`（OmnichainMemecoinStakerUpgradeable）
- 畸形 compose 消费：`ComposeRejected(guid, token, amount)`——不可结算的 compose payload 被消费（置 `Settled`、不结算）的信号，用于监控发送端畸形/自伤消息与对账。两个 composer 同签名发出：`YieldDispatcherUpgradeable`（畸形内层 composeMsg 解析失败，或干净可解析帧 receiver == dispatcher 自身地址的自引用帧——见 §3.13 自引用类）与 `OmnichainMemecoinStakerUpgradeable`（64 字节帧 receiver word 高位脏；256 字节委托帧 receiver word 高位脏时同样被 `ComposeRejected` 消费）。receiver 非自引用的内容可解析 >64 帧不触发 ComposeRejected：dispatcher 正常结算（发正向/兜底事件），staker 对守卫集合外的内层长度 revert `MalformedComposeMsg`（无事件、槽 None；守卫集合为 {64, 256}；256 字节委托帧其余走 fail-soft 委托处理、不消费，见 §3.5）。
- 配置变更：Launcher/Hook/RegistrationCenter 的 `Set*` 事件

## 6. EVM 兼容性要求

- 部署链必须支持 **Cancun 硬分叉（EIP-1153 transient storage）** 或更新版本（Prague）。
- 编译目标：`foundry.toml` 中 `evm_version = "prague"`，`pragma solidity ^0.8.35`。编译器对 `transient` 关键字生成 `tload`/`tstore` 操作码，部署到 pre-Cancun 链上将导致所有涉及 `nonReentrant` 修饰符的函数直接 `invalid opcode` 回退。
- 受影响合约及使用点：
  - `ReentrancyGuardTransient.nonReentrant`（`ReentrancyGuardTransient.sol`：ERC-7201 namespaced transient boolean slot）
  - `TokenHelper._transferOut`（`src/common/token/TokenHelper.sol::_transferOut`）
  - `MemeverseLauncherUpgradeable` 继承 `TokenHelper`（`src/verse/MemeverseLauncherUpgradeable.sol`）
  - `POLendUpgradeable` 直接继承 `ReentrancyGuardTransient`（`src/polend/POLendUpgradeable.sol`）
  - `POLSplitterUpgradeable` 直接继承 `ReentrancyGuardTransient`（`src/polend/POLSplitterUpgradeable.sol`）
  - `MemeverseUniswapHookUpgradeable` 直接继承 `ReentrancyGuardTransient`（`src/swap/MemeverseUniswapHookUpgradeable.sol`）
  - `MemeverseYTFlashSwapRouter` 直接继承 `ReentrancyGuardTransient`（`src/swap/MemeverseYTFlashSwapRouter.sol`，`swapPOLForExactYT` / `swapExactYTForPOL` 入口 `nonReentrant`）
- 行业对齐：项目直接采用 OpenZeppelin v5.5+ 的 `ReentrancyGuardTransient`（`ReentrancyGuardTransient.sol`）作为统一重入保护；OZ 同样声明 "This variant only works on networks where EIP-1153 is available"。
- `[未知]` 不在此文档范围内的目标链 Cancun 支持状态，需由部署方在部署前确认。

## 7. 确定性边界

- `[未知]`：生产环境 keeper 调度频率、告警阈值、重试策略、密钥托管方案，不在仓库代码内。
