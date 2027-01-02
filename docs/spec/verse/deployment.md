# Memeverse 部署拓扑与初始化事实

## 1. 说明

本文记录当前“代码可证”的部署与初始化关系。
标签语义与声明状态见 [docs/ARCHITECTURE.md §2.2](../../ARCHITECTURE.md#22-规范文本与代码引用校验)。

## 2. 顶层部署拓扑（按合约角色）

### 2.1 基础常驻组件

- `LzEndpointRegistry`：`chainId -> endpointId` 映射注册表。
- `MemeverseRegistrationCenterUpgradeable`：中心链注册入口与 fan-out；现为 UUPS（`ERC1967Proxy`）部署，基于 LayerZero upgradeable OApp 基座（`OAppUpgradeable`，remapping `@layerzerolabs/oapp-evm-upgradeable/=lib/devtools/packages/oapp-evm-upgradeable/`），`lzEndpoint` 烧入 implementation 构造器。
- `MemeverseRegistrarAtLocal`（中心链，constructor 部署）或 `MemeverseRegistrarOmnichainUpgradeable`（远端链，UUPS 两步部署：implementation 烧入 immutable 四元组、ERC1967Proxy 携 `initialize(owner)` 落 `SALT_MEMEVERSE_REGISTRAR` 家族地址，gas 调度经 `setRegistrationGasLimit` 设置）：注册执行层。
- `MemeverseLauncherUpgradeable`：verse 生命周期与资金总编排；当前为 `IOutrunDeployer` CREATE3 部署的 `ERC1967Proxy + UUPS` proxy。
- `MemeverseLaunchImpl`：launch 生命周期 delegatecall sibling；Launcher facade 经 `delegatecall` 调用的纯逻辑合约，与 Launcher 共享同一 ERC-7201 storage namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct，在 proxy storage 上下文执行 registerMemeverse / genesis / preorder / `changeStage` stage dispatcher / 治理组件部署编排。本身非 proxy（无 `Initializable`、无自身 storage），部署期由 owner `setLaunchImpl` 接线。
- `MemeverseSettlementImpl`：settlement / claim / fee 分发 delegatecall sibling；与 Launcher 共享同一 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct，在 proxy storage 上下文执行 fee 收集/分发（redeem fee 捕获、POL burn、executor reward 拆分、同链/跨链分发）、refund / refundPreorder / claimNormalYT / claimNormalFees / claimUnlockedPreorderMemecoin / `redeemAndDistributeFees`、Locked→Unlocked 解算编排（`unlockFromLocked`）、post-unlock 公开 swap 保护。本身非 proxy、无自身 storage，部署期由 owner `setSettlementImpl` 接线。
- `MemeverseLiquidityImpl`：bootstrap 流动性 / POL mint / LP 赎回 delegatecall sibling；与 Launcher 共享同一 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct，在 proxy storage 上下文执行主池+三辅助池创建、preorder settlement 接线、residual 处置、`mintPOLToken`、`redeemAuxiliaryLiquidity`、`settleLeveragedAuxiliaryLiquidity`、`redeemMemecoinLiquidity`、LP helper。本身非 proxy、无自身 storage，部署期由 owner `setLiquidityImpl` 接线。
- `MemeverseFeePreviewReader`：fee 预览独立 view 合约（genesis maker fee 预览、fee 分发 LayerZero fee 报价）；通过 immutable `PROXY` staticcall proxy getter 读状态，不绑名域、不被 delegatecall、不改 proxy storage。构造注入 proxy 地址，部署期由 owner `setFeePreviewReader` 接线。
- `MemeverseExitHelper`：无状态、不可升级的 post-unlock 退出一键外围合约（`src/verse/MemeverseExitHelper.sol`）；构造注入 immutable `LAUNCHER`（Launcher proxy）。调用 `getMemeverseByVerseId` / `getLauncherContracts` 解析当前接线，拉取调用者授权转入的三类辅助池 LP、PT、POL，经 `MemeverseSwapRouter` 撤三辅助池；PT 仅在 `previewPTToUAsset` 非零时调用 `redeemPT`，零输出 dust 直接退回调用者；POL 先授权 Launcher proxy 再调用 `redeemMemecoinLiquidity(unwrap=true)`（`MemePol.burn` 扣 helper 对 Launcher 的 allowance）；以 `minUAssetOut` / `minMemecoinOut` / `deadline` 做端到端保护后把 uAsset 与 memecoin 增量转回调用者；不持有状态、不承接用户上下文领取（`claimNormalYT` / `claimNormalFees` / `redeemAuxiliaryLiquidity` / `redeemYT` 仍由用户直接调用 Launcher / POLSplitter）。
- `MemeverseProxyDeployer`：per-verse clone/proxy 部署器。
- `YieldDispatcherUpgradeable`：收益 OFT compose 分发器。
- `MemeverseOmnichainInteroperation` + `OmnichainMemecoinStakerUpgradeable`：跨链 staking 路径；staker 现为 UUPS（`ERC1967Proxy`）部署，interoperation 仍为构造部署。
- `MemeverseUniswapHookUpgradeable` + `MemeverseSwapRouter`：swap/liquidity 核心与外围；`hookProxy`（真正的 v4 hook 地址）与 `hookImplementation` 同为部署脚本返回的 first-class deployment artifact。
- `lpTokenImplementation`：per-pool LP token clone 模板，是部署脚本返回的 first-class deployment artifact。
- `SwapFacet` / `DynamicFeeFacet` / `SettlementFacet`：hook 的 3 个 delegatecall facet（callback logic / dynamic fee state / preorder settlement），是部署脚本返回的 first-class deployment artifact。

- `GenesisCredit` / `GenesisCreditDistributor`：独立空投两件套经 `script/DeployGenesisCreditAirdrop.s.sol` 以 `IOutrunDeployer` CREATE3 部署（salt `GenesisCredit:crUUSD` 与 `GenesisCreditDistributor` + 显式正值 `DEPLOYMENT_NONCE`），不依赖 `UUSD`、`POLendUpgradeable` 或任何注册表；Season 1 仅白名单 Ethereum Sepolia（11155111）与 Base Sepolia（84532），部署期完成 peer / mintCap / 活动与凭证池配置并只读续跑不覆盖既有 pause/root，空投领券与空 sink 集 mint 可立即运行，产品对接另走单向 `wire-credit`。部署时序、空投激活与产品接线 runbook 见 [operations.md §3.12](../../operations.md#312-genesiscredit-冷启动运维)。
- `GenesisCreditDistributor`：每链单例、不可升级的多币种 Credit 分发器（`MerkleCampaign` + `VoucherPool`）；仅由独立空投脚本（`DeployGenesisCreditAirdrop` / `deploy.sh claim` / `MemeverseScript` `BATCH=claim`）或手动经 `OutrunDeployer` CREATE3 部署（salt 见 §6 条目），不由 `MemeverseScript` `core` 批次部署，不依赖 `POLendUpgradeable`。独立空投脚本路径在部署期即完成 `mintCap` 与 `MerkleCampaign(1)`（`11155111` 另含 `VoucherPool(1)`）创建，同 nonce 续跑只读校验且对任何 `mintCap`/`peer` 漂移（含撤销清零）fail-closed 不覆写；手动部署时活动/池与 `setMintCap` 授权由多签在部署后按链配置。

### 2.2 实现合约与按 verse 实例化组件

- 实现合约（模板）：
 - `Memecoin`、`MemePol`、`MemecoinYieldVault`
 - `MemecoinDaoGovernorUpgradeable`、`GovernanceCycleIncentivizerUpgradeable`
- 按 `verseId(uniqueId)` 实例化：
 - memecoin/POL/yieldVault：最小代理（cloneDeterministic）
 - governor/incentivizer：`ERC1967Proxy + Create2`

以上为当前实现。

## 3. 初始化与依赖顺序（代码路径）

### 3.1 注册阶段

注册阶段的 launcher 侧 7 步执行序列（权限校验、deployer 部署并初始化 memecoin/POL、`setPeer`、verse 基础信息与反向索引、`POLendUpgradeable.registerLendMarket`、`RegisterMemeverse`、后续 `setExternalInfo`）见 [docs/spec/verse/registration-details.md](registration-details.md#10-launcher-侧执行顺序) §10。

`POLendUpgradeable.registerLendMarket` 使用当前默认 `interestRate / leveragedDebtFactor`，其中 `leveragedDebtFactor` 已在初始化与 setter 侧受 `uint128.max * 1e18` 技术上限约束。

以上为当前实现。

### 3.2 `Genesis -> Locked` 时的部署动作

1. launcher 判断是否达标并进入 `_deployAndSetupMemeverse`
2. 若 `getTotalLeveragedDebt(verseId) > 0`，launcher 调用 `POLendUpgradeable.finalizeLeveragedGenesis(verseId)`
3. launcher 调用 `POLSplitterUpgradeable.initializeVerse`
4. launcher 在主池建池后把主池实际 `uAsset` / POL raw 写入 `POLSplitterUpgradeable.recordPTBackingRatio(...)`
5. launcher 调用 `POLSplitterUpgradeable.split(...)` 产出 PT/YT，并把杠杆侧初始 YT 转给 `POLendUpgradeable`
6. launcher 按 POLendUpgradeable 四池模型创建 `memecoin/uAsset` 主池与 `POL/uAsset`、`PT/uAsset`、`PT/POL` 三个辅助池，必要时通过 `hook.executePreorderSettlement(...)` 完成 preorder 结算；建池调用 `createPoolAndAddLiquidity(..., bool disableDynamicFee)` 逐池定型费率模式——主池传 `false`（动态费率），三个辅助池传 `true`（静态费率：费率恒为 `max(FEE_BASE_BPS, launchFeeBps(t))`，动态分量关闭），模式经 `MemeverseUniswapHookUpgradeable.sol::authorizePoolInitialization` 授权、`SwapFacet.sol::beforeInitializeLogic` 建池交易内落盘，不可变、无 setter
7. 若治理链是本链：
 - deployer 部署并初始化 `yieldVault/governor/incentivizer`
 - governor 与 incentivizer 经 `Create2 + ERC1967Proxy` 同 salt 不同 init code 部署、同交易内 governor 先 `initialize`（带 incentivizer 地址）后 incentivizer `initialize`（带 governor 地址）解开互引循环；同 salt 无碰撞前提、`_unsafeAllowUninitialized` 语义与互引序详见 [upgradeability.md §4](../upgradeability.md#4-proxy--deployer-假设仅限代码可证)
 - `yieldVault.initialize` 的参数清单与虚拟资产缓冲（`virtualAssets`）的语义见 [docs/spec/governance/governance-yield-details.md](../governance/governance-yield-details.md#41-虚拟资产缓冲virtualassets) §4.1；本链分支由 `MemeverseLaunchImpl.sol::_deployGovernanceComponents` 经 `MemeverseLauncherLib.virtualAssetsBuffer(minTotalFund, fundBasedAmount)` 计算后传入 `initialize` 的 `_virtualAssets` 形参，`ZeroVirtualAssets`（`MemecoinYieldVault.sol::initialize`）与 `VirtualAssetsTooLow`（`MemeverseLauncherUpgradeable.sol::setFundMetaData`）双重强制 > 0。
8. 若治理链非本链：
 - 仅预测 `yieldVault/governor/incentivizer` 地址，不在本链初始化；时序前提：该预测地址在治理链同名 verse Locked 前无代码——期间非治理链跨链 fee 送达该地址将在 `_settleToContract` 的直接调用处 fail closed（MEMECOIN：`asset()` 空返回 ABI-decode 回滚；UASSET：`_safeApprove` 后 void `receiveTreasuryIncome` 的编译期 extcodesize 检查回滚），整笔交易回滚并保持可重试（fail-closed 滞留 dispatcher，治理链落码后 `settlePendingCompose` 结清，见 [operations.md §3.13](../../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)）

以上动作发生在同一笔 `changeStage` 交易内；任一步失败都会回滚整笔 `Genesis -> Locked` 迁移。
进入该部署路径前，普通创世与杠杆创世受聚合资金上限约束（预检条件与 preorder 口径排除见 [polend/genesis.md §3](../polend/genesis.md#3-成功门槛与杠杆上限)）。

以上为当前实现。

## 4. 关键部署依赖事实

- Launcher 配置 router / hook 时的 set-time 三重校验与 write-once 语义见 [docs/spec/invariants.md](../invariants.md#inv-04-启动结算必须走显式-launcher---hook-结算路径) INV-04；`Genesis -> Locked` 执行建池前会做 launch-time preflight 复核，避免配置漂移到运行建池时才失败。
- `Genesis -> Locked` 的 bootstrap 流动性部署由 `MemeverseLaunchImpl`（`src/verse/MemeverseLaunchImpl.sol::_deployLiquidity`）经 `delegatecall` 委托 `MemeverseLiquidityImpl`（`src/verse/MemeverseLiquidityImpl.sol::deployBootstrapLiquidity` / `src/verse/interfaces/IMemeverseLiquidityImpl.sol::deployBootstrapLiquidity`）。sibling 与 Launcher facade 共享同一 ERC-7201 namespace `outrun.storage.MemeverseLauncher` 与 `IMemeverseLauncherStorage` struct，在 proxy storage 上下文执行；sibling 地址由 owner `setLiquidityImpl` 配置（`src/verse/MemeverseLauncherUpgradeable.sol::setLiquidityImpl`），未配置时 `Genesis -> Locked` 回退 `LiquidityImplNotSet`。
- fee 分发的 delegatecall 委托路径：Launcher facade `::redeemAndDistributeFees`（`src/verse/MemeverseLauncherUpgradeable.sol::redeemAndDistributeFees`）与 `changeStage` 的 Locked→Unlocked 分支（`::unlockFromLocked`）经 `delegatecall` 委托 `MemeverseSettlementImpl`（`src/verse/MemeverseSettlementImpl.sol::collectAndDistributeFees` / `::unlockFromLocked`）。sibling 地址由 owner `setSettlementImpl` 配置（`src/verse/MemeverseLauncherUpgradeable.sol::setSettlementImpl`），未配置时 delegatecall 前置点回退 `SettlementImplNotSet`。sibling 与 Launcher 共享同一 ERC-7201 namespace 与 struct，在 proxy storage 上下文执行。
- `polend` 与 `polSplitter` 都是 Launcher proxy 初始化写入的必需接线，当前代码不存在 unset 或运行中换地址路径。注册、创世部署、fee preview/claim、unlock settlement 都直接依赖这两个固定地址。
- 具体接线语义：
  - `polend`：注册时 `registerLendMarket`，部署时 `finalizeLeveragedGenesis`，Locked governor PT fee 预兑付时 `preRedeemPTFee`，unlock settlement 时按需 `executeGlobalSettlement`
  - `polSplitter`：部署时 `initializeVerse`、`recordPTBackingRatio`、`split`，normal/gov PT fee preview 时 `previewPTToUAsset`，settled 后 PT 兑现时 `redeemPT`，unlock settlement 时 `settle`
- `launcher` 由 hook `initialize` 一次性固化（initializer write-once），不可 retarget；与 launcher 侧 `setMemeverseUniswapHook` write-once 对称。
- 部署 runbook 注意（write-once 固有代价）：广播 hook proxy 部署（`initialize` 绑定 `launcher_`）前，必须确认 `MEMEVERSE_LAUNCHER` env var 解析为预期的**已部署** launcher proxy——部署脚本 `script/DeployMemeverseHookProxy.s.sol::run()`（内部 `_run(uint256)`）仅校验该 env `!= 0`，未校验 `code.length` 或 launcher 身份；`initialize` 后若绑错地址（EOA / 错误合约），hook 的所有 `onlyLauncher` 流程（`executePreorderSettlement` / `setPublicSwapResumeTime`）永久失效，UUPS `_initialized` 已置 `1` 锁定、无链上恢复路径（引入 rescue 会重新打开 hook retarget 攻击面）。兜底检测点：launcher 侧 `MemeverseLauncherUpgradeable.sol::setMemeverseUniswapHook` 的 back-pointer 校验 `hook.launcher() == address(this)` 在 launcher 配线时 revert，暴露 hook 侧 binding 错配，须在 launcher 打开 registration 前完成该项配线以触发该校验。
- Launcher 与所有直接继承 `ReentrancyGuardTransient` 的合约（`TokenHelper`、`POLendUpgradeable`、`POLSplitterUpgradeable`、`MemeverseUniswapHookUpgradeable`、`MemeverseYTFlashSwapRouter`）依赖 EIP-1153 transient storage（`tload`/`tstore` 操作码），编译目标 `evm_version = "prague"`。部署链必须支持 Cancun 或更新硬分叉，否则 `nonReentrant` 修饰符将导致 `invalid opcode` 回退。见 [docs/operations.md](../../operations.md#6-evm-兼容性要求)。
- 跨链分发与 staking 的 gas 参数来自 launcher/interoperation 的可配置 gas limits。
- `MemeverseProxyDeployer.quorumNumerator` 仅影响后续新部署 governor 初始化，不回溯既有实例。
- composer 系与 token/registration 部署函数（`MemeverseScript._deployYieldDispatcher` / `_deployOmnichainMemecoinStaker` / `_deployMemeverseOmnichainInteroperation` / `_deployImplementation` / `_deployMemecoinPOLImplementation` / `_deployRegistrationCenter` / `_deployMemeverseRegistrar`）对各自烘焙进 immutable/构造参数的值前置 require 非零（并集，非每个函数全查）：`localEndpoint` 于 6 个函数（`_deployYieldDispatcher` / `_deployOmnichainMemecoinStaker` / `_deployImplementation` / `_deployMemecoinPOLImplementation` / `_deployRegistrationCenter` / `_deployMemeverseRegistrar`，错误串 `ZERO_LOCAL_ENDPOINT`）、`MEMEVERSE_LAUNCHER` 于 `_deployYieldDispatcher`（`ZERO_MEMEVERSE_LAUNCHER`）、`PROTOCOL_TREASURY` 于 `_deployYieldDispatcher`（`ZERO_PROTOCOL_TREASURY`）、`OMNICHAIN_MEMECOIN_STAKER` 于 `_deployMemeverseOmnichainInteroperation`（`ZERO_OMNICHAIN_MEMECOIN_STAKER`）、CREATE3 部署器 `OUTRUN_DEPLOYER` 于 `_deployYieldDispatcher` / `_deployMemeverseOmnichainInteroperation` / `_deployOmnichainMemecoinStaker` / `_deployRegistrationCenter`（`ZERO_OUTRUN_DEPLOYER`）；零配置部署在部署期失败；`YieldDispatcherUpgradeable` 与 `OmnichainMemecoinStakerUpgradeable` 现为 UUPS（`ERC1967Proxy`）部署、构造器零参检查迁入 `initialize`（dispatcher 对 owner / localEndpoint / memeverseLauncher / protocolTreasury 四地址非零校验；staker 对 initialOwner / _localEndpoint 具名零检查），`MemeverseOmnichainInteroperation` 仍为构造部署、自身对 immutable 参数 revert `ZeroAddress()`；独立空投脚本 `_deployStandaloneSeason1Airdrop` 前置 `OUTRUN_DEPLOYER != address(0)`（`ZERO_OUTRUN_DEPLOYER`）、`OWNER != address(0)`（`ZERO_OWNER`）、本链 endpoint / peer EID 非零与合法链白名单（11155111 / 84532），并要求显式正值 `DEPLOYMENT_NONCE`（`CLAIM_DEPLOYMENT_NONCE_REQUIRED`）；`_deployRegistrationCenter` 同 dispatcher 模式改为 impl + ERC1967Proxy 两步 CREATE3 部署（impl 构造参数含 `_lzEndpoint`，deploy+initialize 经 proxy constructor data 原子完成，镜像 `_deployYieldDispatcher`）；registrar 侧合约守卫是该路径唯一的零参防御——脚本侧 `_deployMemeverseRegistrar` 仅前置 `ZERO_LOCAL_ENDPOINT`，不检查 `_memeverseLauncher` 入参，`MemeverseRegistrarAbstract.sol::constructor` 的具名零检查（revert `ZeroAddress()`，两个叶子 registrar 继承同一守卫）同时兜底不经脚本、直接链上构造的零参部署。
- 五个 per-verse implementation artifact（Memecoin / MemePol / MemecoinYieldVault / MemecoinDaoGovernorUpgradeable / GovernanceCycleIncentivizerUpgradeable 的 implementation）的部署函数（`MemeverseScript.s.sol::_deployImplementation` / `::_deployMemecoinPOLImplementation` / `::_deployMemecoinGovernorImplementation`）在 CREATE3 部署后断言实际地址 == 对应 env pin（错误串 `*_DEPLOY_MISMATCH` 族，同型于 `REGISTRY_DEPLOY_MISMATCH`）；其被 `MemeverseProxyDeployer` 构造烧入的五个指针另受 readiness 码检 + 身份读回覆盖，检查项全集唯一权威见 [docs/operations.md §3.9.7](../../operations.md#397-升级后-readiness-checks)。

## 5. Launcher 原生 gas dust 边界

- `MemeverseLauncherUpgradeable.removeGasDust(address receiver)` 是 owner-only 运维清理入口，用于转出 Launcher 合约上的 native balance。
- 该余额不是用户可 claim 资金，且与 `RegistrationCenter` gas dust 是不同边界。
- 目标边界：`redeemAndDistributeFees` 要求 `msg.value` 精确等于 required fee；本地分发、无跨链要求或无 fee 分发时 required fee 为 `0`。精确 native payment 下，费用分发不应产生预期 Launcher dust。
- 无 fee 分发时，`redeemAndDistributeFees` 在返回零值前必须拒绝非零 `msg.value`，避免误带 native value 留作 Launcher dust。
- `removeGasDust` 的 `receiver` 经共享出口 `TokenHelper.sol::_transferOut` 的 native 分支零地址守卫，`receiver == address(0)` 时 revert `NativeTransferToZeroAddress`，滞留 native 不存在送入零地址的入口。

## 6. CREATE3 UUPS proxy 部署顺序

`IOutrunDeployer.getDeployed(deployCaller, salt)` 的 `deployCaller` 是后续实际调用 `deploy(...)` 的 CREATE3 命名空间，不是 `initialize(...)` 使用的 `initialOwner`。二者可以相同，但部署脚本拆分这两个概念：`deployCaller` 控制地址预测/部署命名空间，`initialOwner` 控制 proxy 初始化后的 owner 与 UUPS 升级权限。

**部署模式**

脚本支持两种部署模式：

- **单角色部署**（`deployCaller == initialOwner`，如同一 EOA 既部署又持有 owner）：脚本在部署过程中直接写入 `setFundMetaData`，并部署三个 delegatecall sibling `MemeverseLaunchImpl` / `MemeverseSettlementImpl` / `MemeverseLiquidityImpl` 与独立 view 合约 `MemeverseFeePreviewReader`，再调用 `launcher.setLaunchImpl(...)` / `launcher.setSettlementImpl(...)` / `launcher.setFeePreviewReader(...)` / `launcher.setLiquidityImpl(...)` 接线。四个 setter 彼此无顺序依赖；该顺序仅对齐当前部署脚本与 WARNING 文案。部署期 readiness 不再对这四个 sibling 指针做代码存在检查；四者接线完成后再打开 registration。
证据：`script/MemeverseScript.s.sol:_deployMemeverseLauncher, _setMemeverseLauncherFundMetaData`；`src/verse/MemeverseLauncherUpgradeable.sol::setLaunchImpl`、`::setSettlementImpl`、`::setFeePreviewReader`、`::setLiquidityImpl`
- **双角色部署**（`deployCaller != initialOwner`，如 DevOps 负责部署、multisig 持有 owner）：脚本部署 proxy 并执行 `initialize`，但跳过 `setFundMetaData` 与 launch/settlement/fee-preview/liquidity 四个 setter 写入。`initialOwner` 必须在单独交易中调用 `launcher.setFundMetaData(...)`、`launcher.setLaunchImpl(...)`、`launcher.setSettlementImpl(...)`、`launcher.setFeePreviewReader(...)`、`launcher.setLiquidityImpl(...)`，完成后才能打开 registration。脚本在检测到双角色部署时输出 console 警告。
证据：`script/MemeverseScript.s.sol:_deployMemeverseLauncher`（条件跳过 + 警告 log，文案为 `"WARNING: deployCaller(%s) != initialOwner(%s) -- fund metadata, launchImpl, settlementImpl, feePreviewReader and liquidityImpl must be set by initialOwner"`）

`MemeverseLauncherUpgradeable`、`POLendUpgradeable`、`POLSplitterUpgradeable` 由 `script/MemeverseScript.s.sol` 部署，不进 hook 的 `DeploymentResult`；`lpTokenImplementation`、3 facet（`SwapFacet`/`DynamicFeeFacet`/`SettlementFacet`）、`MemeverseUniswapHookUpgradeable` 的 implementation 与 proxy 由 `script/DeployMemeverseHookProxy.s.sol` 部署，全部使用同一 `DEPLOYMENT_NONCE` 派生各自 salt。后者输出的 `DeploymentResult` 必须把 `hookImplementation`、`hookProxy`、`lpTokenImplementation`、`swapFacet`、`dynamicFeeFacet`、`settlementFacet` 这 6 个地址作为 first-class fields 返回。其中 `hookProxy` 是真正的 v4 hook 地址，不能只把 lpToken/facet 当作内部临时地址。

本节（表与其后各拓扑条目）是所载 artifact 的 proxy / implementation salt label 与 canonical 地址的唯一事实表（operations.md §3.9.1 升级表中同名列以本表为准）。
salt label 未在本节记载、由 `script/MemeverseScript.s.sol` 部署的 artifact——五个 per-verse implementation（`Memecoin` / `MemePol` / `MemecoinYieldVault` / `MemecoinDaoGovernorUpgradeable` / `GovernanceCycleIncentivizerUpgradeable`）、`MemeverseRegistrationCenter` 的 proxy 与 implementation、`LzEndpointRegistry`、`MemeverseRegistrar`、`MemeverseOmnichainInteroperation`、`MemeverseUniswapHookLens`、`MemeverseSwapRouter`、`MemeverseYTFlashSwapRouter`、`UniswapV4PoolManager`（固定 nonce 1）——以 `script/MemeverseScript.s.sol` 顶部 `SALT_*` 常量声明区为唯一真相源，不在本节复述。

| 合约 / artifact | Proxy salt label | Implementation / helper salt label | Canonical address |
| --- | --- | --- | --- |
| `MemeverseLauncherUpgradeable` | `MemeverseLauncher` | `MemeverseLauncherImplementation` | `getDeployed(deployCaller, launcherSalt)` 返回的 Launcher proxy |
| `POLendUpgradeable` | `POLend` | `POLendImplementation` | `getDeployed(deployCaller, polendSalt)` 返回的 `POLendUpgradeable` proxy |
| `POLSplitterUpgradeable` | `POLSplitter` | `POLSplitterImplementation` | `getDeployed(deployCaller, polSplitterSalt)` 返回的 `POLSplitterUpgradeable` proxy |
| `lpTokenImplementation` | N/A | `MemeverseUniswapLPTokenImplementation` | `DeploymentResult.lpTokenImplementation` |
| `SwapFacet` | N/A | `MemeverseSwapFacet` | `DeploymentResult.swapFacet` |
| `DynamicFeeFacet` | N/A | `MemeverseDynamicFeeFacet` | `DeploymentResult.dynamicFeeFacet` |
| `SettlementFacet` | N/A | `MemeverseSettlementFacet` | `DeploymentResult.settlementFacet` |
| `MemeverseUniswapHookUpgradeable` | mined（见下注） | `MemeverseUniswapHookImplementation` | proxy = `DeploymentResult.hookProxy`（真正 v4 hook 地址）；impl = `DeploymentResult.hookImplementation` |
| `MemeverseReferralRegistryUpgradeable` | `MemeverseReferralRegistryProxy` | `MemeverseReferralRegistryImplementation` | `script/DeployReferralRegistry.s.sol::predictRegistryProxy(outrunDeployer, deployerNamespace, nonce)` 返回的 ERC1967Proxy（Registry 地址；= `getDeployed(deployerNamespace, keccak256(abi.encodePacked(SALT_SEED_REGISTRY_PROXY, nonce)))`）；impl 同 `::predictRegistryImplementation(...)` |
| `GenesisCredit` | N/A（非 proxy） | `GenesisCredit:crUUSD`（`SALT_AIRDROP_CREDIT_UUSD`） | `OutrunDeployer.getDeployed(deployer, keccak256(abi.encodePacked("GenesisCredit:crUUSD", nonce)))`；脚本日志 `SEASON1_CREDIT`（本体即 `GenesisCredit`，无 proxy / implementation 拆分） |
| `GenesisCreditDistributor` | N/A（非 proxy） | `GenesisCreditDistributor`（`SALT_GENESIS_CREDIT_DISTRIBUTOR`；由独立空投脚本 `DeployGenesisCreditAirdrop` / `MemeverseScript` `BATCH=claim` 经 `GenesisCreditAirdropBase` 使用） | `OutrunDeployer.getDeployed(deployer, keccak256(abi.encodePacked("GenesisCreditDistributor", nonce)))`；脚本日志 `SEASON1_GENESIS_CREDIT_DISTRIBUTOR`（本体即 distributor，无 proxy / implementation 拆分） |

> 注：`MemeverseUniswapHookUpgradeable` proxy salt 经 mining 搜索以满足 v4 hook flag（`(uint160(addr) & 0x3fff) == 0x28cc`），salt = `keccak256(abi.encodePacked("MemeverseUniswapHookProxy", nonce, i))`。`i` 由 `_selectProxySalt` 按链上 eligibility 选取（须 flag 命中；最终地址空且对应 CREATE3 中间槽未消耗 → 选用并 fresh 部署；最终地址有代码但 implementation 非本 nonce 预期 hook → 跳过该候选；完整同配置 same-nonce 部署 → 复用；CREATE3 已消耗，或同 hook 配置/codehash 冲突 → revert）。**部署选中地址**须用完整 `getPredictedProxy(..., nonce, hookOwner, hookTreasury, poolManager, hookLauncher, referralRegistry)`；三参数 `getPredictedProxy(..., nonce)` 仅返回首个 flag candidate，不代表部署结果。复现见 `script/DeployMemeverseHookProxy.s.sol::_selectProxySalt`。

> 注：`lpTokenImplementation` 与 3 facet 的 salt 均为 `salt = keccak256(abi.encodePacked(seed, nonce))`，各 `seed` 见 `script/DeployMemeverseHookProxy.s.sol` 的 `LP_TOKEN_IMPL_SALT_SEED` / `SWAP_FACET_SALT_SEED` / `DYNAMIC_FEE_FACET_SALT_SEED` / `SETTLEMENT_FACET_SALT_SEED`（hex 常量解码即上表 salt label 列字符串，本表以脚本常量为唯一真相源）。复现见 `script/DeployMemeverseHookProxy.s.sol::_computeArtifact` / `_deployArtifact`。

> 注：`MemeverseReferralRegistryUpgradeable` 的 proxy / implementation salt 分别为 `keccak256(abi.encodePacked(SALT_SEED_REGISTRY_PROXY, nonce))` 与 `keccak256(abi.encodePacked(SALT_SEED_REGISTRY_IMPLEMENTATION, nonce))`；两 seed 见 `script/DeployReferralRegistry.s.sol` 的 `SALT_SEED_REGISTRY_PROXY` / `SALT_SEED_REGISTRY_IMPLEMENTATION` 常量声明区（hex 常量解码即上表 salt label 列字符串，本表以脚本常量为唯一真相源）。复现见 `script/DeployReferralRegistry.s.sol::_predict` / `::predictRegistryProxy` / `::predictRegistryImplementation`。

部署顺序：
证据：`script/MemeverseScript.s.sol:_deployPOLend, _deployMemeverseLauncher, _deployPOLSplitter`

1. 用同一个 `deployCaller` 命名空间通过 `getDeployed` 预测 Launcher、`POLendUpgradeable`、`POLSplitterUpgradeable` proxy 地址。
2. `_deployPOLend(nonce)`：部署 POLendUpgradeable implementation（salt = `POLendImplementation + nonce`），用预测的 Launcher 和 POLSplitterUpgradeable 地址构建 proxy creation code，部署 POLendUpgradeable proxy（salt = `POLend + nonce`）。
3. `_deployMemeverseLauncher(nonce)`：部署 Launcher implementation（salt = `MemeverseLauncherImplementation + nonce`），用预测的 POLendUpgradeable 和 POLSplitterUpgradeable 地址构建 proxy creation code，部署 Launcher proxy（salt = `MemeverseLauncher + nonce`）。
4. `_deployPOLSplitter(nonce)`：部署 POLSplitterUpgradeable implementation（salt = `POLSplitterImplementation + nonce`），用已部署的 Launcher 地址构建 proxy creation code，部署 POLSplitterUpgradeable proxy（salt = `POLSplitter + nonce`）。`POLSplitterUpgradeable.initialize` 内部调用 `launcher.polend()` 获取 POLendUpgradeable 地址，因此 Launcher 必须先部署。
5. 部署 `lpTokenImplementation`、3 facet、hook implementation 与 hook proxy，全部写入 `DeploymentResult` 的 6 个 first-class 字段（`hookProxy` 是真正的 v4 hook 地址）。部署顺序、facet `poolManager` 一致性与 `initialize` 绑定的操作流程唯一权威见 [operations.md §3.10](../../operations.md#310-hook--facet-部署流程)。
6. 单角色部署模式下，脚本部署三个 delegatecall sibling `MemeverseLaunchImpl` / `MemeverseSettlementImpl` / `MemeverseLiquidityImpl` 与独立 view 合约 `MemeverseFeePreviewReader` 并分别调用 `launcher.setLaunchImpl(...)` / `launcher.setSettlementImpl(...)` / `launcher.setFeePreviewReader(...)` / `launcher.setLiquidityImpl(...)` 接线（双角色模式跳过，由 `initialOwner` 在单独交易中完成）。
7. 打开 registration 前执行 readiness checks。fund metadata 与 launchImpl readiness 取决于部署模式：单角色部署时脚本已在部署中写入 `setFundMetaData` 与 launch/settlement/fee-preview/liquidity 四个 setter；双角色部署时 `initialOwner` 须在单独交易中调用 `launcher.setFundMetaData(...)`、`launcher.setLaunchImpl(...)`、`launcher.setSettlementImpl(...)`、`launcher.setFeePreviewReader(...)`、`launcher.setLiquidityImpl(...)`。

readiness 检查项全集（依赖 pin、码检、registry 内容探针、`DAY()` 读回等）的唯一权威 runbook 见 [docs/operations.md §3.9.7](../../operations.md#397-升级后-readiness-checks)；本节只保留部署拓扑与顺序事实。

`YieldDispatcherUpgradeable` 的部署拓扑事实：跨链 fee 分发（`MemeverseSettlementImpl.sol::_sendRedeemedFeesCrossChain`）的 OFT `SendParam.to` = 源链 `launcher.yieldDispatcher`，投递到 gov 链，负载性前提为「源链 `launcher.yieldDispatcher` == gov 链上真实部署的 YieldDispatcherUpgradeable 地址」。部署脚本经 CREATE3 两步部署（`script/MemeverseScript.s.sol::_deployYieldDispatcher`）：implementation 用 salt `SALT_YIELD_DISPATCHER_IMPLEMENTATION = "YieldDispatcherImplementation"`，ERC1967Proxy 用 `SALT_YIELD_DISPATCHER = "YieldDispatcher"` + initialize calldata；CREATE3 地址 = f(OutrunDeployer, deployer, salt) 与 creationCode 无关，各链同址三元组前提（OutrunDeployer 跨链同址 ∧ deployer/broadcaster 跨链同址 ∧ nonce 同）保持。`initialize` 每链传同一 `PROTOCOL_TREASURY`（各链 env 配同一值），故 `protocolTreasury` 跨链同址；此为部署约定非合约强制（`MemeverseLauncherUpgradeable.sol::setYieldDispatcher` 仅校验非零；`YieldDispatcherUpgradeable.sol::setProtocolTreasury` 仅 owner、非零校验）——`protocolTreasury` 仅存配置面（`initialize` 参数 + owner setter + `ProtocolTreasuryChanged` 事件），跨链不同址已无资金后果：no-code receiver 帧不做前置 code 检查，在 `_settleToContract` 直接调用处 fail closed（整笔回滚、帧保持可重试）、不转账，无协议费改道面。

token 层（memecoin/POL）跨链同址部署拓扑事实：verse 注册时 `src/verse/MemeverseLaunchImpl.sol::_lzConfigure` 对 memecoin/POL 逐远端 endpointId 执行 `IOAppCore.setPeer(remoteEndpointId, bytes32(uint256(uint160(本链 token 地址))))`——peer 值 = 本链地址，非远端实际地址。负载性前提（完整输入集）：各链 memecoin/POL 克隆地址跨链同址需同时成立——各链 `MemeverseProxyDeployer` 自身同址（其经 CREATE3 部署，见 `script/MemeverseScript.s.sol::_deployMemeverseProxyDeployer`，salt label `MemeverseProxyDeployer` + nonce）∧ 其构造烧入的 `memecoinImplementation` / `polImplementation` 各链同值（分别经 `script/MemeverseScript.s.sol::_deployImplementation` / `::_deployMemecoinPOLImplementation` CREATE3 部署）∧ 各链 launcher 经 `src/verse/MemeverseLauncherUpgradeable.sol::setMemeverseProxyDeployer` 接线到该同址 deployer（仅非零校验）∧ uniqueId 一致（由注册中心单点派生并经注册 fan-out 传播到各链：`MemeverseRegistrationCenterUpgradeable.sol::registration` 经 `MemeverseRegistrationLib.deriveUniqueId` 派生后，`MemeverseRegistrationCenterUpgradeable.sol::_omnichainSend` 以携带该 uniqueId 的 `IMemeverseRegistrar.MemeverseParam` 广播各链）；克隆地址推导见 `src/verse/deployment/MemeverseProxyDeployer.sol::deployMemecoin` / `::deployPOL`（`cloneDeterministic(keccak256(abi.encode(uniqueId)))`）。任一输入漂移时注册照常成功（`src/common/omnichain/oapp/OutrunOAppCoreInit.sol::setPeer` 仅 onlyOwner、无对端校验）→ 远端 `src/common/omnichain/oapp/OutrunOAppReceiverInit.sol::lzReceive` 因 peers[srcEid]（=远端自己的本链式地址）≠ 实际 origin.sender 恒 revert `OnlyPeer`，跨链消息全量拒绝 → 源端 OFT `src/common/omnichain/oft/OutrunOFTCoreInit.sol::send` 中 `_debit`（burn）先于 `_lzSend`，已 burn 供应滞留至 peer 被纠正。定性：fail-closed（无第三方窃取面），此为部署约定非合约强制；launcher facade 无 token `setPeer` 事后转发入口（verse 侧唯一生产调用点即 `_lzConfigure`），纠正需 owner 经 `src/verse/MemeverseLauncherUpgradeable.sol::setLaunchImpl` 轮换 sibling 暴露新入口或 launcher 升级，非配置级操作。

staker 层（OmnichainMemecoinStakerUpgradeable）跨链同址部署拓扑事实：跨链 memecoin staking（`src/interoperation/MemeverseOmnichainInteroperation.sol::memecoinStaking` 远端路径及其共享报价 `::quoteMemecoinStaking`）的 OFT `SendParam.to` = 源链 interoperation 构造烘焙的 immutable `OMNICHAIN_MEMECOIN_STAKER`（quote/send 共用 `MemeverseOmnichainInteroperation.sol::_buildStakingSendParam`；env 值经 `script/MemeverseScript.s.sol::_deployMemeverseOmnichainInteroperation` 仅零地址检查后烧入，immutable 无 setter、无运行时读回与轮换入口），投递到 gov 链；`src/common/omnichain/oft/OutrunOFTCoreInit.sol::_lzReceive` 对该地址 `_credit` 铸币并 `endpoint.sendCompose(toAddress, ...)` 同址投递 staking compose，负载性前提为「源链 interoperation 烘焙的 `OMNICHAIN_MEMECOIN_STAKER` == gov 链上真实部署的 staker proxy 地址」。部署脚本经 CREATE3 两步部署（`script/MemeverseScript.s.sol::_deployOmnichainMemecoinStaker` → `::_deployUupsProxyViaCreate3`）：implementation 用 salt `SALT_OMNICHAIN_MEMECOIN_STAKER_IMPLEMENTATION = "OmnichainMemecoinStakerImplementation"`，UUPS proxy 用 `SALT_OMNICHAIN_MEMECOIN_STAKER = "OmnichainMemecoinStaker"` + nonce（proxy 侧另有同 run 预测-vs-实际断言 `OMNICHAIN_MEMECOIN_STAKER_PROXY_MISMATCH`，仅拦本链预测失配，不校验跨链等价）；各链同址三元组前提（OutrunDeployer 跨链同址 ∧ deployer/broadcaster 跨链同址 ∧ nonce 同）与 YieldDispatcher 条目同构。拦截面与残余：readiness 的 `STAKER_ENDPOINT_NOT_READY` endpoint 读回（`script/MemeverseScript.s.sol::_requireDeploymentReady`）是本链局部检查，interoperation 的 immutable 无 `OMNICHAIN_MEMECOIN_STAKER()` 身份读回（对照 `LZ_ENDPOINT_REGISTRY()` 有 `INTEROPERATION_REGISTRY_NOT_READY`），跨链等价性无任何闸门，仅部署清单人工核对覆盖（operations.md §3.9.7 人工核对行）。任一三元组输入跨链漂移、或源链 env 指向有码但非本链 staker 地址时的错配后果两分子档：错误地址无代码（漂移后未部署的现实主档）——gov 链 OFT 照常对错误地址铸币，staking compose 经 endpoint composer 写 `RECEIVED_MESSAGE_HASH` 后对无码地址空成功、队列槽静默消费（emit `ComposeDelivered`），资金滞留错误地址且无任何协议内恢复入口——真实 staker 的 `OmnichainMemecoinStakerUpgradeable::settlePendingCompose` 经 `src/common/omnichain/OFTComposeSettleVerify.sol::verifySettle` 读 `composeQueue[token][address(this)][guid][0]` 为空恒 revert `NotDelivered`，免许可 endpoint 重驱动因队列槽已消费恒 revert `LZ_ComposeNotFound`；错误地址持有未实现兼容 `lzCompose` 的其他合约代码——compose 投递恒 revert、队列槽永久 pin（executor 重试恒失败），仅当该地址未被占用、日后在同址落地 staker 兼容代码并经免许可 endpoint 重驱动（operations.md §3.13.1）才可自愈。定性：fail-closed（无第三方窃取面），此为部署约定非合约强制；immutable 不可轮换，错配纠正只能重部署 interoperation。

GenesisCredit 与 GenesisCreditDistributor 部署拓扑事实：Season 1 独立空投两件套由 `script/DeployGenesisCreditAirdrop.s.sol` 经 `GenesisCreditAirdropBase::_deployStandaloneSeason1Airdrop` 以 `IOutrunDeployer` CREATE3 部署（`GenesisCredit` salt `GenesisCredit:crUUSD`、`GenesisCreditDistributor` salt `GenesisCreditDistributor`，加显式正值 `DEPLOYMENT_NONCE`，缺失或非正值 revert `CLAIM_DEPLOYMENT_NONCE_REQUIRED`）；独立路径零产品依赖（不读取/部署 `UUSD`、`POLendUpgradeable` 或任何注册表），前置 `OUTRUN_DEPLOYER` / `OWNER` / 本链 endpoint 与 peer EID 非零、链白名单 `11155111 || 84532`、Merkle root 与签名者配置合法；部署后完成 mintCap 与 peer 配置读回，幂等创建或只读续跑 `MerkleCampaign(1)`（11155111 另含 `VoucherPool(1)`，84532 无池），续跑保留既有 pause/root 且不调用 `update*`；空 sink 集下空投领券 mint 可立即运行，产品上线后经 `wire-credit` 单向调用 `POLendUpgradeable.setCredit(uAsset, credit)` 与 `GenesisCredit.setCreditSink(POLendUpgradeable, true)` 接线。`MemeverseScript` `core` 批次仅部署 `POLendUpgradeable`，不部署 `GenesisCreditDistributor`。多链 fail-closed 激活与独立空投/产品接线 runbook 唯一权威见 [operations.md §3.12](../../operations.md#312-genesiscredit-冷启动运维)。

治理组件预测层（yieldVault/governor/incentivizer）跨链同址部署拓扑事实：非治理链 verse 在 `Genesis -> Locked` 时仅预测治理组件地址，跨链 fee 分发的 compose receiver 即该预测地址（`MemeverseSettlementImpl.sol::_sendRedeemedFeesCrossChain` 编码 `verse.yieldVault`/`verse.governor`；治理链同名 verse Locked 时经 `MemeverseProxyDeployer.sol::deployYieldVault` / `::deployGovernorAndIncentivizer` 落地——vault 为 `cloneDeterministic(keccak256(abi.encode(uniqueId)))`（预测见 `MemeverseProxyDeployer.sol::predictYieldVaultAddress`），governor/incentivizer 为 CREATE2 ERC1967Proxy（预测见 `MemeverseProxyDeployer.sol::computeGovernorAndIncentivizerAddress`，init code = proxy creationCode + 实现地址））。predict=deploy 跨链等价的完整输入集：预测地址 = f(各链 `MemeverseProxyDeployer` 地址（经 CREATE3 部署，见 `script/MemeverseScript.s.sol::_deployMemeverseProxyDeployer`，三元组前提同 token 层条目）、salt = uniqueId（注册中心单点派生并经注册 fan-out 传播各链，同 token 层条目）、实现 pin init code hash）——故要求 ProxyDeployer 跨链同址 ∧ `MemecoinYieldVault`/`MemecoinDaoGovernorUpgradeable`/`GovernanceCycleIncentivizerUpgradeable` 三个实现 pin 各链同值（三实现构造无参、creationCode 跨链相同，等值由各链 env pin 纪律维持——`script/MemeverseScript.s.sol::_deployImplementation` / `::_deployMemecoinGovernorImplementation` 的 `*_DEPLOY_MISMATCH` 断言 env）。拦截面与残余：本链 `*_DEPLOY_MISMATCH` 断言与本链 readiness 检查均为本链局部，跨链等价无机器闸门，仅部署清单人工核对覆盖（operations.md §3.9.7 人工核对行）。错配后果：治理链在另一地址部署（ProxyDeployer 不同址或实现 pin 不同值）→ 预测地址永无码 → 非零金额跨链 fee 送预测地址的每个结算 frame 都在 `_settleToContract` 直接调用处 fail closed 回滚，永久滞留 dispatcher（`composeStates` 保持 `None`、endpoint 队列 pinned、重试恒失败——预测地址永无码即 no-code receiver 类的不可愈子档，见 [operations.md §3.13](../../operations.md#313-跨链-compose-失败的人工重试yielddispatcherupgradeable)）；另一同果成因：治理链同名 verse 最终 Refund（Refund 分支不部署组件且终态不可逆——`ReachedFinalStage`；各链 stage 无跨链耦合，非治理链 Locked 与治理链 Refund 可并存）同样使预测地址永无码、归入同一「no-code receiver 类」不可愈子档；fail-closed，无第三方窃取。

**sibling 轮换责任**：部署后 owner 经 `src/verse/MemeverseLauncherUpgradeable.sol::setLaunchImpl` / `::setSettlementImpl` / `::setLiquidityImpl` 替换 sibling 指针属轮换路径，setter 链上只校验非零地址，部署期 readiness 不做这三个 sibling 指针的代码存在/身份检查；轮换时 owner 须自行完成等价验证——新实现须为已部署合约（有代码）、ABI 与对应 `IMemeverseLaunchImpl` / `IMemeverseSettlementImpl` / `IMemeverseLiquidityImpl` 接口兼容、继承 `DelegatecallOnly`、存储布局与共享 `outrun.storage.MemeverseLauncher` namespace 的 `IMemeverseLauncherStorage::MemeverseLauncherStorage` struct 同步。完整责任清单见 [upgradeability.md §2.3](../upgradeability.md#23-facade-sibling-轮换rotation责任清单)。

## 7. 脚本层可见事实（非最终清单）

- `script/MemeverseScript.s.sol` 给出了环境变量命名、测试网链表与部署函数模板。
- 该脚本包含注释掉的分步部署/查询调用，不能视为“已执行部署记录”。

## 8. 明确未知项

- `[未知]` 各链真实部署地址与是否已升级后的实现地址。
- `[未知]` 生产环境 owner/delegate/multisig/timelock 实际控制关系。
- `[未知]` 生产环境实际 `supportedUAssets`、gasLimit、fee 配置最终值。
- `[未知]` 哪条链实际作为 registration center 主链与治理主链（需看部署参数，不在仓库固定）。
