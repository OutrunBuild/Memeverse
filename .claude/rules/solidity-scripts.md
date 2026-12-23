---
paths:
  - "script/**/*.sol"
---
# Solidity Scripts (`script/`)

Applies to `script/**/*.sol`. General Solidity style (`src/AGENTS.md`) and `forge fmt` apply.

## Deployment Structure

- Split large deployments into focused `Deploy*.s.sol` scripts orchestrated by `script/MemeverseScript.s.sol`.

## Configuration & Key Management

- Read configuration via `vm.env*` (`vm.envAddress`, `vm.envOr`, etc.); never hardcode private keys or commit `.env` (document required keys in `.env.example`).
- Current deploy scripts inherit `BaseScript` (`script/BaseScript.s.sol`), which reads `PRIVATE_KEY` from `.env` via `script/deploy.sh` (`forge script …` with no `--account`/`--ledger`). Supporting keystore or hardware-wallet signing requires updating `BaseScript` first.

## Simulation & Prechecks

- Always simulate first (omit `--broadcast`) and confirm the trace before broadcasting.
- Before adding any `code.length` / `extcodesize` readiness check, follow `.harness/runtime/editing-conventions.md` (`Code-Length Prechecks`).
