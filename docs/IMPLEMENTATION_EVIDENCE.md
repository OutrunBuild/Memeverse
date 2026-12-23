# Implementation Evidence

Implementation Evidence is the reproducible as-built record — not normative truth. Normative rules live in Product Truth (`docs/spec/**` + product root docs in [docs/ARCHITECTURE.md](ARCHITECTURE.md) §2); verification profiles and automated checkers live in [docs/VERIFICATION.md](VERIFICATION.md).

## Scope & Boundaries

- **Contains**: Solidity source/scripts (`src/**`, `script/**`), Foundry tests (`test/**`), gate/checker/CI evidence, and deployment artifacts.
- **Conformance**: evidence answers what is implemented and observed, never overrides Product Truth; mismatches fail closed and resolve only via [docs/ARCHITECTURE.md](ARCHITECTURE.md) §2.3.
- **ADRs & containment**: Decision-layer ADRs live in Git-tracked `docs/adr/` (`local_only: false`) and may cite code freely; open-source Solidity code containment is one-way (no `docs/` paths or ADR IDs in Solidity).
- **Limits**: `File.sol::symbol` anchor checks prove resolution only, not semantic compliance (which requires tests + `spec-reviewer` + code review); gate/CI verdicts are point-in-time and require fresh runs; deployment artifacts record environment facts, never normative rules.

## Recorded environment constraints

- Mainnet fork suites read the endpoint from foundry.toml (`eth_mainnet = "${ETHEREUM_MAINNET_RPC}"`) and skip unless `ETH_MAINNET_RPC` is non-empty (`test/swap/fork/MemeverseSwapForkBase.sol::_setUpBase`). A reproducible fork run sets both variables to the same archive endpoint. On 2026-12-19 a local run with both set to the public archive endpoint `https://gateway.tenderly.co/public/mainnet` passed: `test/referral/fork/ReferralSwapFork.t.sol` 9 passed / 0 failed, and the eight `test/swap/fork/*.t.sol` suites 36 passed / 0 failed.
- The repository's gitignored .env `ETHEREUM_MAINNET_RPC` points at an Alchemy app whose ETH_MAINNET network is not enabled; that endpoint answers HTTP 403 and cannot serve a fork until the network is enabled or the endpoint is replaced.

## Related documents

- [docs/ARCHITECTURE.md](ARCHITECTURE.md) | [docs/VERIFICATION.md](VERIFICATION.md) | [docs/adr/README.md](adr/README.md) | [docs/TRACEABILITY.md](TRACEABILITY.md) | [docs/GLOSSARY.md](GLOSSARY.md)
