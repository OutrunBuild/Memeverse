# Editing Conventions

Read before editing any `.sol` file (all scopes), writing tests/mocks, editing `docs/`, or editing nested `src/AGENTS.md` / `script/AGENTS.md` / `test/AGENTS.md`.

## Beginner-Readable Code

- Optimize for top-to-bottom readability with plain domain names; explain unavoidable protocol jargon on first use.
- Add concise implementation comments for non-obvious invariants, business logic, or cross-step reasoning (NatSpec alone is not enough).
- Extract a helper only when it clearly improves readability, naming, reuse, or testability; inline trivial single-use logic.
- Nested `src/AGENTS.md`, `script/AGENTS.md`, and `test/AGENTS.md` are the single source of truth for per-scope Solidity rules. After editing any of them, regenerate `.claude/rules/solidity-*.md` via `bash script/harness/sync-agent-docs.sh`.

## Code-Length Prechecks

- `code.length` / `extcodesize` proves only that *some* code exists — never the intended contract, interface, or state.
- Do not add a presence check that merely renames a fail-closed empty-return / ABI-decode revert into an earlier/nicer error; let the first call needing return data fail on its own.
- Allowed only when: (a) presence changes control flow (reuse vs deploy, salt-consumed detection); (b) it blocks a proven silent success the next call would miss (clone/delegatecall to a codeless target, ERC-20 empty return); or (c) code presence itself is the enforced property (e.g. contract-only entrypoints).
- Every allowed check requires a test or trace showing what breaks without it; if unproven or unsure, omit.
- Keep only the minimal error/test the proof justifies. Remove existing label-only checks (and update specs in the same changeset) when touching that code.

## Canonical-Home Restraint

- Any passage naming a canonical home (`docs/spec/README.md §2`) keeps at most a 2-sentence summary plus a link — never restate the rule body.
- Do not duplicate a rule paragraph whose canonical home is elsewhere; cross-reference it instead.
- Exceptions: self-contained invariant entries in `docs/spec/invariants.md` (with dedup notes), runbooks in `docs/operations.md`, and reference-style guardrails in `docs/SECURITY_AND_APPROVALS.md §4`.

## Test Code Rules

- Mock contracts reuse interfaces from `src/`; define test-only interfaces only when `src/` interfaces are insufficient.
- Upgradeable `src/` contract inheritance rules (forbidding concrete upgradeable inheritance in `test/`, and restricting abstract upgradeable harnesses to `test/mocks/`) are mechanically enforced by `script/harness/check-repo-hygiene.sh`.
