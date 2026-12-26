# 需求规格：GenesisCredit 多链自选领取与 Mint-on-claim 扩展

> 状态：Implemented in `Memeverse`（原 Locked for Implementation 需求规格；本仓合约 `src/credit/**`、测试、脚本与 `docs/spec/**` 已同步落地；跨仓联动清单见 §5.2）
> 关联运营方案：`Operation/campaigns/2026-12-25-season1-credit-airdrop.md`
> 关联前置需求：`docs/requirements/genesis-credit-real-fund-requirement.md`（主网开闸硬前置门禁，见 §4、§5）
> 代币符号口径：全仓统一沿用 `cr` 前缀（如 `crUUSD`、`crUETH`，与 `docs/operations.md`、`docs/GLOSSARY.md` 一致）

## 1. 背景与问题

当前 `src/credit/GenesisCredit.sol` 的领取机制为单链 Merkle 空投模型：

- 仅允许在构造时固化的单一 `homeChainEid` 上调用 `claim(amount, merkleProof)` 执行 `_mint`，其余链的 OFT 部署仅支持跨链桥接、不可直接领取。
- 每地址受 `claimed[msg.sender] == 0` 约束，生命周期内仅能领取一次，且本地无 `mintCap` 硬顶。

在多链生态冷启动及后续持续运营中，该设计存在三类摩擦：

1. **多链领取摩擦高**：目标用户分布在 Ethereum、Arbitrum、Base、BNB Chain 及 Solana（绑定 EVM 钱包领取）。仅开放单一 Home Chain 会导致小额用户（\$50–\$300）领取并跨链成本过高，直接拉低领取率。
2. **无法原生承接动态赠金与多波次扩展**：除静态追溯空投外，系统还需持续承接各类动态奖励、社区白名单、活动激励与非 EVM 绑定领取，且未来可能扩展多波次活动与多币种 Credit（如 `crUUSD`、`crUETH`）。
3. **Pre-mint 方案不可行**：多链自选领取无法预估各链领取占比，预铸造库存会导致单链耗尽与他链滞留，且未领额度回收与资金安全面均劣于按需铸造（Mint-on-claim）。

## 2. 核心目标与设计原则

- **支持多链自选领取（Mint-on-claim）**：用户可在开放目标链中自选一条链直接铸造领取，零跨链桥接摩擦；活动窗口结束后未领额度自动失效，不虚增流通量。
- **职责解耦与长期可演进**：将极简不可升级的 OFT 代币层（`GenesisCredit`）与通用业务分发层（`GenesisCreditDistributor`）彻底拆分，避免领取规则焊死在代币合约中；分发器按通用双原语抽象，覆盖未来多种运营方案变化而无需重改合约。
- **防跨链双花与防热签篡改**：EVM 静态空投由链上 `merkleRoot` 锁定 `(account, amount)`、由用户 EVM 离线签名授权选链锁并由后端签发 EIP-712 选链许可防跨链双花；动态赠金（非 Solana 池首次冻结出券同样校验 EVM 离线签名授权）与 Solana 绑定走独立分池的 EIP-712 凭证池，辅以永久冻结捆绑与确定性 `voucherId` 闭环防双花。
- **双层硬顶与分级暂停隔离**：代币层按 `minter` 设链级总 `mintCap`，分发层按 `campaignId` / `poolId` 设细粒度 `cap` 与单笔上限 `maxClaimAmount`；暂停领券与代币级全局冻结物理分离，不中断已流通 `crUUSD` 的创世参与、退款与跨链。
- **遵循仓内一致性**：沿用全仓 `NeverRenounceable` + `onlyOwner` 权限体系、OZ `StandardMerkleTree` 双哈希叶节点、`msg.sender` 校验权益 + `to` 必须等于 `msg.sender` 的自领收款接口风格，以及 `GenesisCreditRegistry` CREATE3 确定性部署规范。

## 3. 已定稿架构方案

### 3.1 合约职责拆分与部署形态

| 合约 | 升级性 | 部署拓扑 | 职责边界 |
| --- | --- | --- | --- |
| `GenesisCredit` | 不可升级（Plain OFT） | 每链按 `uAsset` 经 `GenesisCreditRegistry` CREATE3 部署 | 极简 ERC-20 + LayerZero OFT + `ERC20Pausable`（`INV-27`）+ `burn` + `renounceOwnership` 禁用 + `owner` 管理的按 `minter` 累计铸币上限与 `mint(to, amount)` 入口；**移除 `homeChainEid`、`merkleRoot`、`claimed`、`setMerkleRoot`、`claim`** |
| `GenesisCreditRegistry` | 不可升级 | 每链单例 CREATE3 | **移除 `homeChainEid` 构造参数与 immutable**；保持 `salt = keccak256(abi.encode(uAsset))`、18-decimal `uAsset` 纵深校验与 `NeverRenounceable`；在各链 `(OutrunDeployer, deployCaller, DEPLOYMENT_NONCE)` 三元组一致且外部 `uAsset` 地址一致的前提下（见 `docs/ARCHITECTURE.md` 与 `docs/operations.md`），同 `uAsset` 对应的 `GenesisCredit` 继续保持多链一致的 CREATE3 地址 |
| `GenesisCreditDistributor` | 不可升级 | 每链单例 CREATE3（支持多币种 Credit） | 承载通用的 `MerkleCampaign`（通道 A）与 `VoucherPool`（通道 B）双原语分发、EIP-712 验签、活动/池级窗口与限额控制、以及两级领券暂停；未来若引入全新链上状态机玩法（如线性 Vesting），直接部署新分发器并按安全轮换顺序在 `GenesisCredit` 上切换 `minter` 额度即可：先 `setMintCap(oldDistributor, 0)`（或 `<= minted[oldDistributor]`）封死旧分发器剩余额度，再 `setMintCap(newDistributor, chainCap)` 授权新分发器（`mintCap` 按 minter 独立累计，授权新 minter 不回收旧 minter 剩余额度，链级总上限由逐个封死旧 minter 维持）；`OutrunBackend` 按链配置各自 `verifyingContract` 与 `credit` 地址，不硬编码全链单一地址 |

### 3.2 `GenesisCredit` 代币层受限铸币接口

- **按 `minter` 维护单调累计模型**：记录 `mintCap[minter]` 与 `minted[minter]`（`minted` 单调递增，避免并发领券时 `owner` 调额产生竞态抢跑）。
- **`setMintCap(address minter, uint256 newCap)`（`onlyOwner`）**：
  - 校验 `minter != address(0)`（**不限制 `minter` 必须为合约地址**，允许为 `GenesisCreditDistributor`、未来新分发合约、`owner` 多签本身或受限团队运营地址）；
  - 允许上调扩容，也允许下调至 `<= minted[minter]` 立即封顶/撤销该 `minter` 后续铸币能力（不影响已铸造部分）；触发 `MintCapUpdated` 事件。
- **`mint(address to, uint256 amount)`**：
  - 校验 `to != address(0)`、`amount != 0`、`minted[msg.sender] + amount <= mintCap[msg.sender]`（实现采用防溢出/下溢写法）；
  - 更新 `minted[msg.sender] += amount` 后执行 `_mint(to, amount)`（受 `ERC20Pausable` `_update` 统一暂停门控，遵循 `INV-27`），并触发专用 `Minted(minter, to, amount)` 事件，以便索引器明确区分 Mint-on-claim 增发与 LayerZero OFT `_credit` 跨链入账（二者均会触发 `Transfer(0x0, to, amount)`）。
- **团队临时直铸复用单一入口（不另设无上限 `ownerMint`）**：
  - 平时仅给分发合约配置 `mintCap`，`owner` / 运营地址默认额度为 `0`；
  - 未来若遇临时运营直发或超大额合作方发放需求，`owner` 多签可为自身或受限运营地址按需批精确增量额度（`setMintCap`）并直接调用 `mint(to, amount)`（多签可通过 MultiSend 打包为单笔原子交易，铸完即自动归零剩余额度），保持全合约非跨链增发走单一可审计入口、无无上限后门。
- **LayerZero OFT 跨链不占用 `mintCap`**：跨链接收经 OFT `_credit` → `_mint` 执行（跨链总供给守恒，源端已 `_burn`），不计入 `minted[minter]`、不受 `mintCap` 限制。
- **sink-only 转移门与空 sink 发行停机**：`setCreditSink(sink, enabled)`（owner-only、不受 pause 阻断、`sink == address(0)` revert `ZeroAddress()`、仅标志实际变更时调整计数并 emit `CreditSinkUpdated`）注册的 sink 至少须含 `POLendUpgradeable`；非零 `mint` 与 OFT 入站 `_credit` 要求 sink 集非空（`creditSinkCount > 0`），空 sink 集时非零发行 revert `CreditSinksNotConfigured`（零值发行与零值移动均豁免）；非 mint/burn 的非零移动（`transfer` / `transferFrom`）要求两侧至少一侧为已注册 sink，否则 revert `NonSinkTransfer`（用户↔用户含自转恒阻断；burn 豁免）
- **OFT 仅限本人桥（source-side self-only `send`）**：`send` 要求收款人等于发送人（`SendParam.to == msg.sender`），否则在 burn 之前 revert `OFTRecipientMismatch`；暂停态下 `EnforcedPause` 优先于自桥校验与一切 sink 类错误
- **所有权转移与 LayerZero delegate 同步**：`GenesisCredit.transferOwnership(address newOwner)` 覆盖 OZ `Ownable`：非 `owner` revert `OwnableUnauthorizedAccount`、`newOwner == address(0)` revert `OwnableInvalidOwner`；成功时除 `super.transferOwnership(newOwner)` 外原子调用 `endpoint.setDelegate(newOwner)`（LayerZero EndpointV2），使合约 `owner` 与 endpoint delegate 保持同步（owner == delegate）；每次所有权转移后须核验该一致性。

### 3.3 `GenesisCreditDistributor` 通道 A：通用 `MerkleCampaign`（静态快照池）

按**调用方显式指定**的 `uint256 campaignId` 隔离管理（避免多链因单链活动导致自增 ID 漂移），支持多波次、多币种、多链自选与纯链上无后端 Merkle 两种模式：

- **数据结构（`MerkleCampaign`）**：
  - `address credit`：目标 `GenesisCredit` 地址，**创建时须非零且创建后永久锁定不可修改**（`credit != address(0)` 同时作为活动存在性守卫：`create` 拒绝覆写已有 ID，`update` 与 `claim` 拒绝不存在的 ID）。创建时（`createMerkleCampaign`）必须校验 `IERC20Metadata(credit).decimals() == 18`，并以 `IGenesisCredit(credit).mintCap(address(this))` / `minted(address(this))` / `remainingMintCap(address(this))` 接口探针匹配饱和公式 `remaining == (cap > minted ? cap - minted : 0)`；失败 revert `InvalidCredit()`（无代码/返空目标空数据 revert），通过后永久不可变。
  - `bytes32 merkleRoot`：公开快照根（OZ `StandardMerkleTree` 双哈希叶节点：`keccak256(bytes.concat(keccak256(abi.encode(msg.sender, amount))))`）；允许建池时暂设 `bytes32(0)`，但 `merkleRoot == bytes32(0)` 时领券必 revert。
  - `bool requireSigner`：**创建时永久锁定的认证模式开关**（`MerkleCampaign` 存储布局中 `requireSigner` 与 `address credit` / `uint64 startTime` / `bool paused` 共用 slot 0，`address signer` 与 `uint64 endTime` 共用 slot 1，零额外槽位开销）：
    - `requireSigner == true`：多链自选模式，创建与更新 `signer` 均**强制 `signer != address(0)`**（杜绝运维误将热签置零导致活动静默降级为无签名纯 Merkle 引发跨链双花）；
    - `requireSigner == false`：纯链上无后端模式，强制 `signer == address(0)`，领券时仅校验 `merkleProof` 并**跳过 `deadline` 与 `signature` 校验**；该模式无 `chainId` / EIP-712 域绑定，**严格限定单链独占部署**（不得在多链复用相同 `campaignId` / `merkleRoot`），任何多链自选/多链分发活动**必须**使用 `requireSigner == true`。
  - `address signer`：热签地址（仅在 `requireSigner == true` 时有效且可由 `owner` 轮换为新的非零地址）。
  - `uint64 startTime` / `uint64 endTime`：时间窗（`0` 表示不限；非零时链上闭区间硬校验 `block.timestamp >= startTime` 且 `block.timestamp <= endTime`；两者均非零时校验 `startTime <= endTime`）。
  - `uint256 cap` / `uint256 minted`：该活动在本链的独立铸币上限与已铸造累计额；允许 `cap == 0` 创建与 `newCap <= minted` 降顶封存。
  - `bool paused`：该活动的独立暂停开关。
- **防重、调用模型与事件**：
  - 防重映射：`claimed[campaignId][msg.sender]`（记录已领金额，非零即拒绝重复领取；`owner` 更新 `merkleRoot` 不清空已领记录）。
  - 领取入口：`claimMerkle(uint256 campaignId, uint256 amount, bytes32[] calldata merkleProof, address to, uint256 deadline, bytes calldata signature)`。
  - **本人调用 + 收款人绑定本人**：校验 `msg.sender` 属于 Merkle 快照名单、`to == msg.sender`（`to == address(0)` revert `ZeroAddress()`、指定他人收款 revert `RecipientMismatch`，任意收款人指定不受支持）、`amount != 0`，先写入 `claimed` 与 `minted` 再调用 `credit.mint(to, amount)`，并触发含 `(campaignId, credit, account = msg.sender, to, amount)` 的领券事件（配置变更触发活动创建/更新事件）。
  - **EIP-712 选链许可（仅 `requireSigner == true` 时校验）**：
    - Domain 绑定 `(name, version, block.chainid, address(this))`（精确 `name`/`version`/Typehash 字面量在实现期随 `docs/spec/**` 一并固化）；
    - 签名结构体绑定 `(campaignId, credit = campaign.credit, account = msg.sender, deadline)`（显式绑定 `credit` 以在多币种单例下从密码学层面杜绝跨链 ID 错配导致的错币种铸造；金额由 `merkleRoot` 锁定，收款人 `to` 必须等于 `msg.sender` 本人（不在签名摘要内，链上强制））；
    - 校验 `block.timestamp <= deadline` 且 `ECDSA.recover(digest, signature) == campaign.signer`。
- **配置可变性（`onlyOwner`）**：创建后 `credit` 与 `requireSigner` 均不可变；`merkleRoot`、`signer`（`requireSigner == true` 时须非零）、`startTime`、`endTime`、`cap`、`paused` 均支持按运营需要动态更新（含暂停态下执行运维修复）。

### 3.4 `GenesisCreditDistributor` 通道 B：通用 `VoucherPool`（动态凭证池）

按**调用方显式指定**的 `uint256 poolId` 隔离管理，统一承接各类动态激励、社区白名单、生态活动以及 Solana 合格地址绑定 EVM 领取：

- **数据结构（`VoucherPool`）**：
  - `address credit`：目标 `GenesisCredit` 地址，**创建时须非零且创建后永久锁定不可修改**（`credit != address(0)` 同时作为池存在性守卫，拒绝覆写已有 ID 与访问不存在的 ID）。创建时（`createVoucherPool`）必须校验 `IERC20Metadata(credit).decimals() == 18`，并以 `IGenesisCredit(credit).mintCap(address(this))` / `minted(address(this))` / `remainingMintCap(address(this))` 接口探针匹配饱和公式 `remaining == (cap > minted ? cap - minted : 0)`；失败 revert `InvalidCredit()`（无代码/返空目标空数据 revert），通过后永久不可变。
  - `address signer`：必填非零热签地址（不同风险等级的业务池须使用独立热签私钥隔离故障域，不得与通道 A 或其他风险域共用）。
  - `uint64 startTime` / `uint64 endTime`：时间窗（与通道 A 对称：`0` 表示不限；非零时闭区间硬校验 `block.timestamp >= startTime` 且 `block.timestamp <= endTime`；两者均非零时校验 `startTime <= endTime`）。
  - `uint256 cap` / `uint256 minted`：该池在本链的独立铸币上限与已铸造累计额；允许 `cap == 0` 创建与 `newCap <= minted` 降顶封存。
  - `uint256 maxClaimAmount`：单笔领取硬上限（须 `> 0`，与 `cap` 独立校验不要求 `maxClaimAmount <= cap`，以便支持 `cap == 0` 建池及降 `cap` 封存）；用于防止单张凭证业务计算错误，而热签泄露敞口由分批小步调高的 `pool.cap` 兜底。
  - `bool paused`：该池的独立暂停开关。
- **防重、调用模型、重试冻结规范与大额拆分**：
  - 防重映射：`usedVoucher[poolId][bytes32 voucherId]`（按 `voucherId` 防重，同一地址可分批领取多笔不同来源赠金）。
  - 领取入口：`claimVoucher(uint256 poolId, bytes32 voucherId, uint256 amount, address to, uint256 deadline, bytes calldata signature)`。
  - **与通道 A 对称的本人调用模型**：校验池存在、未暂停、在时间窗内、`to == address(0)` 时 revert `ZeroAddress()`、`to != msg.sender` 时 revert `RecipientMismatch`（收款人绑定领券人本人，与通道 A 同口径）、`amount != 0`、`amount <= pool.maxClaimAmount`、`block.timestamp <= deadline`、`!usedVoucher[poolId][voucherId]`、`pool.minted + amount <= pool.cap`。
  - **EIP-712 凭证签名**：
    - Domain 绑定 `(name, version, block.chainid, address(this))`；
    - 签名结构体绑定 `(poolId, voucherId, credit = pool.credit, account = msg.sender, amount, deadline)`；
    - 校验 `ECDSA.recover(digest, signature) == pool.signer`。
  - 先标记 `usedVoucher[poolId][voucherId] = true` 并累加 `pool.minted += amount`，再调用 `IGenesisCredit(pool.credit).mint(to, amount)`，并触发含 `(poolId, voucherId, credit, account = msg.sender, to, amount)` 的领券事件（配置变更触发池创建/更新事件）。
  - **永久冻结捆绑、出券鉴权与同链重试规范（防止代锁与聚合/重签双花）**：
    1. 非 Solana 的普通 EVM `VoucherPool` 在首次冻结新批次并锁定目标链前，后端须校验来自 `evmAddress` 的域隔离 EVM 离线签名意图（包含应用域、环境、`poolId`、`evmAddress`、`targetChainId` 及带有效期的单次 `nonce`，防第三方代锁高 Gas 链与旧签名重放）；Solana 专属池（已在 §3.5 完成双签）与对已冻结 `voucherId` 的同链重试豁免该次签名；
    2. 任何待领奖励记录一旦出券，即在后端数据库**永久冻结**到确定性 `(poolId, chainId, voucherId, amount)` 捆绑，禁止对已出券记录重新合并或切链；
    3. 交易失败、签名过期或热签轮换后，用户可**无限制发起同链重试**——后端必须复用完全相同的 `(poolId, chainId, voucherId, amount)`，仅刷新 `deadline` 重新签发（链上 `usedVoucher[poolId][voucherId]` 保证至多成功 1 次，零双花风险）；
    4. 用户后续新解锁的奖励自动形成新的独立 `voucherId`，不与已出券批次混合。
  - **超大额发放处理**：若单用户单次待领总额超过 `maxClaimAmount`，后端自动按 `<= maxClaimAmount` 拆分为多张独立 `voucherId` 由前端依次引导领取；超大额定向合作款亦可直接走 §3.2 的 `owner` 多签 `setMintCap + mint`。
- **配置可变性（`onlyOwner`）**：创建后 `credit` 不可变；`signer`（须非零）、`startTime`、`endTime`、`cap`、`maxClaimAmount`（须非零）、`paused` 均支持按运营需要动态调整（含暂停态下执行运维修复）。

### 3.5 Solana 合格地址绑定 EVM 领取流程（默认模式 B）

合约层保持纯通用双原语，**不引入任何 Solana 专属逻辑或链上 Ed25519 验签**：

- **默认业务流程（开领期随时绑定、当场秒领）**：
  1. 窗口期内，Solana 合格用户在前端连接 Solana 钱包（如 Phantom / Solflare）**并连接目标 EVM 钱包**（移除纯手工输入 EVM 地址，消除误填 CEX 充值地址或拼写错永久锁死风险）；
  2. 先由目标 EVM 钱包完成一次离线签名证明控制权，再由 Solana 钱包完成一次**域隔离离线消息签名**（消息体必须包含应用域、主网/测试网环境、`poolId`、`solanaAddress`、`evmAddress`、`targetChainId` 与 nonce，防跨环境/跨季重放）；
  3. 后端同时验签通过、核对 Solana 快照资格后，在数据库按 `(poolId, solanaAddress) -> (evmAddress, chainId)` 原子锁定（每个 `poolId` 下 1 个 Solana 地址限绑 1 次，目标 EVM 地址不限重复绑定多个 Solana 地址）；
  4. 后端按**单 Solana 地址独立出券**，采用由 `(poolId, solanaAddress)` 确定性派生的 `voucherId` 签发专属 Solana `poolId` 的通道 B EIP-712 凭证（既在链上强制实现同一 `poolId` 下 1 Solana 地址仅可领 1 次，又天然避免多 Solana 地址合并到同一 EVM 地址时超出单笔 `maxClaimAmount`）；用户使用已绑定的 EVM 钱包调用 `claimVoucher` 领取，失败/过期可无限同链重试。
- **风控策略**：Solana 使用独立 `poolId` 与独立热签 `signer`，按单地址最高档配置 `maxClaimAmount`（例如 Season 1 设为 `$300`）与硬截止 `endTime`，并采用**分批小步上调 `cap`**降低热签泄露敞口。
- **模式兼容性**：若未来运营改为「开领前预注册绑定 → T0 一次性打包进 EVM `MerkleCampaign`」或「预热绑定进 Merkle + 开领后补绑走 `VoucherPool`」，当前合约无需任何修改即可直接支持。

### 3.6 双层风控、权限边界与两级暂停隔离

- **权限体系**：遵循仓内 `NeverRenounceable` + `onlyOwner` 统一口径，不引入额外 `pauser` 角色；`owner`（多签）控制 `GenesisCredit` 的 `setMintCap` / `pause` / `unpause` 以及 `GenesisCreditDistributor` 的活动/池配置与暂停；热签 `signer` 仅拥有链下签发许可能力，无任何链上配置权限。**移除 `homeChainEid` 后每条链均具备本地铸币入口，因此所有目标链的 `GenesisCredit.owner`（`creditDelegate`）必须统一配置同等安全级别的多签，禁止任一链使用弱 EOA**。
- **热签故障域隔离与恢复纪律**：通道 A 与不同风险等级的通道 B 池强制使用独立热签私钥；任何活动/池因疑似热签泄露暂停后，**必须在暂停态下先轮换 `signer` 为新私钥**，方可解除暂停（防止攻击者预签的长 `deadline` 凭证在恢复瞬间生效）。
- **双层硬顶（Defense-in-Depth）**：
  1. `GenesisCredit` 层：`minted[distributor] + amount <= mintCap[distributor]`（每链总铸造熔断上限）；
  2. `GenesisCreditDistributor` 层：单 `campaignId` / 单 `poolId` 各自独立的 `cap`（及通道 B 的 `maxClaimAmount`）。
- **两级领券暂停 + 代币级核弹暂停隔离**：
  1. **单活动/单池暂停**（`GenesisCreditDistributor` 的 `campaign.paused` / `pool.paused`）：某一池热签疑似泄露时仅熔断该池，其余空投池与动态池照常运行；
  2. **分发器全局暂停**（`GenesisCreditDistributor.pause()` / `unpause()`）：仅门控 `claimMerkle` / `claimVoucher` 领券入口（不阻断 `onlyOwner` 配置/轮换/单池暂停操作），一键冻结本链全部领券铸币；隔离范围仅覆盖领券 mint（claim-mint only），不影响 POLend sink 一侧路径（杠杆创世托管/退款/finalize 销毁）与 self-recipient OFT 跨链，用户↔用户转账恒被 sink gate 阻断、与分发器暂停无关；
  3. **代币级全挡暂停**（`GenesisCredit.pause()` / `unpause()`，沿用 `INV-27`）：极端代币级事故下全挡所有 ERC-20 状态变更（含 `transfer`、`mint`、`burn`、POLend 信用路径与 OFT 收发）。

## 4. 关键不变量与验收边界

1. **CREATE3 确定性与条件同址**：移除 `homeChainEid` 后，`GenesisCreditRegistry` 保留按 `uAsset` 的确定性 CREATE3 地址推导；当跨链 `(OutrunDeployer, deployCaller, DEPLOYMENT_NONCE)` 三元组及外部 `uAsset` 地址一致时，`GenesisCredit` 在各目标链上保持同址；`GenesisCreditDistributor` 亦通过 CREATE3 部署并由后端按链独立配置 `verifyingContract`。
2. **跨链供给守恒不受限**：`GenesisCredit` 的 LayerZero OFT `_debit` / `_credit` 不消耗也不受 `mintCap` 约束，跨链桥接与多链 Mint-on-claim 互不干扰；`GenesisCredit.mint` 额外触发 `Minted` 事件以与 OFT 入账区分。
3. **双层硬顶单调不可越界**：任一 `minter` 在 `GenesisCredit` 上累计铸造量永不超过 `mintCap[minter]`；任一 `campaignId` / `poolId` 在 `GenesisCreditDistributor` 上累计铸造量永不超过其 `cap`，通道 B 单笔永不超过 `maxClaimAmount`；所有 `cap` 均支持 `0` 初始化与 `newCap <= minted` 封顶且无算术下溢/溢出异常。
4. **跨链防重、认证模式不可变与资产绑定**：
   - `MerkleCampaign`：`credit` 与 `requireSigner` 创建后永久锁定；`requireSigner == true` 时强制 `signer != address(0)`，金额由 `merkleRoot` 硬锁定，`msg.sender` 由链上验签，`chainId`、`verifyingContract`、`campaignId`、`credit` 由 EIP-712 硬绑定，同一 `campaignId` 同链每地址仅可领一次；
   - `VoucherPool`：`credit` 创建后永久锁定，`signer != address(0)`，同一 `(poolId, voucherId)` 仅可使用一次，`chainId`、`verifyingContract`、`poolId`、`voucherId`、`credit`、`account`、`amount`、`deadline` 全部受 EIP-712 签名覆盖。
5. **链下-链上防双花与重试闭环**：通道 A 锁链与通道 B 非 Solana 池首次冻结出券前均校验域隔离 EVM 离线签名授权（通道 B 绑定带有效期单次 `nonce`），锁链/冻结后支持无限同链重试且不开放公开自动改链；通道 B 出券永久冻结捆绑、重签复用原 `voucherId`，Solana 绑定采用 EVM 控制权验签 + 域隔离 Ed25519 签名 + 按 `(poolId, solanaAddress)` 原子锁定与确定性 `voucherId`。
6. **暂停隔离不变量**：`GenesisCreditDistributor` 暂停只阻断领券 mint（claim-mint only）、不阻断管理员修复操作，不影响 `POLendUpgradeable` sink 一侧路径与 self-recipient OFT 跨链；用户↔用户转账恒被 sink gate 阻断，与分发器暂停无关；`GenesisCredit` 暂停沿用 `INV-27` 阻断全部 ERC-20 状态变更（含 `mint` 领券）。
7. **所有权不可放弃与多签一致**：`GenesisCredit`、`GenesisCreditRegistry`、`GenesisCreditDistributor` 均强制禁用 `renounceOwnership`，且全链 `GenesisCredit` `delegate`/`owner` 统一使用同级别多签。
8. **主网开闸硬前置门禁**：合约开发与测试网联调可与 `docs/requirements/genesis-credit-real-fund-requirement.md` 并行推进，但**主网向任何分发器授予非零 `mintCap`（开启领券）必须以真实资金成盘约束需求定稿并上线生效为硬前置条件**。
9. **credit 创建期接口探针与永久不可变**：`GenesisCreditDistributor` 的 `createMerkleCampaign` / `createVoucherPool` 在锁定不可变 `credit` 前必须校验 `credit != address(0)`（`ZeroAddress()`）、`IERC20Metadata(credit).decimals() == 18`，并以 `IGenesisCredit(credit).mintCap(address(this))` / `minted(address(this))` / `remainingMintCap(address(this))` 接口探针匹配饱和公式 `remaining == (cap > minted ? cap - minted : 0)`；失败 revert `InvalidCredit()`（无代码/返空目标空数据 revert），通过后 `credit` 永久不可变。
10. **所有权转移与 LayerZero delegate 同步**：`GenesisCredit.transferOwnership(newOwner)` 覆盖 OZ `Ownable`（非 `owner` revert `OwnableUnauthorizedAccount`、零地址 `newOwner` revert `OwnableInvalidOwner`），除 `super.transferOwnership(newOwner)` 外原子调用 `endpoint.setDelegate(newOwner)`，保持合约 `owner` 与 LayerZero EndpointV2 delegate 一致（owner == delegate parity）。

## 5. 跨仓联动与落地清单

### 5.1 本仓（`Memeverse`）实现范围与多链激活时序
- **合约与接口**：
  - 重构 `src/credit/GenesisCredit.sol` 与 `src/credit/interfaces/IGenesisCredit.sol`（移除 `homeChainEid` 与 Merkle 领取，新增按 `minter` 的 `mintCap` / `minted` / `setMintCap` / `mint` 及 `MintCapUpdated` / `Minted` 事件）；
  - 调整 `src/credit/GenesisCreditRegistry.sol` 与 `src/credit/interfaces/IGenesisCreditRegistry.sol`（移除 `homeChainEid` 参数与 immutable）；
  - 新增 `src/credit/GenesisCreditDistributor.sol` 与 `src/credit/interfaces/IGenesisCreditDistributor.sol`（实现调用方指定 ID 的 `MerkleCampaign` + `VoucherPool`、不可变 `credit`/`requireSigner`、含 `credit` 绑定的 EIP-712、两级暂停、`NeverRenounceable` 与完备事件面）。
- **部署与冒烟脚本**：
  - 更新 `script/MemeverseScript.s.sol`（移除 `GENESIS_CREDIT_HOME_EID` 依赖，新增每链 `GenesisCreditDistributor` CREATE3 部署与 `predict` 支持），并同步更新依赖 `GENESIS_CREDIT_HOME_EID` 的 `script/LzCreditSmoke.s.sol` 与 `.env.example`（若为分发器新增独立部署 batch，同步更新 `script/deploy.sh`）。
- **多链 Fail-Closed 激活顺序**（部署期无交叉初始化接线，由后置配置顺序保证安全）：
  1. 各链经 CREATE3 部署 `GenesisCreditRegistry`（早于 `POLendUpgradeable`）与 `GenesisCreditDistributor`；
  2. 各链调用 `GenesisCreditRegistry.deployCredit` 部署 `GenesisCredit`（各链 `creditDelegate` 统一指向多签；手动 `deployCredit` 不注册任何 sink）；
  3. 各链调用 `GenesisCredit.setCreditSink(POLendUpgradeable, true)` 注册 `POLendUpgradeable` 为本链 credit 的 sink 并读回断言 `isCreditSink(POLendUpgradeable) == true`（空 sink 集时非零 mint 与 OFT 入站 revert `CreditSinksNotConfigured`，本步须在 `setPeer` / 活动创建与最后的 `setMintCap` 开闸之前完成）；
  4. 各链完成全网 `GenesisCredit.setPeer` 跨链配对接线；
  5. 各链 `GenesisCreditDistributor` 执行 `createMerkleCampaign` / `createVoucherPool`，并在 `OutrunBackend` 登记每链 `(verifyingContract, credit, campaignId/poolId)`；
  6. 确认 `docs/requirements/genesis-credit-real-fund-requirement.md` 已在主网生效后，**最后**执行 `GenesisCredit.setMintCap(distributor, chainCap)` 开闸（默认 `mintCap == 0` 保证配置期间零铸造）。
- **测试覆盖**：
  - 重写/扩展 `test/credit/` 单元测试、边界与 Fuzz 测试（双层 cap 边界、并发调 cap 与 `newCap <= minted` 防下溢、EIP-712 跨链/跨合约/错 `credit`/过期/错误签名重放、`requireSigner` 不可变与两种模式独立验证、`credit` 不可变、调用方指定 ID 防覆写、两级暂停隔离与暂停态管理员轮换、OFT 跨链不占 `mintCap`、POLend 集成兼容性）。
- **生效规范同步（`docs/spec/**` 及根文档）**：
  - 按 `gate.sh` 与 doc-round 流程同步更新 `docs/spec/access-control.md`、`docs/spec/events.md`、`docs/spec/invariants.md`（更新 `INV-27` 及新增铸币上限/分发器不变量）、`docs/spec/polend/core.md`、`docs/spec/polend/genesis.md`、`docs/spec/upgradeability.md`、`docs/spec/verse/deployment.md`，以及 `docs/SECURITY_AND_APPROVALS.md`、`docs/GLOSSARY.md`、`docs/ARCHITECTURE.md`、`docs/implementation-map.md`、`docs/operations.md`。

### 5.2 下游跨仓联动清单（分仓后续推进）
- **`OutrunBackend`（签发、准入与绑定服务）**：
  - **按链独立配置**：按链维护 `(chainId, verifyingContract, credit, campaignId/poolId)` 与独立分域的热签私钥，不硬编码全链同址；
  - **失效闭合守卫（fail-closed）**：当同一 `campaignId` / `merkleRoot` 已在任一其他链上激活/登记，或本次配置后将出现在多于一条链上时，`OutrunBackend` 配置门禁与部署清单的人工核验项（`MemeverseScript.s.sol` 仅部署 registry/distributor，不校验 campaign/pool 配置；仓内无自动部署检查）**MUST** 拒绝配置 `requireSigner == false` 的纯 Merkle 活动（配置/发布侧硬拒绝，不依赖链上强制）；多链自选/分发活动必须使用 `requireSigner == true`；
  - **通道 A 选链授权、原子锁与同链重试**：锁链前校验来自 `evmAddress` 的域隔离 EVM 离线签名意图，数据库对 `(campaignId, evmAddress)` 原子锁定目标 `chainId` 并签发短有效期 `deadline` 的 EIP-712 选链许可；交易失败或签名过期支持**无限同链重试**（刷新 `deadline` 重签同一锁定链），**不开放公开自动改链**（仅极端单链永久停摆场景下经旧签名过期 + 旧链 finalized `!claimed` 核验后人工介入）；
  - **通道 B 鉴权、永久冻结捆绑与同链重试**：非 Solana 池首次冻结新批次前校验带有效期单次 `nonce` 的域隔离 EVM 离线签名意图（豁免已完成 §3.5 双签的 Solana 池与已冻结 `voucherId` 的同链重试）；待领奖励出券时永久冻结到确定性 `(poolId, chainId, voucherId, amount)`；失败/过期/轮换热签后同链重试严格复用原 `voucherId` 仅刷新 `deadline`；新奖励独立生成新 `voucherId`；单笔超 `maxClaimAmount` 自动拆分为多张独立 `voucherId`；
  - **Solana 绑定服务**：同步校验目标 EVM 钱包签名（控制权证明）与域隔离 Solana Ed25519 签名，按 `(poolId, solanaAddress) -> (evmAddress, chainId)` 原子锁定（每个 `poolId` 下限绑 1 次），按单 Solana 地址使用由 `(poolId, solanaAddress)` 确定性派生的 `voucherId` 签发专属 `poolId` 凭证；
  - **准入前额度拦截与全局预算台账**：锁链/出券前校验双层剩余 `cap` 及跨链全局预算（**扣除已锁/已冻结未领额度**），某链快满时提前通知前端临时置灰该链避免锁死新用户，同时配合多签小步上调 `cap` 与换季 `mintCap` 对账收口（链下金额统一量化为 `1e12` wei 整数倍，对齐 LayerZero OFT `sharedDecimals = 6`）。
- **`OutrunDapp`（前端领取与绑定页）**：
  - 追溯空投领取页：支持免签名查资格、展示各链预估 Gas 与「锁链后仅限该链领取、失败可同链重试」二次确认提示、触发 EVM 离线签名锁链（收款地址 `to` 固定为领取人本人 `msg.sender`，不支持自定义收款地址），调用 `claimMerkle`，交易失败或过期提供一键「同链重试」；对后端标记临近满额的链自动置灰；
  - Solana 绑定页：集成 Phantom / Solflare 钱包与目标 EVM 钱包双连接（禁止纯手工输入 EVM 地址），引导完成 EVM 控制权签名 + Solana 离线绑定签名后调用 `claimVoucher`（支持失败同链重试）；
  - 动态奖励中心：展示待领动态赠金、目标链预估 Gas 与「冻结出券后仅限该链领取、失败可同链重试」确认提示，引导完成 EVM 离线签名授权冻结后调用 `claimVoucher`（对超 `maxClaimAmount` 的自动拆分多券引导依次领取，并支持失败同链重试）。
- **`OutrunBook`（对外文档）**：
  - 更新 `memeverse/genesis-credit.md`：说明多链自选 Mint-on-claim 机制、Solana 绑定领取流程、领取窗口与已铸造 `crUUSD` 永久有效规则（同步统一 `cr` 前缀符号）。
