import ABSAppModel
import ABSCore
import Foundation
import Testing

@testable import Audiobookshelf

/// Generated data, actual production bundle, native foreground rAF. No follow-along instrumentation.
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct EPUBSectionPreparationTests {
    typealias Fixture = EPUBFollowAlongFixture

    @Test func explicitPreparationPreservesUnicodeNodeBoundariesAndDoesNotReportProgress() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let cfi = try #require(fixture.currentCFI)
        #expect(try await fixture.controller.inspectCurrentViewBinding() == .unavailable)
        let relocations = fixture.relocationCount
        let prepared = try await fixture.controller.prepareSection(at: cfi)
        #expect(prepared.status == .prepared)
        #expect(prepared.validatedText?.utf16.elementsEqual((Fixture.first + Fixture.second).utf16) == true)
        let segments = try #require(prepared.segments)
        #expect(segments.count >= 6)
        #expect(segments.contains { $0.text.utf16.elementsEqual("meets cafe\u{301}".utf16) })
        #expect(segments.allSatisfy { $0.end - $0.start == $0.text.utf16.count })
        #expect(Set(segments.map(\.cfi)).count == segments.count)
        #expect(prepared.paragraphs.count == 2)
        #expect(prepared.paragraphs[0].utf16.elementsEqual(Fixture.first.utf16))
        #expect(prepared.paragraphs[1].utf16.elementsEqual(Fixture.second.utf16))
        #expect(prepared.paragraphs.joined().utf16.elementsEqual(try #require(prepared.validatedText).utf16))
        #expect(fixture.currentCFI == cfi)
        #expect(fixture.relocationCount == relocations)
        // Preparation cannot upgrade or populate the rejection-only diagnostic.
        #expect(try await fixture.controller.inspectCurrentViewBinding() == .unavailable)
    }

    @Test(arguments: [
        "<p style=\"opacity:0\">Hidden</p>", "<p hidden=\"hidden\">Hidden</p>",
        "<style>p { opacity: 0 }</style><p>Hidden</p>",
        "<p><template shadowrootmode=\"closed\">Hidden</template>Light</p>",
        "<p><input value=\"Unsafe\"/></p>", "<p><img src=\"x\"/></p>",
        "<p><span is=\"custom-prose\">Unknown</span></p>",
        "<meta name=\"viewport\" content=\"width=1\"/><p>Authored viewport</p>",
        "<meta name=\"VIEWPORT\" content=\"width=1\"/><p>Authored viewport</p>",
        "<meta name=\"&#118;iewport\" content=\"width=1\"/><p>Authored viewport</p>",
    ])
    func authoredStylesHiddenResourcesAndUnsafeMarkupDeny(body: String) async throws {
        let fixture = try Fixture(bookData: TinyEPUB.data(chapterBody: body))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .contentUnsupported)
        #expect(result.validatedText == nil)
        #expect(result.segments == nil)
    }

    @Test func boundsRejectBeforeTextOrCFIsReturn() async throws {
        let fixture = try Fixture(
            bookData: TinyEPUB.data(chapterBody: "<p>" + String(repeating: "x", count: 16385) + "</p>"))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .limitExceeded)
        #expect(result.segments == nil)
    }

    @Test func aDifferentOriginalLocationIsNotSilentlyAdopted() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let result = try await fixture.controller.prepareSection(at: "epubcfi(/6/2!/4/2/1:1)")
        #expect(result.status == .unavailable)
        #expect(result.segments == nil)
    }

    @Test(arguments: ["mutation", "navigation", "settings", "reopen", "touch", "viewportNoOp"])
    func changesDuringNativeFramesInvalidateDerivedOnly(change: String) async throws {
        let body = String(repeating: "<p>Original generated text across multiple pages.</p>", count: 100)
        let fixture = try Fixture(bookData: TinyEPUB.data(chapterBody: body))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let cfi = try #require(fixture.currentCFI)
        let action: String
        switch change {
        case "mutation":
            action = "document.querySelector('iframe').contentDocument.querySelector('p').append('changed')"
        case "navigation": action = "await window.absReader.handle({ type: 'next' })"
        case "settings":
            action = """
                await window.absReader.handle({ type: 'applySettings',
                  settings: { spread: 'none', fontScale: 120, themeRules: {} } })
                """
        case "reopen":
            action = """
                await window.absReader.handle({ type: 'open', url: 'absreader://book/original-890.epub',
                  settings: { spread: 'none', themeRules: {} }, locations: '["epubcfi(/6/2!/4/2/1:0)"]' })
                """
        case "viewportNoOp":
            action = """
                const viewport = document.querySelector('iframe').contentDocument.querySelector('meta[name="viewport"]')
                viewport.setAttribute('content', viewport.getAttribute('content'))
                """
        default: action = "window.absReader.touchBegan()"
        }
        let result = try await fixture.js(
            """
            const target = \(String(data: try JSONEncoder().encode(cfi), encoding: .utf8)!)
            const pending = window.absReader.prepareSection(target, 'contract-control')
            \(action)
            return await pending
            """)
        #expect(result["status"] as? String == "stale")
        #expect(result["segments"] == nil)
        if change == "navigation" {
            try await fixture.wait("ordinary next still reports progress") { fixture.currentCFI != cfi }
            #expect(fixture.currentCFI != cfi)
        }
    }

    @Test func ordinaryOpenDoesNotProcessPreparationTextBeforeConsent() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader(
            beforeOpen: """
                window.preparationWork = { parse: 0, walk: 0, copy: 0, cfi: 0, serialize: 0 }
                const work = window.preparationWork
                const preparing = () => /prepareSection|bindingPayload|bindingRendered/.test(String(new Error().stack))
                const parse = DOMParser.prototype.parseFromString
                DOMParser.prototype.parseFromString = function () {
                  if (preparing()) work.parse++
                  return parse.apply(this, arguments)
                }
                const walk = Document.prototype.createTreeWalker
                Document.prototype.createTreeWalker = function () {
                  if (preparing()) work.walk++
                  return walk.apply(this, arguments)
                }
                const cfi = window.ePub.Contents.prototype.cfiFromRange
                window.ePub.Contents.prototype.cfiFromRange = function () {
                  if (preparing()) work.cfi++
                  return cfi.apply(this, arguments)
                }
                const stringify = JSON.stringify
                JSON.stringify = function (value, ...rest) {
                  if (value && value.status === 'prepared' && value.segments) work.serialize++
                  return stringify(value, ...rest)
                }
                const displayed = window.ePub.Rendition.prototype.afterDisplayed
                window.ePub.Rendition.prototype.afterDisplayed = function (view) {
                  const d = view.document, clone = d.documentElement.cloneNode, walker = d.createTreeWalker
                  d.documentElement.cloneNode = function (...args) {
                    if (preparing()) work.copy++
                    return clone.apply(this, args)
                  }
                  d.createTreeWalker = function (...args) {
                    if (preparing()) work.walk++
                    return walker.apply(this, args)
                  }
                  return displayed.call(this, view)
                }
                return {}
                """)
        let before = try await fixture.js("return window.preparationWork")
        for key in ["parse", "walk", "copy", "cfi", "serialize"] { #expect(before[key] as? Int == 0) }
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .prepared)
        let after = try await fixture.js("return window.preparationWork")
        for key in ["parse", "walk", "copy", "cfi", "serialize"] { #expect((after[key] as? Int ?? 0) > 0) }
    }

    // Privileged test instrumentation holds DELIVERY after the REAL native-rAF extractor ran.
    // It is not book input, an alternate extractor or a timer-backed rAF scheduler.
    static let holdRealPreparation = """
        const prepare = window.absReader.prepareSection
        window.absReader.prepareSection = async function (...args) {
          const result = await prepare(...args)
          window.heldPreparation = result
          await new Promise(resolve => { window.finishPreparation = resolve })
          return result
        }
        return {}
        """

    @Test func cancellationInvalidatesRealReceiptAndKeepsSlotUntilWebKitFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        _ = try await fixture.js(Self.holdRealPreparation)
        let cfi = try #require(fixture.currentCFI)
        let first = Task { try await fixture.controller.prepareSection(at: cfi) }
        defer { first.cancel() }
        var held = false
        for _ in 0..<100 {
            held = try await fixture.js("return { held: !!window.finishPreparation }")["held"] as? Bool == true
            if held { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(held)
        #expect(try await fixture.js("return window.heldPreparation")["status"] as? String == "prepared")
        let current = """
            const r = window.heldPreparation
            return { current: window.absReader.preparationCurrent(r.requestID, r.rendererEpoch, r.openGeneration) }
            """
        #expect(try await fixture.js(current)["current"] as? Bool == true)
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        await #expect(throws: EPUBReaderController.CommandError.inspectionInProgress) {
            _ = try await fixture.controller.prepareSection(at: cfi)
        }
        var revoked = false
        for _ in 0..<100 {
            revoked = try await fixture.js(current)["current"] as? Bool == false
            if revoked { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(revoked)
        _ = try await fixture.js("window.finishPreparation(); return {}")
        for _ in 0..<100 {
            do { _ = try await fixture.controller.inspectCurrentSource(); return } catch EPUBReaderController
                .CommandError.inspectionInProgress
            {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        Issue.record("WebKit completion did not release preparation slot")
    }

    @Test(arguments: [false, true])
    func productionThemeMarginsFontsAndFractionalLayoutPrepare(spread: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let settings = ReaderSettings(
            theme: spread ? .dark : .sepia, fontFamily: .sansSerif, fontScale: 115,
            lineSpacing: 155, textStroke: 5, margins: 10, spread: spread ? .auto : .none)
        let payload = ReaderSettingsPayload(settings: settings, resolvedAppearance: .light, gap: 17.5)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        try await fixture.startUninstrumentedReader(
            beforeOpen: """
                const viewer = document.getElementById('viewer')
                viewer.style.width = '\(spread ? "1101.5" : "375.5")px'
                viewer.style.height = '599.25px'
                return {}
                """, settings: object)
        let geometry = try await fixture.js(
            """
            const viewer = document.getElementById('viewer'), r = viewer.getBoundingClientRect()
            return { fractional: r.width % 1 !== 0, padding: parseFloat(getComputedStyle(viewer).paddingLeft) }
            """)
        #expect(geometry["fractional"] as? Bool == true)
        #expect((geometry["padding"] as? Double ?? 0) > 0)
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .prepared)
        #expect(result.validatedText?.utf16.elementsEqual((Fixture.first + Fixture.second).utf16) == true)
    }

    // Privileged branch controls: outside the fixed-bundle security claim, never malicious book scripts.
    @Test(arguments: ["cssom", "writingMode", "rects", "hidden"])
    func independentLiveRenderChecksDeny(control: String) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let change: String
        switch control {
        case "cssom": change = "d.getElementById('epubjs-inserted-css-').sheet.insertRule('p { opacity: 0 }', 0)"
        case "writingMode": change = "d.body.style.writingMode = 'vertical-rl'"
        case "rects": change = "d.defaultView.Range.prototype.getClientRects = () => []"
        default: change = "Object.defineProperty(d, 'hidden', { value: true })"
        }
        _ = try await fixture.js("const d = document.querySelector('iframe').contentDocument; \(change); return {}")
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == (control == "hidden" ? .unavailable : .contentUnsupported))
        #expect(result.segments == nil)
    }

    static let retainView = """
        const displayed = window.ePub.Rendition.prototype.afterDisplayed
        window.ePub.Rendition.prototype.afterDisplayed = function (view) {
          window.preparationView = view
          return displayed.call(this, view)
        }
        return {}
        """

    @Test(arguments: ["frame", "srcdoc", "document", "destroy", "resize"])
    func independentFrameDocumentDestroyAndResizeInvalidate(control: String) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader(beforeOpen: Self.retainView)
        let change: String
        switch control {
        case "frame": change = "document.querySelector('iframe').remove()"
        case "srcdoc": change = "document.querySelector('iframe').srcdoc = '<html><body>New document</body></html>'"
        case "document":
            change = """
                Object.defineProperty(document.querySelector('iframe'), 'contentDocument', {
                  value: new DOMParser().parseFromString('<p>Other document</p>', 'text/html') })
                """
        case "destroy": change = "window.preparationView.destroy()"
        default: change = "document.getElementById('viewer').style.width = '301.5px'"
        }
        let result = try await fixture.js(
            """
            const pending = window.absReader.prepareSection(target, 'frame-control')
            \(change)
            return await pending
            """, arguments: ["target": try #require(fixture.currentCFI)])
        #expect(result["status"] as? String == "stale")
        #expect(result["segments"] == nil)
    }

    @Test func adjacentPreloadedSectionsAreExplicitlyAmbiguous() async throws {
        let fixture = try Fixture(
            bookData: TinyEPUB.data(chapterBody: "<p>Short first section.</p>", secondChapter: true))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        var frames = 0
        for _ in 0..<100 {
            let state = try await fixture.js("return { count: document.querySelectorAll('iframe').length }")
            frames = state["count"] as? Int ?? 0
            if frames > 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(frames > 1)
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .ambiguous)
        #expect(result.segments == nil)
    }

    // Expose only the actual rendition/view identities to privileged generated-fixture controls.
    private static let retainRendition = """
        const displayed = window.ePub.Rendition.prototype.afterDisplayed
        window.ePub.Rendition.prototype.afterDisplayed = function (view) {
          window.preparationRendition = this
          if (!window.firstPreparationView && view.section.index === 0) {
            window.firstPreparationView = view; window.firstPreparationDocument = view.document
          }
          return displayed.call(this, view)
        }
        return {}
        """

    @Test func pageBackAfterAdjacentLoadKeepsSurvivingSectionsOriginalBinding() async throws {
        let body = String(repeating: "<p>First chapter original text.</p>", count: 80)
        let fixture = try Fixture(bookData: TinyEPUB.data(chapterBody: body, secondChapter: true))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader(beforeOpen: Self.retainRendition)
        let state = """
            await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))
            const m = window.preparationRendition.manager, first = window.firstPreparationView
            return { neighbour: m.views._views.some(v => v.section.index === 1 && v.iframe && v.iframe.isConnected),
              same: first.document === window.firstPreparationDocument,
              first: !!(first.iframe && first.iframe.isConnected) }
            """
        var appended = false
        for _ in 0..<16 {
            try await fixture.controller.send(EPUBBridgeCommand.next.jsonData())
            if try await fixture.js(state)["neighbour"] as? Bool == true { appended = true; break }
        }
        try #require(appended)
        var trimmed = false
        for _ in 0..<16 {
            try await fixture.controller.send(EPUBBridgeCommand.prev.jsonData())
            let current = try await fixture.js(state)
            if current["neighbour"] as? Bool == false && current["first"] as? Bool == true {
                #expect(current["same"] as? Bool == true)
                trimmed = true; break
            }
        }
        try #require(trimmed)
        let prepared = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(prepared.status == .prepared)
        #expect(prepared.validatedText == String(repeating: "First chapter original text.", count: 80))
    }

    @Test(arguments: ["payload", "aggregate", "views"])
    func metadataReferenceCapsDenyWithoutParsingAndClearOnReopen(cap: String) async throws {
        let book =
            cap == "payload"
            ? TinyEPUB.data(chapterBody: "<p>" + String(repeating: "x", count: 65536) + "</p>")
            : TinyEPUB.data(chapterBody: Fixture.body)
        let fixture = try Fixture(bookData: book)
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader(beforeOpen: Self.retainRendition)
        _ = try await fixture.js(
            """
            window.limitParses = 0
            const parse = DOMParser.prototype.parseFromString
            DOMParser.prototype.parseFromString = function (...args) {
              if (String(new Error().stack).includes('bindingPayload')) window.limitParses++
              return parse.apply(this, args)
            }
            return {}
            """)
        // Privileged admission control through REAL owned create/load/destroy writers. Only this
        // negative fixture pauses background maintenance, never browser animation scheduling.
        if cap != "payload" {
            _ = try await fixture.js(
                """
                const m = window.preparationRendition.manager, original = window.firstPreparationView
                m.q.pause()
                const views = [original]
                for (let i = 0; i < count; i++) {
                  const v = m.createView(original.section); v.create(); m.views.append(v)
                  await v.load('<html xmlns="http://www.w3.org/1999/xhtml"><head></head><body><p>' +
                    'x'.repeat(units) + '</p></body></html>')
                  views.push(v)
                }
                for (const v of views.slice(0, -1)) { v.destroy(); m.views.remove(v) }
                return {}
                """, arguments: ["count": cap == "views" ? 3 : 2, "units": cap == "views" ? 32 : 40000])
        }
        #expect(try await fixture.js("return { count: window.limitParses }")["count"] as? Int == 0)
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == .limitExceeded)
        #expect(result.segments == nil)
        #expect(try await fixture.js("return { count: window.limitParses }")["count"] as? Int == 0)
        if cap != "payload" {
            try await fixture.open("replacement-890")
            _ = try await fixture.js(
                "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return {}")
            let prepared = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
            #expect(prepared.status == .prepared)
        }
    }

    @Test(arguments: ["cancelAfterDelivery", "decodeReject"])
    func deliveredRealNonceIsRetiredOnEveryThrowingPath(control: String) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        _ = try await fixture.js(
            """
            const prepare = window.absReader.prepareSection, M = window.MutationObserver, R = window.ResizeObserver
            window.restorePreparation = () => { window.absReader.prepareSection = prepare }
            window.receiptDisconnects = { mutation: 0, resize: 0 }
            window.MutationObserver = class extends M {
              disconnect() { window.receiptDisconnects.mutation++; super.disconnect() }
            }
            window.ResizeObserver = class extends R {
              disconnect() { window.receiptDisconnects.resize++; super.disconnect() }
            }
            window.absReader.prepareSection = async (...args) => {
              const result = await prepare(...args)
              window.deliveredReceipt = result
              if (reject && result.status === 'prepared') result.segments[0].start = 'invalid integer'
              return result
            }
            return {}
            """, arguments: ["reject": control == "decodeReject"])
        var request: Task<EPUBPreparedSection, any Error>?
        #if DEBUG
            fixture.controller.preparationDidDeliver = {
                fixture.controller.preparationDidDeliver = nil
                if control == "cancelAfterDelivery" {
                    request?.cancel()
                    fixture.controller.invalidatePreparedSection()
                }
            }
        #endif
        let cfi = try #require(fixture.currentCFI)
        request = Task { try await fixture.controller.prepareSection(at: cfi) }
        do {
            _ = try await request?.value; Issue.record("Expected delivery/cancellation/decode rejection")
        } catch is CancellationError { #expect(control == "cancelAfterDelivery") } catch is DecodingError {
            #expect(control == "decodeReject")
        }
        let receipt = try await fixture.js("return window.deliveredReceipt")
        #expect(receipt["status"] as? String == "prepared")
        var retired = false
        for _ in 0..<100 {
            retired =
                try await fixture.js(
                    """
                    const r = window.deliveredReceipt, d = window.receiptDisconnects
                    const current = window.absReader.preparationCurrent(r.requestID, r.rendererEpoch, r.openGeneration)
                    return { retired: !current && d.mutation > 0 && d.resize > 0 }
                    """)["retired"] as? Bool == true
            if retired { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(retired)
        _ = try await fixture.js("window.restorePreparation(); return {}")
        let next = try await fixture.controller.prepareSection(at: cfi)
        #expect(next.status == .prepared)
        let stillCurrent = try await fixture.js(
            """
            window.absReader.cancelPreparation(oldID)
            return { current: window.absReader.preparationCurrent(requestID, epoch, generation) }
            """,
            arguments: [
                "oldID": try #require(receipt["requestID"] as? String),
                "requestID": try #require(next.requestID), "epoch": try #require(next.rendererEpoch),
                "generation": try #require(next.openGeneration),
            ])
        #expect(stillCurrent["current"] as? Bool == true)
    }

    @Test(
        arguments: [false, true],
        ["identical", "changed", "reverted", "unknown", "style", "text", "structure", "overflow"])
    func sealedViewportNoOpIsTheOnlyAcceptedMutation(callback: Bool, control: String) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        // Privileged callback observation, not a replacement extractor or animation scheduler.
        _ = try await fixture.js(
            """
            const M = window.MutationObserver
            window.preparationCallbackCount = 0
            window.MutationObserver = class extends M {
              constructor(callback) { super((records, owner) => {
                if (records.length) window.preparationCallbackCount++
                callback(records, owner)
              }) }
            }
            return {}
            """)
        _ = try await fixture.js(Self.holdRealPreparation)
        let cfi = try #require(fixture.currentCFI)
        let pending = Task { try await fixture.controller.prepareSection(at: cfi) }
        defer { pending.cancel() }
        var held = false
        for _ in 0..<100 {
            held = try await fixture.js("return { held: !!window.finishPreparation }")["held"] as? Bool == true
            if held { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(held)
        #expect(try await fixture.js("return window.heldPreparation")["status"] as? String == "prepared")
        let check = try await fixture.js(
            """
            const r = window.heldPreparation, d = document.querySelector('iframe').contentDocument
            const v = d.head.querySelector('meta[name="viewport"]'), content = v.getAttribute('content')
            const before = window.preparationCallbackCount
            switch (control) {
              case 'identical': v.setAttribute('content', content); break
              case 'changed': v.setAttribute('content', content + ' '); break
              case 'reverted': v.setAttribute('content', content + ' '); v.setAttribute('content', content); break
              case 'unknown': v.setAttribute('data-unknown', 'value'); break
              case 'style': d.body.setAttribute('style', d.body.getAttribute('style')); break
              case 'text': d.body.querySelector('p').firstChild.data += 'changed'; break
              case 'structure': { const n = d.createTextNode(''); d.body.appendChild(n); n.remove(); break }
              case 'overflow': for (let i = 0; i < 257; i++) v.setAttribute('content', content); break
            }
            if (callback) await Promise.resolve()
            return { current: window.absReader.preparationCurrent(r.requestID, r.rendererEpoch, r.openGeneration),
              callbacks: window.preparationCallbackCount - before }
            """, arguments: ["callback": callback, "control": control])
        #expect(check["current"] as? Bool == (control == "identical"))
        if callback { #expect((check["callbacks"] as? Int ?? 0) > 0) }
        _ = try await fixture.js("window.finishPreparation(); return {}")
        let result = try await pending.value
        #expect(result.status == (control == "identical" ? .prepared : .stale))
    }

    @Test(arguments: ["limit", "body", "head"])
    func candidateRejectionDoesNotRetireMetadata(control: String) async throws {
        let settings = try #require(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(
                    ReaderSettingsPayload(settings: ReaderSettings(), resolvedAppearance: .light, layout: .single)))
                as? [String: Any])
        let instrumentation = """
            window.candidateWalks = 0; window.frameDisconnects = 0
            const M = window.MutationObserver, displayed = ePub.Rendition.prototype.afterDisplayed
            window.MutationObserver = class extends M {
              observe(target, options) { this.frame = target.localName === 'iframe'; super.observe(target, options) }
              disconnect() { if (this.frame) window.frameDisconnects++; super.disconnect() }
            }
            ePub.Rendition.prototype.afterDisplayed = function (view) {
              window.candidateView = view
              const walk = view.document.createTreeWalker
              view.document.createTreeWalker = function (...args) {
                if (String(new Error().stack).includes('bindingRendered')) window.candidateWalks++
                return walk.apply(this, args)
              }
              return displayed.call(this, view)
            }
            window.units = root => {
              let u = 0, w = root.ownerDocument.createTreeWalker(root, NodeFilter.SHOW_ALL)
              for (let n = w.currentNode; n; n = w.nextNode()) {
                if (n.nodeType === 1) { u += n.localName.length; for (const a of n.attributes) u += a.name.length + a.value.length }
                else u += n.length || 0
              }
              return u
            }
            return {}
            """
        let probe = try Fixture(bookData: TinyEPUB.data(chapterBody: "<p>x</p>"))
        defer { probe.close() }
        try await probe.startUninstrumentedReader(beforeOpen: instrumentation, settings: settings)
        let size = try await probe.js(
            """
            const v = window.candidateView, payload = v.iframe.srcdoc
            const source = units(new DOMParser().parseFromString(payload, 'application/xhtml+xml').documentElement)
            return { count: 65536 - Math.max(payload.length - 1, source - 1), live: units(v.document.documentElement) - 1 }
            """)
        let count = try #require(size["count"] as? Int)
        try #require(count > 65000 && count + (size["live"] as? Int ?? 0) > 65536)
        probe.close()
        let fixture = try Fixture(
            bookData: TinyEPUB.data(
                chapterBody: "<p>" + String(repeating: "x", count: control == "limit" ? count : 1) + "</p>"))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader(beforeOpen: instrumentation, settings: settings)
        _ = try await fixture.js(
            """
            const v = window.candidateView
            window.originalLoad = v.iframe.onload
            if (control === 'body') v.document.body.firstElementChild.append('changed')
            if (control === 'head') v.document.head.appendChild(v.document.createElement('meta'))
            return {}
            """, arguments: ["control": control])
        for _ in 0..<2 {
            let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
            #expect(result.status == (control == "limit" ? .limitExceeded : .contentUnsupported))
        }
        let healthy = try await fixture.js(
            """
            return { walks: window.candidateWalks, disconnects: window.frameDisconnects,
              live: units(window.candidateView.document.documentElement),
              load: window.candidateView.iframe.onload === window.originalLoad }
            """)
        if control == "limit" { #expect((healthy["live"] as? Int ?? 0) > 65536) }
        #expect((healthy["walks"] as? Int ?? 0) >= 2)
        #expect(healthy["disconnects"] as? Int == 0)
        #expect(healthy["load"] as? Bool == true)
        _ = try await fixture.js(
            """
            const f = window.candidateView.iframe
            f.setAttribute('sandbox', f.getAttribute('sandbox')); await Promise.resolve(); return {}
            """)
        #expect(try await fixture.controller.prepareSection(at: #require(fixture.currentCFI)).status == .unavailable)
    }

    @Test(arguments: [2, 64])
    func formattedWhitespaceKeepsPhysicalNodesAndOffsets(paragraphs: Int) async throws {
        let text = "Alpha 😀 cafe\u{301}."
        let body = "\n" + Array(repeating: "<p>\(text)</p>", count: paragraphs).joined(separator: "\n") + "\n"
        let fixture = try Fixture(bookData: TinyEPUB.data(chapterBody: body))
        defer { fixture.close() }
        try await fixture.startUninstrumentedReader()
        let result = try await fixture.controller.prepareSection(at: #require(fixture.currentCFI))
        #expect(result.status == (paragraphs == 2 ? .prepared : .limitExceeded))
        if paragraphs == 2 {
            let raw = "\n" + Array(repeating: text, count: 2).joined(separator: "\n") + "\n"
            #expect(result.validatedText?.utf16.elementsEqual(raw.utf16) == true)
            #expect(result.paragraphs.count == 2)
            #expect(result.paragraphs.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            #expect(result.paragraphs.joined().utf16.elementsEqual(raw.utf16))
        }
    }

}
