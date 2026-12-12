# Transcript retention catalog boundary

This private metadata primitive is **not logout protection**. It is not connected to
credentials, sign-in, readers, transcript storage, deletion or a user interface. It does
not delete files or change authentication. Future integration must bind every transition
to the accepted credential operation, deny delivery immediately on retirement/recovery,
coordinate actual readers and writers, retire the separate epoch journal, and retry
cleanup independently of sign-in and playback.

The account key is the first 128 bits of SHA-256 over a length-delimited
`ServerAddress.description` and server user ID, each in Unicode canonical precomposition,
matching Swift `String` canonical-equivalence semantics in the existing `ServerLogin`
natural key even after a connection row is removed. Changing server addresses changes the
key, as it does for existing connections. This is a collision-resistant pseudonym, not
encryption or authentication; a guessable server/user pair may be guessed from its hash.
Random epoch UUIDs must not be reused. The reservation nonce is deterministically
derived from the account and epoch; it is opaque metadata, not a secret.

One protected journal contains account-to-current-epoch pointers and permanent
epoch-to-account retirement markers. Replacement compares the exact previous pointer and
requires its marker. Retirement compares the current pointer and writes the marker in one
transaction. Activation also requires an observation of the empty or retired state at
the current catalog revision; an observation taken before retirement cannot authorize
reentry afterward. A stale retirement cannot affect a replacement. A pending cleanup page
enumerates markers even after the connection row disappears. Explicit cleanup completion
records a separate marker and never removes the retirement marker. The caller must only
record completion after positively proving the exact old epoch drained and its data
deleted; this primitive cannot establish that proof. A failed or ambiguous operation
must not be treated as success. Pages are bounded and tied to a recovery generation and
revision; mutation requires restarting enumeration. An active pointer does not prove that
the separate epoch journal or any candidate exists; later integration must establish that
authority independently before exposing data.

Active-pointer pages permit bounded discovery of possible orphaned work after a connection
row disappears. They exclude pointers with retirement markers; pending-retirement pages
are separate. Either enumeration can return an empty page with a continuation. A mutation
invalidates its cursor, so restart and revalidate each result rather than combining scans
as an atomic snapshot. Enumeration cannot find an epoch never recorded in the catalog or
repair lost catalog authority. In particular, `.empty` is not positive credential
authority, and a missing or unreadable credential is not proof of logout or safe deletion.
Future integration needs a durable accepted-credential-to-epoch relationship and an
explicit recoverable retirement intent before credential removal, plus reconciliation
against positive authority; until then discovered active pointers are not deletion work.

Catalog retirement also does not retire the separate epoch journal: its earlier tokens
and tickets can remain valid. Future integration must immediately fence admission,
selection and delivery, retire that journal and revoke or drain readers before cleanup.
This primitive alone cannot establish that ordering or make an interrupted logout safe.

The catalog must only be created when the caller can positively establish it is new.
Missing, locked, corrupt or busy authority is not an empty catalog. Reconstruction and
ambiguous writes require recovery. A returned snapshot is not a reader lease: callers
must revalidate and coordinate actual delivery and credential transitions. Recovery can
settle either side of an interrupted write; the caller must inspect the recovered state.
Neither hash detects malicious modification or rollback of a complete valid file.

Every catalog read validates the entire verified, pinned journal with two protected
external sorts under the journal actor's directory lock, including before recovery
removes staging or advances the generation and before reserved admission. The first
checks epoch uniqueness, tags, ownership and completion; the second requires every
retirement owner to retain an account pointer. That pointer may name a later epoch:
historical ownership or chronology cannot be proven from these records. Both sorts and
all scratch closes must succeed before a catalog result or mutation. Scratch is unlinked
before content, capped at 1 GiB combined logical length, and failures fail closed without
a selected-epoch fallback. The cap excludes source and staged journals, does not bound
physical allocation or latency, and does not guarantee secure erasure.
After validation, recovery removes only canonical, private, owned, single-link, empty
abandoned scratch files under the cooperative lock. A crash before protection assignment
can leave such an empty file. Unexpected names or attributes fail closed and remain in
place. If directory sync fails after unlink, recovery fails closed but cannot promise
whether that unlink will persist or restore the entry. Path checks and unlink are not
atomic against malicious same-UID mutation.

The journal owns its advisory filesystem lock for the catalog owner's lifetime and
serializes its own filesystem operations. It never waits for transcript writers/readers,
credential operations or network work. The test-only fault hooks must not be used for
arbitrary callbacks in production. A stalled filesystem can stall the entire catalog;
future integration must not wait for it on sign-in or playback. The journal's private
container, protection, backup-exclusion, bounded-buffer, sync and process-crash limits
are described in [transcript-retention-journal.md](transcript-retention-journal.md).
Simulator metadata checks do not prove physical-device protection or power-loss durability.
CI's `test:kit:retention-crash` also kills generated-data catalog children at four
transaction points for activation, retirement and cleanup completion and reopens them.
These are process-death controls, not physical-device or power-loss tests.
