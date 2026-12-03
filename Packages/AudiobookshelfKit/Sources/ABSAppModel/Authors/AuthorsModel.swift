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
    /// Counts received while the current load is in flight, newer than its snapshot.
    @ObservationIgnored private var pendingCounts: [String: Int] = [:]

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
        switch result {
        case .success(let loaded):
            authors = loaded.map(AuthorSummary.init(author:))
            patchCounts(pendingCounts)
            hasLoaded = true
            error = nil
        case .failure(let error):
            if !(error is CancellationError) { self.error = error }
        }
        pendingCounts.removeAll()
    }

    /// Patches the loaded list with a socket change, as the legacy page did: a new author is
    /// appended, or replaces the one with its ID; an update replaces it in place; a removal drops
    /// it. A payload without a book count keeps the shown one. Count events during a load are
    /// replayed over its response; other changes before the first load are ignored. Changes in
    /// other libraries and updates for authors not in the list are ignored.
    public func apply(_ change: LibraryChange) {
        guard change.libraryID == libraryID else { return }
        if case .authorCounts(let update) = change {
            let counts = Dictionary(uniqueKeysWithValues: update.authors.map { ($0.id, $0.numBooks) })
            if isLoading { pendingCounts.merge(counts) { _, latest in latest } }
            if hasLoaded { patchCounts(counts) }
            return
        }
        guard case .author(let change) = change else { return }
        switch change {
        case .added(let author, _), .updated(let author, _):
            if isLoading, let count = author.numBooks { pendingCounts[author.id] = count }
        case .removed(let id, _):
            pendingCounts.removeValue(forKey: id)
        }
        guard hasLoaded else { return }
        switch change {
        case .added(let author, _):
            if !replace(author) { authors.append(AuthorSummary(author: author)) }
        case .updated(let author, _):
            replace(author)
        case .removed(let id, _):
            authors.removeAll { $0.id == id }
        }
    }

    private func patchCounts(_ counts: [String: Int]) {
        for index in authors.indices {
            let author = authors[index]
            guard let count = counts[author.id] else { continue }
            authors[index] = AuthorSummary(
                id: author.id, name: author.name, bookCount: count, hasImage: author.hasImage,
                imageUpdatedAt: author.imageUpdatedAt)
        }
    }

    @discardableResult
    private func replace(_ author: Author) -> Bool {
        guard let index = authors.firstIndex(where: { $0.id == author.id }) else { return false }
        let summary = AuthorSummary(author: author)
        authors[index] = AuthorSummary(
            id: summary.id, name: summary.name, bookCount: summary.bookCount ?? authors[index].bookCount,
            hasImage: summary.hasImage, imageUpdatedAt: summary.imageUpdatedAt)
        return true
    }
}
