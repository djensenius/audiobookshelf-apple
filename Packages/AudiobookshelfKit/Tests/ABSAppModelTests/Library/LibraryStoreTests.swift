import ABSAPI
import ABSCore
import Foundation
import Testing

@testable import ABSAppModel

private let serverA = LibraryConnectionKey(
    connectionID: UUID(uuidString: "00000000-0000-0000-0000-00000000000A") ?? UUID(), userID: "user-1")
private let serverB = LibraryConnectionKey(
    connectionID: UUID(uuidString: "00000000-0000-0000-0000-00000000000B") ?? UUID(), userID: "user-1")

private func service(_ libraries: [Library]) -> FakeLibraryService {
    var service = FakeLibraryService()
    service.librariesHandler = { libraries }
    service.libraryHandler = { id in
        LibraryWithFilterData(
            library: Library(id: id, name: "\(id) (detailed)", mediaType: .podcast),
            filterData: LibraryFilterData(genres: ["Genre of \(id)"]))
    }
    return service
}

@MainActor
@Suite struct LibraryStoreTests {
    @Test func retargetRejectsStaleSortsAndPagesBeforeTheyReachTheNewClient() async throws {
        try await withLibrarySettings { settings in
            let oldGate = GatedCalls<LibraryQuery, PagedResults<LibraryItem>>()
            let newGate = GatedCalls<LibraryQuery, PagedResults<LibraryItem>>()
            let oldClient = FakeLibraryService(itemsHandler: { _, query in try await oldGate.call(query) })
            let newClient = FakeLibraryService(itemsHandler: { _, query in try await newGate.call(query) })
            let store = LibraryStore(settings: settings)
            store.attach(
                client: oldClient, connectionKey: serverA, features: ServerFeatures(serverVersion: "2.29.0"))
            let services = try #require(store.makeServices())
            let model = LibraryBrowseModel(
                client: services, libraryID: "books", mediaType: .book,
                stored: LibraryViewPreferences(sort: .progressFinished, descending: false),
                connectionKey: serverA, features: store.features, map: { Slim(id: $0.id) })
            store.observeService(connectionKey: serverA, owner: model) { [weak model] features in
                model?.reconnect(features: features)
            }
            var oldCalls = oldGate.calls.makeAsyncIterator()
            var newCalls = newGate.calls.makeAsyncIterator()
            let oldLoad = model.load()
            let stale = try #require(await oldCalls.next())
            #expect(stale.request.sort == "progress.finishedAt")
            store.attach(
                client: newClient, connectionKey: serverA, features: ServerFeatures(serverVersion: "2.26.0"))
            let fresh = try #require(await newCalls.next())
            #expect(fresh.request.sort == "addedAt")
            #expect(fresh.request.descending)
            stale.reply.resume(
                returning: PagedResults(results: try [makeLibraryItem("old")], total: 1, limit: 20, page: 0))
            await oldLoad?.value
            #expect(model.items.isEmpty)
            fresh.reply.resume(
                returning: PagedResults(results: try [makeLibraryItem("new")], total: 1, limit: 20, page: 0))
            await model.load()?.value
            #expect(model.items.map(\.id) == ["new"])
            #expect(model.preferences.sort == .progressFinished)

            // A query queued before retarget cannot be dispatched through the new service.
            do {
                _ = try await services.items(
                    libraryID: "books", query: LibraryQuery(sort: LibrarySortKey.progressFinished.rawValue))
                Issue.record("unsupported stale query was accepted")
            } catch is CancellationError {
            }
            store.attach(client: newClient, connectionKey: serverB, features: ServerFeatures(serverVersion: "2.29.0"))
            do {
                _ = try await services.items(libraryID: "books", query: LibraryQuery())
                Issue.record("old account was accepted")
            } catch is CancellationError {
            }
        }
    }

    @Test func connectLoadsTheLibraries() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books"), makeLibrary("pods")]), connectionKey: serverA)

            #expect(store.connectionKey == serverA)
            #expect(store.libraries.map(\.id) == ["books", "pods"])
            #expect(store.mediaType(libraryID: "books") == .book)
            #expect(store.initialLibraryID == "books")
            #expect(!store.isLoading)
        }
    }

    @Test func lastLibraryIsSavedPerServerAndUser() async throws {
        try await withLibrarySettings { settings in
            let libraries = [makeLibrary("books"), makeLibrary("pods")]
            let store = LibraryStore(settings: settings)
            await store.connect(client: service(libraries), connectionKey: serverA)

            store.saveLastLibraryID("pods")
            #expect(store.lastLibraryID == "pods")
            #expect(store.initialLibraryID == "pods")
            #expect(settings.lastLibraryID(serverID: serverA.connectionID.uuidString, userID: "user-1") == "pods")
            #expect(
                settings.lastLibraryIDs
                    == [AppSettings.accountKey(serverID: serverA.connectionID.uuidString, userID: "user-1"): "pods"])

            // Another user on the same server, and the same user on another server, start fresh.
            let otherUser = LibraryConnectionKey(connectionID: serverA.connectionID, userID: "user-2")
            await store.connect(client: service(libraries), connectionKey: otherUser)
            #expect(store.lastLibraryID == nil)
            #expect(store.initialLibraryID == "books")
            await store.connect(client: service(libraries), connectionKey: serverB)
            #expect(store.lastLibraryID == nil)

            // A new store (a new scene, CarPlay, or a relaunch) reads the saved library.
            let other = LibraryStore(settings: settings)
            await other.connect(client: service(libraries), connectionKey: serverA)
            #expect(other.initialLibraryID == "pods")
        }
    }

    @Test func savedLibraryThatNoLongerExistsFallsBackToTheFirst() async throws {
        try await withLibrarySettings { settings in
            settings.setLastLibraryID("deleted", serverID: serverA.serverID, userID: serverA.userID)
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)

            #expect(store.lastLibraryID == "deleted")
            #expect(store.initialLibraryID == "books")
        }
    }

    @Test func switchingServersClearsTheOldServersData() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("a-books")]), connectionKey: serverA)
            try await store.loadDetails(libraryID: "a-books")
            store.saveLastLibraryID("a-books")
            #expect(store.filterData(libraryID: "a-books") != nil)

            await store.connect(client: service([makeLibrary("b-books")]), connectionKey: serverB)
            #expect(store.connectionKey == serverB)
            #expect(store.libraries.map(\.id) == ["b-books"])
            #expect(store.details.isEmpty)
            #expect(store.library(id: "a-books") == nil)
            #expect(store.lastLibraryID == nil)
            #expect(store.initialLibraryID == "b-books")
        }
    }

    @Test func switchingServersOrClearingClearsProgress() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            store.progress.apply(MediaProgress(id: "p", libraryItemId: "item", lastUpdate: 1))

            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            #expect(store.progress.progress(libraryItemID: "item") != nil)

            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverB)
            #expect(store.progress.progress(libraryItemID: "item") == nil)

            store.progress.apply(MediaProgress(id: "p", libraryItemId: "item", lastUpdate: 1))
            store.clear()
            #expect(store.progress.progress(libraryItemID: "item") == nil)
        }
    }

    @Test func reconnectingTheSameAccountKeepsDataWhileRefreshing() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            try await store.loadDetails(libraryID: "books")

            let gate = GatedCalls<Void, [Library]>()
            var slow = service([])
            slow.librariesHandler = { try await gate.call(()) }
            var calls = gate.calls.makeAsyncIterator()
            let reconnect = Task { await store.connect(client: slow, connectionKey: serverA) }
            let call = try #require(await calls.next())

            #expect(store.isLoading)
            #expect(store.hasLoaded)
            #expect(store.libraries.map(\.id) == ["books"])
            #expect(store.details.keys.sorted() == ["books"])

            call.reply.resume(returning: [makeLibrary("books"), makeLibrary("pods")])
            await reconnect.value
            #expect(store.libraries.map(\.id) == ["books", "pods"])
            #expect(store.details.keys.sorted() == ["books"])
        }
    }

    @Test func overlappingRefreshesApplyTheLatest() async throws {
        try await withLibrarySettings { settings in
            let gate = GatedCalls<Void, [Library]>()
            var slow = FakeLibraryService()
            slow.librariesHandler = { try await gate.call(()) }
            var calls = gate.calls.makeAsyncIterator()
            let store = LibraryStore(settings: settings)

            let first = Task { await store.connect(client: slow, connectionKey: serverA) }
            let firstCall = try #require(await calls.next())
            let second = Task { await store.refresh() }
            let secondCall = try #require(await calls.next())

            secondCall.reply.resume(returning: [makeLibrary("new")])
            await second.value
            #expect(store.libraries.map(\.id) == ["new"])
            #expect(!store.isLoading)

            firstCall.reply.resume(returning: [makeLibrary("old")])
            await first.value
            #expect(store.libraries.map(\.id) == ["new"])
            #expect(!store.isLoading)
        }
    }

    @Test func overlappingDetailLoadsKeepTheLatest() async throws {
        try await withLibrarySettings { settings in
            let gate = GatedCalls<String, LibraryWithFilterData>()
            var slow = service([makeLibrary("books")])
            slow.libraryHandler = { id in try await gate.call(id) }
            var calls = gate.calls.makeAsyncIterator()
            let store = LibraryStore(settings: settings)
            await store.connect(client: slow, connectionKey: serverA)

            let first = Task { try await store.loadDetails(libraryID: "books") }
            let firstCall = try #require(await calls.next())
            let second = Task { try await store.loadDetails(libraryID: "books") }
            let secondCall = try #require(await calls.next())

            let newer = LibraryWithFilterData(
                library: makeLibrary("books"), filterData: LibraryFilterData(tags: ["new"]))
            let older = LibraryWithFilterData(
                library: makeLibrary("books"), filterData: LibraryFilterData(tags: ["old"]))
            secondCall.reply.resume(returning: newer)
            #expect(try await second.value == newer)
            firstCall.reply.resume(returning: older)
            // The caller still gets its own response, but the store keeps the latest request's.
            #expect(try await first.value == older)
            #expect(store.filterData(libraryID: "books")?.tags == ["new"])
        }
    }

    @Test func lastLibraryPersistsAcrossSettingsInstances() async throws {
        try await withLibraryDefaults { defaults in
            let first = LibraryStore(settings: AppSettings(defaults: defaults))
            await first.connect(client: service([makeLibrary("books"), makeLibrary("pods")]), connectionKey: serverA)
            first.saveLastLibraryID("pods")

            // A relaunch: new settings over the same store.
            let relaunched = LibraryStore(settings: AppSettings(defaults: defaults))
            await relaunched.connect(
                client: service([makeLibrary("books"), makeLibrary("pods")]), connectionKey: serverA)
            #expect(relaunched.lastLibraryID == "pods")
            #expect(relaunched.initialLibraryID == "pods")
        }
    }

    @Test func initialLibraryPrefersLastThenUserDefaultThenFirst() async throws {
        try await withLibrarySettings { settings in
            let libraries = [makeLibrary("one"), makeLibrary("two"), makeLibrary("three")]
            let store = LibraryStore(settings: settings)

            await store.connect(client: service(libraries), connectionKey: serverA, defaultLibraryID: "two")
            #expect(store.defaultLibraryID == "two")
            #expect(store.initialLibraryID == "two")

            store.saveLastLibraryID("three")
            #expect(store.initialLibraryID == "three")

            store.saveLastLibraryID("deleted")
            #expect(store.initialLibraryID == "two")

            await store.connect(client: service(libraries), connectionKey: serverA, defaultLibraryID: "inaccessible")
            #expect(store.initialLibraryID == "one")
        }
    }

    @Test func reconnectingWithoutADefaultKeepsTheAccountsDefault() async throws {
        try await withLibrarySettings { settings in
            let libraries = [makeLibrary("one"), makeLibrary("two")]
            let store = LibraryStore(settings: settings)
            await store.connect(client: service(libraries), connectionKey: serverA, defaultLibraryID: "two")

            await store.connect(client: service(libraries), connectionKey: serverA)
            #expect(store.defaultLibraryID == "two")
            #expect(store.initialLibraryID == "two")

            // Another account doesn't inherit it.
            await store.connect(client: service(libraries), connectionKey: serverB)
            #expect(store.defaultLibraryID == nil)
            #expect(store.initialLibraryID == "one")
        }
    }

    @Test func initialLibraryBeforeTheLibrariesLoad() async throws {
        try await withLibrarySettings { settings in
            var offline = FakeLibraryService()
            offline.librariesHandler = { throw TestError.offline }
            let store = LibraryStore(settings: settings)

            await store.connect(client: offline, connectionKey: serverA, defaultLibraryID: "default")
            #expect(!store.hasLoaded)
            #expect(store.error is TestError)
            #expect(store.initialLibraryID == "default")

            settings.setLastLibraryID("last", serverID: serverA.serverID, userID: serverA.userID)
            #expect(store.initialLibraryID == "last")

            // Once loaded, an empty list means there are no libraries.
            await store.connect(client: service([]), connectionKey: serverA)
            #expect(store.hasLoaded)
            #expect(store.initialLibraryID == nil)
        }
    }

    @Test func refreshUpdatesARenamedLibrary() async throws {
        try await withLibrarySettings { settings in
            let response = Locked([makeLibrary("books", name: "Books")])
            var fake = service([])
            fake.librariesHandler = { response.value }
            fake.libraryHandler = { id in
                LibraryWithFilterData(
                    library: makeLibrary(id, name: "Books"), filterData: LibraryFilterData(tags: ["t"]))
            }
            let store = LibraryStore(settings: settings)
            await store.connect(client: fake, connectionKey: serverA)
            try await store.loadDetails(libraryID: "books")

            response.value = [makeLibrary("books", name: "Audiobooks")]
            await store.refresh()
            #expect(store.library(id: "books")?.name == "Audiobooks")
            #expect(store.details["books"]?.library.name == "Audiobooks")
            #expect(store.filterData(libraryID: "books")?.tags == ["t"])
        }
    }

    @Test func responseForThePreviousServerIsDropped() async throws {
        try await withLibrarySettings { settings in
            let gate = GatedCalls<Void, [Library]>()
            var slowA = FakeLibraryService()
            slowA.librariesHandler = { try await gate.call(()) }
            var calls = gate.calls.makeAsyncIterator()
            let store = LibraryStore(settings: settings)

            let connectA = Task { await store.connect(client: slowA, connectionKey: serverA) }
            let callA = try #require(await calls.next())
            #expect(store.isLoading)

            await store.connect(client: service([makeLibrary("b-books")]), connectionKey: serverB)
            callA.reply.resume(returning: [makeLibrary("a-books")])
            await connectA.value

            #expect(store.connectionKey == serverB)
            #expect(store.libraries.map(\.id) == ["b-books"])
            #expect(!store.isLoading)
        }
    }

    @Test func clearDropsEverything() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            try await store.loadDetails(libraryID: "books")
            store.saveLastLibraryID("books")

            store.clear()
            #expect(store.connectionKey == nil)
            #expect(store.client == nil)
            #expect(store.libraries.isEmpty)
            #expect(store.details.isEmpty)
            #expect(store.initialLibraryID == nil)
            #expect(store.lastLibraryID == nil)
            #expect(!store.hasLoaded)

            // Without an account there is nothing to refresh or save; the saved library stays.
            await store.refresh()
            store.saveLastLibraryID("other")
            #expect(store.libraries.isEmpty)
            #expect(settings.lastLibraryID(serverID: serverA.serverID, userID: serverA.userID) == "books")
        }
    }

    @Test func viewPreferencesAreSavedForTheConnectedAccountOnly() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            let preferences = LibraryViewPreferences(sort: .title, descending: false, viewMode: .list)

            // Without an account nothing is read or written.
            store.saveViewPreferences(preferences, libraryID: "books", connectionKey: serverA)
            #expect(settings.libraryViewPreferences.isEmpty)
            #expect(store.viewPreferences(libraryID: "books") == nil)

            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            store.saveViewPreferences(preferences, libraryID: "books", connectionKey: serverA)
            #expect(store.viewPreferences(libraryID: "books") == preferences)
            #expect(settings.libraryViewPreferences(for: serverA, libraryID: "books") == preferences)
            #expect(store.viewPreferences(libraryID: "pods") == nil)

            // Another account has its own; after a logout nothing is written.
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverB)
            #expect(store.viewPreferences(libraryID: "books") == nil)
            store.clear()
            store.saveViewPreferences(LibraryViewPreferences(sort: .size), libraryID: "books", connectionKey: serverB)
            #expect(store.viewPreferences(libraryID: "books") == nil)
            #expect(settings.libraryViewPreferences.count == 1)
            #expect(settings.libraryViewPreferences(for: serverA, libraryID: "books") == preferences)
        }
    }

    @Test func aSaveForAnAccountTheStoreNoLongerServesWritesNothing() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            let saved = LibraryViewPreferences(sort: .title)
            store.saveViewPreferences(saved, libraryID: "books", connectionKey: serverA)

            // A model of account A saves after the store switched to B.
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverB)
            store.saveViewPreferences(LibraryViewPreferences(sort: .size), libraryID: "books", connectionKey: serverA)
            #expect(settings.libraryViewPreferences(for: serverB, libraryID: "books") == nil)
            #expect(settings.libraryViewPreferences(for: serverA, libraryID: "books") == saved)
            #expect(settings.libraryViewPreferences.count == 1)
        }
    }

    @Test func aBrowseModelSavesThroughTheStoreWithoutItsPinnedFilter() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
            let key = try #require(store.connectionKey)
            let genre = LibraryViewPreferences.Filter(group: .genres, value: "G")
            store.saveViewPreferences(LibraryViewPreferences(filter: genre), libraryID: "books", connectionKey: key)

            let model = LibraryBrowseModel(
                client: FakeLibraryService(), libraryID: "books", mediaType: .book,
                stored: store.viewPreferences(libraryID: "books"), pinnedFilter: .init(group: .narrators, value: "N"),
                persist: { [weak store] id, previous, preferences, forceSort in
                    store?.saveViewPreferences(
                        preferences, changedFrom: previous, libraryID: id, connectionKey: key, forceSort: forceSort)
                },
                map: { Slim(id: $0.id) })
            await model.update { $0.viewMode = .list }?.value
            let expected = LibraryViewPreferences(filter: genre, viewMode: .list)
            #expect(store.viewPreferences(libraryID: "books") == expected)

            // Left over after an account switch, the model writes into neither account.
            await store.connect(client: service([makeLibrary("books")]), connectionKey: serverB)
            await model.update { $0.selectSort(.size) }?.value
            #expect(store.viewPreferences(libraryID: "books") == nil)
            #expect(settings.libraryViewPreferences(for: serverA, libraryID: "books") == expected)
        }
    }

    @Test func browseModelsOfALibrarySaveOnlyTheirChangesAndTakeEachOthers() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("books"), makeLibrary("other")]), connectionKey: serverA)
            let key = try #require(store.connectionKey)
            let genre = LibraryViewPreferences.Filter(group: .genres, value: "G")
            let narrator = LibraryViewPreferences.Filter(group: .narrators, value: "N")
            store.saveViewPreferences(LibraryViewPreferences(filter: genre), libraryID: "books", connectionKey: key)
            @MainActor func model(_ libraryID: String, pinned: LibraryViewPreferences.Filter? = nil)
                -> LibraryBrowseModel<Slim>
            {
                let model = LibraryBrowseModel(
                    client: FakeLibraryService(), libraryID: libraryID, mediaType: .book,
                    stored: store.viewPreferences(libraryID: libraryID), pinnedFilter: pinned,
                    persist: { [weak store] id, previous, preferences, forceSort in
                        store?.saveViewPreferences(
                            preferences, changedFrom: previous, libraryID: id, connectionKey: key, forceSort: forceSort)
                    },
                    map: { Slim(id: $0.id) })
                store.observeViewPreferences(connectionKey: key, owner: model) { [weak model] id, preferences in
                    model?.applySaved(preferences, libraryID: id)
                }
                return model
            }
            let tab = model("books")
            let route = model("books", pinned: narrator)
            let other = model("other")
            let otherAccountNotices = Locked(0)
            store.observeViewPreferences(connectionKey: serverB, owner: other) { _, _ in otherAccountNotices.value += 1
            }

            // The route's sort shows in the tab, which keeps its saved filter; the route never saves its pin.
            await route.update { $0.selectSort(.title) }?.value
            #expect(tab.preferences == LibraryViewPreferences(sort: .title, descending: false, filter: genre))
            #expect(store.viewPreferences(libraryID: "books")?.filter == genre)
            // The tab's view mode shows in the route, which keeps its pin and its sort.
            await tab.update { $0.viewMode = .list }?.value
            #expect(
                route.preferences
                    == LibraryViewPreferences(sort: .title, descending: false, filter: narrator, viewMode: .list))
            let saved = LibraryViewPreferences(sort: .title, descending: false, filter: genre, viewMode: .list)
            #expect(store.viewPreferences(libraryID: "books") == saved)
            // Another library and another account are untouched.
            #expect(other.preferences == LibraryViewPreferences())
            #expect(store.viewPreferences(libraryID: "other") == nil)
            #expect(otherAccountNotices.value == 0)

            // Two writers from the same old value keep each other's change.
            store.saveViewPreferences(
                LibraryViewPreferences(sort: .size, descending: false, filter: genre, viewMode: .list),
                changedFrom: saved, libraryID: "books", connectionKey: key)
            store.saveViewPreferences(
                LibraryViewPreferences(
                    sort: .title, descending: false, filter: genre, viewMode: .list, collapseSeries: true),
                changedFrom: saved, libraryID: "books", connectionKey: key)
            let merged = LibraryViewPreferences(
                sort: .size, descending: false, filter: genre, viewMode: .list, collapseSeries: true)
            #expect(store.viewPreferences(libraryID: "books") == merged)
            #expect(tab.preferences == merged)
        }
    }

    @Test func loadDetailsStoresFilterDataByLibrary() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([makeLibrary("one"), makeLibrary("two")]), connectionKey: serverA)

            let loaded = try await store.loadDetails(libraryID: "two")
            #expect(loaded.library.id == "two")
            #expect(store.filterData(libraryID: "two")?.genres == ["Genre of two"])
            #expect(store.filterData(libraryID: "one") == nil)
            // The detailed library replaces the listed one.
            #expect(store.libraries.map(\.name) == ["one", "two (detailed)"])
            #expect(store.mediaType(libraryID: "two") == .podcast)
        }
    }

    @Test func detailsForAClearedAccountAreDropped() async throws {
        try await withLibrarySettings { settings in
            let gate = GatedCalls<String, LibraryWithFilterData>()
            var slow = service([makeLibrary("books")])
            slow.libraryHandler = { id in try await gate.call(id) }
            var calls = gate.calls.makeAsyncIterator()
            let store = LibraryStore(settings: settings)
            await store.connect(client: slow, connectionKey: serverA)

            let load = Task { try await store.loadDetails(libraryID: "books") }
            let call = try #require(await calls.next())
            store.clear()
            call.reply.resume(
                returning: LibraryWithFilterData(library: makeLibrary("books"), filterData: LibraryFilterData()))

            await #expect(throws: CancellationError.self) { try await load.value }
            #expect(store.details.isEmpty)
        }
    }

    @Test func modelsUseTheCurrentClientOfTheirAccount() async throws {
        try await withLibrarySettings { settings in
            func client(_ shelf: String, itemCalls: Locked<[String]>? = nil) -> FakeLibraryService {
                var fake = service([makeLibrary("books")])
                fake.shelvesHandler = { _ in [makeShelf(shelf)] }
                fake.itemsHandler = { _, _ in
                    itemCalls?.value.append(shelf)
                    return PagedResults(results: [], total: 0, limit: 0, page: 0)
                }
                return fake
            }
            let store = LibraryStore(settings: settings)
            await store.connect(client: client("old"), connectionKey: serverA)
            let shelves = try #require(store.makeShelves(libraryID: "books"))
            let itemList = try #require(store.makeItemList(libraryID: "books"))
            await shelves.load()
            #expect(shelves.shelves.map(\.id) == ["old"])

            // The same account reconnects with a new client (new tokens or server address).
            let itemCalls = Locked<[String]>([])
            await store.connect(client: client("new", itemCalls: itemCalls), connectionKey: serverA)
            await shelves.load()
            #expect(shelves.shelves.map(\.id) == ["new"])
            await itemList.loadNextPage()?.value
            #expect(itemCalls.value == ["new"])

            // Signed out, or another account: requests are cancelled and change nothing.
            store.clear()
            await shelves.load()
            #expect(shelves.shelves.map(\.id) == ["new"])
            #expect(shelves.error == nil)
            await store.connect(client: client("other"), connectionKey: serverB)
            await shelves.load()
            #expect(shelves.shelves.map(\.id) == ["new"])
            #expect(shelves.error == nil)
        }
    }

    @Test func modelResponsesFromBeforeAClearAreDropped() async throws {
        enum Lifecycle: CaseIterable { case clear, switchAccount, signOutAndIn }
        for lifecycle in Lifecycle.allCases {
            try await withLibrarySettings { settings in
                let shelvesGate = GatedCalls<String, [Shelf]>()
                let itemsGate = GatedCalls<Int, PagedResults<LibraryItem>>()
                var slow = service([makeLibrary("books")])
                slow.shelvesHandler = { id in try await shelvesGate.call(id) }
                slow.itemsHandler = { _, query in try await itemsGate.call(query.page ?? 0) }
                var shelfCalls = shelvesGate.calls.makeAsyncIterator()
                var itemCalls = itemsGate.calls.makeAsyncIterator()
                let store = LibraryStore(settings: settings)
                await store.connect(client: slow, connectionKey: serverA)
                let shelves = try #require(store.makeShelves(libraryID: "books"))
                let itemList = try #require(store.makeItemList(libraryID: "books"))

                let shelvesLoad = Task { await shelves.load() }
                let shelfCall = try #require(await shelfCalls.next())
                let itemsLoad = try #require(itemList.loadNextPage())
                let itemCall = try #require(await itemCalls.next())

                switch lifecycle {
                case .clear:
                    store.clear()
                case .switchAccount:
                    await store.connect(client: service([]), connectionKey: serverB)
                case .signOutAndIn:
                    store.clear()
                    await store.connect(client: service([makeLibrary("books")]), connectionKey: serverA)
                }
                shelfCall.reply.resume(returning: [makeShelf("stale")])
                itemCall.reply.resume(returning: PagedResults(results: [], total: 5, limit: 20, page: 0))
                await shelvesLoad.value
                await itemsLoad.value

                #expect(shelves.shelves.isEmpty, "\(lifecycle)")
                #expect(!shelves.hasLoaded, "\(lifecycle)")
                #expect(shelves.error == nil, "\(lifecycle)")
                #expect(itemList.total == nil, "\(lifecycle)")
                #expect(!itemList.reachedEnd, "\(lifecycle)")
                #expect(itemList.error == nil, "\(lifecycle)")
            }
        }
    }

    @Test func modelFailuresFromBeforeAClearAreCancellations() async throws {
        enum Lifecycle: CaseIterable { case clear, switchAccount, none }
        for lifecycle in Lifecycle.allCases {
            try await withLibrarySettings { settings in
                let shelvesGate = GatedCalls<String, [Shelf]>()
                let itemsGate = GatedCalls<Int, PagedResults<LibraryItem>>()
                let detailsGate = GatedCalls<String, LibraryWithFilterData>()
                var slow = service([makeLibrary("books")])
                slow.shelvesHandler = { id in try await shelvesGate.call(id) }
                slow.itemsHandler = { _, query in try await itemsGate.call(query.page ?? 0) }
                slow.libraryHandler = { id in try await detailsGate.call(id) }
                var shelfCalls = shelvesGate.calls.makeAsyncIterator()
                var itemCalls = itemsGate.calls.makeAsyncIterator()
                var detailCalls = detailsGate.calls.makeAsyncIterator()
                let store = LibraryStore(settings: settings)
                await store.connect(client: slow, connectionKey: serverA)
                let shelves = try #require(store.makeShelves(libraryID: "books"))
                let itemList = try #require(store.makeItemList(libraryID: "books"))

                let shelvesLoad = Task { await shelves.load() }
                let shelfCall = try #require(await shelfCalls.next())
                let itemsLoad = try #require(itemList.loadNextPage())
                let itemCall = try #require(await itemCalls.next())
                let detailsLoad = Task { try await store.loadDetails(libraryID: "books") }
                let detailCall = try #require(await detailCalls.next())

                switch lifecycle {
                case .clear: store.clear()
                case .switchAccount: await store.connect(client: service([]), connectionKey: serverB)
                case .none: break
                }
                shelfCall.reply.resume(throwing: TestError.offline)
                itemCall.reply.resume(throwing: TestError.offline)
                detailCall.reply.resume(throwing: TestError.offline)
                await shelvesLoad.value
                await itemsLoad.value
                let detailsResult = await detailsLoad.result

                if lifecycle == .none {
                    // A failure for the current account still shows.
                    #expect(shelves.error is TestError)
                    #expect(itemList.error is TestError)
                    #expect(throws: TestError.self) { try detailsResult.get() }
                } else {
                    #expect(shelves.error == nil, "\(lifecycle)")
                    #expect(itemList.error == nil, "\(lifecycle)")
                    #expect(throws: CancellationError.self, "\(lifecycle)") { try detailsResult.get() }
                    #expect(store.error == nil, "\(lifecycle)")
                }
                #expect(!shelves.isLoading)
                #expect(!itemList.isLoading)
            }
        }
    }

    @Test func progressRequestedForThePreviousAccountIsDropped() async throws {
        try await withLibrarySettings { settings in
            let store = LibraryStore(settings: settings)
            await store.connect(client: service([]), connectionKey: serverA)
            let sameAccount = store.progress.beginSeed()
            await store.connect(client: service([]), connectionKey: serverA)
            #expect(store.progress.seed([MediaProgress(id: "p1", libraryItemId: "a1")], token: sameAccount))

            let previousAccount = store.progress.beginSeed()
            await store.connect(client: service([]), connectionKey: serverB)
            #expect(!store.progress.seed([MediaProgress(id: "p2", libraryItemId: "a2")], token: previousAccount))
            #expect(store.progress.progress(libraryItemID: "a1") == nil)
            #expect(store.progress.progress(libraryItemID: "a2") == nil)
        }
    }

    @Test func detailsRequestedBeforeARefreshAreNotStored() async throws {
        try await withLibrarySettings { settings in
            let response = Locked([makeLibrary("books", name: "Books"), makeLibrary("gone", name: "Gone")])
            let gate = GatedCalls<String, LibraryWithFilterData>()
            var fake = service([])
            fake.librariesHandler = { response.value }
            fake.libraryHandler = { id in try await gate.call(id) }
            var calls = gate.calls.makeAsyncIterator()
            let store = LibraryStore(settings: settings)
            await store.connect(client: fake, connectionKey: serverA)

            let loadBooks = Task { try await store.loadDetails(libraryID: "books") }
            let booksCall = try #require(await calls.next())
            let loadGone = Task { try await store.loadDetails(libraryID: "gone") }
            let goneCall = try #require(await calls.next())

            response.value = [makeLibrary("books", name: "Audiobooks")]
            await store.refresh()

            booksCall.reply.resume(
                returning: LibraryWithFilterData(
                    library: makeLibrary("books", name: "Books"), filterData: LibraryFilterData()))
            goneCall.reply.resume(
                returning: LibraryWithFilterData(
                    library: makeLibrary("gone", name: "Gone"), filterData: LibraryFilterData()))
            // The callers still get the responses, but the store keeps the refreshed state.
            #expect(try await loadBooks.value.library.name == "Books")
            #expect(try await loadGone.value.library.id == "gone")
            #expect(store.libraries.map(\.name) == ["Audiobooks"])
            #expect(store.details.isEmpty)

            // A load started after the refresh is stored.
            let reload = Task { try await store.loadDetails(libraryID: "books") }
            try #require(await calls.next()).reply.resume(
                returning: LibraryWithFilterData(
                    library: makeLibrary("books", name: "Audiobooks"), filterData: LibraryFilterData(tags: ["t"])))
            _ = try await reload.value
            #expect(store.filterData(libraryID: "books")?.tags == ["t"])
        }
    }

    @Test func refreshKeepsLibrariesOnFailureAndDropsRemovedOnes() async throws {
        try await withLibrarySettings { settings in
            let response = Locked<Result<[Library], TestError>>(.success([makeLibrary("one"), makeLibrary("two")]))
            var fake = service([])
            fake.librariesHandler = { try response.value.get() }
            let store = LibraryStore(settings: settings)
            await store.connect(client: fake, connectionKey: serverA)
            try await store.loadDetails(libraryID: "one")
            try await store.loadDetails(libraryID: "two")

            response.value = .failure(.offline)
            await store.refresh()
            #expect(store.error is TestError)
            #expect(store.libraries.count == 2)

            response.value = .success([makeLibrary("two")])
            await store.refresh()
            #expect(store.error == nil)
            #expect(store.libraries.map(\.id) == ["two"])
            #expect(Array(store.details.keys) == ["two"])
        }
    }

    /// Each refresh that starts counts, failed or not, and a clear doesn't reset the count.
    @Test func refreshCountCountsStartedRefreshes() async throws {
        try await withLibrarySettings { settings in
            let response = Locked<Result<[Library], TestError>>(.success([makeLibrary("one")]))
            var fake = service([])
            fake.librariesHandler = { try response.value.get() }
            let store = LibraryStore(settings: settings)
            #expect(store.refreshCount == 0)
            await store.connect(client: fake, connectionKey: serverA)
            #expect(store.refreshCount == 1)
            response.value = .failure(.offline)
            await store.refresh()
            #expect(store.refreshCount == 2)
            store.clear()
            await store.refresh()
            #expect(store.refreshCount == 2)
        }
    }
}
