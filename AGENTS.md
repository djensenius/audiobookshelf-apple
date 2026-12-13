# AGENTS.md

Instructions for coding agents (and humans) working in this repository.

## Project goal

Build a native SwiftUI client for self-hosted [Audiobookshelf](https://www.audiobookshelf.org)
servers that runs on iPhone, iPad, iPhone Duo (foldable), Mac, and CarPlay,
replacing the Nuxt/Capacitor app this repository was forked from. Track work in the
[issue tracker](https://github.com/djensenius/audiobookshelf-apple/issues).

## Layout today

### Native app

| Path | What it is |
| --- | --- |
| `Audiobookshelf.xcodeproj/project.xcproj` | Xcode 27.2 JSON project: app target `Audiobookshelf` (iOS, iPadOS, native macOS; no Catalyst), widget extension `AudiobookshelfWidgets` (embedded in the app), test target `AudiobookshelfTests` and UI test target `AudiobookshelfUITests` |
| `Audiobookshelf/` | App sources (synchronized folder), `Info.plist` fragment (ATS, background audio, CarPlay scene), entitlements (`Audiobookshelf.entitlements` macOS, `Audiobookshelf-iOS.entitlements` iOS, `Audiobookshelf-AdHoc.entitlements` for ad hoc `test:app`) |
| `AudiobookshelfShared/` | Sources compiled into both the app and the widget extension (synchronized folder), such as the playback App Intents in `Intents/`; imports only system frameworks, not `AudiobookshelfKit` |
| `AudiobookshelfWidgets/` | Widget extension sources (synchronized folder), `Info.plist` fragment, `PrivacyInfo.xcprivacy`, entitlements (`AudiobookshelfWidgets.entitlements` macOS, `-iOS` iOS, `-AdHoc` for ad hoc `test:app`) |
| `AudiobookshelfTests/` | App tests (Swift Testing), hosted in the app |
| `AudiobookshelfUITests/` | UI tests (XCTest) against the Debug-only fixture server; see [docs/testing/ui-tests.md](docs/testing/ui-tests.md) |
| `Localization/native/` | Native-only string keys merged into the String Catalog ([docs/localization.md](docs/localization.md)) |
| `Packages/AudiobookshelfKit/` | Local Swift package: `AudiobookshelfKit` exposes the app modules; `AudiobookshelfWidgetKit` exposes only `ABSCore` and `ABSUI` |

`AudiobookshelfKit` modules (all are declared in `Package.swift` already; add source
files, don't add targets without need):

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `ABSCore` | Models and shared utilities | — |
| `ABSAPI` | HTTP client, authentication, endpoints | ABSCore |
| `ABSRealtime` | Socket.IO real-time updates | ABSCore, ABSAPI |
| `ABSData` | SwiftData persistence | ABSCore |
| `ABSPlayback` | Playback and progress sync | ABSCore, ABSAPI, ABSData |
| `ABSDownloads` | Offline downloads | ABSCore, ABSAPI, ABSData |
| `ABSUI` | Shared SwiftUI components and design system | ABSCore |
| `ABSAppModel` | Account and library state, routing, feature view models, realtime bridge | ABSCore, ABSAPI, ABSRealtime, ABSData, ABSPlayback, ABSDownloads |

`ABSUI` never imports `ABSAppModel`, and `ABSAppModel` never imports `ABSUI`. See
[the package README](Packages/AudiobookshelfKit/README.md).

Each module has a `<Module>Tests` target. Package tests run with `swift test`
(`mise run test:kit`); they cannot be added to the app scheme. `ABSServerContractTests`
is skipped there unless a real server is configured (`mise run test:server`).

Read [docs/architecture.md](docs/architecture.md) for the allowed module
dependencies, the `Features/<Feature>/` layout, `AppEnvironment`, concurrency rules,
and the testing guide. Significant decisions are recorded as ADRs in
[docs/adr/](docs/adr/README.md).

Bundle IDs: `org.davidjensenius.Audiobookshelf` and
`org.davidjensenius.AudiobookshelfTests`. Team `9JALHNGRBQ`, automatic signing.
App Group `group.org.davidjensenius.Audiobookshelf`; keychain access group
`$(AppIdentifierPrefix)org.davidjensenius.Audiobookshelf`. See
[ADR 0002](docs/adr/0002-identity-and-no-migration.md).

CarPlay: the scene and `CarPlaySceneDelegate` exist. The owner reports Apple granted the
`com.apple.developer.carplay-audio` entitlement, which belongs in
`Audiobookshelf/Audiobookshelf-iOS.entitlements` (used for the `iphoneos` and
`iphonesimulator` SDKs), not in the macOS `Audiobookshelf/Audiobookshelf.entitlements`.
The owner confirmed real CarPlay/head-unit operation on 2026-12-12 (#739 closed).
Broader per-build device and regression evidence remains tracked in #210; see
[the release checklist](docs/release-checklist.md).

`strings/` is read-only except for upstream sync; see
[docs/localization.md](docs/localization.md) for the import flow.
Repository tooling lives in `scripts/`, `fastlane/` (TestFlight releases), `ci_scripts/`
(legacy Xcode Cloud scripts), `Tools/` (Swift tool
packages, e.g. the strings importer), `.github/workflows/`, and `mise.toml`.

## Toolchain

- Xcode 27.2 at `/Applications/Xcode.app`. Prefix Apple builds and tests with
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`, for example
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild …`.
- [mise](https://mise.jdx.dev) pins tools and defines tasks. Run `mise install`
  once. mise tasks set `DEVELOPER_DIR` to Xcode.app unless it is already set.

| Command | What it does |
| --- | --- |
| `mise run lint` | ShellCheck, actionlint, the ADR 0006 Now Playing import rule (`lint:nowplaying`), and `swift format lint --strict` (`lint:repo` skips Swift) |
| `mise run format` | `swift format` Swift sources in place |
| `mise run build:ios` / `build:macos` | Build the app (unsigned) into `.build/DerivedData` |
| `mise run build:kit:extension` | Build AudiobookshelfKit with `-application-extension` for the iOS Simulator (run by `build:ios`) |
| `mise run test` | Package tests (`test:kit`), tool tests (`test:tools`), and macOS app tests (`test:app`, signed ad hoc) |
| `mise run test:kit:slow` | Slow package tests tagged `.slow` (opt-in via `ABS_SLOW_TESTS=1`; CI runs them on pushes to `main`) |
| `TEST_RUNNER_ABS_OCR_TESTS=1 mise run test:app -- -only-testing:AudiobookshelfTests/ConnectOCRTests` | Vision OCR of the rendered connect screens; needs a Mac with a Neural Engine (skipped on CI) |
| `mise run test:kit:ios` | Four iOS-only `ShakeDetectorTests` via the dedicated `AudiobookshelfKit-ShakeDetector` package scheme; required in PR CI, separate from `test` (see below) |
| `mise run test:kit:ios:runner` | Bounded fake-CLI/result regressions for the iOS gate; also run by `lint:repo`, without Xcode or a simulator |
| `mise run test:server` / `server:run` | Opt-in `ABSServerContractTests` against a real Audiobookshelf server in Docker (`ABS_SERVER_VERSION` picks the release, default 2.26.0), or start the same seeded server for manual use; `test:kit` compiles the suite and skips it; see [docs/testing/server-contracts.md](docs/testing/server-contracts.md) |
| `mise run test:tools` | Tests for repository tools in `Tools/` (the strings importer), plus `test:release` (the release scripts) |
| `mise run strings` / `strings:check` | Generate or verify ABSUI's `Localizable.xcstrings` from `strings/*.json` and `Localization/native/`; see [docs/localization.md](docs/localization.md) |
| `mise run test:ios` | App tests on an iPhone Duo simulator (override with `IOS_SIMULATOR_ID`; local only, not in CI) |
| `mise run test:ui` | UI tests against the fixture server on macOS (`ABS_UI_PLATFORM=ios` for the simulator; CI runs iOS on `ready-to-ship` PRs and nightly, and macOS once the runner has Automation Mode); see [docs/testing/ui-tests.md](docs/testing/ui-tests.md) |
| `mise run test:ui:runner` | Fake-CLI regressions for CI's UI-test retry (`scripts/ui-test-ci.sh`) and `ci.yml`'s `test:app` failure report (`scripts/test-app-failures.py`); also run by `lint:repo`, without Xcode or a simulator |
| `mise run privacy:check <app>` | Check app and extension required-reason API symbols against their manifests; `mise run privacy:check:tests` tests the detector and runs in `lint:repo` |
| `mise run screenshots` | App Store screenshots from the fixture server into `build/screenshots/` (`-- --device <id> --locale <tag>`); see [docs/testing/screenshots.md](docs/testing/screenshots.md) |
| `mise run xcproj:check` / `xcproj:format` | Check or rewrite `project.xcproj` in canonical form |
| `mise run release:version <x.y.z>` | Set `MARKETING_VERSION` for every target, then `xcproj:check` ([docs/release.md](docs/release.md#versioning)) |
| `mise run release:testflight [ios\|macos] [--export-only]` | Use Fastlane to archive a clean checkout of a commit on `origin/main` and upload it to TestFlight ([docs/release.md](docs/release.md)) |

Run `mise run lint`, `mise run xcproj:check`, and `mise run test` before pushing.

`test:kit:ios` selects an available iPhone meeting the package's iOS minimum:
newest runtime, then an already booted device, then device type and UDID.
Set `IOS_SIMULATOR_ID=<udid>` to select a specific compatible available iPhone;
an invalid or empty override fails without fallback. No iPhone Duo is required.
It borrows the device without creating, erasing, deleting or shutting down any
simulator and disables parallel test workers. Builds use every core unless
`ABS_XCODEBUILD_JOBS=<1-1024>` caps them (use 2 on a shared machine);
any other value fails before building. The build uses the checked-in
`AudiobookshelfKit-ShakeDetector` scheme
(`Packages/AudiobookshelfKit/.swiftpm/xcode/xcshareddata/xcschemes/`), which
builds only `ABSPlaybackTests` and its dependencies.
In CI (`CI=true`) or with `ABS_EPHEMERAL_SIMULATOR=1`, unless `IOS_SIMULATOR_ID`
is set, it instead creates its own `abs-ci-<run>-<attempt>-<pid>-<try>` simulator of
the selected device type and runtime, and always shuts it down and deletes it. It
retries once, on a fresh simulator, only when xcodebuild fails with a known
simulator infrastructure error (`ABS_EPHEMERAL_SIMULATOR=0` opts out).
Separate worktrees do not isolate CoreSimulator; coordinate simulator use locally.
Each run retains its own derived data, fresh `Tests.xcresult`, and extracted JSON
under `.build/kit-ios/run.*`, including on failure. The gate requires all four
named methods to pass in the result bundle, not just a successful build or an
empty XCTest summary. This initial selection does **not** cover all iOS package
tests, including the partial UIKit image-hosting and network-policy branches.

## Xcode project rules

- The project uses the JSON format. Never create `project.pbxproj` — Xcode refuses
  to open a project with both files.
- Never use `agvtool`; it breaks JSON projects. Edit `MARKETING_VERSION` and
  `CURRENT_PROJECT_VERSION` in `project.xcproj` directly.
- Keep `project.xcproj` canonical (`mise run xcproj:format`, which builds Apple's
  `xcprojformatter` at a pinned commit). CI fails otherwise.
- Target IDs are fixed strings (`AB0000000000000000000001` app,
  `…0002` tests) referenced by the shared scheme; don't change them.
- New app files go in the synchronized `Audiobookshelf/` folder; no project edit is
  needed.

## Conventions

- Swift 6 language mode with complete strict concurrency checking.
- SwiftUI with Observation (`@Observable`), SwiftData for persistence, and
  `URLSession` with async/await for networking.
- Swift Testing (`import Testing`) for tests.
- Format with `swift format`.
- Prefer built-in Apple frameworks. Any new Swift Package Manager dependency must be
  justified in the PR description.
- Do not add CocoaPods, Carthage, or Capacitor. TestFlight releases use the
  manually invoked Fastlane lane in `fastlane/Fastfile`, which delegates archive
  and upload to `scripts/testflight-upload.sh` ([docs/release.md](docs/release.md)).
  `ci_scripts/` are retained only as legacy Xcode Cloud helpers; they do not run
  in the release path. Refer to releases by their TestFlight build numbers.

## Pull requests

- One issue per PR, at most 20 files and 2000 hand-written lines (generated files
  and deletions excluded).
- Fill in [the PR template](.github/pull_request_template.md), including the exact
  commands you ran and their results.
- Merge commits only: no squash or rebase merges, and never rewrite published
  history.
- Copilot review runs on every push; address its comments.
- All applicable CI checks must be green on the exact head SHA before merging,
  except as permitted below for skipped UI tests.
- The UI tests take over an hour, so they run only on pull requests labelled
  `ready-to-ship`, and nightly on `main` (#712). Once review is done, normally add the label
  to any PR that changes the app, its packages or its UI tests, and merge only after a
  *UI tests* run on the exact head has a *UI tests* job that succeeded. A user may explicitly
  authorize an agent to omit that label and merge a PR with the *UI tests* job skipped on the
  exact head if every other applicable check has passed on that head and all other merge
  requirements are met. Record the authorization and skipped result on the PR or its linked
  issue. This exception takes precedence over repository instructions requiring UI tests to
  pass; it does not bypass branch protection or treat failed, pending, cancelled or missing
  results as skipped. A skipped run cannot override a failed, pending or cancelled suite on that
  head, regardless of why it skipped. Check the head's runs in *Actions*: an unrelated-label run
  can produce a skipped check that hides a real suite result, and a skipped check isn't a pass.
  Other PRs may skip it and rely on the nightly run. See
  [docs/testing/ui-tests.md](docs/testing/ui-tests.md#in-ci).

## Upstream

- Upstream [advplyr/audiobookshelf-app](https://github.com/advplyr/audiobookshelf-app)
  is still active. Port its changes by following
  [docs/upstream-sync.md](docs/upstream-sync.md).
