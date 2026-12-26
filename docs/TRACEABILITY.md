# Memeverse Traceability

- Machine truth: `.harness/policy.json`
- Policy schema: `.harness/schemas/policy.schema.json`
- Session contract: `.harness/runtime/main-session-contract.md`
- Forge build and worktree rules: `.harness/runtime/forge-build-and-worktree.md`
- Editing conventions: `.harness/runtime/editing-conventions.md`
- Agent trees (role bodies synced by `script/harness/check-agent-role-sync.sh`):
  - Claude agents: `.claude/agents/*`
  - Codex agents: `.codex/agents/*`
  - ZCode agents: `.zcode/agents/*` (workspace-scoped, Git-tracked)
  - Antigravity agents: `.agents/agents/*` (workspace-scoped, Git-tracked)
- ZCode hooks: `~/.zcode/cli/config.json` (user-scope, machine-local, not Git-tracked)
- Antigravity hooks: `.agents/hooks.json` + `.agents/hooks/*` (workspace-scoped, Git-tracked)
- Enforcement entrypoint: `script/harness/gate.sh`
- CI gate entrypoint: `script/harness/ci-gate-entrypoint.sh`
- Spec anchor checker & baseline: `script/harness/check-spec-anchors.sh`, `script/harness/spec-anchors-baseline.json`
- ADR store, guide, template & checker: `docs/adr/**`, `docs/adr/README.md`, `docs/adr/template.md`, `script/harness/check-adr.sh`
- Code containment checker: `script/harness/check-code-containment.sh`
- Repository hygiene checker: `script/harness/check-repo-hygiene.sh`
- Agent role sync checker: `script/harness/check-agent-role-sync.sh`
- Scope-rule generator & generated rules: `script/harness/sync-agent-docs.sh` → `.claude/rules/solidity-contracts.md` (`src/AGENTS.md`), `.claude/rules/solidity-scripts.md` (`script/AGENTS.md`), `.claude/rules/solidity-tests.md` (`test/AGENTS.md`)
- Document layering & conflict model: `docs/ARCHITECTURE.md` §2
- Canonical-home index: `docs/spec/README.md` §2
- Implementation evidence: `docs/IMPLEMENTATION_EVIDENCE.md`
- Verification profiles & checkers: `docs/VERIFICATION.md`

Mixed `harness_control` + Solidity changed-file sets are legal. The gate reports phase fields for `harness_writer_roles`, `code_writer_roles`, and `code_review_roles`.

Gate signal semantics (`doc_round_required`, `requires_spec_authorization_evidence`, classification-precedes-dispatch) are defined in `.harness/runtime/main-session-contract.md` and `docs/VERIFICATION.md`; this file only registers control-file and artifact locations.
