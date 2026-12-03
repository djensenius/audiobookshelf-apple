import ABSAPI
import ABSCore
import Foundation
import Observation

/// The authors list of a library (`GET /api/libraries/:id/authors`), unpaged and in server
/// order; a port of the legacy `pages/bookshelf/authors.vue`.
///
/// Loading keeps the last list while reloading and after a failed reload, like ``StatsModel``.
/// When loads overlap, only the last one started is applied.
///
/// A model belongs to one library, client and account: views recreate it per library and under
/// the session's `.id(identity)` (ADR 0004).
@MainActor
@Observable
public final class AuthorsModel {
    public let libraryID: String
    /// The last loaded authors, in server order.
    public private(set) var authors: [AuthorSummary] = []
    /// The authors have been loaded at least once.
    public private(set) var hasLoaded = false
    public private(set) var isLoading = false
    /// The error of the last load, cleared by the next successful one.
    public private(set) var error: (any Error)?

    @ObservationIgnored private let service: any SeriesAuthorsService
    @ObservationIgnored private var sequence = 0
    /// Scan counts are not permission-filtered. Coalesce scan and in-flight author changes into
    /// a permission-filtered list reload.
    @ObservationIgnored private var needsCountRefresh = false
    @ObservationIgnored private(set) var countRefreshTask: Task<Void, Never>?
    /// Only the currently owned refresh may clear its task or schedule its successor.
    @ObservationIgnored private var countRefreshID = 0

    public init(libraryID: String, service: any SeriesAuthorsService) {
        self.libraryID = libraryID
        self.service = service
    }

    /// Loaded, with no authors.
    public var isEmpty: Bool { hasLoaded && authors.isEmpty }

    /// Loads unless the authors have already loaded.
    public func loadIfNeeded() async {
        guard !hasLoaded else { return }
        await load()
    }

    /// Loads the authors. A response to an older call that arrives after a newer one started is
    /// dropped.
    public func load() async {
        guard !Task.isCancelled else { return }
        // A manual load supersedes the tracked refresh, even if its service ignores cancellation.
        countRefreshID += 1
        countRefreshTask?.cancel()
        countRefreshTask = nil
        await fetch()
    }

    private func fetch() async {
        sequence += 1
        let sequence = sequence
        isLoading = true
        let result: Result<[Author], any Error>
        do {
            result = .success(try await service.authorList(libraryID: libraryID))
        } catch {
            result = .failure(error)
        }
        guard sequence == self.sequence else { return }
        isLoading = false
        if Task.isCancelled {
            needsCountRefresh = false
            return
        }
        switch result {
        case .success(let loaded):
            // A live change arrived after this request began: don't undo it with this snapshot,
            // even temporarily or when the subsequent refresh fails.
            if !needsCountRefresh {
                authors = loaded.map(AuthorSummary.init(author:))
                hasLoaded = true
                error = nil
            }
        case .failure(let error):
            if error is CancellationError {
                // The session or its request ended. Don't retry on a later session's client.
                needsCountRefresh = false
            } else {
                self.error = error
            }
        }
        scheduleCountRefresh()
    }

    /// Patches the loaded list with a socket change, as the legacy page did: a new author is
    /// appended, or replaces the one with its ID; an update replaces it in place; a removal drops
    /// it. A payload without a book count keeps the shown one. Scan counts are only invalidations:
    /// reload the server's permission-filtered list, including after any load already in flight.
    /// Author changes during a load invalidate its snapshot; other changes before the first load
    /// and changes in other libraries are ignored.
    public func apply(_ change: LibraryChange) {
        guard change.libraryID == libraryID else { return }
        if case .authorCounts(let update) = change {
            guard !update.authors.isEmpty, hasLoaded || isLoading else { return }
            needsCountRefresh = true
            scheduleCountRefresh()
            return
        }
        guard case .author(let change) = change else { return }
        if isLoading { needsCountRefresh = true }
        guard hasLoaded else { return }
        switch change {
        case .added(let author, _):
            if !replace(author) { authors.append(summary(author)) }
        case .updated(let author, _):
            replace(author)
        case .removed(let id, _):
            authors.removeAll { $0.id == id }
        }
    }

    private func scheduleCountRefresh() {
        guard needsCountRefresh, !isLoading, countRefreshTask == nil else { return }
        countRefreshID += 1
        let id = countRefreshID
        countRefreshTask = Task { [weak self] in
            guard let self, self.countRefreshID == id, !Task.isCancelled else { return }
            if self.needsCountRefresh, !self.isLoading {
                self.needsCountRefresh = false
                await self.fetch()
            }
            guard self.countRefreshID == id else { return }
            self.countRefreshTask = nil
            self.scheduleCountRefresh()
        }
    }

    @discardableResult
    private func replace(_ author: Author) -> Bool {
        guard let index = authors.firstIndex(where: { $0.id == author.id }) else { return false }
        let summary = summary(author)
        authors[index] = AuthorSummary(
            id: summary.id, name: summary.name, bookCount: summary.bookCount ?? authors[index].bookCount,
            hasImage: summary.hasImage, imageUpdatedAt: summary.imageUpdatedAt)
        return true
    }

    /// Author events may also contain unfiltered totals. While reconciling a live change, keep
    /// the last filtered count (or none for an addition) until the server-filtered reload.
    private func summary(_ author: Author) -> AuthorSummary {
        let summary = AuthorSummary(author: author)
        guard isLoading || needsCountRefresh else { return summary }
        return AuthorSummary(
            id: summary.id, name: summary.name, hasImage: summary.hasImage, imageUpdatedAt: summary.imageUpdatedAt)
    }
}
