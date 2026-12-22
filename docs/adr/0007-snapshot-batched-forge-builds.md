---
id: ADR-0007
title: Snapshot-batched serialized forge builds
status: accepted
date: 2026-12-20
supersedes: []
superseded_by: []
---

# ADR-0007: Snapshot-batched serialized forge builds

## Context

Multiple sessions share one worktree and one build cache. Compile-capable forge invocations serialize on a per-user lock because a via_ir full rebuild takes 12-15 minutes and concurrent compiles corrupt the cache.

In the current design each queued invocation waits for the lock and then runs forge in the live worktree. Edits that arrive during a 12-15 minute compile make that compile stale, so the next waiter recompiles and the chain repeats while sessions arrive minutes apart. A time-based debounce of 1-2 seconds is ineffective at bridging that multi-minute compile window. Tests also run in the live worktree, which can change underneath them.

## Decision

Replace the per-waiter compile queue with a snapshot-batched single-flight workflow:

- Each wrapper invocation enqueues a request in shared state. Each repository root has one atomic non-blocking OS lock that elects the coordinator: exactly one queued process acquires it, coordinates one batch, then releases it. The lock is automatically released on process exit, so a stale lock cannot persist. If the coordinator dies mid-compile, another waiting requester is elected, any requests that did not receive a result are retaken in a new batch, and orphan snapshots without live references are cleaned by later cleanup.
- The coordinator captures the pending request set immediately before creating the batch snapshot. Requests arriving after that capture go to the next batch. The next batch starts when the lock is free and at least one pending request exists. Pending requests are not pinned to historical snapshots; they are served by the batch compiled from the current snapshot captured at the start of that batch, and the requests captured in that batch share the batch's single compile result.
- The snapshot includes the source, test, script, and documentation input trees plus project build configuration, remapping, and environment files. Dependency library inputs are copied into the snapshot as a frozen dependency library tree instead of linking the live dependency tree: all files are copied with relative paths preserved, symlinked file contents are resolved by copy, symlinked directories are not followed, and caches and VCS metadata are skipped. The copied build cache's absolute snapshot and repository-root remapping paths are rewritten to the new snapshot before compilation or tests. The snapshot excludes VCS metadata, build outputs, caches, harness scratch and state, and workspace-local ignored artifacts.
- The snapshot copy is verified by re-hashing that same input set against the live tree. Snapshot-copy retries are bounded (up to 20 attempts with short backoff); if the copy remains unstable, the affected batch requests fail with a clear compile or copy error and all locks are released. There is no indefinite retry and no live-tree fallback in the batch path.
- The input fingerprint hashes Solidity inputs, project build configuration, remapping, the environment file when present, and the frozen dependency library tree contents by relative path and content. The compile identity adds only compile-relevant environment variables from an allowlist and the resolved compiler binary identity (path, size, modification time); runtime test settings such as fuzz runs or verbosity do not split batches or retained keys, and tests inherit the caller's runtime environment. Retention is per compile identity and fingerprint key: only the latest successful snapshot is retained, plus every snapshot that currently has at least one active reference. Reuse is keyed on the verified batch snapshot fingerprint, not on each request's live fingerprint: pending requests in a batch share one compile result, either a fresh compile or the retained latest snapshot when the batch snapshot fingerprint equals it, so a batch performs at most one compile and zero compiles on reuse; any older or evicted fingerprint is recompiled. Snapshots without live references that are not the retained latest snapshot are cleaned up, along with dead-pid pending requests and logs older than seven days.
- Edits made during a compile are not mixed into that compile; they accumulate into exactly one next batch snapshot rather than one compile per waiting session.
- Batch compilation runs only in the coordinator under the global compile lock; the live-tree exclusive path also holds the same global compile lock while compiling, and both inherit the compile lock descriptor into child compiler and lint processes so killing the wrapper cannot release the lock while a child still runs. Classification is conservative and allowlist-based: test invocations are batchable only when every argument is a known test-selection or reporting flag; unknown flags, positional arguments, help or version requests, compile-affecting flags (profile, optimizer, via-ir, evm version, extra outputs, build or cache roots, library selection, force, uncached or compiler-selection switches), and build or compile invocations carrying arguments beyond lint suppression use the serialized live-tree path. A non-empty layout override environment or the same keys in the repository environment file also force the serialized live-tree path. On a fresh snapshot the coordinator seeds build outputs and caches from the retained latest snapshot for that compile identity, or from the main worktree on first run; seeding copies build outputs excluding historical or unreferenced build-info and temporary build artifacts, then seeds only the build-info files referenced by the copied incremental cache by hardlink or copy, avoiding duplicate multi-gigabyte artifact state; a cache-valid seeded snapshot may skip compilation only when every referenced build-info file and artifact is present; seed copy failures fail the batch rather than silently skipping compilation. All compile-capable or list operations invoked by automation must go through the wrapper.
- All requests in a batch share one compile result: either a fresh compile or the retained latest snapshot when the batch snapshot fingerprint equals it. Only successful batch compiles publish build-info artifacts into the main worktree, under the same global compile lock. Publication adds or atomically replaces same-named build-info files. Successful builds prune stale build-information artifacts to the compiler-cache-referenced set plus the newest run, removing orphan temporary artifacts so storage remains bounded; failed compiles publish nothing, and metadata or retained-latest records are not written when the snapshot has neither build-info artifacts nor a valid cached artifact state. Published build-info is accompanied by a metadata record carrying the source fingerprint, content fingerprint, compile fingerprint, and snapshot identity. Downstream freshness checkers compare a freshly computed live source fingerprint with the recorded source fingerprint, fall back to modification-time checks when metadata is absent or invalid, and after a triggered build re-verify that the metadata fingerprint matches the fresh live fingerprint and that a newest build-info exists, failing closed on concurrent edits. Successful live-tree compiles also refresh the main-worktree metadata record without replacing the retained latest snapshot. Cleanup bounds wrapper state: dead-pid pending requests are removed, logs older than seven days are deleted, and the lock base must be a real directory owned by the current user with restrictive permissions.
- Tests for a request execute only after its compiled snapshot is ready and run inside that frozen snapshot, never in the moving worktree. Tests use per-user shared execution slots (capacity two, the same concurrency as before), independent of the global compile lock. A test request holds a snapshot reference from result handoff until its test process exits; references combine an OS file lock with the owner process id, and the reference lock descriptor plus the execution-slot descriptor are inherited by the test child, so a crashed or killed wrapper leaves the reference live while a child still runs and later cleanup reclaims only dead unreferenced snapshots. Cleanup skips snapshots with live references or the retained latest snapshot. Crash-left references are reclaimed when the owner process no longer exists and no child holds the inherited lock.

## Consequences

- N queued sessions editing during a compile yield at most one extra compile.
- Dirty source state that arrives before a snapshot capture is included in that batch; requests arriving after the capture wait for the next batch.
- Identical-state requests compile zero extra times.
- Tests are reproducible against their snapshot.
- No time debounce is required.
- Disk usage holds the persistent latest snapshot per compiler configuration plus snapshots with active references; unreferenced non-latest snapshots are cleaned up.
- A compile per new snapshot may be cold compared with an incremental live cache.
- Snapshot copy verification can retry under continuous edits but is bounded; persistent instability fails affected requests with a compile or copy error and releases locks.
- Seed or artifact copy failures fail the affected batch instead of silently treating a snapshot as reusable.
- Requests whose snapshot fails to compile all receive the compile failure log, and no build-info is published.
- A coordinator crash releases the OS lock, elects a waiting requester, retakes requests without results into a new batch, and leaves only orphan snapshots that later cleanup reclaims.
- Test execution concurrency remains two per-user slots, independent of compile serialization.
- Inherited lock descriptors keep compile and test locks held while a child process still runs, even if its wrapper is killed.
- Metadata-based freshness detects source drift beyond the covered compile inputs and fails closed when source edits race a triggered build.
- Wrapper state remains bounded: dead pending requests and old logs are reclaimed and the lock base must be a real user-owned directory with restrictive permissions.
- Build-info publication is atomic per same-named file, and successful builds prune stale build-information artifacts to the compiler-cache-referenced set plus the newest run, keeping generated storage bounded.

## Alternatives considered

- **Time-based debounce of 1-2 seconds.** Rejected because it does not bridge a multi-minute compile window; sessions arriving minutes apart still queue stale rebuilds.
- **Per-waiter lock queue (current behavior).** Rejected because it chains stale rebuilds: every edit during a compile forces the next waiter to recompile from scratch.
- **Per-session isolated worktrees.** Rejected because it duplicates full builds and loses the shared edit context.
- **Long-lived build daemon.** Rejected for now because an inline elected coordinator provides the same batch and snapshot semantics without daemon lifecycle management.
- **Freezing edits during compile.** Rejected because it blocks coding for 12-15 minutes.
- **Fixed long quiescence wait.** Rejected because latency becomes unpredictable and the wait cannot know whether active editors exist.

## References

- [docs/VERIFICATION.md](../VERIFICATION.md) for verification profiles and gate evidence behavior.
- [docs/ARCHITECTURE.md](../ARCHITECTURE.md) for the truth model, document layering, and ADR governance.
