# Local audio snapshot producer — layer A (#896)

This is the **non-enabling storage prerequisite** in the approved #895 split.
#897 must bind the real local session/player and deletion/start exclusion; #898
must supply original account/reader admission, mapping and installation receipts.
Nothing in app composition captures or admits a set (layer B, #897, below only wires the
player and deletion fence). Ordinary playback, downloads,
reader behavior and completed transcripts are unchanged. This is not full #895,
#826/#831, Speech, alignment, or a user-visible synchronized-playback feature.

## Producer contract

`AudioSnapshotStorage.capture(using:key:serverAddress:serverUserID:)` returns a
package-constructed `OwnedAudioSnapshotSet`. Its fresh ID denotes **these captured
bytes and frozen metadata**, not a historically completed server edition. Entries
retain EVERY original source-array index, selected track/file DTO and actual
logical byte length. No public verified-revision constructor is added. Metadata
source IDs remain assertions, not byte evidence. A cancelled replacement, even
one whose publication save failed, can leave old metadata and mixed originals;
a fresh stable capture deliberately makes no historical-edition claim.

The manager holds its existing item-level physical cleanup exclusion through the
capture. It verifies the storage's pinned source root matches its own download
root. `LocalItemStore.captureLocalAudio` requires the actual shared DownloadStore
executor, rechecks exact account/item fields against the connection, and rejects
any matching audio replacement record (including paused/failed records). Its
non-suspending turn excludes completion publication, hand-off and metadata
deletion across ALL opens and ALL clones. No actor/MainActor callback or media
parsing occurs inside that turn. No account activation lock is acquired here.

The capture rejects missing/ambiguous associations, foreign-layout paths, unsafe
components, symlinks, hard links, duplicate file identities/path aliases, unknown
snapshot versions, and invalid timing. All source descriptors stay open until
all clones succeed. Clone names are never overwritten. Any failure publishes no
set; partial owned names remain in a bounded retryable cleanup slot. No full-copy
fallback exists. Original files and metadata are not repaired or modified.

**Normalization is not performed in A.** The later playback binding must derive
ONE `PlaybackTimeline` from this frozen source-array arrangement, preserve
sourceIndex, retain this exact set through real lazy assets/recovery, and use the
same binding for mapping. `promoteCandidate` is budget bookkeeping only, NOT
proof that anything is installed, current for an account, or safe to map. Original
podcast offsets remain unchanged here; B must separately normalize episode playback.
Promotion requires B to stop/release every old engine/input consumer, reap the old
slot, then promote the candidate. A retained revoked old owner deliberately returns
`busy` rather than allowing an unbounded swap/retirement chain.

## Storage and platform limits

- At most one active set and one candidate, 128 tracks and 4 GiB logical bytes
  per set, enforced per exclusively owned namespace. B/C must compose exactly
  one owner for the real download stack; A installs no production composition.
  Unknown/insufficient capacity refuses capture. The existing manager
  200 MB headroom is reused; capacity is advisory/purgeable, not a reservation or
  a promise that COW storage is free. Later source writes can retain blocks.
- Package construction requires app-private Application Support, never App Group
  audio. Generated tests have an internal temporary-root constructor. Roots and
  source paths are descriptor-opened without symlink components; source and
  destination must be on the same volume. The supplied root must already be
  trusted and canonical: B/C must prepare that origin BEFORE ownership/admission.
  Neither the constructor nor source-root verifier permits symlink fallback.
  A generated fixture under `/var` was correctly rejected on this host (`/var`
  is a symlink); tests now POSIX-canonicalize only their fresh owned empty root,
  then pass that exact root to both manager/storage. Foundation URL resolution
  had reintroduced `/var` and is not used as byte/root authority. Private directories must be owned,
  mode 0700 and have no extended ACL. Sources/clones must be owned regular files,
  singly linked, without unsafe write/access bits or extended ACLs. Clone mode
  must equal source mode; stronger source metadata is never downgraded.
- macOS only: excluded private ancestry is established and verified BEFORE audio
  creation and checked against the owned set directory around cloning. Every
  clone is opened and checked before publication. No post-clone repair is called
  protected creation. **iOS is explicitly unsupported/fail-closed**, pending
  validated creation-time protection. Mac/generated tests cannot validate signed
  device data protection, FileVault, locked playback, kill/power-loss behavior,
  physical erasure, or backup-system behavior. Foundation backup exclusion uses
  a path, NOT an FD-atomic API. Pinned inode identity is checked on both sides of
  that call; cooperating owners must never rename/replace the private ancestry.
  An adversarial same-UID swap-and-restore inside that bracket is not prevented.
- One nonblocking exclusive flock on the never-unlinked `.owner` file owns the
  namespace. Retained sets retain that lock even if their actor is dropped.
  Startup only reclaims the bounded known namespace AFTER obtaining the lock;
  it never guesses process death from PID or age. Unknown entries fail closed.
  This coordinates cooperating owners, not hostile same-UID/out-of-process writes.
  Unknown entries are NOT automatically deleted. Owner recovery requires authorized
  inspection/preservation of the unexpected entry and explicit repair/removal of
  only that entry, then reopening; there is no automatic eviction/recovery UI in A.
- Set revocation rejects fresh use. Unissued captures can unlink immediately. B protects
  a slot before exposing its binding; every reaper then requires its exact closure's opaque
  matching-engine stop acknowledgment, or actual final owner release, before unlinking it.
  An unrelated closure cannot authorize that slot. Retained revoked owners occupy a bounded
  slot until final release; failed removal blocks admission and `retryCleanup`
  retries it. Destruction marks release without unlink/user callbacks; final
  namespace FD closure is outside its mutex. Filesystem work and hooks are NEVER
  under the namespace state mutex: an operation token excludes double cleanup or
  new admission while short state reads/revocations/releases remain available.
  Concurrent revoke records revocation but can return `busy`; the caller must
  retry cleanup. Flags remain owned and prevent later admission until resolved.
  Explicit cleanup/next capture/exclusive startup reclaims released names. Unlink
  does not recall OS handles or guarantee immediate reclaimed blocks.

## Metadata/work bounds — important limitation

Shared-store file queries fetch at most 4097 rows and refuse more than 4096,
without enumerating the item's unbounded relationship. Returned scalar/file
strings have a 1 MiB aggregate traversal budget. The already-decoded media's
arrays and UTF-8 strings are short-circuit budgeted BEFORE encoding, and accepted
`LocalMediaSnapshot` JSON is at most 1 MiB. Unknown file kinds are refused.

**SwiftData's `.codable` attribute exposes no predecode Data length. Its initial
metadata decoding/materialization remains unbounded.** Fetch limits do not bound
DB query time. These guards bound subsequent supported input, not initial decode
allocation, shared-executor latency, or kernel syscall duration. A bounded raw
projection/schema may be required before production enablement; A does not claim
that limitation fixed. A blocked filesystem call is not interruptible by a Swift
cancellation check. Cancellation checks occur between bounded operations.

## Generated evidence and local validation

The source-named `AudioSnapshotStorageTests` and extended `LocalItemStoreTests`
cover exact account/shared-store refusal, metadata/file/track/byte boundaries,
all-or-nothing clones, unsafe/alias/missing paths, observed real publication and
hand-off ordering, manager physical-hold exclusion, cancelled mixed originals
(including failed-save publication), capacity/protection-verification/cleanup faults,
in-process exclusive ownership, retained revoked sets and fresh same-process
owner reopen. The publication test's task-start event is NOT an actual queued-job
receipt: it records observed order only. Shared executor identity and the actual
non-suspending capture/publication implementation provide separate structural
exclusion evidence; the test does not independently prove queued contention.
Cross-process flock/crash/restart behavior has NOT been executed or proved by
these in-process reopens. A bounded subprocess/crash harness remains a future
validation requirement before stronger production claims. Injected ENOSPC/ENOTSUP
only test failure ownership; no full-volume/unsupported-filesystem test is claimed.
Inputs are generated bytes/sparse files only. They do not decode audio or measure real
AudioEngine readiness, ticks, waveform output, Speech, or mapping.

The manager-hold regression gets a real `enqueueWaiting` receipt from known-key
janitor cleanup BEFORE allowing capture into the store. An optional internal async
gate suspends only outside the store, while holding the manager item; production
has no hook/hop when nil. Cleanup completing before the wait receipt fails the
test immediately. Success and cancellation both acknowledge capture/cleanup tasks.
This proves that manager hold, not an already-queued publication job.

Local macOS validation on 2026-12-14 completed under the shared preserved-inode
lock, Xcode.app, two build jobs and disabled automatic package resolution:

| Check | Actual result |
| --- | --- |
| Focused storage + local item tests | 23 + 35 test declarations passed, including both manager-hold success/cancellation cases |
| Full package | 5,898 reported declarations; exit 0, **102 skipped** and **1 existing known issue** |
| Retention process-crash regressions | 26 PASS checks |
| Tool tests / release-script tests | 71 / 35 passed |
| Strings | 41 locales verified, existing placeholder/unused-key warnings retained |
| Project canonical check / strict Swift lint | Passed |
| Repository lint/runners | Passed; UI-runner 55, iOS-runner 37, privacy-detector 16 tests |

Full-package skips were 100 server/owned-search contracts without configuration,
one opt-in slow OSLog test and one unavailable-Keychain test. These are NOT passes
of those scenarios. The existing WaitBudget known issue remains, not a new fix.

Failing-first evidence is retained: two initial compile failures; storage fixture
constructors correctly rejected `/var` symlink ancestors (22 declarations,
30 issues); a one-case trace localized ENOTDIR; and a manager-hold test initially
waited for manager reentry from a blocked store and hit its 10-second watchdog.
The latter was replaced by the genuine before-store wait receipt, not a larger
timeout. Standalone owned `.build` probes confirmed NULL/ENOENT for absent ACLs,
private modes and backup readback; they do not validate production App Support.

These are generated package-process results, not real-player/mapping or sandboxed
app/device acceptance. No simulator or hosted `test:app` ran. The iOS guard was
not executed here: `test:kit:ios` covers only four ShakeDetector methods, not this
new suite. An appropriate targeted CI/platform route and independent exact-head
A-only review remain required; B/C cannot infer production enablement from these
local checks. Exact commands, failures and log locations are in the continuation
report/PR evidence.

## Layer B (#897): real player binding and deletion/start exclusion

**Still not enabled.** No production code captures or admits a set (#898 supplies the origin-bound
admission), so the manager-owned provider answers "none admitted" and ordinary downloaded files
play unchanged, on every platform. iOS keeps refusing the snapshot namespace.

- **One owner.** `DownloadManager` owns the one `AudioSourceSets` (its locations, shared
  `LocalItemStore`, one lazily installed namespace; no second origin per root).
  `AudioSnapshotStorage.capture(using:)` is internal. `LocalAudioSetBinding`'s `package init`,
  the public `LocalAudioSourceGate` and `LocalDownloadFiles.audioSets` are a convention, NOT byte proof of
  origin: #898 must compose only the real issuer and must not treat a binding as proof of an
  account or reader origin.
- **Internal admission limit while C is off.** A captured set is issued at most once; reinserting a
  withdrawn set returns `busy` without revoking it or changing adopted playback. #898 must design
  reader reopen/readmission before enabling C; this is not an accepted user-visible readmission policy.
- **One adopted binding, never re-queried.** A fresh local selection (`LocalAudioSetIntent.current`) asks the provider,
  which answers none, admitted, or admitted-but-revoked. The latter fails the start
  (`audioSetUnavailable`, shown as `downloadFilesMissing`); it never plays the originals or a stream. The
  session is built from the set's frozen item (podcast offset normalized once by the builder),
  `resolveStream` maps session track *i* to entry *i*, and `ResolvedStream.audioSet` →
  `AudioEngineSource.audioSet` makes the engine retain the owner. The coordinator keeps the stream's set
  and passes it as `.required` (or `.ordinary` for ordinary files) to same-media user play/resume,
  recovery and session replacement, without querying the provider again. A withdrawn set stays the source,
  a newly admitted set does not swap in, and a revoked set fails closed. Only the user's "Stream instead"
  choice intentionally changes the local route; a blocked choice can be consumed by a later plain play.
  That routing hint is not byte evidence and never replaces a required binding. Revocation is checked
  again right before `engine.load`.
- **Deferred to #898 before enabling admission.** A first start that fails before adopting its binding
  can query the provider again on resume. A key-wide deletion while unloaded and not recovering can
  retain a revoked adopted binding, so later same-media play fails closed until another selection or
  "Stream instead". These admission/readmission semantics remain unresolved; production admits no sets.
- **Gate (`ABSData/LocalAudioSourceGate`).** A start captures its admission and source origin before
  the route probe's first `await`. Selecting local pins a no-stream-fallback request through progress
  capture and session creation: missing metadata fails with its typed key, even without a gate closure.
  It checks key-wide closures before session creation; file-scoped checks run after resolution and
  just before `engine.load` (no intervening suspension). An admission taken during a covering closure
  stays invalid after it finishes. A closure covers an
  item (or an episode) and either all of its local audio (a deletion) or only some files (a cancel, purge or
  sweep). Closing is synchronous, then matching real coordinators stop on the main actor (engine source,
  queue and assets cleared; no wait for progress, network or readers), then revoked clones are unlinked,
  and only then does the item hold start. One leaf `Mutex` per gate and namespace.
- **What stops.** Only the media playing local files that a closure covers: its stop is judged apart from a
  local-capable play still waiting on its pre-check, which a deletion of that media cancels alone.
  Explicit and deferred remote choices survive deletion while awaiting their required policy decision
  (the other media keeps playing; a stop of loaded media keeps another waiting play going). Streams, other media and non-matching
  files are untouched.
- **Which unlinks are fenced.** Item and episode deletion (key-wide, revoking sets) and, with only the files
  actually removable (read before the hold: no local item or other record uses them), `cancel(recordID:)`,
  `purgeRecord` and `sweepItem`. Those remove under their hold ONLY the files they fenced; anything newly
  removable waits for the next sweep. An installed set is not revoked by them (its clones are not those
  files), and a book redownload's cancel, a cover orphan or another episode's orphan stops nothing.
  Cover-only records and engine staging files are not audio.
- **Not fenced (existing limitation).** Redownload publication replaces ordinary originals in place under
  a running ordinary engine (`replaceItemAt`); bound clones are not affected. B does not claim every
  file publication is fenced.
- **Retained readers.** A reader that never lets go of a revoked binding keeps only its bounded
  namespace slot; unlink is attempted immediately and OS handles may drain later. Nothing waits for it
  and no instant erasure or storage reclamation is claimed. Failed removal blocks new admission until
  `retryCleanup`.

Generated evidence (`AudioSourcePlaybackBindingTests`, `LocalAudioSourceGateTests`) uses generated WAV
tracks, the real manager, shared stores, namespace, `LocalPlaybackSessionService`, `PlaybackCoordinator`
and `AVQueuePlayer`-backed `AudioEngine` on macOS. Readiness, seeks and the engine's state prove it
opened the retained files, not waveform or recognition content. Not validated: cross-process/crash
behavior, iOS (no snapshots, no simulator run), device data protection, the unbounded `.codable` decode,
production Application Support canonicality, and any real user media or Speech.
`ABSDownloadsTests` depends on `ABSPlayback` for these tests only; no production dependency edge was added.
