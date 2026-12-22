# Memeverse Traceability

- Machine truth: .harness/policy.json
- Session contract: .harness/runtime/main-session-contract.md
- Forge build and worktree rules: .harness/runtime/forge-build-and-worktree.md
- Editing conventions: .harness/runtime/editing-conventions.md
- New `.harness/runtime/` files must be registered in this list in the same change that creates them
- Policy schema: .harness/schemas/policy.schema.json
- Claude agents: .claude/agents/*
- Codex agents: .codex/agents/*
- ZCode agents: .zcode/agents/* (workspace-scoped, version-controlled)
- ZCode hooks: ~/.zcode/cli/config.json (user-scope, machine-local, NOT version-controlled)
- Enforcement entrypoint: script/harness/gate.sh
- Spec anchor checker (tag-free Product Truth anchor validation): script/harness/check-spec-anchors.sh
- Spec anchor policy configuration: .harness/policy.json `orchestration_rules.spec_anchors` (`product_truth_root_docs`, `external_allowlist`, `baseline`, `enabled`, `hard_block_on_broken`)
- Spec anchor baseline: script/harness/spec-anchors-baseline.json (`version: 2`, `unresolved_anchors` only)
- Spec baseline growth guard: script/harness/gate.sh verify (`spec_baseline_growth`, override `SPEC_BASELINE_GROWTH_APPROVED=1`)
- Product Truth truth model: normative by default, with no inline evidence labels; `File.sol::symbol` references are checked mechanically
- ADR checker: script/harness/check-adr.sh
- ADR policy configuration: .harness/policy.json `orchestration_rules.adr` (`dir`, `index`, `template`, `local_only`, `required_paths`, `enabled`, `hard_block_on_broken`)
- Code containment checker: script/harness/check-code-containment.sh
- Code containment policy configuration: .harness/policy.json `orchestration_rules.code_containment` (`path_patterns`, `forbidden_patterns`, `enabled`, `hard_block_on_broken`)
- Implementation evidence: docs/IMPLEMENTATION_EVIDENCE.md
- Document layering and conflict state-machine home: docs/ARCHITECTURE.md §2
- Canonical-home index: docs/spec/README.md §2
- Scope-rule generator: script/harness/sync-agent-docs.sh (regenerates `.claude/rules/solidity-*.md` from the nested `src/AGENTS.md`, `script/AGENTS.md`, `test/AGENTS.md`; `--check` verifies no drift)
- Generated scope rules: `.claude/rules/solidity-contracts.md` (from `src/AGENTS.md`), `.claude/rules/solidity-scripts.md` (from `script/AGENTS.md`), `.claude/rules/solidity-tests.md` (from `test/AGENTS.md`)
- CI gate entrypoint: script/harness/ci-gate-entrypoint.sh

## Local-only artifacts (gitignored, not version-controlled)

These paths are local-only and are not distributed with the repository; clean clones and CI do not contain them. When the ADR directory is absent, the ADR checker skips validation and the gate emits `adr_status=skipped` instead of enforcing ADR requirements.

- ADR index: docs/adr/README.md
- ADR template: docs/adr/template.md
- ADR records: docs/adr/*.md

Mixed `harness_control` + Solidity changed-file sets are legal. The gate reports phase fields for `harness_writer_roles`, `code_writer_roles`, and `code_review_roles`.

Gate signal semantics (`doc_round_required`, `requires_spec_authorization_evidence`, classification-precedes-dispatch) are defined in `.harness/runtime/main-session-contract.md` and `docs/VERIFICATION.md`; this file only registers control-file and artifact locations.
