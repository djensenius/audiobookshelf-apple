import ABSAPI
import ABSAppModel
import ABSCore
import ABSDownloads
import ABSPlayback
import AVFoundation
import Foundation
import Testing

@testable import Audiobookshelf

/// The fixture server's replies decode through the production endpoints, so a model change that
/// breaks a fixture fails here rather than in a UI test (docs/testing/ui-tests.md).
/// Serialized: ``FixtureServer/environment()`` empties the fixture cover cache another test loads into.
@MainActor @Suite(.serialized)
struct FixtureServerTests {
    private let client: APIClient

    init() throws {
        client = APIClient(
            configuration: try APIClientConfiguration(baseURL: URL(string: FixtureServer.address)!),
            tokenProvider: FixedTokens(), sessionConfiguration: FixtureServer.sessionConfiguration())
    }

    @Test func validatesAndSignsIn() async throws {
        let validator = ServerValidator(sessionConfiguration: FixtureServer.sessionConfiguration)
        let server = try await validator.validate(address: FixtureServer.address)
        let login = try await validator.login(to: server, username: "fixture", password: "fixture")
        #expect(login.response.user.username == "fixture")
        #expect(login.response.userDefaultLibraryId == SampleLibrary.libraryID)
        let authorized = try await validator.authorize(with: client)
        #expect(authorized.response.user.id == login.response.user.id)
        #expect(try await client.send(AuthEndpoints.ping()).success)
        _ = try await client.send(UserEndpoints.me())
    }

    @Test func servesTheSampleLibrary() async throws {
        let libraries = try await client.send(LibraryEndpoints.libraries()).libraries
        #expect(libraries.map(\.id) == [SampleLibrary.libraryID])
        let library = try await client.send(LibraryEndpoints.library(id: SampleLibrary.libraryID))
        #expect(library.filterData.authors.count == 5)

        let shelves = try await client.send(LibraryEndpoints.personalized(libraryID: SampleLibrary.libraryID))
        #expect(
            shelves.elements.map(\.id) == ["continue-listening", "recently-added", "recent-series", "newest-authors"])
        #expect(shelves.elements.allSatisfy { $0.total ?? 0 > 0 })

        let items = try await client.send(LibraryEndpoints.items(libraryID: SampleLibrary.libraryID))
        #expect(items.results.map(\.id) == SampleLibrary.books.map(\.id))
        #expect(items.results.map(\.book?.metadata.title) == SampleLibrary.books.map(\.book?.metadata.title))
        #expect(items.rawCount == items.results.count)
    }

    @Test func searchesTheFixtureCorpus() async throws {
        let endpoint = LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: " PrIdE ")
        let result = try await client.send(endpoint)
        let book = try #require(result.books.first)
        #expect(result.books.map(\.id) == ["li_pride"])
        #expect(book.book?.metadata.title == "Pride and Prejudice")
        #expect(book.book?.metadata.authors?.map(\.name) == ["Jane Austen"])
        #expect(book.book?.tracks?.count == 1)
        #expect(book.libraryFiles?.map(\.ino) == ["11"])
        #expect(result.authors.isEmpty && result.series.isEmpty)
        #expect(SearchResultGroups(result).rows(.books).map(\.route) == [.item(id: "li_pride")])
        let reply = FixtureServer.reply(
            method: "GET", path: endpoint.path, query: endpoint.query)
        let raw = try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        #expect(Set(raw.keys) == ["book", "series", "authors", "narrators", "tags", "genres"])
        let rows = try #require(raw["book"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(Set(try #require(rows.first).keys) == ["libraryItem"])
        let item = try #require(rows.first?["libraryItem"] as? [String: Any])
        #expect(item["libraryFiles"] != nil && item["lastScan"] != nil && item["scanVersion"] != nil)

        let limited = try await client.send(
            LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "a", limit: 1))
        #expect(limited.books.map(\.id) == ["li_pride"])
        #expect(limited.authors.count == 1)
        let defaultLimit = try await client.send(
            LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "a", limit: 0))
        #expect(defaultLimit.authors.count > 1)
        let authorsEndpoint = LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "a", limit: 0)
        let authorsReply = FixtureServer.reply(method: "GET", path: authorsEndpoint.path, query: authorsEndpoint.query)
        let authorsRaw = try #require(JSONSerialization.jsonObject(with: authorsReply.body) as? [String: Any])
        let authorRows = try #require(authorsRaw["authors"] as? [[String: Any]])
        #expect(authorRows.count == defaultLimit.authors.count)
        for row in authorRows {
            #expect(
                Set(row.keys) == [
                    "id", "asin", "name", "description", "imagePath", "libraryId", "addedAt", "updatedAt", "numBooks",
                ])
            #expect(row["asin"] is NSNull && row["description"] is NSNull)
        }
        let decodedAuthors = try authorRows.map {
            try JSONDecoder().decode(Author.self, from: JSONSerialization.data(withJSONObject: $0))
        }
        #expect(decodedAuthors == defaultLimit.authors)
        let none = try await client.send(
            LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "not-a-fixture-match"))
        #expect(SearchResultGroups(none).isEmpty)
        let narrator = try await client.send(
            LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "LibriVox Volunteers"))
        #expect(narrator.narrators.map(\.name) == ["LibriVox Volunteers"])
        #expect(narrator.narrators.map(\.count) == [8])

        let path = "/api/libraries/\(SampleLibrary.libraryID)/search"
        #expect(FixtureServer.reply(method: "GET", path: path).status == 400)
        #expect(FixtureServer.reply(method: "GET", path: path, query: [.init(name: "q", value: "")]).status == 400)
        #expect(FixtureServer.reply(method: "POST", path: path).status == 404)
        #expect(FixtureServer.reply(method: "GET", path: "/api/libraries/unknown/search").status == 404)
    }

    @Test func searchableAuthorsHaveDetailsAndFilteredBooks() async throws {
        let expected = [
            "aut_austen": ["li_pride", "li_emma"],
            "aut_shelley": ["li_frankenstein"],
            "aut_burroughs": ["li_barsoom_1", "li_barsoom_2", "li_barsoom_3"],
            "aut_doyle": ["li_sherlock"],
        ]
        let search = try await client.send(
            LibraryEndpoints.search(libraryID: SampleLibrary.libraryID, query: "a"))
        #expect(Set(search.authors.map(\.id)) == Set(expected.keys))
        for author in search.authors {
            let detail = try await client.send(AuthorEndpoints.author(id: author.id))
            #expect(detail.author.id == author.id && detail.author.name == author.name)
            #expect(detail.author.asin == nil && detail.author.description == nil)
            #expect(detail.libraryItems.map(\.id) == expected[author.id])
            let query = LibraryQuery(filter: .authors(id: author.id))
            let page = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
            #expect(page.results.map(\.id) == expected[author.id])
            #expect(page.total == expected[author.id]?.count)
            if author.id == "aut_burroughs" {
                #expect(detail.series.map(\.id) == ["ser_barsoom"])
                #expect(detail.series.first?.items.map(\.id) == expected[author.id])
                #expect(detail.series.first?.items.compactMap(\.series?.sequence) == ["1", "2", "3"])
            } else {
                #expect(detail.series.isEmpty)
            }
        }
        let second = LibraryQuery(filter: .authors(id: "aut_austen"), page: 1, limit: 1)
        let page = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: second)
        #expect(page.results.map(\.id) == ["li_emma"])
        #expect(page.total == 2)
        await #expect(throws: APIError.notFound) { try await client.send(AuthorEndpoints.author(id: "aut_unknown")) }
    }

    @Test func authorBooksWithZeroLimitAreUnlimited() async throws {
        let query = LibraryQuery(filter: .authors(id: "aut_austen"), page: 1, limit: 0)
        let page = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        #expect(page.results.map(\.id) == ["li_pride", "li_emma"])
        #expect(page.total == 2)
        #expect(page.limit == 0)
        #expect(page.page == 1)
        let endpoint = LibraryEndpoints.items(libraryID: SampleLibrary.libraryID, query: query)
        let reply = FixtureServer.reply(method: "GET", path: endpoint.path, query: endpoint.query)
        let raw = try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        #expect(raw["limit"] as? Int == 0)
    }

    @Test func authorBooksSortByTitleBeforePaging() async throws {
        var query = AuthorsPresentation.booksQuery
        query.filter = .authors(id: "aut_austen")
        let ascending = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        #expect(ascending.results.map(\.id) == ["li_emma", "li_pride"])
        query.limit = 1
        query.page = 0
        let first = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        query.page = 1
        let second = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        #expect(first.results.map(\.id) == ["li_emma"])
        #expect(second.results.map(\.id) == ["li_pride"])
        #expect(first.total == 2 && second.total == 2)

        query.descending = true
        query.page = 0
        let descendingFirst = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        query.page = 1
        let descendingSecond = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: query)
        #expect(descendingFirst.results.map(\.id) == ["li_pride"])
        #expect(descendingSecond.results.map(\.id) == ["li_emma"])
        #expect(descendingFirst.total == 2 && descendingSecond.total == 2)

        let endpoint = LibraryEndpoints.items(libraryID: SampleLibrary.libraryID, query: query)
        let reply = FixtureServer.reply(method: "GET", path: endpoint.path, query: endpoint.query)
        let raw = try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        #expect(raw["sortBy"] as? String == LibrarySortKey.title.rawValue)
        #expect(raw["sortDesc"] as? Bool == true)
    }

    /// The Series screen's first page, queried as `ItemListModel.series` does.
    @Test func servesTheSampleSeries() async throws {
        let query = LibraryQuery(sort: "name", descending: false, page: 0, limit: 20)
        let page = try await client.seriesPage(libraryID: SampleLibrary.libraryID, query: query)
        #expect(page.results.map(\.id) == ["ser_barsoom"])
        #expect(page.rawCount == page.results.count)
        #expect(page.total == 1)
        let barsoom = try #require(page.results.first)
        let books = [SampleLibrary.princessOfMars, SampleLibrary.godsOfMars, SampleLibrary.warlordOfMars]
        #expect(barsoom.books?.map(\.id) == books.map(\.id))
        #expect(barsoom.books?.map(\.book?.metadata.title) == books.map(\.book?.metadata.title))
        let summary = SeriesSummary(series: barsoom)
        #expect(summary.name == "Barsoom")
        #expect(summary.covers.count == books.count)
    }

    /// *Barsoom*'s screen, loaded as `SeriesDetailModel.load()` does: the series, then its books from the items
    /// list with the series filter, in series order. Another series has neither.
    @Test(arguments: [false, true])
    func servesTheSampleSeriesDetail(collapseSeries: Bool) async throws {
        let response = try await client.seriesDetail(id: "ser_barsoom")
        #expect(response.series.name == "Barsoom")
        #expect(response.series.libraryId == SampleLibrary.libraryID)
        let books = [SampleLibrary.princessOfMars, SampleLibrary.godsOfMars, SampleLibrary.warlordOfMars]
        #expect(response.progress?.libraryItemIds == books.map(\.id))
        let model = SeriesDetailModel(
            seriesID: "ser_barsoom", libraryID: SampleLibrary.libraryID, collapseSeries: collapseSeries,
            service: client, cache: ProgressCache())
        let page = try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: model.booksQuery)
        #expect(page.results.map(\.id) == books.map(\.id))
        #expect(page.results.map(\.book?.metadata.title) == books.map(\.book?.metadata.title))
        #expect(page.rawCount == page.results.count)

        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.detail?.books.map(\.id) == books.map(\.id))
        #expect(model.detail?.books.map(\.sequence) == ["1", "2", "3"])

        // The Library's "no series" filter is a series filter too, but not a series: it gets the whole page.
        let noSeries = try await client.filteredBooksPage(
            libraryID: SampleLibrary.libraryID, query: LibraryQuery(filter: .noSeries))
        #expect(noSeries.results.map(\.id) == SampleLibrary.books.map(\.id))

        await #expect(throws: APIError.notFound) { try await client.seriesDetail(id: "ser_unknown") }
        let unknown = LibraryQuery(filter: .series(id: "ser_unknown"))
        await #expect(throws: APIError.notFound) {
            try await client.filteredBooksPage(libraryID: SampleLibrary.libraryID, query: unknown)
        }
    }

    @Test func servesAnItemAndItsCover() async throws {
        let item = try await client.send(ItemEndpoints.item(id: SampleLibrary.prideAndPrejudice.id))
        #expect(item.book?.metadata.title == "Pride and Prejudice")
        #expect(item.book?.metadata.authors?.map(\.name) == ["Jane Austen"])

        let session = URLSession(configuration: FixtureServer.sessionConfiguration())
        let url = URL(string: "\(FixtureServer.address)/api/items/li_pride/cover?width=400")!
        let (data, response) = try await session.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    /// Every item with a cover has its own (`scripts/fixture-covers.swift`); any other item gets the
    /// shared placeholder, and the item without a cover keeps none.
    @Test func servesEachItemItsOwnCover() throws {
        let covered = SampleLibrary.books.filter { $0.media?.coverPath != nil }.map(\.id)
        #expect(covered.count == 7)
        #expect(!covered.contains("li_nocover"))
        var bodies = Set<Data>()
        for id in covered {
            let path = "/api/items/\(id)/cover"
            #expect(FixtureServer.resource(method: "GET", path: path)?.name == "fixture-cover-\(id)")
            let reply = FixtureServer.reply(method: "GET", path: path)
            #expect(reply.status == 200)
            #expect(reply.contentType == "image/png")
            let url = try #require(Bundle.main.url(forResource: "fixture-cover-\(id)", withExtension: "png"))
            #expect(reply.body == (try Data(contentsOf: url)))
            #expect(reply.body.count < 60_000)
            bodies.insert(reply.body)
        }
        #expect(bodies.count == covered.count)

        let unknown = "/api/items/li_unknown/cover"
        #expect(FixtureServer.resource(method: "GET", path: unknown)?.name == "fixture-cover")
        let fallback = try #require(Bundle.main.url(forResource: "fixture-cover", withExtension: "png"))
        #expect(FixtureServer.reply(method: "GET", path: unknown).body == (try Data(contentsOf: fallback)))
    }

    /// Connect's first `/status` check, and the add-server flow's, go through the fixture
    /// launch's injected session rather than the real network.
    @Test(arguments: [false, true])
    func connectFlowValidatesThroughTheFixtureSession(addingServer: Bool) async throws {
        let environment = FixtureServer.environment()
        let accounts = try #require(environment.accounts)
        let model = ConnectFlowView.model(
            accounts: accounts, lifecycle: addingServer ? environment.lifecycle : nil,
            localNetwork: PreviewLocalNetworkAccess())
        #expect(model.phase == .address)
        model.address = FixtureServer.address
        await model.submitAddress()
        #expect(model.failure == nil)
        #expect(model.phase == .login)
    }

    /// A fixture launch has a download stack of its own, in the temporary directory, emptied on
    /// every launch, so Downloads shows its own content and never the app's real downloads.
    @Test func hasItsOwnEmptyDownloadStack() throws {
        let leftover = FixtureServer.downloadsDirectory.appending(path: "leftover")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        let environment = FixtureServer.environment()
        #expect(environment.downloads != nil)
        #expect(environment.accounts != nil)
        #expect(!environment.transcription.isAvailable)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FixtureServer.downloadsDirectory.path.hasPrefix(URL.temporaryDirectory.path))
    }

    /// Every part of a fixture transfer, the redirect check and both sessions, goes through
    /// ``FixtureURLProtocol`` and never the network: the fixture host doesn't resolve.
    @Test func downloadsNeverLeaveTheFixtureServer() async throws {
        let request = URLRequest(url: URL(string: FixtureServer.address + "/api/items/li_pride/file/1/download")!)
        let checked = try await FixtureServer.downloadPreflight.check(request)
        #expect(checked.url == request.url)
        final class Delegate: NSObject, URLSessionDelegate {}
        for factory in [FixtureServer.downloadSession, FixtureServer.foregroundDownloadSession] {
            let session = try #require(factory(Delegate()) as? URLSession)
            defer { session.invalidateAndCancel() }
            #expect(session.configuration.protocolClasses?.first == FixtureURLProtocol.self)
        }
    }

    /// Fixture covers load without the network monitor and cache only in the fixture directory.
    @Test func loadsCoversIntoTheirOwnCacheWithoutTheNetworkMonitor() async throws {
        let source = FixtureServer.coverSource()
        #expect(source.directory == FixtureServer.coverDirectory)
        #expect(source.isOnline?() == true)
        let services = ImageServices(accounts: nil, covers: source)
        let key = try await coverKey(in: services)
        _ = try await services.pipeline.image(for: key, pixelBox: PixelBox(width: 8, height: 8))
        #expect(!files(in: FixtureServer.coverDirectory).isEmpty)
        #expect(files(in: CoverFileStore.defaultDirectory()).allSatisfy { !$0.path.contains(key.serverID.uuidString) })
    }

    /// The cover source's gate, not the network monitor, decides whether a cover may load.
    @Test func coverLoadsFollowTheSourcesOnlineGate() async throws {
        let directory = URL.temporaryDirectory.appending(path: "FixtureServerTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = ImageServices(
            accounts: nil,
            covers: CoverSource(
                sessionConfiguration: FixtureServer.fixtureConfiguration(.ephemeral), directory: directory,
                isOnline: { false }))
        let key = try await coverKey(in: services)
        await #expect(throws: ImagePipelineError.offline) {
            _ = try await services.pipeline.image(for: key, pixelBox: PixelBox(width: 8, height: 8))
        }
    }

    /// A fixture cover's key, with the fixture server's request builder set for a new server.
    private func coverKey(in services: ImageServices) async throws -> ImageKey {
        let server = UUID()
        let configuration = try APIClientConfiguration(baseURL: URL(string: FixtureServer.address)!)
        await services.pipeline.setRequestBuilder(MediaURLBuilder(configuration: configuration), for: server)
        return ImageKey(serverID: server, kind: .itemCover, entityID: "li_pride", updatedAt: 10)
    }

    private func files(in directory: URL) -> [URL] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        return (enumerator?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
    }

    /// A fixture download of *Pride and Prejudice*'s track, at the path the download planner builds from the item,
    /// is answered with the bundled audio, with the type and length a download checks.
    @Test func answersATrackDownloadWithTheAudio() async throws {
        let item = try await client.send(ItemEndpoints.item(id: SampleLibrary.prideAndPrejudice.id))
        let file = try #require(item.book?.audioFiles?.first)
        let path = DownloadRequests.filePath(itemID: item.id, ino: file.ino)
        let request = try DownloadRequests.request(
            path: path, configuration: try APIClientConfiguration(baseURL: URL(string: FixtureServer.address)!),
            accessToken: "fixture-access-token")
        let session = URLSession(configuration: FixtureServer.fixtureConfiguration(.ephemeral))
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        let audio = try #require(Bundle.main.url(forResource: "fixture-silence", withExtension: "m4a"))
        #expect(http.statusCode == 200)
        #expect(http.mimeType == "audio/mp4")
        #expect(http.expectedContentLength == Int64(data.count))
        #expect(data == (try Data(contentsOf: audio)))
        // The planned size, which the download checks the file against.
        #expect(file.metadata?.size == data.count)
    }

    @Test func answersAMissingFixtureWithNotFound() async throws {
        await #expect(throws: APIError.notFound) {
            try await client.send(ItemEndpoints.item(id: "li_emma"))
        }
        #expect(FixtureServer.reply(method: "GET", path: "/api/unknown") == .notFound)
        #expect(FixtureServer.reply(method: "DELETE", path: "/api/me") == .notFound)
    }

    @Test func leavesOtherHostsAlone() {
        let other = URLRequest(url: URL(string: "https://abs.example.com/status")!)
        #expect(!FixtureURLProtocol.canInit(with: other))
        #expect(
            URLSessionConfiguration.absConnection().protocolClasses?.contains { $0 == FixtureURLProtocol.self } != true)
    }

    /// Pride and Prejudice plays (#46): each `/play` opens a new session, which a lookup, `/sync`
    /// and `/close` accept, and its direct-play track resolves to the bundled silent audio.
    @Test func playsTheSampleBookFromTheBundledAudio() async throws {
        let services = AccountPlaybackServices(
            serverConnectionID: UUID(), client: client, features: ServerFeatures(version: ServerVersion(2, 26, 0)),
            deviceIdentifiers: FixtureDevice(), trackURLOverride: { FixtureServer.trackURL($0) })

        let session = try await services.startSession(itemID: SampleLibrary.prideAndPrejudice.id, episodeID: nil)
        let next = try await services.startSession(itemID: SampleLibrary.prideAndPrejudice.id, episodeID: nil)
        #expect(session.id != FixtureServer.sessionPlaceholder)
        #expect(next.id != session.id)
        #expect(session.playMethod == .directPlay)
        #expect(session.displayTitle == "Pride and Prejudice")
        #expect(session.chapters.last?.end == session.duration)
        #expect(try await client.send(SessionEndpoints.openSession(id: session.id)).id == session.id)
        #expect(await services.sessionStatus(id: session.id) == .alive)
        let report = try #require(PlaybackSyncReport(currentTime: 5, timeListened: 5, duration: 60))
        try await services.syncSession(id: session.id, report: report)
        try await services.closeSession(id: session.id, report: nil)

        let stream = try await services.resolveStream(for: session)
        let audio = try #require(Bundle.main.url(forResource: "fixture-silence", withExtension: "m4a"))
        #expect(stream.plan.kind == .directPlay)
        #expect(stream.urls == [audio])
        let size = try #require(try audio.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size < 50_000)
        let asset = AVURLAsset(url: audio)
        #expect(try await asset.load(.isPlayable))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - session.duration) < 0.5)
    }

    /// Only a fixture session's direct-play track plays the bundled audio: another server's track,
    /// an HLS playlist and other fixture paths are left alone, and only a fixture launch's scopes
    /// get the override.
    @Test func redirectsOnlyFixtureDirectPlayTracks() throws {
        let fixtureTrack = try #require(URL(string: "\(FixtureServer.address)/public/session/s1/track/1"))
        let others = [
            "https://abs.example.com/public/session/s1/track/1", "\(FixtureServer.address)/hls/s1/output.m3u8",
            "\(FixtureServer.address)/api/items/li_pride/file/11",
        ].compactMap { URL(string: $0) }
        #expect(others.count == 3)
        #expect(others.map { FixtureServer.trackURL($0) } == others)
        #expect(FixtureServer.trackURL(fixtureTrack).isFileURL)

        let override = try #require(AppPlayback.fixtureTrackURL(arguments: [FixtureServer.launchArgument]))
        #expect(override(fixtureTrack) == FixtureServer.trackURL(fixtureTrack))
        let hasOverrideWithoutTheArgument = AppPlayback.fixtureTrackURL(arguments: []) != nil
        #expect(!hasOverrideWithoutTheArgument)
        // The test host isn't a fixture launch, so its scopes play the server's URLs.
        let environment = FixtureServer.environment()
        let request = PlaybackScopeRequest(
            connectionID: UUID(), client: nil, features: nil, deviceIdentifiers: environment.deviceIdentifiers,
            writer: try #require(environment.localProgress))
        let configuration = AppPlayback.configuration(
            for: request, settings: environment.settings,
            policy: NetworkPolicy(monitor: NetworkMonitor(), settings: environment.settings),
            engine: AudioEngine(audioSession: nil), mediaLeases: nil)
        let hasOverride = configuration.trackURLOverride != nil
        #expect(!hasOverride)
    }

    /// `-ABSStallDownloads` stalls only a track's download, so the queue stays up for UI tests (#685).
    @Test func readsTheStallDownloadsArgument() {
        let download = "/api/items/li_pride/file/11/download"
        let arguments = [FixtureServer.launchArgument, FixtureServer.stallDownloadsArgument]
        #expect(FixtureServer.stalls(method: "GET", path: download, arguments: arguments))
        #expect(!FixtureServer.stalls(method: "GET", path: download, arguments: [FixtureServer.launchArgument]))
        #expect(!FixtureServer.stalls(method: "GET", path: "/api/items/li_pride", arguments: arguments))
        #expect(!FixtureServer.stalls(method: "POST", path: download, arguments: arguments))
    }

    /// `-ABSTheme <theme>` picks a fixture launch's theme (#641); anything else leaves it alone.
    @Test func readsTheThemeArgument() {
        let argument = FixtureServer.themeArgument
        #expect(FixtureServer.theme(arguments: [FixtureServer.launchArgument, argument, "dark"]) == .dark)
        #expect(FixtureServer.theme(arguments: [argument, "black"]) == .black)
        #expect(FixtureServer.theme(arguments: [argument, "sepia"]) == nil)
        #expect(FixtureServer.theme(arguments: [argument]) == nil)
        #expect(FixtureServer.theme(arguments: [FixtureServer.launchArgument]) == nil)
        // The test host has no theme argument, so its fixture settings keep the default.
        #expect(FixtureServer.environment().settings.theme == AppSettings.Default.theme)
    }
}

/// A fixed device identifier for fixture sessions.
private struct FixtureDevice: DeviceIdentifying {
    func deviceIdentifier() async -> String { "fixture-device" }
}

/// The fixture server accepts any token.
private struct FixedTokens: TokenProvider {
    func tokens() async -> AuthTokens? { AuthTokens(accessToken: "fixture-access-token", refreshToken: "r") }
    func replaceTokens(expected: AuthTokens, with new: AuthTokens) async -> Bool { false }
    func expireSession(ifCurrent rejected: AuthTokens) async -> Bool { false }
}
