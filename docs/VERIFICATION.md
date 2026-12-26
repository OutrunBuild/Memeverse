# Memeverse Verification

## Entrypoints & Profiles

- Enforcement entrypoint: `script/harness/gate.sh`
- Pre-edit routing: `bash script/harness/gate.sh --classify-only --planned-files <path>...`
- Post-edit verification: `bash script/harness/gate.sh --changed-files <path>...`
- Profiles: `npm run gate:fast` (default local verdict), `npm run gate:full` (release-like local gate), `npm run gate:ci` (CI gate), `bash script/harness/ci-gate-entrypoint.sh` (CI wrapper invoking `gate:ci -- --all` on every push, PR, and `workflow_dispatch`).

Use `full`, `ci`, release, or merge-equivalent verification only when requested or in that context. `full-subagent` is an orchestration profile (meaning an independent `verifier` is required), not a gate profile — the verifier runs the selected `fast`, `full`, or `ci` profile.

Completion or pass claims (including harness-only and docs-only changes) require fresh output from the exact matching gate profile.

## Output & Path Controls

- `--quiet`: suppresses successful `pass` / `no-op` / `classified` text stdout; failures and blocks still print errors.
- `--log-level error|warn|info|debug`: default `info`; `debug` includes the structured gate record in text mode.
- `--output text|json`: defaults to `json` for `--classify-only` and `text` for verify; `json` takes precedence over `--quiet`.
- `--planned-files` (with `--classify-only` only) conservatively classifies planned Solidity paths as semantic without diff evidence.
- `--changed-files` validates canonical repo-relative paths fail-closed (no leading `/`, `\`, `:`, ASCII control chars, or `.`/`..` segments). Solidity changes require diff evidence without leaving persistent files in the repo: prefer `GATE_DIFF_BASE=<git-ref>`, or pass an external `mktemp` patch via `CHANGE_CLASSIFIER_DIFF_FILE` and delete it afterward.

## Automated Checkers

| Check / Script | Runs in | Enforces / Emits |
|---|---|---|
| `script/harness/check-spec-anchors.sh` | every verify (incl. no-op) | Validates `File.sol::symbol` anchors in Product Truth docs (`spec_anchors_status`, `spec_anchor_broken`). Baseline v2 (`script/harness/spec-anchors-baseline.json`) updated via `--update-baseline` (additions require `--accept-new`); baseline growth in verify blocks with `spec_baseline_growth` unless `SPEC_BASELINE_GROWTH_APPROVED=1`. |
| `script/harness/check-adr.sh` | every verify (incl. no-op) | Validates Git-tracked `docs/adr/` filenames, H1, required sections, status, and symlink safety (`adr_status`, `adr_broken`). ADRs may cite code freely. `adr_required_missing` is warning-only. |
| `script/harness/check-code-containment.sh` | every verify (incl. no-op) | Enforces one-way open-source containment over `src/` and `script/` (`code_containment_status`, `code_containment_broken`): no `docs/` paths or ADR IDs in Solidity. |
| `script/harness/sync-agent-docs.sh --check` | verify | Verifies `.claude/rules/solidity-*.md` match nested `src/`/`script/`/`test/` `AGENTS.md`. |
| `script/harness/check-agent-role-sync.sh` | verify | Verifies identical role bodies (`## Role` onward) across `.claude/agents/`, `.codex/agents/`, `.zcode/agents/`, and `.agents/agents/`. |
| `script/harness/check-repo-hygiene.sh` | verify | Enforces English-only Solidity, no audit/superpowers refs, no `.sol:<line>` doc citations, upgradeable-`src/` test inheritance rules, and `.harness/runtime/*.md` registration (`repo-hygiene`). |
| `script/harness/test-forge-lint-baseline.sh` | verify | Fixture-tests `forge-lint-baseline.sh` (`rehash --write` for shifted accepted findings; `regen --accept-new` for full re-snapshot). |
| `slither` | `full`, `ci` | Runs when `change_class=prod-semantic`, `surface_sensitivity=sensitive`, and changed production Solidity includes `src/**/*.sol`. |

## Spec Ownership, Test Mapping, and Testing Gaps

- **`spec_ownership`** (`.harness/policy.json`): ordered first-match mapping from `solidity_prod` paths to Product Truth specs, emitted as deduplicated `required_spec_docs` (plus `doc_round_required=true` on `prod-semantic`). Unmatched production files fail closed with `spec_ownership_missing`; invalid policy config aborts with `spec_ownership_invalid`.
- **`test_mapping`** (`gate:fast`): explicit path matching (no import-graph expansion) selects `targeted_tests`. Gate builds a single `forge test --match-contract <regex>` when `forge test --list --match-contract` matches `forge test --list --match-path` exactly, falling back to per-file `--match-path` otherwise.
- **`testing_gaps`**: every changed existing production Solidity file or planned target path (deleted/renamed-away paths excluded) must match a `test_mapping` rule or appear in `testing_gaps`, otherwise gate blocks with `test_mapping_missing`. `testing_gaps` entries emit non-blocking medium residual-risk findings (`residual-risk` or `full-review` wording) without changing `orchestration_profile` or test selection.
