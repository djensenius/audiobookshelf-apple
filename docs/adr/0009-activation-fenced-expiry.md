# 0009. Activation-fenced in-client expiry

- Status: Accepted
- Date: 2026-12-13
- Issue: #832

## Context

Credential generations distinguish sign-ins, not repeated activations of the same
saved session. A held refresh rejection from A can otherwise expire A after an
A → B → A round trip. Failed lifecycle switches also end and restart a session
without changing the manager's active connection or client.

## Decision drivers

- Atomically reject stale expiry without losing successful token rotations.
- Preserve shared refresh serialization, passive clients and same-session reconnect.
- Keep synchronous lifecycle revocation free of I/O and callback dependencies.

## Options considered

### Credential-only or MainActor advisory checks

These cannot distinguish reactivation or atomically protect credential mutation.

### Activation epochs at the credential commit boundary

A per-connection mutex orders synchronous revocation against the expiry memory
commit. Immutable request epochs do not split shared refresh flights. This adds
an explicit revoked-producer result and bounded fresh-flight recovery.

## Decision

Use activation epochs in addition to credential generation and pair comparisons.
Bump epochs synchronously when lifecycle teardown begins and whenever the manager
changes active connection ID (both the departing and arriving connections). Do
not bump for a same-session reconnect or client replacement alone.

Capture the epoch with a request's first snapshot; never replace that request's
authority on later reads. Exclude epochs from refresh and receipt cache keys.
Expiry checks epoch, generation and pair and clears memory/marks proof under the
fence lock. Successful token swaps remain generation/pair guarded, not epoch
guarded. No I/O, await, registry lock or callback runs under the fence lock.
The proof uses an atomic flag, not another mutex.

Before entering the fence, temporarily deny transcript-writer authorization via
the existing registry mutation guard. On committed expiry retire that authority
before reopening the guard. Thus no previously issued permit remains authorized
after memory clears. Registry and fence locks are never nested. Revoked or
non-current expiry merely ends the temporary denial without retirement.

Persist a committed clear synchronously after unlocking, before awaiting its
existing generation-bound expiry callback. Preserve that callback and failed-clear
marker compensation even if activation is revoked after the memory commit; the
credential really expired. Do not wait for callback settlement when admitting
another activation. A restart over truly cleared credentials must become signed
out; a new sign-in remains protected by credential generation.

A revoked refresh producer is not current expiry proof. A current waiter may
retry one new shared flight after the rejected flight unregisters. A revoked
waiter, or a second revoked producer, cancels. Never relabel a producer's rejection
with a joiner's epoch.

## Consequences

The fence is bounded process-local metadata, not persisted request provenance.
External bearer-only playback/download/ebook recovery still acquires its epoch
when recovery is called, not when its original request was sent; #830 remains
open. Already-sent network work cannot be recalled. This does not fix #802's
pending-sign-in header/token consistency issue or change expiry UX.

## Validation

Deterministic package regressions cover reactivation, failed switch/rebind, local
and provider flight joins, rotation, passive expiry, cancellation, bounded fresh
retry and failed-clear compensation. A hosted app test exercises the production
adapter forward; its execution uses exact-head hosted CI under #801 rather than
the broken local hosted harness. Exact-head review and required repository gates
remain necessary; design acceptance alone is not execution evidence.

## References

- #832: in-client activation-scoped rejection fence
- #830: remaining external request provenance and restart scope
- [Architecture](../architecture.md)
