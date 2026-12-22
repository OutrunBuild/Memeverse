# 测试环境时间参数备忘录

本文件记录当前为本地/测试网部署缩短时间窗口所做的**临时改动**。这些改动属于测试脚手架，不是长期配置；上生产环境前必须按文末清单全部还原或删除。

## 时间换算

- 注册中心的 `DAY` 常量当前为 `180` 秒，即 **1 天 = 180 秒 = 3 分钟**。
- 创世持续 `durationDays` 天，部署脚本允许的注册时长范围为 `1` 到 `3` 天。
- 因此创世结束时间为注册后 `durationDays × 180` 秒：1 天为 3 分钟，3 天为 9 分钟。

## 锁定期

- 固定锁定期 `FIXED_LOCKUP_DURATION` 当前临时设为 `3 minutes`（180 秒）。
- 解锁时间 `unlockTime = endTime + FIXED_LOCKUP_DURATION`。
- 生产值为 `365 days`；上线前必须恢复。

## 本次临时改动清单

| 文件 | 位置 | 改动 |
| --- | --- | --- |
| `src/verse/libraries/MemeverseRegistrationLib.sol` | `FIXED_LOCKUP_DURATION` | 生产值 `365 days` 临时改为 `3 minutes`，并加了一行标注临时性质与还原要求的注释 |
| `src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol` | `DAY` 常量行 | 仅修改行尾注释，写明 1 天等于 180 秒等于 3 分钟、为测试值；常量值与逻辑未改 |
| `test/verse/registration/MemeverseRegistrationCenter.t.sol` | 4 处：`expectedRemoteParam.unlockTime`、`registrar.lastUnlockTime()` 断言、两处溢出测试的 `vm.warp` | 期望值/基点从 `365 days` 临时改为 `3 minutes`，每处上方加了 `Temporary test value: restore to 365 days before production.` 注释 |
| `test/verse/registration/MemeverseRegistrarAtLocal.t.sol` | 3 处：`expectedUnlockTime` | 期望值从 `365 days` 临时改为 `3 minutes`，每处上方加了同样的还原注释 |
| `docs/TEST-TIMING-MEMO.md` | 全文 | 新增本备忘录 |

## 上生产前必须完成

1. 将 `src/verse/libraries/MemeverseRegistrationLib.sol` 中 `FIXED_LOCKUP_DURATION` 从 `3 minutes` 改回 `365 days`，并删除标注临时性质的那行注释。
2. `src/verse/registration/MemeverseRegistrationCenterUpgradeable.sol` 的 `DAY` 常量：生产环境应将常量值改为生产日长（当前保留 `180` 秒测试值），并同步修改行尾注释。
3. 将 `test/verse/registration/MemeverseRegistrationCenter.t.sol` 中 4 处 `3 minutes` 改回 `365 days`，`test/verse/registration/MemeverseRegistrarAtLocal.t.sol` 中 3 处 `3 minutes` 改回 `365 days`，并删除对应的 `Temporary test value: restore to 365 days before production.` 注释。
4. 删除本备忘录，或保留为历史记录但不作为现行配置说明。
5. 检查 `git diff`，确认不再包含上述任何临时改动。

## 已知影响

- 上述两个测试文件的断言已从 `365 days` 同步到临时值 `3 minutes`，因此在当前临时配置下定向测试通过；生产还原时必须按第 3 步一并改回，否则测试会失败。
