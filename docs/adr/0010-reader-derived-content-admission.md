# 0010. Source-owned reader derived-content admission

- Status: Accepted
- Date: 2026-12-13
- Issue: #891

## Context

Lifecycle observation can coalesce direct account B → A → B while a reconnect
participant is held. The original `ReadySession` can still compare equal. A
credential writer permit can also remain valid for an inactive saved account.
Neither is source-owned permission to deliver derived reader content.

Ordinary reading, including downloaded books with unavailable credential proof,
must not depend on permission to derive content. Renderer visibility, actual file
identity and audio/narration evidence are separate requirements (#818/#803).

## Decision drivers

- Reject stale originating work despite coalesced observation and early expiry.
- Reuse ADR 0009's account activation fence without changing HTTP authority.
- Revoke a book synchronously when its model is released or replaced.
- Define admission precisely without promising recall of historical copies.

## Options considered

### Credential permits or readiness equality alone

These miss active-account departure, coalesced round trips, or expiry before its
MainActor callback. A MainActor check before an actor await has the same gap.

### Callback-based publication under an authority lock

This couples account revocation to arbitrary reentrant/UI code and is rejected.

### Source-owned metadata admission

Use the existing activation mutex as the account linearization point. Keep book
retirement and reader/pairing operations on MainActor, with no callbacks or I/O
under the mutex.

## Decision

Credential actors publish the persisted opaque session identity in their existing
activation fence. Unknown or missing proof denies derived admission. Successful
sign-in/replacement publishes a new identity; signout/removal withdraw it. Expiry
withdraws it in the same critical section that clears credential memory, before
persistence or the MainActor callback. Legacy identity migration publishes proof
only after persistence succeeds. Failed writes that preserve the old credential
memory preserve its proof. Token rotation does not change identity or epoch.

The production account adapter supplies a snapshot at lifecycle **start**, before
participant awaits. Its fence/epoch anchor is immutable, including across
reconnect. Ordinary `ReadySession` equality and hashing depend only on account
and lifecycle session ID, not reader proof; ConnectBackend and account actions
are not invalidated by a derived-only proof change.

`SessionLifecycle.readerContentReadiness` supplies a separate derived-specific
key. A NEW positive projection may use fresh persisted proof only if the actual
live account matches by exact UTF-8 and the current fence/epoch exactly matches
the immutable lifecycle-start anchor. This permits same-source unlock, late
legacy migration or same-account reauthentication without upgrading old captured
ReadySession values or sources. Departure, ABA and lifecycle teardown change the
epoch, so this projection cannot revive a stale lifecycle. The manager factory
validates the supplied snapshot; it never reacquires permission on its behalf.
No credential actor read/await is necessary at mint time.

The app passes derived readiness explicitly to ReaderContainer, separately from
ordinary file/client/progress model identity. An early/restored reader with no
source can bind a NEW source on a trusted readiness change without rebuilding its
ordinary model, releasing its file or resetting progress. Each replacement
retires the old source and gets a new book/open UUID for the exact original
`EbookFileRequest`. A load/extraction completion is not a new binding intent and
must retain its captured origin, never call the factory again.

Release permanently retires derived work before releasing the file; ordinary
model replacement releases the old model first. Explicit Close only permanently
closes derived intent, retaining the file pin until onDisappear. Both the model's
closed-derived flag and the container's closing flag prevent readiness-driven
rearm during dismissal, even if an ordinary model replacement is queued.
Same-book reopen gets a new source; late loads becoming ready do not revive the
old one. Ordinary file loading and progress stay independent.

A loaded model can admit an immutable `ReaderProvisionalText` only using the
current binding and the request's originally captured source. The fence's
metadata check is the **ADMISSION/RETRIEVAL linearization point**. Account revocation after that point cannot recall the
already admitted historical value; every future access through the model needs
another admission. A successful pairing operation has the same admission
semantics. It is not a reusable permission for later highlight, seek or display.
No asynchronous work, user closure, UI callback, I/O or other lock acquisition is
added inside the account mutex.

Pairing checks source lifetime on every operation and rejects a different ebook
item ID using exact UTF-8 comparison. Opaque `ebookSourceID` and revision evidence
remain caller assertions: an ino, cache version, primary-file request or matching
item ID does not establish actual byte identity. This change resolves no file-ID
namespace equivalence and supplies no `.verified` evidence.

## Consequences

Already returned historical strings and already displayed pixels are not erased
instantaneously. Later presentation/seek needs fresh source/book admission plus
its own atomic renderer/audio validation. No production extraction, highlighting,
source identity, sandbox, DOM visibility or narration guarantee is enabled here.

A coalesced departure can leave an old lifecycle session ready but unable to mint
derived sources until a genuine new lifecycle session starts. A proof-only
transition within the same source epoch does not have this permanent denial:
locked-launch unlock/reconnect, late legacy migration and same-account reauth can
produce new derived readiness while old leases remain invalid. Token-only legacy
migration does not itself notify MainActor/SwiftUI; an existing source-less model
waits for a later legitimate state/client/readiness event to rebind. This is an
explicit liveness limitation, not instantaneous proof publication to the UI.
Unknown proof and expired/absent credentials continue to deny derived work.
These rules do not tear down ordinary offline reading or repair unrelated
account reconciliation policy.

Reconnects that publish `.restoring` temporarily make derived readiness nil.
The view retires its binding and later mints a new open UUID, even if credential
proof and epoch are unchanged. Ordinary reading is unaffected, but future
pairing/follow-along consumers must expect in-flight derived work to be cancelled
and confirmations to belong to the replacement binding. This conservative churn
is intentional here, not a guarantee of derived continuity across reconnect.

`ReaderProvisionalText` deliberately has no Equatable conformance: Unicode
canonical equality of strings or file requests must not be mistaken for exact
UTF-8/UTF-16 or byte-source equivalence by a later CFI consumer.

## Validation

Package regressions exercise actual AccountManager controls, credential commit
boundaries, original model/source binding, Close/file-pin ordering, late-readiness
rebind without ordinary reload, pairing, release/reopen, refresh, locked-Keychain
downloaded reading, same-epoch unlock/legacy/reauth recovery, and ordinary
ReadySession equality/hash stability. App tests exercise the production
AccountSessionAdapter with a held reconnect/direct round trip, same-account
reauthentication and failed routed switch. These use
generated values and fake transport/Keychain, not user content or live servers.
Exact-head hosted app execution remains required under #801; compilation alone is
not execution. Renderer/audio end-to-end validation is tracked separately.

## References

- [ADR 0009](0009-activation-fenced-expiry.md)
- #891: source-owned account/book lifetime
- #818/#803: extraction and follow-along, independent renderer/audio boundaries

The separate consent/renderer contract under review is recorded in
[ADR 0011](0011-consented-section-preparation.md); it does not upgrade this ADR's
metadata admission into renderer or later-use authority.
