# Editing Conventions

Read this file before editing any `.sol` file (all scopes), writing tests or mocks, editing `docs/`, or editing a nested `src/AGENTS.md` / `script/AGENTS.md` / `test/AGENTS.md`.

## Beginner-Readable Code (high priority)

- Optimize for code a beginner can read top to bottom.
- Favor beginner-readable names over protocol jargon, abbreviations, or internal shorthand.
- If a specialized term must stay, explain it at first use in a short local comment.
- Add short implementation comments for non-obvious business logic, invariants, or cross-step reasoning. NatSpec alone is not enough.
- Many tiny single-use helpers make code harder to follow because readers must jump around.
- Extract a helper only when it clearly improves readability, naming, reuse, or testability.
- Inline trivial single-use logic unless extraction clearly improves comprehension.
- Solidity style and best practices for each scope are maintained as nested `AGENTS.md` files whose **single source of truth** is the nested file itself: `src/AGENTS.md`, `script/AGENTS.md`, `test/AGENTS.md`. The per-scope `.claude/rules/*.md` files (`solidity-contracts.md` for `src/`, `solidity-tests.md` for `test/`, `solidity-scripts.md` for `script/`) are **generated from** those nested files — after editing a nested `AGENTS.md`, regenerate them by running `bash script/harness/sync-agent-docs.sh`.

## Code-Length Prechecks (high priority)

- A code-length / `extcodesize` check (`addr.code.length == 0` or equivalent) only proves that *some* code exists at the address. Any deployed contract passes it, so it cannot validate that the address is the intended contract, implements the expected interface, or has correct state. This applies to all addresses — including user-supplied or interface-discovered addresses, configured dependencies, and addresses validated before use in initializers, constructors, admin setters, upgrade gates, router/facet checks, or deployment-script readiness checks. Address correctness is a manual/off-chain responsibility (deployment config, multisig review, real interface/state probes), not something a code-length guard establishes.
- Do NOT add a code-length presence precheck whose only effect is to convert, rename, or move an already fail-closed empty-return / ABI-decode revert (or an `extcodesize` revert) into a custom error or an earlier revert. This includes checks that validate an address before use in `initialize`/constructor preconditions, admin setters, upgrade gates, router/facet dependency checks, and deployment-script readiness checks.
- A code-length check is allowed only when (a) presence or absence changes a real control-flow branch (artifact reuse vs deploy, salt-consumed/idempotency/logging state detection), (b) it prevents a proven silent success the next operation would not catch (clone/delegatecall to a codeless implementation; ERC-20 empty-return semantics), or (c) it is a semantic presence gate where code presence itself is the enforced property (for example entrypoints restricted to deployed contract accounts, distinct from validating that an address is the intended dependency).
- Every allowed check requires explicit proof scoped to its category: for (a), a trace or regression test showing that observable control-flow or outcome differs when the check is removed; for (b), a trace or regression test showing that removal permits a silent success the next operation would not catch (that is, the next operation does not already fail closed); for (c), a specification or test showing that code presence itself is the enforced property and that removal admits a disallowed caller or transaction. Without applicable proof, omit the check; when in doubt, omit it.
- A narrowly allowed check may keep only the minimal revert/error and test justified by the proven behavior; no documentation entry exists solely to name a code-length check. Label-only checks must not be introduced, and dedicated custom errors, interface declarations, tests, and documentation entries must not be added solely to label a code-length check. Existing label-only/rename prechecks and their dedicated errors, interfaces, tests, and documentation entries are removed when touching that code and are not reintroduced; affected specification text is revised through the normal spec-revision process in the same changeset. Let the first direct call that requires return data fail closed on its own.

## Doc-Code Citation Convention

- Documents under `docs/` other than the `review/` subdirectory and the local-only `docs/adr/` store, when they cite code, must cite it in `File.sol::function` or `File.sol` form (e.g. `MemeverseLaunchImpl.sol::_deployAndInitializeVerseTokens`); documents that cite no code are not required to cite code.
- Do not write code line numbers in these documents (e.g. `MemeverseLaunchImpl.sol:130-131`): line numbers drift as code evolves and distort doc anchors; function names/symbols are the stable anchors.
- Numbered ADR files follow the no-code content rule owned by `docs/ARCHITECTURE.md` §2.4: ADR bodies may cite documentation under `docs/` and other ADRs only, never implementation code.
- New or modified documents that cite code must follow this convention; when reviewing these documents, treat violations as minor-level findings.

## Canonical-Home Restraint

- A passage that names a canonical home ("唯一权威/唯一 canonical 见 X") must not restate the rule body: keep it to at most a 2-sentence summary plus a link to the home. The canonical-home index is `docs/spec/README.md` §2.
- A document must not carry a rule paragraph verbatim identical to one whose home is elsewhere; cross-reference the home instead.
- Exceptions: self-contained invariant entries in `docs/spec/invariants.md` (they carry explicit dedup-relationship notes), runbook content in `docs/operations.md` where operations is itself the declared home, and reference-style guardrails (rule citation plus a non-rewrite declaration) in `docs/SECURITY_AND_APPROVALS.md` §4.

## Test Code Rules

- Test contracts must NOT inherit upgradeable production contracts (those using `Initializable`, proxy patterns, or storage-in-heritage layouts). Use interfaces, abstract contracts, or standalone implementations to simulate dependencies.
- Test contracts MAY inherit non-upgradeable production contracts (plain contracts without initializer logic or proxy storage risks).
- Mock contracts go in `test/mocks/`. Do not co-locate with test files.
- Mock contracts reuse interfaces from `src/`. Define test-only interfaces only when src/ interfaces are insufficient.
- **Exception:** Test contracts may inherit an upgradeable `src/` contract only when it is declared `abstract contract` — either to implement its abstract functions for unit testing, or to expose its internal `pure`/`view` functions. Such harnesses must live in `test/mocks/`.
