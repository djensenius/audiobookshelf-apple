import ABSCore
import Foundation
import Testing

@testable import ABSAppModel
@testable import Audiobookshelf

/// Real session/model/controller, generated EPUB and the real activation fence. No injected
/// permission API in production. AccountManager's actual expiry/switch producers have separate tests.
// Share the serialized foreground-window owner and its two-minute bound.
@MainActor
extension EPUBFollowAlongTests {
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

        init(
            proof: Bool = true, unsupported: Bool = false, cachedLocations: Bool = true,
            beforeOpen: String? = nil, chapterBody: String? = nil, initialBookEpoch: UInt64 = 0
        ) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let fence = ActivationFence()
            fence.setReaderIdentity(UUID())
            let identity = SessionIdentity(connectionID: UUID(), userID: "generated-reader")
            let request = EbookFileRequest(
                connectionID: identity.connectionID, itemID: "generated-book", fileIno: nil,
                fileExtension: "epub", version: "generated-v1")
            let source =
                proof
                ? ReaderContentSource(
                    request: request, account: identity, activation: fence.readerActivation(), sessionID: 1) : nil
            let body =
                chapterBody
                ?? (unsupported
                    ? "<p hidden=\"hidden\">Unsupported</p>"
                    : String(repeating: "<p>Original generated Unicode 😀 cafe\u{301} prose.</p>", count: 50))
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
            if cachedLocations { await ReaderCaches.locations.store("[\"epubcfi(/6/2!/4/2/1:0)\"]", for: key) }
            let session = EPUBReaderSession(
                model: model, fileURL: url, payload: payload, initialBookEpoch: initialBookEpoch)
            let receive = session.controller.onEvent
            var ready: Data?
            if beforeOpen != nil {
                session.controller.onEvent = { data in
                    let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    if event?["type"] as? String == "ready" { ready = data } else { receive(data) }
                }
            }
            let fixture = try EPUBFollowAlongFixture(readerController: session.controller)
            self.root = root
            self.fence = fence
            self.identity = identity
            self.model = model
            self.session = session
            self.fixture = fixture
            do {
                if let beforeOpen {
                    try await fixture.wait("reader bootstrap before actual session open") { ready != nil }
                    _ = try await fixture.js(beforeOpen)
                    receive(try #require(ready))
                }
                try await fixture.wait("actual session open") { session.isReadyForPreparation && model.location != nil }
                _ = try await fixture.js(
                    "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return {}")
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
            _ = try await fixture.js(EPUBFollowAlongTests.holdRealPreparation)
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
            h.session.apply(
                ReaderSettingsPayload(
                    settings: ReaderSettings(fontScale: 125, margins: 15), resolvedAppearance: .light, layout: .single))
        } else {
            h.session.close()
        }
        #expect(!h.session.isPreparing)
        #expect(h.session.preparedSectionText == nil)
        #expect(h.session.preparationStatus == .cancelled)
        if control == "close" {
            #expect(h.session.isClosed)
            #expect(!h.session.isPreparationPresented)
        } else {
            #expect(h.session.isPreparationPresented)
            _ = try await h.fixture.js("window.finishPreparation(); return {}")
        }
    }

    @Test(arguments: [false, true])
    func uncachedLocationsReadyRefinesProgressWithoutCancellingSameCFI(inFlight: Bool) async throws {
        // Hold only the real locations job's start, not rAF or extraction. Release executes the
        // actual generateLocations -> locationsReady -> postCurrentLocation production path.
        let h = try await Harness(
            cachedLocations: false,
            beforeOpen: """
                const render = window.ePub.Book.prototype.renderTo
                window.ePub.Book.prototype.renderTo = function (...args) {
                  const generate = this.locations.generate, locations = this.locations
                  locations.generate = (...input) => new Promise((resolve, reject) => {
                    window.finishLocations = () => generate.apply(locations, input).then(resolve, reject)
                  })
                  return render.apply(this, args)
                }
                return {}
                """)
        defer { h.close() }
        let cfi = h.model.location
        #expect(h.fixture.locationsReadyCount == 0)
        #expect(h.model.progress == 0)
        if inFlight { try await h.hold() } else { h.session.prepareSection(); try await h.finish() }
        let receiptCheck = """
            const r = window.heldPreparation
            return { current: absReader.preparationCurrent(r.requestID, r.rendererEpoch, r.openGeneration) }
            """
        if inFlight {
            #expect(
                try await h.fixture.js(receiptCheck)["current"] as? Bool == true, "Valid before locations generation")
        }
        _ = try await h.fixture.js("window.finishLocations(); return {}")
        try await h.fixture.wait("real locations ready and refined percentage") {
            h.fixture.locationsReadyCount == 1 && (h.model.progress ?? 0) > 0
        }
        #expect(h.model.location == cfi)
        if inFlight {
            #expect(h.session.isPreparing)
            #expect(try await h.fixture.js(receiptCheck)["current"] as? Bool == true)
            _ = try await h.fixture.js("window.finishPreparation(); return {}")
            try await h.finish()
        }
        #expect(h.session.preparationStatus == .prepared)
        #expect(h.session.isPreparationPresented)
        #expect(h.session.preparedSectionText != nil)
        #expect(h.session.preparedSectionParagraphs.count == 50)
        #expect(
            h.session.preparedSectionParagraphs.joined().utf16.elementsEqual(
                try #require(h.session.preparedSectionText).utf16))
        let progress = h.model.progress ?? 0
        try await h.session.controller.send(EPUBBridgeCommand.next.jsonData())
        try await h.fixture.wait("real page turn still updates ordinary progress") { h.model.location != cfi }
        #expect((h.model.progress ?? 0) > progress)
        #expect(h.session.preparedSectionText == nil)
        #expect(!h.session.isPreparationPresented)
    }

    @Test func sheetOwnershipAndLateDismissalDoNotCancelNewIntent() async throws {
        let h = try await Harness()
        defer { h.close() }
        h.session.showContents()
        h.session.prepareSection()
        #expect(h.session.sheet?.id == -1 && !h.session.isPreparing)
        h.session.sheet = nil
        h.session.prepareSection()
        try await h.finish()
        let old = try #require(h.session.sheet?.id)
        h.session.sheet = nil
        try await h.hold()
        h.session.dismissPreparation(intent: old)
        #expect(h.session.isPreparing)
        _ = try await h.fixture.js("window.finishPreparation(); return {}")
        try await h.finish()
        #expect(h.session.preparationStatus == .prepared && h.session.isPreparationPresented)
    }

    @Test(arguments: ["same", "reordered", "changed"])
    func supportedSectionCanPrepareAgainAfterSettingsChange(control: String) async throws {
        // Privileged real command/queue/relocation completion, not a replacement scheduler.
        let h = try await Harness(
            beforeOpen: """
                const render = ePub.Book.prototype.renderTo, handle = absReader.handle
                ePub.Book.prototype.renderTo = function (...args) {
                  return window.settingsRendition = render.apply(this, args)
                }
                window.settingsComplete = new Promise(resolve => {
                  absReader.handle = async function (command) {
                    if (command.type === 'open') window.initialThemeRules = command.settings.themeRules
                    if (command.type === 'applySettings' && \(control == "reordered")) {
                      const next = command.settings.themeRules
                      command.settings.themeRules = Object.fromEntries(Object.entries(window.initialThemeRules).reverse()
                        .map(([s, r]) => [s, Object.fromEntries(Object.keys(r).reverse().map(p => [p, next[s][p]]))]))
                    }
                    const result = handle.call(this, command)
                    if (command.type === 'applySettings') {
                      await result
                      const r = window.settingsRendition
                      await r.q.enqueue(() => {})
                      await new Promise(done => { r.once('relocated', done); r.reportLocation() })
                      resolve()
                    }
                    return result
                  }
                })
                return {}
                """)
        defer { h.close() }
        h.session.prepareSection()
        try await h.finish()
        h.session.apply(
            ReaderSettingsPayload(
                settings: ReaderSettings(theme: control == "changed" ? .sepia : .light, fontScale: 110, margins: 10),
                resolvedAppearance: .light, layout: .single))
        _ = try await h.fixture.js("await window.settingsComplete; return {}")
        h.session.prepareSection()
        try await h.finish()
        #expect(h.session.preparationStatus == (control == "changed" ? .contentUnsupported : .prepared))
        let style = try await h.fixture.js(
            "return { color: getComputedStyle(document.querySelector('iframe').contentDocument.body).color }")
        #expect(style["color"] as? String == (control == "changed" ? "rgb(91, 70, 54)" : "rgb(0, 0, 0)"))
    }

    @Test func liveNodeStartCFIResolutionDistinguishesExactAndContainingPageWithoutAutoNavigation() async throws {
        let h = try await Harness()
        defer { h.close() }
        // Opening and preparation never auto-pair or auto-navigate.
        #expect(h.session.pairCandidate == nil && h.session.currentMatchedCues.isEmpty)
        #expect(!(await h.session.navigateToAlignedCue(0)))
        var verified: [EPUBVerifiedCommandResult] = []
        var ledger = EPUBCommandLedger()
        let settings = try EPUBSettingsJSON(
            encoding: ReaderSettingsPayload(
                settings: ReaderSettings(margins: 10), resolvedAppearance: .light, layout: .single))
        let openCommand = EPUBBridgeCommand.open(
            url: URL(string: "absreader://book/test.epub")!, location: nil,
            locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#, settings: settings)
        let original = h.session.controller.onEvent
        h.session.controller.onEvent = { data in
            original(data)
            if case .commandLocationResult(let snapshot) = try? EPUBBridgeEvent.decode(data),
                let result = ledger.verify(snapshot)
            {
                verified.append(result)
            }
        }
        let beforeOpen = h.fixture.relocationCount
        let openContext = ledger.record(openCommand, purpose: .open)
        try await h.session.controller.send(openCommand.jsonData(context: openContext))
        try await h.fixture.wait("correlated open result") {
            verified.contains { $0.context.commandID == openContext.commandID }
                && h.fixture.relocationCount > beforeOpen
        }
        _ = try await h.fixture.js(
            "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return {}")
        let reopenedCFI = try #require(h.fixture.currentCFI)
        let prepared = try await h.session.controller.prepareSection(at: reopenedCFI)
        let segments = try #require(prepared.segments)
        #expect(segments.count >= 2)
        let receipt = EPUBSectionAlignmentMap.PreparedReceipt(
            requestID: try #require(prepared.requestID), rendererEpoch: try #require(prepared.rendererEpoch),
            openGeneration: try #require(prepared.openGeneration), locationCFI: reopenedCFI)
        guard
            case .ok(let topStart) = try await h.session.controller.resolvePreparedNodeStartCFI(
                receipt: receipt, segmentCFI: segments[0].cfi),
            case .ok(let midStart) = try await h.session.controller.resolvePreparedNodeStartCFI(
                receipt: receipt, segmentCFI: segments[1].cfi)
        else { Issue.record("Expected live node-start CFI resolution"); return }
        #expect(topStart != midStart && topStart.hasPrefix("epubcfi(") && midStart.hasPrefix("epubcfi("))
        #expect(
            try await h.session.controller.resolvePreparedNodeStartCFI(
                receipt: receipt, segmentCFI: "epubcfi(/6/2!/4/999/1:0)") == .unavailable)
        var resultsByTarget: [String: EPUBVerifiedCommandResult] = [:]
        for target in [topStart, midStart] {
            let command = EPUBBridgeCommand.display(target: target)
            let context = ledger.record(
                command, purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
            try await h.session.controller.send(command.jsonData(context: context))
            try await h.fixture.wait("verified display for \(context.commandID)") {
                verified.contains { $0.context.commandID == context.commandID }
            }
            resultsByTarget[target] = try #require(verified.first { $0.context.commandID == context.commandID })
        }
        let topResult = try #require(resultsByTarget[topStart])
        let midResult = try #require(resultsByTarget[midStart])
        #expect(topResult.explicitTargetCFI == topStart && topResult.containingPageTargetCFI == nil)
        #expect(midResult.explicitTargetCFI == nil && midResult.containingPageTargetCFI == midStart)
    }

    @Test func liveDOMMutationInvalidatesPreparedNodeStartCFIAsStale() async throws {
        let h = try await Harness()
        defer { h.close() }
        let cfi = try #require(h.fixture.currentCFI)
        let prepared = try await h.session.controller.prepareSection(at: cfi)
        let segment = try #require(prepared.segments?.first)
        let receipt = EPUBSectionAlignmentMap.PreparedReceipt(
            requestID: try #require(prepared.requestID), rendererEpoch: try #require(prepared.rendererEpoch),
            openGeneration: try #require(prepared.openGeneration), locationCFI: cfi)
        _ = try await h.fixture.js(
            "document.querySelector('iframe').contentDocument.querySelector('p').append('x'); return {}")
        #expect(
            try await h.session.controller.resolvePreparedNodeStartCFI(
                receipt: receipt, segmentCFI: segment.cfi) == .stale)
    }

    @Test func matchedPassageSeekGrantEnforcesOneUseReplayExhaustionForgedReceiptBusyAndOversize() async throws {
        let h = try await Harness(
            chapterBody: "<p>The lantern 😀 <em>meets cafe\u{301}</em> across the quiet bridge.</p><p>Second block.</p>")
        defer { h.close() }
        h.session.prepareSection()
        try await h.finish()
        #expect(h.session.preparedSectionText?.contains("The lantern 😀 meets cafe\u{301}") == true)
        let receipt = try #require(h.session.preparedReceipt)
        let segment = try #require(h.session.preparedSegments.first)
        let firstNonce = UUID()
        guard
            case .granted(let echo) = try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: firstNonce)
        else { Issue.record("Expected live JS grant"); return }
        #expect(
            echo.nonce == firstNonce.uuidString && echo.requestID == receipt.requestID
                && echo.rendererEpoch == receipt.rendererEpoch && echo.openGeneration == receipt.openGeneration
                && echo.segmentCFI == segment.cfi)
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: firstNonce) == .replayed)
        let forged = EPUBSectionAlignmentMap.PreparedReceipt(
            requestID: receipt.requestID, rendererEpoch: receipt.rendererEpoch + 1,
            openGeneration: receipt.openGeneration, locationCFI: receipt.locationCFI)
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: forged, segmentCFI: segment.cfi, nonce: UUID()) == .stale)
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: "epubcfi(/6/2!/4/999/1:0)", nonce: UUID()) == .unavailable)
        // Busy shared inspection slot denies .inspectionInProgress as .busy without retry.
        _ = try await h.fixture.js(
            "window.realGrant = absReader.issueMatchedPassageSeekGrant; absReader.issueMatchedPassageSeekGrant = async (...a) => { const r = window.realGrant(...a); await new Promise(done => { window.releaseBusy = done }); return r }; return {}"
        )
        let inflight = Task {
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID())
        }
        for _ in 0..<100 {
            if try await h.fixture.js("return { busy: !!window.releaseBusy }")["busy"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID()) == .busy)
        _ = try await h.fixture.js(
            "absReader.issueMatchedPassageSeekGrant = window.realGrant; window.releaseBusy(); return {}")
        guard case .granted = try await inflight.value else { Issue.record("Expected in-flight grant"); return }
        for _ in 0..<14 {
            guard
                case .granted = try await h.session.controller.requestMatchedPassageSeekGrant(
                    receipt: receipt, segmentCFI: segment.cfi, nonce: UUID())
            else { Issue.record("Expected bounded receipt grant"); return }
        }
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID()) == .exhausted)
        _ = try await h.fixture.js(
            "absReader.issueMatchedPassageSeekGrant = () => ({ status: 'granted', pad: 'x'.repeat(5000) }); return {}")
        await #expect(throws: EPUBReaderController.CommandError.invalidInspectionResult) {
            _ = try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID())
        }
        _ = try await h.fixture.js("absReader.issueMatchedPassageSeekGrant = window.realGrant; return {}")
        _ = try await h.fixture.js(
            "document.querySelector('iframe').contentDocument.querySelector('p').append('x'); return {}")
        #expect(
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID()) == .stale)
    }

    @Test(arguments: [
        "sheetBindingFalse", "sheetNil", "turn", "show", "apply", "dismiss", "close",
        "ready", "reopen", "derivedSource", "relocate", "tap", "revoke", "showContents",
        "error", "confirmCurrentPair",
    ])
    func strictPreReturnInvalidationsAndLateCompletionDenyPendingSeekIntent(control: String) async throws {
        let h = try await Harness()
        defer { h.close() }
        h.session.prepareSection()
        try await h.finish()
        let receipt = try #require(h.session.preparedReceipt)
        let segment = try #require(h.session.preparedSegments.first)
        #expect(await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) != nil)
        #expect(!h.session.hasPendingSeekIntent)
        _ = try await h.fixture.js(
            "const grant = absReader.issueMatchedPassageSeekGrant; absReader.issueMatchedPassageSeekGrant = async (...a) => { const r = grant(...a); window.heldSeekGrant = r; await new Promise(done => { window.finishSeekGrant = done }); return r }; return {}"
        )
        let pending = Task {
            await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0)
        }
        for _ in 0..<100 {
            if try await h.fixture.js("return { held: !!window.finishSeekGrant }")["held"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(h.session.hasPendingSeekIntent)
        #expect(try await h.fixture.js("return window.heldSeekGrant")["status"] as? String == "granted")
        let currentIntent = try #require(h.session.sheet?.id)
        // A stale onDisappear from an older sheet must NOT close the newer active pending intent.
        h.session.dismissPreparation(intent: currentIntent - 1)
        #expect(h.session.hasPendingSeekIntent)
        // A concurrent admission attempt while pending must deny without clearing the active intent.
        #expect(await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) == nil)
        #expect(h.session.hasPendingSeekIntent)
        switch control {
        case "sheetBindingFalse": h.session.isPreparationPresented = false
        case "sheetNil": h.session.sheet = nil
        case "turn": h.session.turn(.next)
        case "show": h.session.show(EPUBContentsEntry(id: 0, label: "Ch", href: "ch1.xhtml", level: 0))
        case "apply":
            h.session.apply(
                ReaderSettingsPayload(
                    settings: ReaderSettings(fontScale: 120, margins: 15), resolvedAppearance: .light, layout: .single))
        case "dismiss": h.session.dismissPreparation(intent: currentIntent)
        case "close": h.session.close()
        case "ready": h.session.controller.onEvent(Data(#"{"type":"ready"}"#.utf8))
        case "reopen": h.session.didOpen()
        case "derivedSource": h.fence.setReaderIdentity(nil)
        case "tap": h.session.controller.onEvent(Data(#"{"type":"tap","x":0.5,"y":0.5}"#.utf8))
        case "revoke": h.session.revokeCurrentPair()
        case "showContents": h.session.showContents()
        case "error":
            h.session.controller.onEvent(Data(#"{"type":"error","message":"display failed","phase":"display"}"#.utf8))
        case "confirmCurrentPair":
            // Without a captureCurrentSlot() App fixture, this proves entry closePendingSeekIntent()
            // plus prerequisite refusal (not map-replacement authority isolation).
            let item = try #require(EPUBPairIdentity.Item(libraryID: "ebooks", itemID: "generated-book"))
            let pair = try #require(
                EPUBPairIdentity(
                    account: h.identity, ebookItem: item, ebookSourceID: "ino-1",
                    audioItem: item, audioSourceIDs: ["audio-1"]))
            h.session.confirmCurrentPair(expectedPair: pair)
            #expect(h.session.alignmentRefusal == .unavailable)
        default:
            h.session.controller.onEvent(
                Data(
                    #"{"type":"relocated","startCfi":"\#(receipt.locationCFI)","endCfi":"\#(receipt.locationCFI)","progress":0.1,"href":"ch1.xhtml","atStart":false,"atEnd":false,"rightToLeft":false}"#
                        .utf8))
        }
        // SwiftUI's derivedContentSource .onChange lives in EPUBReaderView; Harness verifies
        // derivedSource via preparedSectionText on return. All other cases close synchronously here.
        if control != "derivedSource" { #expect(!h.session.hasPendingSeekIntent) }
        if control == "sheetBindingFalse" || control == "sheetNil" {
            // Proves sheet.didSet closed pending intent BEFORE onDisappear/cancelPreparation cleared receipt.
            #expect(h.session.preparedReceipt == receipt)
        }
        if control != "close" { _ = try await h.fixture.js("window.finishSeekGrant(); return {}") }
        #expect(await pending.value == nil && !h.session.hasPendingSeekIntent)
    }

    @Test func matchedSeekFeedbackDistinguishesBusyExhaustedAndStaleWithoutClearingActiveIntent() async throws {
        let h = try await Harness()
        defer { h.close() }
        h.session.prepareSection()
        try await h.finish()
        let receipt = try #require(h.session.preparedReceipt)
        let segment = try #require(h.session.preparedSegments.first)
        // Busy shared inspection slot sets .busy without auto-retry.
        _ = try await h.fixture.js(
            "window.realGrant = absReader.issueMatchedPassageSeekGrant; absReader.issueMatchedPassageSeekGrant = async (...a) => { const r = window.realGrant(...a); await new Promise(done => { window.releaseBusy = done }); return r }; return {}"
        )
        let holder = Task {
            try await h.session.controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segment.cfi, nonce: UUID())
        }
        for _ in 0..<100 {
            if try await h.fixture.js("return { busy: !!window.releaseBusy }")["busy"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) == nil)
        #expect(h.session.matchedSeekFeedback == .busy)
        _ = try await h.fixture.js(
            "absReader.issueMatchedPassageSeekGrant = window.realGrant; window.releaseBusy(); return {}")
        guard case .granted = try await holder.value else { Issue.record("Expected held grant"); return }
        // Remaining 15 grants succeed (clearing prior feedback); 17th sets .exhausted cueing explicit re-prepare.
        for _ in 0..<15 {
            #expect(
                await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) != nil)
            #expect(h.session.matchedSeekFeedback == nil)
        }
        #expect(await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) == nil)
        #expect(h.session.matchedSeekFeedback == .exhausted)
        // DOM mutation -> .stale feedback and cancellation.
        _ = try await h.fixture.js(
            "document.querySelector('iframe').contentDocument.querySelector('p').append('x'); return {}")
        #expect(await h.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) == nil)
        #expect(h.session.matchedSeekFeedback == .stale)
    }

    @Test func bookEpochAdvancesMonotonicallyOnOpenAndClose() async throws {
        let h = try await Harness()
        defer { h.close() }
        let opened = h.session.bookEpoch
        #expect(opened >= 2 && !h.session.isBookEpochExhausted)
        h.session.didOpen()
        #expect(h.session.bookEpoch == opened + 1)
        h.session.close()
        #expect(h.session.bookEpoch == opened + 2)
    }

    @Test func bookEpochExhaustionFailsClosedOnPendingSeekGrant() async throws {
        let exhausted = try await Harness(initialBookEpoch: .max)
        defer { exhausted.close() }
        #expect(exhausted.session.isBookEpochExhausted && exhausted.session.bookEpoch == .max)
        exhausted.session.prepareSection()
        try await exhausted.finish()
        let receipt = try #require(exhausted.session.preparedReceipt)
        let segment = try #require(exhausted.session.preparedSegments.first)
        // Primary non-vacuous exhaustion proof on a real prepared frame.
        #expect(
            await exhausted.session.admitPendingSeekGrant(receipt: receipt, segmentCFI: segment.cfi, cueIndex: 0) == nil
        )
        // Secondary guard check only: Harness has no captureCurrentSlot() / alignmentMap fixture.
        #expect(!(await exhausted.session.seekAudioToMatchedPassage(0)))
    }

}
