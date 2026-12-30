---
id: ADR-0006
title: Pack bounded referral amounts into one transient swap-context word
status: accepted
date: 2026-12-19
supersedes: []
superseded_by: []
---

# ADR-0006: Pack bounded referral amounts into one transient swap-context word

## Context

A hook swap splits across two PoolManager callbacks that cannot share memory, so the swap context is passed from the first callback to the second through EIP-1153 transient storage. A referral-aware swap additionally carries the referral rebate and discount amounts obtained from the referral registry so the second callback does not query the registry again.

Both amounts are bounded by the protocol fee on the two swap paths where the protocol fee is known in the first callback (each is at most the signed 128-bit maximum). On the other two paths, where the protocol fee becomes known only after the swap executes, the `rebate` and `discount` fields written into the first callback's packed word are zero (the second callback fetches the amounts from the registry there). The initial layout stored the six logical context fields in six full transient words, writing and reading the two referral words unconditionally on every public swap, which spends transient-store and transient-load gas even when both referral fields are zero. On the two paths that know the amounts only after the swap, the second callback still reads them from the registry, so the two zero words are pure overhead there as well; that path-dependent zero-access residual remains.

## Decision

Hold both bounded referral amounts in one transient word by packing the rebate into the high 128 bits and the discount into the low 128 bits, with checked narrowing when the word is written. The packing is lossless on the paths where the amounts are known in the first callback because both are bounded by the protocol fee and fit in 128 signed bits, and it is exact on the paths that write zero.

The six logical context fields and their semantics stay unchanged, as does the invariant that the next push unconditionally overwrites the slot before any read, so no stale-data safety property depends on the layout. The swap-context layout record in the architecture documentation is updated to the single packed referral word.

## Consequences

- One fewer transient store and one fewer transient load per public swap, a net saving slightly below 200 gas after the packing, unpacking, and masking operations.
- Settlement semantics, logical context fields, and the stale-overwrite safety invariant are unchanged.
- The write path adds an explicit bounds check on the two referral fields before packing, and the read path restores them by shifting and masking the packed word.
- The residual on the two paths that know the referral amounts only after the swap remains as a single packed slot written in the first callback (`beforeSwap`) and read in the second callback (`afterSwap`) instead of two.
- The architecture documentation records the packed representation as the current layout.

## Alternatives considered

- **Keep two full transient words.** Rejected: it is the deterministic status quo that pays transient-opcode gas on every public swap for two bounded values that can share one word.
- **Skip the packed referral word on the two paths that know the amounts only after the swap.** Rejected for now: skipping requires a carry predicate or flag consistent across both callbacks and changes what the stale-overwrite invariant must cover, for only about 200 gas on two of the four paths.
- **Pack the referral fields into existing fee or target words.** Rejected: it couples unrelated fields and expands the encoding and decoding surface for a marginal gas saving.
- **Re-query the referral registry in the second callback.** Rejected: the referral specification requires exactly one registry call per swap and forbids re-querying the registry after the swap.

## References

- [docs/ARCHITECTURE.md](../ARCHITECTURE.md#4-transient-storage-eip-1153-在-hook-swap-流程中的使用) §4 for the swap transient-storage layout.
- [docs/spec/referral/README.md](../spec/referral/README.md#92-四路径表) §9.2 for referral settlement timing and the requirement that the second callback does not re-query the registry.
