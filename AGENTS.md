# AGENTS Contract

Memeverse is a pre-deployment Foundry (Solidity) protocol suite — memecoin launcher, Uniswap v4 hook swap, governance, yield vaults, and LayerZero omnichain components — routed through `.harness/policy.json` and `script/harness/gate.sh`.

## Session Entry

Load only what the task needs, in order:
1. `AGENTS.md`
2. `.harness/policy.json`
3. `.harness/runtime/main-session-contract.md`
4. `docs/TRACEABILITY.md` (control-file/artifact locations)
5. `docs/VERIFICATION.md` (verification profiles/verdicts)
6. `script/harness/gate.sh` (only when policy/runtime/verification docs do not answer the question)

Read on trigger:
- `.harness/runtime/forge-build-and-worktree.md` — before any `forge` invocation or `.worktrees/*` work.
- `.harness/runtime/editing-conventions.md` — before editing `.sol` (incl. Code-Length Prechecks), tests/mocks, `docs/`, or nested `src/AGENTS.md` / `script/AGENTS.md` / `test/AGENTS.md`.
- Nested `src/AGENTS.md`, `script/AGENTS.md`, `test/AGENTS.md` — before editing `.sol` in that scope (equivalent to generated `.claude/rules/solidity-*.md`; read manually in ZCode/Codex/Antigravity).

## Truth Precedence

Route by domain (`docs/ARCHITECTURE.md §2`):
- **Task intent/scope**: explicit human instruction (never overrides safety, filesystem, policy, gate, or verification rules).
- **Workflow/routing/blocking**: `.harness/policy.json` → `gate.sh` results → `AGENTS.md` + `.harness/runtime/main-session-contract.md`. Never guess over policy/gate evidence.
- **Product should-be**: Product Truth (`docs/ARCHITECTURE.md §2`: `docs/spec/**` + listed root docs); normative, `File.sol::symbol` anchors validated by `check-spec-anchors.sh`.
- **Actual behavior**: code, tests, gate evidence, deployment artifacts (Implementation Evidence).

A spec/implementation semantic mismatch is a conformance failure (no automatic spec-wins/src-wins). Fail closed, record it in authorization-evidence/doc-round, and resolve only via `docs/ARCHITECTURE.md §2.3`.

## ADRs & Containment

- **ADRs**: Git-tracked in `docs/adr/` (`local_only: false`); write only when `docs/adr/README.md`'s 3-question test passes (`check-adr.sh`; `adr_required_missing` is advisory).
- **Self-contained code comments**: Solidity (`src/`, `script/`, `test/`) is open source — state behavior, invariants, and rationale in domain terms only; never cite internal `docs/`, ADR IDs, or audit/review finding IDs in code, strings, names, or non-audit docs.
- **Mechanical enforcement**: `check-code-containment.sh` and `check-repo-hygiene.sh` enforce containment, English-only Solidity, line-number-free docs, upgradeable-`src/` test inheritance, and runtime-doc registration.

## Main-Session Rules

- `main-orchestrator` stays in the primary session and is never a project agent file.
- Derive `change_class`, `surface_sensitivity`, `orchestration_profile`, `harness_writer_roles`, `code_writer_roles`, and `code_review_roles` from `gate.sh --classify-only --planned-files` before delegating.
- **Low-risk small-change exception**: main session may directly edit and self-review changes altering no runtime behavior, spec truth, policy/product semantics, fund flow, permissions, invariants, or reentrancy surface (e.g. view/pure getters, constants, error text, NatSpec, comments, typos, formatting) without writer/reviewer dispatch. Hard-excluded: semantic/behavioral edits to contracts, `policy.json`, `gate.sh`, `.harness/runtime`, `docs/spec`, or `AGENTS.md`. Never exempts gate verification, doc-round judgment, or authorization-evidence.
- Default local verification is `gate:fast`; run `full`/`ci`/release only when requested or in that context.
- Contracts are pre-deployment artifacts unless a human explicitly requires deployed compatibility.
- Review roles are reviewer-only (never place `verifier` in review roles). Project agent files are execution files, not policy.
- **4-tree role sync**: role bodies (`## Role` onward) are replicated identically across `.claude/agents/`, `.codex/agents/`, `.zcode/agents/`, and `.agents/agents/` in the same change (`check-agent-role-sync.sh`).
- No parallel control plane outside policy, gate, and project agent files.
- Deleting untracked working-tree files requires explicit human confirmation.

## Uncommitted Changes

- Never overwrite, delete, or revert uncommitted changes you did not create; if edits overlap, stop and report.
- **Parallel-change ownership**: if an unexpected/out-of-scope change appears mid-task, check mtime, `git status`/`diff`, and parallel sessions before assuming subagent authorship. When ownership is uncertain, stop and report — never revert without confirming it is not parallel-session work.

## Harness Dispatch Procedure

Trigger whenever `.harness/policy.json` exists and repository files change (skip for read-only questions/exploration).

1. **Classify pre-edit**: `bash script/harness/gate.sh --classify-only --planned-files <path>...` with exact existing and intended-created paths (`--changed-files` is post-edit only).
2. **Surface completeness**: every touched path must match `.harness/policy.json`; unknown paths block until policy is updated.
3. **Follow emitted flow**: route writers, reviewers, doc-round, `spec-reviewer`, authorization-evidence, risk/attestation records, and retries per `.harness/runtime/main-session-contract.md`.

## Verification Contract

- `script/harness/gate.sh` is the enforcement entrypoint; pass/completion claims require fresh output from the matching profile (`docs/VERIFICATION.md`).
- Post-edit verify uses `--changed-files <path>...`; Solidity edits require diff evidence via `GATE_DIFF_BASE` or `CHANGE_CLASSIFIER_DIFF_FILE`.
- `fix:` changes adding/modifying regression tests should attach a `confirmed` sensitivity record (`bash script/harness/prove-regression-sensitivity.sh --base <ref>` → `PROVE_RED_RECORD=<path>`; stale records are rejected; missing record warns).
- Shifted accepted `forge-lint` findings use `bash script/harness/forge-lint-baseline.sh rehash --write` after review; full re-snapshot requires `regen --accept-new`.
- Keep context minimal (skip Solidity for harness/docs-only tasks; retry once on empty/partial tool output). Before finishing, confirm all edited paths stayed in classified surfaces, routing matched gate evidence, validation is fresh, and report only completed work, validation, and blockers.

## Escalation Boundaries

Escalate instead of deciding locally when a change alters product semantics, fund flow, permission semantics, security assumptions, upgrade behavior, or residual-risk acceptance thresholds.
