import ABSAPI
import ABSCore
import Foundation
import Testing

@testable import ABSAppModel

let browseAccount = SessionIdentity(
    connectionID: UUID(uuidString: "00000000-0000-0000-0000-0000000000C1") ?? UUID(), userID: "user-1")
let browseLabels = CarPlayLabels(
    continueListening: "Continue", libraries: "Libraries", books: "Books", podcasts: "Podcasts", series: "Series",
    authors: "Authors", latest: "Latest", downloads: "Downloads", more: "More", retry: "Retry",
    libraryLoadFailed: "Library failed", latestLoadFailed: "Latest failed")

/// A store client serving the browse tabs from in-memory libraries. Paged endpoints slice their
/// lists by the request's page and limit, and every request is recorded.
struct FakeCarPlayBrowseService: CarPlayBrowseService {
    let libraryList = Locked<[Library]>([])
    /// Books (or podcasts) by library.
    let books = Locked<[String: [LibraryItem]]>([:])
    let series = Locked<[String: [Series]]>([:])
    let authors = Locked<[String: [Author]]>([:])
    /// Podcast items by ID, for their episodes.
    let podcasts = Locked<[String: LibraryItem]>([:])
    let recent = Locked<[String: [RecentEpisode]]>([:])
    let requests = Locked<[String]>([])
    let failsLibraries = Locked(false)
    let failsBooks = Locked(false)
    /// A books page that fails, when set.
    let failsBooksPage = Locked<Int?>(nil)
    let failsRecentPage = Locked<Int?>(nil)
    /// While set, a books request waits for ``releaseBooks()``.
    let holdsBooks = Locked(false)
    let heldBooks = Locked<[CheckedContinuation<Void, Never>]>([])
    let holdsRecentPage = Locked<Int?>(nil)
    let heldRecent = Locked<[CheckedContinuation<Void, Never>]>([])

    func releaseBooks() {
        let held = heldBooks.value
        heldBooks.value = []
        held.forEach { $0.resume() }
    }

    func releaseRecent() {
        let held = heldRecent.value
        heldRecent.value = []
        held.forEach { $0.resume() }
    }

    private func slice<Element: Sendable>(_ all: [Element], page: Int?, limit: Int?) -> PagedResults<Element> {
        let page = page ?? 0
        let limit = limit ?? 0
        guard limit > 0 else { return PagedResults(results: all, total: all.count, limit: limit, page: page) }
        let start = min(page * limit, all.count)
        let results = Array(all[start..<min(start + limit, all.count)])
        return PagedResults(results: results, total: all.count, limit: limit, page: page)
    }

    func libraries() async throws -> [Library] {
        requests.value.append("libraries")
        if failsLibraries.value { throw TestError.offline }
        return libraryList.value
    }
    func library(id: String) async throws -> LibraryWithFilterData { throw TestError.unexpected }
    func personalizedShelves(libraryID: String) async throws -> [Shelf] { [] }
    func items(libraryID: String, query: LibraryQuery) async throws -> PagedResults<LibraryItem> {
        try await filteredBooksPage(libraryID: libraryID, query: query)
    }
    func item(id: String) async throws -> LibraryItem {
        requests.value.append("item \(id)")
        guard let item = podcasts.value[id] else { throw TestError.unexpected }
        return item
    }
    func seriesPage(libraryID: String, query: LibraryQuery) async throws -> PagedResults<Series> {
        requests.value.append("series \(libraryID) \(query.page ?? 0)")
        return slice(series.value[libraryID] ?? [], page: query.page, limit: query.limit)
    }
    func authorList(libraryID: String) async throws -> [Author] {
        requests.value.append("authors \(libraryID)")
        return authors.value[libraryID] ?? []
    }
    func seriesDetail(id: String) async throws -> SeriesDetailResponse { throw TestError.unexpected }
    func authorDetail(id: String) async throws -> AuthorDetailResponse { throw TestError.unexpected }
    func filteredBooksPage(libraryID: String, query: LibraryQuery) async throws -> PagedResults<LibraryItem> {
        requests.value.append("books \(libraryID) \(query.filter?.queryValue ?? "-") \(query.page ?? 0)")
        if holdsBooks.value { await withCheckedContinuation { heldBooks.value.append($0) } }
        if failsBooks.value || failsBooksPage.value == (query.page ?? 0) { throw TestError.offline }
        var all = books.value[libraryID] ?? []
        if let filter = query.filter, filter.group == "series" {
            all = all.filter { $0.series?.id == filter.value }
        }
        return slice(all, page: query.page, limit: query.limit)
    }
    func recentEpisodes(libraryID: String, page: Int, limit: Int) async throws -> RecentEpisodesPage {
        requests.value.append("recent \(libraryID) \(page)")
        if holdsRecentPage.value == page { await withCheckedContinuation { heldRecent.value.append($0) } }
        if failsRecentPage.value == page { throw TestError.offline }
        let all = recent.value[libraryID] ?? []
        let start = min(page * limit, all.count)
        return RecentEpisodesPage(episodes: Array(all[start..<min(start + limit, all.count)]), limit: limit, page: page)
    }
}

enum BrowseFixtures {
    static func books(_ count: Int, in libraryID: String = "books", seriesID: String? = nil) -> [LibraryItem] {
        (0..<count).map { SeriesAuthorsFixtures.book("\(libraryID)-\($0)", seriesID: seriesID) }
    }

    static func recent(_ id: String, podcast: String = "pod") -> RecentEpisode {
        RecentEpisode(
            episode: PodcastEpisode(id: id, libraryItemId: podcast, title: "Episode \(id)", duration: 600),
            podcast: Podcast(id: "podcast-\(podcast)", metadata: PodcastMetadata(title: "Podcast \(podcast)")),
            libraryId: "pods")
    }

    static func podcast(_ id: String, episodes: [(String, Int)]) -> LibraryItem {
        LibraryItem(
            id: id, libraryId: "pods", mediaType: .podcast,
            media: .podcast(
                Podcast(
                    id: "podcast-\(id)", metadata: PodcastMetadata(title: "Podcast \(id)"),
                    episodes: episodes.map { PodcastEpisode(id: $0.0, title: "Episode \($0.0)", publishedAt: $0.1) })))
    }
}

/// A store serving `identity`'s account through `service`, and its browse model.
@MainActor
func makeBrowse(
    _ service: FakeCarPlayBrowseService, settings: AppSettings, identity: SessionIdentity = browseAccount,
    limits: CarPlayLimits = CarPlayLimits(), pageSize: Int = 10,
    maximumItemCount: Int? = nil, maximumSectionCount: Int? = nil
) async -> (LibraryStore, CarPlayBrowseModel) {
    let store = LibraryStore(settings: settings)
    await store.connect(
        client: service,
        connectionKey: LibraryConnectionKey(connectionID: identity.connectionID, userID: identity.userID))
    let model = CarPlayBrowseModel(
        store: store, identity: identity, service: service, limits: limits, labels: browseLabels,
        pageSize: pageSize, maximumItemCount: maximumItemCount, maximumSectionCount: maximumSectionCount)
    return (store, model)
}

private func ids(_ list: CarPlayList) -> [String] { list.rows.map(\.id) }

@MainActor
@Suite struct CarPlayBrowseModelTests {
    @Test func aLongListPagesWithMoreAndLoadsTheNextPagesItNeeds() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(23)]
            let (_, model) = await makeBrowse(service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5))
            let books = CarPlayDestination.items(libraryID: "books")

            #expect(model.status(books) == .loading)
            await model.load(books)
            #expect(model.status(books) == .loaded)
            let first = model.list(books)
            #expect(ids(first) == ["books-0", "books-1", "books-2", "books-3", "more-4"])
            #expect(first.rows.last?.action == .more(books, offset: 4))
            #expect(service.requests.value.filter { $0.hasPrefix("books") } == ["books books - 0"])

            // Rows 8 to 12 need a second page of 10.
            await model.load(books, offset: 8)
            #expect(ids(model.list(books, offset: 8)) == ["books-8", "books-9", "books-10", "books-11", "more-12"])
            #expect(service.requests.value.filter { $0.hasPrefix("books") } == ["books books - 0", "books books - 1"])

            // The last page has no "More…".
            await model.load(books, offset: 20)
            #expect(ids(model.list(books, offset: 20)) == ["books-20", "books-21", "books-22"])
            #expect(service.requests.value.filter { $0.hasPrefix("books") }.count == 3)
        }
    }

    @Test func everyListOfTheTreeStaysWithinTheDepthLimit() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books"), makeLibrary("pods", mediaType: .podcast)]
            service.books.value = [
                "books": BrowseFixtures.books(2, seriesID: "s1"),
                "pods": [BrowseFixtures.podcast("pod", episodes: [("e1", 1)])],
            ]
            service.series.value = ["books": [Series(id: "s1", name: "Series s1")]]
            service.authors.value = ["books": [Author(id: "a1", name: "Author a1")]]
            service.podcasts.value = ["pod": BrowseFixtures.podcast("pod", episodes: [("e1", 1)])]
            for depth in 1...5 {
                let (_, model) = await makeBrowse(
                    service, settings: settings, limits: CarPlayLimits(maximumDepth: depth))
                // Walk every row that opens a list, as a driver tapping through the tree would.
                var stack: [CarPlayDestination] = [.libraries]
                var deepest = 0
                while let destination = stack.popLast() {
                    await model.load(destination)
                    let list = model.list(destination)
                    deepest = max(deepest, destination.depth)
                    #expect(destination.depth <= depth)
                    for row in list.rows {
                        guard case .open(let next) = row.action else { continue }
                        let opened = try #require(model.open(row))
                        #expect(opened == next && next.depth == destination.depth + 1)
                        stack.append(opened)
                    }
                }
                // Every level down to the fourth list is reachable once the limit allows it.
                #expect(deepest == min(depth, 4))
            }
        }
    }

    @Test func aRowPastTheDepthLimitOpensNothing() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            let (_, model) = await makeBrowse(service, settings: settings, limits: CarPlayLimits(maximumDepth: 3))
            let tooDeep = CarPlayRow(
                id: "s1", text: "Series", action: .open(.seriesBooks(libraryID: "books", seriesID: "s1")))
            #expect(model.open(tooDeep) == nil)
            let allowed = CarPlayRow(id: "series", text: "Series", action: .open(.series(libraryID: "books")))
            #expect(model.open(allowed) == .series(libraryID: "books"))
        }
    }

    @Test func openingALibrarySwitchesCarPlaysLibraryAndTheLatestTabFollowsIt() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [
                makeLibrary("books"), makeLibrary("pods", mediaType: .podcast),
                makeLibrary("talk", mediaType: .podcast),
            ]
            service.recent.value = [
                "pods": [BrowseFixtures.recent("p1")], "talk": [BrowseFixtures.recent("t1", podcast: "show")],
            ]
            let (store, model) = await makeBrowse(service, settings: settings)
            // CarPlay starts in the first library, a book library: Latest shows the first podcasts.
            #expect(store.initialLibraryID == "books")
            #expect(model.latestLibraryID == "pods")

            let libraries = model.list(.libraries)
            let talk = try #require(libraries.rows.first { $0.id == "talk" })
            #expect(model.open(talk) == .library(id: "talk", mediaType: .podcast))
            #expect(store.lastLibraryID == "talk" && store.initialLibraryID == "talk")
            #expect(model.latestLibraryID == "talk")
            let latest = CarPlayDestination.latestEpisodes(libraryID: "talk")
            await model.load(latest)
            #expect(model.list(latest).rows.map(\.action) == [.play(itemID: "show", episodeID: "t1")])
            #expect(model.list(latest).title == "Latest")
        }
    }

    @Test func aLibraryRemovedOnTheServerEmptiesItsListsOnRefresh() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books"), makeLibrary("old")]
            service.books.value = ["books": BrowseFixtures.books(2), "old": BrowseFixtures.books(2, in: "old")]
            let (_, model) = await makeBrowse(service, settings: settings)
            let old = CarPlayDestination.items(libraryID: "old")
            await model.load(old)
            #expect(ids(model.list(old)) == ["old-0", "old-1"])

            service.libraryList.value = [makeLibrary("books")]
            await model.refresh(.libraries)
            #expect(ids(model.list(.libraries)) == ["books"])
            #expect(model.list(old).rows.isEmpty)
            #expect(model.list(.library(id: "old", mediaType: .book)).rows.isEmpty)

            // Back on the server, the library's list loads afresh rather than from its old model.
            service.libraryList.value = [makeLibrary("books"), makeLibrary("old")]
            service.books.value["old"] = BrowseFixtures.books(1, in: "old")
            await model.refresh(.libraries)
            #expect(model.status(old) == .loading)
            await model.load(old)
            #expect(ids(model.list(old)) == ["old-0"])
        }
    }

    @Test func refreshReloadsAListFromItsFirstPageAndKeepsItsPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(30)]
            let (_, model) = await makeBrowse(service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5))
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books, offset: 12)
            service.books.value["books"] = Array(BrowseFixtures.books(30).dropFirst())
            await model.refresh(books, offset: 12)
            #expect(ids(model.list(books, offset: 12)) == ["books-13", "books-14", "books-15", "books-16", "more-16"])
        }
    }

    @Test func aFailedFirstLoadIsRetriedByRefresh() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.failsLibraries.value = true
            let (store, model) = await makeBrowse(service, settings: settings)
            #expect(model.status(.libraries) == .failed)
            service.failsLibraries.value = false
            service.libraryList.value = [makeLibrary("books")]
            await model.refresh(.libraries)
            #expect(store.hasLoaded && model.status(.libraries) == .loaded)
            #expect(ids(model.list(.libraries)) == ["books"])
        }
    }

    @Test func aListShowsNoMoreRowUntilItsFirstPageLoads() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(3)]
            let (_, model) = await makeBrowse(service, settings: settings)
            let books = CarPlayDestination.items(libraryID: "books")

            // The first request is pending: the list is empty, for the loading message.
            service.holdsBooks.value = true
            let load = Task { await model.load(books) }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            #expect(model.status(books) == .loading)
            #expect(model.list(books).rows.isEmpty)

            // It failed: still empty, for the failure message.
            service.holdsBooks.value = false
            service.failsBooks.value = true
            service.releaseBooks()
            await load.value
            #expect(model.status(books) == .failed)
            #expect(model.list(books).rows.isEmpty)

            service.failsBooks.value = false
            await model.refresh(books)
            #expect(model.list(books).rows.count == 3)
        }
    }

    @Test func latestPagesWhoseEpisodesAllDropStillOfferMore() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            // Full pages of episodes with no podcast item, which don't map, then valid ones.
            let unmapped = (0..<2000).map { BrowseFixtures.recent("x\($0)", podcast: "") }
            service.recent.value = ["pods": unmapped + [BrowseFixtures.recent("e1")]]
            let (_, model) = await makeBrowse(service, settings: settings)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            await model.load(latest)
            #expect(model.status(latest) == .loaded)
            let rows = model.list(latest).rows
            #expect(rows.count == 1)
            #expect(rows.allSatisfy { if case .more = $0.action { true } else { false } })
        }
    }

    @Test(arguments: [1, 2, 5])
    func moreContinuesPastUnmappedLatestPagesWithoutLooping(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = [
                "pods": (0..<40).map { BrowseFixtures.recent("bad-\($0)", podcast: "") }
                    + [BrowseFixtures.recent("valid")]
            ]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 1,
                maximumItemCount: limit)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            await model.load(latest)
            var taps = 0
            while !model.list(latest).rows.contains(where: { $0.action == .play(itemID: "pod", episodeID: "valid") })
                && taps < 10
            {
                let more = try #require(
                    model.navigationMore(latest, offset: 0)
                        ?? model.list(latest).rows.first { if case .more = $0.action { true } else { false } })
                let before = service.requests.value.filter { $0.hasPrefix("recent") }.count
                #expect(await model.advance(more, in: latest, offset: 0) == 0)
                let count = service.requests.value.filter { $0.hasPrefix("recent") }.count - before
                #expect(count > 0 && count <= CarPlayBrowseModel.maximumPagesPerLoad + 3)
                taps += 1
            }
            #expect(taps > 0 && taps < 10)
            #expect(model.list(latest).rows.contains { $0.action == .play(itemID: "pod", episodeID: "valid") })
        }
    }

    @Test(arguments: [1, 2, 5])
    func moreCompletesABoundedRefreshWithoutMovingBehindTheDisplayedPage(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(50)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 1,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            let offset = 24
            for _ in 0..<3 { await model.load(books, offset: offset) }
            #expect(model.list(books, offset: offset).rows.first?.id == "books-24")
            service.books.value["books"] = BrowseFixtures.books(40)
            await model.refresh(books, offset: offset)
            var taps = 0
            while model.list(books, offset: offset).rows.first?.id != "books-24" && taps < 5 {
                let more = try #require(
                    model.navigationMore(books, offset: offset)
                        ?? model.list(books, offset: offset).rows.first {
                            if case .more = $0.action { true } else { false }
                        })
                let before = service.requests.value.filter { $0.hasPrefix("books") }.count
                #expect(await model.advance(more, in: books, offset: offset) == offset)
                let count = service.requests.value.filter { $0.hasPrefix("books") }.count - before
                #expect(count > 0 && count <= CarPlayBrowseModel.maximumPagesPerLoad)
                taps += 1
            }
            #expect(taps > 0 && taps < 5)
            #expect(model.list(books, offset: offset).rows.first?.id == "books-24")
        }
    }

    @Test func latestFailureAfterAnUnmappedPageCanBeRetried() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = [
                "pods": (0..<3).map { BrowseFixtures.recent("x\($0)", podcast: "") }
                    + [BrowseFixtures.recent("valid")]
            ]
            service.failsRecentPage.value = 1
            let (_, model) = await makeBrowse(service, settings: settings, pageSize: 3)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            await model.load(latest)
            #expect(model.status(latest) == .loaded)
            let retry = try #require(model.list(latest).rows.last)
            #expect(retry.text == "Retry")
            service.failsRecentPage.value = nil
            await model.retry(retry, in: latest, offset: 0)
            #expect(model.list(latest).rows.first?.action == .play(itemID: "pod", episodeID: "valid"))
        }
    }

    @Test func failureOfAnAutomaticPageAfterTheLoadBoundIsVisible() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = [
                "pods": (0..<9).map { BrowseFixtures.recent("e\($0)") }
                    + [BrowseFixtures.recent("unmapped", podcast: ""), BrowseFixtures.recent("valid")]
            ]
            service.failsRecentPage.value = 10
            let (_, model) = await makeBrowse(service, settings: settings, pageSize: 1)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            await model.load(latest)
            for _ in 0..<1000 {
                if model.list(latest).rows.last?.text == "Retry" { break }
                await Task.yield()
            }
            let retry = try #require(model.list(latest).rows.last)
            #expect(retry.text == "Retry")
            service.failsRecentPage.value = nil
            await model.retry(retry, in: latest, offset: 0)
            #expect(model.list(latest).rows.contains { $0.action == .play(itemID: "pod", episodeID: "valid") })
        }
    }

    @Test func refreshingALatestListThatKeptNoEpisodesStartsOverFromTheFirstPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            let unmapped = (0..<2000).map { BrowseFixtures.recent("x\($0)", podcast: "") }
            service.recent.value = ["pods": unmapped]
            let (_, model) = await makeBrowse(service, settings: settings)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            await model.load(latest)
            #expect(model.status(latest) == .loaded)

            // A new episode lands at the start: the refresh reads the first page again.
            service.recent.value = ["pods": [BrowseFixtures.recent("new")] + unmapped]
            await model.refresh(latest)
            #expect(model.list(latest).rows.first?.action == .play(itemID: "pod", episodeID: "new"))
        }
    }

    @Test func aFailedRefreshKeepsTheRowsWithoutLoadingOn() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(40)]
            let (_, model) = await makeBrowse(service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5))
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let shown = model.list(books, offset: 8)

            // The refresh's first page fails while the page from 12 needs more rows.
            service.failsBooksPage.value = 0
            let before = service.requests.value.count
            await model.refresh(books, offset: 12)
            #expect(Array(service.requests.value[before...]) == ["books books - 0"])
            #expect(model.status(books) == .loaded)
            let failed = model.list(books, offset: 8)
            #expect(Array(failed.rows.dropLast()) == Array(shown.rows.dropLast()))
            #expect(failed.rows.last?.text == "Retry")
        }
    }

    @Test func failedFirstPageRefreshCannotAppendAndRetryRestartsTheSnapshot() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let oldMore = try #require(model.list(books).rows.last)
            service.books.value["books"] = Array(BrowseFixtures.books(10).dropFirst())
            service.failsBooksPage.value = 0
            await model.refresh(books)
            let failed = model.list(books)
            #expect(failed.rows.first?.id == "books-0")
            let retry = try #require(failed.rows.last)
            #expect(retry.text == "Retry")
            let before = service.requests.value.count
            await model.load(books, offset: 2)
            #expect(await model.advance(oldMore, in: books, offset: 0) == nil)
            #expect(service.requests.value.count == before)
            await model.retry(retry, in: books, offset: 0)
            let repeated = try #require(model.list(books).rows.last)
            #expect(repeated.text == "Retry" && repeated != retry)
            service.failsBooksPage.value = nil
            await model.retry(repeated, in: books, offset: 0)
            #expect(model.list(books).rows.first?.id == "books-1")
            #expect(
                service.requests.value.filter { $0.hasPrefix("books") } == [
                    "books books - 0", "books books - 0", "books books - 0", "books books - 0",
                ])
        }
    }

    @Test func refreshCanFailOnALaterPageAndRetryThatPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books, offset: 2)
            service.failsBooksPage.value = 1
            await model.refresh(books, offset: 2)
            let retry = try #require(model.list(books, offset: 2).rows.last)
            #expect(retry.text == "Retry")
            #expect(model.list(books, offset: 2).rows.first?.id == "books-2")
            service.failsBooksPage.value = nil
            await model.retry(retry, in: books, offset: 2)
            #expect(model.list(books, offset: 2).rows.last?.action == .more(books, offset: 3))
        }
    }

    @Test func failedRefreshOfAFullFinalPageKeepsAllRowsAndUsesBarRetry() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(2)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 2)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            service.failsBooksPage.value = 0
            await model.refresh(books)
            #expect(ids(model.list(books)) == ["books-0", "books-1"])
            let retry = try #require(model.navigationRetry(books, offset: 0))
            service.failsBooksPage.value = nil
            await model.retry(retry, in: books, offset: 0)
            #expect(model.navigationRetry(books, offset: 0) == nil)
            #expect(ids(model.list(books)) == ["books-0", "books-1"])
        }
    }

    @Test(arguments: [1, 2], [false, true])
    func retryingFailedRefreshCorrectsOnlyAnEmptiedPage(limit: Int, shrink: Bool) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (store, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            let offset = 4
            await model.load(books, offset: offset)
            service.failsBooksPage.value = 0
            await model.refresh(books, offset: offset)
            let retry = try #require(
                limit == 1 ? model.navigationRetry(books, offset: offset) : model.list(books, offset: offset).rows.last)
            #expect(retry.text == "Retry")
            let repeated = try #require(await model.retry(retry, in: books, offset: offset))
            #expect(model.offset(afterRetry: repeated, in: books, from: offset) == offset)
            let again = try #require(
                limit == 1 ? model.navigationRetry(books, offset: offset) : model.list(books, offset: offset).rows.last)
            service.failsBooksPage.value = nil
            if shrink { service.books.value["books"] = BrowseFixtures.books(2) }
            let result = try #require(await model.retry(again, in: books, offset: offset))
            #expect(model.offset(afterRetry: result, in: books, from: offset) == (shrink ? 0 : offset))
            #expect(model.offset(afterRetry: result, in: books, from: offset + 1) == nil)
            #expect(model.offset(afterRetry: repeated, in: books, from: offset) == nil)
            let other = CarPlayBrowseModel(
                store: store, identity: browseAccount, service: service, labels: browseLabels)
            #expect(other.offset(afterRetry: result, in: books, from: offset) == nil)
            if shrink { #expect(model.list(books).rows.first?.id == "books-0") }
            await model.refresh(books, offset: 0)
            #expect(model.offset(afterRetry: result, in: books, from: offset) == nil)
            store.clear()
            #expect(model.offset(afterRetry: result, in: books, from: offset) == nil)
        }
    }

    @Test(arguments: [1, 2])
    func retryCompletionFromAnOldSessionCannotCorrectThePage(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(8)]
            let (store, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books, offset: 4)
            service.failsBooksPage.value = 0
            await model.refresh(books, offset: 4)
            let retry = try #require(
                limit == 1 ? model.navigationRetry(books, offset: 4) : model.list(books, offset: 4).rows.last)
            service.failsBooksPage.value = nil
            service.holdsBooks.value = true
            let task = Task { await model.retry(retry, in: books, offset: 4) }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            store.clear()
            let key = LibraryConnectionKey(connectionID: browseAccount.connectionID, userID: browseAccount.userID)
            await store.connect(client: service, connectionKey: key)
            service.holdsBooks.value = false
            service.releaseBooks()
            #expect(await task.value == nil)
        }
    }

    @Test(arguments: [1, 2, 5], [false, true])
    func laterRefreshPageRetryCorrectsAnOffsetPastTheNewEnd(limit: Int, latest: Bool) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books"), makeLibrary("pods", mediaType: .podcast)]
            service.books.value = ["books": BrowseFixtures.books(10)]
            service.recent.value = ["pods": (0..<10).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let destination: CarPlayDestination =
                latest ? .latestEpisodes(libraryID: "pods") : .items(libraryID: "books")
            let offset = 6
            await model.load(destination, offset: offset)
            service.books.value["books"] = BrowseFixtures.books(3)
            service.recent.value["pods"] = (0..<3).map { BrowseFixtures.recent("\($0)") }
            if latest { service.failsRecentPage.value = 1 } else { service.failsBooksPage.value = 1 }
            await model.refresh(destination, offset: offset)
            #expect(model.offset(of: destination, afterRefreshFrom: offset) == offset)
            let retry = try #require(
                model.navigationRetry(destination, offset: offset) ?? model.list(destination, offset: offset).rows.last)
            #expect(retry.text == "Retry")
            let failed = try #require(await model.retry(retry, in: destination, offset: offset))
            #expect(model.offset(afterRetry: failed, in: destination, from: offset) == offset)
            let again = try #require(
                model.navigationRetry(destination, offset: offset) ?? model.list(destination, offset: offset).rows.last)
            service.failsRecentPage.value = nil
            service.failsBooksPage.value = nil
            let result = try #require(await model.retry(again, in: destination, offset: offset))
            #expect(model.offset(afterRetry: result, in: destination, from: offset) == 0)
            #expect(!model.list(destination).rows.isEmpty)
        }
    }

    @Test func retryWaitsForAutomaticPageAtTheLoadBoundBeforeCorrecting() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = ["pods": (0..<25).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            let offset = 20
            for _ in 0..<3 { await model.load(latest, offset: offset) }
            service.recent.value["pods"] =
                (0..<11).map { BrowseFixtures.recent("\($0)") }
                + [BrowseFixtures.recent("bad-1", podcast: ""), BrowseFixtures.recent("bad-2", podcast: "")]
            service.failsRecentPage.value = 2
            await model.refresh(latest, offset: offset)
            let retry = try #require(model.list(latest, offset: offset).rows.last)
            #expect(retry.text == "Retry")
            service.failsRecentPage.value = nil
            service.holdsRecentPage.value = 12
            let completed = Locked(false)
            let task = Task {
                let result = await model.retry(retry, in: latest, offset: offset)
                completed.value = true
                return result
            }
            while service.heldRecent.value.isEmpty { await Task.yield() }
            #expect(!completed.value)
            #expect(model.offset(of: latest, afterRefreshFrom: offset) == offset)
            service.holdsRecentPage.value = nil
            service.releaseRecent()
            let result = try #require(await task.value)
            #expect(model.offset(afterRetry: result, in: latest, from: offset) == 0)
        }
    }

    @Test(arguments: [1, 2, 5])
    func moreDuringRefreshRetryCannotPreventEmptyPageCorrection(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(12)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            let offset = 4
            await model.load(books, offset: offset)
            service.failsBooksPage.value = 0
            await model.refresh(books, offset: offset)
            let retry = try #require(
                model.navigationRetry(books, offset: offset) ?? model.list(books, offset: offset).rows.last)
            service.failsBooksPage.value = nil
            service.books.value["books"] = BrowseFixtures.books(2)
            service.holdsBooks.value = true
            var displayedOffset = offset
            let recovery = Task {
                if let result = await model.retry(retry, in: books, offset: offset), displayedOffset == offset,
                    let corrected = model.offset(afterRetry: result, in: books, from: offset)
                {
                    displayedOffset = corrected
                }
            }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            #expect(model.offset(of: books, afterRefreshFrom: offset) == offset)
            let more = try #require(
                model.navigationMore(books, offset: offset)
                    ?? model.list(books, offset: offset).rows.first {
                        if case .more = $0.action { true } else { false }
                    })
            let navigation = Task {
                if let next = await model.advance(more, in: books, offset: offset), displayedOffset == offset {
                    displayedOffset = next
                }
            }
            for _ in 0..<20 { await Task.yield() }
            #expect(displayedOffset == offset)
            service.holdsBooks.value = false
            service.releaseBooks()
            await recovery.value
            await navigation.value
            #expect(displayedOffset == 0)
            #expect(model.list(books, offset: displayedOffset).rows.first?.id == "books-0")
        }
    }

    @Test(arguments: [1, 2, 5])
    func moreDuringLaterPageRetryDoesNotMoveBackwardOrLoseCorrection(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            let offset = 6
            await model.load(books, offset: offset)
            service.books.value["books"] = BrowseFixtures.books(3)
            service.failsBooksPage.value = 1
            await model.refresh(books, offset: offset)
            let retry = try #require(
                model.navigationRetry(books, offset: offset) ?? model.list(books, offset: offset).rows.last)
            service.failsBooksPage.value = nil
            service.holdsBooks.value = true
            var displayedOffset = offset
            let recovery = Task {
                if let result = await model.retry(retry, in: books, offset: offset), displayedOffset == offset,
                    let corrected = model.offset(afterRetry: result, in: books, from: offset)
                {
                    displayedOffset = corrected
                }
            }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            #expect(model.offset(of: books, afterRefreshFrom: offset) == offset)
            let more = try #require(
                model.navigationMore(books, offset: offset)
                    ?? model.list(books, offset: offset).rows.first {
                        if case .more = $0.action { true } else { false }
                    })
            let navigation = Task {
                if let next = await model.advance(more, in: books, offset: offset), displayedOffset == offset {
                    displayedOffset = next
                }
            }
            for _ in 0..<20 { await Task.yield() }
            #expect(displayedOffset == offset)
            service.holdsBooks.value = false
            service.releaseBooks()
            await recovery.value
            await navigation.value
            #expect(displayedOffset == 0)
            #expect(model.list(books).rows.first?.id == "books-0")
        }
    }

    @Test(arguments: [1, 2], [0, 1])
    func cancelledRetryDoesNotRequestFurtherPages(limit: Int, failedPage: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(30)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: limit)
            let books = CarPlayDestination.items(libraryID: "books")
            let offset = 10
            await model.load(books, offset: offset)
            service.failsBooksPage.value = failedPage
            await model.refresh(books, offset: offset)
            let retry = try #require(
                model.navigationRetry(books, offset: offset) ?? model.list(books, offset: offset).rows.last)
            service.failsBooksPage.value = nil
            service.holdsBooks.value = true
            let task = Task { await model.retry(retry, in: books, offset: offset) }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            let requestsAtCancellation = service.requests.value.filter { $0.hasPrefix("books") }
            task.cancel()
            service.holdsBooks.value = false
            service.releaseBooks()
            #expect(await task.value == nil)
            #expect(service.requests.value.filter { $0.hasPrefix("books") } == requestsAtCancellation)
        }
    }

    @Test(arguments: [0, 1])
    func cancelledRetryDoesNotStartAutomaticEmptyPages(failedPage: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = ["pods": (0..<25).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            let offset = 8
            await model.load(latest, offset: offset)
            service.failsRecentPage.value = failedPage
            await model.refresh(latest, offset: offset)
            let retry = try #require(
                model.navigationRetry(latest, offset: offset) ?? model.list(latest, offset: offset).rows.last)
            service.failsRecentPage.value = nil
            service.recent.value["pods"]?[failedPage] = BrowseFixtures.recent("bad", podcast: "")
            service.holdsRecentPage.value = failedPage
            let task = Task { await model.retry(retry, in: latest, offset: offset) }
            while service.heldRecent.value.isEmpty { await Task.yield() }
            let requestsAtCancellation = service.requests.value.filter { $0.hasPrefix("recent") }
            task.cancel()
            service.holdsRecentPage.value = nil
            service.releaseRecent()
            #expect(await task.value == nil)
            #expect(service.requests.value.filter { $0.hasPrefix("recent") } == requestsAtCancellation)
        }
    }

    @Test func cancellingRetryDoesNotCancelAnotherLoadSharingItsPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.recent.value = ["pods": (0..<15).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1)
            let latest = CarPlayDestination.latestEpisodes(libraryID: "pods")
            let offset = 4
            await model.load(latest, offset: offset)
            service.failsRecentPage.value = 1
            await model.refresh(latest, offset: offset)
            let retry = try #require(model.list(latest, offset: offset).rows.last)
            service.failsRecentPage.value = nil
            service.recent.value["pods"]?[1] = BrowseFixtures.recent("bad", podcast: "")
            service.holdsRecentPage.value = 1
            let recovery = Task { await model.retry(retry, in: latest, offset: offset) }
            while service.heldRecent.value.isEmpty { await Task.yield() }
            let other = Task { await model.load(latest, offset: offset) }
            for _ in 0..<20 { await Task.yield() }
            recovery.cancel()
            service.holdsRecentPage.value = nil
            service.releaseRecent()
            #expect(await recovery.value == nil)
            await other.value
            #expect(model.list(latest, offset: offset).rows.first?.action == .play(itemID: "pod", episodeID: "5"))
        }
    }

    @Test(arguments: [false, true])
    func laterPageFailureRetriesInPlaceWithoutSkippingItems(latest: Bool) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [
                makeLibrary("books"), makeLibrary("pods", mediaType: .podcast),
            ]
            service.books.value = ["books": BrowseFixtures.books(8)]
            service.recent.value = ["pods": (0..<8).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let destination: CarPlayDestination =
                latest ? .latestEpisodes(libraryID: "pods") : .items(libraryID: "books")
            await model.load(destination)
            if latest { service.failsRecentPage.value = 1 } else { service.failsBooksPage.value = 1 }
            await model.load(destination, offset: 2)

            let failed = model.list(destination, offset: 2)
            let retry = try #require(failed.rows.last)
            #expect(failed.rows.count == 2)
            #expect(retry.text == "Retry")
            #expect(retry.detail == (latest ? "Latest failed" : "Library failed"))
            #expect(model.status(destination) == .loaded)
            #expect(
                failed.rows.first?.action
                    == (latest ? .play(itemID: "pod", episodeID: "2") : .play(itemID: "books-2", episodeID: nil)))

            await model.retry(retry, in: destination, offset: 2)
            let repeated = try #require(model.list(destination, offset: 2).rows.last)
            #expect(repeated.text == "Retry" && repeated != retry)
            let requestCount = service.requests.value.count
            await model.retry(retry, in: destination, offset: 2)
            #expect(service.requests.value.count == requestCount)

            service.failsRecentPage.value = nil
            service.failsBooksPage.value = nil
            await model.retry(repeated, in: destination, offset: 2)
            #expect(model.list(destination, offset: 2).rows.last?.action == .more(destination, offset: 3))

            var offset: Int? = 0
            var actions: [CarPlayRow.Action] = []
            while let current = offset {
                await model.load(destination, offset: current)
                let page = model.list(destination, offset: current)
                #expect(page.rows.count <= 2)
                offset = nil
                for row in page.rows {
                    if case .more(_, let next) = row.action { offset = next } else { actions.append(row.action) }
                }
            }
            let expected: [CarPlayRow.Action] = (0..<8).map {
                latest ? .play(itemID: "pod", episodeID: "\($0)") : .play(itemID: "books-\($0)", episodeID: nil)
            }
            #expect(actions == expected)
            let prefix = latest ? "recent pods " : "books books - "
            let pages = service.requests.value.filter { $0.hasPrefix(prefix) }
            #expect(Array(pages.prefix(4)) == [prefix + "0", prefix + "1", prefix + "1", prefix + "1"])
        }
    }

    @Test func retryLoadsFailedPageEvenWhenEarlierRowsFillTheVisiblePage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            service.failsBooksPage.value = 1
            await model.load(books, offset: 2)
            let retry = try #require(model.list(books).rows.last)
            service.failsBooksPage.value = nil
            await model.retry(retry, in: books, offset: 0)
            #expect(model.list(books).rows.last?.action == .more(books, offset: 1))
            #expect(
                service.requests.value.filter { $0.hasPrefix("books") } == [
                    "books books - 0", "books books - 1", "books books - 1",
                ])
        }
    }

    @Test(arguments: [0, 1], [false, true])
    func tinyRuntimeLimitUsesNavigationRetry(limit: Int, latest: Bool) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books"), makeLibrary("pods", mediaType: .podcast)]
            service.books.value = ["books": BrowseFixtures.books(3)]
            service.recent.value = ["pods": (0..<3).map { BrowseFixtures.recent("\($0)") }]
            if latest { service.failsRecentPage.value = 1 } else { service.failsBooksPage.value = 1 }
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1,
                maximumItemCount: limit)
            let destination: CarPlayDestination =
                latest ? .latestEpisodes(libraryID: "pods") : .items(libraryID: "books")

            #expect(model.list(.libraries).rows.count <= limit)
            #expect(model.list(.library(id: "books", mediaType: .book)).rows.count <= limit)
            await model.load(destination)
            let failed = model.list(destination)
            #expect(failed.rows.count == limit)
            if limit == 1 {
                #expect(
                    failed.rows.first?.action
                        == (latest ? .play(itemID: "pod", episodeID: "0") : .play(itemID: "books-0", episodeID: nil)))
            }
            let retry = try #require(model.navigationRetry(destination, offset: 0))
            #expect(retry.text == "Retry")
            #expect(!failed.rows.contains { if case .retry = $0.action { true } else { false } })
            let requests = service.requests.value.count
            await model.retry(retry, in: destination, offset: 1)
            #expect(service.requests.value.count == requests)

            await model.retry(retry, in: destination, offset: 0)
            let repeated = try #require(model.navigationRetry(destination, offset: 0))
            #expect(repeated != retry)
            let afterFailure = service.requests.value.count
            await model.retry(retry, in: destination, offset: 0)
            #expect(service.requests.value.count == afterFailure)
            #expect(model.list(destination) == failed)

            service.failsBooksPage.value = nil
            service.failsRecentPage.value = nil
            await model.retry(repeated, in: destination, offset: 0)
            #expect(model.navigationRetry(destination, offset: 0) == nil)
            #expect(model.list(destination).rows.count <= limit)
            if limit == 1 {
                #expect(
                    model.list(destination, offset: 1).rows.first?.action
                        == (latest ? .play(itemID: "pod", episodeID: "1") : .play(itemID: "books-1", episodeID: nil)))
            }
            let prefix = latest ? "recent pods " : "books books - "
            #expect(
                service.requests.value.filter { $0.hasPrefix(prefix) } == [
                    prefix + "0", prefix + "1", prefix + "1", prefix + "1",
                ])
        }
    }

    @Test func oneRowNavigationReachesEveryLibraryCategoryAndBook() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [
                makeLibrary("books"), makeLibrary("other"), makeLibrary("third"),
                makeLibrary("pods", mediaType: .podcast),
            ]
            service.books.value = ["books": BrowseFixtures.books(7)]
            service.recent.value = ["pods": (0..<4).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 2,
                maximumItemCount: 1)

            @MainActor func walk(_ destination: CarPlayDestination) async throws -> [String] {
                var result: [String] = []
                var offset = 0
                await model.load(destination)
                for _ in 0..<20 {
                    let list = model.list(destination, offset: offset)
                    #expect(list.rows.count <= 1)
                    result.append(contentsOf: list.rows.map(\.text))
                    guard let button = model.navigationMore(destination, offset: offset) else { return result }
                    let next = try #require(await model.advance(button, in: destination, offset: offset))
                    #expect(next > offset)
                    #expect(await model.advance(button, in: destination, offset: next) == nil)
                    offset = next
                }
                Issue.record("One-row paging did not terminate")
                return result
            }

            let libraries = try await walk(.libraries)
            let categories = try await walk(.library(id: "books", mediaType: .book))
            let items = try await walk(.items(libraryID: "books"))
            let latest = try await walk(.latestEpisodes(libraryID: "pods"))
            #expect(libraries == ["books", "other", "third", "pods"])
            #expect(categories == ["Books", "Series", "Authors"])
            #expect(items == (0..<7).map { "Title books-\($0)" })
            #expect(latest == (0..<4).map { "Episode \($0)" })
        }
    }

    @Test(arguments: [2, 3, 5])
    func runtimeLimitOverridesPageBuilderWithoutSkippingRows(limit: Int) async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [
                makeLibrary("books"), makeLibrary("other"), makeLibrary("third"),
                makeLibrary("pods", mediaType: .podcast),
            ]
            service.books.value = ["books": BrowseFixtures.books(9)]
            service.recent.value = ["pods": (0..<7).map { BrowseFixtures.recent("\($0)") }]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 12, maximumSectionCount: 5),
                pageSize: 3, maximumItemCount: limit, maximumSectionCount: 1)

            @MainActor func walk(_ destination: CarPlayDestination) async throws -> [String] {
                var result: [String] = []
                var offset = 0
                await model.load(destination)
                for _ in 0..<20 {
                    let list = model.list(destination, offset: offset)
                    #expect(list.rows.count <= limit && list.sections.count <= 1)
                    result.append(
                        contentsOf: list.rows.filter { if case .more = $0.action { false } else { true } }.map(\.text))
                    guard let more = list.rows.first(where: { if case .more = $0.action { true } else { false } })
                    else {
                        return result
                    }
                    let next = try #require(await model.advance(more, in: destination, offset: offset))
                    #expect(next > offset)
                    offset = next
                }
                Issue.record("Runtime-limited paging did not terminate")
                return result
            }

            let libraries = try await walk(.libraries)
            let categories = try await walk(.library(id: "books", mediaType: .book))
            let items = try await walk(.items(libraryID: "books"))
            let latest = try await walk(.latestEpisodes(libraryID: "pods"))
            #expect(libraries == ["books", "other", "third", "pods"])
            #expect(categories == ["Books", "Series", "Authors"])
            #expect(items == (0..<9).map { "Title books-\($0)" })
            #expect(latest == (0..<7).map { "Episode \($0)" })
        }
    }

    @Test func runtimeOverrideBoundsFailureAndZeroSections() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(8)]
            let books = CarPlayDestination.items(libraryID: "books")
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 12, maximumSectionCount: 5),
                pageSize: 2, maximumItemCount: 2, maximumSectionCount: 1)
            await model.load(books)
            service.failsBooksPage.value = 1
            await model.load(books, offset: 1)
            #expect(model.list(books).rows.count == 2)
            let retry = try #require(model.list(books).rows.last)
            #expect(retry.text == "Retry")
            service.failsBooksPage.value = nil
            await model.retry(retry, in: books, offset: 0)
            #expect(model.list(books).rows.last?.action == .more(books, offset: 1))

            service.failsBooksPage.value = 1
            let (_, noSections) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 12, maximumSectionCount: 5),
                pageSize: 2, maximumItemCount: 5, maximumSectionCount: 0)
            await noSections.load(books)
            #expect(noSections.list(.libraries).sections.isEmpty && noSections.list(books).sections.isEmpty)
            #expect(noSections.navigationRetry(books, offset: 0)?.text == "Retry")
        }
    }

    @Test func oneRowMoreAndRetryCoexistAndOldControlsDontApplyAtAnotherLimit() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(8)]
            let (_, one) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 3,
                maximumItemCount: 1)
            let books = CarPlayDestination.items(libraryID: "books")
            await one.load(books)
            service.failsBooksPage.value = 2
            await one.load(books, offset: 5)
            let retry = try #require(one.navigationRetry(books, offset: 0))
            let more = try #require(one.navigationMore(books, offset: 0))
            #expect(one.list(books).rows.first?.id == "books-0")
            #expect(await one.advance(more, in: books, offset: 0) == 1)
            #expect(one.list(books, offset: 1).rows.first?.id == "books-1")
            #expect(await one.advance(more, in: books, offset: 1) == nil)
            await one.retry(retry, in: books, offset: 1)
            #expect(one.navigationRetry(books, offset: 1) != nil)

            service.failsBooksPage.value = nil
            let (_, larger) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 3,
                maximumItemCount: 5)
            await larger.load(books)
            #expect(larger.navigationMore(books, offset: 0) == nil)
            #expect(await larger.advance(more, in: books, offset: 0) == nil)
        }
    }

    @Test func tappingMoreDuringRefreshWaitsAndLoadsTheRequestedPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(15)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 5)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let more = try #require(model.list(books).rows.last)
            service.holdsBooks.value = true
            let refresh = Task { await model.refresh(books) }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            let completed = Locked(false)
            let advance = Task {
                let offset = await model.advance(more, in: books, offset: 0)
                completed.value = true
                return offset
            }
            for _ in 0..<20 { await Task.yield() }
            #expect(!completed.value)
            #expect(service.requests.value.filter { $0.hasPrefix("books") } == ["books books - 0", "books books - 0"])
            service.holdsBooks.value = false
            service.releaseBooks()
            await refresh.value
            #expect(await advance.value == 4)
            #expect(model.list(books, offset: 4).rows.first?.id == "books-4")
            #expect(
                service.requests.value.filter { $0.hasPrefix("books") } == [
                    "books books - 0", "books books - 0", "books books - 1",
                ])
        }
    }

    @Test func aFailedRefreshCancelsWaitingNavigationAndOffersRefreshRetry() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(15)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 5)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let more = try #require(model.list(books).rows.last)
            service.holdsBooks.value = true
            let refresh = Task { await model.refresh(books) }
            while service.heldBooks.value.isEmpty { await Task.yield() }
            let advance = Task { await model.advance(more, in: books, offset: 0) }
            for _ in 0..<20 { await Task.yield() }
            service.failsBooksPage.value = 0
            service.holdsBooks.value = false
            service.releaseBooks()
            await refresh.value
            #expect(await advance.value == nil)
            #expect(model.list(books).rows.first?.id == "books-0")
            #expect(model.list(books).rows.last?.text == "Retry")
            #expect(service.requests.value.filter { $0.hasPrefix("books") } == ["books books - 0", "books books - 0"])
        }
    }

    @Test func refreshBeginningDuringForwardLoadIsAwaitedBeforeMoving() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(15)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5), pageSize: 5)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let more = try #require(model.list(books).rows.last)
            service.holdsBooks.value = true
            let advance = Task { await model.advance(more, in: books, offset: 0) }
            while service.heldBooks.value.count < 1 { await Task.yield() }
            let refresh = Task { await model.refresh(books) }
            while service.heldBooks.value.count < 2 { await Task.yield() }
            service.holdsBooks.value = false
            service.releaseBooks()
            await refresh.value
            #expect(await advance.value == 4)
            #expect(model.list(books, offset: 4).rows.first?.id == "books-4")
            #expect(
                service.requests.value.filter { $0.hasPrefix("books") } == [
                    "books books - 0", "books books - 1", "books books - 0", "books books - 1",
                ])
        }
    }

    @Test func zeroSectionLimitAndStaleNavigationRetryAreSafe() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(4)]
            service.failsBooksPage.value = 1
            let (store, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1,
                maximumSectionCount: 0)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            #expect(model.list(.libraries).sections.isEmpty && model.list(books).sections.isEmpty)
            let stale = try #require(model.navigationRetry(books, offset: 0))
            service.failsBooksPage.value = nil
            await model.refresh(books)
            let count = service.requests.value.count
            await model.retry(stale, in: books, offset: 0)
            #expect(service.requests.value.count == count)

            service.failsBooksPage.value = 2
            await model.load(books, offset: 1)
            let retry = try #require(model.navigationRetry(books, offset: 1))
            store.clear()
            await model.retry(retry, in: books, offset: 1)
            #expect(service.requests.value.count == count + 1)
            #expect(model.navigationRetry(books, offset: 1) == nil)
        }
    }

    @Test func signingIntoTheSameAccountAgainInvalidatesNavigationRetry() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(4)]
            service.failsBooksPage.value = 1
            let (store, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 1,
                maximumItemCount: 1)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            let retry = try #require(model.navigationRetry(books, offset: 0))
            let more = try #require(model.navigationMore(books, offset: 0))
            let key = LibraryConnectionKey(connectionID: browseAccount.connectionID, userID: browseAccount.userID)
            store.attach(client: service, connectionKey: key)
            #expect(model.keepsBrowsing(for: browseAccount))
            #expect(model.navigationRetry(books, offset: 0) == retry)
            store.clear()
            await store.connect(client: service, connectionKey: key)
            #expect(!model.keepsBrowsing(for: browseAccount))
            #expect(model.list(books).rows.isEmpty)
            #expect(model.navigationRetry(books, offset: 0) == nil)
            let count = service.requests.value.count
            await model.retry(retry, in: books, offset: 0)
            #expect(await model.advance(more, in: books, offset: 0) == nil)
            #expect(service.requests.value.count == count)
        }
    }

    @Test func refreshAndAccountChangeInvalidateRetryRows() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (store, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            service.failsBooksPage.value = 1
            await model.load(books, offset: 2)
            let stale = try #require(model.list(books, offset: 2).rows.last)
            service.failsBooksPage.value = nil
            await model.refresh(books, offset: 2)
            let count = service.requests.value.count
            await model.retry(stale, in: books, offset: 2)
            #expect(service.requests.value.count == count)

            service.failsBooksPage.value = 2
            await model.load(books, offset: 5)
            let retry = try #require(model.list(books, offset: 5).rows.last)
            store.clear()
            await model.retry(retry, in: books, offset: 5)
            #expect(service.requests.value.count == count + 1)
            #expect(model.list(books, offset: 5).rows.isEmpty)
        }
    }

    @Test func refreshSupersedesAnInFlightLaterPage() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(10)]
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 2), pageSize: 3)
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            service.holdsBooks.value = true
            let loading = Task { await model.load(books, offset: 2) }
            while service.heldBooks.value.count < 1 { await Task.yield() }
            let refresh = Task { await model.refresh(books, offset: 0) }
            while service.heldBooks.value.count < 2 { await Task.yield() }
            service.failsBooksPage.value = 1
            service.holdsBooks.value = false
            service.releaseBooks()
            await loading.value
            await refresh.value
            #expect(model.list(books).rows.last?.action == .more(books, offset: 1))
            #expect(
                service.requests.value.filter { $0.hasPrefix("books") } == [
                    "books books - 0", "books books - 1", "books books - 0",
                ])
        }
    }

    @Test func aRefreshThatEmptiesThePageGoesBackToTheFirst() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(23)]
            let (_, model) = await makeBrowse(service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5))
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books, offset: 8)
            #expect(!model.list(books, offset: 8).rows.isEmpty)
            // A page with rows stays.
            #expect(model.offset(of: books, afterRefreshFrom: 8) == 8)

            // The list shrank below the page: it empties, with no "More…" to leave it.
            service.books.value = ["books": BrowseFixtures.books(3)]
            await model.refresh(books, offset: 8)
            #expect(model.list(books, offset: 8).rows.isEmpty)
            #expect(model.offset(of: books, afterRefreshFrom: 8) == 0)
            #expect(model.list(books, offset: 0).rows.count == 3)
        }
    }

    @Test func aLoadedPageWithNoRowsToShowStillOffersMore() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.series.value = ["books": (0..<25).map { Series(id: "s\($0)", name: "Series \($0)") }]
            // Series rows would open a fourth list, past this depth limit, so none show.
            let (_, model) = await makeBrowse(
                service, settings: settings, limits: CarPlayLimits(maximumItemCount: 5, maximumDepth: 3))
            let series = CarPlayDestination.series(libraryID: "books")
            await model.load(series)
            #expect(model.status(series) == .loaded)
            let rows = model.list(series).rows
            #expect(rows.count == 1)
            #expect(rows.allSatisfy { if case .more = $0.action { true } else { false } })
        }
    }

    @Test func aPodcastOpensItsEpisodesNewestFirstAndTheyPlay() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            let podcast = BrowseFixtures.podcast("pod", episodes: [("old", 1), ("new", 3), ("mid", 2)])
            service.libraryList.value = [makeLibrary("pods", mediaType: .podcast)]
            service.books.value = ["pods": [podcast]]
            service.podcasts.value = ["pod": podcast]
            let (_, model) = await makeBrowse(service, settings: settings)
            let podcasts = CarPlayDestination.items(libraryID: "pods")
            await model.load(podcasts)
            #expect(model.list(podcasts).title == "Podcasts")
            let row = try #require(model.list(podcasts).rows.first)
            let episodes = try #require(model.open(row))
            await model.load(episodes)
            #expect(model.list(episodes).title == "Podcast pod")
            #expect(
                model.list(episodes).rows.map(\.action)
                    == ["new", "mid", "old"].map {
                        .play(itemID: "pod", episodeID: $0)
                    })
        }
    }

    @Test func anotherAccountsStoreShowsAndLoadsNothing() async throws {
        try await withLibrarySettings { settings in
            let service = FakeCarPlayBrowseService()
            service.libraryList.value = [makeLibrary("books")]
            service.books.value = ["books": BrowseFixtures.books(2)]
            let (store, model) = await makeBrowse(service, settings: settings)
            store.clear()
            let books = CarPlayDestination.items(libraryID: "books")
            await model.load(books)
            #expect(model.list(.libraries).rows.isEmpty && model.list(books).rows.isEmpty)
            #expect(!service.requests.value.contains { $0.hasPrefix("books") })
            #expect(model.latestLibraryID == nil)
        }
    }
}
