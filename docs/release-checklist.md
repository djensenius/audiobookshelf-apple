# Native client finish plan

Planning audit: **2026-12-12 (EST; 2026-12-13 UTC)**, main
`118b923dbecd771e67c38c7e096fd461bac37f41`; queue counts and the #832 decision
refreshed the same day. GitHub issues are authoritative for live
implementation/review evidence. This is a finite work queue, not a claim that the
app is release-approved or that every issue is an independent blocker.

**48 open issues (dated audit):** 15 correctness, 9 acceptance, 13 feature, 2 EPUB (then last),
2 parked (#846, #822) and 7 open tracking rollups (#6, #7, #9, #10, #11, #12, #15).
The audit began with 48 open issues; closing #13 left 47, and the newly created
correctness child #885 brought the count back to 48. Those figures are dated
snapshots, not conflicting audits.

## Scope and decisions

- Original legacy feature parity was approved in #111 on 2026-12-02. Legacy
  Nuxt/Capacitor/Android sources have been removed (#112/#113).
- Internal TestFlight builds are recorded as iOS **0.1.0 (6)** and macOS
  **0.1.0 (4)**, previously VALID. This audit did not query App Store Connect;
  availability/expiry and tester access must be checked before distribution.
- The owner confirmed real CarPlay operation on 2026-12-12 (#739 closed).
  This does not supply a build-specific result for every #210 scenario.
- **Priority update, 2026-12-13:** the owner moved EPUB/audiobook follow-along
  **ahead of the remaining account-correctness backlog**, superseding the
  2026-12-12 EPUB-last ordering. Start with the bounded generated-fixture #890
  journey toward [#803](https://github.com/djensenius/audiobookshelf-apple/issues/803)
  and the [#6 release scope](https://github.com/djensenius/audiobookshelf-apple/issues/6).
  It remains desired for the first release; no source/lifetime, sandbox, visibility,
  privacy, review or validation gate was waived. See the
  [control and current evidence](testing/epub-follow-along-fixture.md).
- Transcription remains desired work; this audit does **not** authorize dropping
  it from the first release. Foundations are not a shipped transcription feature.
- **#724 policy approved:** on ambiguous session-sync HTTP 403, stop the automatic
  retry loop, retain unsynced time locally, retry after the next sign-in/reconnect,
  and provide a manual **Retry sync** action. Preserve originating account/session
  ownership; do not blindly replay time into another session or claim exactly-once
  server delivery. Implementation and crash/race tests remain outstanding.
- **#832 is in progress, not fixed.** The owner approved resuming it on 2026-12-12
  (superseding the earlier parked decision) and asked for parallel work. It is a
  reproduced correctness defect: an old refresh rejection can clear credentials
  after A → B → A. Dependent work (#830, then #828, #827 and #823) remains blocked
  until #832 is actually delivered and reviewed; approval is not a fix, a passing
  test or a server-side rollback guarantee.
- Rare reset/crash/downgrade recovery #846 was explicitly deferred previously.
  Its retained files/storage-accounting/privacy limitations remain visible there.

## Queue classification

Every open issue has one primary `release:*` label. These are planning
buckets, not new severity findings or permission to close/defer an issue. A
correctness item needs a fix or explicit release-risk acceptance; a feature item
needs delivery or a separate owner scope decision. Blocked items stay blocked.

### Correctness — resolve or explicitly accept before release

| Issues | Deliverable / boundary |
| --- | --- |
| #754, #755, #792 | Session/HTTP-context ownership and external request rejection identity. Realtime migration is delivered; playback and remaining caller/restart guarantees are not. |
| #802 | Coherent client/credential origin through session transitions. A pending same-account sign-in currently reproduces old proxy headers with a new token. |
| #829, #830, #832 | Explicit logout survives expiry during flush; old activation and old in-client refresh rejection cannot expire a later activation. #832 is in progress; #830 depends on it. |
| #828, #827 | Nonblocking, origin-fenced reconnect, then one process-scoped recovery owner for main/reader/CarPlay scenes. Not a monitor-only wiring task. |
| #833, #835, #836 | Safe cancellation/finalization, bounded completion handling, durable progress bookkeeping and retry. Transactional local-item handoff has landed; complete acceptance has not. |
| #885 | Scoped in-progress child of #833: reject missing staged bytes without exact in-memory completion-publication proof, while preserving retry after the file move or store save. It does not resolve #833's broader dispatch/finalization work, which remains open. |
| #831 | Cancel same-media replacement and stop matching playback before deleting audio; fence lazy/in-flight playback acquisition and late transfer publication. |
| #724 | Access-loss audit and approved retained-sync recovery policy, plus independent RSS/realtime access-loss behavior. |

There are **15 issues** in this bucket. Deliver the account and download changes
as separately reviewed slices within repository limits. Coordinate overlapping
writers serially; use an ADR for a boundary spanning multiple features/modules.

### Acceptance and validation

| Issues | Remaining evidence |
| --- | --- |
| #18 | Signed Debug runs on iPhone and Mac, and explicit App Group/keychain access verification; distribution upload alone is insufficient. |
| #46 | Actual macOS UI execution locally and in CI. Automation Mode currently prevents it; a green wrapper/step that skips execution is not a pass. |
| #108 | Archive privacy report, App Store Connect metadata/privacy answers and review demo-server arrangement; credentials only in review notes. |
| #115 | Updated docs, link checks and independently validated README-only build; no public TestFlight link is invented. |
| #210 | Device/server, offline/upgrade, VoiceOver, keyboard and other manual scenarios, each with build/date/device/server evidence. |
| #705, #865 | Remaining accessibility/iPad flakes and retry-aware validation. Delivered Settings helper and failure diagnostics do not close all acceptance. |
| #746 | Cover-cache test under-load failure investigation; no reproduced root cause yet. |
| #801 | Local XCTest handshake diagnosis remains open; the approved hosted app-test gate permits independent delivery meanwhile. |

There are **9 issues** in this bucket. #801 is not a blanket implementation blocker.
#46's macOS UI requirement is separate and has not been waived by the hosted
app-test workaround.

### Feature completion / polish — not silently deferred

| Issues | User-visible completion target |
| --- | --- |
| #810, #811, #812, #823 | Long-lived sign-in, launch/foreground and best-effort background refresh, offline usability and safe reauthentication after rejection. Depends on account correctness work. Server-lifetime docs #813 are delivered. |
| #726, #798 | Origin-safe read-only session listing first; destructive revoke/logout-all needs its own verified semantics and controls. Depends on #802. |
| #725 | Version-gated progress/bookmark endpoints after credential-ownership prerequisites, with older-server fallback. |
| #747, #753 | Content-sensitive downloaded-cover identity, then active player/Now Playing refresh without a new playback session. Snapshot/resource/offline behavior remains unresolved. |
| #774, #808, #820, #826 | End-to-end on-device transcription/read-along: bounded jobs, coherent audio generations, durable logout retirement, publication, viewing and seeking. Existing unwired foundations are not feature completion. |

There are **13 issues** in this bucket. For transcription, require an actual
end-to-end journey using generated/authorized fixtures before adding more detached
models. Ordinary tests must not process user audio or acquire Speech assets.

### Promoted on 2026-12-13 — EPUB follow-along

- **#818:** bounded extraction with reversible CFIs and real caller authority;
  rejection-only inspection is delivered. Strict opt-in current-section preparation
  is under review (ADR 0011), not general extraction or release-quality follow-along.
- **#803:** matching/alignment, follow and reverse seeking, confidence/error states,
  consent and measured quality/resources on suitable material.

These **2 issues** were classified last in the dated audit; that ordering is now
superseded by the owner's promotion above. #890 is the generated-fixture
feasibility slice, not completion of #803/#818. First-release scope still requires
an explicit decision; current implementation/evidence is tracked separately in the
[fixture results](testing/epub-follow-along-results.md).

### Parked / deferred by an existing decision

- **#846:** owner-deferred rare reset/crash/downgrade recovery; retain its documented
  storage/privacy limitations in release-risk review.
- **#822:** standalone retention model parked after compatibility review. Do not merge
  overlapping abstractions without a concrete production consumer and valid adapter.

These **2 issues** are not a source of unreviewed code to merge just to close tickets.

### Tracking / phase rollups

**#6, #7, #9, #10, #11, #12, #13, #15** were the **8 umbrella issues** at the
start of the audit, not eight additional missing features. #13 was subsequently
closed against the recorded #111 owner approval, leaving 47 open issues; #885
was then added, so the current total is **48 open issues**, of which 7 are open
rollups (counted above, not additional work). Reconcile historical exits with actual acceptance and refer
residual work to the queues above.

- #7: first internal TestFlight exists; local `mise run test` remains affected by
  #801 even though hosted tests are the authorized delivery gate.
- #9/#11: playback/offline implementation exists; retain exact real-server/device
  exit evidence and current correctness follow-ups, not duplicate implementation tasks.
- #10: legacy browsing equivalents are implemented; macOS UI evidence remains #46.
- #12: physical CarPlay criterion is satisfied; Duo poses and full Mac keyboard use
  still require evidence.
- #13: closed as completed against the owner parity approval recorded in #111.
  Remaining accessibility/regression work stays open in #705/#865/#210; closure
  does not invent a fresh manual test or public-release approval.
- #15: native-only source cleanup and internal uploads are delivered. Internal beta
  is not external Beta App Review or App Store readiness (#108/#115).

## Finite release acceptance checklist

- [ ] Every correctness issue above is delivered or has explicit owner risk acceptance.
- [ ] Every feature above is delivered or has an explicit release-scope decision.
- [ ] #832 is delivered and reviewed, or its risk is explicitly accepted; no dependent
      feature (#830, #828, #827, #823) is called unblocked before then.
- [ ] Exact candidate SHA passes applicable automated checks and review. No missing,
      pending, failed or cancelled result is treated as green or skipped.
- [ ] macOS UI actually executes locally and in CI (#46); remaining UI/a11y issues
      have evidence-backed fixes or explicit release disposition.
- [ ] #210 candidate regression records exact TestFlight builds, including old-build
      download migration, termination/relaunch, airplane-mode listening and reconnect.
- [ ] Signing/App Group/keychain runtime checks are recorded (#18).
- [ ] Privacy report, metadata/privacy/support URLs and demo-server setup are complete
      (#108), with external TestFlight review performed if distributing externally.
- [ ] Documentation/link checks and independent README-only build are recorded (#115).
- [ ] EPUB release-scope decision records the promoted priority; no silent deferral
      or claim that the generated feasibility slice completes #803/#818.
- [ ] Clean checked candidate is uploaded through the documented Fastlane path;
      actual platform build numbers, processing state and access are recorded.
- [ ] Owner approves that candidate for its intended distribution scope.

## Validation rules and audit limits

#801 records owner authorization to use exact-head hosted CI `test:app` while local
macOS hosted tests stall. Local package/tools/lint/project checks still apply. It
also records permission for app/package PRs to omit `ready-to-ship` and merge with
UI jobs **skipped** on the exact head if every other gate is met, with authorization
and evidence recorded per PR. This never overrides a failed/pending/cancelled suite.

Main CI run **49054059501** and Repo lint run **49054059585** completed
successfully at `118b923db`; the previous main CI **48990962378** also passed. Nightly UI run **48945731361** on
`c9d241716340bacf614e05c44753b1cdab7d4eca` reported 58 Duo tests (5 skipped,
0 failures) and 7 iPad tests (0 failures, no iPad retry). Its macOS step explicitly
skipped execution for disabled Automation Mode. This is not final-candidate evidence.

This planning pass does not run app builds, grant manual acceptance, modify machine
security/Automation Mode, publish a release, or discard source/evidence worktrees.
See [release.md](release.md), [parity.md](parity.md) and the linked issues.
