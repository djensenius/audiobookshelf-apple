# Local audio snapshot producer — layer A (#896)

## Current proposed source — #948 experimental native-iOS attempts

Explicit Generate may attempt native iOS only after actual process/bundle eligibility; simulator,
Catalyst, iOS-on-Mac/Vision, extensions and iOS fixtures refuse. Private OS-root association,
descriptor ancestry/identity, local-volume/ACL and Class-C protected full-copy checks still decide
issuance and may refuse typed; eligibility/isAvailable is not attestation. Ownership precedes Caches.
Physical origin/protection/Speech behavior is **UNVERIFIED until TestFlight feedback**; real-device
evaluation is entirely TestFlight, not a direct-device prerequisite. macOS remains clone-only.
The foundation sections/results below are historical; their old refusals/failures are not rewritten as passes.

## Historical foundation scope

This is the **non-enabling storage prerequisite** in the approved #895 split.
#897 must bind the real local session/player and deletion/start exclusion; #898
must supply original account/reader admission, mapping and installation receipts.
Nothing in app composition captures or admits a set (layer B, #897, below only wires the
player and deletion fence). Ordinary playback, downloads,
reader behavior and completed transcripts are unchanged. This is not full #895,
#826/#831, Speech, alignment, or a user-visible synchronized-playback feature.

## Historical #926 proposal: v2 placement, still non-enabling

The current source moves disposable inputs to **`Library/Caches/AudioSourceSets-v2/<UUID>/<0...127>`**.
`Application Support/AudioSourceSetOwnership-v2/.owner` is empty durable metadata only:
0700 anchor, empty regular 0600 single-link owner, one independent nonblocking BSD flock.
No audio, tokens or account records go in that anchor. The cache namespace is 0700 with
**no `.owner`**, and admits at most two UUID set directories. It refuses unknown names,
including `.owner` and `.DS_Store`, unchanged; there is no startup sweep of unknown content.

The production, structural-mirror and actual-origin paired selectors supply only parent
capabilities and fixed leaves to one source-bind → acquire owner → qualify/open cache →
namespace → bounded reclaim algorithm. Production acquires the owner internally from the
actual source origin, before ANY cache qualification/open/creation/traversal/reclaim. The
package-facing initializer and read-only source qualifier keep their signatures. No caller
can supply an owner, trusted FD or Boolean. Paired children must retain the SAME origin object;
only immutable pairing facts precede locking, while actual cache-marker/path I/O follows it.

**Missing standard Caches refuses; it is never created or repaired.** After acquiring the
owner, a missing Caches throws the exact open error, releases the lock on constructor failure,
and leaves only the empty durable anchor metadata. Nothing is created below Library. Only a
later explicit constructor may succeed after the OS/frameworks restore that standard directory.
A living storage never recreates or repairs a cache, clears its terminal latch or reinstalls.
The private v2 namespace may be created only under existing qualified Caches after ownership.

A8-prime: cache-only purge cannot split ownership while any actor/set/binding/input retains
the durable owner. External durable-anchor/owner replacement invalidates a living instance,
but a new inode cannot promise global busy. The app never unlinks/replaces that durable anchor.
All-slot terminal currency, original Downloads-only non-latching failure and exact StopACK or
final-release unlink authority remain. Open FDs can drain after loss; revocation is not erasure.
Each creating slot excludes reaping until its producer closes temporary FDs and finishes
identity recording, on success or failure. Other slots may still reap; no global token spans
payload capture. Unknown/unrecorded leaves retain their bounded charge and block admission.

Constructor reclaim preflights ALL <=2 UUID sets and <=128 numeric regular/euid/single-link/
ACL-safe files before any deletion, then uses current captured identities and pin-checked
removal. Layout/noncanonical-name/bounds refusals map to `system("abandoned namespace policy",
EINVAL)`; internal preflight file-policy/ACL/hardlink refusals remain `unsafeSource`. BOTH refuse
and preserve all known/unknown entries before deletion. This error split is not user-visible UX
authority; C1 still owns future error mapping. Empty sets and 0400 clones are valid. Unknown entries or empty same-name replacements
are preserved/refused. Under cooperative stable ownership, well-formed unknown UUID/numeric
content is treated as abandoned, not authenticated historical input. Legacy Support `AudioSourceSets` is never opened, enumerated, moved or
deleted by v2; no migration/adoption, token restoration or artifact sweep is introduced.

The snapshot-only backup setter/readback is retired WITH Caches placement and the pre-clone
Caches/private-mode/common-device assertion; stronger source0400/clone0400 remains. Standard
Caches policy does not promise every-copy backup exclusion, confidentiality or physical erasure.
Ordinary `DownloadLocations` backup/protection setters, downloads, completed transcripts and
capacity/headroom policy are unchanged. macOS remains clone-only; historical #926 refused iOS
before path access. Current #948 eligibility is described above. No Speech consumer-drain registry exists.

**Evidence boundary:** #927 is based on the independently accepted integrated #926 source
`a8ad6a2635e6d30b8fa459152088d645050e8d24` (qualified on main `2b220daf`). Its new hosted
source below is **ADDED, NOT RUN**; editing tests does not qualify the host. Earlier origin/
paired-primitive passes do not prove the common constructor's generated capture or lease drain.
#905/#920 remain OPEN. C1 current-use/retirement/readmission/UX gates precede enablement;
there is no production admission, transcription, TestFlight, EPUB-alignment or iOS-copy claim.

### #927 final actual signed-host gate — implementation, execution pending

`AudioSourceRootCompositionTests` retains its origin method and four paired primitive cases,
and adds these two macOS methods (four declarations / seven expanded slots total):
- `actualPairedStorageCaptureBindingLeaseLossAndOriginalOwnerReacquisition`
- `actualPairedStorageUnknownCapacityDeclinesCaptureButOrdinaryLocalResolutionSurvives`

The common paired v2 constructor uses actual same-origin marked Support/Caches children,
an in-memory environment kept alive, and never-started dedicated managers sharing the real
store/localItems/sourceGate. A manager's item hold does NOT exclude another manager; no
concurrent production deletion/enqueue runs. Production provider storage stays nil. Generated
0400 PCM WAV originals are cloned and decoded without starting an engine, scene or Speech.
The real session binding retains the exact issued set; withdrawal/loss/restoration remain busy,
required starts never resolve originals, and restored storage/bindings remain terminal. Weak
producer/set/binding drain, matched owner namespaceDeinit/closed(0,0), and same-owner-inode
reacquisition are complementary hard gates, without waits or lifetime-path close/sync tails.
After reclaim, old UUID absence and distinct new UUID plus current live source/sibling inode
checks are required; freed old clone inode numbers MAY be reused. Unknown capacity must reap
its reservation while ordinary stack file resolution still returns both originals without a binding.
Pinned bounded nonrecursive teardown preserves unsafe/unknown/undrained remnants and brackets
fixed production names with fstatat-only receipts; no recursive deletion or mode/ACL repair.

Local AppTest execution remains excluded by #801. A separately admitted build-for-testing is
COMPILE ONLY. Acceptance requires the exact integrated head's actual signed macOS CI
“Test app on macOS” (`mise run test:app -- -resultBundlePath .build/test-app/Tests.xcresult`),
both new method IDs and ALL seven slots passed, whole CI green and synthetic-checkout
verification. Empty selection, old five slots, build success or another head is NOT a pass.
The separate #926 package currency/cache-loss/ACK/helper/SIGKILL/engine/no-fallback matrix
remains required; this generated host gate does not replace it or enable production admission.

## #905 root/process prerequisite — partial, admission OFF

PR #906 is a **partial** source-origin/process prerequisite, not storage qualification or a
usable cache implementation. #905 stays **OPEN**: actual hosted storage construction and
ownership qualification remain required, relocated to dependent #920 rather than dropped.
It adds no reader UI, pairing, capture action, direct issuer, player dispatch/receipt or derived
input. Provider admission remains OFF. It does not complete #898 or #895.

### Preserved hosted failure and narrowed claims

At head `0259b19a4aa31c88bf3ee1ff80813f3318641b02`, CI run
[50606471146, attempt 1](https://github.com/djensenius/audiobookshelf-apple/actions/runs/50606471146/attempts/1)
**failed** the v1 snapshot constructor's strict backup-exclusion readback in the actual signed
app host: `AudioSnapshotError.system("backup exclusion readback", 45)` (`ENOTSUP`). The
actual generated empty control directories for Foundation (F) and CoreServices (C)
both had canonical 61-byte scalar metadata;
Foundation readback, CoreServices effective-with-ancestors and by-path results were all false.
That diagnostic representation is not exclusion authority. The failed source/log evidence is
preserved; removing the abandoned diagnostic/classifier source does not reclassify the failure.
See [PR #906's failure record](https://github.com/djensenius/audiobookshelf-apple/pull/906#issuecomment-7884647287)
and [#905's partial-acceptance record](https://github.com/djensenius/audiobookshelf-apple/issues/905#issuecomment-7887946136).

V1 storage is unsupported in that signed host and remains non-enabling. This is not a universal
claim that every macOS host rejects it. That historical v1 guard and its failure remain evidence of the old contract, not a pass
for v2. Current snapshot placement/backup policy is described above.
The hosted test now covers **source-origin and isolated stack qualification only**, NOT snapshot
storage construction, ownership exclusion or production storage qualification; it never
constructs v1 storage. No expected-ENOTSUP assertion, skip, known-issue waiver or conditional
readback success substitutes for the failed gate. A fresh signed-host run on the narrowed head
and all normal gates are still required; neither the failed old head nor a source edit is a pass.

### Historical generated-package evidence

The pre-ancestry-fix focused
macOS package run passed 61 declarations / 91 argument-expanded cases across root, storage
and playback-binding suites. A later focused run of the formatted private-ancestor fix
passed 65 declarations / 99 expanded cases, including its new ancestry cases and the actual
normal-exit/SIGKILL owner cases, on generated local temporary fixtures. SwiftPM does not
compile or execute app/app-test sources. Full normal gates and macOS build-for-testing on
0739940 predate the ancestry fix; updated full gates/build-for-testing and hosted app-test
execution remained outstanding for that fix. The later actual-host v1 failure is recorded
above; no passing narrowed-head hosted origin run is claimed here. No device or release
evidence follows.

`AudioSourceRoot.qualify(locations:)` first rejects a non-origin path. Its private mint then
requires the current process's macOS sandbox entitlement and OS Application Support equal
to the sandbox-provided home's `Library/Application Support`. These two URLs share the OS
home source; their equality is not independent sandbox proof. The home must also have suffix
`Library/Containers/<Bundle.main.bundleIdentifier>/Data`; other/unknown container shapes
are unsupported, never repaired. The private sandbox **Data (home), Library and Application
Support** chain is checked during minting and every revalidation. Data opens with
`O_SEARCH | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC`, enforcing no symlink anywhere in its
absolute path without opening ancestor contents. Existing URL locality, absolute path,
NUL/query/fragment/host and dot-component checks precede that syscall. Library is opened
relative to Data with search-only/no-follow flags; Support is opened relative to Library
read-only/no-follow. All three must be effectively owned, without group/other write bits or
extended ACL entries, local and on one device. These metadata rules are NOT imposed on `/`,
`/Users` or OS-managed ancestors above private Data. Library/Support may be 0755; only the
namespace and test child require 0700. Downloads retains its existing same-device/policy checks.
The origin retains all three descriptors; revalidation reopens the named chain and compares
each pinned/named device+inode and policy, not just Support. Moving the same safe Support
inode under a replacement Data/Library does not preserve admission. Generated local-fixture
results alone do not qualify Foundation locality-property readability in a real sandbox
container; that requires the actual hosted methods below. Errors fail closed, with no
ancestor-content read or mode/ACL repair fallback. The public constructor remains sandbox/exact-OS-path-only; the
internal structural validator alone cannot mint a public origin capability.
Before ownership acquisition, source binding compares the absolute-opened Downloads FD with
Downloads opened relative to validated Support. All three selectors use the SAME pin-only helper
inside one freshly validated scope, without a production-only ancestry call or locality query.
Descriptor mismatch is unsafeSource; the old standalone descriptor API retains its own contract.
AFTER ownership, namespace construction validates the distinct cache-root/parent identity,
common device and private policy before namespace creation. The opened namespace FD is then
pinned and checked before any clones. Caches is never treated as the qualified Support FD.
These identity checks assume cooperating owners, not adversarial atomic path-swap immunity.
Capture rechecks qualified ancestry, Downloads identity, namespace attributes and the
named durable ownership inode, independently of the disposable cache tree. No chmod, ACL removal, directory relocation or
repair of existing user directories is performed. An unknown/unsupported configuration fails
closed for snapshots, not for ordinary downloads/playback. At this #905 stage, iOS was unsupported.

`AppDownloads.qualifyAudioSourceRoot()` is an explicit read-only **source capability** probe
over that actual stack's locations; it neither replaces its manager/shared store nor starts/stops
its tasks. It makes no cache eligibility/ownership claim, creates no namespace and captures no
audio. Nothing calls it automatically at launch.
A hosted test alone can use internal `testOrigin`/`makeTestChild`: the child is fresh, marked,
0700 and derived with `mkdirat`/`openat` from the qualified origin descriptor, never a supplied
child URL. Production composition cannot call those internal seams. The hosted source uses
that child, an in-memory DataStack and ephemeral sessions with the actual app factory; no
personal downloads or persistent app store are opened. A production probe refuses even that
child while preserving the same ordinary manager/store/gate, nil audio-set storage and an empty
shared local-item store. Both parent/source descriptor mismatches and child-in-child creation
are refused. An unqualified host throws/fails the test rather than silently skipping or
claiming support. Actual storage construction and second-owner `busy` checks are deliberately
absent from this origin-only test; their replacement gates in #920 are mandatory.
Child cleanup is registered immediately after creation, before UserDefaults acquisition. It
requires the original pinned/named directory identity and original marker inode/mode before
path-based removal; renamed/unmarked roots are refused and preserved, with a test issue.
Production validation against personal Downloads is deliberately unexecuted by these tests.
Children retain their original origin; validation, child creation and marked-child cleanup
recheck that origin's private ancestry. Unsafe Data/Library therefore also refuse child
cleanup rather than repairing a parent or blindly deleting an unverified subtree. Refused
cleanup can leave a marked fixture child; production never sweeps these test artifacts.

### Historical #922: initially unwired Caches/ownership prerequisite

The internal cache-origin capability derives only from the actual source origin's retained
Data/Library ancestry and the exact OS Caches URL. Missing/unsafe Caches refuses without
creation or repair. Structural mirrors cannot mint source/cache authority. Source ancestry
remains Caches-independent; ordinary Downloads are unchanged. This section describes the
early primitive prerequisite; #926 now wires its production factory into the common constructor. Qualification requires
source review, compilation, package tests and the exact-head actual-host gate described below.

The paired hosted test uses fresh marked Support/Caches children, independent BSD lock opens
(including a third busy attempt after the failed second descriptor closes), retained ownership,
same-inode reacquisition and four cache-child states. Its ordering glue proves only its own
order, not a future production constructor's busy-before-cache-work property. Read-only
`fstatat` receipts bracket cleanup for both fixed v2 names, unused v1 Support `AudioSourceSets`
and Support `ownership`; the fixture factory must refuse the actual origin without creating
`ownership`. Those fixed names are never opened, enumerated, locked or changed. New paired cleanup
removes only identity-matched known leaves with `unlinkat`/rmdir, never recursively. Unknown,
nonempty, unmarked or foreign replacements are preserved and fail the test; remnants may remain.

A8-prime assumes the app never removes/replaces the durable Support anchor or `.owner`, except
explicit marked-fixture teardown after all owners release, and that the OS purges only cache
content. External durable-owner/anchor loss invalidates living owners without repair; a fresh
factory cannot distinguish interrupted first creation from deletion of an owner in a validated
empty anchor, so global exclusion after such external loss is **not guaranteed**. The primitive
has no terminal latch; identical-inode restoration may validate again. Future storage must latch
terminal loss. Extra anchor entries, including `.DS_Store`, refuse unchanged. No hostile same-UID
swap-and-restore, power-loss, confidentiality, secure-erasure or inode-nonreuse guarantee follows.

Actual early qualification requires exact-head hosted CI's full successful `test:app`, after
all prerequisite steps and #919 qualify, with both hosted methods and all four new argument
cases executed. No local `test:app` is authorized (#801). A first hosted failure stops bulk #920;
no missing OS directory creation, metadata repair, skip or expected-unsupported waiver is allowed.
A runner pass qualifies only that runner/container. Final #920 must still test the real storage
constructor, helper-held and retained-set locks, namespace/set/clone purge and unchanged surviving
clones before any relocation/backup-guard retirement. Admission remains OFF; #905/#920 stay open.
Migration: none; old artifacts and all ordinary paths are untouched. Locality uses the
bracketed Foundation check described below; no APFS/type probe is added.
Apple's [File System Programming Guide](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/FileSystemProgrammingGuide/FileSystemOverview/FileSystemOverview.html)
and [Optimizing your app's data for iCloud backup](https://developer.apple.com/documentation/foundation/optimizing-your-app-s-data-for-icloud-backup)
explain disposable Caches storage, not actual host eligibility or guaranteed macOS backup behavior.

### Dependency roadmap (current #926 proposal and pending #927)

1. [#919](https://github.com/djensenius/audiobookshelf-apple/issues/919) first: location-independent
   storage-loss currency, clone identity commit before publication, terminal all-slot revocation,
   identity-checked cleanup (missing owned names versus preserved replacements), retained ownership
   and stop-ack fencing, and provider `.revoked` with real playback no-fallback tests. Include
   same-key `.current`, `.required` and recovery through `PreferringLocalSessionService`, plus
   unrelated ordinary play. Inconclusive filesystem errors deliberately fail closed and latch
   terminal unavailability too; bounded synchronous currency I/O must stay outside every lock.
2. [#920](https://github.com/djensenius/audiobookshelf-apple/issues/920), implemented in #926 source
   and pending #927 actual-host qualification after #919: relocate
   disposable audio to qualified OS `Caches/AudioSourceSets-v2`, with the stable lock-only
   `Application Support/AudioSourceSetOwnership-v2/.owner` acquired before any cache namespace
   creation. A lock inside the evictable tree could be deleted and recreated, letting a second
   owner reclaim a still-live first owner's sets. Refuse missing/unsafe OS Caches or unsafe
   anchor metadata without repair. Retire strict snapshot backup readback only with that policy
   change, replacing the existing main assertion with Caches-origin/private-mode-before-clone
   evidence. Caches has documented disposable/standard backup treatment, not confidentiality,
   guaranteed backup exclusion, secure erasure or a macOS purge-timing guarantee.
3. [#922](https://github.com/djensenius/audiobookshelf-apple/issues/922) must run the **actual
   signed-host paired Caches/source fixture and durable fixture-lock round trip early**, under
   separate execution authorization; #920 repeats that gate on its final head. Both
   marked children, their anchor and namespace must stay fixture-scoped, never create the fixed
   production v2 names, and assert those names absent or identity-unchanged before/after.
   Actual paired constructor/ownership/second-owner `busy`, purge-cannot-split-ownership, loss,
   legacy isolation and retained-owner tests remain mandatory. Origin-only results cannot
   substitute for them. Refused fixture cleanup preserves artifacts; production never sweeps them.
4. C1/#898 before feature enablement: explicit same-manager retirement/readmission, reader-close
   withdrawal and tests, every prepared/current-use path enforcing original scope and currency,
   and error mapping distinguishing disposable-cache loss from missing durable downloads. A
   stale admitted same-key `.current` remains fail-closed, not ordinary-file/remote fallback.
   The current mapping to `downloadFilesMissing` and reader-close lifecycle are unresolved.
   Storage is retained for the manager's lifetime; calling install again returns it, not recovery.
   Fresh direct construction requires release of storage and every retained owner; C1 must
   explicitly retire them for same-manager recovery. No automatic retry/reinstall is promised.

The source/history audit at main `195fd96676d56d08c935014cd81561674f5ad872` found the only
production snapshot constructor inside `AudioSourceSets.installStorage()`, with no production
caller of that method or set admission. Ordinary stack construction creates only the lazy
manager-owned provider with nil storage, not a snapshot namespace. Thus no snapshot-data
startup migration is needed for that audited composition; this is not a disk inspection or a
guarantee about every older/development/alternate installation. The future versioned layout
must leave any unknown legacy `Application Support/AudioSourceSets` artifacts untouched:
no enumeration, adoption, migration, cleanup or space-reclamation claim. Old v1 locks do not
coordinate with the new anchor. Ordinary Downloads, ResumeData and transfer locations stay
unchanged; no general migration framework or startup sweep is introduced.

All slices remain non-enabling, including after relocation. Cache currency is a bounded
operation/use-boundary check under cooperative-owner/APFS clone assumptions, not an atomic
integrity guarantee against hostile swaps or inode reuse. A lazy URL open after the final check
can read replacement bytes; open handles can drain after deletion. No immediate stop, erasure
or reclamation guarantee follows. At this foundation stage, iOS snapshot protection was unsupported.

Source-named test coverage and remaining execution:

- `AudioSourceRootTests`: the ordinary unsandboxed package process must get exact
  `unsupportedPlatform` from the origin mint, with no skip. Both the production qualifier and
  storage constructor must reject a generated temporary root with exact `unsafeNamespace`
  before entitlement lookup or filesystem creation. Existing symlink/write/ACL cases remain;
  atomic root symlink opens expect exact `system("open directory", ELOOP)`. These package
  fixtures never mint a production Application Support capability. New mirrored-chain test
  sources call the SAME internal ancestry validator used by production: a safe 0700/0755/0755
  chain, exact EACCES for Data/Library write bits, exact existing unsafeSource for parent ACLs,
  refusal at mint and after retaining the chain, parent replacement with identical Support
  inode/bytes/mode, and search-only Data symlink rejection. Only generated fixtures are mutated
  or restored; safe leaf bytes/mode/inode/listing must remain unchanged. These cases passed
  once in the focused run. A deliberate leaf-only parent-policy control then compiled and
  failed exactly the four unsafe-parent cases, with two missing-expected-error issues each;
  other Root methods passed. After exact source restoration, all 9 Root declarations /
  13 expanded cases passed. This demonstrates shared-validator policy causality, not
  production wiring or sandbox eligibility. The unsandboxed production negative still
  precedes any personal-home open. Package tests
  exercise the shared validator directly, not production sandbox mint/revalidation wiring;
  that wiring requires source review and real hosted composition evidence.
- `AudioSnapshotStorageTests`: actual two-set capture, release every set/storage strong
  reference so the namespace closes while artifacts remain, then ONE inline
  `/usr/bin/python3 -c` Foundation Process helper per normal-exit/SIGKILL case. The helper
  takes nonblocking BSD flock on the exact `.owner`, reports PID/device/inode, and waits on
  its owned stdin barrier. While held, the actual storage constructor must return busy with
  listing/inode/files unchanged. After bounded owned-child exit/reap, the actual namespace
  constructor reclaims those real captured directories and preserves the owner inode. The
  unknown inert-ID check only shows default denial, not issuer-index or historical-revision
  proof; actual file absence proves cleanup. An unknown entry must remain untouched and
  construction must fail. Current v2 preflights all sets before deleting any known file;
  the earlier permissive v1 cleanup is not retained. Missing
  Python, failed barriers or cleanup timeouts fail, not skip. No nested SwiftPM/new target.
  The helper writes stage markers to a separate stderr pipe and the test prints one
  `[helper-receipt]` line per case (timings, PID, bounded redacted stderr, drain-only late
  stdout); the receipt is diagnostic only and the five-second barrier is unchanged.
  Separate tests recheck named owner replacement, Downloads aliases and unsafe namespace
  permissions before fresh capture.
- `AudioSourceRootCompositionTests`: actual source-origin and isolated native stack qualification
  only, including the marked child, production-child refusal, manager/store/gate identity, nil
  storage, empty store, both descriptor mismatches, child-in-child refusal, and missing-marker /
  renamed-root cleanup refusals with fixture restoration. No storage constructor, backup
  diagnostic or classifier runs. These source assertions still need a fresh signed-host pass
  on the narrowed head; they are not ownership or production-admission proof. This is not app
  UI automation or a substitute for #920's actual hosted paired storage/ownership gate.

### Local-volume eligibility (#921)

Locality is a local-versus-network eligibility decision, not a free-space measurement.
The internal `requireLocalVolume(pinnedFD:at:)` uses Foundation's documented
[`volumeIsLocalKey`](https://developer.apple.com/documentation/foundation/urlresourcekey/volumeislocalkey).
It opens the capability-retained named directory with search-only/no-follow traversal and
existing owner/mode/ACL policy, compares directory type/device/inode to the pinned descriptor,
then queries only that key on a newly constructed file URL with all cached resource values
removed. Only `true` passes; nil, false or any getter error is `unsafeNamespace`, without
retry or `fstatfs` fallback. A second no-follow open must match the SAME original pin.

Each actual ancestry validation queries retained Data once; explicit same-`st_dev` checks
propagate locality to Library/Support and validated source/cache/child/ownership descriptors.
Qualified namespace currency also compares its root's current device to its stored device and
the retained qualified Support/root pin. Structural generated mirrors now use that same Data
chain, not the namespace as a locality substitute. Source ancestry remains Caches-independent,
and issued snapshots remain independent of original Downloads loss. A namespace currency pass
composes one Data query in a synchronous Root-private constructed scope, then pin/device/ACL/
marker/owner checks. The scope is invalidated on exit and rejects reuse or another parent object;
it is never retained by namespace/cache/owner. Standalone borrowers still independently validate.
There is no trusted Boolean or persistent locality result; no check is waived.

The invariant is cooperative path bracketing, **not FD-atomic locality**. A hostile same-UID
swap-and-restore or mount race during the Foundation query is not excluded. A new uncached URL
addresses the documented per-URL cache; framework-internal volume caching is acceptable only
under the assumption that locality is stable while a device is mounted and identity/device
checks bracket the query. Equivalence to `MNT_LOCAL` on macFUSE, File Provider or network-backed
disk images is unknown. Device-mismatch/remote-volume cases are source-audited, not privileged
mount tests. Each root query adds two synchronous opens and a Foundation getter, including on
MainActor currency paths; pin-only scope operations still reopen/check named nodes. There is
no latency guarantee. Source selection and standalone borrows may perform additional validations.

The actual signed-host origin method and all four paired cache/owner cases must pass again
on the locality-change head after every preceding CI step succeeds. Package positives cannot
prove sandbox property readability. Getter refusal stops qualification, with no fallback,
skip, attribute repair or old-head pass substitution. Standard Caches/owner primitive evidence
alone does not qualify this getter. Storage placement and final #920 acceptance remain separate.

`StorageCapacity` still performs the genuine capacity query; DiskSpace/E174.1 remains unchanged
in the privacy manifest. The removed direct `fstatfs(MNT_LOCAL)` use was locality-only; its
reason fit and platform scope were uncertain, not an established violation. This replacement
uses the documented locality purpose transparently, not to disguise capacity access or declare
a new reason. It implies no Apple approval, certification, permanent exemption or macOS
required-reason enforcement conclusion. No volume identifier, metadata logging/storage or
off-device transmission, new permission or entitlement is introduced.

The process proof is limited to lock exclusion/release on helper exit or SIGKILL plus real
constructor cleanup. It does not kill the app mid-clone, test whole-app crash recovery,
power loss/durability, sandbox deployment, FileVault/device protection, backup-system behavior,
privacy erasure or immediate block reclamation. Direct-issuer index denial, global derived
input lifetime, connected reader/coordinator and original-intent tests remain required in
#898; no unused index/token model is introduced here. Parent must review/admit execution and
record actual eligibility facts before any supported configuration/UI enablement claim.

The focused run used generated temporary roots and an inline owned Python BSD-flock helper,
not the production Application Support constructor. Unsandboxed rejection, exact ELOOP,
permissions/ACL refusal, pinned owner/source rechecks and real captured-directory reclaim
passed, along with all existing playback-binding positives. Actual canonical build-lock
ownership used documented numeric-FD lockf mode after a separate generated-lock smoke;
no failed controller/smoke result was treated as a source test pass. Complete source pins,
raw logs and cleanup receipts are retained. These are source/process-fixture facts, not
sandboxed app-host, corrupt-store, whole-app crash, acoustic or forensic-erasure proof.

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
- Package production construction requires an exact descriptor-qualified private sandbox
  Application Support origin (`AudioSourceRoot`), never a resolved prefix or App Group audio.
  Generated package tests select an internal mirrored Data layout, not a trusted-root bypass. Roots and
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
- macOS only: qualified Caches placement/private ancestry is established BEFORE audio
  creation and checked against the owned set directory around cloning. Every
  clone is opened and checked before publication. No post-clone repair is called
  protected creation. **This foundation explicitly refused iOS**, pending creation-time protection;
  #948 now proposes qualified experimental attempts. Mac/generated tests cannot validate signed
  device data protection, FileVault, locked playback, kill/power-loss behavior,
  physical erasure, or backup-system behavior. Foundation locality uses a path, NOT an
  FD-atomic API. Pinned identity brackets its query; cooperating owners must not rename/
  replace private ancestry. Hostile same-UID swap-and-restore is not prevented.
- One nonblocking exclusive flock on the never-unlinked durable Support `.owner` owns
  the namespace, not a lock inside disposable Caches. Retained sets retain that lock even if their actor is dropped.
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
allocation, shared-executor latency, or kernel syscall duration. A blocked filesystem
call is not interruptible by a Swift cancellation check. Cancellation checks occur
between bounded operations.

### #901: accepted metadata risk — explicit macOS capture only

Independent source and raw-receipt review supports retaining the existing schema
for the future explicit macOS capture path under the constraints below. This accepts
an existing unbounded materialization exposure plus bounded post-decode work, **not**
resource equality or a memory/latency guarantee. No production admission, privacy or
release approval, or #898 completion follows. C admission remains OFF. A projection
remains a separately reviewed alternative if a revisit trigger fires; no forced
re-download or new restriction on ordinary downloads is introduced.

Static source evidence in `ABSData/Stores/LocalItemStore.swift`:

- `captureLocalAudio` calls the keyed `fetchItem` helper once; that helper performs
  one limited item fetch. Capture does NOT call either `item` facade. It reads
  `model.media` once into a local value and passes that value to the DTO; no second
  item fetch or media accessor is introduced. Other queries fetch the connection,
  pending download parts and bounded file rows. This is source-level evidence,
  **not an instrumented SwiftData fault/decoder count**.
- Ordinary `item(serverConnectionID:libraryItemId:)` uses the same helper and
  `LocalLibraryItemDTO.init` reads the same `.media` attribute. Both are on the
  actual shared DownloadStore executor when composed with `init(sharingWith:)`.
  Ordinary local playback and deletion already use full item DTOs. Write observer
  notification can read every item for an observed connection. Ordinary download
  publication has no new metadata-size/track cap.
- Capture adds account/replacement/file checks, bounded post-materialization
  traversal/encoding and DTO file sorting, then the caller's file operations.
  The early selected-book limit refuses >128 tracks before `perform`, keeping the
  downstream source-count ceiling. That guard now throws the distinct
  `LocalItemStore.StoreError.audioCaptureTrackLimitExceeded`, so transcription can
  report the track-count bound instead of a generic metadata limit. Other metadata
  bounds still use `audioCaptureLimitExceeded`; no Data-to-Downloads mapping/dependency
  is added.
  Ordinary reads/downloads are unchanged, and C admission remains OFF. A selected
  podcast episode has one source; its containing podcast's episode count is NOT
  capped at 128. Both metadata/track guards are AFTER materialization, not allocation
  bounds.

The accepted engineering envelope, which C must enforce before enablement:

- macOS only, one capture in flight per storage, one active set plus one candidate.
- Capture only after an explicit user action. No automatic, background, launch,
  restore, prefetch, batch or retry capture; `busy` is not retried. Bindings are
  ephemeral and restart does not automatically recapture them.
- One keyed fetch and one `.media` access in capture's source; runtime SwiftData
  decoder count, initial allocation size and fault timing remain unknown.
- Post-materialization metadata budget <=1 MiB, <=4096 returned file rows,
  <=128 selected book tracks and downstream <=4 GiB logical audio bytes per set.
  A podcast's total episode count is not capped. No completed-transcript eviction.
- No hard memory, latency, shared-executor, item-hold or kernel deadline, clone/stat/
  unlink timing, corrupt-store safety, release-build or device performance claim.

Stop and review this decision if an ordinary read, observer, deletion or playback
path gains a materialization bound capture lacks; C adds automatic capture, more
than one capture per explicit user action, or extra materializations beyond capture
plus ordinary playback start; ordinary
publication gains a metadata limit; iOS enablement is proposed; new evidence shows
incremental cost scaling beyond the post-decode budget; or capture crashes/traps
where the same ordinary read survives. Do not increase timeouts, selectively retry
failed sizes or automatically switch schemas. The observed debug increments below
are accepted observations, not a performance threshold. Admission, directory
protection and cross-process qualification remain separate unimplemented C work.

### Generated observations — 2026-12-14

One authorized debug-build experiment completed all 21 fresh-process invocations
(seven shapes, each seed → ordinary → capture), with no retries or omitted shapes.
The three focused suites passed: 61 reported tests, including all track-count and
existing storage-error cases. Executed source frontier: B commit `6282482a` plus
seven-file WIP manifest `feea46c2a27d8b2ce5f585b8fae59e8a28038643e72cfa2b8c3aa21e77bee404`.
The one-time experiment predates the driver's finalization-only interruption fix
and its two Python regressions. The measured driver SHA-256 was
`2775538eb304248447dbac462c2b401fb07b5c5069eb3913fe7463c9ba40fe77`;
the measured Python unit source was
`349f4054374f3b5142893719c6e68514cb0765aebefaef6b534e859302804966`.
The Swift sampler, generator and guards are unchanged. The manifest above remains
the exact historical source identity, NOT evidence of a current-driver rerun.
The original dataset and the elapsed/peak table below are unchanged.

Each cell pair is **ordinary / capture**. JSON size is the generator's encoding,
not SwiftData's private representation. Peak RSS is process-lifetime high water,
not current resident memory or operation-exclusive allocation. Capture's callback
only increments a probe: these are not descriptor, clone or full admission timings.

| JSON MiB / tracks | API elapsed ms | Final process peak MiB | Capture outcome / callbacks |
| --- | --- | --- | --- |
| 0.5 / 2 | 20.42 / 33.34 | 49.78 / 51.34 | accepted / 1 |
| 0.5 / 128 | 24.90 / 37.50 | 50.36 / 52.05 | accepted / 1 |
| 0.5 / 129 | 24.86 / 24.39 | 50.44 / 50.33 | limitExceeded / 0 |
| 1 / 2 | 19.97 / 43.11 | 50.91 / 54.42 | accepted / 1 |
| 4 / 2 | 37.13 / 56.40 | 66.67 / 66.47 | limitExceeded / 0 |
| 16 / 2 | 187.53 / 207.28 | 117.58 / 117.70 | limitExceeded / 0 |
| 64 / 2 | 240.18 / 257.46 | 241.47 / 241.50 | limitExceeded / 0 |

Capture is **not resource-equal** to an ordinary read. In the single accepted 1 MiB
pair it took about 2.16× the elapsed time, with about 3.7 MB more high-water increase.
Both 64 MiB paths reached substantial memory peaks before capture's post-decode
rejection; the guard is not an allocation bound. These increments require the
stated engineering reassessment, not an invented performance threshold or an
automatic schema fallback. Ordinary reads accepted all shapes; synchronization
limits did not alter ordinary download/read availability.

There is one pair per shape, one host, debug code, shared OS/page caches, and a
fixed ordinary-before-capture order that can favor capture. Setup, first fault,
actor scheduling and validation are included. There is no statistical, optimized
release, hard-memory, malicious/corrupt-store, kernel-time or device guarantee.
Read-only reopening of these seven generated stores worked, not every possible
store. Raw receipts and full phase logs are retained with the qualification evidence;
collection status remains `observed-not-qualified`. C admission remains OFF.

### Generated harness — measurement support, not enablement

`LocalAudioCaptureQualificationTests` adds three ordinary (non-opt-in) test
methods: selected-book 128/129 (two argument cases), >1 MiB rejection, and selected
podcast with 129 containing episodes. They exercise actual shared-store capture,
including explicit perform-call probes (zero on rejection). The accepted book case
checks exact media key and track-index/ino/path associations. These probes prove
only the store callback boundary, not real FD syscall counts. The production
storage caller performs opens/clones inside that callback; its separate storage
regressions remain necessary. No frozen schema/custom decoder is instrumented.

`LocalAudioCaptureResourceTests.measure` is one NEW macOS-only opt-in declaration
using the existing Swift Testing `.enabled(if:)` convention. Without
`ABS_AUDIO_CAPTURE_QUALIFICATION=1` a normal package suite reports **one additional
skip, not a passing measurement**. It does not use `ABS_SLOW_TESTS`, so existing
slow-test CI cannot accidentally allocate 64 MiB fixtures. No old tests are skipped.
The existing `AudioSnapshotStorageTests` kind-4 over-track-limit case explicitly
expects the new exact store error; kind 0–3 typed errors and the shared no-residue
assertion stay unchanged. Validation must include this storage suite, not
just data tests; the recorded focused run did so. Unknown phases/absent required controls fail when explicitly enabled.

The planned commands use SwiftPM's default **DEBUG** configuration (no `-c release`).
Each receipt labels its compiled configuration via `#if DEBUG`; the driver requires
`debug` and labels the command manifest likewise. These observations are not
production/release performance evidence.

The Python driver runs seven configurations, in this fixed order:

| Generated JSON bytes | Tracks | Chapters |
| ---: | ---: | ---: |
| 524288 (0.5 MiB) | 2 | 1000 |
| 524288 | 128 | 1000 |
| 524288 | 129 | 1000 |
| 1048576 (1 MiB) | 2 | 1000 |
| 4194304 (4 MiB) | 2 | 10000 |
| 16777216 (16 MiB) | 2 | 100000 |
| 67108864 (64 MiB) | 2 | 100000 |

This order was chosen before ANY resource phases ran, to observe cheap track
boundaries before the largest inputs. Shapes/counts are unchanged; no reordering,
shrink, omission or resume after an experiment failure is authorized.

Each configuration has exactly three sequential `swift test --skip-build`
invocations filtered to `LocalAudioCaptureResourceTests/measure`: **seed, ordinary,
capture** (21 invocations total). Seeding uses the real publisher, saves, and its
whole process exits before either measurement opens the SAME persistent generated
store. Both measurement phases create a real DataStack and shared
DownloadStore/LocalItemStore; neither reconstructs or JSON-encodes the large input.
Ordinary calls the actual keyed `item` facade; capture calls actual
`captureLocalAudio` with only a perform-count increment (no FD/clone work).
The exact 1 MiB outcome is recorded, not assumed to pass both budgets. Larger JSON
and 129 book tracks must report the existing typed limit rejection and zero calls.
No wall-time or memory pass/fail threshold is asserted. Separate-process read-only
reopen/WAL behavior is untested; a failure at the first ordinary phase is an actual
stop result, not permission for a guessed code fix or reopen-mode fallback.

Generation fixes chapters/tracks first, then uses synthetic ASCII description
padding to hit the requested `JSONEncoder` byte count exactly; minimum-too-large
requests fail without changing shape. That encoded Data length is verified and
reported; SwiftData's private stored representation/length remains UNKNOWN.
Synthetic source IDs/inos/paths are associations, never historical edition proof.
Public SwiftData does not expose whether `.codable` materializes at fetch or first
access, nor raw attribute bytes. Exact fault timing and runtime decoder counts
remain UNKNOWN; no custom codec stand-in is called a real decode measurement.

Actual TEST-PROCESS metrics (receipt includes PID):

- `ContinuousClock` monotonic elapsed begins BEFORE DataStack/container/context/
  actor construction and ends after the ordinary read or capture return. This
  includes first-fetch/fault, framework setup and actor scheduling, plus small
  outcome/count checks; it is not a pure decoder microbenchmark.
- Darwin `getrusage(RUSAGE_SELF).ru_maxrss` records process-lifetime peak RSS in
  **bytes**, unlike Linux KiB. Baseline and final lifetime peaks and their arithmetic
  increase are retained. The increase can be zero if earlier framework/test startup
  set a higher high-water mark; it is NOT operation-exclusive allocation, an
  allocation bound or `peak - baseline resident`. Attribution remains uncertain.
  **Current resident baseline/final RSS is NOT COLLECTED**, not zero or fabricated:
  the optional Mach sampler and its two receipt fields were removed before any
  measurement. No mutable Mach C global or replacement C-bridge sampler is used.
- These are NOT SwiftPM/compiler/Python driver RSS. Each test receipt must come
  from a distinct PID, not its SwiftPM parent. Fresh-process does NOT mean cold
  disk: seed, compilation and preceding reads can warm OS/SQLite page caches.
  Ordinary always precedes capture, an intentional order/cache confound; no cache
  purge or statistical equivalence/causal claim is made. One pair per shape only.

### Rerunning the generated experiment

The recorded experiment ran once. Any rerun needs separate approval, reviewed
source and a fresh evidence namespace; successful collection is not authority for
automatic repetition. Coordinate with the repository's shared Apple build queue,
keeping its preserved-inode `lockf -k` admission through build, regressions and the
entire driver. The driver's environment flag acknowledges admission but does not
acquire or verify the lock. Check available disk and the complete wait/execution/
cleanup budget before starting.

Retain the commit identifier, any complete working-tree patch (including untracked
sources), source hashes, command manifest, full logs and outcomes. The three-suite
regression filter must include the existing storage cases as well as the new data
tests. These are the commands used by the recorded procedure; do not run them
merely because this document exists:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --build-tests --package-path Packages/AudiobookshelfKit \
  --scratch-path .build/swiftpm --jobs 2 --disable-automatic-resolution
swift test --skip-build --package-path Packages/AudiobookshelfKit \
  --scratch-path .build/swiftpm --disable-automatic-resolution \
  --filter 'LocalItemStoreTests|LocalAudioCaptureQualificationTests|AudioSnapshotStorageTests'
ABS_AUDIO_CAPTURE_QUEUE_ADMITTED=1 python3 scripts/qualify-audio-capture-metadata.py \
  --execute --source-pin '<reviewed-commit-and-working-tree-manifest>'
```

One build invocation, one focused regression invocation, then 21 fresh filtered
invocations: 23 Swift CLI invocations maximum. Source pin is a reviewed identifier,
not generation/edition authority; any WIP diff must be retained with it. One
invocation failure/trap, missing receipt, or safety time limit stops the ENTIRE
experiment and returns evidence to parent. No fallback, retry, per-size omission,
production hard limit, or automatic schema decision. Driver safety cutoffs are
180 seconds per invocation and 1800 seconds overall (including seeds), plus at
most 10 seconds TERM grace before KILL for its own invocation process group; these
are experiment safeguards, not performance acceptance criteria or new app limits.
The operator must approve them with the command manifest before any rerun.

SIGTERM and SIGINT handlers latch the first signal without raising asynchronously:
this avoids losing a child handle between OS spawn and `Popen` assignment, and
prevents repeated interrupts from aborting cleanup. Active invocation waits use
0.25-second slices solely to deliver a handled interruption at safe checkpoints
(no invocation retry); scheduling/kernel latency is not thereby guaranteed. A
handled interruption stops only the invocation's new-session process group with
TERM, up to 10 seconds grace, then KILL/reap, before writing stopped.json. It cannot
continue to later phases. The previous handlers are restored when the experiment
scope exits. Parent must keep its lock held until driver cleanup/exit finishes;
the script never acquires the lock or kills the parent's process group. Uncatchable
SIGKILL/external forced termination is not covered by this handler path.

Finalization checks the latch after writing `complete.json` and after the final
completion message, inside the same failure boundary. The final successful
checkpoint is the logical completion point; signals arriving after that check
are outside this detection contract. A latched signal during completion I/O or
printing raises an interruption rather than returning success. Both `complete.json`
and `stopped.json` may coexist and are preserved: completion text or a complete
file alone is not terminal success. Accept collection only with process exit0,
complete valid receipts, and NO stopped marker. No artifact is deleted/overwritten
to conceal interrupted finalization, and no hard-SIGKILL guarantee is added.

The standalone pure-Python controller regression command is:

```sh
python3 scripts/qualify-audio-capture-metadata-tests.py
```

Three original unit methods check exact owner-only seed layout with its log open outside
the case; signal latching during mocked spawn/handler restoration and reentrant
interrupt suppression; and actual SIGTERM of an isolated fake-CLI controller,
including a second SIGINT during cleanup, TERM/KILL group ownership, descendant
exit, stopped artifact and no later stage. The fake CLI uses only private temporary
files/Python processes, not SwiftData, Swift, stores or resource evidence. The
unit command is intentionally standalone, not added to an existing CI/mise task.
All three tests passed on the measured driver before the experiment and again in
the normal local gates (10.356 s and 10.485 s respectively). Those are controller/
layout checks, not resource measurements or a hard-SIGKILL cleanup guarantee.
Two later deterministic finalization regressions call real `main`, `write_json`,
`read_receipt` and the installed interrupt latch, using fake invocation receipts
and JSON-write/print hooks in a private temporary repository. They inject SIGTERM while
complete JSON is being written and SIGINT at the final print. The fake timings,
PIDs and peak values are unit fixtures, NOT measurement evidence; no Swift process
or SwiftData store is used. The updated five-test suite passed. A pure-Python
negative control removing only the two post-I/O checkpoints made both new tests
fail with `ExperimentInterrupted not raised`; restoring the exact driver bytes
then passed all five tests again (10.394 s). No resource experiment was repeated.

Only a unique canonical `.build/audio-capture-metadata/run-UUID/` namespace is
used for generated stores, WAL/SHM, logs, marker/manifest and test-process receipts.
Root/shape markers and explicit phase/size/chapter/track/store UUID controls are
checked; no arbitrary external database path is accepted. Generator bounds are
64 MiB JSON, 100000 chapters, 129 tracks. Disk usage of SwiftData representation is
not predicted from JSON size. Logs are shape-prefixed siblings in the run root
(`<shape>-seed.log`, `<shape>-ordinary.log`, `<shape>-capture.log`), never inside
the generated-store case. Thus opening seed.log before spawn leaves the case
contents exactly `[.owner]` for that HISTORICAL v1 run; current v2 expects an empty cache namespace. All artifacts
are preserved; the script has NO file cleanup/removal or user-stack opening path.
Parent reviews command-manifest.json, 21 phase JSON/run-root-log pairs, seed
manifests, complete.json and any stopped.json, together with the actual process exit.
Completion is labelled `observed-not-qualified`; parent independently assesses
cost differences and whether any result is materially worse before risk acceptance.

This slice does not prove bounded memory, immediate unlink wall time, production
sandbox/root/flock/crash behavior, iOS protection, device or privacy release
qualification. Those remain separate gates; C stays OFF.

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
private modes and the historical v1 backup readback; they do not qualify current v2 storage.

These are generated package-process results, not real-player/mapping or sandboxed
app/device acceptance. No simulator or hosted `test:app` ran. The iOS guard was
not executed here: `test:kit:ios` covers only four ShakeDetector methods, not this
new suite. An appropriate targeted CI/platform route and independent exact-head
A-only review remain required; B/C cannot infer production enablement from these
local checks. Exact commands, failures and log locations are in the continuation
report/PR evidence.

## Historical layer B (#897): real player binding and deletion/start exclusion

**Still not enabled.** No production code captures or admits a set (#898 supplies the origin-bound
admission), so the manager-owned provider answers "none admitted" and ordinary downloaded files
play unchanged, on every platform. That Layer B foundation refused iOS snapshots.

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
