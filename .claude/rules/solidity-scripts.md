---
paths:
  - "script/**/*.sol"
---
# Solidity scripts (script/)

Auto-loads when you edit `script/` files. General Solidity style (named imports, ordering, naming) still applies; run `forge fmt`.

## Structure
Split large deploys into focused scripts — `DeployToken.s.sol`, `DeployVault.s.sol` — plus an orchestrator `Deploy.s.sol` whose `run()` instantiates and calls each.

## No hardcoded config or secrets
- Read config from env: `vm.envAddress("ADMIN_ADDRESS")`, `vm.envOr("INITIAL_SUPPLY", uint256(1_000_000 ether))`.
- Keys never in source. This repo's deploy scripts inherit `BaseScript` (`script/BaseScript.s.sol`); its `setUp()` unconditionally requires the `PRIVATE_KEY` environment variable (`privateKey = vm.envUint("PRIVATE_KEY")`). The `script/deploy.sh` wrapper `source`s `../.env` and calls `forge script …` directly — it passes **no** `--account`/`--ledger` flags.
- The current code path supports only the `PRIVATE_KEY` env-based flow; there is no keystore or hardware-wallet (`--account`/`--ledger`) flow. Supporting one requires first changing `BaseScript`.

## Broadcast & logging
- `vm.startBroadcast()` … `vm.stopBroadcast()` wraps **multiple** transactions; `vm.broadcast()` wraps a **single** call — choose accordingly.
- For multi-step deploys within one script, keep `startBroadcast()` open across all steps (it persists until `stopBroadcast()`). To resume a deployment whose transactions failed or timed out, re-run with `forge script … --resume` (CLI; resubmits from the broadcast log without re-simulating).
- State changes (`new Contract(...)`, sending transactions) must be inside the broadcast region; pure computation/reads can be outside.
- Log results for verification:

```solidity
console.log("Token deployed at:", address(token));
console.log("Chain ID:", block.chainid);
console.log("Deployer:", msg.sender);
```

## Running
- **Simulate before broadcasting**: omitting `--broadcast` is a dry-run/simulate; confirm the trace is correct, then add `--broadcast`.
- Actual entry point is the `script/deploy.sh` wrapper. It `source`s `../.env` (so `PRIVATE_KEY` must be set there) then runs `forge script script/MemeverseScript.s.sol:MemeverseScript … --broadcast --verify` directly — **no** `--account`/`--ledger`.

```bash
# 1) Simulate (dry-run): omit --broadcast
forge script script/MemeverseScript.s.sol:MemeverseScript --rpc-url sepolia
# 2) Real broadcast + verify
forge script script/MemeverseScript.s.sol:MemeverseScript --rpc-url sepolia --broadcast --verify
```

(example only; see Key management)

## Key management
| Environment | Key source |
|---|---|
| Local (anvil) | Anvil default keys — publicly known, never on real networks |
| Testnet / Mainnet | Env var `PRIVATE_KEY` via `BaseScript.setUp()` (loaded from `.env` by `script/deploy.sh`) |

Keep `.env` out of VCS (`.gitignore` lists `.env` and `.env.*`, with `!.env.example` for the committed template); required vars are documented in the root `.env.example`.

## Code-length prechecks
- Never add an `address.code.length` / `extcodesize` presence precheck whose only effect is renaming, moving, or converting an already fail-closed empty-return, ABI-decode, or `extcodesize` revert into a custom error or earlier revert — for any address, including user-supplied or interface-discovered addresses, configured dependencies, and deployment-script readiness checks that validate an address before use. A code-length check only proves some code exists (any contract passes) and cannot validate address identity, interface, or state; address correctness is manual/off-chain responsibility.
- Allowed only when (a) presence or absence changes a real control-flow branch (artifact reuse vs deploy, salt-consumed/idempotency/logging state detection), (b) it prevents a proven silent success the next operation does not catch (e.g. clone/delegatecall to a codeless implementation, ERC-20 empty-return semantics), or (c) it is a semantic presence gate where code presence itself is the enforced property (e.g. entrypoints restricted to deployed contract accounts, distinct from validating that an address is the intended dependency). Each allowed check needs explicit proof scoped to its category: for (a), a trace or regression test showing observable control-flow or outcome differs when the check is removed; for (b), a trace or regression test showing removal permits a silent success the next operation would not catch (the next operation does not already fail closed); for (c), a specification or test showing code presence itself is the enforced property and removal admits a disallowed caller or transaction. Without applicable proof, omit; when in doubt, omit. A narrowly allowed check keeps only its minimal revert/error and test justified by the proven behavior; no documentation entry exists solely to name a code-length check. Label-only checks must not be introduced, and dedicated custom errors, interface declarations, tests, and documentation entries must not be added solely to label a code-length check. Existing label-only/rename prechecks and their dedicated errors, interfaces, tests, and documentation entries are removed when touching that code and are not reintroduced; affected specification text is revised through the normal spec-revision process in the same changeset. Full rule: `.harness/runtime/editing-conventions.md` `Code-Length Prechecks`.

## Comments
Comments and NatSpec MUST be written in English — same rule as `src/AGENTS.md` ("NatSpec").
