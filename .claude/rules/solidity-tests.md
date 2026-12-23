---
paths:
  - "test/**/*.sol"
---
# Solidity Tests (`test/`)

Applies to `test/**/*.sol`.

## Naming & Layout

- Mirror `src/` with `*.t.sol` files (`src/token/Memecoin.sol` → `test/token/Memecoin.t.sol`).
- Use consistent test prefixes: `test_Description`, `testFuzz_Description`, `test_RevertWhen_Condition`, `test_RevertIf_Condition`, `invariant_Description`.
- Expose internal contract state/functions via a harness under `test/mocks/` — never widen production visibility for testing.

## Invariants & Inheritance

- Invariant tests use a handler contract with `targetContract()` / `targetSelector()` (following existing suites such as `MemeverseLauncherAssetFlowInvariant`).
- See `docs/testing/mock-boundaries.md` for mock boundaries. Upgradeable `src/` contract inheritance restrictions (forbidding concrete upgradeable inheritance in `test/`, and confining abstract upgradeable harnesses to `test/mocks/`) are enforced by `script/harness/check-repo-hygiene.sh`.
