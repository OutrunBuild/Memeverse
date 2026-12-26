# ADR-0015: Decouple GenesisCredit Mint-on-Claim into Multi-Chain GenesisCreditDistributor

- Status: accepted

## Context

`GenesisCredit` (`src/credit/GenesisCredit.sol`) was originally a single-home-chain Merkle-airdrop OFT: `homeChainEid` immutable gated `claim(amount, merkleProof)` to one chain while remote OFT deployments could only receive bridged tokens, each address could claim at most once (`claimed[msg.sender]`), and no local `mintCap` existed.

Multi-chain launch distribution requires:
1. Direct Mint-on-claim on any supported target chain (Ethereum, Arbitrum, Base, BNB Chain) to eliminate small-ticket bridging friction without pre-minting inventory.
2. Support for both static retroactive Merkle snapshots (with off-chain chain-selection locking) and multi-tranche dynamic grants / non-EVM-bound EVM claims (referrals, whitelists, events, Solana bindings).
3. Future claim-mechanic evolution without redeploying the non-upgradeable CREATE3 `GenesisCredit` OFT token cached by `POLendUpgradeable`.
4. Isolating claim freezes from circulating `GenesisCredit` transfers, `POLendUpgradeable` leverage/refund/finalize paths, and OFT bridging (`INV-27`).

## Decision

1. **Split token and distribution responsibilities**:
   - Keep `GenesisCredit` as a minimal, non-upgradeable LayerZero `OFT` + OZ `ERC20Pausable` (`INV-27`) + `burn` + local never-renounceable `renounceOwnership`. Remove `homeChainEid`, `merkleRoot`, `claimed`, `setMerkleRoot`, and `claim`. Add owner-managed monotonic per-minter caps (`mintCap`, `minted`, `setMintCap`, `mint`, `remainingMintCap`) emitting `MintCapUpdated` and `Minted`. LayerZero OFT `_credit` continues calling `_mint` directly without consuming `mintCap`.
   - Remove `homeChainEid` and `ZeroHomeChainEid` from `GenesisCreditRegistry` while retaining per-`uAsset` CREATE3 deployment (`salt = keccak256(abi.encode(uAsset))`) and 18-decimal defense-in-depth.
   - Introduce a plain, non-upgradeable per-chain singleton `GenesisCreditDistributor` (`NeverRenounceable` + OZ `Pausable` + OZ `EIP712`), multi-credit capable, exposing two general primitives:
     - `MerkleCampaign` (caller-supplied `campaignId`, immutable `credit` and `requireSigner`, optional time window, per-campaign `cap`, `paused`, EIP-712 binding `campaignId` + `credit` + `account` + `deadline` when `requireSigner == true`).
     - `VoucherPool` (caller-supplied `poolId`, immutable `credit`, required non-zero `signer`, optional time window, per-pool `cap`, independent `maxClaimAmount > 0`, `paused`, `usedVoucher[poolId][voucherId]`, EIP-712 binding `poolId` + `voucherId` + `credit` + `account` + `amount` + `deadline`).
2. **Enforce two-layer caps and two-tier pause isolation**:
   - `GenesisCredit` enforces the chain-level hard ceiling per `minter` (also enabling auditable team ad-hoc minting via `setMintCap + mint` without an unbounded `ownerMint`); `GenesisCreditDistributor` enforces per-campaign/per-pool `cap` and `maxClaimAmount`.
   - `GenesisCreditDistributor.pause()` and per-campaign/pool `paused` gate only `claimMerkle`/`claimVoucher` (never `onlyOwner` recovery setters or token circulation), while `GenesisCredit.pause()` remains the nuclear `INV-27` full token freeze.

## Consequences

- **Positive**: `GenesisCredit` stays minimal and permanently reusable across seasons; new claim mechanics deploy a fresh distributor and rotate `mintCap` without migrating tokens or breaking `POLendUpgradeable` caches; pausing claims never traps existing `GenesisCredit` holders or `POLendUpgradeable` finalize/refund flows; creation-locked `requireSigner` eliminates silent downgrade to unsigned Merkle double-spend.
- **Tradeoffs / Governance**: Removing `homeChainEid` grants local minting configuration to `GenesisCredit.owner` (`creditDelegate`) on every chain, so every target chain must use an equal-security multisig delegate; multi-chain rollout must follow fail-closed ordering (`setPeer` and distributor setup before `setMintCap > 0`), and mainnet non-zero `mintCap` activation depends on real-fund launch-gate readiness.

## Amendment: sink-only transferability and claim pinning (ADR-0017)

The distributor split decided above stands, but three aspects of its original wording are superseded by ADR-0017 and are historical, not current:

- **Transferability:** `GenesisCredit` is no longer freely transferable between users. All non-zero non-mint/non-burn moves require a registered sink on at least one side (zero-value moves exempt), minting (including OFT inbound `_credit`) halts while the sink set is empty, and OFT bridging is self-recipient only at the source `send`.
- **Claim routing:** distributor claims are pinned to the claimant (`to == msg.sender`); minting to a third party is not supported.
- **Pause isolation wording:** the Context/Decision/Consequences phrasing above that distributor pause "does not affect circulating transfers" (and similar) is historical. Distributor-pause isolation is claim-mint-only: it blocks only `claimMerkle`/`claimVoucher` minting and does not affect POLend sink-side paths or self-recipient OFT bridging, while user-to-user transfers are sink-gated regardless of distributor pause state, governed by ADR-0017 and INV-27/INV-33.
