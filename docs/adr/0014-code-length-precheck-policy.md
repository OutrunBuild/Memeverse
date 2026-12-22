---
id: ADR-0014
title: No meaningless code-length presence prechecks
status: accepted
date: 2026-12-21
supersedes: []
superseded_by: []
---

# ADR-0014: No meaningless code-length presence prechecks

## Context

Contracts and deployment tooling often guard addresses with a code-length check — an `extcodesize` test such as `address.code.length == 0` — before calling them. The check only proves that *some* bytecode exists at the address. Every deployed contract passes it, including an unrelated contract, a proxy with different behavior, or a contract with the wrong interface or uninitialized state. It therefore cannot validate that the address is the intended contract, implements the expected interface, or holds correct state — whether the address was configured by an owner or operator, supplied by a user, discovered through an interface, loaded from storage, or validated before use in an initializer, constructor, admin setter, upgrade gate, router or facet check, or deployment-script readiness check. Address correctness is a manual and off-chain responsibility (deployment configuration, multisig review, real interface and state probes).

The check also rarely changes outcomes. When the next call requires return data, calling an address with no code fails closed already: the empty return data causes an ABI decode revert. Calling a codeless target from compiled code also reverts on the compiler-inserted existence check in the cases where it applies. A presence precheck that converts, renames, or moves such a revert into a custom error or an earlier revert adds no safety, but it adds maintenance surface: a custom error, an interface declaration, tests, and documentation entries that exist only to label the check. Because it looks like validation, it can also create false confidence about address correctness.

## Decision

The project forbids code-length presence prechecks whose only effect is to convert, rename, or move an already fail-closed empty-return, ABI-decode, or compiler-inserted existence revert into a custom error or an earlier revert. This applies to all addresses and across contracts and scripts, including user-supplied or interface-discovered addresses, configured dependencies, initializer and constructor preconditions, admin setters, upgrade gates, router and facet dependency checks, and deployment-script readiness checks that validate an address before use.

A code-length check is allowed only when one of these holds:

- Presence or absence changes a real control-flow branch, such as artifact reuse versus deployment, or salt-consumed, idempotency, or logging state detection.
- It prevents a proven silent success that the next operation would not catch, such as a clone or delegatecall to a codeless implementation, or ERC-20 empty-return semantics.
- It is a semantic presence gate where code presence itself is the enforced property, such as entrypoints restricted to deployed contract accounts, as distinct from validating that an address is the intended dependency.

Every allowed check requires explicit proof scoped to its category: for a real control-flow branch, a trace or regression test showing that observable control-flow or outcome differs when the check is removed; for silent-success prevention, a trace or regression test showing that removal permits a silent success the next operation would not catch (that is, the next operation does not already fail closed); for a semantic presence gate, a specification or test showing that code presence itself is the enforced property and that removal admits a disallowed caller or transaction. Without applicable proof, the check is omitted. When in doubt, omit it.

A narrowly allowed check may keep only the minimal revert or error and test justified by the proven behavior. No documentation entry exists solely to name a code-length check. Label-only checks must not be introduced, and their dedicated custom errors, interface declarations, tests, and documentation entries must not be added. Existing checks that are pure error-label or rename prechecks are removed when touching that code and are not reintroduced. Affected specification text is revised through the normal specification revision process; those specification revisions land in the same changeset as the code change that removes or narrows a check.

## Consequences

- Fewer code-length guards and fewer dedicated error surfaces, interface members, tests, and documentation entries.
- Misconfigured addresses still fail closed on the first call that requires return data and on compiler-inserted existence checks where applicable, via a bare revert rather than a named error; this is accepted because the name did not add validation.
- Address correctness remains a manual and off-chain verification step; reviewers and operators rely on deployment configuration, multisig review, and real interface or state probes instead of on-chain length checks.
- Proven behavioral gates remain: clone or delegatecall silent-success prevention, ERC-20 empty-return semantics, semantic entrypoint presence gates restricted to deployed contract accounts, and real control-flow state detection such as artifact reuse or salt consumption. Each is retained only while its proof requirement is satisfied.
- Existing label-only prechecks are removed as their surrounding code is touched, without reintroducing them in new work; affected specifications change in the same changeset.
- Scripts and deployment tooling do not gain readiness prechecks that only rename a revert; artifact-reuse, salt-consumption, and proven silent-success checks remain permitted.

## Alternatives considered

- Keep code-length prechecks for clearer revert messages: rejected because the clearer message renamed an already fail-closed failure while implying validation the check cannot provide.
- Allow code-length prechecks wherever they cost little gas: rejected because the cost is not gas but false confidence and permanent error, test, and documentation surface.
- Ban all code-length checks unconditionally: rejected because some checks change control flow, prevent silent success that the next call does not detect (such as a clone or delegatecall to a codeless implementation, or empty-return token semantics), or enforce a semantic presence property for an entrypoint. Each allowed check still requires explicit proof before it may stay.

## References

- [Architecture](../ARCHITECTURE.md)
- [Verification](../VERIFICATION.md)
