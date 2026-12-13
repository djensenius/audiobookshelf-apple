# Parity checklist

This checklist maps every row of the
[legacy feature inventory](research/legacy-feature-inventory.md) to its native
replacement, the issue or PR that tracks it, or a decision to drop it. It was
written for [#111](https://github.com/djensenius/audiobookshelf-apple/issues/111)
(PR #506) and is updated as issues close.

Issue/PR states were refreshed against GitHub on 2026-12-12 (EST), at main
`118b923dbecd771e67c38c7e096fd461bac37f41`. The owner approved legacy parity
in #111 on 2026-12-02; the legacy sources have since been removed (#112, #113).
**Done** records implementation/issue closure, not a new device test or App Store
release approval. Outstanding manual scenarios remain in #210. Current hardening,
new features and release gates are tracked in [the release checklist](release-checklist.md).

## Status legend

A status describes the feature as a user reaches it in the app, not the package
code behind it.

| Status | Meaning |
| --- | --- |
| Done | The feature is reachable and its implementation issue is closed; an umbrella issue may remain open for another acceptance item. |
| In progress (#N or issue needed) | The user-facing feature is incomplete or not wired into the app. |
| Not started (#N) | An open issue tracks it and the user-facing part has no code yet. |
| Needs acceptance (#N) | The feature is implemented and reachable, but its issue remains open for device, server or maintainer acceptance. |
| Dropped | Not carried over, for the stated reason. |
| Needs check | The status could not be confirmed from the code and issues. |

**Playback.** The app plays. `AppEnvironment` gives each signed-in account its
own `PlaybackScope`
([#183](https://github.com/djensenius/audiobookshelf-apple/issues/183), PR #481)
with progress sync
([#184](https://github.com/djensenius/audiobookshelf-apple/issues/184), PR #534),
and downloaded items play from their local files (#74, PR #594). Now Playing
artwork is wired through `NowPlayingCoverLoader` (#721, PR #731). Active-session
downloaded-cover replacement remains #747/#753; manual runtime checks remain #210.

## Pages and workflows

### Home and bookshelf

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Personalised shelves, continue listening | `HomeView`, `HomeShelvesView` | #62 (closed), PRs #295, #313 | Done | |
| Local (downloaded) shelves | `DownloadedShelfModel` (ABSAppModel), `HomeView` | #76 (closed), PRs #455, #509, #546, #549, #588, #595 | Done | Home shows the downloaded shelves and the disconnected state. Manual checks are in #210. |
| Disconnected messaging | `ConnectionBannerModel`, `ServerActionAvailability` (ABSAppModel), `ConnectionBannerHost`, `ConnectionIndicatorToolbar` | #76 (closed), PRs #455, #509, #588, #595 | Done | The banner, the toolbar indicator (#595, part of #59) and offline gating of server-only menu actions are in the app. Manual checks are in #210. |
| `BookshelfNavBar`, `BookshelfToolbar` | `MainTabView`, `LibraryPickerHeader`, `LibraryToolbar`, `LibrarySectionToolbar` | #44 (closed), #722 (closed), PR #732 | Done | The Browse section menu is available with the sidebar closed (#722). Device, windowing, deep-link and Now Playing checks remain in #210. |

### Library and discovery

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `bookshelf/library.vue` | `LibraryView` | #63 (closed), #263 (closed) | Done | Sort, filter and infinite scroll are implemented. The owner dropped positive podcast-language filtering; #263 is closed as not planned. |
| `bookshelf/latest.vue` | `LatestView` | #70 (closed) | Done | |
| `bookshelf/authors.vue` | `AuthorsView`, `AuthorDetailView` | #64 (closed) | Done | |
| `bookshelf/collections.vue` | `CollectionsView` | #71 (closed) | Done | |
| `bookshelf/playlists.vue` | `PlaylistsView` | #71 (closed) | Done | |
| `series/index.vue`, `series/_id.vue` | `SeriesView`, `SeriesDetailView` | #64 (closed) | Done | Download Series is #389 (PR #487). |
| `search.vue` | `SearchView` | #65 (closed) | Done | |
| `components/cards/*` | ABSUI item display kit (cards, rows, shelves) | #220 (closed) | Done | |
| `components/covers/*` | `CoverView` | #43 (closed) | Done | |

### Item details

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Metadata, description, fullscreen cover | `ItemDetailView`, `ItemDetailContent` | #66 (closed) | Done | Implementation issue closed; remaining manual playback scenarios are tracked in #210. |
| Play | `ItemDetailContent` | #183 (closed) | Done | #183 supplies `playItem`. Play links ask before playing (#577, PR #591). |
| Read | `ReaderContainer` | #101 (closed), PRs #474, #596 | Done | The Read button opens the reader; unsupported formats offer Open In. |
| Download | `ItemDownloadButton` | #75 (closed), PRs #576, #582, #602 | Done | Books and podcast episodes download from their detail and episode rows. Cards and list rows mark downloaded items (PR #602, part of #106); manual checks remain in #210. |
| `ChaptersTable`, `TracksTable`, `tables/ebook/*` | `ItemDetailTables` | #67 (closed), #341 (closed) | Done | |
| More menu | `ItemDetailMoreMenu`, ABSUI `ItemActionMenu` | #67 (closed), #342 (closed), #397 (closed) | Done | |
| `item/_id/_episode/index.vue` | `EpisodeDetailView` | #69 (closed) | Done | |
| `tables/podcast/*` | `PodcastDetailView` | #68 (closed) | Done | |
| `tables/collection/*` | `GroupDetailView` | #71 (closed) | Done | |
| `media/_id/history.vue` (playback history, jump to time) | `PlaybackHistoryView`, `PlaybackHistoryDestination` | #61 (closed), #284 (closed) | Done | |

### Collections and playlists

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `collection/_id.vue`, `playlist/_id.vue`, `tables/playlist/*` | `GroupDetailView` | #71 (closed) | Done | |
| `playlist.vue` | `PlaylistsView` | #71 (closed) | Done | |
| `AddCreateModal`, `PlaylistRow` | `AddToPlaylistSheet` | #93 (closed) | Done | |
| Playlist editing | `PlaylistEditSheet` | #93 (closed) | Done | |
| Play all | `GroupDetailView` | #354 (closed), PRs #542, #561 | Done | Plays through the queue. |

### Podcasts

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `add-podcast.vue`, `NewPodcastForm` | `AddPodcastView`, `NewPodcastForm` | #94 (closed) | Done | |
| `latest.vue` | `LatestView` | #70 (closed) | Done | |
| `PodcastEpisodesFeedModal` | `PodcastEpisodesFeedSheet` | #95 (closed) | Done | |
| `ItemDetailsModal` | `ItemDetailInfoSheet` | #342 (closed) | Done | |
| `modals/rssfeeds/*` | `RssFeedSheet` | #96 (closed), PRs #419, #463, #503, #605 | Done | The sheet and its entry points are in the app. Live opens and closes reach an open sheet (#601, PR #605); remaining real-server/admin scenarios are tracked in #210. |

### Offline

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `downloads.vue` | `DownloadsView` | #75 (closed), PR #501 | Done | |
| `downloading.vue` | `DownloadQueueView` | #75 (closed), PR #501 | Done | |
| `localMedia/item/_id.vue` | `LocalItemView`, `LocalItemDetailView` | #75 (closed), PR #531 | Done | |
| `modals/downloads/DownloadItem.vue` | `DownloadQueueRow` | #75 (closed), PR #501 | Done | |
| `localMedia/folders/*`, `SelectLocalFolderModal` | — | — | Dropped | Android-only: legacy hides it on iOS (`v-if="!isIos"`). Downloads use an app-managed folder ([#188](https://github.com/djensenius/audiobookshelf-apple/issues/188)); recorded in #75. |
| `LibrariesModal` | `LibraryPickerHeader` | #44 (closed) | Done | Shell checks remain in #210. |

### Account and connection

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `account.vue` | `AccountView` | #92 (closed), PR #483 | Done | |
| `connect.vue`, `ServerConnectForm` | `ConnectFlowView`, `ServerAddressView`, `LoginView` | #40 (closed) | Done | The native client requires server 2.26.0 or newer; see the compatibility decision below. |
| Servers older than 2.26.0 | — | #48 (closed) | Dropped | The owner approved the 2.26.0 minimum; the legacy client supported older servers. #48 is closed; ADR 0007 records the floor and streaming contract. Remaining device checks are in #210. |
| Multi-server | `ServerListView`, `AccountManager` | #38 (closed) | Done | Current account hardening: #754, #755, #802 and #830/#832; see the release checklist. |
| OIDC | `WebAuthenticationSessionAuthenticator` | #31 (closed) | Done | |
| `CustomHeadersModal` | `CustomHeadersEditor` | #40 (closed) | Done | Streaming with custom headers: #148 (PRs #433, #473). Downloads with custom headers: #467, foreground session done; the "only while the app is open" notice is on Downloads, the Download Series confirmation and the item and episode download buttons (PR #593). |

### Settings, stats and logs

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `settings.vue` | `SettingsView` | #91 (closed) | Done | Settings rows are below. |
| `stats.vue`: listening stats, sessions, daily chart | `StatsView`, `DailyListeningChart` | #97 (closed) | Done | |
| Year in review (three variants) | `YearInReviewView` | #98 (closed), PRs #418, #436 | Done | User and server, with short and banner layouts. |
| `logs.vue` (view, copy, share) | `LogsView`, `LogExporter` | #99 (closed) | Done | |

## Player

The status rule in [Status legend](#status-legend) applies. #183 and #184 are
closed and the app plays, so a player row is Done unless its own issue is still
open or the app doesn't wire it in yet.

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Compact (mini) player | `MiniPlayerView` | #183 (closed) | Done | |
| Expanded player | `NowPlayingView`, `PlayerSlot` | #183 (closed) | Done | |
| Alternate bookshelf view | — | #91 (closed); #734 | Done | Legacy bookshelf presentation and its setting are dropped; native uses one card style. |
| Transport, seek | ABSUI `TransportControls`, `PlaybackCoordinator` | #183 (closed) | Done | |
| Chapters | `ChaptersSheet` | #183 (closed) | Done | |
| Chapter-track mode | `NowPlayingView` toggle | #183 (closed) | Done | |
| Bookmarks | `BookmarksSheet`, `BookmarkStore` | #183 (closed) | Done | |
| Speed | `PlaybackSpeedSheet` | #183 (closed) | Done | |
| Jump forward and back | ABSUI `TransportControls` | #183 (closed) | Done | |
| Auto-rewind | `PlaybackCoordinator` | #183 (closed) | Done | |
| Sleep timer: duration, end of chapter | `SleepTimerSheet`, `SleepTimer` | #55 (closed), #183 (closed), #600 (closed), PR #604 | Done | Each account's playback scope creates a timer (#600, PR #604). The player, macOS menu, CarPlay and App Intent controls use it. Manual checks are in #210. |
| Sleep timer: auto-sleep window, rewind, shake to reset and sensitivity, reset feedback, almost-done chime, fade-out | `SleepTimer` | #55 (closed), #147 (closed), #183 (closed), #600 (closed), PR #604 | Done | Each account's playback scope creates a timer (#600, PR #604). Manual checks are in #210. |
| Media-control seeking | `NowPlayingController` | #183 (closed) | Done | |
| Lock Screen, remote commands, Now Playing | `NowPlayingController`, `NowPlayingBridge` | #54 (closed), #183 (closed), #721 (closed), PR #731 (closed) | Done | Metadata, remote commands and artwork are wired. Active-session downloaded-cover refresh remains #747/#753; device scenarios remain #210. |
| Queue, next episode | `PlaybackQueue` | #60 (closed), #156 (closed) | Done | Both tracking issues are closed. Auto-advance, queue controls, background-safe behavior and the Duo Up Next pane are implemented; manual playback checks remain in #210. |
| Haptics | ABSCore `HapticFeedback`, ABSUI `absHaptic` | #147 (closed) | Done | The player's transport controls use the Haptic feedback setting. The sleep timer's reset vibration has its own toggle, "Disable vibrate on reset" (`disableSleepTimerResetFeedback`). |
| Cast and routes | ABSUI `RoutePicker` (AirPlay) | #183 (closed) | Done | Cast was never confirmed in legacy; AirPlay only. |
| Close player | `MiniPlayerView`, `PlayerSlot` | #183 (closed) | Done | |
| Total track, scale elapsed time by speed, lock player | `PlayerOptionsMenu` | #505 (closed), PR #526 | Done | Listed under Gaps found in the first draft. |
| `Appbar`, `SideDrawer` | `MainTabView` | #44 (closed) | Done | The shell is wired; device, windowing, deep-link and Now Playing checks remain in #210. |
| `Order`, `Filter` modals | `LibrarySortMenu`, `LibraryFilterSheet` | #63 (closed) | Done | |
| `Dialog` modal | System alerts | — | Done | |
| `ItemMoreMenu`, `ItemDetails` modals | `ItemDetailMoreMenu`, `ItemDetailInfoSheet` | #67 (closed), #342 (closed) | Done | |
| `SleepTimerLength`, `AutoSleepTimerRewindLength` modals | `SleepTimerLengthPicker`, `SleepTimerSettingsSection` | #55 (closed), #91 (closed), #600 (closed), PR #604 | Done | |
| `Fullscreen` modal | `NowPlayingView` | #183 (closed) | Done | |
| `FullscreenCover` modal | Cover viewer in `ItemDetailContent` | #293 (closed), #66 (closed) | Done | Implementation issue #66 is closed; remaining manual scenarios are in #210. |
| Native `AudioPlayer`, `PlayerHandler`, `PlayerProgress`, rate managers | ABSPlayback `AudioEngine`, `PlaybackCoordinator`, `ProgressSyncer` | #183 (closed), #184 (closed) | Done | |
| Native `AudioPlayerSleepTimer` | `SleepTimer` | #55 (closed), #600 (closed), PR #604 | Done | |
| Native `NowPlayingInfo`, `PlayerEvents`, `AbsAudioPlayer` | `NowPlayingController`, `PlaybackScope` | #183 (closed), #721 (closed), PR #731 (closed) | Done | Now Playing artwork is wired. Live replacement of downloaded artwork remains #747/#753. |

## Settings

The settings mapping is in [Settings](settings.md); this table records status.

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Defaults | `AppSettings.Default` | #91 (closed) | Done | Matches the inventory, except that the theme follows the system. |
| Display: alternate view, haptics, theme | `SettingsView` | #91 (closed); #734 | Done | Haptics and theme are implemented; the nonfunctional bookshelf view setting is dropped. |
| App icon (native addition) | `AppIconPickerModel`, `AppIconPicker` | #728 (closed), PR #733 | Done | Shelf is the default; Enso and Pages are alternates on iOS. |
| Display: orientation lock | — | — | Dropped | The system controls orientation ([ADR 0004](adr/0004-navigation.md), [Settings](settings.md)). |
| Display: language | — | — | Dropped | Replaced by the system per-app language ([Settings](settings.md)). |
| Playback: jump amounts, auto-rewind, MP3 index seeking, media-control seeking | `SettingsView` | #91 (closed) | Done | |
| Sleep timer settings | `SleepTimerSettingsSection` | #91 (closed), #600 (closed), PR #604 | Done | Each account's timer uses the saved settings (#600, PR #604). |
| Data: cellular download and stream policy | `SettingsView` | #91 (closed) | Done | |
| Android Auto | — | #79 (closed), #80 (closed), #81 (closed) | Dropped | Replaced by CarPlay ([Settings](settings.md)). Continue, Library, Latest and Downloads tabs (#80), the scene (#79), and Now Playing buttons (#81) are implemented. The owner confirmed real CarPlay operation on 2026-12-12 (#739 closed); broader regression scenarios remain #210. |

## Offline native references

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `AbsDownloader` | `DownloadEngine` | #72 (closed) | Done | Background `URLSession`. |
| `AbsFileSystem` | `DownloadLayout` | #188 (closed) | Done | |
| `AbsDatabase`, `Database`, `DaoExtensions`, `Store` | ABSData `DataStack`, `SchemaV1`, store actors | #36 (closed), #37 (closed) | Done | |
| `AbsLogger`, `Logger` | ABSCore `Log`, `LogExporter` | #27 (closed) | Done | |
| `DownloadItem`, `DownloadItemPart` | `DownloadRecord`, `DownloadPart` | #73 (closed), PR #500 | Done | |
| `LocalFile`, `LocalLibraryItem`, `LocalPodcastEpisode` | `LocalFile`, `LocalLibraryItem`, `LocalItemStore` | #73 (closed) | Done | |
| `LocalMediaProgress` | `LocalMediaProgress`, `LocalProgressStore` | #74 (closed), PRs #496, #512, #594, #603 | Done | Downloaded items play from their local files with local sessions, which upload on reconnect. Downloaded ebooks keep their reading progress linked to the download (PR #603). Manual checks are in #210. |
| `MediaProgress` | ABSCore `MediaProgress` | #25 (closed) | Done | |
| `ApiClient` | ABSAPI `APIClient` | #29 (closed) | Done | |
| `SecureStorage` | `KeychainStore` | #154 (closed) | Done | |
| `ServerConnectionConfig` | `ServerConnectionRecord` | #38 (closed) | Done | |
| `AppDelegate`, `MyViewController` | `AudiobookshelfApp`, `AppEnvironment` | #44 (closed) | Done | Offline launch is #76; remaining shell checks are in #210. |

## Readers

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `Reader.vue` | `ReaderContainer` | #101 (closed), PRs #474, #596 | Done | Reachable from Read; other formats offer Open In. |
| `EpubReader.vue` | `EPUBWebView` | #104 (closed), PRs #456, #457, #458, #475, #548, #583, #597 | Done | Reachable from Read, with a table of contents, a gap over the Duo hinge, margins and keep screen awake. |
| `PdfReader.vue` | `PDFReaderView` | #102 (closed), PRs #452, #510 | Done | Reachable from Read. |
| `ComicReader.vue` (CBZ) | `ComicArchive`, `ComicReaderView` | #105 (closed), PRs #447, #477, #547 | Done | Reachable from Read. |
| `ComicReader.vue` (CBR) | — | — | Dropped | In-app reading would require a RAR dependency; CBZ covers the common case. Open In remains available ([ADR 0008](adr/0008-readers.md), decision 4). |
| `MobiReader.vue` | — | — | Dropped | The legacy engine has unclear licence provenance and stores no progress; Open In remains available ([ADR 0008](adr/0008-readers.md), decision 5). |

## Localisation

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `strings/*.json` (42 locales) | String Catalog | #22 (closed) | Done | See [Localization](localization.md). |
| Validation | `mise run strings:check` | #107 (closed), PRs #416, #446 | Done | Automated validation and per-app language support are implemented; manual RTL and locale checks remain in #210. |
| `languageCode` setting | — | — | Dropped | Replaced by the system per-app language. |

The inventory's "Suggested work packages" section lists packages of work, not
features, so it has no rows here.

## Remaining work and release acceptance

Legacy parity was approved by the owner in #111 on 2026-12-02. The old implementation
issues in this inventory have closed; do not reopen them merely because a later
regression scenario lacks device evidence. No fresh all-platform regression pass is
claimed by this documentation refresh.

- Current account, download, cover and access-loss correctness work, plus new
  transcription and EPUB follow-along features: [release checklist](release-checklist.md).
- Device, real-server, VoiceOver, offline and upgrade scenarios: #210.
- macOS UI tests locally and in CI: #46, still blocked on actual Automation Mode
  execution. A successful workflow containing a skipped macOS step is not a pass.
- iPad/accessibility follow-ups: #705 and #865; cover-test load investigation: #746.
- Signing/runtime evidence: #18; App Store readiness: #108; final documentation: #115.

#90 was closed **not planned**: the owner chose the system Now Playing widget
instead of the proposed Live Activities. Positive podcast-language filtering (#263)
was also dropped by owner decision. Neither is an outstanding parity gap.

## Manual regression checklist and sign-off

The owner approved original parity in #111. Release-candidate regression is separate:
record an actual build number, date, OS/device and server version in #210. Do not infer
passes from issue closure, uploads or this checklist refresh.

- [x] Original feature-parity approval recorded in #111 (2026-12-02).
- [x] Real CarPlay/head-unit operation confirmed by the owner in #739 (2026-12-12).
      The confirmation does not enumerate every scenario or identify the tested build.
- [ ] Release-candidate regression on iPhone, with exact TestFlight build recorded.
- [ ] Release-candidate regression on iPad, with exact TestFlight build recorded.
- [ ] Release-candidate regression on iPhone Duo, with exact TestFlight build recorded.
- [ ] Release-candidate regression on Mac, with exact TestFlight build recorded.
- [ ] Release-candidate CarPlay scenarios, with exact TestFlight build recorded.
- [ ] Release-blocking correctness issues resolved or explicitly accepted/deferred.
- [ ] Owner approval of the release candidate (not just original parity).
