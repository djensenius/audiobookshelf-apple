import ABSAPI
import ABSCore
import ABSRealtime
import Foundation
import Testing

@testable import ABSAppModel

private let accountA = LibraryConnectionKey(connectionID: identityA.connectionID, userID: identityA.userID)
private let accountB = LibraryConnectionKey(connectionID: identityB.connectionID, userID: identityB.userID)

private func added(_ author: Author, in libraryID: String = "lib1") -> LibraryChange {
    .author(.added(author, libraryID: libraryID))
}

private func updated(_ author: Author, in libraryID: String = "lib1") -> LibraryChange {
    .author(.updated(author, libraryID: libraryID))
}

private func removed(_ id: String, in libraryID: String = "lib1") -> LibraryChange {
    .author(.removed(id: id, libraryID: libraryID))
}

@MainActor
private func loadedAuthors(_ authors: [Author] = [Author(id: "a1", name: "Asimov", numBooks: 3)]) async
    -> AuthorsModel
{
    let model = AuthorsModel(libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { _ in authors }))
    await model.load()
    return model
}

private struct AuthorLibraryClient: LibraryService, SeriesAuthorsService {
    let authors: FakeSeriesAuthorsService
    private let library = FakeLibraryService()

    func libraries() async throws -> [Library] { try await library.libraries() }
    func library(id: String) async throws -> LibraryWithFilterData { try await library.library(id: id) }
    func personalizedShelves(libraryID: String) async throws -> [Shelf] { [] }
    func items(libraryID: String, query: LibraryQuery) async throws -> PagedResults<LibraryItem> {
        try await library.items(libraryID: libraryID, query: query)
    }
    func seriesPage(libraryID: String, query: LibraryQuery) async throws -> PagedResults<Series> {
        try await authors.seriesPage(libraryID: libraryID, query: query)
    }
    func authorList(libraryID: String) async throws -> [Author] { try await authors.authorList(libraryID: libraryID) }
    func seriesDetail(id: String) async throws -> SeriesDetailResponse { try await authors.seriesDetail(id: id) }
    func authorDetail(id: String) async throws -> AuthorDetailResponse { try await authors.authorDetail(id: id) }
    func filteredBooksPage(libraryID: String, query: LibraryQuery) async throws -> PagedResults<LibraryItem> {
        try await authors.filteredBooksPage(libraryID: libraryID, query: query)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AuthorLiveUpdateTests {
    @Test func scanCountsReloadThePermissionFilteredList() async throws {
        let visible = Locked([Author(id: "a1", name: "Asimov", numBooks: 1)])
        let requests = Locked(0)
        let model = AuthorsModel(
            libraryID: "lib1",
            service: FakeSeriesAuthorsService(authorListHandler: { _ in
                requests.value += 1
                return visible.value
            }))
        await model.load()
        let elsewhere = try #require(AuthorCountUpdate(libraryID: "other", authors: [.init(id: "a1", numBooks: 1)]))
        model.apply(.authorCounts(elsewhere))
        #expect(model.countRefreshTask == nil)
        let update = try #require(
            AuthorCountUpdate(
                libraryID: "lib1", authors: [.init(id: "a1", numBooks: 3), .init(id: "hidden", numBooks: 4)]))
        visible.value = [Author(id: "a1", name: "Asimov", numBooks: 2)]
        model.apply(.authorCounts(update))
        model.apply(updated(Author(id: "a1", name: "Asimov", numBooks: 99)))
        #expect(model.authors.first?.bookCount == 1)
        await model.countRefreshTask?.value
        #expect(requests.value == 2)
        #expect(model.authors == [AuthorSummary(id: "a1", name: "Asimov", bookCount: 2)])
    }

    @Test func eventsDuringLoadsCoalesceAndRefreshAfterTheLastEvent() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let first = Task { await model.load() }
        let firstCall = try #require(await calls.next())
        let update = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 9)]))
        model.apply(.authorCounts(update))
        model.apply(.authorCounts(update))
        firstCall.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 1)])
        await first.value
        let refresh = try #require(model.countRefreshTask)
        let secondCall = try #require(await calls.next())
        #expect(!model.hasLoaded)
        #expect(model.authors.isEmpty)
        model.apply(.authorCounts(update))
        model.apply(.authorCounts(update))
        secondCall.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 2)])
        await refresh.value
        let finalRefresh = try #require(model.countRefreshTask)
        let thirdCall = try #require(await calls.next())
        thirdCall.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 3)])
        await finalRefresh.value
        #expect(model.authors.first?.bookCount == 3)
        #expect(model.countRefreshTask == nil)
    }

    @Test func authorChangesDuringScanRefreshSurviveStaleResponseAndCoalesce() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        let old = [Author(id: "a1", name: "Old", numBooks: 1), Author(id: "a2", name: "Removed", numBooks: 1)]
        first.reply.resume(returning: old)
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let refresh = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        model.apply(added(Author(id: "a3", name: "Added", numBooks: 99)))
        model.apply(updated(Author(id: "a1", name: "New", numBooks: 99)))
        model.apply(removed("a2"))
        model.apply(.authorCounts(scan))
        #expect(model.authors.map(\.name) == ["New", "Added"])
        #expect(model.authors.map(\.bookCount) == [1, nil])
        second.reply.resume(returning: old)
        await refresh.value
        #expect(model.authors.map(\.name) == ["New", "Added"])
        let followup = try #require(model.countRefreshTask)
        let third = try #require(await calls.next())
        third.reply.resume(returning: [
            Author(id: "a1", name: "New", numBooks: 2), Author(id: "a3", name: "Added", numBooks: 1),
        ])
        await followup.value
        #expect(model.authors.map(\.name) == ["New", "Added"])
        #expect(model.authors.first?.bookCount == 2)
        #expect(model.countRefreshTask == nil)
    }

    @Test func authorChangeDuringInitialLoadInvalidatesItsSnapshot() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        model.apply(removed("a1"))
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        #expect(!model.hasLoaded)
        #expect(model.authors.isEmpty)
        let refresh = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        second.reply.resume(returning: [])
        await refresh.value
        #expect(model.hasLoaded)
        #expect(model.isEmpty)
    }

    @Test func failedScanRefreshStillFollowsAnAuthorInvalidation() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let refresh = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        model.apply(updated(Author(id: "a1", name: "New")))
        second.reply.resume(throwing: TestError.offline)
        await refresh.value
        #expect(model.authors.first?.name == "New")
        #expect(model.error is TestError)
        let followup = try #require(model.countRefreshTask)
        let third = try #require(await calls.next())
        third.reply.resume(returning: [Author(id: "a1", name: "New", numBooks: 2)])
        await followup.value
        #expect(model.authors.first?.bookCount == 2)
        #expect(model.error == nil)
    }

    @Test func failedFollowupPreservesAuthorChangesWithoutRetryLoop() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let refresh = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        model.apply(updated(Author(id: "a1", name: "New")))
        second.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await refresh.value
        let followup = try #require(model.countRefreshTask)
        let third = try #require(await calls.next())
        third.reply.resume(throwing: TestError.offline)
        await followup.value
        #expect(model.authors == [AuthorSummary(id: "a1", name: "New", bookCount: 1)])
        #expect(model.error is TestError)
        #expect(model.countRefreshTask == nil)
    }

    @Test func supersededLoadsDoNotDiscardTheInvalidation() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let refresh = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        let manual = Task { await model.load() }
        let third = try #require(await calls.next())
        model.apply(updated(Author(id: "a1", name: "New")))
        second.reply.resume(returning: [Author(id: "a1", name: "Stale", numBooks: 9)])
        await refresh.value
        third.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await manual.value
        #expect(model.authors.first?.name == "New")
        let followup = try #require(model.countRefreshTask)
        let fourth = try #require(await calls.next())
        fourth.reply.resume(returning: [Author(id: "a1", name: "New", numBooks: 2)])
        await followup.value
        #expect(model.authors.first?.bookCount == 2)
    }

    @Test func latestLoadReconcilesBeforeAnObsoleteRefreshReturns() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let obsolete = try #require(model.countRefreshTask)
        let requestA = try #require(await calls.next())
        var answeredA = false
        defer {
            if !answeredA { requestA.reply.resume(returning: []) }
        }
        let manual = Task { await model.load() }
        let requestB = try #require(await calls.next())
        model.apply(updated(Author(id: "a1", name: "New", numBooks: 99)))
        requestB.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await manual.value
        #expect(model.authors == [AuthorSummary(id: "a1", name: "New", bookCount: 1)])
        #expect(obsolete.isCancelled)
        // Avoid waiting on a missing follow-up on the broken implementation.
        guard obsolete.isCancelled else { return }
        let followup = try #require(model.countRefreshTask)
        let requestC = try #require(await calls.next())

        model.apply(.authorCounts(scan))
        requestA.reply.resume(returning: [Author(id: "a1", name: "Obsolete", numBooks: 99)])
        answeredA = true
        await obsolete.value
        #expect(model.countRefreshTask != nil)
        #expect(model.authors == [AuthorSummary(id: "a1", name: "New", bookCount: 1)])

        requestC.reply.resume(returning: [Author(id: "a1", name: "New", numBooks: 2)])
        await followup.value
        let last = try #require(model.countRefreshTask)
        let requestD = try #require(await calls.next())
        requestD.reply.resume(returning: [Author(id: "a1", name: "New", numBooks: 3)])
        await last.value
        #expect(model.authors == [AuthorSummary(id: "a1", name: "New", bookCount: 3)])
        #expect(model.countRefreshTask == nil)
    }

    @Test func cancelledLatestLoadDoesNotRetryOrAcceptLateSuccess() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let obsolete = try #require(model.countRefreshTask)
        let requestA = try #require(await calls.next())
        let manual = Task { await model.load() }
        let requestB = try #require(await calls.next())
        model.apply(updated(Author(id: "a1", name: "New")))
        manual.cancel()
        requestB.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 99)])
        await manual.value
        requestA.reply.resume(returning: [Author(id: "a1", name: "Obsolete", numBooks: 99)])
        await obsolete.value
        #expect(model.authors == [AuthorSummary(id: "a1", name: "New", bookCount: 1)])
        #expect(model.countRefreshTask == nil)
        #expect(!model.isLoading)
        #expect(model.error == nil)
    }

    @Test func manualLoadSupersedesARefreshThatHasNotStarted() async throws {
        let requests = Locked(0)
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1",
            service: FakeSeriesAuthorsService(authorListHandler: { _ in
                requests.value += 1
                if requests.value == 3 { return try await gate.call("followup") }
                return [Author(id: "a1", name: "Author", numBooks: requests.value)]
            }))
        await model.load()
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let queued = try #require(model.countRefreshTask)
        // Enter the manual load on this actor before the queued refresh can run.
        await model.load()
        await queued.value
        #expect(queued.isCancelled)
        let followup = try #require(model.countRefreshTask)
        var calls = gate.calls.makeAsyncIterator()
        let request = try #require(await calls.next())
        request.reply.resume(returning: [Author(id: "a1", name: "Author", numBooks: 3)])
        await followup.value
        #expect(requests.value == 3)
        #expect(model.authors.first?.bookCount == 3)
        #expect(model.countRefreshTask == nil)
    }

    @Test func alreadyCancelledLoadDoesNotSupersedeARefresh() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Old", numBooks: 1)])
        await initial.value
        let scan = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 99)]))
        model.apply(.authorCounts(scan))
        let refresh = try #require(model.countRefreshTask)
        let request = try #require(await calls.next())
        let cancelled = Task { await model.load() }
        cancelled.cancel()
        await cancelled.value
        #expect(!refresh.isCancelled)
        #expect(model.isLoading)
        request.reply.resume(returning: [Author(id: "a1", name: "New", numBooks: 2)])
        await refresh.value
        #expect(model.authors.first?.bookCount == 2)
        #expect(model.countRefreshTask == nil)
    }

    @Test func failedRefreshKeepsSafeCountsAndTheNextEventCanRetry() async throws {
        let gate = GatedCalls<String, [Author]>()
        let model = AuthorsModel(
            libraryID: "lib1", service: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
        var calls = gate.calls.makeAsyncIterator()
        let initial = Task { await model.load() }
        let first = try #require(await calls.next())
        first.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 1)])
        await initial.value
        let update = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 8)]))
        model.apply(.authorCounts(update))
        let failed = try #require(model.countRefreshTask)
        let second = try #require(await calls.next())
        second.reply.resume(throwing: TestError.offline)
        await failed.value
        #expect(model.authors.first?.bookCount == 1)
        #expect(model.error is TestError)
        #expect(model.countRefreshTask == nil)
        model.apply(.authorCounts(update))
        let retry = try #require(model.countRefreshTask)
        let third = try #require(await calls.next())
        third.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 2)])
        await retry.value
        #expect(model.authors.first?.bookCount == 2)
        #expect(model.error == nil)
    }

    @Test func refreshDropsRepliesAfterAccountSwitchAndHandlesNoClient() async throws {
        try await withLibrarySettings { settings in
            let gate = GatedCalls<String, [Author]>()
            let client = AuthorLibraryClient(
                authors: FakeSeriesAuthorsService(authorListHandler: { try await gate.call($0) }))
            let store = LibraryStore(settings: settings)
            store.attach(client: client, connectionKey: accountA)
            let model = AuthorsModel(libraryID: "lib1", service: try #require(store.makeServices()))
            var calls = gate.calls.makeAsyncIterator()
            let initial = Task { await model.load() }
            let first = try #require(await calls.next())
            first.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 1)])
            await initial.value
            let update = try #require(AuthorCountUpdate(libraryID: "lib1", authors: [.init(id: "a1", numBooks: 8)]))
            model.apply(.authorCounts(update))
            let refresh = try #require(model.countRefreshTask)
            let second = try #require(await calls.next())
            model.apply(updated(Author(id: "a1", name: "New")))
            store.attach(client: FakeLibraryService(), connectionKey: accountB)
            // Even a new session of the same identity must not retry the old request.
            store.attach(client: client, connectionKey: accountA)
            second.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 4)])
            await refresh.value
            #expect(model.authors.first?.bookCount == 1)
            #expect(model.authors.first?.name == "New")
            #expect(model.error == nil)
            #expect(model.countRefreshTask == nil)

            store.attach(client: nil, connectionKey: accountA, isOffline: true)
            model.apply(.authorCounts(update))
            await model.countRefreshTask?.value
            #expect(model.authors.first?.bookCount == 1)
            #expect(model.error == nil)
            #expect(model.countRefreshTask == nil)

            store.attach(client: client, connectionKey: accountA)
            model.apply(.authorCounts(update))
            let retry = try #require(model.countRefreshTask)
            let third = try #require(await calls.next())
            third.reply.resume(returning: [Author(id: "a1", name: "Asimov", numBooks: 2)])
            await retry.value
            #expect(model.authors.first?.bookCount == 2)
        }
    }

    @Test func theListPatchesEachChange() async {
        let model = await loadedAuthors([
            Author(id: "a1", name: "Asimov", numBooks: 3), Author(id: "a2", name: "Zelazny", numBooks: 1),
        ])

        model.apply(added(Author(id: "a3", name: "Le Guin", imagePath: "/a3.jpg", updatedAt: 7)))
        #expect(model.authors.map(\.id) == ["a1", "a2", "a3"])
        #expect(
            model.authors.last == AuthorSummary(id: "a3", name: "Le Guin", hasImage: true, imageUpdatedAt: 7))

        // An update replaces the author in place.
        model.apply(updated(Author(id: "a2", name: "Roger Zelazny", imagePath: "/a2.jpg", updatedAt: 9, numBooks: 2)))
        #expect(model.authors.map(\.name) == ["Asimov", "Roger Zelazny", "Le Guin"])
        #expect(
            model.authors[1]
                == AuthorSummary(id: "a2", name: "Roger Zelazny", bookCount: 2, hasImage: true, imageUpdatedAt: 9))

        // An author added again replaces the shown one, keeping its book count when the payload has none.
        model.apply(added(Author(id: "a1", name: "Isaac Asimov")))
        #expect(model.authors.map(\.id) == ["a1", "a2", "a3"])
        #expect(model.authors.first == AuthorSummary(id: "a1", name: "Isaac Asimov", bookCount: 3))

        model.apply(removed("a2"))
        #expect(model.authors.map(\.id) == ["a1", "a3"])
        model.apply(removed("gone"))
        #expect(model.authors.map(\.id) == ["a1", "a3"])
        #expect(!model.isEmpty)
    }

    @Test func theListIgnoresUnknownAuthorsOtherLibrariesAndChangesBeforeItLoads() async {
        let model = await loadedAuthors()
        let before = model.authors

        model.apply(updated(Author(id: "a9", name: "Hidden")))
        model.apply(added(Author(id: "a2", name: "Elsewhere"), in: "lib2"))
        model.apply(updated(Author(id: "a1", name: "Elsewhere"), in: "lib2"))
        model.apply(removed("a1", in: "lib2"))
        #expect(model.authors == before)

        let unloaded = AuthorsModel(libraryID: "lib1", service: FakeSeriesAuthorsService())
        unloaded.apply(added(Author(id: "a2", name: "Early")))
        #expect(unloaded.authors.isEmpty)
        #expect(!unloaded.hasLoaded)
    }

    @Test func theDetailFollowsItsAuthor() async {
        let service = FakeSeriesAuthorsService(authorDetailHandler: { id in
            AuthorDetailResponse(author: Author(id: id, name: "Asimov", description: "Old.", libraryId: "lib1"))
        })
        let model = AuthorDetailModel(authorID: "a1", libraryID: "lib1", service: service)
        model.apply(updated(Author(id: "a1", name: "Too early")))
        #expect(model.detail == nil)
        await model.load()

        model.apply(updated(Author(id: "a2", name: "Someone else")))
        model.apply(removed("a2"))
        #expect(model.detail?.name == "Asimov")

        model.apply(
            updated(Author(id: "a1", name: "Isaac Asimov", description: "New.", libraryId: "lib1", numBooks: 4)))
        #expect(model.detail?.name == "Isaac Asimov")
        #expect(model.detail?.bio == "New.")
        #expect(model.detail?.summary.bookCount == 4)
        #expect(model.phase == .loaded)

        model.apply(removed("a1"))
        #expect(model.phase == .notFound)
        #expect(model.detail == nil)
    }

    @Test func theStoreDeliversChangesToItsAccountsObservers() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: FakeLibraryService(), connectionKey: accountA)
            let model = await loadedAuthors()
            store.observeLibraryChanges(connectionKey: accountA, owner: model) { [weak model] in model?.apply($0) }
            let otherAccount = Locked(0)
            let otherOwner = NSObject()
            store.observeLibraryChanges(connectionKey: accountB, owner: otherOwner) { _ in otherAccount.value += 1 }

            store.applyLibraryChange(added(Author(id: "a2", name: "Le Guin")), connectionKey: accountA)

            #expect(model.authors.map(\.id) == ["a1", "a2"])
            #expect(otherAccount.value == 0)
        }
    }

    @Test func theStoreDropsChangesOfAStaleSession() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: FakeLibraryService(), connectionKey: accountA)
            let model = await loadedAuthors()
            store.observeLibraryChanges(connectionKey: accountA, owner: model) { [weak model] in model?.apply($0) }

            // A change from another session than the one the store serves.
            store.applyLibraryChange(removed("a1"), connectionKey: accountB)
            #expect(model.authors.map(\.id) == ["a1"])

            // After a switch, the first account's model lives on until its view goes, but its
            // session's late changes are dropped.
            await store.connect(client: FakeLibraryService(), connectionKey: accountB)
            store.applyLibraryChange(removed("a1"), connectionKey: accountA)
            #expect(model.authors.map(\.id) == ["a1"])

            // And after a sign-out.
            store.clear()
            store.applyLibraryChange(removed("a1"), connectionKey: accountA)
            #expect(model.authors.map(\.id) == ["a1"])
        }
    }

    @Test func releasedObserversAreForgotten() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: FakeLibraryService(), connectionKey: accountA)
            let calls = Locked(0)
            var owner: NSObject? = NSObject()
            store.observeLibraryChanges(connectionKey: accountA, owner: owner!) { _ in calls.value += 1 }

            store.applyLibraryChange(removed("a1"), connectionKey: accountA)
            owner = nil
            store.applyLibraryChange(removed("a1"), connectionKey: accountA)

            #expect(calls.value == 1)
        }
    }
}
