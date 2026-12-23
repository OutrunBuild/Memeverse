---
paths:
  - "src/**/*.sol"
---
# Solidity Production Contracts (`src/`)

Applies to `src/**/*.sol`. `forge fmt` (defaults: `line_length = 120`, `tab_width = 4`), `solhint`, `forge lint` (`.harness/forge-lint-baseline.json`), and `slither` enforce formatting and standard lints; this file covers Memeverse-specific conventions they do not enforce.

## Layout & Imports

- File order: SPDX → `pragma` → named imports (`import {X} from "...";`, top of file only, one core contract per file matching filename) → `interface` → `library` → `contract`.
- Inside each contract/library/interface:
  1. Type declarations (`struct`, `enum`)
  2. State variables
  3. Events
  4. Errors
  5. Modifiers
  6. `constructor` → `receive` → `fallback`
  7. Functions: `external` → `public` → `internal` → `private` (within each: state-changing/`payable` → `view` → `pure`).

## Naming Nuances

- `immutable`: match the surrounding file; in new files with no precedent, default to `UPPER_SNAKE_CASE`.
- Prefix `private`/`internal` state variables and functions with a single leading `_` (`_treasury`); when promoting a member to `external`/`public`, inspect every call site instead of bulk renaming.
- Resolve parameter/variable name clashes with a single trailing underscore (`owner_`).
- Library functions operating on a struct take that struct as the first parameter named `self`.

## NatSpec, Upgradeability, and Surgical Edits

- Document contract declarations (`@title`/`@notice`) and every `public`/`external` ABI member (`@param`, `@return`, reverts, and non-obvious invariants) in self-contained domain terms.
- Upgradeable contracts: internal function pointers are ephemeral — never persist them in storage across upgrades.
- Surgical edits: preserve the surrounding file's conventions; do not rename or reorder unrelated code.
- Before adding any `code.length` / `extcodesize` check, follow `.harness/runtime/editing-conventions.md` (`Code-Length Prechecks`). Before invoking `forge`, follow `.harness/runtime/forge-build-and-worktree.md` (`forge-serialize.sh`).
