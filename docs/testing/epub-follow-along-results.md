# #890 generated-fixture evidence checkpoint

**2026-12-13 — focused iOS control PASSED 5/5; remaining gates required.**

The [generated control](epub-follow-along-fixture.md) now has an executed
reader/epub.js + raw-AVPlayer journey without a timer shim. This demonstrates
only the original, plain-XHTML synthetic fixture—not production extraction,
real narration alignment, AudioEngine support, macOS behavior or release readiness.

## Source and bounded gate

Original base: `1d62f6273746ccb85cf2c64778e2624b7da08ee0`.
The static draft `d466d8fdc60cbd0e1971f01509297bbd60c3232d` had never run.
Parent lifted the resource hold after coordinated cleanup restored headroom and
authorized one first gate, then one concrete harness-API correction/rerun.
Passing Swift files are identified by `built-source-hashes.json` in the second
run directory; the implementation handoff records the resulting local commit.

Both gates used Xcode.app, the same canonical `xbuild-${USER}.lock`, two build
jobs, changed-file Swift formatting/strict lint, `build-for-testing` and selected
`test-without-building`. Build and test children had bounded timeouts. Both
checked >=25GiB after lock acquisition and before device creation. No local
macOS test:app attempt, script-policy/global setting change or new runtime was used.

## Failing-first evidence

Early 120/600-second resource admissions are retained at
`.build/epub890-evidence/build-admission-first.log` and `coordinated-first.log`;
they never entered the runner and are not test failures.

The first **actual** run is retained under:

`.build/epub890-evidence/gate-61c2505b-20261213/`

- Changed-file format/strict lint and iOS build-for-testing: exit0.
- Five tests executed: **0 passed / 5 failed**, xcodebuild exit65.
- All failed at capture with `TypeError: undefined is not an object
  (evaluating 'view.iframe')` after native-rAF/foreground setup.
- The concrete bug was using `rendition.views()[0]`: vendored epub.js returns
  a Views collection with a length, not a subscriptable array. The fix uses the
  audited `manager.views._views` array consistently, checks Array/single-view,
  displayed/current iframe/document identity and rejects unavailable state.
- `foreground-first.log` and `foreground-first.xcresult` preserve the failure.
  No timer shim, relaxed assertion or generic rendering-failure retry was used.
- Xcode's post-test diagnostic collector separately reported an internal
  unprefixed `xcrun simctl` error72. Direct prefixed commands worked; this warning
  is not established as the cause of the JavaScript test failures.

## Passing incremental run

Retained under:

`.build/epub890-evidence/gate-61c2505b-api-fix-20261213/`

Changed-file format, strict lint, incremental build-for-testing, boot and
selected test-without-building all exited0. The Swift Testing result reports
**5 tests in1 suite passed in14.575seconds** (not the empty XCTest wrapper).

| Test | Result / duration |
| --- | --- |
| `generatedCFIsFollowRawPlayerWhilePlayingAndIndependentSelectionSeeks` | passed,4.031s |
| `mismatchedRepeatedReorderedAndNativeBoundedControlsDoNotGuess` | passed,2.616s |
| `replacementAndActiveFrameNavigationInvalidateIdenticalText` | passed,3.986s |
| `oversizedStaleDOMRejectsBeforeSnapshotSerialization` | passed,1.958s |
| `sandboxMustHaveExactlyTheProductionToken` | passed,1.976s |

Evidence includes `foreground-first.log`, `foreground-first.xcresult`, build and
format logs, individual exit-status files, exact runner scripts, source hashes,
ownership/cleanup records and disk preflights. No completed log was overwritten.

The passing assertions exercise original native browser rAF, visible parent and
iframe, exact script-disabled sandbox, exact UTF-16 text and CFI text-node
round trips. The two returned section ranges match `[0,27)` and `[27,75)`.
The text includes `The lantern 😀 meets cafe\u0301.` (decomposed accent) and
`Beyond the bridge, stars return. A bell. A bell.`. Actual paused-player time
was within20ms of0.25/2.25/0.5seconds and the independently constructed
paragraph-two selection mapped to an audio seek within20ms of2seconds.

A real periodic AVPlayer observer updated attached epub.js highlight marks
while `player.rate > 0`, first before2seconds and then at/after2seconds. The
passing control requires at least2 updates, maximum1 in flight, at most1 pending
time and no late result publication/observer/pending/in-flight update after close.
Mismatch, repeated passage, reordering, native count/UTF-16 limits, body/oversized
DOM mutations, same-text replacement, frame navigation and extra sandbox tokens
also passed their rejection assertions.

Successful raw CFI strings and intermediate player timestamp samples were not
printed as a separate trace. Do not invent them: the retained result plus exact
source assertions are the evidence. Nothing establishes glyph visibility for
arbitrary styled content, physical audio quality or real narration confidence.

## Owned devices and headroom

Both were exclusively created for this lane on installed iOS27.2, iPhone17Pro:

- First: `82C19EEF-230E-4328-833A-2D5B9B1F1D78`,
  `abs-epub890-61c2505b-20261213-owned`.
- Incremental: `E12C3696-62F1-4D76-8833-1AA8DB48E4FD`,
  `abs-epub890-61c2505b-api-fix-owned`.

Each runner installed its EXIT cleanup trap before creation, recorded exact
unique name/owner first and UDID immediately, verified ownership before boot
and cleanup, preserved original test exit separately, then shutdown/deleted
ONLY that device. Both cleanup exits are0 and exact name/UDID absence was
verified. No borrowed/reset/unrelated device was touched. Latest post-cleanup
sample was66692088KiB free (about63.6GiB); future work must recheck headroom.

## Still required before publication

1. Independent exact-head review of the actual tested helper and updated docs.
2. Full local lint/package/tools/project gates; changed-file strict lint is not
   the full repository gate. Known WaitBudget/server/opt-in skips are not passes.
3. macOS compilation (a separately coordinated build-for-testing slot if needed)
   and focused/full **HOSTED macOS** execution under #801. Do not retry the broken
   local macOS host unchanged. Original-rAF foreground NSWindow support is unproven.
4. Preserve one precise stage if hosted normal rendering fails; assess harness
   versus environment. A failed required macOS check stays failed until a reviewed
   evidence-backed fix or scoped gate change; this iOS pass cannot replace it.

Raw AVPlayer is not the app's AudioEngine. One zero-offset track does not validate
multi-track arrangements, source/account identity, pairing confirmation,
real alignment quality, privacy/storage policy or physical accessibility.
The [priority promotion](../release-checklist.md#scope-and-decisions) waived none
of these #803/#818 production boundaries or publication gates.
