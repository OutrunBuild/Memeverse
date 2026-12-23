# Forge Build and Worktree Rules

Read before any `forge` invocation or work under `.worktrees/*`.

## Worktree Dependency Rule

- In `.worktrees/*`, never run `git submodule update`, `forge install`, or dependency repair to fix missing `lib/` dependencies.
- Before any `forge build`, `forge test`, or `gate.sh` in `.worktrees/*`, run `bash script/harness/prepare-worktree-libs.sh`.
- If `prepare-worktree-libs.sh` fails, report the environment blocker; do not clone, repair, delete, or overwrite submodules from the worktree.
- If a task intentionally modifies `.gitmodules` or `lib/**`, stop and get explicit human direction first.

## Forge Build Rules

- `via_ir = true`; a full rebuild takes 12–15 minutes. Do not pass `--force` unless compiler settings changed, `lib/` versions changed, build output is suspect (ABI mismatch / unexplained failures), running CI/pre-release clean build, or after `forge clean`.
- Always route every compile-capable or list `forge` invocation through `bash script/harness/forge-serialize.sh <forge args...>` (e.g. `build`, `test`, `test --list`); never run `forge build`/`forge compile` directly (concurrent compiles corrupt the incremental cache). `fmt`, `config`, and `lint` pass through without a lock.
- Snapshot batching, fingerprint caching, and build-info freshness internals live in `script/harness/forge-batch.py` and `docs/adr/0007-snapshot-batched-forge-builds.md`.
- Queued builds can wait several minutes silently: inform the user before invoking the wrapper, prefer running long builds in the background, and treat `forge-serialize:` / `waiting` progress lines as normal queueing (not hangs or errors).

## Post-Build forge-lint Baseline Check

- For `build` / `compile`, `forge-serialize.sh` injects `--no-lint` and runs `script/harness/forge-lint-baseline.sh check` after a successful compile.
- Any finding beyond `.harness/forge-lint-baseline.json` fails the wrapped command (exit 1). Fix new findings; for unchanged accepted findings whose line shifted, run `bash script/harness/forge-lint-baseline.sh rehash --write` after review; a full re-snapshot requires `regen --accept-new`.
