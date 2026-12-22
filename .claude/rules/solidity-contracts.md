---
paths:
  - "src/**/*.sol"
---
# Solidity production contracts (src/)

Auto-loads when you edit `src/` contracts. Goal: consistency and readability, not "one true way". `forge fmt` is authoritative for whitespace/braces/wrapping — this repo has no `[fmt]` override, so defaults apply (`line_length = 120`, `tab_width = 4`), matching the official Solidity style guide. This rule covers what `forge fmt` does **not** enforce: ordering, naming, NatSpec, imports, security.

## File layout
Top to bottom: SPDX → `pragma` → `import` (top of file only, never between contracts) → `interface` → `library` → `contract`.

Inside each contract / library / interface:
1. Type declarations (`struct`, `enum`)
2. State variables
3. Events
4. Errors
5. Modifiers
6. `constructor` → `receive` → `fallback`
7. Functions: `external` → `public` → `internal` → `private`; within each group, state-changing (including `payable`) first, then `view`, then `pure`.

## Function signature
Modifiers in this exact order: **visibility → mutability (`view`/`pure`) → `virtual` → `override` → custom modifiers**.

```solidity
function balance(uint256 id) public view override returns (uint256)
function shutdown() public onlyOwner
```

**Explicit visibility**: every function declares `external`/`public`/`internal`/`private` explicitly — never rely on defaults (the `explicit-function-visibility` lint is not excluded, so the project enforces it; implicit visibility is a common source of security bugs).

## Imports
Named imports only — `import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";`. Avoid bare/star imports (slower compilation, hidden dependencies). Prefer one contract per file; the filename matches the core contract name in PascalCase (`Owned.sol` → `contract Owned`).

## Naming
| Element | Convention | Example |
|---|---|---|
| contract / library / interface / struct / enum / event | CapitalizedWords (PascalCase) | `SimpleToken`, `Position`, `Deposit` |
| function / parameter / modifier / local & state variable | mixedCase (lowerCamelCase) | `getBalance`, `initialSupply`, `onlyOwner` |
| `constant` | UPPER_CASE_WITH_UNDERSCORES | `MAX_BLOCKS`, `TOKEN_NAME` |
| `immutable` | UPPER_SNAKE_CASE; the repo mixes styles — **match the surrounding file**; for a new file / no precedent, default to UPPER_SNAKE_CASE | `MEMEVERSE_LAUNCHER` |

- Abbreviations: in PascalCase capitalize all letters (`HTTPServerError`); in mixedCase only the leading one is lowercase (`xmlHTTPRequest`).
- Never name a single-letter variable `l`, `O`, or `I` (confusable with `1`/`0`).
- Resolve a name clash with a single trailing underscore (`owner_`).
- Prefix `private`/`internal` functions and state variables with a single leading underscore (`_treasury`). When you later promote such a member to `external`/`public`, the forced rename makes you re-check every call site — never bulk find-and-replace a leading underscore away (a common cause of unintended external exposure).
- A library function that operates on a struct takes that struct first, named `self`.

## NatSpec
Fully annotate every public/external member (the whole ABI) with `///` or `/** ... */`, placed directly above the declaration. Use `@param`, `@return`, `@dev`, `@notice`, `@title`, `@author`; document reverts/errors and any non-obvious invariant. Annotate the contract declaration itself (`@title`/`@notice`).
Comments and NatSpec MUST be written in English. Source-code comments (NatSpec and inline) MUST NOT reference external docs/ paths — docs reference code, not the reverse. Keep invariants and design rationale self-contained inline.

## Error handling
Prefer custom errors: `error InsufficientBalance();` + `revert InsufficientBalance();`, over `require(cond, "string")` (cheaper gas; the project already uses them heavily). Error names are PascalCase.

## Security
- **Checks-Effects-Interactions (CEI)**: perform checks first (caller, argument range, balance) → then apply state effects → only then interact with other contracts or transfer ETH. Prevents reentrancy; even calls to "known" contracts can reach unknown ones, so apply it always.
- **Never use `tx.origin` for authorization** — always `msg.sender` (`tx.origin` lets a phished contract drain funds).
- **Pull over push (withdrawal pattern)**: let users `withdraw` themselves; do not push ETH/tokens to recipients (a failing recipient causes DoS, and push invites reentrancy).
- **Send ETH with `.call{value: ...}("")`**: it forwards all remaining gas (a **reentrancy surface** — check the return value and pair with CEI/ReentrancyGuard); `transfer`/`send` only provide the 2300 gas stipend and are no longer recommended (modern contracts' receive/fallback often exceed it and fail).
- **Unbounded loops = gas-limit DoS**: if a loop's iteration count depends on storage or user input, cap it or document it, or the contract can be stalled permanently (even `view` functions can stall their callers).
- **0.8 arithmetic is checked by default; `unchecked{}` silently disables overflow checks** — confirm no overflow can occur before using it (otherwise the contract may be permanently stuck), and tighten inputs with `require`.
- **Everything on-chain is public (including `private`)**: store no secrets; `block.timestamp`/`blockhash` etc. are manipulable by block builders and **must not be used as a randomness source**.
- **Upgradeable contracts: internal function pointers are ephemeral — never persist them across upgrades** (an upgrade invalidates them). This repo uses upgradeable contracts heavily — take extra care.
- **Mapping clearing pitfall**: `delete`/`pop` on an array or struct containing a mapping does **not** clear the mapping entries (mappings don't track keys) → storage leak; use an iterable mapping to clean up.
- **Modifiers should only validate** — avoid external calls or heavy logic inside a modifier (easy path to reentrancy/bypass).
- **`msg.data` malleability**: sub-32-byte types carry dirty higher-order bits — do not `keccak256(msg.data)`.
- **Treat compiler warnings as errors**; limit the value held by a single contract.
- **Code-length presence prechecks**: never add an `address.code.length` / `extcodesize` check whose only effect is renaming, moving, or converting an already fail-closed empty-return, ABI-decode, or `extcodesize` revert into a custom error or earlier revert — for any address, including user-supplied or interface-discovered addresses, configured dependencies, and pre-use validation in initializers, constructors, admin setters, upgrade gates, router/facet checks, and deployment-script readiness checks. It only proves some code exists (any contract passes) and cannot validate address identity, interface, or state; address correctness is a manual/off-chain responsibility. Allowed only when (a) presence or absence changes a real control-flow branch (artifact reuse vs deploy, salt-consumed/idempotency/logging state detection), (b) it prevents a proven silent success the next operation does not catch (e.g. clone/delegatecall to a codeless implementation, ERC-20 empty-return semantics), or (c) it is a semantic presence gate where code presence itself is the enforced property (e.g. entrypoints restricted to deployed contract accounts, distinct from validating that an address is the intended dependency). Each allowed check needs explicit proof scoped to its category: for (a), a trace or regression test showing observable control-flow or outcome differs when the check is removed; for (b), a trace or regression test showing removal permits a silent success the next operation would not catch (the next operation does not already fail closed); for (c), a specification or test showing code presence itself is the enforced property and removal admits a disallowed caller or transaction. Without applicable proof, omit; when in doubt, omit. A narrowly allowed check keeps only its minimal revert/error and test justified by the proven behavior; no documentation entry exists solely to name a code-length check. Label-only checks must not be introduced, and dedicated custom errors, interface declarations, tests, and documentation entries must not be added solely to label a code-length check. Existing label-only/rename prechecks and their dedicated errors, interfaces, tests, and documentation entries are removed when touching that code and are not reintroduced; affected specification text is revised through the normal spec-revision process in the same changeset. See `.harness/runtime/editing-conventions.md` `Code-Length Prechecks` for the canonical full rule.

## Project specifics
- Compiler: Solidity `0.8.35`, `via_ir = true`, `optimizer_runs = 200`, `evm_version = prague`. Verify deployments use exactly these settings.
- The linter runs all detectors; pre-existing accepted findings are snapshotted in `.harness/forge-lint-baseline.json`, and only NEW findings fail the gate (`script/harness/forge-lint-baseline.sh`). The naming table above stays the style reference — new code violating it surfaces as a new baseline finding.
- "Stack too deep": pack variables into structs, split large functions, or rely on `via_ir` (already enabled) as a last resort.
- On surgical edits, follow the file's existing conventions; do not rename or reorder unrelated code.
- Before you ship: `forge test -vvvv`, `forge lint`, `forge fmt --check`; `forge taint src/<Contract>.sol` for untrusted-data flows; production keys in keystore/HW (never plaintext, never Anvil defaults); keep `.env` out of VCS.
