# #890 generated-fixture evidence checkpoint

**2026-12-13 — NOT BUILT / NOT RUN. FROZEN FOR PARENT GATE.**

The [draft control](epub-follow-along-fixture.md) has no executed end-to-end
feasibility result. Its tests are source, not passing evidence. No local
result bundles exist yet. The original source base is
`1d62f6273746ccb85cf2c64778e2624b7da08ee0`; any local draft checkpoint must
remain labelled uncompiled/unexecuted until actual gate evidence is recorded.

## What happened

- The initial 120-second shared-lock admission expired before formatting/building.
- A parent-approved coordinated 600-second admission also expired, exit75,
  `lockf: ... xbuild-david.lock: already locked`.
- Logs are preserved locally under `.build/epub890-evidence/` as
  `build-admission-first.log` and `coordinated-first.log`. They are resource
  admission failures, **not failed tests or proof of feature infeasibility**.
- Neither runner entered. No Swift format/compiler/build/test command executed,
  no EPUB/WAV runtime fixture was generated and no simulator was created.
  There is no device UDID, playback evidence, foreground CFI result or xcresult.
- Parent imposed a resource hold: no Apple build/test/format/device retries by
  this lane. The static correction pass did not request another slot.

## Static correction scope (not runtime passes)

The follow-up corrects start endpoint bias, reverse selection matching using
UTF-16 offsets rather than CFI spelling, native pre-serialization input limits,
bounded live-DOM snapshots, exact sandbox matching, native browser-rAF/visible
checks and exact UTF-16 assertions. It adds observer-driven highlighting while
raw AVPlayer is playing, bounded one-in-flight/coalesced state and close/stale
invalidation assertions. It also makes the helper/tests cross-platform with
owned UIWindow/NSWindow hosts so normal hosted macOS app tests include them.
These changes have **not been compiled or executed on either platform**.

Permitted Node syntax, shell syntax, whitespace/source checks are reported in
the implementation handoff. They cannot establish DOM, CFI, foreground layout,
WebKit lifecycle, real audio-player behavior or Swift type correctness. No
fake/shim DOM or scheduler result counts as runtime evidence.

## Required next evidence

1. Parent review of the final static diff and exact draft source SHA.
2. A truly available serialized Apple slot and >=25 GiB free before app/device
   work; formatting and build with concurrency2. No lock preemption/cache purge.
3. Focused hosted macOS tests using original browser rAF, then the normal
   required hosted app gate. Local macOS host #801 is not to be retried unchanged.
   Foreground NSWindow/host behavior is explicitly unproven; if it fails,
   preserve ONE precise lifecycle/visibility/rAF stage failure and assess host
   versus harness, not feature infeasibility. Parent approved seeking a separately
   authorized focused owned-iOS app-test alternative, not executing it now. A
   failed required macOS check remains failed until a reviewed evidence-backed
   fix or explicitly scoped gate change; an iOS pass cannot replace it.
4. Actual returned exact UTF-16 text, CFI endpoint/boundary, player seek and
   observer-driven highlight results, including rejection/close controls.
5. Unique logs/xcresult and owned-device cleanup record if iOS is authorized.
6. Applicable package/tools/lint/project gates and independent exact-head review.

No scripts, unsafe-eval, vendor changes, production extraction or user media are
introduced. Raw AVPlayer is not the app's AudioEngine; one track with no start
offset does not validate multi-track arrangements or source/account identity.
The [release priority update](../release-checklist.md#scope-and-decisions)
promotes EPUB work but waives none of these gates or #803/#818's production work.
