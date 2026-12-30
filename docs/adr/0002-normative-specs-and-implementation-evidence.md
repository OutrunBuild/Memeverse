---
id: ADR-0002
title: Normative specs and implementation evidence
status: accepted
date: 2026-12-19
supersedes: []
superseded_by: []
---

# ADR-0002: Normative specs and implementation evidence

## Context

Product Truth documents must state what the protocol is required to do, while implementation files, tests, CI, gate output, and deployment artifacts show what currently exists. Earlier documents mixed the two by attaching inline evidence labels to prose claims and treating a resolvable code symbol as written proof of a statement. That practice duplicated verification results, rotted when symbols moved, and blurred the difference between a normative rule and an observed fact. It also created a second manual evidence channel outside the gate and review process.

RFC 2119 and RFC 8174 provide a well-understood vocabulary for requirements. The repository also already has a fail-closed anchor checker that can verify whether code references used by documentation resolve.

## Decision

Product Truth documents are normative by default. Statements of requirement use RFC 2119 / RFC 8174 uppercase normative keywords (`MUST`, `MUST NOT`, `SHOULD`, `SHOULD NOT`, `MAY`) where the obligation strength matters. Lowercase uses are descriptive. Explanations that are not requirements are marked as context or rationale so readers can distinguish normative rules from background. A rule is changed only through the Product Truth revision process in [ADR-0001](0001-truth-source-and-conformance-model.md), never by editing implementation to contradict it silently.

Inline code-proven evidence labels in documentation are abolished. Implementation facts belong to the Implementation Evidence layer described in [docs/IMPLEMENTATION_EVIDENCE.md](../IMPLEMENTATION_EVIDENCE.md): source code, tests, gate and CI output, and deployment artifacts. Product Truth prose states the requirement and may point to implementation locations for traceability, but it does not carry hand-maintained proof labels or claim that a symbol reference proves behavior.

A code anchor reference in a Product Truth document (a source filename with a member symbol) is a **traceability link only**. The spec-anchor checker validates that referenced files and symbols resolve, using these rules:

- Resolution is fail-closed. Absolute paths, `..` traversal, unknown files, and unresolved symbols are violations, never silent passes.
- External dependencies are handled only through a narrow policy allowlist (`orchestration_rules.spec_anchors.external_allowlist`); allowlisted external files are acknowledged, not treated as current local evidence.
- Symbols resolve in the referenced file or its import closure (relative imports, `remappings.txt` prefixes, and the required library fallback). There is no global repository or test-file fallback. Test and invariant anchors in test files require a matching `function` declaration.
- The baseline (schema version 2) is a reviewed snapshot containing only `unresolved_anchors` for pre-existing unresolved references. It has no paragraph, block, or label exemptions. Baseline changes are reviewed configuration changes and may only shrink the legacy set; verify mode applies a growth guard that compares against `HEAD` and emits a blocking `spec_baseline_growth` finding when new unresolved anchors are added without explicit approval (`SPEC_BASELINE_GROWTH_APPROVED=1`).

Resolvability is not semantic proof. The checker proves only that a referenced file exists and that a symbol or test declaration resolves under the import rules. It cannot establish that the code satisfies the normative sentence, that an invariant holds, or that behavior matches the approved revision. Those claims require tests, `spec-reviewer` review, and code review. A passing anchor check is necessary traceability hygiene, not a conformance verdict.

This traceability mechanism applies to Product Truth documents. ADRs are Decision-layer records, not specifications, and their bodies must not reference implementation code; their references stay within documentation under `docs/` and other ADRs.

## Consequences

- Product Truth documents remain readable as normative requirements without embedded evidence bookkeeping.
- Implementation evidence has one authoritative home and is produced by code, tests, CI, gate records, and deployment output rather than maintained manually in prose.
- Broken code links in normative documents fail closed in verification instead of becoming stale footnotes; legacy unresolved anchors are visible and may only shrink.
- Reviewers no longer rely on a green label in a document; they inspect tests, gate results, and implementation semantics.
- Normative language obligations are explicit and standard, making rules easier to test and review.
- ADR prose stays at the decision level and points to documentation and other ADRs rather than implementation code, keeping decisions separate from implementation evidence.

## Alternatives considered

- **Keep inline proof labels.** Rejected because they duplicate machine evidence, go stale, and invite readers to treat a tag as proof.
- **Treat anchor resolution as proof of behavior.** Rejected because a parser can prove existence and lexical or import resolution, not semantics.
- **Unchecked documentation links.** Rejected because broken references quietly mislead readers and hide refactors.
- **Allow a broad library-wide symbol fallback.** Rejected because it can resolve an unrelated declaration and hide breakage; import-closure resolution stays honest and fail-closed.
- **Allow ADR bodies to carry code anchors for traceability.** Rejected because ADRs are decision records, not a specification or evidence layer, and code-level references couple decisions to implementation details.

## References

- [docs/ARCHITECTURE.md](../ARCHITECTURE.md#2-文档分层与真源规则) §2 for the layer model and conflict state machine.
- [docs/IMPLEMENTATION_EVIDENCE.md](../IMPLEMENTATION_EVIDENCE.md) for the evidence layer and entrypoints.
- [docs/VERIFICATION.md](../VERIFICATION.md) for gate, checker, and baseline behavior.
- [docs/TRACEABILITY.md](../TRACEABILITY.md) for checker and baseline locations.
- [ADR-0001](0001-truth-source-and-conformance-model.md) for conformance resolution.
