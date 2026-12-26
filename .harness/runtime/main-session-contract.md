# Main Session Contract

Read order and Truth Precedence live in `AGENTS.md` and `docs/ARCHITECTURE.md §2` (this file defines orchestration flow details only).

## Sequencing and Product-Doc Round

- Every repository edit runs `gate.sh --classify-only --planned-files <path>...` before editing, and dispatches from emitted `change_class`, `surface_sensitivity`, `orchestration_profile`, `harness_writer_roles`, `code_writer_roles`, and `code_review_roles`.
- For `prod-semantic` changes, `gate.sh` emits `doc_round_required=true` and assigns `process-implementer` to `harness_writer_roles`. When `doc_round_required=true`, run the product-doc round BEFORE any code writer:
  1. Treat `required_spec_docs` as a mandatory checklist and record an explicit verdict (`update` or `no-update` + reason) for every listed file — silent omission is forbidden.
  2. Grep the remaining doc-round scope (`docs/spec/**` and root docs `GLOSSARY`, `ARCHITECTURE`, `implementation-map`, `operations`, `SECURITY_AND_APPROVALS`, `TRACEABILITY`, `VERIFICATION`; `docs/review/` and scratch drafts are excluded) and record per-item verdicts.
  3. If the change meets the 3-question ADR test in `docs/adr/README.md`, have `process-implementer` write an ADR under `docs/adr/` from `docs/adr/template.md` (`adr_required_missing` is warning-only).
  4. If a semantic spec/implementation conflict is found, fail closed: record the conformance failure in the authorization-evidence / doc-round record and resolve only via the two legal exits in `docs/ARCHITECTURE.md §2.3`.
- When spec/doc revisions are needed, finish the doc round via `process-implementer` and dispatch `spec-reviewer` immediately after, before any code writer (`spec-reviewer` is a main-session hook, not a `gate.sh` output field).
- Dispatch any other required harness-control writers after spec review and before code writers; run code reviewers after the owning code writer; finish with the matching `gate.sh` profile.
- If Solidity surface or risk is unclear, inspect related contracts, inheritance, tests, and mapped specs directly before classifying (no separate explorer agent).

## Spec Authorization Evidence (`requires_spec_authorization_evidence=true`)

`requires_spec_authorization_evidence=true` is a path-based signal, not proof of authorization. Before editing selected spec files, record:
1. the authorization source (direct human task or human-approved plan);
2. the selected spec files; and
3. the exact approved behavior covered by that source for those files.

A direct human task or approved plan is sufficient when selected specs only record already-approved behavior without adding product semantics, permissions, invariants, or acceptance criteria (no pre-listed filename set required; do not re-ask the same human approval).

Pause only when no authorization source exists, the source does not cover the exact behavior to record, or the doc change expands scope or adds new product semantics, permissions, invariants, or acceptance criteria. Do not bypass `process-implementer`, `spec-reviewer`, or this protocol.

## Delegation Boundary and Profiles

- Main session may directly edit files only for `direct` and `direct-review`; never author `delegated`, `full-review`, or `full-subagent` changes except to integrate approved subagent output; never dispatch writer/reviewer agents for `direct`.
- **Low-risk small-change exception**: see `AGENTS.md` (exempts writer/reviewer dispatch only, never gate verification, doc-round judgment, or authorization-evidence).
- **Risk Analysis Record / Editorial Attestation**:
  - Production Solidity semantic changes without structural escalation require a main-session Risk Analysis Record to use `direct-review` (otherwise `full-review`).
  - `README.md` editorial-only direct changes require a Doc Editorial Attestation (otherwise `delegated`).
- `direct-review` review roles come from `orchestration_review_roles`, not `full_review_matrix`.
- Route multi-surface changes to each surface's configured writer; stop as blocked only on a policy/gate hard block.
- Delegate only to project agents in the active tool's tree (`.claude/agents/`, `.codex/agents/`, `.zcode/agents/`, `.agents/agents/`; Claude Code, Codex, and Antigravity execute the harness delegation flow).

## Diff Evidence and Scratch Artifacts

- Post-edit verification invokes `gate.sh --changed-files <path>...`. When Solidity files change, supply diff evidence without leaving persistent files in the repo:
  - Prefer `GATE_DIFF_BASE=<git-ref>` when a stable base ref exists.
  - If a patch file is needed, create it via `mktemp` outside the repo, pass it in `CHANGE_CLASSIFIER_DIFF_FILE`, and remove it after `gate.sh` exits.
- Ignored/local scratch artifacts are outside repository readiness: never pass them to `gate.sh --changed-files` for a repo verdict. Verify them separately, or move them into a policy-classified tracked path before claiming repository readiness.
- Missing required verification evidence keeps the verdict `blocked`/`fail` — never project `pass`.

## Reviewer Dispatch — Diff Handoff

- **Multi-file or large diff**: run `script/harness/review-package.sh BASE` and pass the printed path so the diff stays out of main-session context.
- **`refinement-reviewer`**: write exact byte-sorted canonical `changed_files` to a temp file and build the package with `script/harness/review-package.sh BASE [HEAD] [OUTFILE] --files <paths...>` (`--files` mandatory). Retain the changed-files file for response validation.
- **Single-file small diff already read by main session**: may pass the snippet inline.
- **`REVIEW_BASE`**: capture `REVIEW_BASE=$(git rev-parse HEAD)` immediately before dispatching the implementer; it must stay a `HEAD` ancestor. Never pass `HEAD~1` to `review-package.sh` (silently truncates multi-commit tasks).
- Never paste accumulated prior-round summaries into later dispatches — pass only the diff path and current findings list.

## Handling Refinement Reviewer Output

- Require the package's `## Scope Manifest` to exactly match `changed_files` before dispatching `refinement-reviewer`.
- Before reading or routing any `refinement-reviewer` JSON, run `bash script/harness/validate-refinement-review.sh RESPONSE_JSON REVIEW_PACKAGE CHANGED_FILES_FILE`. Nonzero exit is `blocked`: repair inputs and re-dispatch before consuming the response.
- Triage `handoffs` first: dispatch `security-reviewer` for `security` handoffs and `logic-reviewer` for `correctness` handoffs. Never route a writer from a handoff, and do not process `findings` until all handoffs are triaged.
- Route only proven actionable `findings` to the owning writer; every fix requires a new `refinement-reviewer` review.
- `candidate` items never route a writer and are valid final output — record `hypothesis` and `required_evidence`; re-dispatch only if the caller supplies that evidence.
- Verdicts: `pass` = empty report arrays + complete `reviewed_files`; `action-required` = ≥1 report item + complete `reviewed_files`; `blocked` = empty report arrays + completed subset in `reviewed_files` + reason/unreviewed paths in `summary`.

## Handling Reviewer Cross-Check and FP-Check

- **`needs_cross_check: true`**: reviewer cannot verify a finding from the diff alone (depends on unchanged files/other tasks). Never silently drop it — main session adjudicates using cross-file context, either routing a real gap to the writer + re-review or closing it.
- **`needs_fp_check: true` (`security-reviewer`)**: suspected exploitable vulnerability whose full call path was not traced. Route to the `fp-check` skill before acting on it.

## Retry Routing

- `solidity_prod` / `solidity_test` or code review feedback → `solidity-implementer`
- `harness_control` or spec/doc review feedback → `process-implementer`
- Multiple findings for the same writer → one re-dispatch with the full findings list.
- Multiple findings across different writer surfaces → route each surface's findings to its own writer.
