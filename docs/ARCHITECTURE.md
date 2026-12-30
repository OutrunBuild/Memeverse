# Memeverse 架构总览

## 1. 模块地图

### 1.1 启动与生命周期核心

- `src/verse/MemeverseLauncherUpgradeable.sol`：facade，verse 生命周期状态机与资金主编排（Genesis/Refund/Locked/Unlocked）的唯一外部入口与 delegatecall 调度方。
- `src/verse/MemeverseLaunchImpl.sol`：delegatecall sibling，承载 launch 生命周期链（registerMemeverse / genesis / preorder / `changeStage` stage dispatcher / 治理组件部署编排）。launcher 无组合口，仅保留独立 `genesis` / `preorder`（uAsset 直充）；OutStake 的 `OutrunRouter` 提供普通与真实杠杆组合及两个独立的 [Credit 创世与预购组合](spec/verse/accounting.md)。与 facade 共享同一 ERC-7201 storage namespace `outrun.storage.MemeverseLauncher`，在 proxy 存储上下文执行；owner 经 `setLaunchImpl` 替换。`changeStage` 在 Genesis→Locked 成功路径内嵌套 delegatecall `MemeverseLiquidityImpl`，Locked→Unlocked 路径内嵌套 delegatecall `MemeverseSettlementImpl`。
- `src/verse/MemeverseSettlementImpl.sol`：delegatecall sibling，承载 settlement / claim / fee 链（refund / refundPreorder / claimNormalYT / claimNormalFees / claimUnlockedPreorderMemecoin / redeemAndDistributeFees / fee 捕获+collect+distribute，含 Locked→Unlocked 解算编排与 post-unlock 公开 swap 保护）。同 ERC-7201 namespace；owner 经 `setSettlementImpl` 替换。
- `src/verse/MemeverseLiquidityImpl.sol`：delegatecall sibling，承载 bootstrap 流动性 / POL mint / LP 赎回链（主池+三辅助池创建、preorder settlement 接线、residual 处置、mintPOLToken、redeemAuxiliaryLiquidity、settleLeveragedAuxiliaryLiquidity、redeemMemecoinLiquidity、LP helper）。同 ERC-7201 namespace；owner 经 `setLiquidityImpl` 替换。bootstrap 入口为 `deployBootstrapLiquidity`。
- `src/verse/MemeverseFeePreviewReader.sol`：独立 view 合约（非 sibling），不绑 ERC-7201、不收 delegatecall，经 immutable `PROXY` staticcall 读 proxy getter 预览 genesis maker fee 与 LayerZero 分发报价；EOA 直调为正常用法，owner 经 `setFeePreviewReader` 替换。
- 普通创世与 POLendUpgradeable 杠杆创世共享 `totalNormalFunds + totalLeveragedDebt <= type(uint128).max` 的聚合上限；`genesis` 先写入普通创世账本再拉取 uAsset，避免 callback-capable token 在转账中重入 POLendUpgradeable 时读到旧账本。

### 1.2 注册与跨链注册

- `src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol`（UUPS：`ERC1967Proxy` 部署，地址稳定、可升级修复）
- `src/verse/registration/MemeverseRegistrarAtLocal.sol`
- `src/verse/registration/MemeverseRegistrarOmnichainUpgradeable.sol`
- 负责参数校验、symbol 占用、local/remote fan-out，以及对 launcher 的落库调用。

### 1.3 交易与流动性

- `src/swap/MemeverseSwapRouter.sol`
- `src/swap/MemeverseYTFlashSwapRouter.sol`：无独立 YT AMM 的 POL↔YT flash swap Router，复用既有 PT/POL v4 池 + Hook fee/referral/account-session + POLSplitterUpgradeable split/merge，独立于 `MemeverseSwapRouter`（两个入口、真实 BalanceDelta 结算、无 Permit2/quote 入参）；PT/POL 池不参与返佣/折扣（见 [docs/spec/referral/README.md §5.4](spec/referral/README.md#54-这一笔的推荐人与结算路径)）。
- `src/swap/MemeverseUniswapHookUpgradeable.sol`（diamond Router）
- `src/swap/SwapFacet.sol` / `src/swap/DynamicFeeFacet.sol` / `src/swap/SettlementFacet.sol`（共享 hook storage 的 DELEGATECALL facet）
- 负责 swap、加减流动性、LP fee claim、启动期费用语义与 preorder settlement 通道。
- **Diamond / 多 facet 架构**：`MemeverseUniswapHookUpgradeable` 是 Router（UUPS implementation，`ERC1967Proxy` + `UUPSUpgradeable`），保留 admin/view/liquidity 直接实现 + 全部 modifier + 统一 storage struct，callback/fee/settlement entry 经 delegatecall 分发到 3 个 facet（1:1 签名细入口用 `_forwardCalldata` 做 selector 置换 + calldata 转发，非 1:1 签名入口如 `quoteSwapFeeWithContext` 仍用 `_facetDelegatecall` + `abi.encodeCall`）——`SwapFacet`（callback 主体 + fee 分账 + LP per-share accounting + 推荐结算接入：首笔绑定、`onReferredSwap` 调用与四路径的折扣落点，`_settleProtocolFee` 内联写 hook 的 `rebateCustody`，`_collectKnownInputFees` / `_collectProtocolFee` 调用，见 [docs/spec/referral/README.md §9–§10](spec/referral/README.md#9-资金流与-hook-四路径结算)）、`DynamicFeeFacet`（`DynamicFeeState` 读写 + `quote`）、`SettlementFacet`（preorder swap/settle/take + typed settlement callback）。所有 facet 共享 Router 的 ERC7201 storage（`outrun.storage.MemeverseUniswapHook`），经 DELEGATECALL 在 hook proxy storage 上下文执行；facet 间用 internal delegatecall 链协作（如 `SwapFacet` delegatecall `DynamicFeeFacet.prepareSwapFee`）。外部观测所有 entry 都在 hook 地址（统一 ABI）。
- **Typed unlock callback 路由**：共享 Hook 接口定义 `UnlockCallbackKind { ModifyLiquidity, Settlement }`；每个 unlock 发起方直接编码 `abi.encode(kind, typedStruct)`。Router 先把首个 ABI word 读为 `uint256`，只接受当前明确支持的两个 raw 值，其他值统一回退 `InvalidUnlockCallbackKind(rawKind)`。Settlement 的 callback 入参与返回结构定义在 `ISettlementFacet`；因 `SettlementCallbackData` 当前全静态，Router 在 kind 校验后用 `bytes.concat(ISettlementFacet.settlementUnlockCallback.selector, rawData[32:])` 前缀转发到 SettlementFacet（跳过 memory decode + 二次 encode；与 `abi.encodeCall` 字节等价），并把 facet 的原始 ABI returndata 直接交还 PoolManager，外层 settlement logic 只解码一次。若 `SettlementCallbackData` 未来引入动态字段，须回到 `abi.encodeCall`。外部 v4 `unlockCallback(bytes)` ABI 保持不变。该路由已实现。
- `src/referral/MemeverseReferralRegistryUpgradeable.sol`：推荐返佣 Registry（UUPS，继承 `OutrunOwnableUpgradeable`，ERC-7201 存储；owner 存于基座命名空间 `outrun.storage.Ownable`，只能经 `transferOwnership` 转移、不可放弃——合约上没有 `renounceOwnership` 入口）。与 hook 双向调用：hook → Registry `MemeverseReferralRegistryUpgradeable.sol::onFirstSwap`（首笔）/ `::onReferredSwap(referee, referrerHint, currency, protocolFee)`（每一笔都经 `SwapFacet.sol::_decodeReferrer` 解码版本化 `hookData` 推荐信封并在结算时传入，按这一笔的推荐人结算，不写绑定；信封规则见 [docs/spec/referral/README.md §5.1](spec/referral/README.md#51-hookdata-的推荐人地址)），Registry → hook `MemeverseUniswapHookUpgradeable.sol::payRebate`；存储归属：关系 / 档位 / 返佣账本在 Registry，返佣 custody / cache / Registry 指针在 hook proxy storage。配套 `src/referral/interfaces/IMemeverseReferralRegistry.sol`（Registry 接口声明）与 `src/referral/libraries/ReferralMath.sol`（推荐返佣数学库）。详见 [docs/spec/referral/README.md §2、§18](spec/referral/README.md#2-组件角色与信任边界)。

### 1.4 资产层

- `src/token/Memecoin.sol`
- `src/token/MemePol.sol`
- 负责 memecoin 与 POL 的铸造/销毁权限边界。

### 1.5 收益与治理

- `src/yield/MemecoinYieldVault.sol`
- `src/governance/MemecoinDaoGovernorUpgradeable.sol`
- `src/governance/GovernanceCycleIncentivizerUpgradeable.sol`
- 负责收益份额、国库接收、投票周期奖励。

### 1.6 跨链互操作

- `src/verse/YieldDispatcherUpgradeable.sol`
- `src/interoperation/MemeverseOmnichainInteroperation.sol`
- `src/interoperation/OmnichainMemecoinStakerUpgradeable.sol`（UUPS：`ERC1967Proxy` 部署，地址稳定、可升级修复）
- 负责治理收益跨链投递与 memecoin 跨链 staking。

### 1.7 GenesisCredit 冷启动层

- `src/credit/GenesisCredit.sol` + `src/credit/GenesisCreditDistributor.sol`
- 负责 GenesisCredit（per-uAsset ERC20+OFT 凭证）的独立部署、多链自选 Mint-on-claim 分发、受限铸币与自烧路径，支撑空投独立运营与后续 POLend 单向消费。`GenesisCredit` 是 plain contract，直接继承 LayerZero 官方 `OFT`（非 minimal-proxy / clone），由独立脚本 `script/DeployGenesisCreditAirdrop.s.sol` 经 `OutrunDeployer` CREATE3 部署完整合约；代币层仅维护按 `minter` 的单调累计上限（`setMintCap` / `mint`）与 owner 应急全量暂停开关（`GenesisCredit.sol::pause` / `::unpause`，OZ `ERC20Pausable`，`INV-27`）；空 sink 集允许 mint/burn，用户↔用户非零转账恒 revert `NonSinkTransfer`。`GenesisCreditDistributor` 是每链不可升级多币种单例，承载 `MerkleCampaign`（通道 A）与 `VoucherPool`（通道 B）双原语及两级领券暂停（隔离仅覆盖领券 mint，不影响 POLend sink 一侧路径与 self-recipient OFT 跨链；用户↔用户转账恒被 sink gate 阻断，与分发器暂停无关）。产品绑定由 POLend owner 经内部 `creditTokens` 映射 `setCredit(uAsset, credit)` 与 credit owner 经 `setCreditSink(POLendUpgradeable, true)` 单向完成。
- Season 1 空投确定性地址：独立脚本以 `CREATE3 salt = "GenesisCredit:crUUSD"` 与 `"GenesisCreditDistributor"`（叠加显式正值 `DEPLOYMENT_NONCE`）经 `OutrunDeployer` 部署，`POLendUpgradeable.creditOf(uAsset)` 在绑定后读数；不依赖运行期可变工厂指针（CREATE3 地址与构造参数无关，故各链 `lzEndpoint` 不同也不影响地址）。跨链同址不是合约保证：仅当 `(OutrunDeployer, deployCaller, DEPLOYMENT_NONCE)` 三元组跨链一致时才成立，`setPeer` 与后端 `verifyingContract`/`credit` 配置必须逐链按实际地址核验，不得硬编码复用单链地址。
- 多链拓扑：各目标链独立部署 `GenesisCredit`（无 `homeChainEid` 单链门控）与 `GenesisCreditDistributor` → 用户在自选目标链经 `GenesisCreditDistributor.claimMerkle` / `::claimVoucher` 直接 Mint-on-claim（受代币层 `mintCap[distributor]` 与分发层 `cap`/`maxClaimAmount` 双层硬顶约束）→ 既可在本地直接参与 `leveragedGenesisWithCredit` / `burn`，也可经 OFT 跨链桥接（OFT `_credit` 不占用 `mintCap`）。
- POLend 保留本人直连，另允许唯一可撤销的 `creditRouter` 调用 `leveragedGenesisWithCreditFor`。Router 转发调用者身份，POLend 直接从用户托管 Credit，见 [创世 §4.1](spec/polend/genesis.md#41-genesiscredit-抵扣杠杆创世) 和 [安全边界 §4.3](SECURITY_AND_APPROVALS.md#43-genesiscredit-安全边界)。
- `POLendUpgradeable.finalizeLeveragedGenesis` 成功路径按该 verse `market.totalCreditInterest` 调 `GenesisCredit.burn` 烧掉 POLendUpgradeable 托管的 GenesisCredit；`Refund` 终态经 `claimRefund` 把 GenesisCredit token 退回给 credit 用户。会计约束见 [docs/spec/invariants.md INV-21](spec/invariants.md#inv-21-genesiscredit-利息分栏与混池-burn-会计不变量)，双层铸币上限与分发隔离约束见 [INV-33](spec/invariants.md#inv-33-genesiscredit-双层铸币上限与-distributor-分发隔离不变量)，定义见 [docs/GLOSSARY.md](GLOSSARY.md) `GenesisCredit`。

## 2. 文档分层与真源规则

本节是文档分层、规范/实现边界、冲突状态机与 ADR 机制的唯一 home；其他文件只引用本节，不复述规则正文。`docs/spec/README.md §2` 是 canonical-home 索引（规则归属表），不是分层或冲突规则的定义处。

1. Harness Contract 层（流程 / 路由 / 验证 / 阻断）：`AGENTS.md`、`CLAUDE.md`、`.harness/**`（policy / schemas / runtime / baselines）、`script/harness/**`、`README.md`、`.github/workflows/**`、`.githooks/**`、`.claude/settings.json`、`docs/TRACEABILITY.md`、`docs/VERIFICATION.md`、`docs/SECURITY_AND_APPROVALS.md`。
2. Product Truth 层（产品应当怎样的当前 approved revision）：`docs/spec/**`（全部）以及 `docs/ARCHITECTURE.md`、`docs/GLOSSARY.md`、`docs/implementation-map.md`、`docs/operations.md`。Product Truth 文档默认是规范性规范，使用 RFC 2119/8174 风格规范语言（必须 / 不得 / 应当 / 可以）；实现事实与验证属于 Implementation Evidence 层，不作为规范正文中的证明徽章。
3. Implementation Evidence 层（实然证据）：`src/**`、`test/**`、`script/**`（含部署脚本，不含 `script/harness/**`）、CI 结果、gate / 部署命令产物与 `docs/IMPLEMENTATION_EVIDENCE.md`。代码引用只作可追溯性引用（`File.sol::<symbol>` / `*.t.sol::<test>`）。
4. Decision 层（意图变更）：用户明确指令或批准计划，以及纳入 Git 追踪的 `docs/adr/**` 中按 §2.4 维护的架构决策记录（ADR）。Decision 只能经规范修订记录进入 Product Truth，不能直接充当产品真源，也不得绕过 Harness Contract；具体载体是按 `.harness/runtime/main-session-contract.md` 的授权证据协议记录的授权来源 + selected spec files + 批准行为，规范修订在变更集中携带该授权记录。

### 2.1 按问题域定权威

- 流程 / 路由 / 验证 / 阻断 → Harness Contract（`.harness/policy.json` 与 `gate.sh` 的机读结果优先）。
- 产品应当怎样 → Product Truth 层当前 approved revision（默认规范性规范）。
- 现在实际怎样 → Implementation Evidence 当前 revision 的可复现验证（代码、测试、CI、gate、部署产物、`docs/IMPLEMENTATION_EVIDENCE.md`）。
- 意图变更 / 架构决策取舍 → Decision；架构决策记录见 §2.4，受 Harness Contract 约束。
- 规范与实现冲突时不存在自动的「spec 优先」或「src 优先」裁决；按 §2.3 作为 conformance failure 处理。

### 2.2 规范文本与代码引用校验

- 无行内证据标签模型：Product Truth 文档只保留规范陈述与普通代码引用，不要求行内证据标签或逐行标记状态；代码引用是 `File.sol::<symbol>` / `*.t.sol::<test>` 形式的可追溯性引用，不是证明徽章。实现事实与验证证据归 Implementation Evidence 层，不写入 Product Truth 规范正文。产品根文档中的运维 runbook（`docs/operations.md`）以其规范化运维规则为规范要求；其中非要求的背景说明（如实现观测、实测数据与 rationale）必须显式标注为描述性 context/rationale，仅作背景与可追溯性引用，不构成规范要求。
- 扫描范围：`script/harness/check-spec-anchors.sh` 扫描 `docs/spec/**/*.md` 与 policy `orchestration_rules.spec_anchors.product_truth_root_docs` 列出的产品根文档（本仓为 `docs/ARCHITECTURE.md`、`docs/GLOSSARY.md`、`docs/implementation-map.md`、`docs/operations.md`）。扫描前跳过 fenced code block 与带 `[目标规范]`、`[未知]` 或 `[已知缺口]` 标记的段落；跳过内容不进入 `anchors`/violations，也不参与状态派生。环境事实不写入 Product Truth 规范正文；规范内缺口按 `[未知]` 或 `[已知缺口]` 标注；真实部署 / 环境值由生成部署产物或运维文档承载。
- 扫描路径信任边界（fail-closed）：扫描 `docs/spec` 树前，`docs/spec` 目录自身必须解析真实路径并位于仓库根内；遍历中遇到的每个目录和符号链接在进入或读取前同样必须解析真实路径并位于仓库根内。解析到仓库根外或无法解析（含断链）的符号链接——无论文件或目录目标，以及 `docs/spec` 自身解析到仓库根外、断链、无法解析或读取失败——必须以配置或读取错误失败关闭（checker 以 exit 2 非零终止，gate 记录 `spec_anchor_broken` 并按 `hard_block_on_broken` 决定是否阻断：true 时 verdict `fail`，false 时仅 warning），不得静默跳过，也不得读取仓库根外文件。仓库根内的目录符号链接必须在真实路径去重与环检测下遍历；非符号链接条目与指向仓库根内目标的文件符号链接维持既有行为。
- 引用解析（fail-closed）：目标相对路径或 `src/`/`test/`/`script/` 本地前缀必须本地存在，否则 `missing_file`；无本地前缀时按 basename 在 `src/script/test` 找候选；仍未找到且匹配 policy `orchestration_rules.spec_anchors.external_allowlist` 任一正则的标记为 external（不进入 `anchors`、不计入 `current`、不产生 violation，external-only 不计入本地可解析锚点），未匹配的未知文件为 `missing_file`。绝对路径、`..` 越界与指向仓库根外的 symlink 一律 `missing_file`，不读取 root 外文件。本地符号先在被引文件去注释/字符串文本中查找；未命中时只沿该文件的 import 闭包解析声明（相对路径、`remappings.txt` 前缀映射与必要的 `lib/` 路径），禁止全局全仓或 `test/` 回落，闭包解析失败或未找到为 `missing_symbol`。`.t.sol` 锚点且符号以 `test`/`invariant` 开头时必须在被引 `.t.sol` 中声明 `function <symbol>`，否则 `missing_test_symbol`。
- 状态派生与校验：脚本验证所有非跳过段落中的 `File.sol::<symbol>` 引用存在且可解析，并对每个代码引用自动派生 `current|stale|missing`，不由文档手写。锚点解析成功为 `current`；未解析但命中 baseline 豁免为 `stale`；未解析且未入 baseline 为 `missing`（计入 violations 并使 gate 失败）。只有 `current` 引用可作为当前实现事实的可追溯引用；`stale` 是存量 baseline 豁免；`missing` 是未豁免违规并使 gate 失败。external allowlist 引用不进入 `anchors`，不计入 `current`，也不产生 violation。
- baseline v2（路径由 `--baseline` → policy `orchestration_rules.spec_anchors.baseline` → 默认 `script/harness/spec-anchors-baseline.json` 决定）：只记录存量未解析锚点的静态豁免快照，格式只包含 `version: 2` 与 `unresolved_anchors`（`{doc, anchor, reason}`）。`--update-baseline` 写入当前全部未解析锚点；默认拒绝新增 baseline key（列出新增并失败），只有显式 `--accept-new` 才允许新增，删除允许。baseline 修改属于受审配置变更，只能收缩存量；gate verify 在 baseline 文件变化时运行增长守卫：相对 `HEAD` 新增 anchor key 时产生 blocking finding `spec_baseline_growth`，除非显式设置 `SPEC_BASELINE_GROWTH_APPROVED=1`；首次引入（`HEAD` 中不存在）仅记 info residual risk。

### 2.3 冲突状态机（fail-closed）

- 规范规则与实现不一致 = conformance failure。Product Truth 规范默认规范性规范；语义层面的规范-实现不一致由 main session / `spec-reviewer` / review 在派发与验收链路中发现，fail-closed 停止当前工作并记录 conformance failure（记入授权证据 / 文档轮记录），再走下列两条合法出口。
- 合法出口只有两条：(a) 修实现 / 测试，使其符合当前 approved 规范；(b) Decision 记录意图变更 → 修订规范 → `spec-reviewer` 通过 → 同一变更集内改实现（涉及架构变更时按 §2.4 提交 ADR）。
- gate 自动阻断其可机检子集（未豁免代码引用 `missing`、`spec_ownership_missing`、`spec_baseline_growth` 等），不裁决语义冲突；不存在「spec 优先」或「src 优先」的自动裁决。
- 代码引用校验失败：命中 baseline 的为 `stale`（存量豁免，不阻断）；未豁免的为 `missing`，gate verify 产生 `spec_anchor_broken` 并使 `spec_anchors_status=fail`（`hard_block_on_broken=true` 时 verdict `fail`；false 时仅 warning）。只有 `current` 引用可作为当前实现事实的可追溯引用；规范陈述不因引用校验失败失效。
- 规范自相矛盾或不可判定 → invalid spec 阻断，要求改写为可判定规则；语义变更由 Decision 拍板。
- 文档修订与实现变更在同一变更集；`doc_round` 必须逐项落账 gate 计算的 `required_spec_docs`（update 或带理由 no-update）。

### 2.4 架构决策记录（ADR）

- 位置、角色与版本控制：`docs/adr/` 纳入 Git 版本控制（`local_only: false`），随代码历史、CI 与审计共享。仅当决策满足 `docs/adr/README.md` 的三问判据（难以回退、存在真实权衡、半年后不看会踩坑）时编写 ADR；日常配置/正则/surface 调整、bug 修复、可逆重构写在 commit message 中。ADR 属 Decision 层记录，不是 Product Truth 规范，也不能绕过 §2.3 的规范修订流程。
- 轻量化格式：文件名为 `docs/adr/NNNN-<slug>.md`（不允许重号，允许跳号以便清理过时条目）；包含 H1 标题（`# ...`）与非空 `## Context`、`## Decision`、`## Consequences`；可选状态 `proposed | accepted | rejected | superseded | deprecated`（YAML frontmatter 或 `- Status:`）。
- 校验与 gate：`script/harness/check-adr.sh` 仅校验命名格式、重号、symlink 越界、H1、必填节与已声明状态。`orchestration_rules.adr.required_paths` 默认为空数组；即便配置路径，gate 对 `adr_required_missing` 仅发射非阻断 `warning` 提醒，永不硬阻断。
- 单向代码隔离：**ADR 可以引用代码**（文件、路径、合约、脚本、符号），保持决策具体可读；反向禁止依然强制：开源 Solidity 注释、NatSpec、error string 不得引用 ADR 编号、ADR 路径或 `docs/**` 路径（由 `script/harness/check-code-containment.sh` 机械强制）。

## 3. 推荐阅读顺序

1. [CLAUDE.md](../CLAUDE.md)
2. [docs/ARCHITECTURE.md](ARCHITECTURE.md)
3. [docs/GLOSSARY.md](GLOSSARY.md)
4. [docs/spec/protocol.md](spec/protocol.md)
5. [docs/spec/verse/state-machines.md](spec/verse/state-machines.md)
6. [docs/spec/verse/accounting.md](spec/verse/accounting.md)
7. [docs/spec/access-control.md](spec/access-control.md)
8. [docs/spec/upgradeability.md](spec/upgradeability.md)
9. [docs/TRACEABILITY.md](TRACEABILITY.md) + [docs/VERIFICATION.md](VERIFICATION.md)

## 4. Transient Storage (EIP-1153) 在 Hook Swap 流程中的使用

本节记录当前已实现的 transient 布局与调用流程；普通动态 Swap 的 slot 布局已由源码和测试验证。

### 4.1 问题背景

Uniswap V4 的 hook 回调将一次 swap 拆分为 `beforeSwap` 和 `afterSwap` 两个独立的外部调用帧。两者之间无法通过内存（memory）或调用栈传递状态。传统方案是将中间状态写入持久化 storage，但这会带来不必要的 SSTORE 开销（即使后续立即覆盖）。

EIP-1153 引入的 transient storage 通过 `TSTORE`（写入）和 `TLOAD`（读取）opcode 解决了这一问题：写入的数据在当前交易结束时自动清除，不产生持久化 storage 开销，且 gas 成本远低于 SSTORE。

### 4.2 封装层：MemeverseTransientState

`src/swap/libraries/MemeverseTransientState.sol` 将底层 `tstore`/`tload` 操作封装为类型安全的 library 函数，与 hook 业务逻辑解耦。

**存储槽位设计**：swap callback 的当前调用栈 depth 存在一个不带 `poolId` 的独立 transient 槽位，其 slot 通过 `keccak256(...) - 1` 推导；每层 context payload 的 base 也通过 `keccak256(...) - 1` 推导。per-pool lifecycle lock 则使用 `keccak256(abi.encode(SWAP_LIFECYCLE_LOCK_TAG, poolId))`，不减一。上述槽位位于持久化 storage 布局之外，同时保持确定性寻址。`base + 0/1/2/3/4` 分别保存编码的 `feeBps + protocolFeeOnInput`、`preSqrtPriceX96`、`coreTarget`、`principal`（active session principal，详见 §4.6）以及单个打包的推荐金额 word（高 128 位 `rebate`、低 128 位 `discount`）：在 `beforeSwap` 已知协议费的两条路径上，两个金额受协议费闸门约束不超过 `int128.max`；在另外两条路径上，打包 word 由 `beforeSwap` 写入 0（`afterSwap` 随后向 Registry 取值，不读该 word 作为参考金额），因此 128+128 位打包无损，避免每个字段各自重复哈希。

**导出函数**：

| 函数 | 方向 | 作用 |
|---|---|---|
| `pushSwapContextWithReferral(PoolId, address, uint256, uint160, uint256, uint256, uint256)` | 写入 | 将编码费率/协议费币腿、事前价格、交给池子执行的 `coreTarget`、active session `principal` 与本笔的推荐 `rebate` / `discount` 写入当前 `(poolId, depth)` 的 offsets `0/1/2/3/4`，其中 offset 4 是单个打包的推荐金额 word（高 128 位 `rebate`、低 128 位 `discount`），并将全局 LIFO depth +1；无返回值。`SwapFacet` 的 `beforeSwapLogic` 调用它。 |
| `pushSwapContext(PoolId, address, uint256, uint160, uint256)` | 写入 | 五参封装：以 `rebate` / `discount` 取 0 调 `pushSwapContextWithReferral`；生产 swap 路径不直接调用。 |
| `consumeCurrentSwapContext(PoolId)` | 读取+弹出 depth | 返回当前 `(poolId, depth)` 的六字段 `SwapContext`（编码费率/协议费币腿、`preSqrtPriceX96`、`coreTarget`、`principal`、`rebate`、`discount`），其中 `rebate` / `discount` 从打包的 offset 4 word 经移位/掩码恢复（高 128 位 `rebate`、低 128 位 `discount`）。命中（principal 非零）时仅将全局 LIFO depth -1，不清字段（由下次 push 无条件覆盖、wrong-pool 落在不同 slot、未命中在生产路径 revert、以及 transient storage 交易结束自动清除共同保证无残留）；未命中（depth 为 0 或 principal 为零）返回零 context 且不动 depth 与任何 slot，principal 非零是唯一 presence marker（详见 §4.6）。 |
| `acquireSwapLifecycleLock(PoolId)` | 写入 | 获取 per-pool transient lifecycle lock；若已持有则返回 `true`，由调用方决定抛出的错误；首次获取写入 lock 并返回 `false`。 |
| `releaseSwapLifecycleLock(PoolId)` | 写入 | 将对应 per-pool transient lifecycle lock 清零。 |

### 4.3 传递的数据

Transient storage 在 `beforeSwap` 与 `afterSwap` 之间传递六项关键数据：

- **编码费率与协议费币腿**：`beforeSwap` 中通过一次动态选费得到的 effective `feeBps` 与 `protocolFeeOnInput` 被编码在同一 word。`afterSwap` 解码它以复现相同的四路径结算边界。
- **`preSqrtPriceX96`**：`beforeSwap` 开始时从 `PoolManager.getSlot0` 读取的 swap 前价格。`afterSwap` 中通过 `consumeCurrentSwapContext` 读取此值，经 SwapFacet internal delegatecall `DynamicFeeFacet.updateAfterSwap(...)`（与 §1.3 一致）传入此值与 swap 后价格对比计算价格冲击（PIF），用于更新 EWVWAP、波动率偏差累加器、短期冲击状态和 per-address batch 累积。
- **`coreTarget`**：按唯一 fee、四路径与折扣落点变换得到、交给池子执行的核心输入或输出目标（`OrdinarySwapMath.sol::poolExecutionTarget`；exact-out / 输出侧带折扣时为未打折目标 − 折扣）。`afterSwap` 必须验证重新推导的 target 与此值一致，并以 PoolManager 的实际核心 delta 做完整成交与最终金额结算。
- **`principal`**：active session principal（由 `beginAccountSession()` 捕获）。它既是 `SwapContext` 的第四字段，也是 context 的唯一 presence marker——`consumeCurrentSwapContext` 仅在 principal 非零时视为命中并减 depth（不清字段），否则返回零 context 且不动 depth。`beforeSwap` / `afterSwap` 只用此值作为 `DynamicFeeFacet` 执行 trader（详见 §4.6）。
- **`rebate` / `discount`**：`beforeSwap` 在协议费已知的两条路径（exact-in / 输入侧、exact-out / 输出侧）向 Registry `onReferredSwap` 取得的推荐返佣与折扣金额（按这一笔的推荐人：`hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的有效地址，否则是 cache 里绑定的推荐人；信封规则见 [docs/spec/referral/README.md §5.1](spec/referral/README.md#51-hookdata-的推荐人地址)）；协议费要到核心 swap 之后才知的两条路径在 `beforeSwap` 写 0，由 `afterSwap` 自行向 Registry 取值。`afterSwap` 对前两条路径只读字段，不再向 Registry 取值（语义见 [docs/spec/referral/README.md §9.2](spec/referral/README.md#92-四路径表)）。



Preorder settlement 的当前实现不使用 transient state 路由。`SettlementFacet::executeSettlementLogic` 通过显式 `Settlement` discriminator 发起 unlock；Router 根据 payload 选择 typed settlement callback。settlement swap 由 hook proxy 自己调用 PoolManager，真实 v4 在 `msg.sender == address(key.hooks)` 时同时跳过 `beforeSwap` 与 `afterSwap`，固定 1% fee 与其记账全部由 settlement 路径处理。回调型 token 发起的外部重入 swap 不是 hook self-call，仍执行普通 callbacks、使用 swap-context transient 栈并走公开费率路径。详见 [docs/spec/invariants.md INV-04A](spec/invariants.md#inv-04a-预购结算-swap-路径完整性保障)。

### 4.4 当前完整流程

1. **`beforeSwap` 阶段**：
   - 从 `PoolManager.getSlot0` 获取 `preSqrtPriceX96`。
   - 经 SwapFacet internal delegatecall `DynamicFeeFacet::prepareSwapFee` 计算动态费率（与 §1.3 一致；动态费率模式池内部处理波动率锚定刷新；静态费率模式池在入口短路返回 `max(FEE_BASE_BPS, launchFeeBps(t))`，跳过锚定刷新与全部动态状态读写）。执行热路径只返回 `feeBps`；`SwapFacet` 用该值调用 `OrdinarySwapMath` 得到四路径的核心目标。完整 11-word `PreparedSwapFee` 仅保留给 `DynamicFeeFacet::quote` / Lens 路径。`PrepareSwapFeeParams` 仅携带结算输入；`DynamicFeeFacet` 从共享 ERC7201 storage 读取 `defaultLaunchFeeConfig` 与 `poolLaunchTimestamp[poolId]`，`SwapFacet` / `quoteSwapFeeWithContext` 调用方不传 launch 配置。
   - 推荐结算：principal 的推荐 cache 未解析时，在 `beforeSwap` 经 `SwapFacet.sol::_decodeReferrer` 解码版本化 `hookData` 推荐信封（信封规则见 [docs/spec/referral/README.md §5.1](spec/referral/README.md#51-hookdata-的推荐人地址)）并调 Registry `onFirstSwap`（`SwapFacet.sol::_resolveFirstSwap`）。对于协议费在 `beforeSwap` 已知的两条路径（路径 1/2：`feeKnownInBeforeSwap`），已解析 cache 的 swap 也在 `beforeSwap` 经 `SwapFacet.sol::_decodeReferrer` 解码 `hookData`；这一笔有推荐人（cache 已绑定，或 cache 未绑定而地址有效）时在 `beforeSwap` 调 Registry `onReferredSwap(referee, referrerHint, currency, protocolFee)` 取返佣与折扣（`SwapFacet.sol::_settleReferralFee`，按这一笔的推荐人结算、不写绑定），有折扣时对已得到的无折扣计划应用 `OrdinarySwapMath.sol::applyDiscount` 落折扣，不整份重算；对于已解析 cache 且协议费在 `afterSwap` 才知的两条路径（路径 3/4：`!feeKnownInBeforeSwap`），`beforeSwap` 不解码 `hookData` 也不调 `onReferredSwap`，两者均在 `afterSwap` 执行（遇非法载荷仍以 `InvalidHookData()` 原子回滚整笔 swap）。
   - 调用 `MemeverseTransientState.pushSwapContextWithReferral(poolId, principal, encodedFeeBps, preSqrtPriceX96, coreTarget, rebate, discount)`，将编码费率/协议费币腿、事前价格、交给池子执行的核心目标、active session principal 与推荐 `rebate` / `discount` 金额（`beforeSwap` 未向 Registry 取值的路径为 0）推入 transient 栈。
   - 对 exact-input 方向立即收取 input 侧费用：LP fee、扣除推荐返佣与折扣后的 protocol fee，以及留在 hook 的返佣托管部分（`SwapFacet.sol::_collectKnownInputFees`）。

2. **PoolManager 执行 swap**：核心 AMM 逻辑运行，价格移动。

3. **`afterSwap` 阶段**：
   - 通过 `MemeverseTransientState.consumeCurrentSwapContext(poolId)` 弹出 transient 栈，获取六字段 `SwapContext`（编码费率/协议费币腿、`preSqrtPriceX96`、`coreTarget`、`principal`、`rebate`、`discount`）。仅当 principal 非零时视为命中——此时仅减少 depth（不清字段，由下次 push 覆盖与 transient 交易结束清除保证无残留）；zero context（principal 为零或 depth 为 0）回退 `AccountSessionContextMissing`。重新推导的目标必须与储存值一致。
   - 将 `feeBps` 拆分为 LP fee bps 和 protocol fee bps，据此重新推导并核对核心目标，再校验核心 swap 是否完整成交。
   - 协议费要到核心 swap 之后才知的两条路径（路径 3/4：exact-in / 输出侧、exact-out / 输入侧，`!feeKnownInBeforeSwap`）在此经 `SwapFacet.sol::_decodeReferrer` 解码 `hookData`（非法载荷触发 `InvalidHookData()` 原子回滚整笔 swap），并在有推荐人时调 Registry `onReferredSwap(referee, referrerHint, currency, protocolFee)` 取返佣与折扣（`SwapFacet.sol::_settleReferralFee`），返回的折扣对已推导出的最终结算应用同一共享纯变换 `OrdinarySwapMath.sol::applyDiscount` 落折扣，不重跑整份结算推导；另两条路径只读 context 里的 `rebate` / `discount`，不再向 Registry 取值。每笔 swap 只向 Registry 问一次。
   - 校验最终用户金额和回调 delta 的可表示性。校验通过后，SwapFacet 经 delegatecall 调用 `DynamicFeeFacet.sol::updateAfterSwap`（与 §1.3 一致），传入 `preSqrtPriceX96` 与 swap 后价格，更新 EWVWAP 和冲击状态（静态费率模式池零状态写入）。
   - 对 exact-output 方向，基于实际成交金额收取 input 侧 LP fee 和 protocol fee；exact-out / 输出侧带折扣时 LP fee 改按未打折的核心输入沿刻度位图字边界分段回放计算（`OrdinarySwapMath.sol::calculateUndiscountedExactOutCoreInput`、`::inputLpFee`，按交易者裁切后的有效停止价步进），与无折扣时逐 wei 相等（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 [docs/spec/referral/README.md §21.3](spec/referral/README.md#213-报价可执行性与路径-2-回放的-v4-等构多段步进已解决)）。对 exact-input + output 侧 protocol fee 的场景，从实际 output 中扣除 protocol fee。
   - 当前实现中，Preorder settlement 的 hook self-call 不进入上述 `beforeSwap` / `afterSwap` 流程；其 callback 类型由 unlock payload 显式选择，费用与动态状态更新由 `SettlementFacet` 自己完成。非 self-call 的重入 swap 仍完整执行本流程。

### 4.5 安全属性

- Transient storage 的作用域为单笔交易，交易结束自动清除，无跨交易残留风险。
- 每次写入覆盖前值，同一交易内不存在数据竞争。
- Slot 由 keccak256 派生：独立 depth 槽与 swap-context 字段的 base 取 `keccak256 - 1`（context 字段再 `+ offset`）；per-pool lifecycle lock 取 `keccak256(abi.encode(SWAP_LIFECYCLE_LOCK_TAG, poolId))`，不减一。它们位于持久化 storage 布局之外，不会与常规 storage mapping 冲突。

### 4.6 Smart EOA transient session

本小节描述已落地的 Smart EOA transient session。源码已实现 `beginAccountSession()` / `endAccountSession()` ABI（`MemeverseUniswapHookUpgradeable.sol`）、Hook-owned transient `activePrincipal` slot、`SwapContext.principal` 第四字段与 `AccountSession*` 错误语义，并接入 `beforeSwap` / `afterSwap` callback 路径。

- Hook ABI 由合约账户直接调用：`beginAccountSession()` 只从直接 `msg.sender` 捕获 principal。写入前必须同时满足 `msg.sender.code.length != 0`、`activePrincipal == address(0)` 与 `swapContextDepth() == 0`；任一不满足都拒绝，不能覆盖或继承残留 context。code-length 只排除传统 EOA，不是账户认证或 allowlist，EIP-7702 delegated account 仍可被接受。
- 布局另设 Hook-owned transient `activePrincipal` 槽位，并为每层 `SwapContext.principal` 设按 `(poolId, depth)` 定位的独立槽位。context 共传递 principal、编码费率/协议费币腿、`preSqrtPriceX96`、`coreTarget` 与推荐的 `rebate` / `discount` 六项；principal 非零是其唯一 presence marker。
- `beforeSwap` / `afterSwap` 只使用 active session context 的 principal 作为 `DynamicFeeFacet` 执行 trader。Router、`hookData`、PoolManager callback caller、Universal Router `msgSender` 与 `tx.origin` 都不得提供或替代它；quote 的显式 `trader` 仍只是 preview 输入，Settlement runtime trader 保持 launcher-scoped `msg.sender`。
- `afterSwap` 只消费 pool 与 principal 均匹配的非零 context，匹配时减少 depth（不清字段，由下次 push 无条件覆盖与 transient storage 在交易结束自动清除保证无残留）；zero context 与 principal mismatch 分别回退 `AccountSessionContextMissing` 与 `AccountSessionPrincipalMismatch`，不能借由减小 depth 恢复。`endAccountSession()` 仅允许 active principal 在 `swapContextDepth() == 0` 时调用并清除 principal；missing、unauthorized 或未消费 context 均拒绝。`begin -> Router -> end` 必须处于同一不可 catch、全成全败 frame。`end` 的语义是主动让出 session：显式 `end` 清除 `activePrincipal`，使同一外层交易内的下一个 `begin` 能通过；省略 `end` 不会让该笔交易失败（交易结束时 EIP-1153 transient storage 自动清零 `activePrincipal`），但会让本笔交易后续的 `beginAccountSession()` 回退 `AccountSessionAlreadyActive`，因此多账户串行场景（如 ERC-4337 bundler 一笔 `handleOps([A, V])`）A 必须显式 `end`。
- 该实现不增加 Router trust / allowlist、签名、EIP-712、ERC-1271、principal 参数、持久状态或 session begin/end event；Permit2、quote 与 Settlement 既有语义不因 session 改变。

## 5. 当前已知边界提醒

- swap 当前规则主路径为 launch fee 衰减加显式 `Launcher -> Hook` preorder settlement。
- unlock 后的保护窗口是独立安全要求，不由 launch fee 或 preorder settlement 替代。
- 受保护公开 swap 的恢复时刻锚定实际 `Locked -> Unlocked` 迁移调用时间，再加上固定 `24 hours` 的 `UNLOCK_PROTECTION_WINDOW`。
- 注册中心当前把 `durationDays` 按 180 秒测试日换算；`unlockTime` 固定按 `endTime + 365 days` 派生。
