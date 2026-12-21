# Audio snapshot currency (#919 foundation, #926 v2 proposal)

This non-enabling storage source places disposable audio in
`Library/Caches/AudioSourceSets-v2/<UUID>/<0...127>` and empty durable ownership metadata in
`Application Support/AudioSourceSetOwnership-v2/.owner` (0700 anchor, 0600 owner).
The cache namespace has NO `.owner`, at most two UUID sets, and refuses unknown entries.
Ordinary Downloads, completed transcripts and standalone `AudioFileSnapshot` are unchanged.
No production installer/admission or protected iOS creation is enabled.

## Durable ownership and fresh-constructor limits

The constructor qualifies/binds the exact source, internally acquires the independent BSD
flock on the durable owner, THEN qualifies/opens Caches, creates the private namespace and
preflights abandoned sets. Production/structural/paired selections share that algorithm;
no constructor accepts a caller-minted owner. Source errors may legitimately precede busy.
Source Support/Downloads binding occurs before ownership through one shared pin-only helper
for every selector; one freshly validated scope supplies Support, without hidden production-only
ancestry calls/queries. A descriptor mismatch is unsafeSource (the standalone descriptor API
keeps its previous contract). Only AFTER ownership are the distinct cache-root/parent pins,
common device and private policy checked before namespace creation; the opened namespace FD
is then pinned and checked before any clones.
With source intact, cache-only namespace/set/clone/Caches loss cannot mask durable busy.
Retained sets/bindings retain the namespace and lock after their storage actor is released.

Missing/unsafe standard Caches refuses without creation/repair. A failed fresh constructor
releases its lock and leaves only empty durable anchor metadata; it creates nothing under
Library. A later EXPLICIT construction may succeed once the OS/frameworks restore Caches.
Living storage never repairs, retries, clears its latch or silently reinstalls. The manager
keeps its first storage forever; explicit retirement/readmission is still C1 work.

A8-prime assumes the durable anchor/owner is never app-unlinked/replaced and only cache
contents are purged. External durable-name replacement invalidates/latches the old instance
but cannot guarantee global exclusion against a new owner inode. This is distinct from
cache-only purge while the durable owner remains held. Restoring old names never unlatches
storage. No power-loss, hostile same-UID swap or forever inode-uniqueness guarantee follows.
Legacy Support `AudioSourceSets` is never opened/enumerated/adopted/moved/deleted by v2;
no migration marker, startup sweep or restored-token authority exists. Source audit of no
prior installer is not a guarantee about artifacts on disk.

## Capture and current use

All source files are still opened before any clone, under the existing manager hold and
single shared-store materialization. Original array order, 128-track/4-GiB limits, capacity
checks, same-device cloning and cancellation remain. There is no byte-copy fallback.

Immediately after each successful clone, the producer stats and records provisional
name/device/inode/type-mode/owner/link-count/size facts before opening/validating that
clone. If stat or recording fails, cleanup preserves any unrecorded name and its bounded
slot, blocking further admission rather than guessing ownership. After private-file/ACL
validation, the exact nonempty bounded identity list is committed before publication.

Capture source selection still validates the named original Downloads directory at reserve,
before every clone and at commit, using the original non-latching source errors. Losing or
replacing Downloads rejects that capture, not valid issued clones. Restoring the original
source inode permits another candidate on the same storage if no snapshot loss occurred;
a new same-named Downloads inode is not that restoration. On source-validation failure,
one independent source-free currency check still detects terminal ancestry/snapshot loss.
A generation-only busy result preserves the original source error; there is no source retry
loop and the source error itself never enters the snapshot latch classifier. Issued currency
never opens or validates Downloads. Qualified private Data/Library/Support ancestry remains terminal
snapshot authority: replacing those ancestors is different from changing Downloads.

Reserve, every pre-clone boundary, commit, publication, promotion, protection/admission,
and exposed current/required use check the named root/owner/set against held descriptors
and compare expected clone facts. Every expected clone is reopened without symlink following
or blocking, checked for private-file owner/type/link/mode and current extended ACL, and
compared against its recorded identity. Named stat checks bracket that open/validation;
no audio bytes are read. Publication never accepts provisional empty facts.
Missing snapshot names, identity/metadata/ACL mismatches, unsafe ancestry and inconclusive
I/O all fail closed. Some missing-name failures are normalized to unsafeNamespace rather
than exposing raw ENOENT; internal classification labels do not change terminal behavior.
EMFILE/ENFILE/ENOMEM/EINTR/EIO are explicitly inconclusive but **also deliberately latch
terminal unavailability**. Other unsafe snapshot metadata/errors latch too. Restoring names
or removing a temporary error does not clear the latch. Every slot is revoked; new typed operations report `cacheUnavailable`.
Explicit gate revocation remains distinct (`busy` where the existing contract used it).

Both `OwnedAudioSnapshotSet.isRevoked` and public `LocalAudioSetBinding.isRevoked` now do
bounded synchronous filesystem I/O and can latch all slots. They must run **outside ALL
locks**, including provider, namespace, account and gate locks. An issued-set check scans
at most 128 expected clones, with per-clone open/stat/ACL work, plus ancestry/owner/set and
cache-parent/name/root checks; reserve may check both slots. A synchronous validated scope
queries Data locality once, then checks actual named/pinned ancestry/device/ACL/marker/owner
facts without another Foundation query. The scope expires on exit and rejects reuse/other
parent identities. No persistent result/trusted Boolean is stored. Source validation and
standalone borrowers can perform additional queries. No latency or MainActor
deadline is qualified. Data is copied under the namespace mutex, then descriptors are checked
unlocked; a retained directory owner prevents concurrent
reaping from closing a validation FD. Generations reject stale successful observations.
Deliberate concurrent slot cleanup is not misclassified as loss of unrelated slots. A release
or reap racing reserve can produce a one-operation busy result; it does not latch storage or
revoke the active snapshot. Deliberately revoked/released/unlinked slots are excluded from
later per-slot checks; missing names after authorized cleanup are not new global loss.

## Cleanup and playback authority

A creating slot remains creator-owned across payload/identity recording and temporary FD
closure, including throwing paths. Reap skips it, but unrelated slots can still clean up; no
global operation token spans payload work. Revocation denies new use/work; completion then
permits only the original ACK/final-release cleanup rules. Unrecorded names preserve their
bounded slot instead of being guessed owned. No asynchronous Speech consumer drain is supplied.

Loss grants **no unlink permission**. Exposed slots still need their exact matching gate
stop acknowledgment or actual final owner release. Foreign acknowledgments cannot grant
it. Live cleanup uses only pinned root/set descriptors, never a pathname-reopened replacement
root or the constructor reclaimer. It first refuses unknown names, then checks each known
surviving clone against its recorded facts immediately before unlink. ENOENT is idempotent;
permission, mismatched identity and unsafe entries fail cleanup and retain the bounded slot.
A created set directory that could not be opened has no proven inode ownership; it is also
preserved and blocks admission rather than being reopened and guessed safe to remove.
The named set inode is rechecked immediately before rmdir, including empty replacements.
The old owner never unlinks `.owner`, recreates a tree or removes a same-name foreign file.
Constructor reclaim preflights ALL <=2 UUID set directories and <=128 numeric regular/euid/
single-link/ACL-safe file identities before deleting anything, then uses identity-aware
removal with a final named-set check before rmdir. Layout/noncanonical-name/bounds refusals surface as
`system("abandoned namespace policy", EINVAL)`; internal file-policy/ACL/hardlink preflight
failures remain `unsafeSource`. Both refuse/preserve all known and unknown entries before
deletion; this classification does not settle user-visible UX, which remains C1 work.
Empty sets/0400 clones are valid. Unknown
`.owner`/`.DS_Store` or any unexpected leaf refuses unchanged; no permissive numeric sweep remains.

The provider retains admissions that fail final verification specifically with terminal
`cacheUnavailable`, answering `.revoked` rather than successful absence. Other verification
errors, including a concurrent deletion closure's busy result, remove only that same inserted
owner and release it outside the provider mutex; closure-based withdrawal is not undone.
Even fresh `.current` play of the **same key** with stale snapshot authority fails
`audioSetUnavailable` rather than automatically using valid ordinary originals or streaming.
The user's explicit "Stream instead" remains a separate existing `.current` route; C1 must
decide its authority/lifecycle policy before enablement. It is not automatic fallback and
no UI or routing change is made here. Required resume and recovery retain their original
binding, including after explicit withdrawal; an unrelated explicit ordinary play still works.
No automatic withdrawal or reinstall is introduced. The current coordinator maps this to
`downloadFilesMissing`: distinguishing disposable loss, reader-close withdrawal, and explicit
same-manager retirement/readmission remain mandatory C1/#898 work before enablement.
An immediate Retry is not a supported repair of this storage instance.

Recovery re-seeks check the original retained binding before seeking and after every
completed seek, before keeping paused assets or playing. This is an explicit fresh-use
boundary, not a promise to stop already-open FDs from draining after external deletion.
User seek/jump/resume on already-loaded media, including recovery handover through
`yieldToSeek`, and engine-internal lazy opens/track retries are not currency checks in #919.
Those boundaries remain C1 decisions alongside explicit "Stream instead"; they are not
silently extended by this recovery guard.

## Integrity and ownership limits

Clone support and same-volume compatibility (APFS on the intended platform) remain required
by the real clone operation, not a newly relaxed or newly added constructor policy. No new
filesystem-type probe or privacy waiver is introduced. Observed device/inode facts rely on
cooperative owners and APFS identity behavior; they are not an infinite-time inode-uniqueness,
same-UID adversary, swap-and-restore, content-hash or atomic filesystem transaction guarantee.
A lazy URL open after the last check can read foreign replacement bytes, not just fail.
Previously opened FDs can still drain after deletion. No instantaneous stop, erasure,
confidentiality, block-reclamation or purge-timing promise follows from revocation.

## Evidence and remaining gates

Currency regression coverage uses generated package roots and real binding/
PreferringLocalSessionService/coordinator paths, not production OS paths. Required coverage
includes source-only loss without snapshot invalidation, current ACL checks, candidate-origin
all-slot loss, final-admission closure races and concurrent release/reap generation checks.
Preserve actual-root, intact-owner retention, Caches/private-mode/common-device-before-clone
with stronger0400 source mode, helper exit/SIGKILL
and all seven helper barrier regressions. Owner-replacement detection uses the terminal
cacheUnavailable contract while retaining inode/name/no-unlink preservation assertions.
Qualification requires independent source review and the applicable repository gates; test
source or this contract document alone is not executable evidence.

The actual signed-host strict v1 backup readback **FAILED** at
`0259b19a4aa31c88bf3ee1ff80813f3318641b02`; its preserved evidence is not reinterpreted.
The independent PR906 origin-only partial is not storage qualification and #905 stays open.
Package tests cannot establish actual signed-host storage eligibility. Earlier actual-origin
and four paired-primitive passes are prerequisites, NOT this constructor/capture qualification.
#926 is an unformatted, uncompiled, unexecuted source proposal. **#927 final actual signed-host
paired constructor/generated capture/real binding lease/all-object-release/pinned teardown is
PENDING**; #905/#920 remain OPEN until both accepted. No fixed production names may be written
by that fixture. This does not deliver transcription/TestFlight/EPUB or enable admission.
iOS remains unsupported-before-path-access; protected-copy policy awaits the owner. Snapshot-
only backup readback retires with actual Caches placement; ordinary backup/protection setters
and genuine capacity/privacy declarations are unchanged. Caches is disposable, not a promise
of confidentiality, every-copy backup exclusion, erasure or OS purge timing.
