# ADR 0018: Trust one revocable router for Credit entry and preorder

- Status: accepted
- Date: 2026-12-26

## Context

[ADR 0017](0017-genesis-credit-sink-only.md) restricts transfers to paths involving a sink and binds the direct POLend entry to the holder. A router cannot collect Credit from a holder without becoming a sink. Calling the direct entry with that holder as beneficiary also fails its caller check. Splitting the transaction would let the first leg succeed even if the preorder failed.

## Decision

Keep the direct entry self-only. Allow the POLend owner to name one `creditRouter` for `leveragedGenesisWithCreditFor`, replace it or clear it. The address defaults to zero, which disables forwarding. This extends ADR 0017 only for the identity of the immediate caller. The holder still funds their own position, and the sink, claim, bridge and refund rules remain in force.

OutrunRouter exposes two dedicated combinations, one for a uAsset preorder and one for a PSM preorder. Both pass their caller as the user on both legs. POLend pulls Credit directly from that user under their POLend allowance. The router must never be a Credit sink. The Launcher checks preorder capacity after the debt update and credits the uAsset amount or the net PSM output. Failure of either leg reverts both.

## Consequences

POLend authenticates the router address but cannot verify the outer caller's intent. A misconfigured or malicious router can use an existing POLend allowance to open a position for the holder in an eligible market. Before enabling it, verify its code, administrative controls, both directions of the POLend binding, the common Launcher and the absence of arbitrary forwarding. Revoking the router stops further forwarding and leaves user allowances and existing positions intact.

Users approve POLend for Credit and the router separately for any preorder ERC20. Clients must migrate from the old `FundSource.Credit = 3` encoding to the dedicated calls. Indexers can keep attributing Credit to the event's equal payer and user fields.

## Alternatives considered

Per-order signatures could let POLend verify the user's choice of market and amount independently of the router. They would require another signing step, replay protection and support for contract wallets. The approved design accepts the bounded router trust described above to preserve the single-call flow. Registering the router as a sink would expand Credit custody and still leave the direct caller check unsatisfied.
