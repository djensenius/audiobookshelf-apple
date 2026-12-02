# Parity checklist

This checklist maps every row of the
[legacy feature inventory](research/legacy-feature-inventory.md) to its native
replacement, the issue or PR that tracks it, or a decision to drop it. It was
written for [#111](https://github.com/djensenius/audiobookshelf-apple/issues/111)
(PR #506) and is updated as issues close.

Statuses were checked against GitHub and the code at main `7e7e05c3a`
(2026-12-02). Issue states in the Tracking column are snapshots; PRs there
are merged unless explicitly marked otherwise. Open issues that are only waiting
on device, server or maintainer acceptance use **Needs acceptance**; that does not mean feature-complete or
release-approved.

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
artwork is still missing (#721); runtime checks on devices remain open under #44.

## Pages and workflows

### Home and bookshelf

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Personalised shelves, continue listening | `HomeView`, `HomeShelvesView` | #62 (closed), PRs #295, #313 | Done | |
| Local (downloaded) shelves | `DownloadedShelfModel` (ABSAppModel), `HomeView` | #76 (closed), PRs #455, #509, #546, #549, #588, #595 | Done | Home shows the downloaded shelves and the disconnected state. Manual checks are in #210. |
| Disconnected messaging | `ConnectionBannerModel`, `ServerActionAvailability` (ABSAppModel), `ConnectionBannerHost`, `ConnectionIndicatorToolbar` | #76 (closed), PRs #455, #509, #588, #595 | Done | The banner, the toolbar indicator (#595, part of #59) and offline gating of server-only menu actions are in the app. Manual checks are in #210. |
| `BookshelfNavBar`, `BookshelfToolbar` | `MainTabView`, `LibraryPickerHeader`, `LibraryToolbar`, `LibrarySectionToolbar` | #44 (open), #722 (closed), PR #732 | Needs acceptance (#44) | The Browse section menu is available with the sidebar closed (#722). Device, windowing, deep-link and Now Playing checks remain in #210. |

### Library and discovery

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `bookshelf/library.vue` | `LibraryView` | #63 (closed), #263 (open) | In progress (#263) | Sort, filter and infinite scroll are implemented; positive podcast-language filtering is blocked by server behavior. |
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
| Metadata, description, fullscreen cover | `ItemDetailView`, `ItemDetailContent` | #66 (open) | Needs acceptance (#66) | The issue remains open for the manual Play check. |
| Play | `ItemDetailContent` | #183 (closed) | Done | #183 supplies `playItem`. Play links ask before playing (#577, PR #591). |
| Read | `ReaderContainer` | #101 (open), PRs #474, #596 | Needs acceptance (#101) | The Read button opens the reader; unsupported formats offer Open In. |
| Download | `ItemDownloadButton` | #75 (open), PRs #576, #582, #602 | Needs acceptance (#75) | Books and podcast episodes download from their detail and episode rows. Cards and list rows mark downloaded items (PR #602, part of #106); manual checks remain in #210. |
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
| `modals/rssfeeds/*` | `RssFeedSheet` | #96 (open), PRs #419, #463, #503, #605 | Needs acceptance (#96) | The sheet and its entry points are in the app. Live opens and closes reach an open sheet (#601, PR #605); the manual admin check is still open. |

### Offline

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `downloads.vue` | `DownloadsView` | #75 (open), PR #501 | Needs acceptance (#75) | |
| `downloading.vue` | `DownloadQueueView` | #75 (open), PR #501 | Needs acceptance (#75) | |
| `localMedia/item/_id.vue` | `LocalItemView`, `LocalItemDetailView` | #75 (open), PR #531 | Needs acceptance (#75) | |
| `modals/downloads/DownloadItem.vue` | `DownloadQueueRow` | #75 (open), PR #501 | Needs acceptance (#75) | |
| `localMedia/folders/*`, `SelectLocalFolderModal` | — | — | Dropped | Android-only: legacy hides it on iOS (`v-if="!isIos"`). Downloads use an app-managed folder ([#188](https://github.com/djensenius/audiobookshelf-apple/issues/188)); recorded in #75. |
| `LibrariesModal` | `LibraryPickerHeader` | #44 (open) | Needs acceptance (#44) | Shell checks remain in #210. |

### Account and connection

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `account.vue` | `AccountView` | #92 (closed), PR #483 | Done | |
| `connect.vue`, `ServerConnectForm` | `ConnectFlowView`, `ServerAddressView`, `LoginView` | #40 (closed) | Done | The native client requires server 2.26.0 or newer; see the compatibility decision below. |
| Servers older than 2.26.0 | — | #48 (open) | Dropped | The owner approved the 2.26.0 minimum; the legacy client supported older servers. #48 remains open for its results matrix. ADR 0007 still calls the floor provisional and needs a separate update. |
| Multi-server | `ServerListView`, `AccountManager` | #38 (closed) | Done | Hardening follow-ups: #227, #312, #349. |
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
| Alternate view | `SettingsView` | #91 (closed); issue needed | In progress (issue needed) | `enableAltView` is stored and exposed in Settings, but shelf and card rendering do not read it. |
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
| Lock Screen, remote commands, Now Playing | `NowPlayingController`, `NowPlayingBridge` | #54 (closed), #183 (closed), #721 (open), PR #731 (open) | In progress (#721) | Metadata and remote commands are wired, but the cover provider returns nil on main. PR #731 is pending; device checks remain in #44 and #210. |
| Queue, next episode | `PlaybackQueue` | #60 (closed), #156 (closed) | Done | Both tracking issues are closed. Auto-advance, queue controls, background-safe behavior and the Duo Up Next pane are implemented; manual playback checks remain in #210. |
| Haptics | ABSCore `HapticFeedback`, ABSUI `absHaptic` | #147 (closed) | Done | The player's transport controls use the Haptic feedback setting. The sleep timer's reset vibration has its own toggle, "Disable vibrate on reset" (`disableSleepTimerResetFeedback`). |
| Cast and routes | ABSUI `RoutePicker` (AirPlay) | #183 (closed) | Done | Cast was never confirmed in legacy; AirPlay only. |
| Close player | `MiniPlayerView`, `PlayerSlot` | #183 (closed) | Done | |
| Total track, scale elapsed time by speed, lock player | `PlayerOptionsMenu` | #505 (closed), PR #526 | Done | Listed under Gaps found in the first draft. |
| `Appbar`, `SideDrawer` | `MainTabView` | #44 (open) | Needs acceptance (#44) | The shell is wired; device, windowing, deep-link and Now Playing checks remain in #210. |
| `Order`, `Filter` modals | `LibrarySortMenu`, `LibraryFilterSheet` | #63 (closed) | Done | |
| `Dialog` modal | System alerts | — | Done | |
| `ItemMoreMenu`, `ItemDetails` modals | `ItemDetailMoreMenu`, `ItemDetailInfoSheet` | #67 (closed), #342 (closed) | Done | |
| `SleepTimerLength`, `AutoSleepTimerRewindLength` modals | `SleepTimerLengthPicker`, `SleepTimerSettingsSection` | #55 (closed), #91 (closed), #600 (closed), PR #604 | Done | |
| `Fullscreen` modal | `NowPlayingView` | #183 (closed) | Done | |
| `FullscreenCover` modal | Cover viewer in `ItemDetailContent` | #293 (closed), #66 (open) | Done | #66 remains open for its separate manual Play check. |
| Native `AudioPlayer`, `PlayerHandler`, `PlayerProgress`, rate managers | ABSPlayback `AudioEngine`, `PlaybackCoordinator`, `ProgressSyncer` | #183 (closed), #184 (closed) | Done | |
| Native `AudioPlayerSleepTimer` | `SleepTimer` | #55 (closed), #600 (closed), PR #604 | Done | |
| Native `NowPlayingInfo`, `PlayerEvents`, `AbsAudioPlayer` | `NowPlayingController`, `PlaybackScope` | #183 (closed), #721 (open), PR #731 (open) | In progress (#721) | Now Playing artwork is not yet wired on main. |

## Settings

The settings mapping is in [Settings](settings.md); this table records status.

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| Defaults | `AppSettings.Default` | #91 (closed) | Done | Matches the inventory, except that the theme follows the system. |
| Display: alternate view, haptics, theme | `SettingsView` | #91 (closed); issue needed | In progress (issue needed) | Haptics and theme are implemented; the alternate view setting is not wired to shelf or card rendering. |
| App icon (native addition) | `AppIconPickerModel`, `AppIconPicker` | #728 (closed), PR #733 | Done | Shelf is the default; Enso and Pages are alternates on iOS. |
| Display: orientation lock | — | — | Dropped | The system controls orientation ([ADR 0004](adr/0004-navigation.md), [Settings](settings.md)). |
| Display: language | — | — | Dropped | Replaced by the system per-app language ([Settings](settings.md)). |
| Playback: jump amounts, auto-rewind, MP3 index seeking, media-control seeking | `SettingsView` | #91 (closed) | Done | |
| Sleep timer settings | `SleepTimerSettingsSection` | #91 (closed), #600 (closed), PR #604 | Done | Each account's timer uses the saved settings (#600, PR #604). |
| Data: cellular download and stream policy | `SettingsView` | #91 (closed) | Done | |
| Android Auto | — | #79 (open), #80 (closed), #81 (open) | Dropped | Replaced by CarPlay ([Settings](settings.md)). Continue, Library, Latest and Downloads tabs (#80), the scene (#79), and Now Playing buttons (#81) are implemented. The scene and controls still need Apple's CarPlay entitlement (#77) and device checks in #210. |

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
| `AppDelegate`, `MyViewController` | `AudiobookshelfApp`, `AppEnvironment` | #44 (open) | Needs acceptance (#44) | Offline launch is #76; remaining shell checks are in #210. |

## Readers

| Legacy | Native | Tracking | Status | Notes |
| --- | --- | --- | --- | --- |
| `Reader.vue` | `ReaderContainer` | #101 (open), PRs #474, #596 | Needs acceptance (#101) | Reachable from Read; other formats offer Open In. |
| `EpubReader.vue` | `EPUBWebView` | #104 (open), PRs #456, #457, #458, #475, #548, #583, #597 | Needs acceptance (#104) | Reachable from Read, with a table of contents, a gap over the Duo hinge, margins and keep screen awake. |
| `PdfReader.vue` | `PDFReaderView` | #102 (open), PRs #452, #510 | Needs acceptance (#102) | Reachable from Read. |
| `ComicReader.vue` (CBZ) | `ComicArchive`, `ComicReaderView` | #105 (open), PRs #447, #477, #547 | Needs acceptance (#105) | Reachable from Read. |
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

## Remaining gaps

The following rows are not complete or accepted. Open issues are snapshots; the
owner sign-off remains separate from code completion. #111 is closed, but the
owner regression pass and sign-off are still outstanding.

- Alternate bookshelf view: `enableAltView` is not wired to shelf or card rendering; needs an issue.
- Shell, bookshelf navigation, library picker, player shell and app lifecycle: #44; manual checks #210.
- Library positive podcast-language filter: #263, blocked by server behavior.
- Book detail metadata and Play acceptance: #66; manual checks #210.
- Downloads, queue, local detail and download controls: #75; manual checks #210.
- RSS feed open/close: #96, manual admin check.
- Reader container and offline progress: #101; manual checks #210.
- PDF reader: #102; EPUB reader: #104; CBZ reader: #105. Manual checks #210.
- Now Playing / Lock Screen artwork and native Now Playing bridge: #721, pending PR #731; runtime checks #44 and #210.
- CarPlay scene and controls: #79 and #81; Apple entitlement #77 and manual checks #210.

Other release evidence: #46 is open only for the macOS UI-test run, which needs
Automation Mode on the runner; #48 remains open for the streaming results matrix,
not approval of the 2.26.0 minimum. #90 was closed **not planned**: the owner
said the system Now Playing widget covers the proposed Live Activities. It is not
a legacy parity item.

## Manual regression checklist and sign-off

The owner performs these checks; replace `TODO` with the current TestFlight build
number. See #210 for device and real-server scenarios. No pass is implied here.

- [ ] Manual regression pass on TestFlight build `TODO` on iPhone.
- [ ] Manual regression pass on TestFlight build `TODO` on iPad.
- [ ] Manual regression pass on TestFlight build `TODO` on iPhone Duo.
- [ ] Manual regression pass on TestFlight build `TODO` on Mac.
- [ ] Manual regression pass on TestFlight build `TODO` with CarPlay.
- [ ] No open P0 or P1 bugs, or each is explicitly deferred.
- [ ] Owner approval.
