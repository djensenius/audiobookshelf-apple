import ABSAPI
import ABSCore
import Foundation
import Observation

/// The endpoints CarPlay's Library and Latest tabs load from. `LibraryStoreServices` conforms
/// (``LibraryStore/makeServices()``); tests use fakes.
public typealias CarPlayBrowseService = LibraryService & ItemDetailService & SeriesAuthorsService
    & LatestEpisodesService

/// Whether a browse list has something to show yet.
public enum CarPlayBrowseStatus: Sendable, Hashable {
    /// Its first page is on its way, or hasn't been asked for.
    case loading
    /// Its first page failed; ``CarPlayBrowseModel/refresh(_:offset:)`` retries it.
    case failed
    /// It has rows, or it's known to have none.
    case loaded
}

/// Lets an already-started shared page finish while stopping its automatic empty-page chain.
private final class BrowseCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// CarPlay's Library and Latest tabs (#80) for one signed-in account: what each list of the
/// browse tree (``CarPlayContentBuilder``) shows, and the loads behind it. The CarPlay delegate
/// shows ``list(_:offset:)`` for each list template it has, calls ``load(_:offset:)`` when it
/// shows one or pages it with "More…", ``refresh(_:offset:)`` when it shows again, and plays a
/// tapped row through ``CarPlayRootModel/play(_:in:of:)``.
///
/// The libraries and their categories come from the shared ``LibraryStore``, so they follow its
/// refreshes. Every other list is an ``ItemListModel`` created on first use and kept for the
/// model's life, so going back and forth doesn't reload it; lists of a library the store no longer
/// has are empty and dropped. Opening a library switches CarPlay's library and saves it as the
/// account's last-used one (``LibraryStore/saveLastLibraryID(_:)``, ADR 0004), which the
/// Continue tab follows. The Latest tab shows that library's newest episodes when it's a podcast
/// library, else the first podcast library's, and has no list without one (``latestLibraryID``).
///
/// A model belongs to one account: the delegate creates one per ``SessionIdentity`` and replaces
/// it when the account changes. While the store doesn't serve its account, every list is empty
/// and nothing loads.
@MainActor
@Observable
public final class CarPlayBrowseModel {
    /// The longest a list's model pages in one ``load(_:offset:)``, so a server sending pages
    /// that add nothing can't keep it loading.
    public static let maximumPagesPerLoad = 10

    /// A completed retry, valid only for the originating model, operation and displayed page.
    public struct RetryResult: Sendable, Hashable {
        fileprivate let owner: ObjectIdentifier
        fileprivate let destination: CarPlayDestination
        fileprivate let offset: Int
        fileprivate let operation: Int
    }

    public let identity: SessionIdentity
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let sessionGeneration: Int
    @ObservationIgnored private let service: any CarPlayBrowseService
    @ObservationIgnored private let builder: CarPlayContentBuilder
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let itemCapacity: Int
    /// The models of the lists opened so far.
    private var sources: [CarPlayDestination: Source] = [:]
    /// The lists a page has arrived for, even one whose items were all left out (episodes that
    /// don't map, say): they've loaded, so a list that hasn't ended offers "More…".
    private var answered: Set<CarPlayDestination> = []
    private var pageFailures: [CarPlayDestination: Int] = [:]
    private var failedRefreshes: Set<CarPlayDestination> = []
    @ObservationIgnored private var operations: [CarPlayDestination: Int] = [:]
    @ObservationIgnored private var nextOperation = 0
    @ObservationIgnored private var refreshing: Set<CarPlayDestination> = []
    @ObservationIgnored private var refreshWaiters: [CarPlayDestination: [CheckedContinuation<Void, Never>]] = [:]
    /// The text of the row that opened a list, as its title.
    @ObservationIgnored private var titles: [CarPlayDestination: String] = [:]

    /// - Parameters:
    ///   - store: The shared library store, which serves `identity`'s account.
    ///   - service: The account's services (``LibraryStore/makeServices()``).
    ///   - limits: The car's list limits (``CarPlayLimits``).
    ///   - imageBucket: The width bucket of row images (``CarPlayContentBuilder/imageBucket``).
    ///   - pageSize: Items per page of a paged list.
    ///   - maximumItemCount: The actual system item limit, including values below two.
    ///   - maximumSectionCount: The actual system section limit, including zero.
    public init(
        store: LibraryStore, identity: SessionIdentity, service: any CarPlayBrowseService,
        limits: CarPlayLimits = .standard, labels: CarPlayLabels, imageBucket: ImageWidthBucket = .small,
        pageSize: Int = 50, maximumItemCount: Int? = nil, maximumSectionCount: Int? = nil
    ) {
        self.store = store
        sessionGeneration = store.sessionGeneration
        self.identity = identity
        self.service = service
        self.pageSize = max(1, pageSize)
        let itemLimit = min(limits.maximumItemCount, max(0, maximumItemCount ?? limits.maximumItemCount))
        let sectionLimit = min(limits.maximumSectionCount, max(0, maximumSectionCount ?? limits.maximumSectionCount))
        itemCapacity = sectionLimit == 0 ? 0 : itemLimit
        let effectiveLimits = CarPlayLimits(
            maximumItemCount: itemLimit, maximumSectionCount: sectionLimit, maximumDepth: limits.maximumDepth)
        builder = CarPlayContentBuilder(
            limits: effectiveLimits, labels: labels, serverID: identity.connectionID, imageBucket: imageBucket)
    }

    private var isServed: Bool { store.sessionGeneration == sessionGeneration && store.serves(identity) }

    /// Whether CarPlay's pushed lists stay open when the root model's load trigger changes to
    /// `identity`: while it's still this model's account, whatever the Continue tab shows. Its
    /// loading or failure after a library switch leaves browsing alone; a sign-out or an account
    /// switch closes it.
    public func keepsBrowsing(for identity: SessionIdentity?) -> Bool {
        identity != nil && identity == self.identity && store.sessionGeneration == sessionGeneration
    }

    // MARK: - Lists

    /// The library the Latest tab shows: CarPlay's library when it's a podcast library, else the
    /// account's first podcast library; `nil` without one, when the tab isn't shown.
    public var latestLibraryID: String? {
        guard isServed else { return nil }
        let libraries = store.libraries
        if let current = store.initialLibraryID,
            libraries.contains(where: { $0.id == current && $0.mediaType == .podcast })
        {
            return current
        }
        return libraries.first { $0.mediaType == .podcast }?.id
    }

    /// The page of `destination`'s list from `offset`, as loaded so far: empty until its first
    /// page arrives (so no "More…" row hides the loading or failure message), and for a library
    /// the store no longer has.
    public func list(_ destination: CarPlayDestination, offset: Int = 0) -> CarPlayList {
        let list = rawList(destination, offset: offset)
        guard itemCapacity >= 2, isServed, let libraryID = destination.libraryID, isKnown(libraryID),
            builder.canOpen(destination), let attempt = failureAttempt(destination)
        else { return bounded(list) }
        var rows = list.rows
        if let last = rows.last, case .more = last.action {
            rows.removeLast()
        } else if rows.count >= itemCapacity {
            return list
        }
        rows.append(retryRow(destination, attempt: attempt, offset: offset))
        return CarPlayList(
            destination: list.destination, title: list.title,
            sections: [CarPlaySection(id: "rows", rows: rows)], offset: list.offset)
    }

    private func rawList(_ destination: CarPlayDestination, offset: Int) -> CarPlayList {
        let empty = CarPlayList(destination: destination, title: title(of: destination), sections: [])
        guard isServed else { return empty }
        let navigationPaging = itemCapacity == 1
        switch destination {
        case .continueListening, .downloads:
            return empty
        case .libraries:
            return builder.libraries(store.libraries, offset: offset, navigationPaging: navigationPaging)
        case .library(let id, _):
            guard let library = store.library(id: id) else { return empty }
            return builder.library(library, offset: offset, navigationPaging: navigationPaging)
        default:
            guard let libraryID = destination.libraryID, isKnown(libraryID), let source = sources[destination],
                status(destination) == .loaded
            else { return empty }
            let list: CarPlayList
            switch (destination, source) {
            case (.series, .series(let model)):
                list = builder.series(
                    model.items, reachedEnd: model.reachedEnd, libraryID: libraryID, offset: offset,
                    navigationPaging: navigationPaging)
            case (.authors, .authors(let model)):
                list = builder.authors(
                    model.items, reachedEnd: model.reachedEnd, libraryID: libraryID, offset: offset,
                    navigationPaging: navigationPaging)
            case (.latestEpisodes, .episodes(let model)):
                list = builder.latestEpisodes(
                    model.items, reachedEnd: model.reachedEnd, libraryID: libraryID, offset: offset,
                    navigationPaging: navigationPaging)
            case (_, .items(let model)):
                list = builder.items(
                    model.items, reachedEnd: model.reachedEnd, in: destination, title: empty.title, offset: offset,
                    navigationPaging: navigationPaging)
            case (_, .episodes(let model)):
                list = builder.items(
                    model.items, reachedEnd: model.reachedEnd, in: destination, title: empty.title, offset: offset,
                    navigationPaging: navigationPaging)
            default:
                return empty
            }
            return list
        }
    }

    /// A zero item or section limit cannot display rows. At one, the hidden forward control
    /// becomes a navigation button. Bar-button visibility still needs device validation.
    private func bounded(_ list: CarPlayList) -> CarPlayList {
        guard itemCapacity < 2 else { return list }
        let rows = Array(list.rows.prefix(itemCapacity))
        let sections = rows.isEmpty ? [] : [CarPlaySection(id: "rows", rows: rows)]
        return CarPlayList(destination: list.destination, title: list.title, sections: sections, offset: list.offset)
    }

    /// A navigation-bar retry when the real limit cannot hold both an item and an in-list retry.
    /// Its ID includes the displayed offset so an action from an earlier page cannot be reused.
    public func navigationRetry(_ destination: CarPlayDestination, offset: Int) -> CarPlayRow? {
        guard isServed, let libraryID = destination.libraryID, isKnown(libraryID),
            builder.canOpen(destination), let attempt = failureAttempt(destination)
        else { return nil }
        let raw = rawList(destination, offset: offset)
        if itemCapacity >= 2 {
            guard raw.rows.count >= itemCapacity, let last = raw.rows.last else { return nil }
            if case .more = last.action { return nil }
        }
        return retryRow(destination, attempt: attempt, offset: offset)
    }

    private func retryRow(_ destination: CarPlayDestination, attempt: Int, offset: Int) -> CarPlayRow {
        let message: String
        if case .latestEpisodes = destination {
            message = builder.labels.latestLoadFailed
        } else {
            message = builder.labels.libraryLoadFailed
        }
        return CarPlayRow(
            id: "retry-\(attempt)-\(offset)", text: builder.labels.retry, detail: message,
            action: .retry(destination, attempt: attempt))
    }

    /// The forward control hidden by the sole occupied row, for the navigation bar.
    public func navigationMore(_ destination: CarPlayDestination, offset: Int) -> CarPlayRow? {
        guard itemCapacity == 1, isServed else { return nil }
        let rows = rawList(destination, offset: offset).rows
        guard rows.count > 1, let more = rows.last, case .more(_, let next) = more.action else { return nil }
        return CarPlayRow(id: "nav-more-\(offset)-\(next)", text: more.text, action: more.action)
    }

    /// An empty page can start another request automatically, even as a bounded load ends.
    private func failureAttempt(_ destination: CarPlayDestination) -> Int? {
        if let attempt = pageFailures[destination] { return attempt }
        guard let pager = sources[destination]?.pager, pager.error != nil,
            failedRefreshes.contains(destination) || pager.loadedPageCount > 0
        else { return nil }
        return operations[destination]
    }

    /// Whether `destination`'s list has loaded, for the message an empty list shows.
    public func status(_ destination: CarPlayDestination) -> CarPlayBrowseStatus {
        switch destination {
        case .continueListening, .downloads:
            return .loaded
        case .libraries, .library:
            if store.hasLoaded { return .loaded }
            return store.error == nil ? .loading : .failed
        default:
            guard let destinationLibrary = destination.libraryID, isKnown(destinationLibrary) else { return .loaded }
            guard let pager = sources[destination]?.pager else { return .loading }
            if pager.loadedPageCount > 0 || pager.loadedCount > 0 || pager.reachedEnd || answered.contains(destination)
            {
                return .loaded
            }
            return pager.error == nil ? .loading : .failed
        }
    }

    /// Whether `row` is shown on the page of `destination`'s list from `offset`: by its ID, action
    /// and image, whatever its progress, and enabled. A tap from a page that has changed since is
    /// ignored.
    public func shows(_ row: CarPlayRow, in destination: CarPlayDestination, offset: Int) -> Bool {
        list(destination, offset: offset).rows.contains {
            $0.id == row.id && $0.action == row.action && $0.image == row.image && $0.isEnabled
        }
    }

    /// Return to the first page only after a successful, finished load proves this page is empty.
    public func offset(of destination: CarPlayDestination, afterRefreshFrom offset: Int) -> Int {
        guard isServed, !Task.isCancelled, itemCapacity > 0, offset > 0, !refreshing.contains(destination),
            failureAttempt(destination) == nil, !failedRefreshes.contains(destination),
            status(destination) == .loaded, list(destination, offset: offset).rows.isEmpty
        else {
            return offset
        }
        switch destination {
        case .libraries, .library:
            guard !store.isLoading, store.error == nil else { return offset }
        default:
            guard let pager = sources[destination]?.pager, !pager.isLoading, pager.error == nil, pager.reachedEnd
            else { return offset }
        }
        return 0
    }

    // MARK: - Navigation and loading

    /// The list a tapped row opens, to push, or `nil` when it opens none or is past the depth
    /// limit. Opening a library makes it CarPlay's library and the account's last-used one.
    public func open(_ row: CarPlayRow) -> CarPlayDestination? {
        guard isServed, case .open(let destination) = row.action, builder.canOpen(destination) else { return nil }
        titles[destination] = row.text
        if case .library(let id, _) = destination, store.lastLibraryID != id { store.saveLastLibraryID(id) }
        return destination
    }

    /// Resolves a visible forward control after any refresh, then loads its destination before
    /// moving the template. A refresh may replace or shorten the page, so resolve its control again.
    public func advance(_ row: CarPlayRow, in destination: CarPlayDestination, offset: Int) async -> Int? {
        guard isServed, case .more(let target, _) = row.action, target == destination,
            shows(row, in: destination, offset: offset) || navigationMore(destination, offset: offset) == row
        else { return nil }
        while true {
            while refreshing.contains(destination) {
                await withCheckedContinuation { refreshWaiters[destination, default: []].append($0) }
            }
            guard isServed, !Task.isCancelled, !failedRefreshes.contains(destination) else { return nil }
            let current =
                navigationMore(destination, offset: offset)
                ?? list(destination, offset: offset).rows.first { if case .more = $0.action { true } else { false } }
            guard let current, case .more(_, let next) = current.action else {
                let corrected = self.offset(of: destination, afterRefreshFrom: offset)
                return corrected == offset ? nil : corrected
            }
            let operation = operations[destination]
            // A bounded load may have fewer retained items than the displayed offset (or none
            // at all). A More tap continues loading that page instead of moving backwards.
            await load(destination, offset: max(offset, next))
            guard isServed, !Task.isCancelled else { return nil }
            if refreshing.contains(destination) || operations[destination] != operation { continue }
            if next <= offset { return self.offset(of: destination, afterRefreshFrom: offset) }
            if list(destination, offset: next).rows.isEmpty, navigationRetry(destination, offset: next) == nil {
                return self.offset(of: destination, afterRefreshFrom: offset)
            }
            return next
        }
    }

    /// Loads `destination`'s list until it has the items for the page from `offset`
    /// (``CarPlayContentBuilder/rowsNeeded(offset:)``) or all of them, at most
    /// ``maximumPagesPerLoad`` pages, stopping at a failure. The libraries load with the store,
    /// once.
    public func load(_ destination: CarPlayDestination, offset: Int = 0) async {
        guard isServed, !Task.isCancelled, failureAttempt(destination) == nil, !failedRefreshes.contains(destination),
            !refreshing.contains(destination)
        else { return }
        let operation = operations[destination] ?? beginOperation(destination)
        let cancellation = BrowseCancellation()
        await withTaskCancellationHandler {
            await load(destination, offset: offset, operation: operation, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func beginOperation(_ destination: CarPlayDestination) -> Int {
        nextOperation += 1
        operations[destination] = nextOperation
        return nextOperation
    }

    private func load(
        _ destination: CarPlayDestination, offset: Int, operation: Int, cancellation: BrowseCancellation,
        retry: Bool = false
    ) async {
        guard isServed, !Task.isCancelled, operations[destination] == operation else { return }
        switch destination {
        case .continueListening, .downloads:
            return
        case .libraries, .library:
            if !store.hasLoaded { await store.refresh() }
            return
        default:
            break
        }
        dropRemovedLibraries()
        guard let pager = source(for: destination)?.pager else { return }
        let needed = builder.rowsNeeded(offset: offset)
        for index in 0..<Self.maximumPagesPerLoad {
            guard isServed, !Task.isCancelled, operations[destination] == operation,
                sources[destination]?.pager === pager,
                (pager.isLoading || ((pager.loadedCount < needed || (retry && index == 0)) && !pager.reachedEnd)),
                let page = pager.loadNextPage(continuingWhile: { !cancellation.isCancelled })
            else {
                return
            }
            await page.value
            guard isServed, operations[destination] == operation, sources[destination]?.pager === pager else { return }
            if pager.error != nil {
                if pager.loadedPageCount > 0 || pager.loadedCount > 0 || answered.contains(destination) {
                    pageFailures[destination] = operation
                }
                return
            }
            answered.insert(destination)
            guard !Task.isCancelled else { return }
        }
        // Empty pages can start a bounded automatic load just as the loop reaches its limit.
        // Join those already-started requests before deciding whether an offset is out of range.
        for _ in 0..<pager.maxEmptyPagesInARow {
            guard isServed, !Task.isCancelled, operations[destination] == operation,
                sources[destination]?.pager === pager, pager.isLoading,
                let page = pager.loadNextPage(continuingWhile: { !cancellation.isCancelled })
            else { return }
            await page.value
        }
    }

    /// Retries only the still-visible failure, without restarting the loaded list.
    @discardableResult
    public func retry(_ row: CarPlayRow, in destination: CarPlayDestination, offset: Int) async -> RetryResult? {
        let cancellation = BrowseCancellation()
        return await withTaskCancellationHandler {
            await retry(row, in: destination, offset: offset, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func retry(
        _ row: CarPlayRow, in destination: CarPlayDestination, offset: Int, cancellation: BrowseCancellation
    ) async -> RetryResult? {
        guard isServed, !Task.isCancelled, !refreshing.contains(destination),
            case .retry(let target, let attempt) = row.action,
            target == destination,
            failureAttempt(destination) == attempt,
            shows(row, in: destination, offset: offset) || navigationRetry(destination, offset: offset) == row
        else { return nil }
        let retriedRefresh = failedRefreshes.contains(destination)
        let operation = beginOperation(destination)
        if retriedRefresh {
            await refresh(destination, offset: offset, operation: operation, cancellation: cancellation)
        } else {
            pageFailures[destination] = nil
            failedRefreshes.remove(destination)
            await load(destination, offset: offset, operation: operation, cancellation: cancellation, retry: true)
        }
        guard isServed, !Task.isCancelled, operations[destination] == operation else { return nil }
        return RetryResult(
            owner: ObjectIdentifier(self), destination: destination, offset: offset, operation: operation)
    }

    /// Resolves a completed retry only while it still owns the same session and page.
    public func offset(afterRetry result: RetryResult, in destination: CarPlayDestination, from offset: Int) -> Int? {
        guard isServed, !Task.isCancelled, result.owner == ObjectIdentifier(self), result.destination == destination,
            result.offset == offset, operations[destination] == result.operation, !refreshing.contains(destination)
        else { return nil }
        return self.offset(of: destination, afterRefreshFrom: offset)
    }

    /// Reloads `destination`'s list, for example when it shows again: the libraries reload with
    /// the store, which drops the lists of a removed library; another list reloads from its first
    /// page, keeping its rows until that page replaces them, then loads on to the page from
    /// `offset`.
    public func refresh(_ destination: CarPlayDestination, offset: Int = 0) async {
        guard isServed, !Task.isCancelled else { return }
        let operation = beginOperation(destination)
        let cancellation = BrowseCancellation()
        await withTaskCancellationHandler {
            await refresh(destination, offset: offset, operation: operation, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func refresh(
        _ destination: CarPlayDestination, offset: Int, operation: Int, cancellation: BrowseCancellation
    ) async {
        guard isServed, !Task.isCancelled, operations[destination] == operation else { return }
        refreshing.insert(destination)
        defer {
            if operations[destination] == operation {
                refreshing.remove(destination)
                let waiters = refreshWaiters.removeValue(forKey: destination) ?? []
                waiters.forEach { $0.resume() }
            }
        }
        pageFailures[destination] = nil
        switch destination {
        case .continueListening, .downloads:
            return
        case .libraries, .library:
            await store.refresh()
            dropRemovedLibraries()
            return
        default:
            break
        }
        // A list a page arrived for restarts from its first page, even when it kept no items.
        if let pager = sources[destination]?.pager,
            pager.loadedCount > 0 || pager.reachedEnd || answered.contains(destination)
        {
            failedRefreshes.insert(destination)
            let revision = pager.refreshRevision
            await pager.refresh(continuingWhile: { !cancellation.isCancelled })?.value
            // A failed first page keeps the rows on screen with their old paging: loading on
            // would append newer pages to them, so the list waits for the next refresh.
            guard isServed, operations[destination] == operation, sources[destination]?.pager === pager else { return }
            if pager.error != nil {
                if pager.refreshRevision != revision {
                    failedRefreshes.remove(destination)
                    pageFailures[destination] = operation
                }
                return
            }
            failedRefreshes.remove(destination)
        }
        await load(destination, offset: offset, operation: operation, cancellation: cancellation)
    }

    // MARK: - Sources

    /// A list's model, by the items it holds.
    private enum Source {
        case items(ItemListModel<LibraryQuery, ItemSummary>)
        case episodes(ItemListModel<String, ItemSummary>)
        case series(ItemListModel<String, SeriesSummary>)
        case authors(ItemListModel<String, AuthorSummary>)

        var pager: any CarPlayPager {
            switch self {
            case .items(let model): model
            case .episodes(let model): model
            case .series(let model): model
            case .authors(let model): model
            }
        }
    }

    /// Whether the store has `libraryID`, or doesn't know its libraries yet.
    private func isKnown(_ libraryID: String) -> Bool {
        !store.hasLoaded || store.libraries.contains { $0.id == libraryID }
    }

    private func dropRemovedLibraries() {
        let removed = sources.keys.filter { $0.libraryID.map { !isKnown($0) } ?? false }
        for destination in removed {
            sources[destination] = nil
            answered.remove(destination)
            pageFailures[destination] = nil
            failedRefreshes.remove(destination)
            operations[destination] = nil
            refreshing.remove(destination)
            let waiters = refreshWaiters.removeValue(forKey: destination) ?? []
            waiters.forEach { $0.resume() }
        }
    }

    private func title(of destination: CarPlayDestination) -> String {
        let labels = builder.labels
        switch destination {
        case .continueListening: return labels.continueListening
        case .libraries: return labels.libraries
        case .library(let id, _): return store.library(id: id)?.name ?? titles[destination] ?? ""
        case .items(let id): return store.mediaType(libraryID: id) == .podcast ? labels.podcasts : labels.books
        case .series: return labels.series
        case .authors: return labels.authors
        case .latestEpisodes: return labels.latest
        case .downloads: return labels.downloads
        case .seriesBooks, .authorBooks, .podcastEpisodes: return titles[destination] ?? ""
        }
    }

    /// `destination`'s model, created on first use.
    private func source(for destination: CarPlayDestination) -> Source? {
        if let source = sources[destination] { return source }
        guard let libraryID = destination.libraryID, isKnown(libraryID) else { return nil }
        let key = LibraryConnectionKey(connectionID: identity.connectionID, userID: identity.userID)
        let service = service
        let byTitle = "media.metadata.title"
        let source: Source
        switch destination {
        case .items:
            source = .items(books(LibraryQuery(sort: byTitle), libraryID: libraryID, key: key))
        case .seriesBooks(_, let seriesID):
            // No sort: the server's sequence order.
            source = .items(books(LibraryQuery(filter: .series(id: seriesID)), libraryID: libraryID, key: key))
        case .authorBooks(_, let authorID):
            source = .items(
                books(LibraryQuery(sort: byTitle, filter: .authors(id: authorID)), libraryID: libraryID, key: key))
        case .series:
            source = .series(
                .series(
                    service: service, libraryID: libraryID, pageSize: pageSize, prefetchThreshold: 0,
                    connectionKey: key))
        case .authors:
            // The endpoint isn't paged: one page holds every author.
            source = .authors(
                ItemListModel(query: libraryID, pageSize: 0, prefetchThreshold: 0, connectionKey: key) {
                    libraryID, page, limit in
                    let authors = try await service.authorList(libraryID: libraryID)
                    return PagedResults(
                        results: authors.map(AuthorSummary.init(author:)), total: authors.count, limit: limit,
                        page: page)
                })
        case .podcastEpisodes(_, let itemID):
            // The podcast's item holds every episode: one page, newest first.
            source = .episodes(
                ItemListModel(query: itemID, pageSize: 0, prefetchThreshold: 0, connectionKey: key) {
                    itemID, page, limit in
                    let item = try await service.item(id: itemID)
                    guard case .podcast(let podcast) = item.media else {
                        return PagedResults(results: [], total: 0, limit: limit, page: page)
                    }
                    let episodes = (podcast.episodes ?? []).sorted { ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0) }
                    return PagedResults(
                        results: episodes.map { ItemSummary(item: item, episode: $0) }, total: episodes.count,
                        limit: limit, page: page)
                })
        case .latestEpisodes:
            source = .episodes(
                ItemListModel(query: libraryID, pageSize: pageSize, prefetchThreshold: 0, connectionKey: key) {
                    libraryID, page, limit in
                    let response = try await service.recentEpisodes(libraryID: libraryID, page: page, limit: limit)
                    // Paging counts the server's rows, including episodes dropped here; the
                    // server sends no total, so a short page ends the list.
                    return PagedResults(
                        results: response.episodes.compactMap(LatestEpisode.init).map(\.summary), total: nil,
                        limit: response.limit, page: response.page, rawCount: response.rawCount)
                })
        case .continueListening, .libraries, .library, .downloads:
            return nil
        }
        sources[destination] = source
        return source
    }

    private func books(
        _ query: LibraryQuery, libraryID: String, key: LibraryConnectionKey
    ) -> ItemListModel<LibraryQuery, ItemSummary> {
        .filteredBooks(
            service: service, libraryID: libraryID, query: query, pageSize: pageSize, prefetchThreshold: 0,
            connectionKey: key)
    }
}

/// What ``CarPlayBrowseModel`` needs of a list's ``ItemListModel``, whatever its items.
@MainActor
private protocol CarPlayPager: AnyObject {
    var loadedCount: Int { get }
    var loadedPageCount: Int { get }
    var refreshRevision: Int { get }
    var isLoading: Bool { get }
    var maxEmptyPagesInARow: Int { get }
    var reachedEnd: Bool { get }
    var error: (any Error)? { get }
    func loadNextPage(continuingWhile shouldContinue: @escaping @Sendable () -> Bool) -> Task<Void, Never>?
    func refresh(continuingWhile shouldContinue: @escaping @Sendable () -> Bool) -> Task<Void, Never>?
}

extension ItemListModel: CarPlayPager {
    fileprivate var loadedCount: Int { items.count }
}
