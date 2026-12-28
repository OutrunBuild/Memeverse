# ADR 0019: Decouple GenesisCredit from the registry and allow pre-sink issuance

- Status: accepted
- Date: 2026-12-28

## Context

[ADR 0017](0017-genesis-credit-sink-only.md) made `GenesisCredit` sink-only for transfers and also required a non-empty sink set before any mint. It introduced `GenesisCreditRegistry` as the per-uAsset credit deployment and lookup hub, with `POLendUpgradeable` holding a mutable `creditFactory` pointer.

That coupling blocks launching the Season 1 credit token and distributor independently. Even though a user can only self-claim and self-fund, minting reverts `CreditSinksNotConfigured` until `POLendUpgradeable` exists and is registered as a sink. The deployment of credit therefore depends on the full product stack (`UUSD`, `POLendUpgradeable`, and the registry), which prevents the airdrop from operating as a standalone product.

The registry also adds another trusted pointer and deployment surface for a mapping that is ultimately a `uAsset -> credit` binding owned by POLend. The choice of how credit addresses are discovered and whether issuance requires a sink affects on-chain storage layout, deployment topology, and the deployment ordering of every product contract.

## Decision

1. **Remove `GenesisCreditRegistry` and move the binding into POLend.** Delete `GenesisCreditRegistry`, its interface, tests, mock, deployment script constants/functions, and spec references. `POLendUpgradeable` keeps ERC-7201 storage layout by replacing slot 6 `address creditFactory` with `mapping(address uAsset => address credit) creditTokens`. `initialize` takes seven parameters (no `creditFactory_`). The owner-only `setCredit(uAsset, newCredit)` requires a non-zero `uAsset`, and for non-zero `newCredit` requires both `uAsset` and `newCredit` to have 18 decimals (`CreditDecimalsMismatch`); `address(0)` unbinds future cold markets without touching a cached `market.creditToken`. `creditOf(uAsset)` exposes the internal mapping. `_enterCredit` resolves and validates the mapping internally, with no external `staticcall` to a factory.
2. **Allow issuance before any sink exists.** Remove the `creditSinkCount != 0` mint gate and `CreditSinksNotConfigured` error from `GenesisCredit`. Mint (including distributor claims and OFT inbound `_credit`) and burn work with zero sinks, while the sink-only transfer gate remains: non-mint/non-burn non-zero transfers still require a registered sink on at least one side and revert `NonSinkTransfer` otherwise. Pause priority and the non-zero P2P gate are unchanged.
3. **Ship an independent airdrop deployment path.** Add `script/DeployGenesisCreditAirdrop.s.sol` (with shared `GenesisCreditAirdropBase`) to deploy `GenesisCredit` and `GenesisCreditDistributor` using `OutrunDeployer` CREATE3 on Ethereum Sepolia (`11155111`) and Base Sepolia (`84532`). It depends only on `OUTRUN_DEPLOYER`, `OWNER`, the local/peer LayerZero endpoints and eids, explicit positive `DEPLOYMENT_NONCE`, and Season 1 config; it never reads `UUSD`, `POLendUpgradeable`, or a registry. Deployment idempotently configures peer/mintCap, creates or resumes `MerkleCampaign(1)` and (Ethereum Sepolia only) `VoucherPool(1)`, preserves pause/root on rerun, and never calls `update*`.
4. **Make product integration one-way and post-deploy.** Once product contracts exist, `POLendUpgradeable.setCredit(uAsset, credit)` and `GenesisCredit.setCreditSink(POLendUpgradeable, true)` are executed through `MemeverseScript` `BATCH=wire-credit` / `wireCreditToPolend` (or manually by the respective owners). This step is idempotent and verified by readback. `MemeverseScript` no longer deploys a registry or writes a factory pointer; onboarding only verifies a pre-existing binding and registers the sink when needed.

## Consequences

- `GenesisCredit` and `GenesisCreditDistributor` can deploy, be configured, and mint claims on enabled chains without `UUSD`, `POLendUpgradeable`, or any registry. User-to-user transfers remain blocked until a sink is registered.
- POLend deployment no longer depends on a registry and `initialize` has one fewer parameter. The slot-6 mapping preserves all subsequent storage offsets. A cached `market.creditToken` remains immune to later rebinding or unbinding, while new cold markets follow the current mapping.
- Operators must call the separate `wire-credit` / sink registration step before credit can be consumed by POLend. Readiness probes resolve `POLendUpgradeable.creditOf(uAsset)` and skip the credit check when no binding exists, so credit remains optional outside the airdrop.
- This supersedes the pre-sink mint halt in [ADR 0017](0017-genesis-credit-sink-only.md) and replaces the registry/factory model from [ADR 0015](0015-genesis-credit-multichain-distributor.md). ADR 0015 and ADR 0017 bodies remain historical; their sink-only transfer, self-recipient OFT, claimant-pinned distribution, owner/delegate, and pause decisions continue to apply.
- Reintroducing a shared credit registry or requiring a pre-existing sink to mint would again couple airdrop launch to product deployment and require storage/deployment migration.

## Alternatives considered

- **Keep `GenesisCreditRegistry` but deploy it only in the airdrop stack:** Rejected because it still requires deploying an extra contract and writes/reads a separate trusted pointer for a mapping that POLend can own directly.
- **Keep `POLendUpgradeable`'s `creditFactory` pointer and let the standalone script deploy a minimal registry:** Rejected because it preserves the registry coupling and product dependency in the airdrop deployment path; it also leaves a mutable external lookup surface in `_enterCredit`.
- **Require a sink before minting while allowing a dummy/self sink:** Rejected because an unregistered issuance path is not needed for correctness once user-to-user transfers are blocked; a dummy sink adds configuration burden and does not improve the sink-only transfer invariant.
- **Deploy `UUSD` and `POLendUpgradeable` together with the airdrop:** Rejected because the airdrop must be able to launch and distribute claims before product contracts exist, and product timing may differ per chain.
- **Store the mapping in a new POLend storage slot instead of replacing slot 6:** Rejected because replacing the existing slot preserves the ERC-7201 layout and avoids shifting `creditRouter` and later fields.
