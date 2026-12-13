import ABSCore
import Foundation
import Testing

@testable import ABSAppModel
@testable import Audiobookshelf

/// Real session/model/controller, generated EPUB and the real activation fence. No injected
/// permission API in production. AccountManager's actual expiry/switch producers have separate tests.
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct EPUBReaderSessionPreparationTests {
    private struct Fetcher: EbookFileFetching {
        let bytes: Data
        func downloadEbook(itemID: String, fileIno: String?, to destination: URL, maxBytes: Int) async throws {
            try bytes.write(to: destination)
        }
    }

    @MainActor private final class Harness {
        let root: URL
        let fence: ActivationFence
        let identity: SessionIdentity
        let model: ReaderContainerModel
        let session: EPUBReaderSession
        let fixture: EPUBFollowAlongFixture
        let payload: ReaderSettingsPayload

        init(proof: Bool = true, unsupported: Bool = false) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let fence = ActivationFence()
            fence.setReaderIdentity(UUID())
            let identity = SessionIdentity(connectionID: UUID(), userID: "generated-reader")
            let request = EbookFileRequest(
                connectionID: identity.connectionID, itemID: "generated-book", fileIno: nil,
                fileExtension: "epub", version: "generated-v1")
            let source = proof ? ReaderContentSource(
                request: request, account: identity, activation: fence.readerActivation(), sessionID: 1) : nil
            let body = unsupported ? "<p hidden=\"hidden\">Unsupported</p>"
                : String(repeating: "<p>Original generated Unicode 😀 cafe\u{301} prose.</p>", count: 50)
            let model = ReaderContainerModel(
                request: request, kind: .epub,
                loader: EbookFileLoader(directory: root, fetcher: Fetcher(bytes: TinyEPUB.data(chapterBody: body))),
                progress: nil, serverProgress: nil, derivedContentSource: source)
            await model.load()
            guard case .epub(let url) = model.display else { throw URLError(.fileDoesNotExist) }
            let payload = ReaderSettingsPayload(
                settings: ReaderSettings(margins: 10), resolvedAppearance: .light, layout: .single)
            let key = EPUBLocationsKey(
                connectionID: request.connectionID, itemID: request.itemID,
                ebookFileIno: "\u{0}\(request.version)")
            await ReaderCaches.locations.store("[\"epubcfi(/6/2!/4/2/1:0)\"]", for: key)
            let session = EPUBReaderSession(model: model, fileURL: url, payload: payload)
            let fixture = try EPUBFollowAlongFixture(readerController: session.controller)
            self.root = root
            self.fence = fence
            self.identity = identity
            self.model = model
            self.session = session
            self.fixture = fixture
            self.payload = payload
            do {
                try await fixture.wait("actual session open") { session.isReadyForPreparation && model.location != nil }
                _ = try await fixture.js("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return {}")
            } catch {
                close()
                throw error
            }
        }

        func close() {
            session.close()
            fixture.close()
            model.releaseFile()
            try? FileManager.default.removeItem(at: root)
        }

        func finish() async throws {
            try await fixture.wait("session preparation completion") { !self.session.isPreparing }
        }

        func hold() async throws {
            _ = try await fixture.js(EPUBSectionPreparationTests.holdRealPreparation)
            session.prepareSection()
            for _ in 0..<100 {
                if try await fixture.js("return { held: !!window.finishPreparation }")["held"] as? Bool == true {
                    let held = try await fixture.js("return window.heldPreparation")
                    try #require(held["status"] as? String == "prepared")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw EPUBFollowAlongFixture.Failure.timeout("real extractor delivery hold")
        }
    }

    @Test func explicitConsumerAdmitsHistoricalTextWithoutProgressAndHidesAfterRevocation() async throws {
        let h = try await Harness()
        defer { h.close() }
        #expect(h.session.preparedSectionText == nil)
        #expect(!h.session.isPreparationPresented)
        let location = h.model.location
        let relocations = h.fixture.relocationCount
        h.session.prepareSection()
        try await h.finish()
        #expect(h.session.preparationStatus == .prepared)
        #expect(h.session.preparedSectionText?.contains("cafe\u{301}") == true)
        #expect(h.model.location == location)
        #expect(h.fixture.relocationCount == relocations)
        h.fence.setReaderIdentity(nil)
        #expect(h.session.preparedSectionText == nil)
        #expect(h.session.preparationDisplayStatus == .sourceDenied)
    }

    @Test(arguments: [false, true])
    func denialIsExplicitAndOrdinaryReadingRemains(proof: Bool) async throws {
        let h = try await Harness(proof: proof, unsupported: proof)
        defer { h.close() }
        h.session.prepareSection()
        try await h.finish()
        #expect(h.session.preparationStatus == (proof ? .contentUnsupported : .sourceDenied))
        #expect(h.session.isPreparationPresented)
        #expect(h.session.preparedSectionText == nil)
        #expect(h.session.isReadyForPreparation)
        if case .epub = h.model.display {} else { Issue.record("Derived denial tore down ordinary reader") }
    }

    @Test(arguments: ["expiry", "switch", "replacement", "release"])
    func heldRealResultCannotAdoptNewSourceOrSurviveRetirement(control: String) async throws {
        let h = try await Harness()
        defer { h.close() }
        let origin = try #require(h.model.derivedContentSource)
        try await h.hold()
        switch control {
        case "expiry": h.fence.setReaderIdentity(nil)
        case "switch": h.fence.revoke()
        case "release": h.model.releaseFile()
        default:
            let next = ReaderContentSource(
                request: h.model.request, account: h.identity,
                activation: h.fence.readerActivation(), sessionID: 1)
            h.model.bindDerivedContentSource(next)
            #expect(h.model.derivedContentSource !== origin)
        }
        _ = try await h.fixture.js("window.finishPreparation(); return {}")
        try await h.finish()
        #expect(h.session.preparedSectionText == nil)
        #expect(h.session.preparationStatus == .sourceDenied)
        #expect(!h.model.admitsDerivedContent(from: origin))
    }

    @Test func cancelledCallerGetsBusyRatherThanContentUnsupportedUntilRealJSReply() async throws {
        let h = try await Harness()
        defer { h.close() }
        try await h.hold()
        h.session.cancelPreparation()
        #expect(h.session.preparationStatus == .cancelled)
        h.session.prepareSection()
        try await h.finish()
        #expect(h.session.preparationStatus == .busy)
        #expect(h.session.preparedSectionText == nil)
        _ = try await h.fixture.js("window.finishPreparation(); return {}")
    }

    @Test(arguments: ["relocation", "settings", "close"])
    func ordinaryLifecycleCancelsHeldConsumer(control: String) async throws {
        let h = try await Harness()
        defer { h.close() }
        try await h.hold()
        let location = h.model.location
        if control == "relocation" {
            try await h.session.controller.send(EPUBBridgeCommand.next.jsonData())
            try await h.fixture.wait("ordinary relocation") { h.model.location != location }
        } else if control == "settings" {
            h.session.apply(ReaderSettingsPayload(
                settings: ReaderSettings(fontScale: 125, margins: 15), resolvedAppearance: .light, layout: .single))
        } else {
            h.session.close()
        }
        #expect(!h.session.isPreparing)
        #expect(h.session.preparedSectionText == nil)
        #expect(h.session.preparationStatus == .cancelled)
        if control == "close" { #expect(h.session.isClosed) }
        else { _ = try await h.fixture.js("window.finishPreparation(); return {}") }
    }
}
