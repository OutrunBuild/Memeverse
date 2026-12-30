---
id: ADR-0011
title: Shared discount-landing transform for settlement math
status: accepted
date: 2026-12-20
supersedes: []
superseded_by: []
---

# ADR-0011: Shared discount-landing transform for settlement math

## Context

A referral discount is learned only after an undiscounted settlement plan or final settlement has already yielded the gross protocol fee. Applying the discount changes only a few fields of that result and validates the discount amount against the protocol fee. Re-running full pure settlement derivation solely to land the discount repeats deterministic arithmetic on a public swap path and invites duplicated discount-landing logic across execution and quote call sites.

Product requirements state that execution and quote share one settlement math and must not duplicate fee formulas. The discount is landed at several places in the swap flow, so leaving each site responsible for its own derivation risks divergence between paths.

## Decision

Centralize discount landing in one shared pure transform that covers both the settlement plan and the final settlement. The full-derivation entry points and all execution and quote call sites delegate to that shared transform; callers that already hold an undiscounted result apply the transform instead of re-deriving the whole plan or settlement.

The shared transform preserves discount-versus-protocol-fee validation, path-specific field adjustments, the zero-amount early return, and the existing derivation entry points used for canonical full derivation. Quote paths whose discounted core target changes still derive their final settlement from the discounted curve rather than from the undiscounted result.

## Consequences

- Discounted swaps avoid small repeated wide multiply and divide work on the public swap path.
- Behavior, revert semantics, events, and invariants are unchanged; the change is a behavior-preserving implementation refinement.
- The shared-math single-source requirement is preserved because discount landing has one implementation shared by execution and quote paths.
- The architecture, referral specification, and implementation-map descriptions are updated to describe the shared transform accurately.

## Alternatives considered

- **Inline field updates at each call site.** Rejected because it duplicates discount validation and landing across execution and quote paths, creates drift risk, and violates the shared-math requirement.
- **Query the registry before deriving and derive once.** Rejected because on two of the four paths the protocol fee is known only from the post-swap realized settlement, so this would require duplicating fee derivation and changing external call ordering.
- **Keep full re-derivation at each discounted call site.** Rejected because it performs redundant pure math on every discounted swap.

## References

- [docs/ARCHITECTURE.md](../ARCHITECTURE.md#44-当前完整流程) §4.4.
- [docs/spec/referral/README.md](../spec/referral/README.md#92-四路径表) §9.2–§9.3.
