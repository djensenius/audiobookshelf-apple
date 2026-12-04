import ABSCore
import Foundation

/// What CarPlay's templates allow (ADR 0004). The CarPlay delegate passes the system's values:
/// `min(12, CPListTemplate.maximumItemCount)` and `CPListTemplate.maximumSectionCount`, so this
/// target doesn't import CarPlay and tests can use small limits.
public struct CarPlayLimits: Sendable, Hashable {
    /// Rows in one list, across its sections, the "More…" row included. At least 2, so a page
    /// always has room for one row and "More…".
    public let maximumItemCount: Int
    /// Sections in one list. At least 1.
    public let maximumSectionCount: Int
    /// Templates in the navigation stack, its root (the tab bar, standing for each tab's root list)
    /// included. At least 1. Apple limits audio apps to 5: "the root template counts as the first
    /// template in the total" (`CPInterfaceController.pushTemplate(_:animated:completion:)`, and
    /// the CarPlay Developer Guide's template depth). The deepest list the browse tree has
    /// (``CarPlayDestination/depth``) is 4, which leaves room for Now Playing, but not for a list
    /// over it (``canPush(onto:)``).
    public let maximumDepth: Int

    public init(maximumItemCount: Int = 12, maximumSectionCount: Int = 12, maximumDepth: Int = 5) {
        self.maximumItemCount = max(2, maximumItemCount)
        self.maximumSectionCount = max(1, maximumSectionCount)
        self.maximumDepth = max(1, maximumDepth)
    }

    /// Lists trimmed to 12 rows (#79) within five levels.
    public static let standard = CarPlayLimits()

    /// Whether one more template fits on a stack of `stackCount` templates
    /// (`CPInterfaceController.templates.count`): pushing past ``maximumDepth`` fails, and
    /// without a completion handler CarPlay raises an exception.
    public func canPush(onto stackCount: Int) -> Bool {
        stackCount < maximumDepth
    }
}

/// The localized texts the builder needs. ABSAppModel has no strings, so the delegate passes
/// them from the app's catalog.
public struct CarPlayLabels: Sendable, Hashable {
    public let continueListening: String
    public let libraries: String
    public let books: String
    public let podcasts: String
    public let series: String
    public let authors: String
    /// The Latest tab: a podcast library's newest episodes.
    public let latest: String
    /// The Downloads tab: the account's downloaded books and episodes.
    public let downloads: String
    /// The row that shows the next rows of a list, for example "More…".
    public let more: String
    public let retry: String
    public let libraryLoadFailed: String
    public let latestLoadFailed: String

    public init(
        continueListening: String, libraries: String, books: String, podcasts: String, series: String,
        authors: String, latest: String, downloads: String, more: String, retry: String,
        libraryLoadFailed: String, latestLoadFailed: String
    ) {
        self.continueListening = continueListening
        self.libraries = libraries
        self.books = books
        self.podcasts = podcasts
        self.series = series
        self.authors = authors
        self.latest = latest
        self.downloads = downloads
        self.more = more
        self.retry = retry
        self.libraryLoadFailed = libraryLoadFailed
        self.latestLoadFailed = latestLoadFailed
    }
}

/// A list CarPlay can show, and where it sits in a tab's stack.
public enum CarPlayDestination: Sendable, Hashable {
    /// The Continue tab: the account's Continue Listening shelf.
    case continueListening
    /// The Library tab's root: the account's libraries.
    case libraries
    /// A library's categories: books (or podcasts), series and authors.
    case library(id: String, mediaType: MediaType)
    /// A library's items: books, collapsed series or podcasts.
    case items(libraryID: String)
    case series(libraryID: String)
    case authors(libraryID: String)
    case seriesBooks(libraryID: String, seriesID: String)
    case authorBooks(libraryID: String, authorID: String)
    case podcastEpisodes(libraryID: String, itemID: String)
    /// The Latest tab's root: a podcast library's newest episodes (#80).
    case latestEpisodes(libraryID: String)
    /// The Downloads tab's root: the account's downloaded books and episodes (#80).
    case downloads

    /// The list's level in its tab's stack; the tab's root is 1.
    public var depth: Int {
        switch self {
        case .continueListening, .libraries, .latestEpisodes, .downloads: 1
        case .library: 2
        case .items, .series, .authors: 3
        case .seriesBooks, .authorBooks, .podcastEpisodes: 4
        }
    }

    /// The library the list belongs to, if any.
    public var libraryID: String? {
        switch self {
        case .continueListening, .libraries, .downloads: nil
        case .library(let id, _): id
        case .items(let id), .series(let id), .authors(let id): id
        case .seriesBooks(let id, _), .authorBooks(let id, _), .podcastEpisodes(let id, _): id
        case .latestEpisodes(let id): id
        }
    }
}

/// One row of a CarPlay list: a text, an image and what tapping it does. Rows carry no
/// descriptive text (a description, duration, …), which CarPlay's driving guidelines discourage;
/// a Downloads row names its author or podcast in ``detail``. A playable row's ``elapsed`` and
/// ``duration`` are for `CPListItem.playbackConfiguration`, which the system draws, not text.
public struct CarPlayRow: Sendable, Hashable, Identifiable {
    public enum Action: Sendable, Hashable {
        /// Pushes the destination's list.
        case open(CarPlayDestination)
        /// Plays the item through the app's playback entry point, then shows Now Playing.
        case play(itemID: String, episodeID: String?)
        /// Shows the same list again from `offset` (an index into the list's model items, those
        /// left out as rows included), in place: the template's sections are
        /// replaced, so paging never adds a level. The delegate loads more items first when the
        /// list needs them (``CarPlayContentBuilder/rowsNeeded(offset:)``).
        case more(CarPlayDestination, offset: Int)
        /// Retries a particular failed later-page request in the same list.
        case retry(CarPlayDestination, attempt: Int)
    }

    public let id: String
    public let text: String
    /// The row's second line, `CPListItem.detailText`: a download's author or podcast; `nil` for
    /// none.
    public let detail: String?
    /// `nil` when the row has no image.
    public let image: ImageKey?
    /// Listening progress from 0 to 1, for `CPListItem.playbackProgress`; `nil` when not shown.
    public let progress: Double?
    /// Seconds listened, for `CPPlaybackConfiguration.elapsedTime`; `nil` when ``progress`` or
    /// ``duration`` is unknown, like ``progress``, so the row claims no position it doesn't know.
    public let elapsed: TimeInterval?
    /// The item's length in seconds, for `CPPlaybackConfiguration.duration`; `nil` when unknown.
    public let duration: TimeInterval?
    /// Whether the item is marked finished, so playing it starts over (``playbackAction(isPlaying:)``).
    public let isFinished: Bool
    /// An item that can't be played (missing on the server, or without audio) is shown disabled.
    public let isEnabled: Bool
    public let action: Action

    public init(
        id: String, text: String, detail: String? = nil, image: ImageKey? = nil, progress: Double? = nil,
        elapsed: TimeInterval? = nil, duration: TimeInterval? = nil, isFinished: Bool = false, isEnabled: Bool = true,
        action: Action
    ) {
        self.id = id
        self.text = text
        self.detail = detail
        self.image = image
        self.progress = progress
        self.elapsed = elapsed
        self.duration = duration
        self.isFinished = isFinished
        self.isEnabled = isEnabled
        self.action = action
    }

    /// The playback action `CPPlaybackConfiguration` shows for the row: what tapping it does.
    /// A tap always plays through `PlayItemAction` with no start time, which never pauses: the
    /// item `isPlaying` keeps playing where it is, so it's play. A finished item that isn't playing
    /// starts over from 0 (`ResumePosition.startTime`, and `PlaybackCoordinator.resumeLoaded`
    /// from the end), so it's replay; anything else resumes, so it's play. `nil` for a row that
    /// doesn't play, or whose ``elapsed`` or ``duration`` is unknown: it gets no playback
    /// configuration.
    public func playbackAction(isPlaying: Bool) -> CarPlayRowPlaybackAction? {
        guard case .play = action, elapsed != nil, duration != nil else { return nil }
        return isFinished && !isPlaying ? .replay : .play
    }
}

/// What tapping a playable row does to its playback, for `CPPlaybackConfiguration.Action`.
public enum CarPlayRowPlaybackAction: Sendable, Hashable {
    case play
    case replay
}

public struct CarPlaySection: Sendable, Hashable, Identifiable {
    public let id: String
    public let header: String?
    public let rows: [CarPlayRow]

    public init(id: String, header: String? = nil, rows: [CarPlayRow]) {
        self.id = id
        self.header = header
        self.rows = rows
    }
}

/// The content of one `CPListTemplate`.
public struct CarPlayList: Sendable, Hashable {
    public let destination: CarPlayDestination
    public let title: String
    public let sections: [CarPlaySection]
    /// The index of the model item the page starts from, when the list is paged with "More…".
    public let offset: Int

    public init(destination: CarPlayDestination, title: String, sections: [CarPlaySection], offset: Int = 0) {
        self.destination = destination
        self.title = title
        self.sections = sections
        self.offset = offset
    }

    public var depth: Int { destination.depth }
    public var rows: [CarPlayRow] { sections.flatMap(\.rows) }
}
