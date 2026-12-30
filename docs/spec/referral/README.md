# Memeverse 推荐返佣（Referral）规范

本文档是推荐返佣（Referral）域的 canonical home：绑定状态机、按笔归因与绑定、外部 registrar、活跃/档位、分账与折扣、四路径结算资金流、返佣账本与 custody 领取、Lens 预览、接口/事件/错误、权限、不变量、升级与期限、部署与验收以本文为域内 canonical home；文档分层与冲突状态机（fail-closed）见 [docs/ARCHITECTURE.md §2](../../ARCHITECTURE.md#2-文档分层与真源规则)。索引登记见 [docs/spec/README.md](../README.md#1-文档地图按-region) §1（`referral/` 区）与 §2.12。

## 1. 范围与文档状态

本文描述推荐返佣服务；各部分的实现与验证状态见「文档状态」。

- **文档状态**：本文是规范性规范，正文描述的要求默认是规范要求，不使用行内证据标签；实现证据见 [docs/IMPLEMENTATION_EVIDENCE.md](../../IMPLEMENTATION_EVIDENCE.md)，架构决策见 `docs/adr/README.md`（`docs/adr/` 纳入 Git 版本控制，`local_only: false`，随代码历史、CI 与外部审计共享；ADR 可以引用代码），代码引用仅作可追溯性锚点。Registry、hook、Lens 与部署脚本已实现并有测试覆盖。实现：`src/referral/MemeverseReferralRegistryUpgradeable.sol`（绑定、档位、期限、返佣账本、`claimRebate`、视图、事件、`setHook`）；`MemeverseUniswapHookUpgradeable.sol`、`SwapFacet.sol` 与 `OrdinarySwapMath.sol`（首笔绑定与四条路径的折扣结算）；`MemeverseUniswapHookLens.sol`（`quoteSwapWithReferrer`）；`script/DeployReferralRegistry.s.sol` 与 `script/DeployMemeverseHookProxy.s.sol`。测试：`test/referral/ReferralRegistry*.t.sol`、`test/referral/ReferralHookReferral.t.sol`、`test/referral/ReferralSwapSettlement.t.sol`、`test/referral/ReferralSwapDifferential.t.sol`、`test/referral/ReferralSwapInvariant.t.sol`、`test/referral/ReferralLensQuote.t.sol`、`test/referral/ReferralEndToEnd.t.sol`、`test/referral/fork/ReferralSwapFork.t.sol`、`test/swap/libraries/OrdinarySwapMath.t.sol`、`test/script/DeployReferralRegistry.t.sol`、`test/script/DeployMemeverseHookProxy.t.sol`。swap 四路径不变量套件（§22.2 第 5、6、10、11 条）已落地并通过：`ReferralSwapInvariantTest` 与 `ReferralSwapWordEdgeTest`（同在 `test/referral/ReferralSwapInvariant.t.sol`），2026-12-14 实测 11 passed（13 条不变量，256 轮 / 128,000 次调用）。报价、可执行性与路径 2 回放的 v4 等构多段步进方案已获批准并采纳（§21.3、§23.3），原跨刻度位图字边界与恰好填满交易者内部价格限制的偏差已消除。§22 是验收标准；当前状态（fork 套件已运行通过，2026-12-19；评审状态见 §22.5）。既有代码（swap 四路径结算、协议费币腿解析、account session）的行为以代码与测试证据为准。四路径的协议费币腿选择、容量与价格限制规则不变；结算数学已增加折扣项（§9.3）。`[未知]` 表示仓库内无部署级最终值（§21）。
- **全新部署**：新建 Registry 与 hook 的 referral 路径，整体替换旧 referral 字段、事件与入口（代码中已删除，清单见 §20）；不保留旧字段、旧 API、旧事件、旧存储布局或迁移逻辑。
- **覆盖范围**：绑定状态机、按笔归因与绑定、外部 registrar、活跃/档位/epoch、分账/折扣/期限、四路径结算资金流、返佣账本/custody/领取、Lens 预览、接口/事件/错误、权限、不变量、升级与期限延长、部署配置与验收。
- **不做**：
  - pause：发现问题靠升级、移除 registrar 或停止前端，不靠暂停开关。
  - 跨链同步：合约没有跨链通道；绑定按链独立，由集成方在用户每条链的首笔 swap 传地址完成（§11）。
  - 按币种分别绑定。
  - 按推荐人的金额上限：成本由总让利和 730 天返佣期限约束。
  - 链下映射服务、预言机、转发器/adapter。
- **不在本服务实现范围**：外部 registrar（活动方合约，仓库外，由活动方实现）；前端（推荐页、claim 页在合约完成后实现）。
- **旧机制删除**：旧推荐机制已从代码中删除（§20）。其它文档在 spec 阶段先行对齐本文时附带的旧机制事实与删除 / 变更说明不再描述现状；推荐服务规则的 canonical home 为本文，文档分层与冲突状态机见 [docs/ARCHITECTURE.md §2](../../ARCHITECTURE.md#2-文档分层与真源规则)。
- **与其它 canonical home 的分工**：swap 四路径结算本体见 [uniswap-v4.md §3.1–§3.2](../swap/uniswap-v4.md#31-普通动态-swap-的一次选费与四路径)。`uniswap-v4.md` §3.1 的核心目标表是折扣为 0 的基准；路径 1 的核心输入目标与路径 2 的核心输出目标是本文对该表的调整。`quoteSwapFeeWithContext` bridge（`DynamicFeeFacet`）返回的估算金额是折前口径；bridge / Lens / 执行三方的报价一致性只对无折扣 swap 成立；有折扣时 Lens 按 §9.2 重算最终曲线。transient storage 布局与 account session 架构见 [ARCHITECTURE.md §4](../../ARCHITECTURE.md#4-transient-storage-eip-1153-在-hook-swap-流程中的使用)；storage namespace 兼容规则见 [upgradeability.md §2](../upgradeability.md#2-升级面分类)；自包含不变量条目见 [invariants.md](../invariants.md#inv-20-推荐返佣偿付能力protocol-fee-拆分守恒与关系不变量) INV-20（本文 §17 为对应清单）。

### 1.1 记号

| 记号 | 含义 |
| --- | --- |
| `F` | 该笔 swap 的毛费（总费率对应的费用金额） |
| `P` | 该笔 swap 折扣前的毛协议费金额（操作定义见 §8.2） |
| `C_t` | 档位 `t` 的总让利，占 `F` 的 bps |
| `d` | 有效折扣比例，占 `F` 的 bps |
| `r` | 推荐返佣比例，占 `F` 的 bps，`r = C_t − d` |
| `A_c` | 币种 `c` 的活跃门槛（协议费 / epoch） |
| `e` | epoch 序号，`e = (now − epochStart) / 30 days` |
| `referee` | 被推荐人（account session 的 principal） |
| `referrer` | 推荐人（链接地址）；「这一笔的推荐人」见 §5.1 |
| `firstTradeAt` | 该链首次公开 swap 的时间戳，两个期限的共同起点；伪代码里的 `firstTradeAt[x]` 即 `binding[x].firstTradeAt`（§18.1） |

## 2. 组件、角色与信任边界

### 2.1 组件

| 组件 | 角色 | 关键点 |
| --- | --- | --- |
| Registry：`src/referral/MemeverseReferralRegistryUpgradeable.sol`（UUPS，继承 `OutrunOwnableUpgradeable`，与 `MemeverseUniswapHookUpgradeable` / `MemeverseLauncherUpgradeable` 同族） | 关系、档位、返佣账本、领取 | 绑定 / 档位 / pending 的唯一真源；registrar 白名单；`hook` 在 hook 上线后一次性设置；`onlyHook` 只给 hook |
| 接口：`src/referral/interfaces/IMemeverseReferralRegistry.sol` | 接口、事件、错误、`Binding` 类型 | §13–§15 |
| 数学库：`src/referral/libraries/ReferralMath.sol` | tier / carve / floor / minR / clamp / mulDiv 纯函数 | Registry 与测试共用同一套常量与公式 |
| hook：`MemeverseUniswapHookUpgradeable` + `SwapFacet` | swap 结算、费拆分、折扣、返佣 custody、首笔绑定入口、每一笔传地址的归因、本地 cache | 向 Registry 取推荐返佣金额 / 折扣金额；`payRebate` 只给 Registry |
| Lens：`MemeverseUniswapHookLens` | 带折扣的报价；`previewReferral` / `previewFirstSwap` | 不可升级的独立合约（§12） |
| 外部 registrar（活动方合约，仓库外） | 在其流程里调 `bindReferral` | 白名单 registrar；不是用户钱包直接写 Registry |

### 2.2 写入路径 × 调用者 × 鉴权

| 写入 | 调用者 | 鉴权 |
| --- | --- | --- |
| 本地绑定（外部 registrar） | 白名单 registrar | `isRegistrar[msg.sender]`，否则 `NotRegistrar` |
| 首笔绑定 / 首次交易时钟 | hook | Registry 侧 `msg.sender == hook`（否则 `NotHook`）；hook 侧只对该链首次公开 swap 的 principal 调用 |
| 推荐人分账设置 | 推荐人本人 | `msg.sender` 即被设置的 referrer |
| 领取 | 推荐人本人 | pending 归 `msg.sender`；Registry 调 hook `payRebate` |
| 交易累计 / 费率计算（结算与记账按这一笔的推荐人，§5.4） | hook | `onlyHook` |
| 升级 / registrar / hook / A | owner（多签） | `onlyOwner` + UUPS `_authorizeUpgrade` |
| owner 转移 | owner（多签） | `transferOwnership(newOwner)`，`newOwner != 0`；发 `OwnershipTransferred`；没有 `renounceOwnership` 入口 |

### 2.3 双向调用清单

- hook → Registry（均 `onlyHook`）：`onFirstSwap`、`onReferredSwap`。
- Registry → hook（hook 侧 `onlyRegistry`，否则 `NotRegistry`）：`payRebate`（领取）。
- 外部 registrar → Registry：`bindReferral`（`onlyRegistrar`）。

### 2.4 信任边界

- swap 路径上 hook → Registry 的两个调用（`onFirstSwap`、`onReferredSwap`）只写 Registry storage 并发事件，不发起外部调用；swap 路径不因推荐服务引入新的回调。
- Registry → hook 的调用（`payRebate`）发生在 swap 路径之外。
- hook 的 `referralRegistry` 指针存 hook proxy storage（共享 ERC-7201 storage，`SwapFacet` 经 delegatecall 直接读），`initialize` 一次性写入。不用 immutable：immutable 只能构造函数赋值，proxy `initialize` 写不了，delegatecall 的 facet 也读不到。
- 一条链一个 Registry 只对应一个 hook（`hook` 单地址）；只有该地址有权调用 `onFirstSwap` / `onReferredSwap`。
- owner 是明示信任假设：owner 经升级可改任何逻辑，以多签和事件披露约束（§16、§21）。owner 只能经 `transferOwnership` 转移，不可放弃。

## 3. 身份：referee 与 referrer

- referee = account session 的 principal。当前实现：`MemeverseUniswapHookUpgradeable.sol::beginAccountSession` 捕获 `msg.sender` 为 principal，并要求 `principal.code.length > 0`（否则 `AccountSessionCallerMustHaveCode`）；swap 回调读 `MemeverseTransientState.activePrincipal()`，无 session 则 `AccountSessionNotActive`。因此公开 swap 的 principal 必然是 EIP-7702 delegated EOA 或合约账户——这就是「referee = 用户自己的钱包」的链上含义。
- registrar 路径下，「referee 是用户自己的钱包（EIP-7702 EOA 或用户自己的合约钱包），不能是 registrar、中继或公共合约」是 registrar 的义务。Registry 只校验 `referee != 0`、`referrer != 0`、`referrer != referee`，不要求 `msg.sender == referee`（registrar 是受信任的）。
- referrer = 链接地址。每一笔公开 swap 的 referrer 是这一笔的推荐人（§5.1）：地址有效时是 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的版本化 v1 推荐人地址，否则是绑定里的 referrer。绑定里的 referrer 在 registrar 路径下是它携带的地址，在 hook 首笔路径下是首笔那一笔的地址。
- 有效推荐人地址：`referrer != 0 && referrer != referee`。链上对 referrer 没有其它资格要求。
- 自推荐：合约只挡 `referrer == referee`。挡法：registrar 绑定（`bindReferral`）对 `referrer == referee` revert `SelfReferral`（§6）；swap 路径上等于 principal 的地址按无效处理——等同没传地址：不回滚、不绑定，这一笔的推荐人回落到该用户绑定里的 referrer，未绑定则为无、不产生任何推荐经济（§5.1、§5.3）。第二钱包自绑无法用地址规则根除（§21）。
- 关系一份、币种无关：一个 referee 在一条链上只有一份绑定；币种只影响 A、活跃和返佣币种，不影响绑定。
- 不设多层：每笔 swap 只向这一笔的推荐人（§5.1）记账。
- hook 首笔路径下「referee = 用户钱包」依赖集成方从用户账户开 session：带代码的聚合器 / 中继若代用户开 session，其全部用户共用一份 `firstTradeAt` 与一份绑定，归因也只按这个 principal 算（这一笔的推荐人只看该 principal 的绑定与 hookData 地址，§5.1）。
- referrer 是任意地址、无资格要求：绑到无法调用 `claimRebate` 的地址时，返佣滞留 custody，无救援入口（本规范接受无救援）。

## 4. 绑定状态机

关系按链独立：每条链一份绑定、一份档位、一份 pending；没有全局身份，也没有链下映射服务。每条链的绑定只由该链的 registrar 或首笔 swap 写入，合约之间没有跨链通道（§4.3）。

### 4.1 状态定义与转移表

状态由 `binding[referee]` 的 `referrer` 与 `firstTradeAt` 两者决定。

| 状态 | 条件 | 可发生的转移 |
| --- | --- | --- |
| `UNBOUND` | `referrer == 0`，`firstTradeAt == 0` | registrar → `LOCAL`；首笔带有效地址 → `LOCAL`；首笔不带有效地址 → `TRADED_UNBOUND` |
| `TRADED_UNBOUND` | `referrer == 0`，`firstTradeAt > 0` | 终态，任何路径都不再写入 |
| `LOCAL` | `referrer != 0` | 终态；到期只停止经济效果，绑定保留 |

- 终态：`TRADED_UNBOUND` 与 `LOCAL` 都是终态，任何路径不改。到期不是绑定状态，只停止经济效果（§8.6）。
- `firstTradeAt` 只在该链首次公开 swap 写入（§5）；`hasTraded(referee)` 即 `firstTradeAt != 0`。
- `boundAt` 只用于记录与审计，不参与期限计算。

### 4.2 两条写入路径

1. 外部 registrar：`bindReferral`（§6）。
2. 首笔公开 swap：hook 调 `onFirstSwap`（§5）。

### 4.3 按链独立

- 绑定按链独立，合约没有跨链通道：每条链的绑定只由该链的 registrar 或首笔 swap 写入（§4.2）。
- 用户在其它链的绑定，依赖集成方在该链的首笔 swap 传地址；集成方负责保存邀请链接里的推荐人地址并在用户的 swap 里带上它，保存期限由集成方定。
- 合约对期限、设备、浏览器、前端之间的一致性不做任何保证。

## 5. swap 的推荐人地址、首笔与 hookData

### 5.1 hookData 的推荐人地址

- `SwapFacet.sol::_decodeReferrer(bytes calldata hookData)` 按版本化可扩展信封解码推荐人地址（代码参数 `referrerHint`，即这一单是谁推荐的）：
  - 空 `hookData`（`hookData.length == 0`）→ 无推荐人（返回 `address(0)`）。
  - 首字节 `0x00` → revert `InvalidHookData()`（fail-closed 守卫，拦截 `abi.encode(referrer)` 的左填充及意外零前缀载荷）。
  - 首字节 `0x01`（v1 推荐信封）→ 要求 `hookData.length >= 21`（不足 21 字节 revert `InvalidHookData()`），解码 `referrer = address(bytes20(hookData[1:21]))`；第 21 字节之后的尾随字节保留供未来扩展，v1 推荐解码忽略；`0x01 || bytes20(address(0))` 是合法的 v1 信封，表示无推荐人（返回 `address(0)`）。
  - 其它任意非 `0x00`、非 `0x01` 首字节 → 视为非推荐用途的 `hookData`，返回 `address(0)` 且不 revert，为其它 `hookData` 消费方保留向前兼容性。
- 编码约定：caller 携带推荐人时使用 `abi.encodePacked(uint8(1), referrer)`（无推荐人时传 `bytes("")`）；禁止使用 `abi.encode(referrer)`（其首字节 `0x00` 将直接触发 `InvalidHookData()` 回滚）。
- 每一笔公开 swap 都读这个地址；其余 `hookData` 语义不变。地址有效 = 非 0 且不等于交易者本人（principal）。有效时，这一笔的推荐人（swap referrer）就是该地址；没传、解码为 `address(0)` 或等于本人时地址无效，不 revert、等同没传，这一笔的推荐人是该用户绑定里的 referrer，未绑定则为无。地址只在首笔写入绑定（§5.3）；首笔之后传地址只管这一笔、不写绑定（§5.4）。

```text
swapReferrer(referee, x):                         // 这一笔的推荐人；onFirstSwap / onReferredSwap / 两个 preview 共用
  if x != 0 && x != referee: return x
  return binding[referee].referrer
```

- 可组合性：任何前端在每一笔 swap 里带自己的地址即可拿到那一笔的返佣，不要求注册、白名单或覆盖权限；用户已有的绑定不受影响；首笔之后传地址只管这一笔，不写绑定。

### 5.2 首笔判定与 hook cache

- hook 在 `SwapFacet.sol::beforeSwapLogic` 解析 principal，并读 `referralCache[principal]`（`ReferralCache { referrer; firstTradeAt; resolved; }`，§18.2）。
- `resolved == false`：hook 尚未从 Registry 得到非零 `firstTradeAt`（Registry 如实返回时即该链该 principal 的首次公开 swap）。hook 调 `Registry.onFirstSwap(principal, referrerHint)`，用返回值写 cache（`referrer`、`firstTradeAt`、`resolved = true`）。
- `resolved == true`：后续 swap 只读 cache 的时钟，不再调 `onFirstSwap`。cache 的 `referrer` 是 Registry 绑定的镜像，只在这一笔没带有效地址时充当这一笔的推荐人。hook 每一笔 swap 都解码地址，并在结算时把它传给 `onReferredSwap`（§5.4）；`onReferredSwap` 不写绑定，hook 不因它改 cache——cache 的 `referrer` 只在首笔 `onFirstSwap` 之后写入。
- cache 不变量：`referralCache[principal].resolved` 为 true 当且仅当 hook 最近一次从 Registry 得到的 `firstTradeAt != 0`；Registry 如实返回其存储时等价于 Registry 的 `firstTradeAt[principal] != 0`。`firstTradeAt == 0` 表示该链尚未发生首笔公开 swap。
- hook 对 `onFirstSwap` 返回值的防御处理（Registry 行为异常时，不 revert）：返回的 `firstTradeAt == 0` 时不写 cache，`resolved` 保持 false，该笔 swap 不产生推荐经济效果（国库拿完整 `P`），下一笔 swap 再次询问；返回的 `referrer == principal` 时按未绑定写 cache（`referrer = 0`，`firstTradeAt` 与 `resolved` 照常），该 principal 不带有效地址的 swap 不调 `onReferredSwap`（与任何未绑定的 cache 相同，§5.4）。两条都保持上面的 cache 不变量；两种异常同时出现时按 `firstTradeAt == 0` 处理（不写 cache）。

### 5.3 `onFirstSwap` 行为

`onFirstSwap(referee, referrerHint)` 仅 hook 可调，规则如下：

```text
onFirstSwap(referee, referrerHint):                 // onlyHook
  if firstTradeAt[referee] != 0:
      return (binding[referee].referrer, firstTradeAt)   // 防御性幂等，不写
  firstTradeAt[referee] = now
  if binding[referee].referrer == 0 && referrerHint != 0 && referrerHint != referee:
      binding[referee] = {referrerHint, now, now}
      emit ReferralBound(referee, referrerHint, now)
  // 已有绑定不论地址是否有效、是否相同都不改
  emit RefereeFirstTrade(referee, swapReferrer(referee, referrerHint), now)
  return (binding[referee].referrer, now)
```

- `valid(x)` 即 `x != 0 && x != referee`；推荐人地址为零或等于 principal 视为无效。
- 已有绑定时，地址不论是否有效、是否与现有 referrer 相同都不改绑定、不发绑定事件；事件 `ReferralRebound` 不再存在。`RefereeFirstTrade` 的 `referrer` 是首笔这一笔的推荐人（`swapReferrer`，§5.1）：地址有效则是该地址，否则是交易前的绑定，可能为 0（§14）。
- 首笔绑定和首次交易时钟是同一笔交易：`firstTradeAt = now`，两个期限从这里起算，与绑定时刻无关（预热期绑定不会提前烧掉期限）。

### 5.4 这一笔的推荐人与结算路径

每一笔公开 swap 的推荐人由「交易前状态」和「这一笔的地址」共同决定（`swapReferrer`，§5.1）：

| 交易前状态 | 这一笔的地址 | 交易后的绑定 | 这一笔的推荐人 |
| --- | --- | --- | --- |
| `UNBOUND`（未交易、未绑定） | 无或无效 | 不变，状态变 `TRADED_UNBOUND` | 无 |
| `UNBOUND`（未交易、未绑定） | 有效地址 B | 绑定 B（`LOCAL`） | B |
| 已绑定 A、尚未交易（registrar 预绑，`LOCAL`） | 无或无效 | A 不变 | A |
| 已绑定 A、尚未交易（registrar 预绑，`LOCAL`） | 有效地址 B，B 不是 A | A 不变 | B，只这一笔 |
| `TRADED_UNBOUND`（已交易、未绑定） | 无或无效 | 不变 | 无 |
| `TRADED_UNBOUND` | 有效地址 B | 不变，永远不再绑定 | B，只这一笔（临时） |
| 已绑定 A（已交易） | 无或无效 | A 不变 | A |
| 已绑定 A | 地址 A | A 不变 | A |
| 已绑定 A | 有效地址 B，B 不是 A | A 不变 | B，只这一笔（临时） |

hook 的调用时机与跳过条件：

- 首笔在同一结算内先调 `onFirstSwap`；随后与后续 swap 走同一条规则和同一条结算路径（§9、§10.1），首笔也有推荐返佣和折扣。
- 这一笔的推荐人为无（cache 未绑定且地址无效）：不调 `onReferredSwap`，`P` 全额进国库。
- 这一笔的推荐人非无（cache 已绑定，或 cache 未绑定但地址有效）：调 `onReferredSwap(principal, referrerHint, currency, P)`。`P = 0`、池不合格都不是跳过的理由：Registry 对 `P = 0` 或 `A = 0`（含 PT/POL）返回 0。
- 例外：`onFirstSwap` 返回零时钟、cache 未解析的那一笔，不论地址是否有效都不调 `onReferredSwap`（§5.2）。
- 传地址不改绑定：`onReferredSwap` 不写绑定，hook 不因它改 cache。已交易未绑定（`TRADED_UNBOUND`）的用户传任何地址，都只是这一笔临时算该地址的，绑定保持为空。

```text
onReferredSwap(referee, referrerHint, currency, P):   // onlyHook；不写绑定
  if firstTradeAt[referee] == 0: return (0, 0)          // 时钟未开始：防御，不写
  referrer = swapReferrer(referee, referrerHint)
  if referrer == 0 || A[currency] == 0 || 两个期限都已过: return (0, 0)
  以下同 §10.1（全部以 referrer，即这一笔的推荐人为准）：档位、折扣设置、返佣入账、活跃计数、三个事件
  return (rebate, discount)
```

数字例子见 §8.5（同一笔 `F = 10,000`、`P = 3,500` 的档位/折扣设置与分账）。

其它路径：

- preorder settlement（`SettlementFacet.sol`）是 hook 自调用，v4 跳过 beforeSwap/afterSwap 回调：不调 `onFirstSwap`、不写 `firstTradeAt`、不参与返佣。现行。
- 首笔落在 PT/POL（不合格池）：`firstTradeAt` 照常写入，计时照常开始，但该笔没有推荐返佣、折扣和活跃。推荐窗口从用户第一次使用产品开始，不从第一次合格费开始。之后落在 PT/POL 的 swap 带地址也一样：这一笔的推荐人是该地址，但 `A = 0`，不产生返佣、折扣和活跃；地址除了首笔写绑定之外不写任何东西。
- YT flash（`MemeverseYTFlashSwapRouter.sol::swapPOLForExactYT`、`::swapExactYTForPOL`，hookData 由 `MemeverseYTFlashSwapRouter.sol::_hookData` 组装）走同一条 PT/POL hook swap 路径：首笔照常写时钟和缓存，无推荐经济。YT flash 本体见 [yt-flash-swap.md](../swap/yt-flash-swap.md)。

## 6. 外部 registrar 绑定

`bindReferral(referee, referrer)` 仅白名单 registrar 可调，规则如下：

```text
bindReferral(referee, referrer):            // onlyRegistrar
  require(referee != 0 && referrer != 0 && referrer != referee)   // 地址校验
  if firstTradeAt[referee] != 0: return false          // 已交易：registrar 不能再绑
  if binding[referee].referrer != 0: return false      // 已有任何绑定：不改
  binding[referee] = {referrer, now, 0}
  emit ReferralBound(referee, referrer, now)
  return true
```

- 调用者不在白名单 revert `NotRegistrar`；`referee` 或 `referrer` 为 0 revert `ZeroAddress`；`referrer == referee` revert `SelfReferral`。
- 已有任何绑定、已交易：返回 false，不 revert。registrar 的流程本身不因 false 失败，是否成功由活动方决定。
- 已有绑定上重复调用：以与现有 referrer 相同或不同的地址再调都返回 false，不发任何绑定事件。
- 只写关系，不产生资金流；活动激励由活动方自己发。
- 不发任何跨链消息。
- referee 的身份义务在 registrar（§3）；本服务不实现活动合约。
- registrar 白名单由 owner 维护（§16）；被移除后其绑定调用 revert `NotRegistrar`（§19）。

## 7. 活跃、档位与 epoch

### 7.1 常量

| 名称 | 值 | 说明 |
| --- | --- | --- |
| 活跃 epoch | 30 days | `e = (now − epochStart) / 30 days`；`epochStart` 在 `setHook` 时设置 |
| T2 活跃人数 | 15 | `active >= 15` 为 T2 |
| T3 活跃人数 | 50 | `active >= 50` 为 T3 |
| 其余 | — | T1 |
| `A`（UUSD） | 35 UUSD（`35 × 10^decimals` 基础单位） | 协议费 / epoch；owner setter |
| `A`（UETH） | 0.02 UETH（`0.02 × 10^decimals`，18 位小数时为 2e16） | 同上 |
| `A`（UBNB） | 0.05 UBNB（`0.05 × 10^decimals`，18 位小数时为 5e16） | 同上 |
| 其它合格币种的 `A` | owner 显式设置；0 = 不参与 | PT/POL 永远不设 |

- `A` 是协议费口径，per-chain、per-currency：每条链的 Registry 对每个合格费币种各设一个阈值。
- 配置期互检（详见 §9.3）：`A > 0` 的币种必定已注册为 hook 协议费币种，`A = 0` 的币种可随时注册或注销；`setActivityThreshold` 与 `setProtocolFeeCurrency` 的既有 `onlyOwner` 与地址校验保持不变。
- 档位、期限、总让利、折扣下限、推荐返佣下限、T2/T3 人数都是常量；要改只能经升级实现。`A` 是 owner setter（新币种需要）。

### 7.2 活跃

- 活跃 = 该被推荐人在本 epoch 内，任一合格费币种累计的 `P`（折扣前毛协议费）`>= A_c`。同一 epoch 只计一次；不跨币种求和；一笔 dust 不算。
- 只在返佣窗口内计（`now < firstTradeAt + 730 days`）；被推荐人折扣是否已过 365 天不影响计数。
- `epochFee[referee][currency]` 存 `(epoch, amount)`：新 epoch 首次写入时重置，之后 `amount += P`。
- 本 epoch 首次达标时：`lastActiveEpoch[referee] = e + 1`（0 表示从未计过，避免与合法 epoch 0 碰撞）；`activeCount[referrer][e] += 1`；发 `RefereeActive(referee, referrer, e)`。这里的 `referrer` 是这一笔的推荐人（§5.1）。
- 活跃记给「该 referee 在本 epoch 第一笔达到门槛 `A_c` 的 swap 的推荐人」：每个 referee 每个 epoch 至多计一次，也至多让一个推荐人的 `activeCount` 加 1。同一个 referee 在同一 epoch 里先经 B 达标，之后不带地址的 swap 记账给 A，但 A 在本 epoch 不再因这个 referee 加 1。
- `activeCount` 按 epoch 存，只写活跃事件，不按 epoch 批量清零。
- `epochStart` 之前不产生活跃。
- `A` 只用于活跃判定，不参与返佣金额；达标比较使用调用时的阈值。
- 活跃判定只在 `A_c > 0` 的合格币种上生效；`A_c` 的配置期互检与部署顺序见 §9.3，`A = 0`（含 PT/POL）不产生活跃、swap 正常成功且国库拿完整协议费。

### 7.3 档位

- 档位按推荐人本链的活跃被推荐人数计算：`active = max(e == 0 ? 0 : activeCount[referrer][e − 1], activeCount[referrer][e])`；T2 = 15，T3 = 50，其余 T1。
- 档位实时计算，不是存储的判别联合；`lastTier` 只用于事件和 UI 历史。不需要在 epoch 边界跑批量任务。
- 升降档：新 epoch 的当前计数为 0，上一 epoch 的计数保留，所以第一个无活跃 epoch 仍保留原档；再下一个 epoch 两个计数都为 0，按 T1 结算（降档可能直接到 T1）。
- `e == 0` 时上一 epoch 视为 0。
- 本笔 swap 的推荐返佣和折扣用 `onReferredSwap` 调用时刻的档位；本笔产生的活跃只影响之后的 swap；跨阈值的那笔不追溯。
- per-chain：同一条链的 Registry 只统计本链活跃被推荐人。推荐人可能在 A 链 T3、B 链 T1，B 链的折扣和返佣按 B 链档位。

| 状态 | 条件 | 转移 |
| --- | --- | --- |
| T1 | `active < 15` | 本 epoch 活跃跨过 15 → T2 |
| T2 | `15 <= active < 50` | 跨过 50 → T3；活跃不足时按 `max(current, previous)` 降档；两个计数都为 0 → T1 |
| T3 | `active >= 50` | 连续一个 epoch 无活跃后，下一个 epoch 按 `max` 结果降档；两个计数都为 0 时直接到 T1 |

## 8. 分账、折扣与期限

### 8.1 不可动约束

- LP 份额固定 65%：`F` 的 65% 归 LP，任何情况下不缩水。当前实现：`FeeMath.sol::splitFeeBps`（protocol bps = floor(`feeBps × 3500 / 10000`)，LP = 余数）、`FeeMath.sol::PROTOCOL_FEE_SHARE_BPS`（3500）。
- 推荐经济只从协议份额切：推荐返佣、被推荐人折扣、国库三者之和 = `P`；LP 不参与。
- 被推荐人折扣是即时手续费减免（协议费减免），不是可领取奖励；它从协议份额扣，不改变 LP 的 65%，也不改变基础费率的定价（总费率不降）。
- 返佣和折扣一律 in-kind：币种 = 该笔协议费币种；合约内不换汇、不铸币。

### 8.2 `P` 的操作定义

- `P` = 该笔 swap 按现行四路径结算数学得出的折扣前毛协议费金额，即 `OrdinarySwapMath.sol::deriveFinalSettlement` 返回的 `protocolFee`。
- `P` 在 beforeSwap 内可知的两条路径（路径 1、2）上取未打折计划给出的金额：路径 1 = 未打折计划拆出的输入侧协议费，路径 2 = 未打折核心输出目标 − 请求净输出；这两条路径上 `OrdinarySwapMath.sol::deriveFinalSettlement` 返回的 `protocolFee` 与该金额相同，不因折扣变化。
- 输出侧币腿上 `P` 是 grossed-up 金额，不严格等于 `0.35 × F`。返佣与折扣一律以 `P` 为基数 `mulDiv(P, bps, 3500)` 向下取整。
- 档位常量与折扣设置以「占 `F` 的 bps」表述是名义口径；金额计算只认 `P`。

### 8.3 档位常量表

| 档位 | 总让利 `C`（占 `F`） | 折扣下限 | 推荐返佣下限 | 有效折扣范围 | 推荐返佣比例范围 | 国库（返佣与折扣两项都在期限内） | LP |
| --- | --- | --- | --- | --- | --- | --- | --- |
| T1 | 500 bps（5%） | 0 | 0 | 0–500 bps | 0–500 bps | 3000 bps（30%） | 65% |
| T2 | 1000 bps（10%） | 250 bps（2.5%） | 250 bps（2.5%） | 250–750 bps | 250–750 bps | 2500 bps（25%） | 65% |
| T3 | 1500 bps（15%） | 500 bps（5%） | 500 bps（5%） | 500–1000 bps | 500–1000 bps | 2000 bps（20%） | 65% |

### 8.4 公式

```text
有效折扣比例 d = clamp(discountBps, floor_t, C_t − minR_t)
推荐返佣比例 r = C_t − d
推荐返佣金额   = mulDiv(P, r, 3500)      // 向下取整；返佣窗口内
折扣金额       = mulDiv(P, d, 3500)      // 向下取整；折扣窗口外为 0
国库           = P − 推荐返佣金额 − 折扣金额
```

- 档位与折扣设置都取这一笔的推荐人（§5.1）：档位是该地址本链的活跃被推荐人数（§7.3），`discountBps` 是该地址存的设置；返佣记到该地址名下（§10.1）。
- 推荐人只设折扣比例（`discountBps`，默认 0）。总让利和国库份额由档位固定，推荐人的选择只在推荐返佣与折扣之间分配。
- 默认设置 0 取折扣下限：T1 0%、T2 2.5%、T3 5%；对应推荐返佣 5%、7.5%、10%。推荐人可主动让利（调高折扣比例，降低推荐返佣）。
- T3 推荐返佣最低 5%，防止纯折扣通道挂靠；T1 推荐返佣可为 0（全部给折扣），且档位只由活跃人数决定，不会被推荐返佣为 0 卡住。
- 设置按推荐人生效（本链上以其为这一笔的推荐人的全部 swap 与币种），只影响之后的交易。档位变化时有效折扣比例自动 clamp，不改存储的设置值。
- `MAX_DISCOUNT_BPS = 1500` 是设置值上限（超过 revert `InvalidDiscount`）。
- `FullMath.mulDiv` 向下取整；`r + d <= 3500`（总让利不超过 1500）保证 `推荐返佣金额 + 折扣金额 <= P`；舍入差进国库。
- 国库份额只由档位决定：返佣与折扣两项都在期限内时国库 = `35% − C`；折扣到期后折扣金额归国库；730 天后国库拿完整 `P`（§8.6）。

### 8.5 例

`F = 100`、T3、推荐返佣 10、折扣 5（T3 默认分账）：

| 项 | 金额 | 说明 |
| --- | --- | --- |
| LP | 65 | 按毛费 65%，不受折扣影响 |
| 协议费名义 | 35 | 毛费 35% |
| 推荐返佣 | 10 | 从协议费真实切出；进 pending；可领取 |
| 折扣 | 5 | 协议费减免；不向交易者收；交易者保留；不是返利 |
| 国库 | 20 | `35 − 10 − 5` |
| 交易者实付 | 95 | `65 + 10 + 20`；少付 5 |

1% 费率（T3 默认分账）：用户实付 0.95%；LP 0.65%；推荐返佣 0.10%；折扣 0.05%；国库 0.20%。折扣是这 0.05% 没被收，留在用户口袋，不是返利。

按笔归因的例子（金额 = `P × bps / 3500`；档位与折扣设置取这一笔的推荐人）：设一笔 swap 的毛费 `F = 10,000`、毛协议费 `P = 3,500`。

| 推荐人 | 档位 | 折扣设置 | 有效折扣 | 返佣 | 金库 |
| --- | --- | --- | --- | --- | --- |
| A | 最高档（活跃被推荐人 ≥ 50） | 默认 0 → 取档位下限 500 bps，返佣 1000 bps | 500 | 1,000 | 2,000 |
| B | 最低档（活跃被推荐人 < 15） | 默认 0 → 折扣 0 bps，返佣 500 bps | 0 | 500 | 3,000 |

- 用户已绑定 A，通过一个传 B 的第三方前端交易：这一笔返佣 500 给 B，用户这一笔没有折扣，绑定仍是 A。下一笔在不传地址的前端交易：返佣 1,000 给 A，用户折扣 500。
- 用户还没交易过，首笔带 B：绑定 B，这一笔按 B 算。
- 用户交易过但没绑定，带 B 交易：这一笔返佣 500 给 B，绑定仍是空；之后不带地址的交易没有返佣和折扣。
- 用户交易过但没绑定，不带地址交易：返佣和折扣都是 0，金库拿完整 3,500。

### 8.6 两个期限独立

- 推荐人返佣期限 730 天，被推荐人折扣期限 365 天，都是合约常量。起点都是该链首次公开 swap 的 `firstTradeAt`，不是绑定时刻；后续交易不重置、不延长。
- 返佣累计成立当且仅当 `now < firstTradeAt + 730 days`；折扣生效当且仅当 `now < firstTradeAt + 365 days`；活跃计数与档位只看返佣窗口。
- 当前常量下折扣窗口是返佣窗口的子集，「折扣窗口超出返佣窗口」不可达；规则按独立语义写，将来的期限升级只延长其中一个期限时仍然适用。任何会使折扣窗口超出返佣窗口的升级必须先修订本文（§18.4）。
- 到期后的行为：
  - 365 天后、730 天内：被推荐人折扣不再生效（该笔恢复全价），折扣金额归国库；推荐返佣继续累计。
  - 730 天后：推荐人不再累计新返佣、不再计活跃、不再算档位；国库拿完整 `P`；已入账 pending 仍可领取。
- hook 侧只存 `firstTradeAt`（起始时间），不存过期时间，也不拿过期时间当硬门；hook 不得用 `now >= referrerExpiresAt` 跳过 Registry 调用——由 Registry 按当前期限自己返回 0，期限升级对已有关系同样生效。
- 期限的改动只能经升级（§18.4）。

## 9. 资金流与 hook 四路径结算

### 9.1 资金流

- swap 时：hook 算出 `P`，向 Registry 取推荐返佣金额和折扣金额（`onReferredSwap`）；LP fee 与同一请求无折扣时逐 wei 相等（四条路径都是，含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；交易者承担的协议费少折扣金额——下单时指定的一侧数量不变，另一侧改善（§9.2）；`P − 推荐返佣金额 − 折扣金额` 进国库；推荐返佣金额留在 hook custody（`rebateCustody[currency] += 推荐返佣金额`）；Registry 记 `pendingRebate[referrer][currency] += 推荐返佣金额`。
- 领取时：推荐人调 Registry `claimRebate(currency, recipient)`；Registry 先清零 pending，再调 hook `payRebate`；hook 从 custody 转账（§10）。
- registrar 绑定不产生资金流。

### 9.2 四路径表

四路径的协议费币腿选择、容量与价格限制规则不变，以 [uniswap-v4.md §3.1–§3.2](../swap/uniswap-v4.md#31-普通动态-swap-的一次选费与四路径) 为准；`uniswap-v4.md` §3.1 的核心目标表是折扣为 0 的基准，路径 1 的核心输入目标与路径 2 的核心输出目标是本文对该表的调整（§1）。本文规定推荐折扣在各路径的落点与 Registry 调用时机。这一笔有推荐人时（cache 已绑定，或 cache 未绑定但这一笔的地址有效，调用条件见 §5.4），每笔 swap 恰好一次 `onReferredSwap`（首笔在 `onFirstSwap` 之后），档位取该调用时刻这一笔的推荐人的值。

| # | 请求 | 协议费币腿 | `P` 何时可知 | `onReferredSwap` 调用回调 | 折扣落点 | 交易者侧效果 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | exact-in | 输入侧 | beforeSwap | beforeSwap | 核心输入目标增加折扣额；LP fee 仍按未打折计划计算 | 支付的原始输入不变；折扣额留在核心输入内成交 |
| 2 | exact-out | 输出侧 | beforeSwap | beforeSwap | 核心输出目标 = 未打折目标 − 折扣金额；hook 在输出侧只预留 `P − 折扣金额`；LP fee 按未打折核心输入由标准公式计算，与无折扣时逐 wei 相等（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3） | 取得的输出 = 请求净输出（与无折扣时相同）；少付输入币（少付的量 = 未打折目标的核心输入 − 折后目标的核心输入，各按 v4 曲线取整） |
| 3 | exact-in | 输出侧 | afterSwap | afterSwap | 用户净输出增加折扣金额 | 实际核心毛输出扣除的协议费为 `P − 折扣金额` |
| 4 | exact-out | 输入侧 | afterSwap | afterSwap | 用户输入减少折扣金额 | 输入侧收取的协议费为 `P − 折扣金额` |

要点：折扣只做一件事——hook 收取的协议费从 `P` 降为 `P − 折扣金额`。交易者下单时指定的那一侧数量严格不变，另一侧随之改善：exact-in 实付输入不变、得到更多输出（路径 1、3）；exact-out 取得的输出不变、少付输入（路径 2、4）。路径 1、2 在极小折扣下可能因取整而逐 wei 相同（§22.2 第 3 条）。核心交换：路径 3、4 与同一请求无折扣时完全相同；路径 1 的核心输入目标 = 未打折目标 + 折扣金额；路径 2 的核心输出目标 = 未打折目标 − 折扣金额。LP fee 四条路径都与同一请求无折扣时逐 wei 相等：路径 3、4 的核心交换不变；路径 1、2 的核心交换变了，LP fee 仍按未打折的那笔交换计算，折扣不碰 LP 的份额；跨刻度位图字边界与恰好填满交易者内部价格限制时同样逐 wei 相等（见 §21.3）。路径 1 的容量检查（`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable`）与 int128 可表示性检查基于折后的核心输入目标：贴容量边界的请求在有折扣时可能 revert（无折扣时可执行）。路径 1 的 `OrdinarySwapMath.sol::deriveFinalSettlement` 返回的 `userInput` 仍是原始输入金额，折扣体现为更多的输出；Lens 的 `estimatedUserInputAmount` / `estimatedUserOutputAmount`（§13.3）按此解读。

- 路径 1、2 的 `P` 在 beforeSwap 内可知，必须在 beforeSwap 内取折扣：路径 1 改变核心输入目标，路径 2 改变核心输出目标与 hook 在输出侧的预留额。
- 路径 2 的派生规则：`P` 以未打折计划为准（= 未打折核心输出目标 − 请求净输出，§8.2），在 beforeSwap 内得出，不随折扣变化；折后核心输出目标 = 请求净输出 + (`P − 折扣金额`)，即未打折目标 − 折扣金额，hook 在输出侧的预留额 = `P − 折扣金额`。LP fee 取同一请求无折扣时的金额：对未打折核心输出目标做一次曲线计算得到未打折核心输入，再按输入侧 LP fee 的标准公式计算；这次曲线计算只发生在带折扣的路径 2 swap 上，在成交后执行，按裁入全范围后的交易者有效停止价沿刻度位图字边界分段计算（与 Uniswap v4 核心成交等构），并校验算出的核心输出恰等于未打折目标，否则以 `FinalTargetNotExecutable` 回滚（绝不给出偏低的 LP fee）。交易者实付输入 = 实际核心输入 + 该 LP fee。检查按发生时机分成三组。成交前、以未打折的数为准：容量与可执行性检查（`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable`，按有效停止价沿字边界分段判断并含全范围端点的价格检查），以及未打折核心输出目标的 int128 可表示性检查。成交后、以折后目标为准：swap context 里的目标一致性，以及完整成交检查（实际核心输出小于折后核心输出目标时回滚 `ExactOutputPartialFill()`）。同样在成交后、但用的是未打折的数：上面那次曲线计算（算出的核心输出不等于未打折目标时回滚），以及未打折用户输入的 int128 可表示性检查（`AmountNotRepresentable`）；这两处在成交后回滚同样让整笔 swap 作废，对交易者的效果与成交前回滚相同。`OrdinarySwapMath.sol::deriveFinalSettlement` 对路径 2 返回的 `protocolFee` 仍是折扣前的 `P`；交易者净输出 = 实际核心毛输出 − (`P − 折扣金额`)，相对折后目标的 overfill 全部归用户、不再收协议费。Lens 用同样的规则报价。本条里 LP fee 与无折扣时逐 wei 相等、Lens 报价与成交逐 wei 相等，在跨刻度位图字边界及恰好填满交易者内部价格限制时同样成立（见 §21.3）。可执行性：`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable` 按交易者有效停止价沿刻度位图字边界分段判断，不可完整成交的未打折目标在成交前即回滚 `FinalTargetNotExecutable`，因此带折扣与不带折扣的可执行性判定及 Lens 与执行的可执行性判定处处一致（见 §21.3）。
- 路径 3、4 的 `P` 只有成交后才知道，在 afterSwap 内调用。
- beforeSwap 取得的结果必须经 transient swap context 带到 afterSwap：`SwapContext` 追加 `rebate`、`discount` 两个 transient 字段（`MemeverseTransientState.sol`，列入改动清单 §9.3、§20；字段布局属实现细节，本文只要求追加这两个字段、不改变既有字段的含义；实际布局记入 [ARCHITECTURE.md §4](../../ARCHITECTURE.md#4-transient-storage-eip-1153-在-hook-swap-流程中的使用)）；afterSwap 不得重新向 Registry 取值。
- 现行协议费收取点不变：路径 1 在 beforeSwap 收取；路径 2–4 在 afterSwap 经 `SwapFacet.sol::_collectProtocolFee` 收取。
- 本表的折扣落点与 `onReferredSwap` 调用时机已获用户批准（§23.1 的 D6）。

### 9.3 结算规则

- 调用条件（§5.4）：这一笔没有推荐人——cache 未绑定且这一笔的地址无效——时不调 `onReferredSwap`（首笔仍调 `onFirstSwap`），`P` 全额进国库。这一笔有推荐人——cache 已绑定，或 cache 未绑定但这一笔的地址有效（含 `onFirstSwap` 之后绑定成功的首笔）——时调用 `onReferredSwap(principal, referrerHint, currency, P)`，拿推荐返佣金额和折扣金额；`P = 0`、池不合格都不是跳过的理由，都调用。返佣、折扣与活跃全部按这一笔的推荐人计算（§5.4、§10.1）。
- 例外：`onFirstSwap` 返回零时钟、cache 未解析的那一笔不调 `onReferredSwap`（§5.4、§5.2）。
- 所有四条路径共用同一个结算 helper（`SwapFacet.sol::_settleReferralFee(principal, cachedReferrer, referrerHint, currency, P)`），每笔 swap 至多调用一次，且仅在 cache 已解析时调用：在 beforeSwap 结算的路径上，`SwapFacet.sol::_resolveFirstSwap` 把 `(resolved, cachedReferrer)` cache 快照与解码后的推荐人地址一并返回，`resolved` 为 true 时把 `cachedReferrer` 与该地址传入 helper，为 false（`onFirstSwap` 返回零时钟）时不调用；未解析首笔解析成功时，同一次解码同时供 `onFirstSwap` 与本笔结算复用。afterSwap 路径自读 `referralCache[principal]`，仅已解析时传入 `cache.referrer` 与 `_decodeReferrer(hookData)`，未解析时不调用。
- 每条路径都要求：
  - LP fee 与同一请求无折扣时逐 wei 相等（四条路径都是，折扣不碰 LP 的份额）；
  - 交易者承担的协议费 = `P − 折扣金额`；下单时指定的一侧数量不变；
  - 国库 = `P − 推荐返佣金额 − 折扣金额`；
  - 推荐返佣金额进 custody 与 Registry pending；
  - 折扣金额不转账、不进 pending、不是返利；
  - 计价口径：LP fee 以输入币计，协议费以协议费币种计；两者同币种时相加后恰少折扣金额，不同币种时（协议费币腿在输出侧的路径 2、3）是「LP fee 不变 + 协议费少折扣金额」，不跨币种相加；
  - preview == execution（§12）；
  - 任一步失败原子回滚。
- 适用范围：上面「LP fee 与同一请求无折扣时逐 wei 相等」与「preview == execution」两条在跨刻度位图字边界及恰好填满交易者内部价格限制时同样成立（见 §21.3；与曲线步进无关的报价例外见 §12 与 [uniswap-v4.md §3.2–§3.3](../swap/uniswap-v4.md#32-原始价格限制全范围容量与报价)）。
- 守恒（同币种）：`国库 + 推荐返佣金额 + 折扣金额 = P`；`推荐返佣金额 + 折扣金额 <= P`。hook 侧守恒防御检查：`返佣 + 折扣 > P` 时 revert `ReferralAmountExceedsProtocolFee()`。
- 协议费币腿与币种沿用现行 `MemeverseSwapFeeBase.sol::_resolveSwapFeeContext`（`protocolFeeOnInput = 输入已注册 || !输出已注册`；注册表 `supportedProtocolFeeCurrencies`，由 `MemeverseUniswapHookUpgradeable.sol::setProtocolFeeCurrency` 维护）；规则本体见 [uniswap-v4.md §3.3](../swap/uniswap-v4.md#33-当前实现收费币种与回调边界)。返佣和折扣都用该币种。
- 合格币种需同时满足两个条件：该币种在 hook 注册为协议费币种（`supportedProtocolFeeCurrencies`，由 `MemeverseUniswapHookUpgradeable.sol::setProtocolFeeCurrency` 维护）；Registry 的 `A[currency] > 0`。`A = 0` 不合格：绑定与首笔时钟照常，但不产生推荐返佣、折扣和活跃，国库拿完整协议费。PT/POL 两侧都不是 uAsset，不设 `A`，经济效果为零。
- Registry 在 `onReferredSwap` 内以 `A` 判定并返回金额。hook 不按 `A` 预筛：这一笔有推荐人时总是调用（首笔在 `onFirstSwap` 之后同样调用）。
- 配置期互检（主要强制手段）：以下「不设跨合约互检条件」只跳过本条互检；各 setter 既有的 `onlyOwner`、`setActivityThreshold` 的 `currency != 0`（`InvalidThreshold`）、`setProtocolFeeCurrency` 对零地址 / native 的拒绝保持不变。`setActivityThreshold(currency, amount)`：`amount = 0` 表示停用、不设跨合约互检条件；`amount > 0` 要求 Registry 已绑定 hook（否则 revert `HookNotBound()`）且该 hook 的 `supportedProtocolFeeCurrencies(currency) == true`（否则 revert `ActivityThresholdCurrencyUnsupported(hook, currency)`）。`setProtocolFeeCurrency(currency, supported)`：`supported == true` 不设跨合约互检条件；`supported == false` 要求 Registry 的 `activityThreshold(currency) == 0`（否则 revert `ActivityThresholdSet(currency, threshold)`）。因此 `A > 0` 的币种必定已注册为协议费币种（配置期不变量 `A > 0 ⇒ supported == true`，等价 `supported == false ⇒ A == 0`），`A = 0` 的币种可随时注册或注销；`A = 0` 与 `supported = true` 不设跨合约互检条件。`setHook` 仍一次性、不遍历已存阈值。事件、存储写入与 emit 顺序不变。
- 部署顺序：先部署并注册协议费币种，再 `setHook`，最后在 `setHook` 之后设置非零 `A`（`referralwire` 批次在 `setHook` 后执行阈值写入；详见 §19.1）。
- 运行期守卫（`SwapFacet.sol::_settleReferralFee` 既有逻辑，本次不改；升级前遗留状态的 defense-in-depth）：hook 对「Registry 返回的返佣或折扣大于 0，但该币种未在 hook 注册」仍 revert `ReferralCurrencyNotSupported(currency)`：整笔 swap 回滚，Registry 记账一并回滚，账本与 custody 不变。配置期互检使 setter 不再能产生 `(supported=false, A>0)`；该守卫只覆盖升级前已存在的遗留状态，且仅在返回金额非零时触发——返回 `(0, 0)`（如 dust 取整为 0）时 swap 成功、Registry 仍可能写活跃账本，属残余风险（§21.2）。
- 部署断言：部署脚本仍断言环境变量中配置了地址的币种（`UUSD`、`UETH`、`UBNB`，其阈值由脚本常量按 `decimals()` 换算）已在 hook 注册为协议费币种；其它币种的配置期互检由 setter 在写入时强制，运维人工检查与遗留状态处置见 §19.1、§19.2、§21.2。
- 国库经 `SwapFacet.sol::_takeToTreasury` 转出；`ProtocolFeeCollected.amount` = 国库实收。
- 推荐返佣金额的 custody take：与 LP fee 合并 take 的路径为 `poolManager.take(currency, address(this), lpFee + 推荐返佣金额)`；独立路径单独 take 推荐返佣金额。
- CEI 顺序：Registry 记账（effect）→ 国库 take → custody take → `ProtocolFeeCollected`。路径 2 的 Registry 记账在 beforeSwap，take 在 afterSwap，顺序不变。
- Registry 已在 `onReferredSwap` 里记 pending 和活跃；hook 不再写 pending、不再发旧事件。`ReferralRebateAccrued` / `RefereeDiscountApplied` 由 Registry 发。
- 对账：`ProtocolFeeCollected.amount + ReferralRebateAccrued.amount + RefereeDiscountApplied.amount = P`（后两项在该笔金额为 0 时不发事件，按 0 计）。
- 四路径数学落在 `OrdinarySwapMath.sol::deriveFeeSplit`、`::deriveSettlementPlan`、`::deriveFinalSettlement`；折扣落点集中在单个共享纯函数 `OrdinarySwapMath.sol::applyDiscount`（两个重载，分别作用于 `SettlementPlan` 与 `FinalSettlement`），四参 `OrdinarySwapMath.sol::deriveSettlementPlan` 重载、`OrdinarySwapMath.sol::deriveFinalSettlement` 与执行/报价调用点共用该落点：折扣后核心目标不变时，执行/报价调用点对已持有的结果套用共享变换，不再整份重算计划/结算；折扣后核心目标变化的报价路径仍从折扣后曲线推导其最终结算（计划本身的折扣经该共享变换施加）；discount 已带进 SettlementPlan 与 FinalSettlement；`SwapFacet.sol::_collectKnownInputFees`、`::_settleProtocolFee`、`::_collectProtocolFee` 与 beforeSwap 合并 take 已随之改造；`MemeverseTransientState.sol` 的 `SwapContext` 已追加 `rebate`、`discount` 两个 transient 字段（§9.2）。报价与执行共用同一套数学，不得复制费率公式。

### 9.4 其它路径

- `MemeverseSwapRouter`：透传 hookData；每一笔的推荐人地址由 hook 解；不改。
- `SettlementFacet`：preorder 不携带 referrer、不写 `firstTradeAt`、不返佣；不消费 `OrdinarySwapMath`，共享 math 改后只需回归。
- `DynamicFeeFacet`：不改。
- `MemeverseYTFlashSwapRouter`：PT/POL 普通池，行为见 §5.4；回归。
- `MemeverseFeePreviewReader`：不涉及 swap 返佣；不改。

## 10. 返佣账本、custody 与领取

### 10.1 结算入账规则（`onReferredSwap`）

`onReferredSwap(referee, referrerHint, currency, P)` 仅 hook 可调，是 swap 路径上唯一的 Registry 记账入口；它不写绑定。以下各步里的 `referrer` 都是这一笔的推荐人。规则：

1. `firstTradeAt == 0`：返回 `(0, 0)`。
2. 取这一笔的推荐人：`referrer = swapReferrer(referee, referrerHint)`（§5.1）。`referrer == 0`（没带有效地址且未绑定）：返回 `(0, 0)`。
3. `activityThreshold[currency] == 0`（不合格币种）：返回 `(0, 0)`。
4. 返佣窗口与折扣窗口都已过期：返回 `(0, 0)`，不做任何记账。
5. 取档位：`e = (now − epochStart) / 30 days`，`tier = countTier(active)`，`active` 取这一笔的推荐人 `referrer` 本链的活跃被推荐人数（§7.3）。`tier != referrerSettings[referrer].lastTier` 时更新 `referrerSettings[referrer].lastTier` 并发 `ReferrerTierChanged`。
6. 算金额（§8.4）：`r`、`d` 取这一笔的推荐人 `referrer` 的档位与折扣设置；返佣窗口内 `rebate = mulDiv(P, r, 3500)`，否则为 0；折扣窗口内 `discount = mulDiv(P, d, 3500)`，否则为 0。
7. 入账：`pendingRebate[referrer][currency] += rebate`；`rebate > 0` 才发 `ReferralRebateAccrued(referee, referrer, currency, rebate)`。
8. 计活跃（只在返佣窗口内，§7.2）：`epochFee[referee][currency]` 的 epoch 变了先重置；`amount += P`；`amount >= A_c` 且 `lastActiveEpoch[referee] != e + 1` 时计一次并发 `RefereeActive`——`activeCount[referrer][e] += 1`，`referrer` 是这一笔的推荐人；若因此档位变化，更新 `referrerSettings[referrer].lastTier` 并发 `ReferrerTierChanged`（下一笔生效）。
9. `discount > 0` 发 `RefereeDiscountApplied(referee, referrer, currency, discount, tier)`。
10. 返回 `(rebate, discount)`。

- 本笔的返佣和折扣用第 5 步的 `tier`（结算开始时）；本笔的活跃只影响下一笔。
- 推荐返佣在返佣窗口内都累计，即使 `rebate == 0`（T1 推荐人设折扣 5%）也计活跃；档位不被推荐返佣卡住。
- 折扣到期（365 天）后 `discount = 0`，推荐返佣继续到 730 天；折扣金额归国库。
- 「返佣窗口已过期而折扣窗口未过期」不可达（§8.6）：当前常量下第 4 步等价于「返佣窗口已过期即返回，不做任何记账」。

### 10.2 pending 与 custody

- 返佣账本在 Registry：`pendingRebate[referrer][currency]`，只在 `onReferredSwap` 累加、在 `claimRebate` 清零。
- custody 在 hook：`rebateCustody[currency]`。结算时 `+= 推荐返佣金额`；`payRebate` 时 `-= amount`。
- 不变量：`rebateCustody[currency] == Σ pendingRebate[*][currency]`（按币种）；hook 在币种 `c` 的代币余额 `>= rebateCustody[c]`（custody 计数有真实代币背书）。
- LP fee 与返佣 custody 分账：claim 不能动 LP fee，`payRebate` 不得用 LP fee 垫付。

### 10.3 `claimRebate`

`claimRebate(currency, recipient)` 由推荐人本人调用，`nonReentrant`：

- `recipient != 0`，否则 revert `InvalidRecipient`。校验顺序：先校验 `recipient`，再读 pending。
- `amount = pendingRebate[msg.sender][currency]`；pending 为 0 时直接返回 0，不 revert、不发事件。
- `require(hook != 0)`（否则 revert `NotHook`）。
- CEI 顺序：清零 pending 并发 `ReferralRebateClaimed(msg.sender, currency, recipient, amount)`，再调用 `hook.payRebate(currency, recipient, amount)`；hook 转账失败时整笔回滚，清零与事件一并回滚。
- 返回 `amount`。

领取入口在 Registry（从 hook 移到 Registry）。pending 归 `msg.sender`；`recipient` 仅为 payout destination。到期后已入账的 pending 仍可领取。

### 10.4 `payRebate`（hook 侧）

- `payRebate(Currency, address, uint256)`：hook 侧 `onlyRegistry`（否则 `NotRegistry`），`nonReentrant`。
- 检查 `rebateCustody[currency] >= amount`，不足 revert `InsufficientRebateCustody(currency, available, required)`；先 `rebateCustody[currency] -= amount`，再调 `CurrencySettler.sol::transferWithGuard`（现行 `using CurrencySettler for Currency` 的调用形式）转账给 `recipient`；CEI。转账的代币若自身 revert，冒出来的是该代币自己的错误（`OutrunSafeERC20.sol` 原样转抛其返回数据）；`OutrunSafeERC20.SafeERC20FailedOperation(address token)` 只覆盖三种情况：转账调用成功但返回 false；调用成功、返回数据非空且首个 32 字节字既不是 true 也不是 false；调用成功、没有返回数据且该代币地址没有代码。

## 11. 跨链同步

本服务不含跨链同步。绑定、档位与返佣账本按链独立，合约之间没有跨链通道；每条链的绑定只由该链的 registrar 或首笔 swap 写入（§4）。用户在其它链的绑定依赖集成方在该链的首笔 swap 传地址（§21.2）。

## 12. Lens 与预览

- Lens 是不可升级的独立合约。当前实现：`MemeverseUniswapHookLens.sol::quoteSwap(hook, key, params, trader)` 返回 `IMemeverseUniswapHook.SwapQuote`；`MemeverseSwapRouter.sol::quoteSwap(key, params, trader)` 只是 Lens 的包装（`hookLens` immutable）。
- Lens 报价读 Registry，按 `hasTraded(referee)` 路由，不再要求 trader 已绑定：
  - `hasTraded(referee) == false`：`previewFirstSwap(referee, referrerHint, currency, P)`。
  - 否则：`previewReferral(referee, referrerHint, currency, P)`。
  - `trader == address(0)`：不触发任何 preview，推荐返佣与折扣为 0（`test/referral/ReferralLensQuote.t.sol::test_RoutesThePreviewByTheRegistryTradeClock`）。
- 两个报价入口：Lens `quoteSwap(hook, key, params, trader)`（签名不变）是「不传地址的那笔交易」的报价；Lens `quoteSwapWithReferrer(hook, key, params, trader, referrerHint)`（新增）是「传了该地址的那笔交易」的报价，对每一种用户状态都成立。Router `MemeverseSwapRouter.sol::quoteSwap(key, params, trader)` 签名不变，仍是 Lens `quoteSwap` 的包装。
- `eligible` = 该笔是否产生推荐经济效果：这一笔的推荐人非无且币种为合格币种（§9.3：hook 已注册为协议费币种 且 `A[currency] > 0`）且在返佣窗口内。Registry 预览只按 `A` 判定、不读 hook 的币种注册；配置期互检（§9.3）使 `A > 0` 且未注册的状态不能由 setter 产生，仅升级前遗留的 `(supported=false, A>0)` 状态下，预览返回 `eligible = true` 与非零金额而执行在返回金额非零时被 hook 以 `ReferralCurrencyNotSupported` 回滚（返回 0 的 dust 不触发回滚，见 §21.2）；该遗留状态由部署断言（仅覆盖环境变量中配置了地址的币种，其阈值由脚本常量按 `decimals()` 换算）、运维人工检查与链上 fail-closed 守卫处理。此时 Lens 不复现 `ReferralCurrencyNotSupported`：它对这笔将被 hook 拒绝的 swap 照常给出报价（`test/referral/ReferralLensQuote.t.sol::test_UnderTheExcludedMisconfiguration_QuotePreviewsWhatTheSwapRefuses`）。
- `previewReferral` 在 `firstTradeAt == 0` 时返回全 0；`previewFirstSwap` 在 `firstTradeAt != 0` 时返回全 0。
- 两个 preview 与两个入口（`onFirstSwap`、`onReferredSwap`）共用同一条「这一笔的推荐人」规则（`swapReferrer`，§5.1）与同一个纯计算部分，不写状态。`previewFirstSwap` 模拟 `onFirstSwap` 的绑定规则，按 `firstTradeAt = now` 计算完整的 730 / 365 天窗口。
- preview == execution：报价的四条路径与执行共用 `OrdinarySwapMath` 的 discount 字段，不能复制费率公式；同一状态下报价与执行的推荐返佣、折扣一致。Lens 对预览结果做与 hook 相同的守卫：`返佣 + 折扣 > P` 时报价 revert `ReferralAmountExceedsProtocolFee()`，与执行一致。路径 2 的报价：`estimatedUserOutputAmount` = 请求净输出，`estimatedUserInputAmount` = 折后核心输出目标的曲线反推出的核心输入 + 未打折的 LP fee。报价与成交的逐 wei 相等在跨刻度位图字边界及恰好填满交易者内部价格限制时同样成立（见 §21.3）。
- 绑定校验：Lens 在非零 trader、非零 `params.amountSpecified` 且 `hook.referralRegistry()` 非零的报价中，调用 preview 前校验 `registry.hook() == address(hook)`；不相等（Registry 尚未 `setHook` 或已绑定其它 hook）时以与执行相同的 `NotHook` 回滚，不返回报价（与 §19.2 的 fail-closed 要求同向）。零金额报价、`trader == address(0)` 与 `hook.referralRegistry() == address(0)` 不触发该检查（与既有预览路径一致）。`Registry.hook() == hook` 是正常部署不变量（`setHook` 一次性；cache resolved 前必有该 hook 的 `onFirstSwap` 成功调用），该 fail-closed 只在该不变量被破坏的部署态生效，不改写常态 preview == execution 口径（§17 第 9 条、[invariants.md](../invariants.md#inv-20-推荐返佣偿付能力protocol-fee-拆分守恒与关系不变量) INV-20）。测试 `test/referral/ReferralLensQuote.t.sol::test_RegistryHookUnbound_QuoteRevertsNotHook`、`::test_RegistryBoundToAnotherHook_QuoteRevertsNotHook`。
- 成立前提：报价入口传入的 `referrerHint` 与实际执行时 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的推荐人地址一致（v1 信封 `0x01 || bytes20(referrer)`，见 §5.1），且其余状态相同；对全部用户状态成立（首笔、已交易未绑定、已绑定）。不带地址的报价（Lens / Router `quoteSwap`，等价 `referrerHint = address(0)`）就是「不传地址的那笔交易」的报价，只对不带地址的执行成立。
- 不带地址的报价对「带地址的执行」不是保守报价（§23.1 的 D2、D7）：执行按所传地址的档位与折扣设置结算，该地址的有效折扣更低时，报价承诺的金额优于成交——用户实付的协议费比报价多。传了地址的集成方必须用 `quoteSwapWithReferrer` 报同一个地址，不论用户处于哪种状态；是否带地址由各集成方自行决定，本规范不规定任何前端（含官方前端）是否带地址。

下表是「交易前状态 × 报价入口带的地址 → 按谁计算」，即 §5.4 行为表的报价版；每一行的报价等于带同一个地址执行的成交。

| 交易前状态 | 报价入口带的地址 | 预览入口 | 按谁计算 |
| --- | --- | --- | --- |
| `UNBOUND`（未交易、未绑定） | 无或无效 | `previewFirstSwap` | 无推荐人，金额全 0 |
| `UNBOUND`（未交易、未绑定） | 有效地址 B | `previewFirstSwap` | B（其档位与折扣设置） |
| 已绑定 A、尚未交易（registrar 预绑，`LOCAL`） | 无或无效 | `previewFirstSwap` | A |
| 已绑定 A、尚未交易（registrar 预绑，`LOCAL`） | 有效地址 B，B 不是 A | `previewFirstSwap` | B，只这一笔 |
| `TRADED_UNBOUND`（已交易、未绑定） | 无或无效 | `previewReferral` | 无推荐人，金额全 0 |
| `TRADED_UNBOUND` | 有效地址 B | `previewReferral` | B，只这一笔 |
| 已绑定 A（已交易） | 无或无效 | `previewReferral` | A |
| 已绑定 A | 地址 A | `previewReferral` | A |
| 已绑定 A | 有效地址 B，B 不是 A | `previewReferral` | B，只这一笔 |

- 总前提：表中各行『按 … 计算』均以合格币种（§9.3：hook 已注册为协议费币种 且 `A[currency] > 0`）为前提；否则金额全 0、`eligible = false`（预览按 `A` 判定，见上）。报价不写状态：表里「只这一笔」的行不改绑定。
- 上表首笔状态的现行测试：`test/referral/ReferralLensQuote.t.sol::test_FirstSwapState_UnboundWithoutAHint_QuotesNothing`、`::test_FirstSwapState_UnboundWithAValidHint_QuotesThatReferrer`、`::test_FirstSwapState_UnboundWithASelfHint_QuotesNothing`、`::test_FirstSwapState_LocalBinding_HintWinsForThatSwap`、`::test_FirstSwapState_CurrencyWithoutThreshold_QuotesNothingEvenWithAValidHint`、`::test_FirstSwapWithTheMatchingHint_QuotesWhatTheSwapSettles`；后续状态：`::test_LaterSwap_QuotedWithAReferrer_QuotesWhatTheSwapSettles`、`::test_LaterSwap_QuotedWithoutAReferrer_QuotesWhatTheSwapSettles`；路由与零 trader：`::test_RoutesThePreviewByTheRegistryTradeClock`。
- 首笔前已有绑定 A、报价不带地址或带本人地址：按 A 计算，成交后绑定不变。
- `TRADED_UNBOUND` 加有效地址：按该地址计算，报价（`quoteSwapWithReferrer` 带同一个地址）与执行一致；不带地址时金额全 0。
- 报价入口与返回字段已获用户批准（§23.1 的 D2、D5）：
  - Lens 保留 `MemeverseUniswapHookLens.sol::quoteSwap(hook, key, params, trader)`，签名不变，等价于 `referrerHint = address(0)`。
  - Lens 新增 `quoteSwapWithReferrer(hook, key, params, trader, referrerHint)`；两者都返回 `IMemeverseUniswapHook.SwapQuote`。
  - `MemeverseSwapRouter.sol::quoteSwap(key, params, trader)` 签名不变，包装 Lens 的 `quoteSwap`，等价于 `referrerHint = address(0)` 的报价，只对不带地址的执行成立；传了地址的集成方直接调 `quoteSwapWithReferrer` 报同一个地址，不论用户处于哪种状态。
  - `SwapQuote` 的字段与口径见 §13.3。
- Lens 不可升级，Router 的 `hookLens` 为 immutable：Lens 与 Router 需随本服务全新部署。

## 13. 接口面

### 13.1 Registry

```solidity
function bindReferral(address referee, address referrer) external returns (bool bound); // onlyRegistrar
function onFirstSwap(address referee, address referrerHint)
    external returns (address referrer, uint64 firstTradeAt); // onlyHook
function onReferredSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
    external returns (uint256 rebate, uint256 discount); // onlyHook；不写绑定
function claimRebate(address currency, address recipient) external returns (uint256 amount);

function setRegistrar(address registrar, bool allowed) external; // onlyOwner
function setHook(address hook_) external;                        // onlyOwner，一次性
function setActivityThreshold(address currency, uint256 amount) external; // onlyOwner
function setReferrerDiscountBps(uint16 discountBps) external;    // 推荐人本人
function transferOwnership(address newOwner);                    // onlyOwner；继承自 OutrunOwnableUpgradeable，无 renounceOwnership

function owner() external view returns (address);                // 继承自 OutrunOwnableUpgradeable；无 renounceOwnership
function referrerOf(address referee) external view returns (address);
function bindingOf(address referee) external view returns (Binding memory);
function hasTraded(address referee) external view returns (bool);
function referrerTier(address referrer) external view returns (uint8);
function activeCount(address referrer, uint64 epoch) external view returns (uint32);
function referralSettings(address referrer) external view returns (uint16);
function activityThreshold(address currency) external view returns (uint256);
function pendingRebate(address referrer, address currency) external view returns (uint256);
function referrerExpiresAt(address referee) external view returns (uint64);
function discountExpiresAt(address referee) external view returns (uint64);
function hook() external view returns (address);
function epochStart() external view returns (uint64);
function isRegistrar(address) external view returns (bool);
function previewReferral(address referee, address referrerHint, address currency, uint256 protocolFee)
    external view returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible);
function previewFirstSwap(address referee, address referrerHint, address currency, uint256 protocolFee)
    external view returns (uint8 tier, uint256 rebate, uint256 discount, bool eligible);
```

- `onReferredSwap` 与 `previewReferral` 各增加一个入参 `referrerHint`（第二位），返回值不变；`previewReferral` 在 `firstTradeAt == 0` 时返回全 0，`previewFirstSwap` 在 `firstTradeAt != 0` 时返回全 0。两个 preview 与两个入口（`onFirstSwap`、`onReferredSwap`）共用同一条「这一笔的推荐人」规则与同一个纯计算部分，不写状态（§12）。
- `referralSettings(referrer)` 返回推荐人的折扣设置值；`referrerTier(referrer)` 按当前 epoch 实时计算；`referrerExpiresAt` / `discountExpiresAt` 按 `firstTradeAt + 当前期限常量` 实时计算；`firstTradeAt == 0`（该链尚未交易，时钟未开始）时返回 0，不返回裸的期限常量。
- `setActivityThreshold`：`currency != 0`（仍受既有 `onlyOwner` 与 `InvalidThreshold` 校验）；`amount = 0` 表示停用、不设跨合约互检条件，`amount > 0` 要求 Registry 已绑定 hook 且该币种已在 hook 注册；错误名与完整配置期不变量详见 §9.3。`setReferrerDiscountBps`：`discountBps <= MAX_DISCOUNT_BPS`，只影响之后的交易。
- 已交易的 referee 即使未绑定也有 `firstTradeAt`（`hasTraded` 为 true），两个期限随之起算：`referrerExpiresAt` / `discountExpiresAt` 只看 `firstTradeAt`，不看是否绑定。

### 13.2 hook 新增

| 函数 | 可见性 / 鉴权 | 说明 |
| --- | --- | --- |
| `referralRegistry()` | view | Registry 地址，读 hook storage |
| `referralCacheOf(address principal)` | view | 返回 `(referrer, firstTradeAt, resolved)` |
| `payRebate(Currency, address, uint256)` | `onlyRegistry`，`nonReentrant` | §10.4 |
| `rebateCustodyOf(Currency)` | view | 返回 `rebateCustody[currency]` |

- 实现位置：`payRebate` / `referralRegistry()` / `referralCacheOf` / `rebateCustodyOf` 默认直接实现在 Router（`MemeverseUniswapHookUpgradeable.sol`）；若 Router 体积超限可拆到独立 facet（§22.4），`onlyRegistry` 语义不变。
- 旧 `pendingRebateOf` / `referrerRebateBps` 删除（§20）。

### 13.3 Lens 报价入口与 `SwapQuote`

本节的 Lens 报价入口与 `SwapQuote` 字段已获用户批准（§23.1 的 D5）。

```solidity
// MemeverseUniswapHookLens
function quoteSwap(IMemeverseUniswapHook hook, PoolKey calldata key, SwapParams calldata params, address trader)
    external view returns (IMemeverseUniswapHook.SwapQuote memory quote); // 保留，签名不变，等价 referrerHint = address(0)
function quoteSwapWithReferrer(
    IMemeverseUniswapHook hook,
    PoolKey calldata key,
    SwapParams calldata params,
    address trader,
    address referrerHint
) external view returns (IMemeverseUniswapHook.SwapQuote memory quote); // 新增
```

```solidity
struct SwapQuote {
    uint256 feeBps;
    uint256 estimatedUserInputAmount;
    uint256 estimatedUserOutputAmount;
    uint256 estimatedProtocolFeeAmount;
    uint256 estimatedLpFeeAmount;
    bool protocolFeeOnInput;
    uint256 referralRebateAmount;   // 尾部追加；无推荐经济效果时为 0
    uint256 referralDiscountAmount; // 尾部追加；无推荐经济效果时为 0
}
```

- Lens 保留 `quoteSwap`（签名不变，等价 `referrerHint = address(0)`，即「不传地址的那笔交易」的报价），新增 `quoteSwapWithReferrer`（「传了该地址的那笔交易」的报价，对每一种用户状态都成立）；两者都返回 `IMemeverseUniswapHook.SwapQuote`（§12）。
- `SwapQuote` 定义在 `IMemeverseUniswapHook.sol`，在结构体尾部追加 `referralRebateAmount`、`referralDiscountAmount` 两个字段；无推荐经济效果时两者为 0。
- `trader == address(0)`：不触发任何 preview，`referralRebateAmount` 与 `referralDiscountAmount` 为 0（`test/referral/ReferralLensQuote.t.sol::test_RoutesThePreviewByTheRegistryTradeClock`）。
- 口径：
  - `estimatedUserInputAmount` / `estimatedUserOutputAmount` = 折后交易者金额。
  - `estimatedLpFeeAmount` 不因折扣调整：四条路径都与同一请求无折扣时的报价逐 wei 相等（路径 2 同样按未打折核心输入分段回放计算），且该相等与交易者金额（`estimatedUserInputAmount` / `estimatedUserOutputAmount`）同成交的逐 wei 相等在跨刻度位图字边界及恰好填满交易者内部价格限制时同样成立（见 §21.3）。
  - `estimatedProtocolFeeAmount` = 交易者实际承担的协议费 = `P − 折扣金额`。
- 恒等式：
  - 协议费币腿在输入侧（协议费与 LP fee 同币种）时，`estimatedLpFeeAmount + estimatedProtocolFeeAmount = 交易者实付总费`；输出侧协议费与 LP fee 不同币种，不得相加。
  - `estimatedProtocolFeeAmount + referralDiscountAmount = P`。
  - 国库实收 = `estimatedProtocolFeeAmount − referralRebateAmount`。

## 14. 事件

Registry 事件共 12 个，全部由 Registry 发出；基座 `OutrunOwnableUpgradeable` 的事件 `OwnershipTransferred` 在 `initialize` 与 `transferOwnership` 时也由 Registry 发出，不在这 12 个之内。indexed 取舍按 §23.1 的 D4：所有地址参数一律 indexed（每条事件不超过 3 个，本表全部满足）；其余参数为 data。参数类型与 §18.1 的存储类型一致。

```solidity
event ReferralBound(address indexed referee, address indexed referrer, uint64 boundAt);
event RefereeFirstTrade(address indexed referee, address indexed referrer, uint64 firstTradeAt);
event ReferralRebateAccrued(address indexed referee, address indexed referrer, address indexed currency, uint256 amount);
event ReferralRebateClaimed(address indexed referrer, address indexed currency, address indexed recipient, uint256 amount);
event RefereeDiscountApplied(address indexed referee, address indexed referrer, address indexed currency, uint256 amount, uint8 tier);
event RefereeActive(address indexed referee, address indexed referrer, uint64 epoch);
event ReferrerTierChanged(address indexed referrer, uint8 oldTier, uint8 newTier, uint64 epoch);
event ReferrerSplitUpdated(address indexed referrer, uint16 oldDiscountBps, uint16 newDiscountBps);
event ActivityThresholdUpdated(address indexed currency, uint256 oldThreshold, uint256 newThreshold);
event RegistrarUpdated(address indexed registrar, bool allowed);
event HookUpdated(address indexed hook);
event EpochStarted(uint64 epochStart);
```

| 事件 | 触发时机 |
| --- | --- |
| `ReferralBound` | registrar 在空槽写入 `LOCAL`；首笔在未绑定地址上写入 `LOCAL` |
| `RefereeFirstTrade` | 该链首次公开 swap（含零费与 PT/POL）；`referrer` = 首笔这一笔的推荐人：地址有效则是该地址，否则是交易前的绑定，可能为 0 |
| `ReferralRebateAccrued` | 每笔返佣入 pending，`amount > 0` 时；`referrer` = 这一笔的推荐人 |
| `ReferralRebateClaimed` | 领取成功 |
| `RefereeDiscountApplied` | 每笔即时折扣，`amount > 0` 时；`referrer` = 这一笔的推荐人；`tier` 为该笔所用档位 |
| `RefereeActive` | 本 epoch 首次达到 `A`；`referrer` = 这一笔（第一笔达到门槛的 swap）的推荐人 |
| `ReferrerTierChanged` | 档位变化：结算时实时档位不等于 `lastTier`，或活跃达标使档位变化（下一笔生效） |
| `ReferrerSplitUpdated` | 推荐人改折扣比例 |
| `ActivityThresholdUpdated` | owner 改 `A` |
| `RegistrarUpdated` | owner 改白名单 |
| `HookUpdated` | owner 设置 hook |
| `EpochStarted` | `setHook` 设置 `epochStart` |

- 索引口径：Friends 表按 `ReferralBound` 重建，每链独立；一笔返佣、折扣或活跃归哪个推荐人以事件里的 `referrer`（这一笔的推荐人）为准，不能用绑定关系推断；收益按 `ReferralRebateAccrued` 与 `ReferralRebateClaimed`；折扣按 `RefereeDiscountApplied`；档位历史按 `ReferrerTierChanged`；活跃按 `RefereeActive`。
- 旧 `ReferrerRebateBpsUpdated`、旧签名（无 referee）的 `ReferralRebateAccrued`、hook 版 `ReferralRebateClaimed` 不再存在（§20）。

## 15. 错误

只列出有确定触发点的错误，按 hook 侧 / Registry 侧 / 部署脚本分组。

| 侧 | 错误 | 触发点 |
| --- | --- | --- |
| hook | `NotRegistry` | `payRebate` 的调用者不是 Registry |
| hook | `InvalidHookData()` | `SwapFacet.sol::_decodeReferrer` 遇到首字节 `0x00`（拦截 `abi.encode(referrer)` 左填充及意外零前缀载荷），或首字节 `0x01` 但 `hookData.length < 21`（§5.1） |
| hook | `ZeroAddress` | hook `initialize` 的 `referralRegistry_ == 0` |
| hook | `InsufficientRebateCustody(Currency currency, uint256 available, uint256 required)` | `payRebate` 时 `rebateCustody` 不足（§10.4） |
| hook | `ReferralAmountExceedsProtocolFee()` | hook 侧守恒防御检查：`返佣 + 折扣 > P`（§9.3）；Lens 报价对 Registry 预览结果做同一守卫（§12） |
| hook | `ReferralCurrencyNotSupported(address currency)` | Registry 返回的返佣或折扣大于 0，但该币种未在 hook 注册（§9.3；配置期互检使 setter 不再产生该状态，仅升级前遗留状态可触发） |
| hook | `ActivityThresholdSet(address currency, uint256 threshold)` | `setProtocolFeeCurrency(currency, false)` 时 Registry 的 `activityThreshold(currency)` 非零（配置期互检，§9.3、§19.1） |
| hook | `OutrunSafeERC20.SafeERC20FailedOperation(address token)` | `payRebate` 转账时，代币的 `transfer` 调用成功但返回 false；调用成功、返回数据非空且首个 32 字节字既不是 true 也不是 false；或调用成功、没有返回数据且代币地址没有代码（`OutrunSafeERC20.sol` 既有行为，三种情况）；代币自身 revert 时冒出的是该代币自己的错误（§10.4） |
| Registry | `NotRegistrar` | `bindReferral` 的调用者不在 registrar 白名单 |
| Registry | `NotHook` | `onFirstSwap` / `onReferredSwap` 的调用者不是 `hook`；含 Registry 尚未 `setHook` 时的首笔公开 swap（§19.2）；`claimRebate` 时 `hook == 0`（防御性检查：返佣只能经已绑定的 hook 入账，正常不可达）；Lens 在非零 trader、非零 `params.amountSpecified` 且 `hook.referralRegistry()` 非零的报价中若 `registry.hook() != address(hook)`（`registry = hook.referralRegistry()`）也以同一 selector revert `NotHook`（§12；由 Lens 自身回滚） |
| Registry | `SelfReferral` | `bindReferral` 中 `referrer == referee` |
| Registry | `HookAlreadySet` | `setHook` 时 `hook` 已设置（一次性） |
| Registry | `HookMismatch` | `setHook` 时 `hook.referralRegistry() != address(this)` |
| Registry | `InvalidThreshold` | `setActivityThreshold` 的 `currency == 0` |
| Registry | `HookNotBound` | `setActivityThreshold` 的 `amount > 0` 且 Registry 尚未 `setHook`（`hook == 0`）（配置期互检，§9.3、§19.1） |
| Registry | `ActivityThresholdCurrencyUnsupported(address hook, address currency)` | `setActivityThreshold` 的 `amount > 0` 且已绑定的 `hook.supportedProtocolFeeCurrencies(currency)` 为 false（配置期互检，§9.3） |
| Registry | `InvalidDiscount` | `setReferrerDiscountBps` 的 `discountBps > MAX_DISCOUNT_BPS` |
| Registry | `InvalidRecipient` | `claimRebate` 的 `recipient == 0` |
| Registry | `ZeroAddress` | `bindReferral` 中 `referee == 0` 或 `referrer == 0`；`initialize` 的 `initialOwner == 0`；`setHook` 的 `hook_ == 0` |
| Registry | `OwnableUnauthorizedAccount(address account)` | 非 owner 调用 owner 函数（基座 `OutrunOwnable.sol` 的 `onlyOwner`） |
| Registry | `OwnableInvalidOwner(address owner)` | `transferOwnership(0)`（基座 `OutrunOwnable.sol`）；`initialize(0)` 先命中 Registry 自己的检查，抛 `ZeroAddress` |
| 部署脚本 | `ReferralRegistryProbeFailed(address registry)` | `DeployMemeverseHookProxy.s.sol` 部署前探测 Registry 的 `hook()`：调用 revert、无返回数据、返回不足 32 字节、或高 12 字节非零；无 deployed code 的 Registry 地址也因无返回数据归入此错误（§19.1 第 3 步、§19.2） |
| 部署脚本 | `ReferralRegistryAlreadyBound(address registry, address boundHook)` | `DeployMemeverseHookProxy.s.sol` 探测到的 `hook()` 返回非零，且不等于同 nonce 复用的 hook proxy（§19.1 第 3 步、§19.2） |
| 部署脚本 | `ExistingHookReferralRegistryMismatch(address hook, address expectedReferralRegistry, address actualReferralRegistry)` | `DeployMemeverseHookProxy.s.sol` 同 nonce 复用已有 hook proxy：其存储的 `referralRegistry` 与配置的 `MEMEVERSE_REFERRAL_REGISTRY` 不一致（复用校验 `_validateExistingDeployment`；全新部署路径的 proxy 刚以同一配置初始化，不触发） |
| 部署脚本 | `RegistryImplementationBuildMismatch(address implementation, bytes32 expectedMetadataHash, bytes32 actualMetadataHash)` | `DeployReferralRegistry.s.sol` 同 nonce 重跑：proxy 尚未上链，而预期 implementation 地址上的 runtime code 不是本次构建（末尾的编译器元数据不同）（§19.1） |
| 部署脚本 | `RegistryImplementationMetadataUnreadable(address implementation, uint256 metadataLength, uint256 codeLength)` | `DeployReferralRegistry.s.sol` 同 nonce 重跑：proxy 尚未上链，且链上 implementation 的 runtime code 读不出编译器元数据（不足 2 字节、长度为 0、或长度超出代码长度）（§19.1） |
| 部署脚本 | `CurrencyThresholdRoundsToZero(address currency, string envVar)` | `DeployReferralRegistry.s.sol` 加载阈值配置：环境变量中配置了地址的币种按自身 `decimals()` 将从 18 位小数常量换算出的阈值向下取整为 0（如 UETH / UBNB 小数位少于 2 位）；在任何部署或 owner 调用之前失败（§19.1） |
| 部署脚本 | `CurrencyDecimalsUnsupported(address currency, uint8 decimals)` | `DeployReferralRegistry.s.sol` 加载阈值配置：环境变量中配置了地址的币种 `decimals()` 超过脚本支持的上限 |
| 部署脚本 | `DuplicateThresholdCurrency(address currency, string envVar, string otherEnvVar)` | `DeployReferralRegistry.s.sol` 加载阈值配置：`UUSD` / `UETH` / `UBNB` 中两个环境变量解析为同一非零币种地址 |
| 部署脚本 | `InvalidRegistrarEntry(string entry)` | `DeployReferralRegistry.s.sol` 解析 `REFERRAL_REGISTRARS`：某个逗号分隔项为空或为零地址（§19.1） |
| 部署脚本 | `RegistryHookMismatch(address registry, address expectedHook, address actualHook)` | `DeployReferralRegistry.s.sol` 的绑定闸门（`_wireRegistry` / `checkReferralDeployment` 绑定闸门）：Registry 已绑定其它 hook（`hook()` 非零且不等于配置 hook），先于任何数值打印与 owner 调用上报以命名错误 revert（§19.1）。部署校验阶段的 `RegistryHookMismatch`（`Registry.hook()` 不等于配置 hook，含尚未 `setHook`）发生在打印全部数值与待提交调用之后，是部署校验的第一个未满足条件的 revert（与 §19.1 第 6 步、operations §3.10.1 的部署校验顺序一致） |
| 部署脚本 | `HookRegistryMismatch(address hook, address expectedRegistry, address actualRegistry)` | `DeployReferralRegistry.s.sol` 的绑定闸门 / 部署校验：hook 的 `referralRegistry()` 不等于当前 Registry（hook 指向别的 Registry）；先于任何数值打印与 owner 调用上报（§19.1） |
| 部署脚本 | `CurrencyNotSupportedByHook(address hook, address currency)` | `DeployReferralRegistry.s.sol` 的绑定闸门 / 部署校验：环境变量中配置了地址的币种未在 hook 注册为协议费币种（`supportedProtocolFeeCurrencies(currency) == false`）；先于任何数值打印与 owner 调用上报（§19.1） |
| 部署脚本 | `RegistrarNotWhitelisted(address registry, address registrar)` | `DeployReferralRegistry.s.sol` 的配置校验（`referralwire` / `checkReferralDeployment`）：配置的 registrar 尚未在 Registry 白名单生效（§19.1） |
| 部署脚本 | `ActivityThresholdMismatch(address registry, address currency, uint256 expected, uint256 actual)` | `DeployReferralRegistry.s.sol` 的配置校验（`referralwire` / `checkReferralDeployment`）：环境变量中配置了地址的币种在 Registry 的 `activityThreshold(currency)` 不等于脚本常量换算值（含尚未写入）（§19.1） |
| 部署脚本 | `RegistryExpectedCodehashNotSet(string envVar)` | `DeployReferralRegistry.s.sol` 同 nonce 重跑：对应产物已在链上，但 `EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH` / `EXPECTED_REGISTRY_PROXY_CODEHASH` 未设、为空或为零（§19.1） |
| 部署脚本 | `RegistryCodehashMismatch(address artifact, bytes32 expectedCodehash, bytes32 actualCodehash)` | `DeployReferralRegistry.s.sol` 同 nonce 重跑复用已在链上产物：其 runtime codehash 与钉定环境变量不一致（§19.1） |
| 部署脚本 | `RegistryOwnerUnusable(address owner)` | `DeployReferralRegistry.s.sol` 的 `referral` 批次：`OWNER` 等于 Registry proxy、Registry implementation 或 OutrunDeployer（全新部署与重跑均拒绝）（§19.1） |

- 本表按规范与运维手册引用汇总主要确定性错误，并非脚本全部错误；完整声明与触发说明以 `script/DeployReferralRegistry.s.sol`、`script/DeployMemeverseHookProxy.s.sol` 的 error 声明区为准。
- 不是错误的情形：`onFirstSwap` 的推荐人地址无效（为 0 或等于 principal），视为无推荐人地址（§5.3）；`bindReferral` 命中已有绑定或已交易的 referee，返回 false（§6）；`claimRebate` 的 pending 为 0，返回 0（§10.3）；`onFirstSwap` 返回值的防御处理（§5.2）不 revert。
- 配置期互检错误声明：`HookNotBound` 与 `ActivityThresholdCurrencyUnsupported` 在 `IMemeverseReferralRegistry.sol`（Registry 接口），`ActivityThresholdSet` 在 `IMemeverseUniswapHook.sol`（hook 接口）；三者均为 setter 校验错误，事件与存储写入顺序不变。

## 16. 权限矩阵

| 角色 | 可执行 | 可写入 | 明确不能 |
| --- | --- | --- | --- |
| 白名单 registrar | `bindReferral` | 空槽（referee 尚未交易）→ `LOCAL` | 覆盖任何已有绑定；交易后绑定；写 `firstTradeAt`、档位、pending、`A` |
| hook | `onFirstSwap`、`onReferredSwap` | `onFirstSwap`：`firstTradeAt`；空槽 → `LOCAL`（仅首笔）。`onReferredSwap`：`pendingRebate`；`epochFee`；`lastActiveEpoch`；`activeCount`；`lastTier`——记账与活跃都按这一笔的推荐人写，不写绑定 | 覆盖任何已有绑定；交易后改绑定；改 `A`、白名单 |
| Registry（作为 hook 的调用者） | `payRebate` | hook 的 `rebateCustody` | 经该入口触碰 LP fee |
| owner（多签） | `setRegistrar`、`setHook`（一次性）、`setActivityThreshold`、`upgradeToAndCall`、`transferOwnership` | registrar 白名单；`hook` 与 `epochStart`；`A`（`amount = 0` 停用且不设跨合约互检条件；`amount > 0` 需已 `setHook` 且该币种已在 hook 注册；错误名、既有 `onlyOwner` 与 `currency != 0` 校验及配置期不变量详见 §9.3） | 用 setter 改期限、档位、总让利、下限、T2 / T3 人数（都是常量，只能经升级）；重复 `setHook`；pause（无此开关）；放弃所有权（没有 `renounceOwnership` 入口） |
| 推荐人本人 | `setReferrerDiscountBps`（仅自己）、`claimRebate`（仅自己的 pending） | 自己的折扣比例 | 改他人设置；领他人 pending |

- 没有任何角色可以代他人绑定：绑定只来自 registrar 与 hook 首笔两条路径（§4.2）。
- hook owner 的 `setProtocolFeeCurrency(currency, supported)` 仍 `onlyOwner` 且统一拒绝零地址 / native；`supported = true` 不设跨合约互检条件，`supported = false` 要求 Registry 的 `activityThreshold(currency) == 0`；错误名与完整配置期不变量详见 §9.3。`setHook` 一次性且不遍历已存阈值（§9.3）。
- owner 的信任假设：owner 经升级可改任何逻辑，以多签和事件披露约束。

## 17. 不变量

本节是推荐服务不变量的对应清单；自包含权威条目写在 [invariants.md](../invariants.md#inv-20-推荐返佣偿付能力protocol-fee-拆分守恒与关系不变量) INV-20「推荐返佣偿付能力、protocol fee 拆分守恒与关系不变量」。

1. LP 份额恒定：LP 不因推荐折扣少收——四条路径的 LP fee 都与同一请求无折扣时逐 wei 相等（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；路径 2 的核心交换虽然变小，LP fee 仍按未打折的那笔交换沿字边界分段回放计算（§9.2）。LP 份额名义上为毛费 `F` 的 65%：输入侧 protocol share 向下取整、余数归 LP；输出侧币腿上协议费是 grossed-up 金额（§8.2）。
2. 拆分守恒：同币种 `国库 + 推荐返佣金额 + 折扣金额 = P`；`推荐返佣金额 + 折扣金额 <= P`；舍入差进国库。一笔 swap 的返佣 + 折扣按这一笔的推荐人（§5.1）计算，且 `推荐返佣比例 + 有效折扣比例 <= 1500 bps`（占 `F`）。
3. custody 偿付：`rebateCustody[currency] == Σ pendingRebate[*][currency]`（按币种）；hook 在币种 `c` 的代币余额 `>= rebateCustody[c]`（custody 计数有真实代币背书）；LP fee 与返佣 custody 分账，claim 不能动 LP fee。
4. 绑定不可改：任何已有绑定不被任何路径替换；写入路径两条——外部 registrar、hook 首笔，两者都只写空槽（§4.2）；首笔交易之后任何路径都不再写入绑定（`TRADED_UNBOUND` 为终态），传地址不产生绑定。
5. 身份：`referrer != 0`；`referrer != referee`。
6. 活跃每 epoch 每 referee 至多一次，记给这一笔的推荐人——每个 referee 每 epoch 至多让一个推荐人的 `activeCount` 加 1；档位 = `max(activeCount[e], activeCount[e − 1])`（`e == 0` 时上一 epoch 取 0）；无逐关系循环、无批量任务。
7. 期限独立：返佣 730 天、折扣 365 天，起点都是 `firstTradeAt`；折扣到期后折扣金额归国库，推荐返佣继续到 730 天；730 天后两者都停，pending 仍可领。
8. 资格排除与配置期互检：PT/POL 与 `A = 0` 的币种不产生推荐返佣、折扣和活跃（正常 swap 成功、国库拿完整协议费）；配置期互检保证 `A > 0` 的币种必已注册为协议费币种（`setActivityThreshold` / `setProtocolFeeCurrency`，§9.3）。升级前遗留的 `(supported=false, A>0)` 状态：Registry 返回非零返佣或折扣时 hook 以 `ReferralCurrencyNotSupported(currency)` 回滚；返回 0 的 dust 不触发回滚、Registry 仍可能写活跃账本（残余风险，§21.2）。
9. preview == execution（成立前提见 §12：报价入口的 `referrerHint` 与执行 `hookData` 经 `SwapFacet.sol::_decodeReferrer` 解码出的推荐人地址一致（§5.1）且其余状态相同，对全部用户状态成立；不带地址的报价只对不带地址的执行成立；跨刻度位图字边界及恰好填满交易者内部价格限制时同样逐 wei 相等，见 §21.3）。
10. cache 不变：`referralCache[principal].resolved` 为 true 当且仅当 hook 最近一次从 Registry 得到的 `firstTradeAt != 0`（Registry 如实返回时即 `firstTradeAt[principal] != 0`，§5.2）。
11. 期限延长只向前；空档不补 pending、活跃、档位；已过期但新期限覆盖当前时间的关系才恢复（§18.4；「只向前」是治理承诺，不做链上强制）。
12. 升级保留：Registry 升级不丢关系；hook 升级不丢 cache 和 Registry 地址。
13. owner 存于 ERC-7201 命名空间 `outrun.storage.Ownable`，不在 Registry 命名空间内；只能经 `transferOwnership` 转移，不可放弃；升级门 = `onlyOwner`（不设自定义 code 校验；无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误）。

## 18. 存储、升级与期限延长

### 18.1 Registry 存储（ERC-7201 命名空间）

```solidity
struct Binding {
    address referrer;      // 0 = 未绑定
    uint64 boundAt;
    uint64 firstTradeAt;   // 0 = 尚未交易；>0 = hasTraded
}

struct EpochFee {
    uint64 epoch;
    uint256 amount;        // 本 epoch 协议费
}

struct ReferrerSettings {
    uint16 discountBps;    // 推荐人折扣设置值（结算时按档位 clamp）
    uint8 lastTier;        // 只用于事件 / UI 历史
}

struct ReferralRegistryStorage {
    mapping(address referee => Binding) binding;
    mapping(address referrer => ReferrerSettings) referrerSettings;
    mapping(address referrer => mapping(uint64 epoch => uint32)) activeCount;
    mapping(address referee => mapping(address currency => EpochFee)) epochFee;
    mapping(address referee => uint64) lastActiveEpoch; // 存 epoch+1；0 = 从未计过
    mapping(address referrer => mapping(address currency => uint256)) pendingRebate;
    mapping(address currency => uint256) activityThreshold;
    mapping(address registrar => bool) isRegistrar;
    address hook;
    uint64 epochStart;
}
```

- `Binding` 打包成 2 个 slot（20 + 8 + 8 = 36 bytes）；`firstTradeAt = 0` 表示 `hasTraded = false`，不另存 bool。
- 期限由 `firstTradeAt + 730 / 365 days` 实时计算；不存 `expiresAt`（期限是常量）。
- `ReferrerSettings` 把两个值打包在同一个 32-byte slot：`uint16 discountBps` + `uint8 lastTier`（共 3 bytes）；这是全新部署的初始布局，无升级迁移。`referrerSettings[referrer].discountBps` 是设置值（存储的意愿值），有效折扣比例结算时按档位 clamp；`referrerSettings[referrer].lastTier` 只用于事件 / UI 历史，语义不变。
- Registry 存储布局 append-only：升级只能在 struct 尾部追加，不得重排、改名、改类型。
- 命名空间声明（`layout at erc7201("outrun.storage.MemeverseReferralRegistry")`）只能写在最终的实现合约头上：抽象的 `MemeverseReferralRegistryCore` 带不了它（编译器拒绝把它放在抽象合约上，也禁止继承已带声明的合约），所以每个继承 core 的实现合约都要在自己的合约头重复这一行。
- 实现合约不得再声明自己的状态变量：状态变量从最基类到最派生类依次排布，这样的变量会落在同一命名空间内、Registry 存储结构体之后，正是下一个追加字段的位置。
- owner 由基座存在 `outrun.storage.Ownable`，不占 `outrun.storage.MemeverseReferralRegistry`。
- 用合约名做成员访问只能触达该合约自己声明的成员：`MemeverseReferralRegistryCore.bindReferral` 可以，`MemeverseReferralRegistryUpgradeable.bindReferral` 不编译——实现合约自己不声明 external 函数，全部继承自 core 及其基类。引用函数用接口（`IMemeverseReferralRegistry.bindReferral`）或声明它的合约名。

### 18.2 hook 存储

```solidity
struct ReferralCache {
    address referrer;
    uint64 firstTradeAt;   // 起始时间；过期由 Registry 用当前期限计算
    bool resolved;         // 已从 Registry 得到非零 firstTradeAt（onFirstSwap 返回值）
}
mapping(address principal => ReferralCache) referralCache;
mapping(Currency => uint256) rebateCustody; // hook 已收到的返佣 custody
address referralRegistry;      // initialize 一次性写入；存 storage，不用 immutable
```

- 删除旧的两个推荐字段（`referrerRebateBps`、`pendingRebate`，§20）与在 `IMemeverseHookStorage.sol` 的 struct 尾部追加三个新字段，两者合起来构成全新部署的初始布局：既有 hook proxy 不得升级到它；新布局自部署起重新冻结、只能尾部追加。`SwapFacet` 经共享 ERC-7201 storage 读写。
- hook `initialize` 新增末位参数 `referralRegistry_` 必须非零（否则 `ZeroAddress`），无链上 code 检查；不存在「未配置 Registry 的 hook」运行模式（§23.1 的 D1）。

### 18.3 `setHook` 与升级

- `setHook(hook_)`：owner，一次性（已设置 revert `HookAlreadySet`）；`hook_ == 0` revert `ZeroAddress`；校验 `hook_.referralRegistry() == address(this)`（否则 `HookMismatch`）；写入 `hook` 并设 `epochStart`；发 `HookUpdated` 与 `EpochStarted`。一次性设置且不遍历 / 改写已存 `activityThreshold`；阈值写入须在 `setHook` 之后（§9.3、§19.1）。
- hook 地址错了只能升级 Registry 或部署新 Registry：重新部署 hook 不会更新 Registry 的一次性 `hook` 指针，部署脚本必须先校验。
- Registry 升级：UUPS，`onlyOwner`；`_authorizeUpgrade` 不设自定义 code 校验（无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误）；存储命名空间不做链上检查，只靠实现合约头的声明，残余风险见 §21.2——升级门发现不了丢掉声明的实现（§18.1）；升级不丢关系。
- hook 升级：`referralRegistry` 从 hook storage 读取，升级后不变；cache 与 `rebateCustody` 保留。部署规则：带推荐结算的实现只用于全新部署的 hook，旧布局的 hook proxy 不得升级到它——该指针只能在 `initialize` 里写入、没有 setter，旧 proxy 升级之后每一笔公开 swap 都会整笔回滚；升级前按运维手册做预检（docs/operations.md §3.9.5：`hook.referralRegistry()` 必须返回 Registry proxy 地址）。`_authorizeUpgrade` 不新增 `referralRegistry` 专用守卫、保持现状（§23.2）；既有 `UpgradePoolManagerMismatch` 守卫保留。

### 18.4 期限延长

- 期限是合约常量，没有 owner 可改的 setter（避免日常操作改已有承诺）；要改只能升级实现。
- 延长 = 一次部署 + 一次 `upgradeToAndCall` + 公告。`upgradeToAndCall` 不携带 call 数据（空 `data`），不定义任何被调函数。升级后所有关系（包括已有关系）的到期都按 `firstTradeAt + 新常量` 计算。
- 只向前：升级后仍有效的关系统一延长；已过期但 `firstTradeAt + 新期限 > now` 的关系恢复。「只向前」是治理承诺，不做链上强制（无 setter；owner 为多签；升级必须公告）。
- 期限升级不得使折扣窗口超出返佣窗口；否则必须先修订本文（§8.6）。
- 过去的空档不补：不补 pending、不补 `RefereeActive`、不补 `activeCount` / 档位。
- 没有逐关系循环、无迁移、无 cache 刷新。
- 返佣和折扣是两个独立期限，可以只延一个。

## 19. 部署与配置

### 19.1 顺序

全新部署是系统级的：Launcher 的 hook 绑定为 write-once（见 `upgradeability.md` / INV-04）；`MemeverseSwapRouter` 的 `hook`、`hookLens` 与 `MemeverseYTFlashSwapRouter` 的 `hook` 均为 immutable，Lens 不可升级；PoolKey 的 hooks 随 hook 地址变化。因此须连同 Launcher、两个 SwapRouter、Lens 与全部池 / LP token 一并重新部署，不适用于已有 Launcher 的环境。

1. 逐链部署 Registry implementation 与 UUPS proxy；`initialize(owner)`（多签）只写 owner（没有 delegate）。implementation `_disableInitializers`。由 `referral` 批次执行 / 上报。
2. 配置外部 registrar 白名单：活动合约由活动方部署；本服务只调 `setRegistrar(externalRegistrar, true)`，绑定由活动方流程触发。由 `referral` 批次执行 / 上报；`referral` 批次不写活跃阈值。
3. 部署新 hook（`initialize` 带 Registry 地址）：部署脚本在花费任何 CREATE3 salt 之前先探测该 Registry 地址的 `hook()`。全新部署路径要求调用成功且返回 0（尚未绑定任何 hook）；同 nonce 重跑复用已有 hook proxy 的路径要求调用成功且返回 0 或等于该已有 hook proxy。不成立时以命名错误 revert：调用失败（revert、无返回数据、返回不足 32 字节、高 12 字节非零；精确定义见 §19.2）为 `ReferralRegistryProbeFailed(address registry)`，已绑定其它 hook 为 `ReferralRegistryAlreadyBound(address registry, address boundHook)`。就 Registry 绑定检查而言，只有这两种情况会被拦下，且都在花费任何 salt 之前。脚本的 `run()` 路径是非原子的（六个产物各一笔交易）：先于每一次部署的只有 Registry 探测（无 deployed code 的 Registry 在探测处按无返回数据以 `ReferralRegistryProbeFailed` 拒绝）、零地址与地址检查（零地址、hook owner 可用）和 hook proxy 的 salt 检查；其它产物的 salt 被占用时，运行停在那个产物上，此前的产物已在链上。随后部署并接线 facets；owner 注册 uAsset 协议费币种（`MemeverseUniswapHookUpgradeable.sol::setProtocolFeeCurrency(currency, true)`，`supported = true` 不设跨合约互检条件，仍 `onlyOwner` 且统一拒绝零地址 / native）。属于 hook 部署批次。
4. `Registry.setHook(hook)`（`referralwire` 批次）：校验 `hook.referralRegistry() == Registry`，设 `epochStart`；一次性，不遍历 / 改写已存 `activityThreshold`。
5. 逐链 `setActivityThreshold`（`referralwire` 批次，必须在 `setHook` 之后）：UUSD 35、UETH 0.02、UBNB 0.05（按币种基础单位）；其它 uAsset 按部署表；PT/POL 不设。脚本按链可选：环境变量中对应币种地址未设、为空或为零的币种跳过并记日志；配置了地址的币种（`UUSD`、`UETH`、`UBNB`）的阈值由脚本常量按币种 `decimals()` 向下换算成基础单位，UETH / UBNB 的小数位少于 2 位时阈值舍入为 0，脚本拒绝（`CurrencyThresholdRoundsToZero`）。配置期互检（完整 setter 条件、错误名与配置期不变量详见 §9.3）：`setActivityThreshold` 要求已 `setHook` 且 `hook.supportedProtocolFeeCurrencies(currency) == true`（`amount = 0` 停用除外），`setProtocolFeeCurrency(currency, false)` 要求 `activityThreshold(currency) == 0`；两者既有的 `onlyOwner` 与地址校验保持不变。广播者 == owner 时：未绑先要求 registrar 配置已生效，执行 `setHook`，再执行阈值写入；已绑时先要求 registrar 配置已生效，再执行未写的阈值。广播者 != owner 时：按可执行顺序上报待提交调用：registrars → `setHook` → `setActivityThreshold`（阈值不得列在 `setHook` 之前）。
6. 验证：`Registry.hook()`（必须等于 hook 地址，确认 `setHook` 已完成）、`hook.referralRegistry()`、`isRegistrar`、`activityThreshold`、`hook.supportedProtocolFeeCurrencies`；逐链 `cast call`。配置期不变量：凡 `activityThreshold[c] > 0` 的币种 `c`，`hook.supportedProtocolFeeCurrencies(c)` 必须为 true（配置期互检在写入时强制；升级前遗留状态见 §21.2）。部署脚本断言只覆盖环境变量中配置了地址的币种（`UUSD`、`UETH`、`UBNB`，其阈值由脚本常量按 `decimals()` 换算，不论阈值是否已写入）：它们必须已在 hook 注册为协议费币种；其余币种由 setter 配置期互检与运维人工检查覆盖。脚本侧的对应物是 `script/DeployReferralRegistry.s.sol::checkReferralDeployment`（public view：`referralwire` 批次末尾自动执行，也可单独 dry-run）——绑定校验在它与 `referralwire` 的接线步骤（`_wireRegistry`）里都先于任何上报执行：三种失败——Registry 已绑到别的 hook（`RegistryHookMismatch`）、hook 指向别的 Registry（`HookRegistryMismatch`）、环境变量中配置了地址的币种 hook 不支持（`CurrencyNotSupportedByHook`）——都以命名错误回滚，不打印任何数值、也不输出任何 owner 调用；绑定校验通过后，按执行顺序先打印上述各项与仍待 owner 提交的调用（registrars → `setHook` → `setActivityThreshold`，阈值列在 `setHook` 之后；与 `referralwire` 相同），再按第一个未满足的条件 revert，并校验 registrar 白名单与已配置阈值（`activityThreshold`）均已生效。

部署脚本（`script/DeployReferralRegistry.s.sol`、`script/DeployMemeverseHookProxy.s.sol`；测试见 `test/script/DeployReferralRegistry.t.sol` 与 `test/script/DeployMemeverseHookProxy.t.sol`）的已实现行为：

- 两个批次，由 `BATCH` 选择。`referral`：部署 implementation 与 proxy（proxy 构造时 `initialize(owner)`），随后只执行 / 上报必须在任何推荐 swap 之前就位的 registrar 白名单（不再写活跃阈值）。`referralwire`：在 hook 批次之后运行，做绑定闸门、`setHook`、在 `setHook` 之后写入未写阈值（广播者 == owner 时：未绑先要求 registrar 配置已生效，执行 `setHook`，再执行阈值写入；已绑时先要求 registrar 配置已生效，再执行未写的阈值）与部署检查。
- 双角色：owner 不是广播者时，脚本不发 owner-only 调用，而是逐个上报——一行 WARNING 日志加一个 `OwnerCallPending` 事件，都带精确 calldata；两个批次都会发 `OwnerCallPending`。上报顺序按可执行顺序：registrars → `setHook` → `setActivityThreshold`（阈值不得列在 `setHook` 之前）。此时 `referralwire` 在 owner 执行之前以非零退出（先列出待提交的调用，再在第一个未满足的条件上 revert），owner 提交后重跑。`referralwire` 的绑定校验（`_wireRegistry`）先于任何 owner 调用的发送或上报执行：Registry 已绑到别的 hook、hook 指向别的 Registry、环境变量中配置了地址的币种 hook 不支持，这三种失败都以命名错误回滚，不输出任何 owner 调用。
- 同 nonce 重跑：已在链上的产物不重复部署（产物行写 `reused`），但必须通过代码哈希钉定——implementation 对 `EXPECTED_REGISTRY_IMPLEMENTATION_CODEHASH`，proxy 对 `EXPECTED_REGISTRY_PROXY_CODEHASH`，仅在对应产物已在链上时才要求；没设 revert `RegistryExpectedCodehashNotSet(string)`，不符 revert `RegistryCodehashMismatch(address, bytes32, bytes32)`；两者都在任何写入之前。哈希必须取自同一份构建首次部署的输出（`referral` 批次每个产物一行 `<name> <deployed|reused> on <address> codehash <0x…>`）。原因：Registry 实现合约的 runtime code 里嵌着自己的地址（constructor 把 `address(this)` 写进 runtime code 的两个位置），参照合约永远对不上——这两个位置来自 OpenZeppelin UUPS 基座的 `__self = address(this)` immutable（实测：Registry 的 runtime code 有 1 个不可变变量、2 处引用），所以钉定保留、仍是必要的。
  - 构建一致性检查只在 proxy 尚未上链、而预期 implementation 地址已有码时运行（即部署在 implementation 上链之后被中断的情形）：链上 implementation 必须是本次构建。比较的是 runtime code 末尾附带的编译器元数据（只覆盖源码与编译设置，与部署地址无关）；不一致以 `RegistryImplementationBuildMismatch(address implementation, bytes32 expectedMetadataHash, bytes32 actualMetadataHash)` 回滚，链上代码读不出元数据（不足 2 字节、长度为 0、或长度超出代码长度）以 `RegistryImplementationMetadataUnreadable(address implementation, uint256 metadataLength, uint256 codeLength)` 回滚。两道检查（代码哈希钉定与构建一致性）都在任何写入之前；这种被中断的部署改过源码之后不能续跑，要换新的 `DEPLOYMENT_NONCE` 重新部署并钉定新输出。
  - Registry 已完整部署时（proxy 已上链）：只做代码哈希钉定，不做构建一致性拒绝；重跑只补上缺失的 owner 配置，从不替换已部署 Registry 的代码（换代码是 owner 的 UUPS 升级）。此时若链上 implementation 与本次构建不是同一份，implementation 那一行多一段括在圆括号里的提示（`built from a different source state than this run: this batch never replaces the code of a deployed Registry, that is an owner upgrade`），放在行尾的 `codehash <hash>` 之前，`codehash` 仍是最后一个词。
- `OWNER` 属于 { Registry proxy, Registry implementation, OutrunDeployer } 之一时，部署与重跑都拒绝。
- 上报给 owner 的 `setHook` 调用描述带配置指纹 `[registry <r>, hook <h>, implementation <i>, swapFacet <f1>, dynamicFeeFacet <f2>, settlementFacet <f3>, block <n>]`：`implementation` 读的是 hook proxy 的 ERC-1967 实现槽，三个 facet 地址经 hook 的 getter 读。这些字段标识「正在被绑定的东西」——更换 hook 地址或升级 hook 实现都会改变指纹；hook proxy 的 codehash 对所有 hook proxy 都相同，标识不了被绑定的对象，不进指纹。变更 `MEMEVERSE_UNISWAP_HOOK` 之后此前所有 `setHook` 上报作废，多签签名前对照最新一次 `referralwire` 的输出。

### 19.2 部署注意

- 全新部署是系统级的，范围见 §19.1。旧 hook 与旧 Registry 地址不复用。
- uAsset 协议费币种注册是硬依赖：未注册时协议费按输入币计（含 memecoin），与目标不符。注册会改变收费腿，必须 fork 测四条路径与报价。
- `A` 只设在已注册的 uAsset 币种上；PT/POL 保持 0。配置期互检（§9.3）是主要强制手段：`setActivityThreshold` 的 `amount = 0` 停用且不设跨合约互检条件，`amount > 0` 要求已绑定 hook 且币种已在 hook 注册；`setProtocolFeeCurrency` 的 `supported = true` 不设跨合约互检条件，`supported = false` 要求 `activityThreshold(currency) == 0`；完整 setter 条件、错误名、既有 `onlyOwner` 与地址校验及配置期不变量详见 §9.3。部署顺序：`referral` 批次只部署并配置 registrar，hook 批次部署并注册协议费币种，`referralwire` 批次先 `setHook` 再写阈值（§19.1）。部署脚本断言仍覆盖环境变量中配置了地址的币种（`UUSD`、`UETH`、`UBNB`，其阈值由脚本常量按 `decimals()` 换算），其余币种由配置期互检与运维人工检查覆盖；升级前遗留 `(supported=false, A>0)` 状态不因 setter 互检自动消失，运行期守卫仅对非零返回回滚、零返回 dust 的账本残余风险与清零 / 补注册处置见 §21.2。
- 外部 registrar 的权限在活动结束后可移除；移除后其绑定调用 revert，由活动方捕获 / 忽略，或在活动结束前停止调用。
- `setHook` 一次性；hook 地址错了只能升级 Registry 或部署新 Registry。
- hook 的 `referralRegistry` 没有 setter：hook 部署脚本在部署前探测 Registry（`hook()` 可调用，全新部署时为 0；同 nonce 重跑时为 0 或等于已有 hook proxy），`hook()` 调用失败或已绑定其它 hook 时不会消耗 salt；同 nonce 重跑时 `hook()` 等于已有 hook proxy 也通过。「调用失败」的精确定义：`hook()` 调用 revert、无返回数据、返回不足 32 字节、或高 12 字节非零；探测只取返回数据的第一个 32 字节字，忽略其后的字节。探测不限制 gas：Registry 的 getter 异常停机会烧掉转发给它的全部 gas，结果仍是 `ReferralRegistryProbeFailed`。Registry 地址没有代码时，在探测处以无返回数据命中 `ReferralRegistryProbeFailed`（仍在花费任何 salt 之前）。`initialize` 只校验非零（§18.2）。部署后按 §19.1 第 6 步校验 `hook.referralRegistry()`。
- `setHook` 必须在 hook 对公众开放 swap 之前完成：Registry 未 `setHook` 时，首笔公开 swap 的 `onFirstSwap` 以 `NotHook` 回滚，整笔 swap 失败（fail-closed）。部署后按 §19.1 第 6 步校验 `Registry.hook()` 等于 hook 地址。
- `open` / `openSupportedUAssetsAfterReadiness` 与 `onboardUAsset` 的 swap readiness 门（`MemeverseScript.s.sol::_requireSwapReady`）在写白名单前通过 staticcall getter 读回 `hook.referralRegistry()` 与 Registry 的 `hook()`，并校验 `Registry.hook() == hook`；绑定失配以命名错误 `REFERRAL_REGISTRY_HOOK_NOT_READY` 阻断开放，防止在 `setHook` 完成前开放 uAsset 使所有公开 swap 以 `NotHook` 回滚（测试 `test/script/MemeverseScript.t.sol::testSwapReadinessRevertsWhenReferralRegistryIsUnbound`、`::testOpenSupportedUAssetsAfterReadinessDoesNotOpenWhenReferralRegistryUnbound`）。无 deployed code 或空返回的 Registry 目标不再有独立代码检查，在 staticcall getter 读回处由 `_readAddress` 的 `STATICCALL_ADDRESS_FAILED` fail closed。`onboardUAsset` 在 owner / registration-center 检查之后、任何 onboarding 写入之前同样调用 `_requireSwapReady`（`MEMEVERSE_SWAP_ROUTER` / `MEMEVERSE_UNISWAP_HOOK` 由 `_loadReadinessEnv` 可选装载），因此 `setSupportedUAsset` 白名单写入前即被上述检查阻断；仍受本节先 `setHook` 后公开 swap 的部署顺序约束。

## 20. 旧推荐机制删除清单

旧机制已整体删除，不再存在于代码中。它曾是：hook 上全局 `referrerRebateBps`（默认 1000），每笔带 referrer 的 swap 切 `P × bps / 3500` 进 hook 的 `pendingRebate`；无绑定、无期限、无折扣、自推荐合法。现行规则下每一笔 swap 同样读 hookData 的推荐人地址，但不是恢复旧机制：地址只在首笔写一次绑定（之后传地址只管这一笔），返佣按档位与折扣设置算并记在 Registry 的 `pendingRebate`，有 730 / 365 天期限，自推荐被挡（§5、§8、§10）。下表是已完成的删除与改造，「位置」指删除 / 改造前所在的文件。

| 类别（现状） | 项 | 删除 / 改造前的位置 |
| --- | --- | --- |
| 字段（已删除） | `referrerRebateBps`（`uint24`）、`pendingRebate` | `IMemeverseHookStorage.sol`（文件头留有一句删除说明） |
| 函数（已删除） | `claimRebate`、`pendingRebateOf`、`referrerRebateBps`、`setReferrerRebateBps` | `IMemeverseUniswapHook.sol`；实现在 `MemeverseUniswapHookUpgradeable.sol`。旧选择器不再被 hook 支持 |
| 事件（已删除） | `ReferralRebateAccrued(address indexed referrer, Currency indexed currency, uint256 amount)`、`ReferralRebateClaimed(address indexed referrer, address indexed recipient, Currency indexed currency, uint256 amount)`、`ReferrerRebateBpsUpdated(uint256 oldBps, uint256 newBps)` | `IMemeverseUniswapHook.sol`。同名事件 `ReferralRebateAccrued` / `ReferralRebateClaimed` 现由 Registry 按新签名发出（§14） |
| 错误（已删除） | `RebateExceedsProtocolShare` | `IMemeverseUniswapHook.sol` |
| 初始化默认值（已删除） | `DEFAULT_REFERRAL_REBATE_BPS = 1000` 及其在 `initialize` 中的写入与事件 | `MemeverseUniswapHookUpgradeable.sol::initialize` |
| 结算内部路径（已改造） | 旧返佣公式 `_computeRebate` 已删除，返佣与折扣统一在 `SwapFacet.sol::_settleReferralFee` 结算；`::_settleProtocolFee`、`::_collectProtocolFee`、`::_collectKnownInputFees` 的旧 rebate 记账与合并 take 已改为带返佣与折扣两个参数的版本；`::_decodeReferrer` 的解码结果供首笔 `onFirstSwap` 与每一笔结算的 `onReferredSwap`（§5.4） | `SwapFacet.sol` |
| transient 上下文（已追加） | `MemeverseTransientState.sol` 的 `SwapContext` 已追加 `rebate`、`discount` 两个 transient 字段（§9.2） | `MemeverseTransientState.sol` |
| 测试与 harness（已删除） | `test/swap/MemeverseReferralRebate.t.sol`、`test/swap/MemeverseReferralRebateRealV4.t.sol`、`test/swap/fork/MemeverseSwapForkRebate.t.sol` 已删除，由 `test/referral/**` 取代；`.harness/policy.json` 的 `test_mapping` 已不含引用旧测试文件的条目 | `test/swap/`、`test/swap/fork/`、`.harness/policy.json` |
| 其它引用旧 API 的测试（断言已改写） | `test/swap/MemeverseUniswapHookIntegration.t.sol`、`test/swap/MemeverseYTFlashSwapRouterIntegration.t.sol`、`test/swap/SettlementReentrancyRealV4.t.sol`、`test/swap/fork/MemeverseSwapFork.t.sol`：对 `pendingRebate` / `pendingRebateOf` / `referrerRebateBps` / `setReferrerRebateBps` 的断言已随 API 变更改写；PT/POL swap 不产生返佣（§5.4），`MemeverseYTFlashSwapRouterIntegration.t.sol` 的旧返佣断言据此改写 | `test/swap/`、`test/swap/fork/` |

- 存储布局：hook 存储布局冻结、只能在尾部追加（`IMemeverseHookStorage.sol` 文件头说明）。旧的两个推荐字段已删除、尾部已追加三个新字段，两者合起来构成全新部署的初始布局（§18.2）：既有 hook proxy 不得升级到它，只能全新部署；新布局自部署起重新冻结、只能尾部追加；无迁移、无 deprecated 路径。全新部署是系统级的（范围见 §19.1）。
- 残留检查：`src/`、`script/`、`test/` 中对上述旧标识符的引用只剩 `IMemeverseHookStorage.sol` 文件头的删除说明；验收条目见 §22.5。

## 21. 外部输入与已知风险

### 21.1 外部输入

- 其它合格币种的 `A`：owner 在注册时显式设置；UUSD 35、UETH 0.02、UBNB 0.05 已定。
- uAsset 在各链的 decimals 与地址：`A` 的部署值以币种基础单位写入。
- 外部 registrar 的地址与接口：由活动方提供；本服务只定义 `bindReferral` 与白名单。
- uAsset 协议费币种注册：逐链部署脚本，必须补注册并复核。
- 前端：推荐页、claim 页在合约完成后实现，不在本规范范围。

### 21.2 残余风险

- 第二钱包自绑刷档：合约只挡 `referrer == referee`。用户传自己的另一个地址时，这一笔的返佣归该地址、折扣按该地址的档位；自有收益不超过该地址档位的让利上限，每笔总让利仍 ≤ 1500 bps of F。刷档无法用地址规则根除：`A = 35 UUSD / epoch` 使 T2 需要 15 个每月各自产生 35 协议费的朋友，T3 需要 50 个；无金额上限，成本由总让利和 730 天期限约束。`A`、30 天 epoch、15 / 50 人提高成本但不能根除。
- 外部 registrar 被攻破或参数校验不严，可批量乱绑：活动合约由活动方审计、校验链接参数、每地址限领；Registry 的白名单和事件是审计面。
- 恶意前端在任意一笔 swap 塞自己的地址：这一笔的返佣归该地址，用户这一笔的折扣按该地址的档位与设置算。绑定只受首笔影响——首笔带该地址且用户尚未绑定时，用户被绑到这个地址；之后每一笔带地址都只归因那一笔。swap 由用户签名授权，用户选择了该前端，这是前端获客的固有取舍。第三方用 hook 部署回调代币池不在本服务威胁模型；本服务池只支持标准代币。
- 按链独立的代价：用户换了设备或浏览器、用了不带该地址的其它前端、或集成方保存的地址已过期时，用户在其它链的首笔不会绑定原推荐人；合约不提供补救通道（§4.3）。
- 档位按链独立是刻意取舍：推荐人可能在另一条链是 T1（§7.3）。
- owner 权限集中（多签加事件披露）：`transferOwnership` 仅 owner、零地址拒绝、发 `OwnershipTransferred`；合约上没有 `renounceOwnership`。
- Registry 的存储命名空间只靠实现合约头上的一行声明：实现合约若漏写或写错它，升级后账本会分裂（被推荐的 swap 回滚、pending 读不到）。这是 owner 升级时的误配置风险，本规范接受，不加链上检查。
- `setHook` 一次性：hook 地址错了只能升级 Registry 或部署新 Registry。
- 配置期互检与升级前遗留状态：配置期互检（§9.3）保证 `A > 0 ⇒ supported == true`、`supported == false ⇒ A == 0`；完整 setter 条件、错误名与既有校验详见 §9.3。因此正常新部署与全部 setter 路径不会产生 `(supported=false, A>0)`；升级前已存在的该状态不能由新 setter 产生，也不能经 `setProtocolFeeCurrency(currency, false)` 清除（会 revert `ActivityThresholdSet`）——升级前 owner 须对每个 `(supported=false, A>0)` 币种先调用 `setActivityThreshold(currency, 0)`（`amount = 0` 不设跨合约互检条件，仍要求 `onlyOwner` 且 `currency != 0`）清零，或调用 `setProtocolFeeCurrency(currency, true)` 注册该币种。运行期 `ReferralCurrencyNotSupported(currency)` 守卫保留为遗留状态 defense-in-depth：仅当 Registry 对未注册币种返回的返佣或折扣金额大于 0 时回滚，整笔 swap 与 Registry 记账回滚、账本与 custody 不变；若返回 `(0, 0)`（如 dust 取整为 0），守卫不触发、swap 成功，Registry 仍可能写 `epochFee` / 活跃账本。这是已记录的残余风险，不能宣称误配置下任何带推荐人的 swap 一律回滚、账本不变。`A = 0`（含 PT/POL）不产生活跃、不产生返佣与折扣，swap 正常成功、国库拿完整协议费。
- hook 首笔路径下「referee = 用户钱包」依赖集成方从用户账户开 session：带代码的聚合器 / 中继若代用户开 session，其全部用户共用一份 `firstTradeAt`、一份绑定与同一笔的归因（§3）。
- referrer 是任意地址、无资格要求：绑到无法调用 `claimRebate` 的地址时，返佣滞留 custody，无救援入口；本规范接受无救援（§3）。
- 归因地址由构造交易的一方决定：任意一笔 swap 的推荐人地址由构造交易的一方决定（前端、聚合器、代用户执行的机器人或中继），钱包签名前用户看不到这个地址。这一笔的返佣归该地址，用户这一笔的折扣按该地址的档位与设置算——一个最低档的新地址不给用户折扣。
- 公开地址的折扣谁传谁得：任何用户任何一笔都可以传任意公开地址，一个高档位、把折扣设置开到高的公开地址，谁传谁得到该地址的折扣；绑定低档推荐人的用户也能在带地址的那一笔拿到高折扣。这部分成交的金库分成从 30%（最低档）降到 20%（最高档），仍在「总让利 ≤ 15% of F、金库 ≥ 20% of F」之内。
- 活跃度跟着这一笔的推荐人走：用户本 epoch 第一笔达到门槛的交易传了谁，就算谁的用户。原推荐人的活跃数和档位可能因此下降。
- 返佣返现：地址主人可以把收到的返佣私下返还给用户（返佣变成返现）。总额仍受档位让利上限约束。
- 报价后改设置：折扣设置随时可由地址主人修改，报价之后改低会让成交差于报价。用户靠滑点保护，金库不受损。
- 报价与执行的地址不一致：集成方传了地址却用不带地址的报价，或报了另一个地址时，执行按所传地址的档位与折扣设置结算；所传地址的有效折扣更低时，报价承诺的金额优于成交。用户靠滑点保护，金库不受损。
- hookData 编码写错：`abi.encode(referrer)` 的首字节为 `0x00`，会被 `SwapFacet.sol::_decodeReferrer` 直接以 `InvalidHookData()` fail-closed 拦截，不再静默归因到无人控制的地址；但集成方若漏加版本前缀 `0x01` 而直接裸传 20 字节 `abi.encodePacked(referrer)`，首字节既非 `0x00` 也非 `0x01` 时会被视为非推荐用途载荷（返回 `address(0)`，不 revert、丢失归因），首字节恰为 `0x01` 且长度仅 20 字节时则回滚 `InvalidHookData()`——集成方携带推荐人时必须使用 `abi.encodePacked(uint8(1), referrer)`（§5.1）。
- 归因规则在不可升级的 Lens 里：归因规则的一部分写在不可升级的 Lens 里，规则再改需要重新部署 Lens 与 Router。
- 链下统计口径：链下统计不能再用绑定关系判断一笔返佣归谁，要读事件里的 `referrer`。

### 21.3 报价、可执行性与路径 2 回放的 v4 等构多段步进（已解决）

- 共享多段步进模型（唯一 canonical 见 [uniswap-v4.md §3.2](../swap/uniswap-v4.md#32-原始价格限制全范围容量与报价)，已批准并采纳见 §23.3）：普通动态 swap 在链上单一全范围仓位（`[-887200, 887200]`、`tickSpacing = 200`）下的 v4 等构位图字分段步进、O(1) 有效停止价解析与目标有界可执行性步进（`OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable`，在目标填满或抵达有效停止价时即停止，替代热路径前置的全范围容量求和），以及精确报价曲线、显式容量求和与单段 PIF 估算的职责分层，均以 [uniswap-v4.md §3.2](../swap/uniswap-v4.md#32-原始价格限制全范围容量与报价) 为准。
- 推荐域落地与原单段偏差消除：
  - 路径 2（exact-out、协议费在输出侧）未打折核心输入回放（`OrdinarySwapMath.sol::calculateUndiscountedExactOutCoreInput`）采纳同一按交易者裁切后有效停止价的目标有界位图字分段步进，带折扣时的 LP fee 在跨刻度位图字边界与恰好填满交易者内部价格限制时均与无折扣时逐 wei 相等。
  - 报价（`MemeverseUniswapHookLens.sol::quoteSwap` / `::quoteSwapWithReferrer`、`MemeverseSwapRouter.sol::quoteSwap`，以及无折扣时的 `MemeverseUniswapHookUpgradeable.sol::quoteSwapFeeWithContext`）在跨刻度位图字边界与恰好填满交易者内部价格限制时与实际成交逐 wei 相等（与曲线步进无关的既有文档例外保持不变：`referrerHint` 与 `hookData` 不一致、PoolManager unlock 中途原始余额不足导致输入侧费用 take 回滚、升级前遗留的 `(supported=false, A>0)` 币种、`Registry.hook()` 失配及零金额兼容预览）。
  - Lens 可执行性与 `beforeSwap` 可执行性（`FinalTargetNotExecutable`）及路径 2 折前/折后可执行性判定均与 v4 核心可成交性处处一致。

## 22. 验收

### 22.1 单元测试

- 绑定：registrar 未绑定 / 已 `LOCAL` / 交易后 / 自绑 / 零地址 / 未授权；首笔无推荐人地址 / 有推荐人地址 / 自推荐人地址 / 已 `LOCAL`（带不同的有效地址也不改绑定、不发绑定事件）/ 零费 / PT/POL；`onFirstSwap` 在时钟已存在时幂等（不写、不发事件）；首笔之后按 §5.4 的行为表逐行断言——带有效地址只归因这一笔、不写绑定，不带地址按绑定；preorder 不写；每链独立；`onFirstSwap` 返回 `firstTradeAt = 0` 时不写 cache、该笔 swap 国库拿完整 `P` 且不调 `onReferredSwap`、下一笔再次调 `onFirstSwap` 并在拿到非零时钟后写 cache，返回自身地址时按未绑定写 cache（防御处理与守恒守卫各项用 stub Registry 构造异常返回值）；两种异常同时出现（返回 `(principal, 0)`）时不写 cache、下一笔再次询问。
- hook 调用条件：四条路径都把这一笔的地址传给 `onReferredSwap`；cache 未解析时不调；cache 已解析但未绑定且地址无效时不调，地址有效时调一次且调用后 cache 的 `referrer` 仍为 0；cache 已绑定时 `referrerHint` 为 0 也调；cache 只由 `onFirstSwap` 写入，每次 swap 之后 cache 的 `referrer` 等于 Registry 绑定。
- 档位：`A` 按币种；UUSD / UETH / UBNB；任一币种达标一次；跨币种不求和；epoch 重置；`lastActiveEpoch` 防重复；T1 / T2 / T3 边界 14 / 15 / 49 / 50；`max(current, previous)`；降档；每链独立；730 天后不计活跃；365–730 天推荐返佣仍计；epoch 0 首次达标计 1、同一 epoch 第二次不重复、`e = 1` 再次计 1；活跃记给这一笔的推荐人，同一 referee 同一 epoch 先经 B 达标后，不带地址的 swap 不再给 A 加 1。
- 分账：折扣比例 clamp；推荐返佣比例 = 总让利 − 折扣；默认折扣 = 下限；T1 0 / 5；T2 2.5 / 7.5；T3 5 / 10；改档后 clamp；改折扣只影响之后；舍入；折扣到期归国库；推荐返佣到期停止；路径 2：交易者取得请求净输出（与无折扣时相同）、少付输入币（少付的量 = 未打折目标的核心输入 − 折后目标的核心输入，各按 v4 曲线取整），hook 输出侧预留 = `P − 折扣金额`，国库 = `P − 返佣 − 折扣`，LP fee 与无折扣时逐 wei 相等（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；带折扣时多一次曲线计算（未打折核心输入），算不完整即回滚。
- 期限：`firstTradeAt` 起算；730 / 365 边界；pending 到期可领；升级期限只向前，空档不补；已过期但新期限覆盖当前时间的恢复；仍有效的延长；`referrerExpiresAt` / `discountExpiresAt` 首笔前返回 0、首笔后返回 `firstTradeAt + 期限常量`。
- 领取：pending 清零；hook 转账；零 pending；recipient 为零；`rebateCustody` 不足 revert `InsufficientRebateCustody`；不能动 LP fee；重入。
- 权限：registrar / hook / owner；`setHook` 一次性；`setReferrerDiscountBps` 本人；`transferOwnership` 仅 owner、零地址拒绝、发 `OwnershipTransferred`；合约上没有 `renounceOwnership`。
- 预览：Lens 四条路径 == 执行（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；§12 表的每一种用户状态都覆盖，相等断言经 `quoteSwapWithReferrer` 且地址与执行的 hookData 一致；`TRADED_UNBOUND` 加有效地址：报价与执行都按该地址计算；不带地址的 `quoteSwap` 只与不带地址的执行相等；折扣 / 档位；PT/POL；Lens 对预览结果的守恒守卫：Registry 预览返回 `返佣 + 折扣 > P` 时 `quoteSwap` / `quoteSwapWithReferrer` revert `ReferralAmountExceedsProtocolFee`。
- 路径 1 容量边界：折后核心输入目标恰等于容量与超出容量的边界例（§9.2）。
- 路径 2 可执行性：成交前的容量与可执行性检查和未打折核心输出目标的 int128 可表示性检查按未打折的数做，所以这些检查回滚的请求带折扣时同样回滚；成交后另有按未打折的数做的两处检查——未打折目标的曲线回放（算不完整回滚 `FinalTargetNotExecutable`）与未打折用户输入的 int128 可表示性检查（`AmountNotRepresentable`）——它们回滚同样让整笔 swap 作废；成交后的完整成交检查比较折后目标，不带折扣时可执行的请求带折扣时必可执行；可执行的请求带折扣时取得请求净输出；Lens 对同一请求给出同样的可执行性判断与回滚结果（路径 1 同理：折后核心输入目标更大而回滚时，Lens 与执行一致）。因 `OrdinarySwapMath.sol::revertIfFinalTargetIsNotExecutable` 按交易者有效停止价沿刻度位图字边界分段判断，不可完整成交的 exact-out 目标在 `beforeSwap` 即回滚 `FinalTargetNotExecutable`，跨字边界与恰好填满内部价格限制时同样一致（见 §21.3）。
- 路径 2 边界：折扣金额 = `P`（hook 预留为 0、核心输出目标等于请求净输出；诚实 Registry 下不可达，用 stub Registry 或数学层单测覆盖）；最小请求（`P = 1 wei`）——路径 2 上 `P = 0` 不可能出现（池费率至少 100 bps、目标向上取整，`P` 至少 1 wei），`P = 0`（仍调 `onReferredSwap`，各项为 0）由协议费在输入侧那条路径（路径 1）的既有测试覆盖（`test/referral/ReferralSwapSettlement.t.sol::test_ZeroProtocolFeeIsStillReportedForABoundPrincipal`）；折扣已过期而返佣未到期（折扣 0、返佣 > 0）；首笔 swap 同时绑定并取折扣（`onFirstSwap` 之后同一笔调 `onReferredSwap`，四条路径）。
- 升级：Registry `_authorizeUpgrade` 不设自定义 code 校验（无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误），没有 endpoint 守卫；Registry 存储保留；hook cache 与 Registry 地址保留（`referralRegistry` 从 hook storage 读取，升级后不变）；期限升级只向前；hook 部署脚本对 Registry 的探测（`hook()` 调用失败（revert、无返回数据、无法解码）或已绑定其它 hook 时以命名错误 revert 且不消耗 salt；同 nonce 重跑且已绑定到本 hook 时通过）；升级前预检：`hook.referralRegistry()` 返回 Registry proxy 地址。
- 配置期互检与部署批次顺序：`setActivityThreshold` 的 `amount = 0` 停用且不设跨合约互检条件，`amount > 0` 未 `setHook` 时 revert `HookNotBound()`、币种未注册时 revert `ActivityThresholdCurrencyUnsupported(hook, currency)`；`setProtocolFeeCurrency` 的 `supported = true` 不设跨合约互检条件，`supported = false` 在 `activityThreshold(currency) != 0` 时 revert `ActivityThresholdSet(currency, threshold)`；完整 setter 条件、既有 `onlyOwner` 与地址校验及配置期不变量详见 §9.3。`setHook` 不遍历阈值。脚本 `referral` 批次只部署并配置 registrar（不写阈值），`referralwire` 在 `setHook` 后写阈值；广播者 != owner 的上报顺序为 registrars → `setHook` → `setActivityThreshold`；`checkReferralDeployment` 校验 registrars 与 thresholds 均已生效。
- 部署脚本（Registry）：同一份创建代码部署两份，runtime code 恰在两个 32 字节位置不同、其余字节相等（`test/script/DeployReferralRegistry.t.sol::test_TheImplementationRuntimeCodeEmbedsItsOwnAddress`）；已完整部署且来自另一份构建、哈希钉定正确时重跑通过、不部署任何东西、打印提示（`test/script/DeployReferralRegistry.t.sol::test_Deploy_ADeployedRegistryBuiltFromAnotherSourceIsReusedAndSaysSo`）。
- 删除跨链同步：Registry 外部函数面没有 `requestSync` / `quoteSync` / `peers` / `delegate` / `endpoint`；`initialize` 只写 owner；同步测试与 mock 全部删除、无编译残留；`referralwire` 做绑定闸门、`setHook`、阈值写入（在 `setHook` 之后）与部署校验（`test/referral/ReferralRegistry.t.sol::test_Initialize_WritesOnlyTheOwner`）。

现行测试指认（逐条对应上列验收项；同一行内的 `::` 沿用该行前一个文件）：
- 绑定与状态机：`test/referral/ReferralRegistry.t.sol::test_State_UnboundTo_Local_ByRegistrar`、`::test_State_UnboundTo_Local_ByFirstSwapWithHint`、`::test_State_UnboundTo_TradedUnbound_ByFirstSwapWithoutHint`、`::test_State_TradedUnbound_RejectsRegistrarPermanently`、`::test_State_Local_KeepsTheBindingButTheHintAttributesTheFirstSwap`、`::test_FirstSwap_IsIdempotentAfterFirstTrade`、`::test_Binding_IsNeverReplaced`；首笔之后的逐行归因由 `test/referral/ReferralRegistrySettlement.t.sol::test_Attribution_EveryStateOfTheReferee`、`::test_ThirdPartyFrontend_HintEarnsItsSwapAndTheBindingTheNext`、`::test_Attribution_EventsNameTheReferrerOfTheSwap` 与 `test/referral/ReferralSwapSettlement.t.sol::test_EveryPathForwardsTheSwapAddressToOnReferredSwap`、`::test_OnReferredSwapNeverWritesTheBinding` 覆盖。
- cache 防御处理：`test/referral/ReferralSwapSettlement.t.sol::test_FirstSwapAnswerWithoutTradeClockIsNotCachedAndPaysTheWholeFee`、`::test_SwapAfterAnAnswerWithoutTradeClockAsksAgainAndCachesTheNextClock`、`::test_FirstSwapAnswerNamingThePrincipalIsCachedAsUnbound`、`::test_UnresolvedCacheIsNeverReportedWhateverTheAddress`。
- 档位与活跃：`test/referral/ReferralRegistryTier.t.sol::test_Thresholds_EachCurrencyQualifiesOnItsOwn`、`::test_Thresholds_AreNotSummedAcrossCurrencies`、`::test_Activity_CountsOncePerEpochAndAgainInTheNext`、`::test_Tier_Boundaries_14_15_49_50`、`::test_Tier_TakesTheLargerOfCurrentAndPreviousEpoch`、`::test_Tier_DowngradesDirectlyToTier1AfterTwoQuietEpochs`、`::test_Tier_IsPerChain`、`::test_Activity_IsNotCountedAfterTheRebateWindow`。
- 分账与期限：`test/referral/ReferralRegistrySettlement.t.sol::test_Clamp_SettingBelowFloor_TakesTheFloor`、`::test_Split_TotalFeeHundredAtTier3`、`::test_Windows_DiscountStopsAfter365Days_RebateContinues`、`::test_Windows_RebateStopsAfter730Days`；路径 2 与四路径由 `test/referral/ReferralSwapSettlement.t.sol::test_FirstSwapWithValidHintTakesTheDiscountOnEveryPath`、`::test_Path2DiscountEqualToWholeProtocolFeeReservesNothingOnTheOutputLeg`、`::test_Path2SmallestRequestRaisesOneWeiOfProtocolFeeAndSettles`、`::test_ExpiredDiscountWithAnOpenRebateWindowSettlesLikeTheNoReferralRun` 覆盖。
- 领取：`test/referral/ReferralRegistryClaim.t.sol::test_Claim_PaysPendingAndClearsIt`、`::test_RevertIf_RecipientIsZero`、`::test_Claim_ZeroPending_ReturnsZeroWithoutEventOrPayout`、`::test_RevertIf_HookCustodyIsShort_WholeClaimRollsBack`、`::test_Claim_IsNonReentrant`、`::test_Claim_PendingStaysClaimableAfterExpiry`。
- 权限：`test/referral/ReferralRegistry.t.sol::test_RevertIf_BindReferral_CallerIsNotRegistrar`、`::test_RevertIf_SwapAccounting_CallerIsNotHook`、`::test_RevertIf_HookNotBound_SwapAccountingFailsClosed`、`::test_SetReferrerDiscountBps_OnlyChangesCallerAndRejectsAboveMax`、`::test_TransferOwnership_OwnerOnlyAndAnnounced`、`::test_RenounceOwnership_Disabled`、`::test_SetHook_RevertIf_AlreadySet`。
- 预览：`test/referral/ReferralLensQuote.t.sol::test_FirstSwapState_UnboundWithoutAHint_QuotesNothing`、`::test_FirstSwapState_UnboundWithAValidHint_QuotesThatReferrer`、`::test_FirstSwapState_UnboundWithASelfHint_QuotesNothing`、`::test_FirstSwapState_LocalBinding_HintWinsForThatSwap`、`::test_FirstSwapState_CurrencyWithoutThreshold_QuotesNothingEvenWithAValidHint`、`::test_LaterSwap_QuotedWithAReferrer_QuotesWhatTheSwapSettles`、`::test_LaterSwap_QuotedWithoutAReferrer_QuotesWhatTheSwapSettles`、`::test_RoutesThePreviewByTheRegistryTradeClock`、`::test_FirstSwapWithTheMatchingHint_QuotesWhatTheSwapSettles`、`::test_RevertWhen_ThePreviewAnswersMoreThanTheGrossProtocolFee`、`::test_RevertWhen_ExactOutWithFeeOnOutput_ThePreviewAnswersMoreThanTheGrossProtocolFee`。
- 路径 1 / 2 边界：`test/referral/ReferralSwapSettlement.t.sol::test_RevertWhen_Path1DiscountPushesTheCoreInputPastCapacity`、`::test_Path1Int128BoundaryLargestInputExecutesWithDiscountAndOneWeiMoreReverts`、`::test_Path2Int128BoundaryIsDecidedOnTheUndiscountedInput`、`::test_DiscountEqualToWholeProtocolFeeLeavesNothingToCollect`。
- 升级：`test/referral/ReferralRegistryUpgrade.t.sol::test_Upgrade_PreservesEveryField`、`::test_Upgrade_StillValidRelationshipsAreExtended`、`::test_Upgrade_TheGapBackfillsNothing`、`::test_RevertIf_UpgradeTarget_HasNoCode`、`::test_StorageLayout_FollowsTheNamespaceAndOrder`；hook 侧 `test/referral/ReferralHookReferral.t.sol::test_UpgradeKeepsRegistryPointerCacheAndCustody`。
- 端到端与 fork：`test/referral/ReferralEndToEnd.t.sol::test_FirstSwapWithHint_BindsAndEarnsInTheSameSettlement`、`::test_TradedUnboundReferee_HintOnALaterSwapAttributesOnlyThatSwap`、`::test_Claim_PaysFromTheHookCustody_AndCustodyKeepsBackingThePendingLedger`、`::test_IneligiblePool_BindsAndStartsTheClock_ButEarnsNothing`、`::test_Windows_RunFromTheFirstTrade_AndLapseIndependently`；`test/referral/fork/ReferralSwapFork.t.sol::test_FirstSwapWithAReferrer_AccruesRebateAndDiscount`、`::test_Claim_TransfersTheCustodyAndZeroesThePendingBalance`。
- 四路径不变量：`test/referral/ReferralSwapInvariant.t.sol::invariant_BalancesAreConservedAcrossEverySwapAndClaim`、`::invariant_HookDeltasEqualItsTakesOnEveryPath`、`::invariant_CustodyIsBackedByTokensAndEqualsThePendingLedger`、`::invariant_StateMatchesTheShadowLedger`、`::invariant_BindingIsWrittenOnceAndNeverChanges`、`::invariant_CacheReferrerEqualsTheRegistryBinding`；两遍对比属性测试：`test/referral/ReferralSwapDifferential.t.sol::test_TwoRuns_AllPathsBothDirections_BoundTrader`、`::test_TwoRuns_AllPathsBothDirections_FirstSwapBindsAndTakesTheDiscount`、`::test_TimeWindows_DiscountEndsAfterOneYearAndRebateAfterTwoYears`、`::test_ExecutabilityAtTheCapacityBoundary_ExactInFeeOnInput`、`::test_ExecutabilityAtTheCapacityBoundary_ExactInFeeOnOutput`、`::test_ExecutabilityAtTheCapacityBoundary_ExactOutFeeOnInput`、`::test_ExecutabilityAtTheCapacityBoundary_ExactOutFeeOnOutput`。

### 22.2 不变量 / 模糊测试

- LP fee 不因折扣变化（四条路径都与同一请求无折扣时逐 wei 相等，含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；同一请求在有折扣与无折扣两态下：路径 1 的核心输入目标 = 未打折目标 + 折扣金额；路径 2 的核心输出目标 = 未打折目标 − 折扣金额；`国库 + 推荐返佣金额 + 折扣金额 = P`；`推荐返佣金额 + 折扣金额 <= P`；交易者侧的差额见下方第 3、4 条。
- 任何已有绑定不被任何路径替换；`referrer != referee`。
- 活跃每 epoch 每人一次，每个 referee 每 epoch 至多让一个推荐人的 `activeCount` 加 1；档位按 `max`；无循环 / 批量。
- PT/POL 与 `A = 0` 无经济效果。
- 期限延长只向前；空档不补 pending / 活跃 / 档位；已过期但新期限覆盖当前时间才恢复。
- `rebateCustody[currency] == Σ pendingRebate[*][currency]`（按币种），claim 不能动 LP fee；每笔 swap 与每次 claim 后 hook 在币种 `c` 的代币余额 `>= rebateCustody[c]`。
- preview == 执行，覆盖 §12 表的全部用户状态（首笔前已绑定 / 未绑定、已交易未绑定、已绑定，各带或不带有效地址），含跨刻度位图字边界与恰好填满交易者内部价格限制（见 §21.3）。相等断言经 Lens `quoteSwapWithReferrer` 且地址与执行 hookData 一致；不带地址的 Lens / Router `quoteSwap` 只对不带地址的执行断言相等。
- swap 四路径不变量与属性测试（必须成套，缺一不算完成）。手法：同一笔请求、同一个池子状态跑两遍——先按没有推荐关系成交一遍，回滚到成交前的状态，再按有推荐关系成交，逐 wei 对比（下称「两遍对比」）；全程使用真实 v4 PoolManager；并对请求量、费率、池子状态、档位、折扣设置与时间（跨 365 / 730 天窗口）做随机模糊测试。必须成立：
  1. LP fee 不因折扣变化：四条路径的 LP fee 两遍逐 wei 相等（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）。
  2. 协议费守恒：`P` 独立取得——取同一请求在无推荐关系那一遍的协议费（即那一遍的国库实收），不取自事件；有推荐关系那一遍的国库实收 + 返佣托管增量 + 折扣金额 = `P`，国库实收 ≥ 0，并与 `ProtocolFeeCollected`、`ReferralRebateAccrued`、`RefereeDiscountApplied` 三个事件逐 wei 一致。
  3. 指定侧不变、另一侧不劣：exact-in 两遍输入相同、有折扣时输出不少；exact-out 两遍输出相同、有折扣时输入不多。其中路径 3 的输出恰多折扣金额，路径 4 的输入恰少折扣金额；路径 1、2 的差额等于第 4 条独立算出的值（v4 对成交后价格取整，极小的折扣可能让两遍的金额逐 wei 相同）；跨刻度位图字边界与恰好填满交易者内部价格限制时同样逐 wei 相等（见 §21.3）。
  4. 路径 2 少付的输入 = 未打折核心输出目标的核心输入 − 折后核心输出目标的核心输入；路径 1 多得到的输出同理按两个核心输入目标各自算出（都按 v4 曲线与取整独立计算）。该等式在跨刻度位图字边界与恰好填满交易者内部价格限制时同样成立（见 §21.3）。
  5. 余额守恒：每一步 swap 前后，每种代币在交易者、LP、国库、返佣托管、池子与 hook 之间的余额总和不变（没有人多拿或少拿）；领取步骤单独核对「托管减少量 = 领取人收到量」。
  6. 记账平衡：hook 的 delta 入账（beforeSwap 返回的 specified delta 与 afterSwap 返回的 unspecified delta，各落在自己所在的币腿上）逐币种等于它的 take 合计（LP fee + 国库 + 返佣托管）；swap 正常结算不回滚。
  7. preview == execution：每笔 swap 前的 Lens 报价与成交逐 wei 相等（四条路径，含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）。
  8. 可执行性：路径 2 带折扣与不带折扣的可执行性判定相同（含跨刻度位图字边界与恰好填满交易者内部价格限制，见 §21.3）；路径 3、4 两遍相同；路径 1 只可能因折后核心输入目标更大而由可执行变为回滚，不会相反。
  9. 折扣 = 0 时（含折扣已过期而返佣仍在的情形），交易者的输入与输出、核心交换、LP fee 都与没有推荐关系的同一请求逐 wei 相同；此时返佣可以大于 0，国库实收相应减少。
  10. 托管偿付：hook 在币种 `c` 的余额 ≥ `rebateCustody[c]`，且 `rebateCustody[c] == Σ pendingRebate[*][c]`。
  11. 状态机：随机动作序列（registrar 绑定、四条路径的 swap、带或不带推荐人地址的首笔、首笔之后带或不带地址的 swap、改折扣设置、时间跨 epoch 边界与 365 / 730 天到期、领取）每一步对照独立记录的影子账本，绑定、`firstTradeAt`、档位、到期、pending 全部一致。
  其中第 5、6、10、11 条做成不变量套件（每一步核对全部不变量），第 1、2、3、4、7、8、9 条做成两遍对比的属性测试。第 1–9 条除以预先绑定为前提的用例外，各有一个首笔 swap 同时绑定并取折扣的变体。评审时逐条核对这些测试的断言是否真的覆盖了那条性质。

### 22.3 Fork / 集成

- 真实 v4 PoolManager；四池四路径；exact-in / exact-out；uAsset 协议费腿；PT/POL；preorder；YT flash；首笔；外部 registrar mock；claim。
- 全部部署链新部署回归；旧地址不复用。
- 配置期互检与部署断言：`A > 0 ⇒ supported == true` 由配置期互检在写入时保证（完整 setter 条件与错误名详见 §9.3；升级前遗留状态按 §21.2 处置）；部署脚本断言只覆盖环境变量中配置了地址的币种（`UUSD` / `UETH` / `UBNB`，其阈值由脚本常量按 `decimals()` 换算）必须在 hook 注册为协议费币种。

### 22.4 Gas / 体积

- forge gas snapshot：无推荐、有推荐 T1 / T2 / T3、首笔、已绑定用户带另一个地址的 swap、已交易未绑定带地址的 swap、路径 2 带折扣（多一次曲线计算）、首次活跃、降档、claim；与改动前基线对比。
- 量级预估（以实测校准，不作阈值）：首笔 `onFirstSwap` +40–70k；被推荐 swap `onReferredSwap` +30–50k（含外部调用 / 活跃写）；未推荐 +2–4k（cache 读）；claim +50–80k。
- `forge build --sizes`：Registry、hook、SwapFacet、Lens、Router 全部 <= 23,500 B。基线以改动前实测为准。若 hook 或 Router 超限：把 Registry 调用 / cache 拆到 `ReferralFacet`，或减少视图 / custom error；若 SwapFacet 超限：拆 facet，但先测 delegatecall 热路径成本。
- 实测记录（测量条件随数字标明；不是阈值，也不替代上面的 snapshot 前后对比）：
  - 体积（运行时字节码，上限 23,500 B，2026-12-24 复测）：Registry 8,936 B；hook 19,432 B；SwapFacet 16,185 B；DynamicFeeFacet 14,218 B；`MemeverseSwapRouter` 17,998 B；Lens 13,608 B。
  - 路径 2 的 swap gas（暖状态，`gasleft()` 夹住公开 swap，2026-12-24 复测）：无推荐 241,670；只带返佣 308,859；返佣加折扣 336,493（折扣本身约 +27,634）；带地址但不分账 261,669（比不带地址多 19,999，来源是解码 `hookData` 与多传一个参数的成本）。

### 22.5 完成标准

当前状态（事实陈述，不是完成声明）：Registry、hook、Lens 与部署脚本已实现并有测试覆盖（§1），按笔归因与跨链同步删除的改动同样已实现并有测试覆盖。swap 四路径不变量套件（§22.2 第 5、6、10、11 条）已落地并通过（`test/referral/ReferralSwapInvariant.t.sol`）。fork 套件已运行通过：2026-12-19 使用公开归档端点运行 `test/referral/fork/ReferralSwapFork.t.sol`，9 passed / 0 failed。当前 `eth_mainnet` 和 fork 测试的跳过检查共用 `ETHEREUM_MAINNET_RPC`，详见[运行环境记录](../../IMPLEMENTATION_EVIDENCE.md#recorded-environment-constraints)。评审发现与修复状态以评审台账为准（未在本规范内改写）；2026-12-17 的多角度评审记录仍为待修复项。原跨刻度位图字边界与恰好填满交易者内部价格限制的偏差已由 v4 等构多段步进消除（§21.3、§23.3）。与下列标准的写法有出入的一处：部署断言只覆盖环境变量中配置了地址的币种（`UUSD` / `UETH` / `UBNB`，其阈值由脚本常量按 `decimals()` 换算），其余币种靠运维手册的人工检查与 setter 配置期互检（§9.3、§19.1 第 6 步），本节与 §22.3 的「凡 `activityThreshold[c] > 0` 的币种」不变量由配置期互检在写入时保证、升级前遗留状态按 §21.2 处置。下面各条是完成标准。

- 按 policy 的 full gate 通过；`forge test` 全绿；新增测试覆盖 §22.1–§22.3。
- 四路径 preview == 执行（相等断言经 Lens `quoteSwapWithReferrer` 且地址与执行 hookData 一致，覆盖 §12 表的全部状态；不带地址的 Router `quoteSwap` 只对不带地址的执行断言相等，见 §12）；LP fee 不因折扣变化（四条路径逐 wei 相等）；守恒等式成立。
- 绑定 / 按笔归因 / 自推荐 / 权限全部覆盖。
- 档位边界、epoch、每链独立、730 / 365 期限覆盖。
- Registry 与 hook 的 size gate 通过；gas snapshot 有前后对比。
- 部署后 `Registry.hook`、`hook.referralRegistry`、`isRegistrar`、`activityThreshold`、`supportedProtocolFeeCurrencies` 全部校验通过；部署脚本 `referral` 批次只配置 registrar，`referralwire` 在 `setHook` 后写入阈值并校验 registrars 与 thresholds 生效。配置期互检保证 `A > 0 ⇒ supported == true`（完整 setter 条件、错误名、既有 `onlyOwner` 与地址校验及配置期不变量详见 §9.3）。升级前遗留 `(supported=false, A>0)` 状态按 §21.2 处置。部署脚本断言只覆盖环境变量中配置了地址的币种（`UUSD` / `UETH` / `UBNB`，其阈值由脚本常量按 `decimals()` 换算）必须已在 hook 注册为协议费币种。
- 旧推荐字段 / API / 事件 / 存储布局无残留；全新部署，无迁移。
- 文档与 ABI 同步；前端不在本范围。
- 文档/实现冲突的处理与文档更新流程以 [docs/ARCHITECTURE.md §2](../../ARCHITECTURE.md#2-文档分层与真源规则) 为唯一 home；本模块发现冲突时按该规则处理。

## 23. 已批准项

本章记录实现时需要用户拍板的七项取值（§23.1）：D1–D6 已于 2026-12-12、D7 已于 2026-12-13 获用户批准；正文规则即按下列取值定稿。§23.3 的报价与路径 2 回放多段等构改造已获用户批准并采纳；除此之外没有其它未决情形。

已定事项：Registry 所有权沿用仓库 UUPS 系基座（删除跨链基座时的连带处理）：保持原有权限行为——`transferOwnership` 可用、不可放弃（没有 `renounceOwnership` 入口）、升级门为 `onlyOwner`（不设自定义 code 校验；无代码目标在 UUPS 升级路径内 fail closed——`proxiableUUID()` 探针的空返回使 ABI-decode 失败并以空数据 revert，不产生命名错误）；这不是产品语义变更。

### 23.1 D1–D7 取值表

正文已按下列取值写成规则；七项均已获用户批准，其中 D3 随跨链同步删除而作废。

| 编号 | 已批准取值 | 为什么需要用户拍板 |
| --- | --- | --- |
| D1 | hook `initialize` 新增末位参数 `referralRegistry_` 必须非零（否则 `ZeroAddress`），无链上 code 检查；不存在「未配置 Registry 的 hook」运行模式（§18.2） | 改变 hook `initialize` 的签名与部署前置条件，并排除「先上 hook、后接 Registry」的运行模式 |
| D2 | `MemeverseSwapRouter.sol::quoteSwap` 签名不变，等价于 `referrerHint = address(0)` 的报价，即「不传地址的那笔交易」的报价。不带地址的报价对「带地址的执行」不是保守报价：执行按所传地址的档位与折扣设置结算，该地址的有效折扣更低时，报价承诺的金额优于成交。传了地址的集成方必须调 Lens 的 `quoteSwapWithReferrer` 报同一个地址，不论用户处于哪种状态；是否带地址由各集成方自行决定，本规范不规定任何前端（含官方前端）是否带地址（§12；Lens 入口与 `SwapQuote` 字段见 D5） | 不保证与带地址的执行相等：Router 报价不带地址，执行却按这一笔所传地址的档位与折扣设置结算（§12）；集成方传了地址就必须改调带地址的入口，报价才与成交一致 |
| D3 | 已作废：跨链同步已从规格整体移除，不再有同步接收 gas 常量（2026-12-13 用户决定删除跨链同步） | 原取值随同步删除而作废，不再对应正文规则 |
| D4 | 事件 indexed：所有地址参数一律 indexed（每条事件不超过 3 个）（§14） | 事件是 ABI，部署后不可改。`ReferralRebateAccrued` 与 `RefereeDiscountApplied` 新增 indexed 的 referee / referrer / currency，每条事件 topic 数增加，索引器查询需据此设计 |
| D5 | Lens 报价入口与 `SwapQuote` 字段（§12、§13.3）：Lens 保留 `quoteSwap`（签名不变）并新增 `quoteSwapWithReferrer`，两者都返回 `IMemeverseUniswapHook.SwapQuote`；`SwapQuote` 尾部追加 `referralRebateAmount`、`referralDiscountAmount`；`estimatedProtocolFeeAmount` 从毛协议费改为交易者实付协议费 `P − 折扣金额`。Router 侧入口见 D2 | Lens 与 `SwapQuote` 是对外 ABI，Lens 不可升级、只能重新部署；`estimatedProtocolFeeAmount` 的口径变更会影响按旧口径解读报价的集成方 |
| D6 | 四路径折扣落点与 `onReferredSwap` 调用时机（§9.2）；路径 1 改变核心输入目标，路径 2 改变核心输出目标与 hook 在输出侧的预留额；LP fee 四条路径都不因折扣变化；交易者：固定输入时多得到输出，固定输出时少付输入 | 它决定各路径上交易者少付的实现方式——按核心交换是否改变实现交易者少付：路径 1、2 改变核心交换（核心目标按折扣金额调整），路径 3、4 的核心交换与无折扣时完全相同——以及 Registry 调用所在回调，属于资金流；路径 1、3、4 的落点由「折扣是协议费减免、交易者少付」与现行四路径结算数学推得；路径 2 的 LP fee 不变需要在未打折目标上多算一次曲线，是单独取值；此前未逐路径写明；交易者侧效果修正（2026-12-12，已获用户批准）：路径 2 取得的输出 = 请求净输出、少付输入币（原写法「请求净输出 + 折扣金额」在 v4 下不可实现，且不是手续费折扣）；LP fee 四条路径不变 |
| D7 | 按笔归因、绑定只写一次（§4、§5、§12、§14）：每一笔公开 swap 经 `SwapFacet.sol::_decodeReferrer` 解码版本化 `hookData` 推荐信封（v1 为 `0x01 || bytes20(referrer)`，见 §5.1），地址有效（非 0 且不等于 principal）时，这一笔的推荐人就是该地址。档位、折扣设置、返佣收款人、活跃度记到谁名下与各事件的 `referrer` 全部用这一笔的推荐人；绑定只是没带有效地址时的默认值。绑定只在首笔交易时写一次，之后任何路径不改；首笔之后传地址只管这一笔，不写绑定 | 改变每一笔返佣与折扣的归属，属于资金流与产品语义 |

### 23.2 hook 升级的 referralRegistry 专用守卫（已决定不加）

- 2026-12-12 用户决定：hook 的 `_authorizeUpgrade` 不新增 `referralRegistry` 专用守卫，保持现状；既有 `UpgradePoolManagerMismatch` 守卫保留。原方案「`referralRegistry` 未设置时拒绝升级」不能实现——UUPS 升级时执行的是 proxy 当前实现里的 `_authorizeUpgrade`，新实现里的守卫拦不住旧 proxy 升到带推荐结算的实现，却会在那次误升级之后挡住全部补救升级。保留的措施是 §18.3 的部署规则（旧布局的 hook proxy 不得升级到带推荐结算的实现）与运维手册的升级前预检，二者都不需要链上代码。

### 23.3 报价与路径 2 回放的多段等构改造（已批准并采纳）

原单段曲线计算（报价数学与路径 2 未打折核心输入回放）在跨刻度位图字边界或恰好填满交易者内部价格限制时与 v4 核心成交存在若干 wei 偏差，曾于 2026-12-13 暂缓处理。后续用户已批准在 `OrdinarySwapMath.sol` 采纳与 Uniswap v4 `Pool.swap` 等构的全范围多段位图字步进方案（依托链上强制的单一全范围仓位 `[-887200, 887200]`、`tickSpacing = 200`，并按裁入全范围后的交易者有效停止价分段推进），消除全部跨字边界与恰好填满内部价格限制的报价、可执行性及路径 2 LP fee 偏差（详见 §21.3）。
