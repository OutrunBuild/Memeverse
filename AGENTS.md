# AGENTS Contract

Memeverse is a pre-deployment Foundry (Solidity) protocol suite — memecoin launcher, Uniswap v4 hook swap, governance, yield vaults, and LayerZero omnichain components — whose repository work is routed through a policy/gate harness (`script/harness/gate.sh` + `.harness/policy.json`). Goal: route repository work through the harness without violating policy, review, or verification rules.

## Session Entry

- AGENTS.md is the session entry for Memeverse.
- Load only the files needed for the current task. Control-file read order is fixed:
  1. AGENTS.md
  2. .harness/policy.json
  3. .harness/runtime/main-session-contract.md
  4. docs/TRACEABILITY.md when you need control-file or artifact locations
  5. docs/VERIFICATION.md when you need verification profile or verdict rules
  6. script/harness/gate.sh when you need enforcement details or emitted evidence
- Linked rule files below are read on trigger, not always:
  - `.harness/runtime/forge-build-and-worktree.md` — before any `forge` invocation and before any work under `.worktrees/*`
  - `.harness/runtime/editing-conventions.md` — before editing any `.sol` (all scopes), writing tests or mocks, editing `docs/`, or editing a nested `src/AGENTS.md` / `script/AGENTS.md` / `test/AGENTS.md` (their regeneration rule lives there)
  - Nested `src/AGENTS.md`, `script/AGENTS.md`, `test/AGENTS.md` — before editing a `.sol` file in that scope; read only that scope's rule file (the generated `.claude/rules/<scope>.md` is equivalent). ZCode and Codex launched from the repository root do **not** auto-load these; for those tools reading them is a mandatory manual step. Tools that auto-load (DSH/Claude Code/Pi via `.claude/rules/solidity-*.md`) need no manual step.

## Truth Precedence

Route by question domain rather than a linear ranking:

- Task intent and requested scope → explicit human instruction; human instruction does not override safety, filesystem, policy, gate, or verification constraints.
- Workflow / routing / verification / blocking → `.harness/policy.json` (the machine truth for classification, review routing, verification profiles, and hard blocks) → `script/harness/gate.sh` results → `AGENTS.md` and `.harness/runtime/main-session-contract.md`.
- Product should-be → the Product Truth layer defined in `docs/ARCHITECTURE.md §2` (`docs/spec/**` plus the product root docs listed there).
- Actual current behavior → the current revision's code, tests, gate evidence, and deployment artifacts (Implementation Evidence).

Do not override policy or gate evidence with natural-language guesses.
Product Truth specifications are normative by default; there are no inline evidence labels, and `File.sol::symbol` references in those documents are mechanically validated by `script/harness/check-spec-anchors.sh`. A semantic mismatch between spec and implementation is a conformance failure; there is no automatic spec-wins or src-wins rule. The main session / `spec-reviewer` / review discover it in the dispatch and acceptance chain, fail closed (stop current work) and record the conformance failure in the authorization-evidence / doc-round record; then resolve only through the two legal exits in `docs/ARCHITECTURE.md §2`. The gate automatically blocks only its machine-checkable subset (unexempted `missing` anchors, `spec_ownership_missing`, `spec_baseline_growth`, `adr_required_missing` (only when the local ADR store exists), `adr_broken`, `code_containment_broken`, etc.). Resolved anchors are citable as current facts; `stale` is a baseline exemption and `missing` is an unexempted violation that fails gate verification.
The Product Truth layer is defined in `docs/ARCHITECTURE.md §2` (`docs/spec/**` plus the product root docs listed there); other repository docs are context only unless referenced by the rules above, the canonical-home index in `docs/spec/README.md §2`, policy, or gate evidence. `docs/TRACEABILITY.md` lists control files and artifact locations.

## Architecture Decision Records (ADR)

- ADR store is local-only: `docs/adr/` is ignored by Git, is not committed or pushed to the remote repository, and is absent from clean clones and CI. Write an ADR under `docs/adr/` using `docs/adr/template.md` and add an index row in `docs/adr/README.md` when a change makes or alters an architectural decision: the truth model or conformance rules, the spec/implementation-evidence boundary, harness enforcement such as gate or checker semantics, storage or upgrade topology, trust boundaries, external integration contracts, or the public open-source API surface. Local implementation details, wording fixes, and reversible refactors do not need an ADR.
- ADRs are Decision-layer records, not Product Truth specifications. ADR bodies may reference documentation under `docs/` and other ADRs; numbered ADR files must not reference implementation code: no source, script, or test filenames, relative source/test/script paths, or code anchors. The ADR checker enforces this with `code_reference` violations (exit 1); supersession and related links live in frontmatter and the README index.
- ADR identifiers are contiguous four-digit numbers from `0001`; filenames follow `NNNN-kebab-case.md`. Accepted decisions are never rewritten to reverse a decision: create a new ADR that supersedes the old one and keep `supersedes`/`superseded_by` links and the index symmetric. Allowed statuses are `proposed`, `accepted`, `rejected`, `superseded`, and `deprecated`; required sections are `Context`, `Decision`, and `Consequences`.
- `process-implementer` writes ADR, index, and template changes; `spec-reviewer` reviews them together with the product-doc round before any code writer. When a decision changes behavior, the affected Product Truth specifications are revised in the same changeset; the ADR records the decision and does not replace the normative specification.
- Harness behavior: with `orchestration_rules.adr.local_only: true`, when the local ADR directory is absent the ADR checker exits 0 and reports `skipped: true` in JSON, and the gate emits `adr_status=skipped`; when the local store exists the checker validates filenames, numbering, frontmatter, H1/title, required sections, supersession symmetry, the README index, and code references (`code_reference`). The gate computes `adr_required` (any changed file matches an `orchestration_rules.adr.required_paths` regex) and `adr_changed` (any changed file matches an ADR filename under `adr.dir`), emits both in classify-only and verify records, and blocks with `adr_required_missing` only when the local ADR store exists. Clean clones/CI without local ADRs skip ADR requirements and cannot machine-enforce them. Every verify runs the ADR checker when enabled and emits `adr_status` (`pass`/`fail`/`skipped`) with `adr_broken` findings on failure.

## Open-Source Code Containment (Hard Rule)

- Solidity source is open source and read on block explorers by external integrators who cannot open internal documents. Never reference ADR files or ADR IDs (`ADR-0001`, etc.) or any `docs/` path in Solidity comments, NatSpec, inline comments, error or revert strings, names, or tests. Comments must be self-contained: state behavior, invariants, or rationale in domain terms.
- `script/harness/check-code-containment.sh` enforces this over `orchestration_rules.code_containment.path_patterns` using its `forbidden_patterns`; every verify (including no-op) emits `code_containment_status` (`pass`/`fail`) and `code_containment_broken` findings. Product Truth documents may reference Solidity paths and symbols for traceability; ADR bodies must not reference implementation code and may only cite documentation under `docs/` and other ADRs. The restriction runs from open-source code to internal documentation (code must never reference ADR IDs, ADR files, or `docs/` paths), while ADR prose stays at the decision level.

## Code-Length Prechecks (Hard Rule)

- Never add an `address.code.length` / `extcodesize` presence precheck whose only effect is renaming, moving, or converting an already fail-closed empty-return, ABI-decode, or `extcodesize` revert into a named error or earlier revert. This applies to all addresses — including user-supplied or interface-discovered addresses, configured dependencies, and addresses validated before use in initializers, constructors, admin setters, upgrade gates, router/facet checks, and deployment-script readiness checks. A code-length check only proves that *some* contract exists at the address — any deployed contract passes it — so it cannot validate that the address is the intended contract, implements the expected interface, or has correct state. Address correctness is a manual/off-chain responsibility (deployment config, multisig review, real interface/state probes).
- Allowed only when (a) presence or absence changes a real control-flow branch (artifact reuse vs deploy, salt-consumed/idempotency/logging state detection), (b) it prevents a proven silent success the next operation would not catch (e.g. clone/delegatecall to a codeless implementation, ERC-20 empty-return semantics), or (c) it is a semantic presence gate where code presence itself is the enforced property (e.g. entrypoints restricted to deployed contract accounts, distinct from validating that an address is the intended dependency). Every allowed check requires explicit proof scoped to its category: for (a), a trace or regression test showing that observable control-flow or outcome differs when the check is removed; for (b), a trace or regression test showing that removal permits a silent success the next operation would not catch (that is, the next operation does not already fail closed); for (c), a specification or test showing that code presence itself is the enforced property and that removal admits a disallowed caller or transaction. Without applicable proof, omit the check; when in doubt, omit it.
- A narrowly allowed check may keep only the minimal revert/error and test justified by the proven behavior; no documentation entry exists solely to name a code-length check. Label-only checks must not be introduced, and dedicated custom errors, interface declarations, tests, and documentation entries must not be added solely to label a code-length check. Existing label-only/rename prechecks and their dedicated errors, interfaces, tests, and documentation entries are removed when touching that code and are not reintroduced; affected specification text is revised through the normal spec-revision process in the same changeset.
- Full rule and exceptions: `.harness/runtime/editing-conventions.md` (`Code-Length Prechecks`).

## Main-Session Rules

- main-orchestrator stays in the primary session and is never a project agent file.
- Derive `change_class`, `surface_sensitivity`, `orchestration_profile`, `harness_writer_roles`, `code_writer_roles`, and `code_review_roles` from policy/gate evidence before delegating.
- Low-risk small-change exception: the main session may directly make and self-review a change it judges low-risk — one that alters no runtime behavior, spec truth, policy/product semantics, fund flow, permissions, invariants, or reentrancy surface (e.g. view/pure functions, getters, constants, error-message text, NatSpec, comments, wording, typos, formatting) — without dispatching writer or reviewer agents, even if gate classifies it `prod-semantic` / `full-review` / `delegated`. Hard-excluded (still dispatch per gate profile): any change that does alter any of those concerns — including semantic or behavioral edits to contracts, `policy.json`, `gate.sh`, `.harness/runtime`, `docs/spec`, or `AGENTS.md`. The exception exempts only writer/reviewer dispatch, never gate verification, doc-round judgment, or the authorization-evidence protocol.
- Current local task completion defaults to `gate:fast`. Use `full`, `ci`, release, or merge-equivalent verification only when explicitly requested or running in that context.
- Current Solidity contracts are pre-deployment development artifacts unless a human explicitly says deployed compatibility must be preserved.
- Review roles remain reviewer-only; do not place verifier inside review roles.
- Project agent files (all agent trees listed in docs/TRACEABILITY.md) are execution files. They do not define policy or verdict rules.
- Agent role-body contract text (from the `## Role` section onward) is replicated across every agent tree listed in docs/TRACEABILITY.md (currently three: `.claude/agents/`, `.codex/agents/`, `.zcode/agents/`); each tree is that tool's agent-definition directory (Claude Code, Codex, ZCode). Any role-body revision or new role file must land in all trees' same-named files within the same change; never scope a role-body fix or addition to a single tree.
- Do not create a parallel control plane outside policy, gate, and project agent files.
- Deleting untracked files from the current git working tree requires explicit human confirmation.

## Uncommitted Changes

- Do not overwrite, delete, or revert uncommitted changes you did not create. If a required edit overlaps them, stop and report it.
- Parallel-change ownership: when you notice a suspicious or out-of-scope change mid-task, do not assume it was made by a subagent you dispatched. First check whether a parallel session or another workflow is also editing the same file (compare file mtime, git status/diff, the active state of other agents and sessions, and review/batch documents). When ownership is uncertain, treat the change as someone else's uncommitted work: do not revert, restore, or rewrite it — stop and report. Before reverting any suspicious or out-of-scope change, confirm more than once that it is not a parallel-session change.

## Context Scope

- Use the minimum repository context needed to classify, route, edit, review, and verify the task.
- Do not read Solidity code for harness/docs-only work unless a policy rule or requested change depends on Solidity surface classification.
- Do not read `script/harness/gate.sh` when policy, runtime, or verification docs already answer the routing question.
- If tool output is empty, partial, or suspicious, retry once with a different command before treating it as evidence.

## Audit and Review Reference Containment

- `docs/audits/**`, `docs/review/**`, external audit/review reports are fix-input only. Never write finding IDs (`F-007`/`L-001`/`M-03`/review numbers) or doc references into code or non-audit docs.
- Prohibited sinks: Solidity comments/NatSpec, error/revert strings, names (contract/function/variable/event/error), test names/descriptions, scripts, and all non-audit docs (spec/README/ARCHITECTURE/GLOSSARY/TRACEABILITY etc.).
- Fixes self-contained: state behavior/invariant/rationale, not provenance (`fix for F-007` / `per review comment 12` etc.). Traceability stays in audit docs or the driving task doc; inline refs only if human explicitly requests.

## Product Documentation Reference Containment

- Product docs (`docs/**` except `docs/audits/**` and `docs/review/**`) are internal. Never reference them from code — Solidity comments, NatSpec, error strings, inline comments.
- Comments must be self-contained: state behavior, invariant, or rationale in domain terms, no `see docs/...` / `per docs/...`.
- Applies to `src/**/*.sol` and `script/**/*.sol`; product docs may cross-reference each other.
- `docs/superpowers/**`, where present, holds superpowers-workflow design drafts and plan artifacts. It is never product truth: untracked by Git (gitignored where configured), unmaintained, and may be stale or deleted at any time. Product docs must not reference it — no `docs/superpowers/**` path citations from product docs (`docs/**` except `docs/prompts/**`, `docs/audits/**`, `docs/review/**`) or `README.md`. Harness-control files may name it only to exclude it from a truth scope.

## Harness Dispatch Procedure

When `.harness/policy.json` exists and the task modifies repository files:

1. **Classify before editing.** After the planned-file set is known and before the first edit, run `bash script/harness/gate.sh --classify-only --planned-files <path> [<path> ...]` with exact existing paths and intended-created paths. If the planned-file set is not knowable yet, inspect only enough context to identify candidate paths, then classify before editing. `--planned-files` is pre-edit routing only: it needs no diff evidence and conservatively classifies planned Solidity files as semantic. `--changed-files` is only for real changed-file verification after edits or in CI. Do not use stale mental classification.
2. **Surface completeness.** Every file that will be modified or created must match a surface pattern in policy.json. Unknown paths are blocked until policy is updated.
3. **Follow the emitted flow.** Use the `orchestration_profile`, writer roles, review roles, verifier requirement, and blockers emitted by policy and gate evidence. Detailed flow rules — prod-semantic sequence, product-doc round, spec-reviewer hook, authorization-evidence protocol, direct-review risk record, README attestation, retry routing — live in `.harness/runtime/main-session-contract.md`.

## Verification Contract

- gate.sh is the enforcement entrypoint.
- Completion, readiness, or pass claims require fresh output from the selected matching gate profile.
- For pre-edit routing, invoke `gate.sh --classify-only` with the exact planned-file set via `--planned-files`.
- For local current-work verification, invoke `gate.sh` with the exact changed-file set via `--changed-files`. If any Solidity file is involved, also provide diff evidence via `CHANGE_CLASSIFIER_DIFF_FILE` or `GATE_DIFF_BASE`.
- `fix:` changes that add or modify regression tests must attach a base-regression sensitivity record: run `bash script/harness/prove-regression-sensitivity.sh --base <ref>` and pass `PROVE_RED_RECORD=<path>` to `gate.sh`. `confirmed` is required; `not-a-regression` and `inconclusive` are not evidence. The record is keyed by `(base, inputs_sha256)`; any later edit to `src/`, `test/`, `script/`, `foundry.toml`, or `remappings.txt` makes it stale and gate rejects it. A missing record on a Solidity test change is a gate warning, not a hard block — the delivery rule still expects the record. The record proves only sensitivity; the reviewer's `Regression Test Oracle Review` checks expectation correctness.
- `forge-lint` baseline drift caused by unchanged accepted findings must use `bash script/harness/forge-lint-baseline.sh rehash --write` after review; full re-snapshot requires explicit `regen --accept-new`.
- See docs/VERIFICATION.md for profile meanings and command entrypoints.

## When Not To Trigger Harness

- User asks a question without requesting code changes
- User requests exploration only
- Task is purely conversational

## Completion Loop

Before final response, check:

- the intended planned-file set is known, or the task is reported blocked
- all requested files or items are handled, or marked blocked
- every edited path was classified pre-edit, matches `.harness/policy.json`, and no edited path is outside the classified surface
- writer, reviewer, and verifier routing followed policy and gate evidence
- validation command and result are fresh
- no edited code or doc introduces audit/review finding IDs or document references (containment rules above)
- no edited code introduces product-doc references (`docs/**` in `src/**/*.sol`/`script/**/*.sol` comments or strings) or ADR IDs/filenames in open-source Solidity
- final answer reports only completed work, validation, and blockers

## Escalation Boundaries

Escalate instead of deciding locally when a change would alter product semantics, fund flow, permission semantics, security assumptions, upgrade behavior, or acceptance thresholds for residual risk.
