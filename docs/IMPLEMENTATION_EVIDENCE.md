# Implementation Evidence

Implementation Evidence is the reproducible as-built record — not normative truth. Normative rules live in Product Truth (`docs/spec/**` + product root docs in [docs/ARCHITECTURE.md](ARCHITECTURE.md#2-文档分层与真源规则) §2); verification profiles and automated checkers live in [docs/VERIFICATION.md](VERIFICATION.md).

## Scope & Boundaries

- **Contains**: Solidity source/scripts (`src/**`, `script/**`), Foundry tests (`test/**`), gate/checker/CI evidence, and deployment artifacts.
- **Conformance**: evidence answers what is implemented and observed, never overrides Product Truth; mismatches fail closed and resolve only via [docs/ARCHITECTURE.md](ARCHITECTURE.md#23-冲突状态机fail-closed) §2.3.
- **ADRs & containment**: Decision-layer ADRs live in Git-tracked `docs/adr/` (`local_only: false`) and may cite code freely; open-source Solidity code containment is one-way (no `docs/` paths or ADR IDs in Solidity).
- **Limits**: `File.sol::symbol` anchor checks prove resolution only, not semantic compliance (which requires tests + `spec-reviewer` + code review); gate/CI verdicts are point-in-time and require fresh runs; deployment artifacts record environment facts, never normative rules.

## Recorded environment constraints

- Set `ETHEREUM_MAINNET_RPC` to an Ethereum archive endpoint. Both the `eth_mainnet` alias in `foundry.toml` and the skip check in `test/swap/fork/MemeverseSwapForkBase.sol::_setUpBase` use this variable. The suites skip when it is unset or empty.
- On 2026-12-19 a local run using the public archive endpoint `https://gateway.tenderly.co/public/mainnet` passed all 9 tests in `test/referral/fork/ReferralSwapFork.t.sol` and all 36 tests across the eight `test/swap/fork/*.t.sol` suites. At the time, the endpoint and skip check required separate variables.
- On 2026-12-24 the public archive endpoint `https://gateway.tenderly.co/public/mainnet` was supplied inline as `ETHEREUM_MAINNET_RPC=...` for a single test process only; the nine fork suites then ran 43 passed / 0 failed / 0 skipped (34 tests across the seven `test/swap/fork/MemeverseSwapFork*.t.sol` suites, 9 in `test/referral/fork/ReferralSwapFork.t.sol`). The repository `.env` was not modified.
- The repository's configured `ETHEREUM_MAINNET_RPC` Alchemy endpoint currently answers HTTP 403 with `ETH_MAINNET is not enabled for this app`, so fork suites run against it fail at `createSelectFork` until that network is enabled or the variable points at a working archive endpoint.

## Related documents

- [docs/ARCHITECTURE.md](ARCHITECTURE.md) | [docs/VERIFICATION.md](VERIFICATION.md) | [docs/adr/README.md](adr/README.md) | [docs/TRACEABILITY.md](TRACEABILITY.md) | [docs/GLOSSARY.md](GLOSSARY.md)
