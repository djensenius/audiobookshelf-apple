# UI tests

`AudiobookshelfUITests` drives the app with XCUITest against a canned server, so no
Audiobookshelf server, network or account is needed. UI tests use XCTest rather than Swift
Testing, because `XCUIApplication` needs an XCTest UI test runner.

## Run them

```sh
mise run test:ui                                   # macOS, signed ad hoc as test:app is
ABS_UI_PLATFORM=ios mise run test:ui               # the iPhone Duo simulator (IOS_SIMULATOR_ID overrides)
mise run test:ui -- -only-testing:AudiobookshelfUITests/FixtureSmokeTests -jobs 2
```

`test:app` and `test:ios` skip `AudiobookshelfUITests`; `test:ui` runs only it, or only the tests
you pick with `-only-testing`.

On macOS, XCUITest needs Automation Mode. If a run stops with an authentication prompt or
"Automation Mode is disabled", check it with `automationmodetool` and enable it once with
`sudo automationmodetool enable-automationmode-without-authentication`.

## In CI

The *UI tests* workflow (`.github/workflows/ui-tests.yml`) takes over an hour on the hosted
runner, so it doesn't run on every push (#712). It runs:

- on a pull request labelled `ready-to-ship`: when the label is added, and again on every push
  while it stays. A new push cancels the suite still running for the previous one;
- nightly at 07:00 UTC on `main`, unless `main` has had no commits in the past day;
- on demand, on any branch: *Actions* > *UI tests* > *Run workflow*.

Otherwise its *UI tests* aggregate job is skipped, and a small gate job notes why. Normally, add
the label once a change has passed review, as the last check before merging: a PR that changes the
app, its packages or the UI tests needs it, and merges only after a *UI tests* run on its head
commit has a *UI tests* job that succeeded (see `AGENTS.md`). A user may explicitly authorize an agent to
omit that label and merge with the *UI tests* job skipped on the exact head if every other
applicable check has passed on that head and all other merge requirements are met. Record the
authorization and skipped result on the PR or its linked issue. This exception takes precedence
over repository instructions requiring UI tests to pass; it does not bypass branch protection or
treat failed, pending, cancelled or missing results as skipped.

A skipped *UI tests* check isn't a pass: adding any other label to a labelled PR starts a run
whose job skips, and the PR's checks may then show that run rather than the real result. A skipped
run cannot override a failed, pending or cancelled suite on the same head, regardless of why it
skipped; look in *Actions*. A UI regression in a PR merged without the label shows up in the next
nightly run, if someone checks it: GitHub emails a scheduled run's failure only to whoever last
changed its cron. Documentation-only changes (`docs/**`, `**/*.md` except
`THIRD_PARTY_NOTICES.md`, which ships in the app) skip both this workflow and the CI workflow's
*Lint, build, and test*.

When enabled, the iPhone and iPad jobs run independently on separate GitHub-hosted `xcode-27`
runners, alongside the CI workflow's *Lint, build, and test*. The *UI tests* aggregate succeeds
only when the gate and both jobs succeed in the same workflow run on the same head. A failed,
cancelled, missing or skipped leg cannot pass it. A deliberate opt-out skips the aggregate;
the exact-head review of Actions runs above still applies. Rerunning failed jobs can reuse a
successful leg from that same run and head, so inspect earlier attempts as well.

The iPhone job creates its own iPhone Duo simulator (`abs-ui-<run>-<attempt>`), boots it and
waits for the boot to finish (`xcrun simctl bootstatus <udid> -b`, as a cold simulator's first
launch can time out), runs `scripts/ui-test-ci.sh` (below) on it with `ABS_UI_PLATFORM=ios`
and `IOS_SIMULATOR_ID`, and always deletes it.

The iPad job creates a regular-width iPad simulator (`abs-ui-ipad-<run>-<attempt>`, an iPad Pro
13-inch (M5), also always deleted), builds for testing on its own runner (`mise run test:ui`
with `ABS_UI_ACTION=build-for-testing`, wrapped in `scripts/with-runner-diagnostics.sh`), then
runs the same script with `ABS_UI_ACTION=test-without-building` for focused tests:
`FixtureNavigationDiagnosticsTests`, to check the hidden-tab failure diagnostics (#865);
`MiniPlayerTests/testLongPressAtAccessibilitySizeShowsNoMenu`, as the compact Duo never
reaches `open`'s sidebar fallback (#693), which that test needs on an iPad at AX sizes;
`PlayerToolbarTests/testPortraitToolbarShowsChaptersBookmarksAndUpNext` (below), which the Duo
skips; `SearchNavigationTests`, to cover search's stack and an author destination;
`SearchTabSelectionTests/testSearchResultBackAndReturnToRootOnTabSwitch`, to check the Search-root
policy in regular width as well as on the Duo; and
`SearchTabSelectionTests/testRegularToCompactRepair`, to check Search history when the probe changes
SwiftUI's size class from regular to compact. The iPad accessibility audits pass but still flake at
AX5 (#705), so they don't run there.
On CI `ChapterHighlightTests` runs only on the Duo, in its Chapters sheet: its iPad half, the
details pane in landscape, hasn't run on CI's runner yet. Separate runners avoid carrying the
iPhone's simulator state and memory load into the iPad leg, but don't establish the cause of the
cancellations (#710). The iPad test step retains its own 35-minute limit, excluding its cold
build: the mini player's test takes about 5 minutes locally and the toolbar's under one, but the
CI runner can take over 12 minutes to start the test runner on the cold iPad simulator, and the
first passing run took 21 (#703). A stall there normally fails the step and uploads its results
before the job's limit cancels the run.

The iPhone job also runs `mise run test:ui` on macOS only if `automationmodetool` reports
Automation Mode enabled on the runner. Otherwise the step passes with a *macOS UI tests skipped* warning
annotation on the run: an administrator must enable Automation Mode on the runner (the command
above) before CI covers macOS.

`scripts/ui-test-ci.sh` runs `mise run test:ui` with these flags, which local runs of `test:ui`
don't add:

- `-retry-tests-on-failure -test-iterations 2`: a failed test runs once more in the same test
  runner, so a launch timeout on a busy runner is retried without another run.
- `-test-timeouts-enabled YES`, with `-default-test-execution-time-allowance` and
  `-maximum-test-execution-time-allowance` both 600 seconds: a test still running after 10
  minutes fails, so a hang ends in time. On #660 an accessibility audit hung for 25 minutes and
  the job ran out of time (#661). The slowest passing test, an audit, has taken up to 371
  seconds on a slow runner (it ran first and paid for the cold app launch); in most runs the
  slowest takes under 250.

XCTest stops a timed-out test by ending the test runner, so the runner's retry can't repeat it:
the run restarts the runner, moves on, and the test fails. `-test-repetition-relaunch-enabled YES`
would retry it in a new runner, but it also ran the whole suite a second time after one flaky
failure, and the job ran out of time (#666). Instead, if the first run fails, the script reads
its result bundle (`xcrun xcresulttool get test-results tests`) and the tests it selected
(`-enumerate-tests`). If every selected test has a result, nothing failed outside a test and one
to three tests failed, it runs only those once more, without building
(`ABS_UI_ACTION=test-without-building`), with the same 10-minute limit. That run decides: the
step passes only if each of those tests ran and passed, and it then adds a *UI tests passed when
run again* warning annotation naming them. The diagnostic-only
`FixtureNavigationDiagnosticsTests/testMissingSelectedTabReportsHierarchy` reports *Expected Failure*
on success: its retry is accepted only with both named, strictly matched synthetic failures in the
result. Other expected failures still fail the retry gate. A test is run again only if its result is *Failed*
(it failed twice, ran out of time or crashed); one that passed on the runner's retry, was
skipped or is an expected failure isn't. Anything else (a build error, a crash outside a test,
an `xcodebuild` stopped by a signal, tests without a result, more than three failures, results
the script can't read) fails the step with the first run's exit status, without another run.

The iPhone job retains the 115-minute whole-job limit. The iPad job allows 85: about 10 for
setup and cleanup, up to 40 for its cold build (the bound CI's *Lint, build, and test* allows a
cold build-for-testing under load) and its test step's 35. A flaky test costs its retry in the
runner; a hang adds 10 minutes and about 3 more to restart the runner, list the tests and run it
again. A job that runs out of time fails or is cancelled rather than passing.

If a test step fails, its job uploads `.build/ui-tests/` (the result bundles and lists of tests)
as `ui-tests-iphone-duo-attempt-<attempt>` or `ui-tests-ipad-attempt-<attempt>`, kept for 7
days. After a successful iPad step, CI also checks its result bundle for in-runner or separate
retries, verifies the diagnostic test's synthetic failures, and fails closed on unreadable or
failed results. A retry uploads the first fixture-only result bundle for 7 days, including its
attachments, as `ui-tests-ipad-retry-attempt-<attempt>`. If it exceeds 100 MiB, the artifact
contains bounded failure messages instead, without attachments, and CI warns. The iPad selection
uses the Debug fixture server and in-memory sign-in, not a real account, but artifacts can still
contain screenshots and simulator or build metadata visible to repository artifact readers.
Cancellation or loss of the runner can prevent upload; resource telemetry remains in the job log
when available.

To try it locally, pass a selection after the script's name; the result bundles and lists of
tests are left in `.build/ui-tests/`. `mise run test:ui:runner` (part of `mise run lint:repo`)
checks the retry scripts and workflow gate with fake commands, so it needs no Xcode or simulator.

```sh
ABS_UI_PLATFORM=ios scripts/ui-test-ci.sh -only-testing:AudiobookshelfUITests/FixtureSmokeTests
```

## The fixture server

A Debug build launched with `-ABSFixtures` (`Audiobookshelf/Fixtures/FixtureServer.swift`):

- answers requests to `https://fixtures.audiobookshelf.invalid` with `FixtureURLProtocol`, which
  is added only to the session configurations the app's `AppEnvironment` is given (API clients,
  sign-in and the cover pipeline), never registered globally;
- keeps the store, Keychain and settings in memory, so every launch starts signed out and
  touches nothing a normal launch saved;
- caches covers in `AudiobookshelfFixtures/Covers` in the temporary directory, emptied on every
  fixture launch, instead of the app's cover cache, and loads them without waiting for the
  network monitor, so fixture covers neither evict real ones nor fail offline;
- keeps downloads in `AudiobookshelfFixtures/Downloads` in the temporary directory, emptied on
  every fixture launch, and sends every part of a transfer (the redirect check, the download
  session and the custom-header session) through `FixtureURLProtocol`, so the Downloads tab
  starts empty (`downloads.empty`), never sees a real download and never reaches the network.
  A track's download, `GET /api/items/:id/file/:ino/download`, answers with the bundled
  `fixture-silence.m4a` (`audio/mp4`, with its `Content-Length`), so *Pride and Prejudice*,
  whose one track is `ino` 11, downloads. Its Download button is `item.download` until the book
  is downloaded and `item.downloaded` after.

Type the fixture address on the connect screen and sign in with any username and password.

Add `-ABSTheme <theme>` (`system`, `light`, `dark` or `black`, `AppTheme`'s raw values) to set
the fixture launch's theme setting, as the dark accessibility audits do (`FixtureTheme`). A newly
created simulator ignores `XCUIDevice.shared.appearance` and `simctl ui appearance` until it's
rebooted, so this is how a test sees dark mode. Only fixture launches read it.

Add `-ABSStallDownloads` to keep a track's download under way: its reply sends the headers and
half of the audio, then nothing more, so the download queue and the tab roots' queue indicator
(`downloads.queueIndicator`) stay up. It holds for about a minute: the download session's
request timeout (a minute without data, by default) can then end the transfer, so check the
indicator soon after starting the download.

Add `-ABSConnectionState <state>` (`connecting`, `offline`, `serverUnreachable`, `connected`,
`cellular` or `metered`) to force what the connection indicator (`connection.indicator`) shows.
A fixture launch has no realtime socket, so the indicator is otherwise hidden. Only the indicator
changes: the network, the connection banner and the replies don't. Only fixture launches read it
(`FixtureServer.connectionStateArgument`).

Add `-ABSTabSelectionProbe` to show fixture-only controls for programmatic tab selection,
restoration and deep links. With it, `-ABSTabRegularProbe` lets the controls switch the SwiftUI
horizontal size class from regular to compact; it does not resize or fold the device.

The replies are the `fixture-*` files in `Audiobookshelf/Fixtures/Resources/`: status, ping,
login and authorize, `/api/me`, the libraries, the library with its filter data, the
personalized shelves, one page of items, one page of series (*Barsoom*, with its three books),
*Barsoom*'s detail (`GET /api/series/ser_barsoom`, `fixture-series-ser_barsoom.json`) and its books
(`fixture-items-series-ser_barsoom.json`), the expanded *Pride and Prejudice*
(`fixture-item-li_pride.json`, with one audio file and track) and a cover for every item. A request without a fixture is
a 404, logged to the `api` category as `Fixture server: no fixture for <method> <path>` (with
`?<query>` after the path when the request has one), so a
missing fixture shows up in Console or the test's log.

Routes match on the path, except search and the items list: with a series filter
(`filter=series.<id>`, the ID Base64-encoded and percent-encoded as `LibraryFilter.encode` sends it)
it answers with `fixture-items-series-<id>.json`, the series' books in sequence order with the
`series` context a real server adds. Other queries, except the searchable authors' filters
described below, get the whole page; this includes the Library's *No series* filter
(`LibraryFilter.noSeries`). So opening *Barsoom*
from the Series grid or Home's *Recent Series* shelf shows *A Princess of Mars*, *The Gods of Mars*
and *The Warlord of Mars*; any other series, or a filter that doesn't decode, is a 404.

The book-library search route uses a deliberately small corpus: the expanded *Pride and Prejudice*
item, Home's newest authors, the fixture narrator and genre. It matches case-insensitive substrings,
trims the query and applies `limit` per group (zero uses the default). Other library items and
series are not searchable in this fixture. Missing or empty `q` returns 400. Each searchable author
has an author-detail response and an author-filtered items page, derived from the fixture items;
those pages sort case-insensitively by literal title before paging when title sort is requested,
and a zero `limit` returns every matching book, as a real server does.
Other sorts retain fixture order, and other author filters retain the items list's usual whole-page
response.

### Fixture covers

`GET /api/items/:id/cover` returns the item's own `fixture-cover-<id>.png` when the bundle has
one, and the shared 8 × 8 placeholder `fixture-cover.png` otherwise. *A Book Without a Cover*
(`li_nocover`) has no `coverPath`, so the app never asks for its cover and shows its no-cover
placeholder. The per-item covers are original typographic designs (title, author and a flat
geometric motif, 600 × 600, about 25–45 KB each) drawn by `scripts/fixture-covers.swift` with
the system fonts, so the repository holds only the PNGs. To change or add one, edit the list in
the script and run:

```sh
mise run fixtures:covers
```

## Playback

*Pride and Prejudice* plays. Its `POST /api/items/li_pride/play` returns
`fixture-play-li_pride.json`, a direct-play session of one 60-second track in two chapters. Each
`/play` replaces the file's `fixture-session-id` with a new ID, as a real server opens a new
session; `GET /api/session/:id` returns the same session under the ID asked for, and every
session's `/sync` and `/close` answer `{}`. Other items have no session fixture, so their Play
fails with the 404 above.

AVPlayer loads tracks outside the app's URL sessions, so `FixtureURLProtocol` can't serve them.
Instead a fixture launch gives every playback scope a track URL override
(`PlaybackScope.Configuration.trackURLOverride`, set from `AppPlayback.fixtureTrackURL` in
`Audiobookshelf/AppEnvironment+Fixtures.swift`): `FixtureServer.trackURL(_:bundle:)` turns a
fixture session's `/public/session/:id/track/:index` into the bundled `fixture-silence.m4a`, a
minute of mono AAC silence (6 KB), and leaves every other URL alone. A normal launch, and every
Release build, has no override.

To regenerate the audio, write a silent WAV (for example with Python's `wave` module: mono,
8 kHz, 16-bit, 60 seconds of zeros) and convert it:

```sh
afconvert -f m4af -d aac -b 16000 -c 1 silence.wav Audiobookshelf/Fixtures/Resources/fixture-silence.m4a
```

If its length changes, change the session's `duration`, track and chapters to match.

The metadata is public-domain LibriVox material, matching `SampleLibrary` (library
`lib_sample`, the same item IDs and titles); narrators are "LibriVox Volunteers". To add an
endpoint, add a route in `FixtureServer.resource(method:path:query:bundle:)` and a `fixture-*` file; the file
names must be unique, because the synchronized folder copies resources flat into the app.

Release builds compile `FixtureServer` out (`#if DEBUG`) and leave the files out, the audio
included (`EXCLUDED_SOURCE_FILE_NAMES[config=Release]` is `fixture-*` on the app target).

## Writing a test

Find elements by accessibility identifier, never by visible text, so tests pass in any
language. The connect flow has `connect.address`, `connect.submit`, `connect.username`,
`connect.password` and `connect.signIn`; Home is `home.screen`. Add an identifier where a test
needs one; don't change visible strings for a test.

`FixtureSmokeTests` signs in and waits for Home's shelves to load (the *Continue Listening*
card `item.li_frankenstein`, as `home.screen` is there while they load or after they fail;
`testConnectsAndSignsIn`), then opens the Library tab
(`tab.library`; every tab is `tab.<AppTab raw value>`), checks `library.screen`, opens
*Pride and Prejudice*'s card (`item.li_pride`; Home and Library cards and rows are `item.<item ID>`) and
checks the item screen, `item.detail`, and its loaded title, `item.title`
(`testOpensLibraryItem`). Each test launches the app afresh, so a failure names the step. The
journey lives in `FixtureJourney.swift` (`signIn(launchArguments:screenshotPrefix:)` and
`openLibraryItem(in:screenshotPrefix:)`), so other test classes reuse it.

`FixtureScreens.swift` opens the screens tests need from the signed-in app:
`open(_ screen: FixtureScreen, in: app)` opens Home, Library, Item detail (*Pride and
Prejudice*), Player, Settings or Downloads from wherever the app is, waits for the screen's
loaded content and returns its element (`FixtureScreen.identifier`): `home.screen`,
`library.screen`, `item.detail`, `player.screen`, `settings.screen` or `downloads.screen`
(loaded: its empty state, `downloads.empty`, or its list; on iOS the list takes the screen's
identifier, so `downloads.screen` is then the collection view itself). Tabs keep their
navigation stacks, so `open` goes back (`BackButton`) to the tab's root (`home.screen`,
`library.screen`, `downloads.screen`, `account.screen`) before leaving it and after selecting
a tab; an open Settings screen is reused.
On iOS it also opens Missing item (*Emma*, which has no item fixture: `item.detail` with its
error state's Retry, `state.retry`), Bookmarks (the player's `player.bookmarks`, or the entry
with its symbol in a vertical bar's overflow menu; `bookmarks.create`, with the sheet dragged
to its large detent and closed with `player.sheet.done`) and Series (Barsoom, `series.ser_barsoom`,
from the Library's section menu or sidebar; `series.continue`). The dark audits walk these
(`FixtureScreen.accentButtonScreens`, #645).
The player plays *Pride and Prejudice* (`item.play`), opens from the mini player
(`player.mini`) and is paused; another screen minimizes it first (`player.minimize`). Its
play/pause button is `player.pause` while playback is requested and `player.play` otherwise,
in any language, so the helper presses it only while it's `player.pause` and never restarts
playback that has already stopped. Settings is the Account tab's `account.settings` row on iOS and ⌘, on a
Mac. The tab bar minimizes as the content scrolls (`tabBarMinimizeBehavior`); `open` expands
it. At accessibility text sizes a regular-width iPad's top tab bar pages and hides Account
behind its Next Page button, so if pressing a tab doesn't select it, `open` chooses it from the
sidebar: it shows the sidebar (`ToggleSideBar`), presses the tab's sidebar cell, and hides the
sidebar again (`ToggleSidebar`). It scrolls Account by swiping `account.screen`, not the first
collection view, which can be the sidebar. The item's metadata is `item.metadata`.

`TabBarTests` checks the compact tab bar (#617): Home, Library, Downloads, Account and Search,
with no More tab and no library section. It also chooses Series, then Library, from the
Library root's section menu (`library.sectionPicker`) and checks the root (`series.screen`,
`library.screen`). A menu's entries have no identifiers, so it finds them by symbol
(`AppTab.systemImage`). Menus drop those symbols at accessibility text sizes, so the test
runs at the default size. On the iPhone Duo's outer display the menu is in the vertical bar's
overflow menu (`BottomOverflowBarButtonItem`), titled with the Library tab's title; the
menu has the filter and sort's priority, so that's only on a very crowded bar (#722). A
regular-width iPad and a Mac show the sidebar, so the tests skip there. Where the menu
shows (compact, a regular-width tab bar with the sidebar closed, or a section shown) is unit
tested in `LibrarySectionToolbarTests`.

`TabBarTests.testSeriesSectionOpensBarsoom` follows the series journey (#639) the same way:
Library, then Series from the section menu, then the *Barsoom* card (`series.ser_barsoom`, a
series card's identifier is `series.<id>`). It waits for the series' three books
(`item.li_barsoom_1` to `_3`, served by `fixture-items-series-ser_barsoom.json`), checks each
card's label starts with its title, and checks the cards are in sequence order: *A Princess of
Mars*, *The Gods of Mars*, *The Warlord of Mars*.

`DownloadQueueIndicatorTests` starts a download of *Pride and Prejudice* with
`-ABSStallDownloads`, then checks the queue indicator (`downloads.queueIndicator`) is in the bar
of the Home and Library roots (#685), not their overflow menu, which isn't in the hierarchy
until it opens. It checks the indicator's label isn't its count and its value gives the count
and progress (#686), that it opens the queue (`downloads.list`), and that the Downloads root's
bar doesn't have it:

```sh
ABS_UI_PLATFORM=ios mise run test:ui -- -only-testing:AudiobookshelfUITests/DownloadQueueIndicatorTests -jobs 2
```

`ConnectionIndicatorTests` launches with `-ABSConnectionState offline` and checks the connection
indicator is in the bar of the Home and Library roots in compact width (#691), not their overflow
menu. It also checks the worst case: offline with a download stalled by `-ABSStallDownloads`,
where the Library root's bar has both the queue indicator and the connection indicator. The
indicator outranks the filter and sort only once the problem has lasted 3 seconds, so the checks
wait for it. A regular-width iPad and a Mac skip it.

`ChapterHighlightTests` (iOS) checks the current chapter's tint in the chapter list, and on an
iPhone the list header's contrast on the sheet's glass (#705), which the audits can't catch. Both
tests launch in the light theme at the default text size (`-ABSTheme light`,
`-UIPreferredContentSizeCategoryName UICTContentSizeCategoryL`), whatever the simulator's, and play
*Pride and Prejudice*. The tint test shows the list: on an iPad from iOS 27.1, where the player
has its arrangements, the details pane beside the player turned to landscape (turned back
afterwards if it was in portrait or landscape; a fresh runner reports an unknown orientation,
which can't be set); elsewhere, the Chapters sheet (`player.chapters`, in the overflow menu of a
vertical bar) at its large detent. It checks that the current chapter's row background differs
from another row's, and that its times measure 4.5:1 or more in black (`MeasuredContrast`).
In landscape the screenshot is the portrait framebuffer tagged with its orientation, so the test
draws it upright before reading the rows' frames. The header test, on an iPhone (skipped on an
iPad), turns it to portrait (back afterwards only if it was in portrait or landscape) and opens the
sheet. It checks that the sheet is at its medium detent, on glass over the player, not the opaque
large detent, where `mutedForeground` passes too. Then it checks that the list header's Start and
Duration, in `ABSColor.mutedForegroundOnGlass`, measure 4.5:1 or more there; not its semibold
"Chapters", whose wide strokes `MeasuredContrast` misreads (see docs/accessibility.md). On an
iPhone 17 they read 4.68:1 and 5.20:1, a thin margin; CI's iPhone Duo reads 5.49:1 and 5.83:1.

`PlayerToolbarTests` (iOS) checks the player's bottom toolbar on an iPad in portrait (#705): from
iOS 27.1 the split arrangement shows the details pane only side by side, so in portrait the bar
must keep Chapters, Bookmarks and Up Next (`player.chapters`, `player.bookmarks`, `player.queue`),
which #706 restored. It launches as `ChapterHighlightTests` does, turns the iPad to portrait (back
afterwards only if it was in portrait or landscape), plays *Pride and Prejudice* and checks the
three buttons exist and are hittable. It's skipped on an iPhone, and before iOS 27.1, where the
player has no arrangements, so on an older runtime a green run, the iPad CI step's included, checks
nothing. It takes about 40 seconds:

```sh
ABS_UI_PLATFORM=ios IOS_SIMULATOR_ID=<ipad-udid> mise run test:ui -- -only-testing:AudiobookshelfUITests/PlayerToolbarTests -jobs 2
```

`AccessibilityAuditTests` audits each of those screens at the default text size and at AX5;
see docs/accessibility.md, "Automated audits". Locally the default size takes about 80 seconds on
the simulator and AX5 about 100; on CI's runners each audit has taken 110 to 371 seconds.

What the audits find depends on the screen's size, so they're verified on two simulators: the
iPhone Duo, which CI runs, and an iPhone 17 (iOS 27.2), a normal-width iPhone, which CI
doesn't, to keep the job's time down. Run them on an iPhone 17 too when changing a filter, the
tab bar or a screen they open. To run them on another device, create a simulator, boot it and
pass its ID:

```sh
xcrun simctl create abs-audits com.apple.CoreSimulator.SimDeviceType.iPhone-17  # prints <udid>
xcrun simctl boot <udid> && xcrun simctl bootstatus <udid> -b
ABS_UI_PLATFORM=ios IOS_SIMULATOR_ID=<udid> mise run test:ui -- -only-testing:AudiobookshelfUITests/AccessibilityAuditTests -jobs 2
xcrun simctl delete <udid>
```

iPad accessibility audits (manual): the audits pass on a regular-width iPad but still flake at
AX5 (#705), so CI doesn't run them there. Run them on an iPad Pro 13-inch (M5) simulator before a
change that affects regular-width layout, themes or text sizes, the same way, with
`com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB`:

```sh
ABS_UI_PLATFORM=ios IOS_SIMULATOR_ID=<ipad-udid> mise run test:ui -- -only-testing:AudiobookshelfUITests/AccessibilityAuditTests
```

## Localized runs and screenshots

`LocalizedSmokeTests` runs the same journey with launch arguments for another language:

| Test | Launch arguments | Screenshot prefix |
| --- | --- | --- |
| `testArabic` | `-AppleLanguages (ar) -AppleLocale ar` | `ar` |
| `testGerman` | `-AppleLanguages (de) -AppleLocale de_DE` | `de` |
| `testPseudoLanguage` | `-NSDoubleLocalizedStrings YES -AppleTextDirection YES -NSForceRightToLeftWritingDirection YES` | `pseudo` |

Arabic is a real right-to-left language and German a long one. The pseudolanguage is Xcode's
double-length and right-to-left pseudolanguages together: every localized string twice, in a
mirrored layout, with English text, so a string that isn't localized stands out. The book's
title is server data, so `item.title` is "Pride and Prejudice" in every language.

Each test attaches screenshots of Home, Library and the item, named `<prefix>-home`,
`<prefix>-library` and `<prefix>-item`, and keeps them even when it passes. To get them as PNGs:

```sh
ABS_UI_PLATFORM=ios mise run test:ui -- -only-testing:AudiobookshelfUITests/LocalizedSmokeTests -resultBundlePath /tmp/ui.xcresult
xcrun xcresulttool export attachments --path /tmp/ui.xcresult --output-path /tmp/ui-screens
```

`manifest.json` in the output maps each exported file to its name (`suggestedHumanReadableName`).
CI runs the localized tests with the rest (about 25 seconds each on the simulator).

App Store screenshots use the same journey; see [screenshots.md](screenshots.md).

Not covered yet (#46): HLS and podcast playback fixtures.
