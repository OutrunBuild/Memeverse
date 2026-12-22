# Implementation Evidence

This document defines the Implementation Evidence layer of the Memeverse truth model. It is not a second source of normative truth. The normative should-be source is Product Truth (`docs/spec/**` and the product root documents listed in [docs/ARCHITECTURE.md](ARCHITECTURE.md)); process and conflict rules are defined there and in ADR-0001 (`docs/adr/0001-truth-source-and-conformance-model.md`, local-only/gitignored, not distributed with the repository).

## What the layer contains

Implementation Evidence is the reproducible as-built record:

- **Source code**: Solidity contracts under `src/**` and non-harness scripts under `script/**`.
- **Tests**: Foundry tests under `test/**`, including unit, integration, invariant, fuzz, and differential tests.
- **Harness and CI evidence**: `script/harness/gate.sh` records, `script/harness/check-spec-anchors.sh --json` output, test, lint, and build results, CI workflow results, and coverage or Slither evidence where the profile requires it.
- **Deployment artifacts**: verified outputs produced by deployment scripts and the recorded environment facts associated with them.

Implementation Evidence answers "what is currently implemented and what did verification observe?" It does not answer "what must the product do?" That question belongs to Product Truth. If evidence conflicts with an approved Product Truth rule, the result is a conformance failure, resolved only through the two legal exits in ADR-0001 (`docs/adr/0001-truth-source-and-conformance-model.md`, local-only/gitignored).

## How documentation references code

Product Truth and harness documents reference implementation locations with plain `File.sol::<symbol>` or `*.t.sol::<test>` references, for example `src/swap/MemeverseSwapRouter.sol::swap` or `src/swap/MemeverseUniswapHookUpgradeable.sol::beginAccountSession`. These references are traceability links only. Documents do not attach inline evidence labels or proof status to prose claims; the code, tests, and verification results are the evidence.

`script/harness/check-spec-anchors.sh` validates references fail-closed: referenced files and symbols must resolve locally or through the referenced file's import closure; absolute paths, `..` traversal, unknown files, and unresolved symbols fail; external files are skipped only when matched by the policy allowlist; test and invariant symbols must be declared in the referenced `.t.sol`. The baseline schema version 2 records only pre-existing `unresolved_anchors` and is subject to the growth guard. The normative details are in ADR-0002 (`docs/adr/0002-normative-specs-and-implementation-evidence.md`, local-only/gitignored) and [docs/VERIFICATION.md](VERIFICATION.md).

ADRs are Decision-layer records stored locally under `docs/adr/`; the directory is gitignored and not pushed to the remote repository, so clean clones and CI do not contain it. They are not specifications and must not reference implementation code: ADR bodies cite documentation under `docs/` and other ADRs only. Code containment still applies in the opposite direction: source code must not reference ADR IDs or documentation paths.

## Machine evidence entrypoints

- `script/harness/check-spec-anchors.sh --json` — resolves documentation anchors against source and tests and emits machine-readable status. A pass means references resolve; it does not prove behavior.
- `script/harness/gate.sh --profile fast` — default local verification profile. It emits the structured verdict, including `spec_anchors_status`, `spec_ownership_missing`, `spec_anchor_broken`, `spec_baseline_growth`, `adr_status` (`pass`/`fail`/`skipped`), `adr_required`, and `adr_required_missing` (only when the local ADR store exists). ADRs are stored locally under `docs/adr/` (gitignored, not distributed); clean clones and CI skip ADR validation with `adr_status=skipped` and cannot machine-enforce ADR requirements. Pre-edit routing uses `--classify-only --planned-files`; changed-file verification uses `--changed-files` with diff evidence for Solidity. See [docs/VERIFICATION.md](VERIFICATION.md).
- `.harness/policy.json` — machine truth for `orchestration_rules.spec_ownership` (production Solidity path patterns mapped to the Product Truth documents required in the doc round), `orchestration_rules.spec_anchors` (checker script, baseline, external allowlist, and product truth root documents), `test_mapping` (production paths mapped to targeted change and evidence tests used by the fast gate), and `testing_gaps` (declared production paths without full targeted-rule coverage). A production Solidity file with no ownership rule fails with `spec_ownership_missing`; changed existing production Solidity files or planned target paths (including not-yet-created targets) must match at least one `test_mapping` rule path or be listed in `testing_gaps`, otherwise classification and verification block with `test_mapping_missing`; deleted or renamed-away old paths do not trigger `test_mapping_missing`, while planned-files mode still checks not-yet-created target paths. Shared production sources identified by the test-mapping audit are registered in each consuming rule's `paths`; declared partial-coverage gaps (such as foundational shared helpers) are recorded in `testing_gaps`; `testing_gaps` entries record declared gaps and emit residual-risk findings on change (`residual-risk` always, or `full-review` only with full-review-minimum wording for non-no-op changes; neither blocks or changes the orchestration profile).
- Additional test or formal-analysis runs, such as CI workflows or Halmos checks, provide further evidence but do not replace test and review judgment.

## Evidence boundaries and limits

- Anchor resolution proves only that a referenced file exists and that a symbol declaration resolves under the import rules. It does not prove that the referenced code satisfies the normative sentence, preserves invariants, or behaves correctly on edge cases.
- Semantic correctness requires tests, `spec-reviewer` review of normative changes, and code review of implementation changes. Gate verdicts are checkable enforcement, not complete semantic proof.
- Gate and CI results are point-in-time evidence tied to the changed-file set, profile, and diff evidence used. Claiming completion requires a fresh verdict for the selected profile.
- Deployment artifacts capture environment-specific facts. They do not become normative requirements; environment values belong to operational artifacts, not Product Truth prose.
- Implementation Evidence never overrides Product Truth. When evidence exposes a mismatch, stop and route through the conformance process in ADR-0001 (`docs/adr/0001-truth-source-and-conformance-model.md`, local-only/gitignored).

## Recorded environment constraints

- Mainnet fork suites read the endpoint from foundry.toml (`eth_mainnet = "${ETHEREUM_MAINNET_RPC}"`) and skip unless `ETH_MAINNET_RPC` is non-empty (`test/swap/fork/MemeverseSwapForkBase.sol::_setUpBase`). A reproducible fork run sets both variables to the same archive endpoint. On 2026-12-19 a local run with both set to the public archive endpoint `https://gateway.tenderly.co/public/mainnet` passed: `test/referral/fork/ReferralSwapFork.t.sol` 9 passed / 0 failed, and the eight `test/swap/fork/*.t.sol` suites 36 passed / 0 failed.
- The repository's gitignored .env `ETHEREUM_MAINNET_RPC` points at an Alchemy app whose ETH_MAINNET network is not enabled; that endpoint answers HTTP 403 and cannot serve a fork until the network is enabled or the endpoint is replaced.

## Related documents

- [docs/ARCHITECTURE.md](ARCHITECTURE.md)
- [docs/VERIFICATION.md](VERIFICATION.md)
- `docs/adr/README.md` (local-only, gitignored; not distributed with the repository)
- [docs/TRACEABILITY.md](TRACEABILITY.md)
- [docs/GLOSSARY.md](GLOSSARY.md)
