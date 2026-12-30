---
id: ADR-0001
title: Four-plane truth model and conformance resolution
status: accepted
date: 2026-12-19
supersedes: []
superseded_by: []
---

# ADR-0001: Four-plane truth model and conformance resolution

## Context

Memeverse routes repository work through a policy and gate harness while separating normative product intent from the source code that implements it. Competing statements in source comments, specification prose, workflow instructions, and ad hoc review notes could each be cited as the authority for behavior. That ambiguity allowed stale prose or accidental implementation drift to silently redefine product semantics.

The repository needs a model that answers four distinct questions without conflating their authority:

- How work must be routed, reviewed, verified, and blocked.
- What the approved protocol is supposed to do.
- What the current implementation and verification runs actually demonstrate.
- Who authorized an intended change, and through which revision.

## Decision

Memeverse recognizes four truth planes with authority scoped by question domain:

1. **Harness Contract** — process, routing, review, verification, and blocking rules. This includes `AGENTS.md`, `.harness/**` (policy, schemas, runtime, baselines), harness gate and checker tooling, workflow and hook configuration, and harness-facing documents such as [docs/TRACEABILITY.md](../TRACEABILITY.md), [docs/VERIFICATION.md](../VERIFICATION.md), and [docs/SECURITY_AND_APPROVALS.md](../SECURITY_AND_APPROVALS.md). Machine truth for classification and verification is `.harness/policy.json` and the verification record emitted by the gate.
2. **Product Truth** — the approved revision of what the protocol should do. It comprises `docs/spec/**` and the product root documents `docs/ARCHITECTURE.md`, `docs/GLOSSARY.md`, `docs/implementation-map.md`, and `docs/operations.md`. Product Truth is the normative should-be source for product behavior.
3. **Implementation Evidence** — what is actually implemented and reproducibly observed: source code, tests, deployment scripts outside the harness, gate and CI results, and deployment artifacts. It is evidence of the as-built system, never a second source of normative truth on its own.
4. **Decision** — explicit human intent or an approved plan, recorded through the harness authorization-evidence protocol. A Decision can change Product Truth only through a normative spec revision; it never directly governs runtime behavior and never bypasses the Harness Contract. Architecture decisions are additionally recorded as ADRs in the Git-tracked `docs/adr/` store (`local_only: false`, shared with the code history, CI, and external audits; ADRs may cite code per [docs/spec/README.md §4](../spec/README.md#4-规范语言与代码引用约定), [docs/ARCHITECTURE.md §2.4](../ARCHITECTURE.md#24-架构决策记录adr), and [docs/adr/README.md](README.md)).

Product Truth is the normative reference for the should-be system. A semantic mismatch between an approved Product Truth rule and the implementation is a **conformance failure**. There is no automatic resolution rule: neither "spec wins" nor "source wins". On discovery, work stops (fail-closed), the conformance failure is recorded in the authorization-evidence or doc-round record, and resolution follows one of exactly two legal exits:

1. **Conform the implementation**: change implementation code, tests, and related artifacts so they satisfy the current approved Product Truth.
2. **Revise Product Truth**: record a Decision that changes intent, revise the affected normative specs, obtain `spec-reviewer` approval, and land the corresponding implementation changes in the same changeset.

The gate automatically blocks its machine-checkable subset (for example unresolved spec anchors, missing spec ownership, and baseline growth), but it does not adjudicate semantic disagreement. Semantic conformance is discovered and enforced through dispatch, spec review, and code review.

ADRs are part of this Decision layer and the harness record. They explain architectural choices and constraints; they do not replace Product Truth specifications or become behavioral authority without the spec revision process above.

## Consequences

- Routing and verification questions are answered by the Harness Contract, behavior questions by Product Truth, current-state questions by Implementation Evidence, and intent changes by Decision records.
- Conflicting spec and code cannot be settled by citation alone; one of the two legal exits must be exercised and recorded.
- Normative spec changes and implementation changes travel in the same changeset, with doc-round accounting and `spec-reviewer` approval.
- The gate remains conservative and deterministic: it blocks what it can parse and verify, and reports residual semantic risk to reviewers rather than guessing.
- Teams pay an explicit cost for documentation, decision records, and review discipline, in exchange for auditable intent and safer upgrades of a pre-deployment protocol suite.
- ADRs make architectural decisions durable and reviewable in the repository, but an accepted ADR is not itself a Product Truth specification; the Git-tracked `docs/adr/` store travels with the code history, CI, and external audits (`local_only: false`), and ADRs may cite code (files, paths, contracts, scripts, symbols) while one-way open-source containment keeps Solidity comments and strings free of `docs/` and ADR references.

## Alternatives considered

- **Spec-first precedence.** Treating documentation as an unconditional override would let stale or incorrect prose mask implementation behavior and would remove the obligation to validate the spec against reality.
- **Source-first precedence.** Treating current code as authoritative would let untested or accidental behavior silently become product semantics.
- **Single combined source of truth.** Embedding normative rules and implementation proof in one artifact or in source comments conflates intent with evidence and creates a second, drifting record.
- **Unchecked human governance.** Relying only on reviewer memory without a policy, gate, or decision record would make exemptions and conflicts untraceable.

## References

- [docs/ARCHITECTURE.md](../ARCHITECTURE.md#2-文档分层与真源规则) §2 for the canonical layering definitions.
- [docs/VERIFICATION.md](../VERIFICATION.md) for gate profiles and verification semantics.
- [docs/TRACEABILITY.md](../TRACEABILITY.md) for control-file and artifact locations.
- [ADR-0002](0002-normative-specs-and-implementation-evidence.md) for normative spec language and anchor validation.
