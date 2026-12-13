# Generated EPUB follow-along control (#890)

**Status: focused iOS generated control passed 5/5 on 2026-12-13.**
The real reader/epub.js + raw-AVPlayer journey executed without a scheduler shim.
See [failing-first/passing results and remaining gates](epub-follow-along-results.md).
This is fixture feasibility, not production-library support or publication approval;
macOS compilation/hosted execution and full repository gates remain outstanding.

On 2026-12-13 the owner promoted EPUB/audiobook follow-along ahead of the
remaining account-correctness backlog, superseding EPUB-last ordering. See the
[dated release audit and priority update](../release-checklist.md). The bounded
control targets #890 toward #803; it does **not** complete #818 or enable
production extraction. No source/account, sandbox, privacy, visibility, review
or validation gate was waived. Pairing still requires user confirmation.
Processing the currently loaded section despite native occlusion is allowed;
document-hidden, non-rendered and unsafe content remains excluded.

## Scope

`AudiobookshelfTests/EPUBFollowAlongTests.swift` consumes
`EPUBFollowAlongFixture.swift`, the actual bundled `reader.html`, `reader.js`,
epub.js and scheme handler. Only the test bundle contains privileged
instrumentation. Production commands, diagnostics (including `unverified`,
which still denies extraction), progress and release behavior are unchanged.
There is no arbitrary-book loader or production follow-along API.

The source generates one original plain-XHTML chapter with an emoji, decomposed
accented text and multi-node emphasis/strong ranges, a four-second original
silent PCM WAV, a `PlaybackTimeline` and two synthetic `TimedTranscript` cues.
The audio consumer is a **raw AVPlayer, NOT the app's AudioEngine**. Global cue
time equals item time only because this fixture has **one track with zero start
offset**. No app-engine loading, track switching or arrangement mapping is
exercised. A synthetic transcript is not Speech output, narration identity or
same-edition evidence. No network, user media, model, dependency or target is
needed. The fixture's cleanup removes its WAV; no persistent pairing/transcript
storage is added. The focused iOS run exercised these paths; this does not
establish app-engine or physical-device behavior.

The cross-platform source owns an iOS `UIWindow` in a foreground-active
scene or a visible macOS `NSWindow` in an already-active host application. It
changes no global activation policy, security setting or unrelated window.
It checks native foreground state and visible parent/iframe documents, the
browser function's native-code signature and unchanged `requestAnimationFrame`,
and requires two original browser frames. There is **no timer shim**. The
signature check is a fixture assertion, not defense against arbitrary privileged
function spoofing. The iOS run delivered original frames and passed these checks;
macOS compilation and hosted normal-rendering support remain unproven.
A hidden/inactive host fails rather than substituting scheduling or pretending
that rectangles alone prove visibility.

## Exercised iOS live and reverse journey

The passing first test exercises actual raw-AVPlayer paused seeks at
0.25/2.25/0.5 seconds and bounded text/CFI round trips, followed by independently
constructed paragraph-two text-node Selection endpoints and an audio seek to
2.0 seconds. It does not feed an anchor's stored CFI back as its reverse control.
Reverse lookup compares exact text and UTF-16 section offsets, **not CFI string
identity**, so equivalent selection boundary representations can map correctly.
Start endpoints are biased to the next node at a text boundary; end endpoints
to the previous node. Both cue ends and exact Swift UTF-16 arrays are asserted,
including the decomposed accent; Swift canonical-equivalence equality alone is
not used for text evidence.

Live follow-along is implemented, not replaced by a paused lookup: the source
installs a real `AVPlayer.addPeriodicTimeObserver`, looks up the observed item
time in `TimedTranscript`, and updates the actual attached epub.js highlight
while playback continues. The test requires both cues' highlighted text during
playback, a changed CFI and attached SVG rectangles before pausing/closing.
The focused iOS run passed this live transition, bounded update-state and
close-during-playback control. Intermediate raw CFI strings/timestamps were not
printed; the evidence is the source assertions plus the retained passing result,
not invented trace samples or a physical-device claim.

The observer uses the main queue, one drain task/in-flight WebKit update and
one coalesced latest time, not an accumulating task/tick queue. Closing removes
the observer, clears the pending time, cancels the drain task, advances the
native epoch, detaches/closes the reader and settles pending native JavaScript
waiters. A late callback cannot publish a highlight result after closing.
Stopping/replacing waits for the old update before changing the JS follow epoch;
book/frame identity is also checked at each use. Tests assert bounded observer
state, close-during-playback cleanup and navigation retirement. Each JS waiter
has a 15-second watchdog; timeout closes the owned fixture instead of retrying.

Only the owned player is muted. No audio-session category, activation or route
is configured. Programmatic Selection is not physical touch/accessibility proof;
simulator or hosted silent playback would not prove physical-device audio.

## Bounds, matching and invalidation

Before **WebKit argument serialization**, Swift checks 1–16 nonempty cue texts,
each at most 4,096 UTF-16 units (scanning at most 4,097 units per string).
Rejected alignment sends no caller text and clears existing JS anchors; tests
check the transfer counter does not advance and the previous cue is unusable.
The fixed transcript's highlight text is also bounded natively before transfer.
JS retains matching guards as defense in depth, not the native transfer boundary.

Capture walks at most 128 body nodes and 4,096 UTF-16 text units of the known
original generated body, accepts attribute-free paragraph/emphasis/strong nodes
and requires exactly the production sandbox value `allow-same-origin`. The
whole light DOM is bounded before snapshot serialization, including stale
mutations: at most 256 nodes, 128 attributes and 16,384 UTF-16 units of names,
text and attribute values. Node/text/child/attribute counts reject before building
the snapshot; no `outerHTML` or `innerHTML` serialization is used. An attribute
value is accessed before its length can be charged. These bounds do not bound
WebKit internals, initial archive processing or arbitrary privileged writers.

Alignment searches the bounded text and rejects absent/repeated occurrences,
reversed order and overlaps. Each range must round-trip through actual epub.js
CFI conversion with identical text-node endpoints, offsets and exact text.
No fixture IDs, metadata or authored narration overlays establish alignment.
`synthetic-exact-only` describes unique ordered substring equality, not a
probabilistic quality estimate or narration/edition match. The repeated
`A bell.` passage must return ambiguous rather than choose an occurrence.

Every use checks captured book/rendition revision, single live view, the attached
iframe's **current contentDocument identity**, contents document, exact sandbox,
visible documents/native scheduler and bounded light-DOM snapshot. Stale state
is not recaptured. A connected retained old body is not frame ownership.
Body changes, oversized DOM changes, same-text book replacement, frame navigation
and extra sandbox tokens have rejection controls. These are fixture-session
checks, not generic account authority or durable source-byte identity.

## Parent validation route

The tests/helper are included in source for **both macOS and iOS**, so normal
hosted macOS `test:app` can compile/run the suite rather than silently exclude
an iOS-only file. Only iOS has been compiled/executed so far. This creates a
macOS coverage path; it does **not** establish successful hosted rendering. Local macOS app-hosted execution remains blocked by #801:
do not retry it or change global activation/security to manufacture evidence.

After an authorized truly available slot and disk preflight, a focused **HOSTED
macOS** run can use the existing selector-forwarding task:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
ABS_XCODEBUILD_JOBS=2 MISE_TASK_RUN_AUTO_INSTALL=false \
lockf -t0 -k "${TMPDIR:-/tmp}/xbuild-${USER}.lock" \
mise run test:ui -- -jobs 2 -parallel-testing-enabled NO \
  -only-testing:AudiobookshelfTests/EPUBFollowAlongTests \
  -resultBundlePath <unique-evidence-path>/Tests.xcresult
```

This is a parent/hosted gate recipe, **not a command executed by this lane**.
The required full hosted `test:app` gate still applies. If the hosted host cannot
supply normal foreground rendering, preserve the exact failed stage and request
a focused iOS gate decision; do not fall back to timers/offscreen probes or a
new large CI runner. Parent separately authorized the recorded local iOS gate
after resource recovery, plus one rerun for a concrete collection-API bug; this
was not a macOS substitute. A failed required macOS check stays failed until
an evidence-backed harness fix or explicitly scoped gate change is reviewed.
An authorized iOS run uses the same existing `test:ui`
selector forwarding with `ABS_UI_PLATFORM=ios IOS_SIMULATOR_ID=<owned-udid>`.
Use only an exclusively owned simulator, record its name/UDID and clean up only
that device. Recheck >=25 GiB before app builds/device creation; stop below20 GiB.
The recorded two devices were verified deleted after their runs. Further Apple
slots or device work require parent coordination; no old device may be borrowed.

## Remaining production gates

The known original provenance/simple-body checks are **not** arbitrary styled
content visibility validation or a complete CSSOM/shadow/animation defense.
Normal renderer-generated styles are trusted here only because source bytes
and privileged writers are fixture-owned. Nonempty rectangles alone are not
proof of glyph visibility. Never reuse this helper as production extraction or
silently partially accept unsupported content.

Production enablement still needs #818's safe source/visibility boundary,
account/book/audio lifetime authority, trustworthy ebook and ordered audio byte
identity, a shared immutable audio arrangement for player and mapping,
user-confirmed pairing (#809), real narration/transcription alignment quality
and confidence evaluation (#803), multi-track/offset/rate/interruptions,
privacy/storage/removal policy, offline/reopened anchors and physical-device/
accessibility validation. This fixture proves no rights/permission to process
user media. Changed-file Swift formatting/lint and the focused iOS gate passed;
full lint/package/tools/project gates, macOS compilation/hosted execution and
independent exact-head review remain outstanding.
