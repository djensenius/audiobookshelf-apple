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
participant awaits. A reconnect retains that snapshot. `ReadySession` carries
this provenance, not an invitation to obtain current permission later. The
manager mints a `ReaderContentSource` only if this original snapshot still matches
the actual account source and fence. No credential actor read/await is necessary
at mint time. A stale ready session cannot adopt new authority after a round trip,
credential replacement or failed lifecycle switch.

Each model captures one source, its exact original `EbookFileRequest`, and a fresh
book/open identity. Release permanently retires it before releasing the file;
model replacement releases the old model first. Closing explicitly releases
before dismissal. Same-book reopen gets a new source; late loads becoming ready
do not revive the old one. Ordinary file loading and progress stay independent.

A loaded model can admit an immutable `ReaderProvisionalText` only using its
original source. The fence's metadata check is the **ADMISSION/RETRIEVAL
linearization point**. Account revocation after that point cannot recall the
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
derived sources until a genuine new lifecycle session starts. This is fail-closed
for derived work only; it does not tear down ordinary offline reading or repair
unrelated account reconciliation policy.

## Validation

Package regressions exercise actual AccountManager controls, credential commit
boundaries, original model/source binding, pairing, release/reopen, refresh and
locked-Keychain reading. App tests exercise the production AccountSessionAdapter
with a held reconnect/direct round trip and failed routed switch. These use
generated values and fake transport/Keychain, not user content or live servers.
Exact-head hosted app execution remains required under #801; compilation alone is
not execution. Renderer/audio end-to-end validation is tracked separately.

## References

- [ADR 0009](0009-activation-fenced-expiry.md)
- #891: source-owned account/book lifetime
- #818/#803: extraction and follow-along, independent renderer/audio boundaries
