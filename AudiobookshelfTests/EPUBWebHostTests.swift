import ABSAppModel
import ABSCore
import Foundation
import Testing
import WebKit

@testable import Audiobookshelf

/// Records what the scheme handler tells WebKit about one request. The handler calls it on the main
/// actor, as WebKit does.
@MainActor
private final class FakeSchemeTask: NSObject, @preconcurrency WKURLSchemeTask {
    let request: URLRequest
    private(set) var response: URLResponse?
    private(set) var body = Data()
    private(set) var finished = false
    private(set) var error: (any Error)?
    private var done: CheckedContinuation<Void, Never>?

    init(_ url: String) {
        request = URLRequest(url: URL(string: url)!)
    }

    var status: Int? { (response as? HTTPURLResponse)?.statusCode }
    func header(_ name: String) -> String? { (response as? HTTPURLResponse)?.value(forHTTPHeaderField: name) }
    var isComplete: Bool { finished || error != nil }

    func didReceive(_ response: URLResponse) { self.response = response }
    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() {
        finished = true
        resume()
    }
    func didFailWithError(_ error: any Error) {
        self.error = error
        resume()
    }

    /// Waits until the handler finishes or fails this task.
    func completion() async {
        if isComplete { return }
        await withCheckedContinuation { done = $0 }
    }

    private func resume() {
        done?.resume()
        done = nil
    }
}

/// A book load that waits until the test lets it finish.
private actor BookGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var opened = false
    private(set) var requested: [String] = []

    func load(_ id: String) async -> Data {
        requested.append(id)
        if !opened { await withCheckedContinuation { waiting = $0 } }
        return Data("book \(id)".utf8)
    }

    func open() {
        opened = true
        waiting?.resume()
        waiting = nil
    }
}

private struct LoadFailed: Error {}

private let bookScriptCanary = "window.__bookScriptRan = true"

private enum FixtureTimeout: Error, Equatable {
    case ready, reload, javascript, backstop, testEscape
}

@MainActor
private final class FixtureJavaScriptResult {
    var continuation: CheckedContinuation<String?, any Error>?
    var watchdog: Task<Void, Never>?
    var suppressFinishForTest = false

    func finish(_ result: Result<String?, any Error>) {
        guard !suppressFinishForTest else { return }
        guard let continuation else { return }
        self.continuation = nil
        watchdog?.cancel()
        watchdog = nil
        continuation.resume(with: result)
    }
}

/// Independent of `finish`: rescues the very continuation whose settlement a test is exercising.
@MainActor
private final class FixtureJavaScriptProbe {
    var result: FixtureJavaScriptResult?
    var fired = false
    var suppressFinishForTest = false
    var suppressBackstopForTest = false

    func rescue() {
        fired = true
        guard let result, let continuation = result.continuation else { return }
        result.continuation = nil
        result.watchdog?.cancel()
        result.watchdog = nil
        continuation.resume(throwing: FixtureTimeout.backstop)
    }
}

@MainActor
private final class CanaryMessages: NSObject, WKScriptMessageHandler {
    var result: [String: Bool]?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        result = message.body as? [String: Bool]
    }
}

private actor BindingBooks {
    let a = TinyEPUB.data(chapterBody: "<p>First 😀 <em>cafe\u{301}</em>.</p>")
    let b = TinyEPUB.data(chapterBody: "<p>Second generated book.</p>")
    private var selected = false
    func selectB(_ value: Bool) { selected = value }
    func load() -> Data { selected ? b : a }
}

/// The reader page in a web view, with the events it posts.
@MainActor
private final class ReaderPage {
    struct GestureAcknowledgementTimeout: Error, Equatable, CustomStringConvertible {
        let phase: String
        let type: String
        var description: String { "Timed out waiting for \(phase) acknowledgement (\(type))" }
    }

    let controller: EPUBReaderController
    private(set) var events: [[String: Any]] = []

    /// A page whose books come from `loadBook`, once it's `ready`.
    init(loadBook: @escaping EPUBSchemeHandler.BookLoader) async throws {
        controller = EPUBReaderController(loadBook: loadBook)
        controller.onEvent = { [weak self] data in
            if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                self?.events.append(event)
            }
        }
        do {
            try await waitForReady(count: 1, timeout: .seconds(15))
            try Task.checkCancellation()
        } catch {
            controller.close()
            throw error
        }
    }

    func last(_ type: String) -> [String: Any]? { events.last { $0["type"] as? String == type } }

    func waitForReady(count: Int, timeout: Duration) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        try Task.checkCancellation()
        while events.count(where: { $0["type"] as? String == "ready" }) < count {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw count == 1 ? FixtureTimeout.ready : .reload }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The first `type` event, waiting for it if need be.
    func next(_ type: String) async throws -> [String: Any] {
        while true {
            if let event = events.first(where: { $0["type"] as? String == type }) { return event }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Bounds each gesture wait independently; cancellation never leaves a background waiter.
    func waitForGestureAcknowledgement(_ type: String, phase: String, timeout: Duration = .seconds(8)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            try Task.checkCancellation()
            if last(type) != nil { return }
            guard clock.now < deadline else { throw GestureAcknowledgementTimeout(phase: phase, type: type) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Opens `absreader://book/<id>.epub`, with cached `locations` if given.
    func open(_ id: String, settings: [String: Any] = [:], locations: String? = nil) async throws {
        var command: [String: Any] = [
            "type": "open", "url": "absreader://book/\(id).epub",
            "settings": settings.merging(["themeRules": [:] as [String: Any]]) { mine, _ in mine },
        ]
        command["locations"] = locations
        try await controller.send(JSONSerialization.data(withJSONObject: command))
    }

    /// The tap fixture needs both displays to finish. Closing settles a pending `send` on cancellation.
    func openForTap() async throws {
        let controller = controller
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await open(
                "tiny", settings: ["margins": 10, "spread": "none"],
                locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in controller.close() }
        }
    }

    /// Closing settles a bridge command even when its JavaScript promise never resolves.
    func openWithDeadline(
        _ id: String, timeout: Duration, locations: String? = nil
    ) async throws {
        let controller = controller
        let watchdog = Task { @MainActor in
            do { try await Task.sleep(for: timeout) } catch { return }
            controller.close()
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await open(id, locations: locations)
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in controller.close() }
        }
    }

    /// Gives up on a table of contents after 100 ms rather than the page's 10 s, which WebKit's
    /// throttling of an off-screen page's timers stretches past the tests' time limit.
    func shortenNavigationDeadline() async throws {
        _ = try await controller.webView.evaluateJavaScript("window.absReaderNavigationTimeoutMs = 100; 1")
    }

    /// The document of the section epub.js shows first, as a page expression.
    static let section = "document.querySelector('.epub-container iframe').contentDocument"

    /// Waits until epub.js shows a section with text.
    func waitForSectionText() async throws {
        let shown =
            "(function () { try { return \(Self.section).body.textContent.length > 0 } catch (e) { return false } })()"
        while try await evaluate(shown) != "true" {
            try #require(last("error") == nil)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The middle of the element `selector` matches in the shown section, in the reader's viewport.
    func sectionPoint(_ selector: String) async throws -> CGPoint {
        let json = try #require(
            try await evaluate(
                """
                (function () {
                  const frame = document.querySelector('.epub-container iframe').getBoundingClientRect()
                  const box = \(Self.section).querySelector('\(selector)').getBoundingClientRect()
                  return [frame.left + box.left + box.width / 2, frame.top + box.top + box.height / 2]
                })()
                """))
        let point = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Double])
        try #require(point.count == 2)
        return CGPoint(x: point[0], y: point[1])
    }

    /// The JSON of what `expression` evaluates to in the page.
    func evaluate(_ expression: String) async throws -> String? {
        try await controller.webView.evaluateJavaScript("JSON.stringify(\(expression))") as? String
    }

    /// Unlike a structured task race, this does not wait for a stranded WebKit callback.
    func evaluateBounded(
        _ body: String, timeout: Duration = .seconds(15), probe: FixtureJavaScriptProbe? = nil,
        backstopTimeout: Duration? = nil, expectBackstop: Bool = false,
        onCompletion: (@MainActor (Bool) -> Void)? = nil
    ) async throws -> String? {
        let probe = probe ?? FixtureJavaScriptProbe()
        let result = FixtureJavaScriptResult()
        result.suppressFinishForTest = probe.suppressFinishForTest
        probe.result = result
        let controller = controller
        // Independent of `finish`, including when the regular watchdog or cancellation is broken.
        let backstop = Task { @MainActor in
            do { try await Task.sleep(for: backstopTimeout ?? timeout + .seconds(5)) } catch { return }
            guard !probe.suppressBackstopForTest else { return }
            probe.rescue()
            controller.close()
        }
        defer {
            backstop.cancel()
            #expect(probe.fired == expectBackstop, "Unexpected JavaScript fixture backstop result")
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value = try await withCheckedThrowingContinuation { continuation in
                result.continuation = continuation
                result.watchdog = Task { @MainActor in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    result.finish(.failure(FixtureTimeout.javascript))
                    controller.close()
                }
                controller.webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { value in
                    MainActor.assumeIsolated {
                        if result.continuation != nil {
                            if case .success = value { onCompletion?(true) } else { onCompletion?(false) }
                        }
                        result.finish(value.map { $0 as? String })
                    }
                }
            }
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { @MainActor in
                result.finish(.failure(CancellationError()))
                controller.close()
            }
        }
    }

    /// Replaces epub.js with a stand-in whose sections fail to display with `displayError`, if
    /// given, or never finish displaying while `window.fakeOptions.displayHangs`; whose books never
    /// open while `window.fakeOptions.openedHangs`; and whose table of contents is `toc`, from a
    /// navigation document at `navPath`, but never loads unless `navigation`; whose spine is
    /// `spineLength` long, with CFI bases `cfiBase` characters long; and whose locations never finish,
    /// once one section's are parsed as `locationCharacters` characters, if given. Its starting rendition takes the spread `true`, as
    /// epub.js's does for a book whose metadata says `both`. The latest book and rendition are
    /// `window.fakeBook` and `window.fakeRendition`; the sections it shows, `window.fakeContents`.
    func fakeEPUBJS(
        displayError: String? = nil, displayHangs: Bool = false, openedHangs: Bool = false, navigation: Bool = true,
        toc: [[String: Any]] = [], navPath: String? = nil, packageDirectory: String = "/", failTarget: String = "",
        spineLength: Int = 0, cfiBase: Int = 0, locationCharacters: Int = 0
    ) async throws {
        let options = try JSONSerialization.data(withJSONObject: [
            "displayError": displayError ?? "", "displayHangs": displayHangs, "openedHangs": openedHangs,
            "navigation": navigation, "toc": toc, "navPath": navPath ?? "", "packageDirectory": packageDirectory,
            "failTarget": failTarget, "spineLength": spineLength, "cfiBase": cfiBase,
            "locationCharacters": locationCharacters,
        ])
        _ = try await evaluateBounded(
            "window.fakeOptions = \(String(decoding: options, as: UTF8.self));\n\(Self.fakeEPUBJS);\nreturn 'ready'")
    }

    private static let fakeEPUBJS = """
        window.ePub = function () {
          const options = window.fakeOptions
          const never = new Promise(function () {})
          let queue = Promise.resolve()
          function emitter(target) {
            const listeners = {}
            target.on = function (type, f) { (listeners[type] = listeners[type] || []).push(f) }
            target.off = function (type, f) {
              listeners[type] = (listeners[type] || []).filter(function (g) { return g !== f })
            }
            target.emit = function (type, value) {
              (listeners[type] || []).slice().forEach(function (f) { f(value) })
            }
            return target
          }
          window.fakeOverrides = {}
          window.fakeContents = []
          // As epub.js's themes do: overrides go on each section's body.
          const css = function (name, value) {
            window.fakeContents.forEach(function (contents) {
              if (value) contents.content.style.setProperty(name, value, 'important')
              else contents.content.style.removeProperty(name)
            })
          }
          const rendition = window.fakeRendition = emitter({
            settings: {},
            themes: {
              register: function () {}, select: function () {}, fontSize: function () {},
              font: function (family) { window.fakeOverrides['font-family'] = family; css('font-family', family) },
              removeOverride: function (name) {
                window.fakeRemovals = (window.fakeRemovals || 0) + 1
                delete window.fakeOverrides[name]
                css(name)
              }
            },
            spread: function (value, minWidth) { window.fakeSpread = value; window.fakeMinSpreadWidth = minWidth },
            resize: function () { window.fakeResizes = (window.fakeResizes || 0) + 1 },
            started: new Promise(function (resolve) {
              setTimeout(function () { window.fakeSpread = true; resolve() }, 0)
            }),
            getContents: function () { return window.fakeContents },
            currentLocation: function () { return null },
            display: function (target) {
              window.fakeDisplays = (window.fakeDisplays || 0) + 1
              // Held, as epub.js's queue holds it: WebKit fails a call whose promise it collects.
              if (window.fakeOptions.displayHangs) {
                return new Promise(function (resolve) { (window.fakeHeld = window.fakeHeld || []).push(resolve) })
              }
              if (!options.displayError) return Promise.resolve()
              // As epub.js's queue does: one display at a time, and a failed one holds the queue until
              // `displaying` settles. Only `failTarget` fails, if given, once the test calls `fakeFail`.
              return (queue = queue.then(function () {
                if (options.failTarget && target !== options.failTarget) return
                return new Promise(function (resolve) {
                  rendition.displaying = {
                    resolve: function () { window.fakeReleased = (window.fakeReleased || 0) + 1; resolve() }
                  }
                  window.fakeFail = function () { rendition.emit('displayerror', new Error(options.displayError)) }
                  if (!options.failTarget) setTimeout(window.fakeFail, 0)
                })
              }))
            }
          })
          return window.fakeBook = emitter({
            opened: options.openedHangs ? new Promise(function (resolve) { window.fakeHeldOpen = resolve }) : Promise.resolve(),
            ready: never,
            packaging: { navPath: options.navPath },
            path: { directory: options.packageDirectory },
            loaded: { navigation: options.navigation ? Promise.resolve({ toc: options.toc }) : never },
            spine: {
              length: options.spineLength,
              spineItems: [{ cfiBase: 'x'.repeat(options.cfiBase) }],
              get: function () { return null },
              hooks: { content: { register: function (hook) { window.fakeSpineHook = hook } } }
            },
            locations: {
              load: function (locations) { window.fakeLoadedLocations = locations },
              length: function () { return window.fakeLoadedLocations ? 1 : 0 },
              parse: function () { return ['c'.repeat(options.locationCharacters)] },
              generate: function () {
                window.fakeGenerated = true
                if (options.locationCharacters) window.fakeParsed = this.parse()
                return never
              },
              q: { stop: function () { window.fakeStopped = true } },
              save: function () { return '' }
            },
            renderTo: function () { return rendition },
            destroy: function () {}
          })
        }
        1
        """
}

@MainActor
// Async main-actor tests can overlap while WebKit loads; serialize this suite to limit
// concurrently running reader fixtures on the hosted runner.
@Suite(.serialized) struct EPUBWebHostTests {
    private let webView = WKWebView()

    /// A handler serving the bundled reader files and `loadBook`'s books.
    private func handler(
        loadBook: @escaping EPUBSchemeHandler.BookLoader = { Data("book \($0)".utf8) }
    ) -> EPUBSchemeHandler {
        EPUBSchemeHandler(loadBook: loadBook)
    }

    private func start(_ url: String, on handler: EPUBSchemeHandler) async -> FakeSchemeTask {
        let task = FakeSchemeTask(url)
        handler.webView(webView, start: task)
        await task.completion()
        return task
    }

    /// The bundled reader file's text.
    private func bundled(_ name: String) throws -> String {
        let url = try #require(EPUBSchemeHandler.bundledFile(name), "\(name) isn't in the app bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: Scheme handler

    @Test(arguments: [
        ("reader.html", "text/html; charset=utf-8"), ("reader.js", "text/javascript; charset=utf-8"),
        ("epub.min.js", "text/javascript; charset=utf-8"), ("jszip.min.js", "text/javascript; charset=utf-8"),
    ])
    func servesTheBundledReaderFiles(name: String, mimeType: String) async throws {
        let task = await start("absreader://app/\(name)", on: handler())

        #expect(task.status == 200)
        #expect(task.header("Content-Type") == mimeType)
        #expect(task.body == (try Data(contentsOf: #require(EPUBSchemeHandler.bundledFile(name)))))
        #expect(!task.body.isEmpty)
        #expect(task.finished)
    }

    @Test(arguments: [
        "absreader://app/missing.js", "absreader://app/LICENSE-epubjs", "absreader://app/",
        "absreader://app/Web/reader.html", "absreader://other/reader.html", "absreader://book/",
        "absreader://book/a.zip",
        "absreader://book/a/b.epub", "absreader://book/.epub",
    ])
    func refusesAnythingElseWith404(url: String) async throws {
        let task = await start(
            url,
            on: handler(loadBook: { _ in
                Issue.record("loaded a book"); return Data()
            }))

        #expect(task.status == 404)
        #expect(task.body.isEmpty)
        #expect(task.finished)
    }

    @Test func servesTheBookFromTheLoader() async {
        let task = await start("absreader://book/li_abc%20123.epub", on: handler())

        #expect(task.status == 200)
        #expect(task.header("Content-Type") == "application/epub+zip")
        #expect(task.header("Access-Control-Allow-Origin") == "absreader://app")
        #expect(task.body == Data("book li_abc 123".utf8))
        #expect(task.finished)
    }

    @Test func aFailedBookLoadFailsTheTask() async {
        let task = await start("absreader://book/x.epub", on: handler(loadBook: { _ in throw LoadFailed() }))

        #expect(task.error is LoadFailed)
        #expect(task.response == nil)
        #expect(!task.finished)
    }

    @Test func aBookOverTheLimitFailsTheTask() async {
        let task = await start(
            "absreader://book/x.epub", on: EPUBSchemeHandler(maxBookBytes: 5) { _ in Data(count: 6) })

        #expect((task.error as? URLError)?.code == .dataLengthExceedsMaximum)
        #expect(task.response == nil)
        #expect(task.body.isEmpty)
    }

    @Test func aStoppedBookLoadDeliversNothing() async {
        let gate = BookGate()
        let handler = handler(loadBook: { await gate.load($0) })
        let task = FakeSchemeTask("absreader://book/x.epub")

        handler.webView(webView, start: task)
        while await gate.requested.isEmpty { await Task.yield() }
        handler.webView(webView, stop: task)
        await gate.open()
        for _ in 0..<50 { await Task.yield() }

        #expect(task.response == nil)
        #expect(task.body.isEmpty)
        #expect(!task.isComplete)
    }

    // MARK: Message handler

    @Test func passesEventObjectsOnAsJSON() throws {
        let body: [String: Any] = ["type": "tap", "x": 0.5, "y": 0.25]
        let data = try #require(EPUBMessageHandler.json(from: body))
        let decoded = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(decoded["type"] as? String == "tap")
        #expect(decoded["x"] as? Double == 0.5)
        #expect(decoded["y"] as? Double == 0.25)
    }

    @Test func dropsBodiesThatAreNotJSONObjects() {
        #expect(EPUBMessageHandler.json(from: "ready") == nil)
        #expect(EPUBMessageHandler.json(from: [1, 2]) == nil)
        #expect(EPUBMessageHandler.json(from: ["type": Date()]) == nil)
    }

    // MARK: Bridge contract

    /// Every command and event the bridge contract names appears in `reader.js`, so a rename on
    /// either side shows up here.
    @Test func readerScriptImplementsTheContract() throws {
        let script = try bundled("reader.js")
        let commands = ["open", "display", "next", "prev", "applySettings"]
        let events = ["ready", "toc", "locationsReady", "relocated", "tap", "error"]
        for name in commands + events {
            #expect(script.contains("'\(name)'"), "reader.js doesn't name '\(name)'")
        }
        for field in [
            "startCfi", "endCfi", "progress", "href", "atStart", "atEnd", "rightToLeft", "locations", "items", "phase",
            "target",
        ] {
            #expect(script.contains(field), "reader.js doesn't use \(field)")
        }
        #expect(script.contains("window.absReader"))
        #expect(script.contains("messageHandlers.\(EPUBMessageHandler.name)"))
        #expect(script.contains("allowScriptedContent: false"))
    }

    @Test func readerPageHasAStrictPolicyAndLoadsTheScriptsInOrder() throws {
        let page = try bundled("reader.html")

        #expect(page.contains("Content-Security-Policy"))
        #expect(page.contains("default-src 'none'"))
        #expect(page.contains("script-src 'self'"))
        #expect(!page.contains("unsafe-eval"))
        let order = ["jszip.min.js", "epub.min.js", "reader.js"].compactMap { page.range(of: $0)?.lowerBound }
        #expect(order.count == 3)
        #expect(order == order.sorted())
    }

    // MARK: Web view

    @Test func navigationStaysOnTheReaderPage() {
        #expect(EPUBReaderController.allowsNavigation(to: EPUBSchemeHandler.readerURL, isMainFrame: true))
        #expect(!EPUBReaderController.allowsNavigation(to: URL(string: "https://example.com"), isMainFrame: true))
        #expect(!EPUBReaderController.allowsNavigation(to: URL(string: "absreader://book/x.epub"), isMainFrame: true))
        #expect(EPUBReaderController.allowsNavigation(to: URL(string: "about:srcdoc"), isMainFrame: false))
        #expect(EPUBReaderController.allowsNavigation(to: URL(string: "blob:absreader://app/1"), isMainFrame: false))
        #expect(!EPUBReaderController.allowsNavigation(to: URL(string: "https://example.com"), isMainFrame: false))
        #expect(!EPUBReaderController.allowsNavigation(to: nil, isMainFrame: false))
    }

    /// The page loads through the scheme handler with its policy, its scripts run, and the bridge
    /// answers: `ready` arrives, and a command the page rejects throws and posts `error`.
    @Test(.timeLimit(.minutes(1))) func thePageLoadsAndTheBridgeAnswers() async throws {
        let controller = EPUBReaderController(loadBook: { _ in Data() })
        var events: [[String: Any]] = []
        controller.onEvent = { data in
            if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { events.append(event) }
        }
        while !events.contains(where: { $0["type"] as? String == "ready" }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let globals = try await controller.webView.evaluateJavaScript(
            "[typeof JSZip, typeof ePub, typeof window.absReader.handle].join()")
        #expect(globals as? String == "function,function,function")

        await #expect(throws: (any Error).self) { try await controller.send(Data(#"{"type":"next"}"#.utf8)) }
        let error = events.last { $0["type"] as? String == "error" }
        #expect(error?["phase"] as? String == "next")
        #expect(error?["message"] as? String == "No book is open")
    }

    /// A book opens through the bridge: the page fetches it through the scheme (cross-origin, under
    /// the page's policy), unzips it, and posts its contents. Laying out pages needs animation
    /// frames, which WebKit doesn't run for a page that isn't on screen, as in the test host, so
    /// this stops at `toc` rather than waiting for `open` to finish.
    @Test(.timeLimit(.minutes(1))) func aBookOpensThroughTheScheme() async throws {
        let controller = EPUBReaderController(loadBook: { id in
            guard id == "tiny" else { throw URLError(.fileDoesNotExist) }
            return TinyEPUB.data
        })
        var events: [[String: Any]] = []
        controller.onEvent = { data in
            if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { events.append(event) }
        }
        func event(_ type: String) -> [String: Any]? { events.last { $0["type"] as? String == type } }
        while event("ready") == nil { try await Task.sleep(for: .milliseconds(20)) }

        let open: [String: Any] = [
            "type": "open", "url": "absreader://book/tiny.epub",
            "settings": [
                "theme": "light", "fontScale": 100, "lineSpacing": 115, "spread": "none", "gap": 0,
                "themeRules": ["body": ["color": "#000000", "background": "#ffffff"]],
            ],
        ]
        let command = try JSONSerialization.data(withJSONObject: open)
        let opening = Task { try await controller.send(command) }
        defer { opening.cancel() }
        while event("toc") == nil, event("error") == nil { try await Task.sleep(for: .milliseconds(20)) }

        #expect(event("error") == nil)
        let toc = try #require(event("toc")?["items"] as? [[String: Any]])
        #expect(toc.map { $0["label"] as? String } == [TinyEPUB.chapterTitle])
        #expect(toc.map { $0["href"] as? String } == ["c1.xhtml"])
    }

    /// A book the scheme can't serve fails `open` (rather than leaving it pending) and says so.
    @Test(.timeLimit(.minutes(1))) func aBookThatFailsToLoadFailsOpen() async throws {
        let controller = EPUBReaderController(loadBook: { _ in throw URLError(.fileDoesNotExist) })
        var events: [[String: Any]] = []
        controller.onEvent = { data in
            if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { events.append(event) }
        }
        while !events.contains(where: { $0["type"] as? String == "ready" }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let open: [String: Any] = [
            "type": "open", "url": "absreader://book/missing.epub", "settings": ["themeRules": [:] as [String: Any]],
        ]
        await #expect(throws: (any Error).self) {
            try await controller.send(JSONSerialization.data(withJSONObject: open))
        }
        let error = events.last { $0["type"] as? String == "error" }
        #expect(error?["phase"] as? String == "open")
        #expect((error?["message"] as? String)?.isEmpty == false)
    }

    /// A book whose entries inflate past the limit is refused before epub.js inflates any of it,
    /// counting what an entry actually inflates to rather than the size its header claims.
    @Test(.timeLimit(.minutes(1))) func aBookThatInflatesTooFarIsRefused() async throws {
        let filler = TinyEPUB.Entry(
            name: "OEBPS/filler.bin", body: Data(count: 64 * 1024 * 1024 + 1), deflated: true, claimedSize: 1024,
            claimedCRC: 0)
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(extra: [filler]) })

        await #expect(throws: (any Error).self) { try await page.open("bomb") }

        let error = try #require(page.last("error"))
        #expect(error["phase"] as? String == "open")
        #expect((error["message"] as? String)?.contains("expands beyond") == true)
        #expect(page.last("toc") == nil)
    }

    /// epub.js only says `displayerror` when a section won't display; `open` and `display` fail.
    @Test(.timeLimit(.minutes(1))) func aSectionThatWontDisplayFailsTheCommand() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(displayError: "No such section")

        await #expect(throws: (any Error).self) { try await page.open("tiny") }
        await #expect(throws: (any Error).self) {
            try await page.controller.send(Data(#"{"type":"display","target":"c1.xhtml"}"#.utf8))
        }

        let errors = page.events.filter { $0["type"] as? String == "error" }
        #expect(errors.map { $0["phase"] as? String } == ["display", "display"])
        #expect(errors.map { $0["message"] as? String } == ["No such section", "No such section"])
    }

    /// `open` doesn't wait for the table of contents, which epub.js never settles for a missing
    /// navigation document; the page reports it once its deadline passes.
    @Test(.timeLimit(.minutes(1))) func openDoesNotWaitForTheTableOfContents() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(navigation: false)
        try await page.shortenNavigationDeadline()

        try await page.open("tiny")
        let error = try await page.next("error")

        #expect(error["phase"] as? String == "toc")
        #expect(page.last("toc") == nil)
    }

    /// With the real epub.js, a book missing its navigation document still opens, and says the
    /// table of contents didn't load.
    @Test(.timeLimit(.minutes(1))) func aMissingNavigationDocumentIsReported() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(navigation: false) })
        try await page.shortenNavigationDeadline()
        let opening = Task { try await page.open("tiny") }
        defer { opening.cancel() }

        let error = try await page.next("error")

        #expect(error["phase"] as? String == "toc")
        #expect(page.events.filter { $0["type"] as? String == "error" }.count == 1)
    }

    /// When a book is opened while an earlier one is still loading, the earlier one's failure
    /// fails its own command and posts nothing into the new book's events.
    @Test(.timeLimit(.minutes(1))) func aSupersededOpensFailureStaysQuiet() async throws {
        let gate = BookGate()
        let page = try await ReaderPage(loadBook: { id in
            guard id == "slow" else { return TinyEPUB.data }
            _ = await gate.load(id)
            throw LoadFailed()
        })

        let first = Task { try await page.open("slow") }
        while await gate.requested.isEmpty { await Task.yield() }
        let second = Task { try await page.open("tiny") }
        defer { second.cancel() }
        _ = try await page.next("toc")
        await gate.open()

        await #expect(throws: (any Error).self) { try await first.value }
        #expect(page.last("error") == nil)
    }

    /// The font family overrides the book's, as the legacy reader's does; without one, the book's
    /// own font comes back.
    @Test(.timeLimit(.minutes(1))) func theFontFamilyOverridesTheBooks() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()

        try await page.open("tiny", settings: ["fontFamily": "sans-serif"])
        #expect(try await page.evaluate("window.fakeOverrides") == #"{"font-family":"sans-serif"}"#)

        let serif = #"{"type":"applySettings","settings":{"themeRules":{},"fontFamily":"serif"}}"#
        try await page.controller.send(Data(serif.utf8))
        #expect(try await page.evaluate("window.fakeOverrides") == #"{"font-family":"serif"}"#)

        try await page.controller.send(Data(#"{"type":"applySettings","settings":{"themeRules":{}}}"#.utf8))
        #expect(try await page.evaluate("window.fakeOverrides") == "{}")
    }

    /// Only the reader's two font families are accepted.
    @Test(.timeLimit(.minutes(1))) func anUnknownFontFamilyIsRefused() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()
        try await page.open("tiny", settings: ["fontFamily": "serif"])

        let comic = #"{"type":"applySettings","settings":{"themeRules":{},"fontFamily":"Comic Sans MS"}}"#
        await #expect(throws: (any Error).self) { try await page.controller.send(Data(comic.utf8)) }

        #expect(page.last("error")?["phase"] as? String == "applySettings")
        #expect(try await page.evaluate("window.fakeOverrides") == #"{"font-family":"serif"}"#)
    }

    /// A ZIP64 record whose length points back at itself, which would hang JSZip and the page, is
    /// refused before JSZip reads it.
    @Test(.timeLimit(.minutes(1))) func aLoopingZIP64RecordIsRefused() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.loopingZIP64 })

        await #expect(throws: (any Error).self) { try await page.open("loop") }

        let error = try #require(page.last("error"))
        #expect(error["phase"] as? String == "open")
        #expect((error["message"] as? String)?.contains("not an archive the reader can open") == true)
    }

    /// Entries sharing one long local name are refused once the names they'd decode pass 8 MiB.
    @Test(.timeLimit(.minutes(1))) func namesSharedAcrossEntriesAreBounded() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.sharingOneName(nameLength: 60000, count: 150) })

        await #expect(throws: (any Error).self) { try await page.open("names") }

        #expect((page.last("error")?["message"] as? String)?.contains("not an archive the reader can open") == true)
    }

    /// Clearing the reader's font leaves a section's own inline font alone, or puts it back.
    @Test(.timeLimit(.minutes(1))) func theBooksOwnFontSurvivesTheReaders() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()
        try await page.open("tiny")
        _ = try await page.evaluate(
            """
            (function () {
              const section = new DOMParser().parseFromString(
                '<html xmlns="http://www.w3.org/1999/xhtml"><head/><body style="font-family: Georgia"/></html>',
                'application/xhtml+xml')
              window.fakeSpineHook(section)
              window.fakeContents.push({ content: section.querySelector('body') })
              return 1
            })()
            """)
        let body = "window.fakeContents[0].content.style"
        func apply(_ font: String?) async throws {
            let settings = font.map { #","fontFamily":"\#($0)""# } ?? ""
            try await page.controller.send(
                Data(#"{"type":"applySettings","settings":{"themeRules":{}\#(settings)}}"#.utf8))
        }

        try await apply(nil)
        #expect(try await page.evaluate("\(body).fontFamily") == #""Georgia""#)
        #expect(try await page.evaluate("window.fakeRemovals === undefined") == "true")
        try await apply("sans-serif")
        #expect(try await page.evaluate("\(body).fontFamily") == #""sans-serif""#)
        try await apply(nil)
        #expect(try await page.evaluate("\(body).fontFamily") == #""Georgia""#)
        #expect(try await page.evaluate("\(body).getPropertyPriority('font-family')") == #""""#)
    }

    /// The reader's spread wins over the one epub.js takes from the book's metadata as it starts.
    @Test(.timeLimit(.minutes(1))) func theReadersSpreadOutlastsTheBooks() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()

        try await page.open("tiny", settings: ["spread": "none"])

        #expect(try await page.evaluate("window.fakeSpread") == #""none""#)
    }

    /// The margins pad the viewer on both sides, narrow epub.js's spread threshold to match, and lay
    /// the pages out again once shown; none (the default) leaves the layout as it was.
    @Test(.timeLimit(.minutes(1))) func theMarginsPadTheViewerAndKeepTheSpreadThreshold() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()
        let padding =
            "(function (v) { return [v.style.paddingLeft, v.style.paddingRight] })(document.getElementById('viewer'))"
        func apply(_ margins: Int) async throws {
            try await page.controller.send(
                Data(#"{"type":"applySettings","settings":{"themeRules":{},"margins":\#(margins)}}"#.utf8))
        }

        try await page.open("tiny")
        #expect(try await page.evaluate(padding) == #"["",""]"#)
        #expect(try await page.evaluate("window.fakeMinSpreadWidth") == "800")
        // As epub.js once it's showing the book.
        _ = try await page.evaluate("window.fakeRendition.manager = { settings: {}, stage: {} }")

        try await apply(6)
        #expect(try await page.evaluate(padding) == #"["6%","6%"]"#)
        #expect(try await page.evaluate("window.fakeMinSpreadWidth") == "704")
        #expect(try await page.evaluate("window.fakeResizes") == "1")

        try await apply(6)
        #expect(try await page.evaluate("window.fakeResizes") == "1")

        try await apply(0)
        #expect(try await page.evaluate(padding) == #"["",""]"#)
        #expect(try await page.evaluate("window.fakeMinSpreadWidth") == "800")
        #expect(try await page.evaluate("window.fakeResizes") == "2")
    }

    /// With real epub.js, a tap on a section's text, as the app's recognizer hands it in, is posted
    /// as a fraction of the reader; one on a link, or one that ends a selection (iOS clears it as
    /// the tap lands), is the book's.
    @Test(.timeLimit(.minutes(1))) func aTapOnTheBooksTextIsPostedUnlessItsALinkOrEndsASelection() async throws {
        let body = ##"<p><a id="link" href="#end">A link</a></p><p id="text">Some text</p><p id="end">End</p>"##
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }
        try await page.openForTap()
        let link = try await page.sectionPoint("#link")
        let text = try await page.sectionPoint("#text")
        let taps = { page.events.filter { $0["type"] as? String == "tap" } }

        // Acknowledge the real gesture calls on the page's message channel, after they run.
        _ = try await page.evaluate(
            """
            (function () {
              const counts = { touchBegan: 0, tap: 0 }
              for (const name of ['touchBegan', 'tap']) {
                const original = window.absReader[name]
                window.absReader[name] = function () {
                  const result = original.apply(this, arguments)
                  window.webkit.messageHandlers.absReader.postMessage({
                    type: 'fixture-' + name + '-' + ++counts[name]
                  })
                  return result
                }
              }
              return 1
            })()
            """)
        var touches = 0, gestures = 0
        func touchBegan(_ phase: String) async throws {
            touches += 1
            page.controller.gestures.touchBegan()
            try await page.waitForGestureAcknowledgement("fixture-touchBegan-\(touches)", phase: "\(phase) touchBegan")
        }
        func tap(at point: CGPoint, phase: String) async throws {
            gestures += 1
            page.controller.gestures.tap(at: point)
            try await page.waitForGestureAcknowledgement("fixture-tap-\(gestures)", phase: "\(phase) tap")
        }

        try await touchBegan("link")
        try await tap(at: link, phase: "link")
        #expect(taps().isEmpty)

        _ = try await page.evaluate(
            """
            (function (doc) {
              doc.defaultView.getSelection().selectAllChildren(doc.getElementById('text'))
              return 1
            })(\(ReaderPage.section))
            """)
        try await touchBegan("selection")
        _ = try await page.evaluate("\(ReaderPage.section).defaultView.getSelection().removeAllRanges()")
        try await tap(at: text, phase: "selection")
        #expect(taps().isEmpty)

        try await touchBegan("text")
        try await tap(at: text, phase: "text")
        let tap = try #require(taps().first, "Text tap acknowledgement arrived without a tap event")
        #expect(abs((tap["x"] as? Double ?? 0) - text.x / 1000) < 0.001)
        #expect(abs((tap["y"] as? Double ?? 0) - text.y / 600) < 0.001)
        #expect(taps().count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func tapFixtureReportsMissingAcknowledgementAndCancellation() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        await #expect(
            throws: ReaderPage.GestureAcknowledgementTimeout(phase: "link tap", type: "fixture-tap-1")
        ) {
            try await page.waitForGestureAcknowledgement(
                "fixture-tap-1", phase: "link tap", timeout: .milliseconds(100))
        }
        var started = false
        let waiting = Task {
            started = true
            try await page.waitForGestureAcknowledgement("fixture-touchBegan-1", phase: "selection touchBegan")
        }
        defer { waiting.cancel() }
        while !started { try await Task.sleep(for: .milliseconds(20)) }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(!page.controller.isClosed)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["display", "cancel-display", "cancel-opened"])
    func tapFixtureWaitsForSecondDisplayAndSettlesOnCancellation(mode: String) async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        try await page.fakeEPUBJS(openedHangs: mode == "cancel-opened")
        _ = try await page.evaluate(
            """
            (function () {
              const makeBook = window.ePub
              window.ePub = function () {
                const book = makeBook.apply(this, arguments), render = book.renderTo
                book.renderTo = function () {
                  const rendition = render.apply(this, arguments), display = rendition.display
                  rendition.display = function () {
                    if (window.fakeDisplays === 1) {
                      return new Promise(function (resolve) { window.fixtureSecondDisplay = resolve })
                    }
                    return display.apply(this, arguments)
                  }
                  return rendition
                }
                return book
              }
              return 1
            })()
            """)
        var settled = false
        let opening = Task {
            defer { settled = true }
            try await page.openForTap()
        }
        defer { opening.cancel() }
        let held = mode == "cancel-opened" ? "window.fakeHeldOpen" : "window.fixtureSecondDisplay"
        while try await page.evaluate("typeof \(held)") != #""function""# {
            try #require(!settled)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!settled)
        if mode != "display" {
            opening.cancel()
        } else {
            _ = try await page.evaluate("(window.fixtureSecondDisplay(), 1)")
        }
        for _ in 0..<500 where !settled { try await Task.sleep(for: .milliseconds(20)) }
        try #require(settled)
        if mode != "display" {
            await #expect(throws: EPUBReaderController.CommandError.closed) { try await opening.value }
            #expect(page.controller.isClosed)
        } else {
            try await opening.value
            #expect(!page.controller.isClosed)
        }
    }

    /// The page's recognizers watch alongside WebKit's own, which still get every touch at once
    /// (selecting text, its menu); on iPadOS, a trackpad's click-drag selects text rather than
    /// swiping. They come off the web view as the reader closes.
    @Test func thePageGesturesLeaveTouchesToWebKitUntilClosed() throws {
        let controller = EPUBReaderController(loadBook: { _ in Data() })
        let recognizers = controller.gestures.recognizers
        #expect(!recognizers.isEmpty)
        for recognizer in recognizers {
            #expect(recognizer.view === controller.webView)
        }
        #if os(iOS)
            let pan = try #require(recognizers.compactMap { $0 as? UIPanGestureRecognizer }.first)
            #expect(recognizers.contains { $0 is UITapGestureRecognizer })
            for recognizer in recognizers {
                #expect(!recognizer.cancelsTouchesInView)
                #expect(!recognizer.delaysTouchesBegan)
                #expect(!recognizer.delaysTouchesEnded)
            }
            #expect(pan.maximumNumberOfTouches == 1)
            #expect(
                pan.allowedTouchTypes
                    == [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) })
            // A pointer's double-click (an iPad's trackpad) selects a word: its first click waits
            // to see it isn't one. A finger's double tap selects nothing, so a tap doesn't wait.
            let taps = recognizers.compactMap { $0 as? UITapGestureRecognizer }
            let tap = try #require(taps.first { $0.numberOfTapsRequired == 1 })
            let doubleClick = try #require(taps.first { $0.numberOfTapsRequired == 2 })
            #expect(doubleClick.allowedTouchTypes == [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)])
            #expect(tap.allowedTouchTypes.contains(NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)))
            let gestures = controller.gestures
            #expect(gestures.gestureRecognizer(tap, shouldRequireFailureOf: doubleClick))
            #expect(!gestures.gestureRecognizer(pan, shouldRequireFailureOf: doubleClick))
            #expect(!gestures.gestureRecognizer(doubleClick, shouldRequireFailureOf: tap))
        #elseif os(macOS)
            for recognizer in recognizers {
                #expect(!recognizer.delaysPrimaryMouseButtonEvents)
            }
        #endif

        controller.close()
        #expect(controller.gestures.recognizers.isEmpty)
        for recognizer in recognizers {
            #expect(recognizer.view == nil)
        }
    }

    #if os(iOS)
        /// A tap held as long as a long press is WebKit's (a selection or a menu), not a turn. It's
        /// the hold that counts: a pointer's click is recognized only after a double-click's wait,
        /// so a short click is often recognized more than the long press's time after it went down.
        @Test func aTapIsJudgedByHowLongItWasHeldNotWhenItWasRecognized() throws {
            let controller = EPUBReaderController(loadBook: { _ in Data() })
            defer { controller.close() }
            let gestures = controller.gestures
            let tap = try #require(gestures.recognizers.compactMap { $0 as? EPUBTapRecognizer }.first)
            let now = ProcessInfo.processInfo.systemUptime
            let longPress = EPUBPageGestures.longPressDuration

            #expect(!gestures.acceptsTap(tap), "nothing pressed yet")
            // A click down 0.1 s, recognized well after the long press's time.
            tap.notePressBegan(at: now - longPress - 0.3)
            tap.notePressEnded(at: now - longPress - 0.2)
            #expect(gestures.acceptsTap(tap))
            // A long press, let go just now.
            tap.notePressBegan(at: now - longPress - 0.1)
            tap.notePressEnded(at: now)
            #expect(!gestures.acceptsTap(tap))
            // Still down.
            tap.notePressBegan(at: now)
            #expect(!gestures.acceptsTap(tap))
        }
    #endif

    /// With real epub.js, a book opened with margins is laid out in the width between them from its
    /// first render, without laying it out again. WebKit runs no animation frames for a page that
    /// isn't on screen, as in the test host, and epub.js renders on them, so they're timers here.
    @Test(.timeLimit(.minutes(1))) func epubJSLaysOutBetweenTheMargins() async throws {
        let page = try await realEPUBJSPage()

        let opening = Task { try await page.open("tiny", settings: ["margins": 10, "spread": "none"]) }
        defer { opening.cancel() }
        let shown = "window.realRendition && window.realRendition.manager && window.realRendition.manager.stage"
        while try await page.evaluate("!!(\(shown))") != "true", page.last("error") == nil {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(page.last("error") == nil)
        let measured = try #require(
            try await page.evaluate(
                """
                [window.innerWidth, window.realRendition.manager.stage.size().width,
                 document.querySelector('.epub-container').getBoundingClientRect().left, window.realResizes]
                """))
        let values = try #require(try JSONSerialization.jsonObject(with: Data(measured.utf8)) as? [Double])
        try #require(values.count == 4)
        let width = values[0]
        #expect(width > 0)
        #expect(abs(values[1] - 0.8 * width) <= 1)
        #expect(abs(values[2] - 0.1 * width) <= 1)
        #expect(values[3] == 0)
    }

    /// With real epub.js, a swipe that starts in the margins, outside epub.js's container, turns the
    /// page as one on the page does: epub.js's snapper gets its touches and decides the direction. A
    /// swipe on the page reaches the snapper once, from epub.js's own listener. The Mac test host has
    /// no touch, so the page claims it before epub.js looks, and the touches are synthesized. A
    /// swipe cancelled past halfway goes back to the page it started on, with no snap after, and
    /// doesn't leave its start behind for the next. One on a section's frame comes from the app's
    /// recognizer, as WebKit runs no listener in a section's sandbox.
    @Test(.timeLimit(.minutes(1))) func aSwipeFromTheMarginsTurnsThePage() async throws {
        let long = "<p>\(String(repeating: "Lorem ipsum dolor sit amet. ", count: 3000))</p>"
        let page = try await realEPUBJSPage(touch: true, book: TinyEPUB.data(chapterBody: long))

        let opening = Task { try await page.open("tiny", settings: ["margins": 10, "spread": "none"]) }
        defer { opening.cancel() }
        let snapper = "window.realRendition && window.realRendition.manager && window.realRendition.manager.snapper"
        // The snapper's scroll offset, as its moves and snaps set it.
        let offset =
            "(function (s) { return Math.round(s.fullsize ? window.scrollX : s.scroller.scrollLeft) })(\(snapper))"
        while try await page.evaluate("!!(\(snapper))") != "true", page.last("error") == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(page.last("error") == nil)
        // Records each snap: 1 for the next page, -1 for the previous, 0 to settle on the one shown.
        // Snaps land at once: WebKit throttles the timers of a page that isn't on screen, which would
        // leave their animations partway.
        _ = try await page.evaluate(
            """
            (function (snapper) {
              snapper.settings.duration = 0
              window.snaps = []
              const snap = snapper.snap
              snapper.snap = function (howMany) {
                window.snaps.push(howMany || 0)
                return snap.apply(snapper, arguments)
              }
              return 1
            })(\(snapper))
            """)
        /// Returns where the pages were scrolled to just before the touch ended.
        @discardableResult
        func swipe(_ target: String, from start: Int, to end: Int, cancelled: Bool = false) async throws -> Int? {
            try await page.evaluate(
                """
                (function (target) {
                  function touch(type, x) {
                    const event = new Event(type, { bubbles: true })
                    const touches = type === 'touchend' || type === 'touchcancel' ? [] : [{ screenX: x, screenY: 300, clientX: x, clientY: 300 }]
                    Object.defineProperty(event, 'touches', { value: touches })
                    target.dispatchEvent(event)
                    // WebKit sends a page that isn't on screen no scroll events, which the snapper
                    // keeps its offset by: this one stands in for the next frame's.
                    const snapper = \(snapper)
                    snapper.scroller.dispatchEvent(new Event('scroll'))
                  }
                  touch('touchstart', \(start))
                  touch('touchmove', \((start + end) / 2))
                  touch('touchmove', \(end))
                  const scrolled = \(offset)
                  touch('\(cancelled ? "touchcancel" : "touchend")', \(end))
                  return scrolled
                })(\(target))
                """
            ).flatMap { Int($0) }
        }
        func scrolled() async throws -> Int? { try await page.evaluate(offset).flatMap { Int($0) } }
        let viewer = "document.getElementById('viewer')"
        // A page's width, once the chapter is laid out in at least three, for the swipes to scroll
        // through.
        let layout = """
            (function (s) {
              const width = Math.round(s.layout.pageWidth * s.layout.divisor)
              const scroller = s.fullsize ? document.scrollingElement : s.scroller
              return width > 0 && scroller.scrollWidth >= width * 3 ? width : 0
            })(\(snapper))
            """
        var width = 0
        for _ in 0..<250 {
            width = try await page.evaluate(layout).flatMap { Int($0) } ?? 0
            if width > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(width > 0)
        // The opening displays its page twice, the second scrolling back to it, and posts where it
        // landed once done: a swipe before then would be undone.
        for _ in 0..<250 where page.last("relocated") == nil && page.last("error") == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(page.last("relocated") != nil)
        _ = try await page.evaluate("(function (s) { s.resizeCanceler = false; return 1 })(\(snapper))")

        try await swipe(viewer, from: 90, to: 10)
        #expect(try await page.evaluate("window.snaps") == "[1]")
        #expect(try await scrolled() == width)
        try await swipe(viewer, from: 10, to: 90)
        #expect(try await page.evaluate("window.snaps") == "[1,-1]")
        #expect(try await scrolled() == 0)
        try await swipe("document.querySelector('.epub-container')", from: 590, to: 510)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1]")
        #expect(try await scrolled() == width)

        // Dragged most of a page on and cancelled: back on the second page, where it started.
        let dragged = try #require(try await swipe(viewer, from: 900, to: 900 - width * 7 / 10, cancelled: true))
        #expect(dragged > width * 3 / 2)
        #expect(try await scrolled() == width)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1]")
        // The next swipe starts afresh.
        try await swipe(viewer, from: 10, to: 90)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1,-1]")
        #expect(try await scrolled() == 0)
        // A tap in the margins has no snap, which would animate back over the turn it asks for.
        try await swipe(viewer, from: 30, to: 33)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1,-1]")
        #expect(try await scrolled() == 0)

        // On a section's frame, whose touches the page can't hear (#684), the app's recognizer hands
        // the swipe in; not one that starts with text selected, which drags the selection.
        func recognizedSwipe(from start: Int, to end: Int) async throws {
            let gestures = page.controller.gestures
            gestures.touchBegan()
            for (phase, x) in [
                (EPUBPageGestures.SwipePhase.start, start), (.move, (start + end) / 2), (.move, end), (.end, end),
            ] {
                gestures.swipe(phase, at: CGPoint(x: x, y: 300))
                _ = try await page.evaluate("\(snapper).scroller.dispatchEvent(new Event('scroll'))")
            }
        }
        #expect(try await page.evaluate("document.elementFromPoint(590, 300).tagName") == #""IFRAME""#)
        try await recognizedSwipe(from: 590, to: 510)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1,-1,1]")
        #expect(try await scrolled() == width)
        _ = try await page.evaluate(
            "(function (doc) { doc.defaultView.getSelection().selectAllChildren(doc.body); return 1 })(\(ReaderPage.section))"
        )
        try await recognizedSwipe(from: 510, to: 590)
        #expect(try await page.evaluate("window.snaps") == "[1,-1,1,-1,1]")
        #expect(try await scrolled() == width)
    }

    // Intent seam fixtures use real epub.js in WKWebView with the EXISTING offscreen timer shim.
    // They prove command snapshots/unknown renderer events, NOT foreground settle or audio seeking.
    private let commandFixtureCFI = "epubcfi(/6/2!/4/2/1:0)"  // Native constant for generated TinyEPUB only.

    private func correlatedOpen(
        on page: ReaderPage, ledger: inout EPUBCommandLedger, location: String? = nil
    ) async throws -> EPUBRelocation {
        let settings = try EPUBSettingsJSON(jsonObject: Data(#"{"themeRules":{},"spread":"none"}"#.utf8))
        let command = EPUBBridgeCommand.open(
            url: URL(string: "absreader://book/tiny.epub")!, location: location,
            locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#, settings: settings)
        let purpose: EPUBCommandPurpose = location == nil ? .open : .restore
        let context = ledger.record(command, purpose: purpose)
        try await page.controller.send(command.jsonData(context: context))
        let result = try await commandRelocation(on: page, context: context)
        let requiredLedgerVerification = ledger.verify(result)
        let verified = try #require(requiredLedgerVerification)
        #expect(verified.context == context && verified.context.purpose == purpose)
        #expect(verified.explicitTargetCFI == nil)
        return result
    }

    private func commandRelocation(
        on page: ReaderPage, context: EPUBCommandContext
    ) async throws -> EPUBRelocation {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            try Task.checkCancellation()
            if let event = page.events.last(where: {
                let correlation = $0["correlation"] as? [String: Any]
                let metadata = correlation?["context"] as? [String: Any]
                return $0["type"] as? String == "commandLocationResult"
                    && metadata?["commandID"] as? String == context.commandID.uuidString
            }) {
                let data = try JSONSerialization.data(withJSONObject: event)
                guard case .commandLocationResult(let result) = try EPUBBridgeEvent.decode(data) else {
                    throw FixtureTimeout.javascript
                }
                return result
            }
            guard ContinuousClock.now < deadline else { throw FixtureTimeout.javascript }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test(.timeLimit(.minutes(1))) func realCommandSnapshotsKeepEqualCFIsDistinctWithoutImplyingPlayback() async throws
    {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated intent fixture.</p>"))
        defer { page.controller.close() }
        var ledger = EPUBCommandLedger()
        let opening = try await correlatedOpen(on: page, ledger: &ledger)
        #expect(opening.startCfi == commandFixtureCFI)
        var ids: Set<UUID> = []
        for purpose in [EPUBCommandPurpose.userNavigation, .userNavigation, .follow, .bookNavigation] {
            let command = EPUBBridgeCommand.display(target: commandFixtureCFI)
            let context = ledger.record(
                command, purpose: purpose, userInitiated: purpose == .userNavigation, targetOrigin: .nativeGenerated)
            ids.insert(context.commandID)
            try await page.controller.send(command.jsonData(context: context))
            let event = try await commandRelocation(on: page, context: context)
            #expect(event.startCfi == opening.startCfi)
            let requiredLedgerVerification = ledger.verify(event)
            let verified = try #require(requiredLedgerVerification)
            #expect(verified.context == context && verified.context.purpose == purpose)
            #expect(verified.explicitTargetCFI == (purpose == .userNavigation ? commandFixtureCFI : nil))
        }
        #expect(ids.count == 4)
        _ = try await correlatedOpen(on: page, ledger: &ledger, location: commandFixtureCFI)
        // No playback controller or seek is wired to these results (including open/follow/restore).
    }

    @Test(.timeLimit(.minutes(1))) func syntheticProgrammaticScrollAndRealLayoutRemainUnknown() async throws {
        let body = (0..<80).map { "<p>Generated paragraph \($0). No authored scripts or book input.</p>" }.joined()
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }
        var ledger = EPUBCommandLedger()
        _ = try await correlatedOpen(on: page, ledger: &ledger)
        let firstEvent = page.events.count
        _ = try await page.evaluateBounded(
            """
            const shown = window.realRendition, scroller = shown.manager.container
            scroller.scrollLeft += shown._layout.delta
            scroller.dispatchEvent(new Event('scroll')) // Explicit offscreen fixture convention; NOT trusted proof.
            await new Promise(resolve => {
              const done = () => { shown.off('relocated', done); resolve() }
              shown.on('relocated', done); shown.reportLocation()
            })
            return 'synthetic-scroll'
            """)
        let settings = try EPUBSettingsJSON(jsonObject: Data(#"{"themeRules":{},"fontScale":120}"#.utf8))
        let command = EPUBBridgeCommand.applySettings(settings)
        let context = ledger.record(command, purpose: .settings)
        try await page.controller.send(command.jsonData(context: context))
        let snapshot = try await commandRelocation(on: page, context: context)
        let requiredLedgerVerification = ledger.verify(snapshot)
        let verified = try #require(requiredLedgerVerification)
        #expect(verified.context == context && verified.context.purpose == .settings)
        #expect(verified.explicitTargetCFI == nil)
        _ = try await page.evaluateBounded(
            """
            const shown = window.realRendition
            await new Promise(resolve => {
              const done = () => { shown.off('relocated', done); resolve() }
              shown.on('relocated', done); shown.resize(900, 600)
            })
            return 'resized'
            """)
        let events = page.events.dropFirst(firstEvent)
        #expect(events.contains { $0["type"] as? String == "relocated" })
        var responses = 0
        for event in events {  // Inspect ALL events, not just ones already labelled unknown.
            let correlation = event["correlation"] as? [String: Any]
            #expect(correlation?["cause"] as? String != "explicitTarget")
            if event["type"] as? String == "commandLocationResult" {
                responses += 1
                let metadata = correlation?["context"] as? [String: Any]
                #expect(metadata?["commandID"] as? String == context.commandID.uuidString)
            } else if event["type"] as? String == "relocated" {
                #expect(correlation == nil)
                #expect(!(event["startCfi"] as? String ?? "").isEmpty)
            }
        }
        #expect(responses == 1)
    }

    @Test(.timeLimit(.minutes(1))) func queuedRealFollowCannotBorrowNewerExplicitTargetIdentity() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated queue fixture.</p>"))
        defer { page.controller.close() }
        var ledger = EPUBCommandLedger()
        let opening = try await correlatedOpen(on: page, ledger: &ledger)
        #expect(opening.startCfi == commandFixtureCFI)
        let command = EPUBBridgeCommand.display(target: commandFixtureCFI)
        let follow = ledger.record(command, purpose: .follow)
        let user = ledger.record(
            command, purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
        let oldJSON = String(decoding: try command.jsonData(context: follow), as: UTF8.self)
        let newJSON = String(decoding: try command.jsonData(context: user), as: UTF8.self)
        _ = try await page.evaluateBounded(
            """
            const older = window.absReader.handle(\(oldJSON))
            const newer = window.absReader.handle(\(newJSON))
            await Promise.all([older, newer])
            return 'complete'
            """)
        let result = try await commandRelocation(on: page, context: user)
        let requiredLedgerVerification = ledger.verify(result)
        let verified = try #require(requiredLedgerVerification)
        #expect(verified.context == user && verified.context.purpose == .userNavigation)
        #expect(verified.explicitTargetCFI == commandFixtureCFI)
        #expect(
            !page.events.contains {
                let correlation = $0["correlation"] as? [String: Any]
                let metadata = correlation?["context"] as? [String: Any]
                return metadata?["commandID"] as? String == follow.commandID.uuidString
            })
    }

    @Test(.timeLimit(.minutes(1))) func rejectedOpenDoesNotCoupleGenerationsOrBlockSettingsBehindNext() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated recovery fixture.</p>"))
        defer { page.controller.close() }
        var ledger = EPUBCommandLedger()
        let settings = try EPUBSettingsJSON(jsonObject: Data(#"{"themeRules":{}}"#.utf8))
        let invalid = EPUBBridgeCommand.open(
            url: URL(string: "https://invalid.example/book.epub")!, location: nil, locations: nil, settings: settings)
        let rejected = ledger.record(invalid, purpose: .open)
        do {
            try await page.controller.send(invalid.jsonData(context: rejected))
            Issue.record("Expected rejection before renderer generation advances")
        } catch {}
        let recovered = try await correlatedOpen(on: page, ledger: &ledger)
        #expect(recovered.correlation?.context.openGeneration == 2)  // Helper required actual verified response.
        let next = ledger.record(.next, purpose: .userNavigation)
        let nextJSON = String(decoding: try EPUBBridgeCommand.next.jsonData(context: next), as: UTF8.self)
        _ = try await page.evaluateBounded(
            """
            window.realRendition.next = () => new Promise(() => {})
            window.absReader.handle(\(nextJSON)).catch(() => {})
            return 'next-pending'
            """)
        let command = EPUBBridgeCommand.applySettings(settings)
        let context = ledger.record(command, purpose: .settings)
        try await page.controller.send(command.jsonData(context: context))
        let snapshot = try await commandRelocation(on: page, context: context)
        let requiredLedgerVerification = ledger.verify(snapshot)
        let result = try #require(requiredLedgerVerification)
        #expect(result.context == context && result.context.purpose == .settings)
        #expect(result.explicitTargetCFI == nil)
    }

    @Test func commandSnapshotsDoNotWriteTheSessionsOrdinaryReadingPlace() throws {
        struct NoBook: EbookFileFetching {
            func downloadEbook(itemID: String, fileIno: String?, to destination: URL, maxBytes: Int) async throws {
                throw URLError(.fileDoesNotExist)
            }
        }
        let request = EbookFileRequest(
            connectionID: UUID(), itemID: "fixture", fileIno: "1", fileExtension: "epub", version: "1")
        let loader = EbookFileLoader(directory: FileManager.default.temporaryDirectory, fetcher: NoBook())
        let model = ReaderContainerModel(
            request: request, kind: .epub, loader: loader, progress: nil, serverProgress: nil)
        let session = EPUBReaderSession(
            model: model, fileURL: URL(filePath: "/nonexistent/fixture.epub"),
            payload: ReaderSettingsPayload(settings: ReaderSettings(), resolvedAppearance: .light))
        defer { session.close() }
        var ledger = EPUBCommandLedger()
        _ = ledger.record(
            .open(
                url: URL(string: "absreader://book/fixture.epub")!, location: nil, locations: nil,
                settings: try EPUBSettingsJSON(jsonObject: Data("{}".utf8))), purpose: .open)
        let context = ledger.record(.next, purpose: .userNavigation)
        func event(_ type: String, cfi: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "type": type, "startCfi": cfi, "endCfi": cfi, "progress": 0.4,
                "href": "fixture.xhtml", "atStart": false, "atEnd": false,
                "correlation": [
                    "context": try JSONSerialization.jsonObject(with: JSONEncoder().encode(context)),
                    "openGeneration": context.openGeneration, "cause": "commandResult",
                ],
            ])
        }
        // Even structurally valid response metadata cannot masquerade as an opening relocation.
        let snapshot = try event("commandLocationResult", cfi: commandFixtureCFI)
        guard case .commandLocationResult = try EPUBBridgeEvent.decode(snapshot) else {
            throw FixtureTimeout.javascript
        }
        session.controller.onEvent(snapshot)
        #expect(model.location == nil && session.contents.currentHref == nil)
        session.controller.onEvent(try event("relocated", cfi: commandFixtureCFI))
        #expect(model.location == .cfi(commandFixtureCFI))
        session.controller.onEvent(try event("commandLocationResult", cfi: "epubcfi(/6/2!/4/2/1:4)"))
        #expect(model.location == .cfi(commandFixtureCFI))
    }

    /// A reader page whose epub.js renders on timers rather than animation frames, which WebKit runs
    /// none of for a page that isn't on screen, as in the test host. Its rendition, once a book is
    /// opened, is `window.realRendition`, and the reader's `resize` calls on it `window.realResizes`.
    /// With `touch`, epub.js finds touch support, as on iPhone and iPad, and swipes to turn pages.
    fileprivate func realEPUBJSPage(
        touch: Bool = false, book: Data = TinyEPUB.data, loadBook: EPUBSchemeHandler.BookLoader? = nil
    ) async throws -> ReaderPage {
        let page = try await ReaderPage(loadBook: loadBook ?? { _ in book })
        let controller = page.controller
        return try await withTaskCancellationHandler {
            do {
                let readyPage = try await configureRealEPUBJSPage(page, touch: touch)
                try Task.checkCancellation()
                return readyPage
            } catch {
                controller.close()
                throw error
            }
        } onCancel: {
            Task { @MainActor in controller.close() }
        }
    }

    private func configureRealEPUBJSPage(_ page: ReaderPage, touch: Bool) async throws -> ReaderPage {
        let webView = page.controller.webView
        webView.frame = CGRect(x: 0, y: 0, width: 1000, height: 600)
        webView.configuration.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.requestAnimationFrame = function (f) {
                      return setTimeout(function () { f(performance.now()) }, 0)
                    }
                    window.cancelAnimationFrame = clearTimeout
                    \(touch ? "window.ontouchstart = null" : "")
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView.reload()
        try await page.waitForReady(count: 2, timeout: .seconds(15))
        // Keeps epub.js's rendition and counts the reader's `resize` calls on it.
        _ = try await page.evaluateBounded(
            """
            return JSON.stringify((function () {
              const real = window.ePub
              window.ePub = function () {
                const book = real.apply(this, arguments)
                const renderTo = book.renderTo
                book.renderTo = function () {
                  const rendition = (window.realRendition = renderTo.apply(book, arguments))
                  window.realResizes = 0
                  const resize = rendition.resize
                  rendition.resize = function () {
                    window.realResizes++
                    return resize.apply(rendition, arguments)
                  }
                  return rendition
                }
                return book
              }
              return 1
            })())
            """)
        return page
    }

    /// Loads a generated section without locations generation unloading its source immediately.
    /// The existing timer shim permits epub.js to start off screen; it proves no visibility.
    private func inspectionPage(book: Data) async throws -> ReaderPage {
        let page = try await realEPUBJSPage(book: book)
        do {
            try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
            return page
        } catch {
            page.controller.close()
            throw error
        }
    }

    private func armBinding(on page: ReaderPage) async throws {
        try await page.controller.send(Data(#"{"type":"armSourceBinding"}"#.utf8))
    }

    private func waitForBinding(on page: ReaderPage) async throws -> EPUBReaderController.SourceInspection {
        for _ in 0..<100 {
            let result = try await page.controller.inspectCurrentViewBinding()
            if result != .unavailable { return result }
            try await Task.sleep(for: .milliseconds(20))
        }
        return .unavailable
    }

    @Test(.timeLimit(.minutes(1))) func serializationHookDoesNotIdentifyTheRenderedPayload() async throws {
        let book = TinyEPUB.data(
            extra: [TinyEPUB.Entry(name: "OEBPS/a.png", body: Data(repeating: 0, count: 16))],
            manifest: #"<item id="image" href="a.png" media-type="image/png"/>"#,
            chapterBody: #"<p>Generated fixture</p><img src="a.png"/>"#)
        let page = try await realEPUBJSPage(book: book)
        defer { page.controller.close() }
        _ = try await page.evaluate(
            """
            (function () {
              const real = window.ePub
              window.serializeInputs = []
              window.ePub = function () {
                const book = real.apply(this, arguments)
                book.spine.hooks.serialize.register(function (input, section) {
                  window.serializeInputs.push({ input, section })
                })
                return book
              }
              return 1
            })()
            """)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        let result = try await page.evaluate(
            """
            (function () {
              const view = window.realRendition.manager.views._views[0], frame = view.iframe
              const inputs = window.serializeInputs.filter(x => x.section === view.section)
              return {
                count: inputs.length,
                attached: frame.isConnected,
                sandbox: frame.getAttribute('sandbox'),
                sameDocument: frame.contentDocument === view.document,
                hookEqualsPayload: inputs.some(x => x.input === frame.srcdoc),
                hookHasOriginal: inputs.some(x => x.input.includes('src="a.png"')),
                payloadHasBlob: frame.srcdoc.includes('src="blob:'),
                liveHasBlob: view.document.querySelector('img').getAttribute('src').startsWith('blob:')
              }
            })()
            """)
        let json = try #require(result)
        let values = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(values["count"] as? Int == 1)
        #expect(values["attached"] as? Bool == true)
        #expect(values["sandbox"] as? String == "allow-same-origin")
        #expect(values["sameDocument"] as? Bool == true)
        #expect(values["hookEqualsPayload"] as? Bool == false)
        #expect(values["hookHasOriginal"] as? Bool == true)
        #expect(values["payloadHasBlob"] as? Bool == true)
        #expect(values["liveHasBlob"] as? Bool == true)
    }

    @Test(.timeLimit(.minutes(1))) func viewLoadProbeCannotDetectAClosedShadowTree() async throws {
        let book = TinyEPUB.data(chapterBody: "<p>Visible 😀 <em>cafe\u{301}</em> text.</p>")
        let page = try await realEPUBJSPage(book: book)
        defer { page.controller.close() }
        _ = try await page.evaluate(
            """
            (function () {
              const real = window.ePub
              window.viewLoadTrace = []
              window.ePub = function () {
                const book = real.apply(this, arguments), renderTo = book.renderTo
                book.renderTo = function () {
                  const rendition = renderTo.apply(this, arguments)
                  rendition.started.then(function () {
                    const manager = rendition.manager, create = manager.createView
                    window.viewLoadTrace.push('started')
                    manager.createView = function () {
                      const view = create.apply(this, arguments), load = view.load
                      window.viewLoadTrace.push(load === manager.View.prototype.load ? 'create' : 'unknown')
                      view.load = function (payload) {
                        window.viewLoadTrace.push(view.settings.method)
                        window.probeView = view
                        window.probePayload = payload
                        const result = load.call(this, payload)
                        window.viewLoadTrace.push(view.iframe.srcdoc === payload ? 'write' : 'mismatch')
                        const onload = view.iframe.onload
                        view.iframe.onload = function (event) {
                          const doc = view.iframe.contentDocument
                          window.probeDocument = doc
                          const expected = new DOMParser().parseFromString(payload, 'text/html')
                          window.viewLoadTrace.push(doc.documentElement.isEqualNode(expected.documentElement)
                            ? 'onload' : 'mismatch')
                          return onload.call(this, event)
                        }
                        return result
                      }
                      return view
                    }
                  })
                  return rendition
                }
                return book
              }
              return 1
            })()
            """)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await page.evaluate("window.viewLoadTrace") == #"["started","create","srcdoc","write","onload"]"#)
        let result = try await page.evaluate(
            """
            (function () {
              const view = window.probeView, doc = window.probeDocument, frame = view.iframe
              const before = doc.documentElement.outerHTML, paragraph = doc.querySelector('p')
              const observer = new MutationObserver(function () {})
              observer.observe(doc, { subtree: true, childList: true, attributes: true, characterData: true })
              // Simulates an unknown privileged writer, not a script from the sandboxed book.
              const shadow = Element.prototype.attachShadow.call(doc.body, { mode: 'closed' })
              const slot = doc.createElement('slot')
              slot.style.clipPath = 'inset(100%)'
              shadow.appendChild(slot)
              const result = {
                sameMarkup: before === doc.documentElement.outerHTML,
                hiddenRoot: doc.body.shadowRoot === null,
                hiddenSlot: paragraph.assignedSlot === null,
                mutations: observer.takeRecords().length,
                clipped: doc.defaultView.getComputedStyle(slot).clipPath === 'inset(100%)',
                sameDocument: frame.contentDocument === doc,
                samePayload: frame.srcdoc === window.probePayload,
                sandbox: frame.getAttribute('sandbox')
              }
              observer.disconnect()
              return result
            })()
            """)
        let json = try #require(result)
        let values = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(values["sameMarkup"] as? Bool == true)
        #expect(values["hiddenRoot"] as? Bool == true)
        #expect(values["hiddenSlot"] as? Bool == true)
        #expect(values["mutations"] as? Int == 0)
        #expect(values["clipped"] as? Bool == true)
        #expect(values["sameDocument"] as? Bool == true)
        #expect(values["samePayload"] as? Bool == true)
        #expect(values["sandbox"] as? String == "allow-same-origin")
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingIsOptInBoundedAndSurvivesSectionReload() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Visible 😀 <em>cafe\u{301}</em>.</p>"))
        defer { page.controller.close() }
        let cached = #"["epubcfi(/6/2!/4/2/1:0)"]"#
        try await page.open("tiny", locations: cached)
        #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
        try await armBinding(on: page)
        try await page.open("tiny", locations: cached)
        // Even a matched view-load observation is never extraction or display authority.
        #expect(try await waitForBinding(on: page) == .unverified)
        #expect(try await page.controller.inspectCurrentViewBinding(nodes: 0) == .invalidLimits)
        #expect(try await page.controller.inspectCurrentViewBinding(nodes: 1) == .limitExceeded)
        #expect(try await page.controller.inspectCurrentViewBinding(units: 1) == .limitExceeded)
        for value in ["null", "{}", "{nodes: 1.5, units: 10}", "{nodes: 1, units: Infinity}"] {
            #expect(try await page.evaluate("window.absReader.inspectViewBinding(\(value))") == #""invalidLimits""#)
        }
        let view = "window.realRendition.manager.views._views[0]"
        _ = try await page.evaluate("(\(view).section.unload(), 1)")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unverified)
        _ = try await page.controller.webView.callAsyncJavaScript(
            "const s = window.realRendition.manager.views._views[0].section; await s.load(window.realRendition.manager.request); return 1",
            arguments: [:], in: nil, contentWorld: .page)
        #expect(try await page.controller.inspectCurrentViewBinding() == .unverified)
        _ = try await page.evaluate("(\(view).section.document.body.firstElementChild.setAttribute('hidden', ''), 1)")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unverified)
        _ = try await page.evaluate("(\(view).document.querySelector('p').firstChild.data = 'changed', 1)")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [ReaderSettings.Theme.light, .dark, .black, .sepia])
    func viewBindingRecognizesReaderTheme(theme: ReaderSettings.Theme) async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        let payload = ReaderSettingsPayload(
            settings: ReaderSettings(theme: theme, lineSpacing: 125, textStroke: 5, spread: .none),
            resolvedAppearance: .light)
        let encoded = try JSONEncoder().encode(payload)
        let settings = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        try await armBinding(on: page)
        try await page.open("tiny", settings: settings, locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        // The recognized theme is still neither visibility nor extraction authority.
        #expect(try await waitForBinding(on: page) == .unverified)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsAlteredReaderTheme() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        let payload = ReaderSettingsPayload(
            settings: ReaderSettings(theme: .light, spread: .none), resolvedAppearance: .light)
        var settings = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        var rules = try #require(settings["themeRules"] as? [String: [String: String]])
        rules["*"]?["opacity"] = "0!important"
        settings["themeRules"] = rules
        try await armBinding(on: page)
        try await page.open("tiny", settings: settings, locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unsupported)
    }

    /// The reader CSP also blocks this inline canary; the isolated control tests sandbox enforcement separately.
    @Test(.timeLimit(.minutes(1))) func generatedUnicodeCFIsRoundTripAllOffsets() async throws {
        let page = try await realEPUBJSPage(
            book: TinyEPUB.data(
                chapterBody: "<p>😀A<em>cafe\u{301}</em> — punctuation.</p>"
                    + "<script>\(bookScriptCanary)</script>"))
        defer { page.controller.close() }
        try await page.openWithDeadline("tiny", timeout: .seconds(15), locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        let result = try await page.evaluateBounded(
            """
            return JSON.stringify((function () {
              const view = window.realRendition.manager.views._views[0], doc = view.document, frame = view.iframe
              const allowsScripts = f => Array.from(f.sandbox).some(token => token.toLowerCase() === 'allow-scripts')
              const mixedCase = document.createElement('iframe')
              mixedCase.setAttribute('sandbox', 'allow-same-origin\\tAlLoW-ScRiPtS')
              const nodes = [], walker = doc.createTreeWalker(doc.querySelector('p'), NodeFilter.SHOW_TEXT)
              while (walker.nextNode()) nodes.push(walker.currentNode)
              let points = 0, ranges = 0, failures = 0
              for (let a = 0; a < nodes.length; a++) for (let i = 0; i <= nodes[a].length; i++) {
                let range = doc.createRange()
                range.setStart(nodes[a], i); range.collapse(true)
                let back = view.contents.range(view.contents.cfiFromRange(range))
                if (back.startContainer !== nodes[a] || back.startOffset !== i ||
                  back.endContainer !== nodes[a] || back.endOffset !== i) failures++
                points++
                for (let b = a; b < nodes.length; b++) for (let j = (a === b ? i : 0); j <= nodes[b].length; j++) {
                  range = doc.createRange()
                  range.setStart(nodes[a], i); range.setEnd(nodes[b], j)
                  back = view.contents.range(view.contents.cfiFromRange(range))
                  if (back.startContainer !== nodes[a] || back.startOffset !== i ||
                    back.endContainer !== nodes[b] || back.endOffset !== j) failures++
                  ranges++
                }
              }
              return {
                lengths: nodes.map(n => n.length), points, ranges, failures,
                sandboxPresent: frame.hasAttribute('sandbox'), scriptsAllowed: allowsScripts(frame),
                mixedCaseControl: allowsScripts(mixedCase),
                canaryPresent: !!doc.querySelector('script'), bookScriptRan: frame.contentWindow.__bookScriptRan === true
              }
            })())
            """)
        let json = try #require(result)
        let values = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(values["lengths"] as? [Int] == [3, 5, 15])
        #expect(values["points"] as? Int == 26)
        #expect(values["ranges"] as? Int == 351)
        #expect(values["failures"] as? Int == 0)
        #expect(values["sandboxPresent"] as? Bool == true)
        #expect(values["scriptsAllowed"] as? Bool == false)
        #expect(values["mixedCaseControl"] as? Bool == true)
        #expect(values["canaryPresent"] as? Bool == true)
        #expect(values["bookScriptRan"] as? Bool == false)
    }

    /// An isolated page without the reader CSP checks the same canary with and without script permission.
    /// This is a sandbox control, not a claim that the reader's CSP permitted the book script.
    @Test(.timeLimit(.minutes(1))) func isolatedSandboxControlExecutesTheCanaryOnlyWhenAllowed() async throws {
        let messages = CanaryMessages()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let scripts = configuration.userContentController
        scripts.add(messages, name: "canary")
        scripts.addUserScript(
            WKUserScript(
                source: """
                    (function () {
                      const payload = '<!doctype html><html><body><script>\(bookScriptCanary)</script></body></html>'
                      const result = {}, frames = []
                      for (const [name, sandbox] of [['allowed', 'allow-same-origin allow-scripts'],
                                                     ['denied', 'allow-same-origin']]) {
                        const frame = document.createElement('iframe')
                        frames.push(frame)
                        frame.setAttribute('sandbox', sandbox)
                        frame.onload = function () {
                          result[name + 'Present'] = !!frame.contentDocument.querySelector('script')
                          result[name + 'Ran'] = frame.contentWindow.__bookScriptRan === true
                          if (Object.keys(result).length === 4) window.webkit.messageHandlers.canary.postMessage(result)
                        }
                        frame.srcdoc = payload
                        document.body.appendChild(frame)
                      }
                    })()
                    """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        defer {
            webView.stopLoading()
            scripts.removeScriptMessageHandler(forName: "canary")
        }
        webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while messages.result == nil {
            try Task.checkCancellation()
            try #require(ContinuousClock.now < deadline, "Isolated canary frames did not load")
            try await Task.sleep(for: .milliseconds(20))
        }
        let result = try #require(messages.result)
        #expect(result["allowedPresent"] == true)
        #expect(result["allowedRan"] == true)
        #expect(result["deniedPresent"] == true)
        #expect(result["deniedRan"] == false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cfiFixtureClosesHungOpenOnTimeoutOrCancellation(cancel: Bool) async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        try await page.fakeEPUBJS(openedHangs: true)
        var finished = false
        let started = ContinuousClock.now
        let opening = Task {
            defer { finished = true }
            try await page.openWithDeadline("tiny", timeout: cancel ? .seconds(45) : .seconds(15))
        }
        let backstop = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            page.controller.close()
        }
        defer {
            opening.cancel()
            backstop.cancel()
            page.controller.close()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while try await page.evaluateBounded(
            "return JSON.stringify(typeof window.fakeHeldOpen === 'function')") != "true"
        {
            try #require(!finished, "Open finished before reaching the held promise")
            try #require(ContinuousClock.now < deadline, "Open never reached the held promise")
            try await Task.sleep(for: .milliseconds(20))
        }
        if cancel { opening.cancel() }
        await #expect(throws: EPUBReaderController.CommandError.closed) { try await opening.value }
        #expect(page.controller.isClosed)
        #expect(started.duration(to: .now) < .seconds(25), "The independent backstop must not settle the open")
    }

    @Test(.timeLimit(.minutes(1))) func cfiFixtureBoundsReadinessAndJavaScriptFailures() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        await #expect(throws: FixtureTimeout.reload) {
            try await page.waitForReady(count: 2, timeout: .milliseconds(100))
        }
        let waiting = Task { try await page.waitForReady(count: 2, timeout: .seconds(30)) }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await #expect(throws: (any Error).self) {
            try await page.evaluateBounded("throw new Error('fixture failure')")
        }
        #expect(!page.controller.isClosed)
        await #expect(throws: FixtureTimeout.javascript) {
            try await page.evaluateBounded(
                "window.fixtureHangingPromise = new Promise(() => {}); await window.fixtureHangingPromise",
                timeout: .milliseconds(100))
        }
        #expect(page.controller.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func cfiFixtureCancelsDeadlineAfterOpenFailure() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        try await page.fakeEPUBJS(displayError: "fixture failure")
        await #expect(throws: (any Error).self) {
            try await page.openWithDeadline("tiny", timeout: .seconds(5))
        }
        try #require(!page.controller.isClosed, "The display must fail before the deadline")
        try await Task.sleep(for: .seconds(6))
        #expect(!page.controller.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func cfiFixtureCancelsHungJavaScript() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        let waiting = Task {
            try await page.evaluateBounded(
                """
                window.fixtureJavaScriptStarted = true
                window.fixtureHangingPromise = new Promise(() => {})
                await window.fixtureHangingPromise
                """, timeout: .seconds(30), backstopTimeout: .seconds(8))
        }
        defer { waiting.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while try await page.evaluateBounded(
            "return JSON.stringify(window.fixtureJavaScriptStarted === true)") != "true"
        {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !page.controller.isClosed {
            try #require(ContinuousClock.now < closeDeadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(page.controller.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func cfiFixtureCancellationWinsRacingJavaScriptCompletion() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        var observedSuccessfulCompletion = false
        var waiting: Task<String?, any Error>?
        waiting = Task {
            try await page.evaluateBounded("return 'complete'", backstopTimeout: .seconds(8)) { success in
                observedSuccessfulCompletion = success
                // This actor cannot run the cancellation handler's Task until after the callback settles.
                waiting?.cancel()
            }
        }
        let task = try #require(waiting)
        defer { task.cancel() }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(observedSuccessfulCompletion)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !page.controller.isClosed {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private enum BackstopExercise: Equatable {
        case backstop, testEscape, failed
    }

    /// Bounds the test of the backstop without relying on either fixture settlement path.
    private func exerciseJavaScriptBackstop(cancel: Bool, suppressBackstop: Bool) async throws -> BackstopExercise {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        let probe = FixtureJavaScriptProbe()
        probe.suppressFinishForTest = true
        probe.suppressBackstopForTest = suppressBackstop
        var finished = false
        let waiting = Task {
            defer { finished = true }
            return try await page.evaluateBounded(
                "return 'complete'", timeout: cancel ? .seconds(30) : .milliseconds(100), probe: probe,
                backstopTimeout: .seconds(2), expectBackstop: !suppressBackstop)
        }

        // Main-actor ownership serializes this with callbacks and the tested backstop. Clearing the
        // slot first makes a late callback or rescue a no-op, without calling either tested path.
        func escapeDirectly() -> Bool {
            guard let result = probe.result, let continuation = result.continuation else { return false }
            result.continuation = nil
            result.watchdog?.cancel()
            result.watchdog = nil
            continuation.resume(throwing: FixtureTimeout.testEscape)
            return true
        }
        defer {
            if !finished { _ = escapeDirectly() }
            waiting.cancel()
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while probe.result?.continuation == nil {
            try #require(!finished, "The fixture evaluation finished before being held")
            try #require(ContinuousClock.now < deadline, "The fixture evaluation did not start")
            try await Task.sleep(for: .milliseconds(20))
        }
        if cancel { waiting.cancel() }

        let backstopDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !finished && ContinuousClock.now < backstopDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        if !finished {
            let escaped = escapeDirectly()
            page.controller.close()
            waiting.cancel()
            #expect(escaped, "Independent escape could not settle the stranded evaluation")
            let cleanupDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !finished && ContinuousClock.now < cleanupDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard finished else {
                Issue.record("Independent escape did not finish the evaluation")
                return .failed
            }
            await #expect(throws: FixtureTimeout.testEscape) { try await waiting.value }
            #expect(!probe.fired, "The tested backstop fired after the independent escape")
            return escaped ? .testEscape : .failed
        }

        await #expect(throws: FixtureTimeout.backstop) { try await waiting.value }
        #expect(probe.fired)
        #expect(page.controller.isClosed)
        return .backstop
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cfiFixtureBackstopRescuesBrokenSettlement(cancel: Bool) async throws {
        #expect(try await exerciseJavaScriptBackstop(cancel: cancel, suppressBackstop: false) == .backstop)
    }

    @Test(.timeLimit(.minutes(1))) func cfiFixtureTestEscapeHandlesMissingBackstop() async throws {
        #expect(try await exerciseJavaScriptBackstop(cancel: false, suppressBackstop: true) == .testEscape)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedViewBindingDisconnectsItsDocumentObserver() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        _ = try await page.evaluate(
            """
            (function () {
              const RealObserver = window.MutationObserver
              window.sectionObserverStats = []
              window.bindingObserverAssignments = { assigned: 0, cleared: 0 }
              const observers = new WeakMap()
              Object.defineProperty(Object.prototype, 'documentObserver', {
                configurable: true,
                get() { return observers.get(this) },
                set(value) {
                  if (value) window.bindingObserverAssignments.assigned++
                  else window.bindingObserverAssignments.cleared++
                  observers.set(this, value)
                }
              })
              window.MutationObserver = class {
                constructor(callback) {
                  const stats = this.stats = { section: false, disconnects: 0, callbacks: 0 }
                  this.inner = new RealObserver((records) => {
                    if (stats.section) stats.callbacks++
                    callback(records, this)
                  })
                }
                observe(target, options) {
                  if (target.nodeType === 9 && target !== document) {
                    this.stats.section = true
                    window.sectionObserverStats.push(this.stats)
                  }
                  this.inner.observe(target, options)
                }
                disconnect() {
                  if (this.stats.section) this.stats.disconnects++
                  this.inner.disconnect()
                }
                takeRecords() { return this.inner.takeRecords() }
              }
              return 1
            })()
            """)
        try await armBinding(on: page)
        try await page.open(
            "tiny", settings: ["themeRules": ["body": ["color": "#000000"]]],
            locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unsupported)
        #expect(try await page.evaluate("window.sectionObserverStats.length") == "1")
        #expect(try await page.evaluate("window.sectionObserverStats[0].disconnects") == "1")
        #expect(try await page.evaluate("window.bindingObserverAssignments") == #"{"assigned":1,"cleared":1}"#)
        let callbacks = try await page.evaluate("window.sectionObserverStats[0].callbacks")
        _ = try await page.evaluate("(\(ReaderPage.section).querySelector('p').textContent = 'changed', 1)")
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await page.evaluate("window.sectionObserverStats[0].callbacks") == callbacks)
        _ = try await page.evaluate("(delete Object.prototype.documentObserver, 1)")
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsInsertedCSSOMOpacity() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        _ = try await page.evaluate(
            """
            (function (doc) {
              const style = doc.getElementById('epubjs-inserted-css-')
              style.sheet.insertRule('p { opacity: 0 !important }', style.sheet.cssRules.length)
              return 1
            })(\(ReaderPage.section))
            """)
        #expect(
            try await page.evaluate("\(ReaderPage.section).getElementById('epubjs-inserted-css-').childNodes.length")
                == "0")
        #expect(
            try await page.evaluate(
                "(function (doc) { return doc.defaultView.getComputedStyle(doc.querySelector('p')).opacity })(\(ReaderPage.section))"
            ) == #""0""#)
        // A privileged control changed CSSOM, not a book script.
        #expect(try await page.controller.inspectCurrentViewBinding() == .unsupported)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingDoesNotProveLayoutDimensionsAreUnchanged() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        // A privileged fixture changes CSSOM, not a book script or the light DOM.
        #expect(
            try await page.evaluate(
                """
                (function (d) {
                  const rule = Array.from(d.getElementById('epubjs-inserted-css-').sheet.cssRules)
                    .find(rule => rule.selectorText === 'img')
                  const before = d.documentElement.outerHTML
                  window.originalWidth = rule.style.getPropertyValue('max-width')
                  const changed = window.originalWidth === '1px' ? '2px' : '1px'
                  rule.style.setProperty('max-width', changed, 'important')
                  return rule.style.getPropertyValue('max-width') === changed &&
                    window.originalWidth !== changed && d.documentElement.outerHTML === before
                })(\(ReaderPage.section))
                """) == "true")
        // This is a rejection-only observation, never authority to extract or display text.
        #expect(try await page.controller.inspectCurrentViewBinding() == .unverified)
        for (value, priority) in [("0px", "important"), ("100001px", "important"), ("1px", "")] {
            _ = try await page.evaluate(
                "(Array.from(\(ReaderPage.section).getElementById('epubjs-inserted-css-').sheet.cssRules).find(rule => rule.selectorText === 'img').style.setProperty('max-width', '\(value)', '\(priority)'), 1)"
            )
            #expect(try await page.controller.inspectCurrentViewBinding() == .unsupported)
        }
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsUnexpectedLiveCSSOM() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated <em>text</em>.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        // These privileged mutations do not execute in a sandboxed EPUB.
        let changes: [(String, String, String, EPUBReaderController.SourceInspection)] = [
            ("clip", "s.insertRule('p { clip-path: inset(100%) }', 2)", "s.deleteRule(2)", .unsupported),
            (
                "mask", "s.insertRule('p { mask-image: linear-gradient(transparent, transparent) }', 2)",
                "s.deleteRule(2)", .unsupported
            ),
            ("filter", "s.insertRule('p { filter: opacity(0) }', 2)", "s.deleteRule(2)", .unsupported),
            ("transform", "s.insertRule('p { transform: scale(0) }', 2)", "s.deleteRule(2)", .unsupported),
            ("animation", "s.insertRule('p { animation: fade 1s }', 2)", "s.deleteRule(2)", .unsupported),
            (
                "deleted", "window.savedRule = s.cssRules[0].cssText; s.deleteRule(0)",
                "s.insertRule(window.savedRule, 0)", .unsupported
            ),
            (
                "nested",
                "window.savedRule = s.cssRules[0].cssText; s.deleteRule(0); s.insertRule('@media all { img { opacity: 0 } }', 0)",
                "s.deleteRule(0); s.insertRule(window.savedRule, 0)", .unsupported
            ),
            (
                "changed declaration", "s.cssRules[0].style.setProperty('opacity', '0')",
                "s.cssRules[0].style.removeProperty('opacity')", .unsupported
            ),
            (
                "declaration cap",
                "window.savedStyle = s.cssRules[0].style.cssText; s.cssRules[0].style.cssText = 'color:red;display:block;position:static;opacity:1;visibility:visible;float:none;clear:none;overflow:visible;transform:none;filter:none;direction:ltr;unicode-bidi:normal;z-index:auto'",
                "s.cssRules[0].style.cssText = window.savedStyle", .unsupported
            ),
            (
                "inaccessible",
                // Pin the sheet wrapper so garbage collection cannot drop the override (#855).
                "d.defaultView.pinnedSheet = s; Object.defineProperty(s, 'cssRules', { configurable: true, get() { throw Error('blocked') } })",
                "delete s.cssRules; delete d.defaultView.pinnedSheet", .unsupported
            ),
            (
                "adopted", "d.adoptedStyleSheets = [new d.defaultView.CSSStyleSheet()]",
                "d.adoptedStyleSheets = []", .unsupported
            ),
            (
                "stylesheet cap",
                "Object.defineProperty(d, 'styleSheets', { configurable: true, value: { length: 3 } })",
                "delete d.styleSheets", .limitExceeded
            ),
            (
                "rule limit", "for (let i = 0; i < 15; i++) s.insertRule('p {}', s.cssRules.length)",
                "while (s.cssRules.length > 2) s.deleteRule(2)", .limitExceeded
            ),
        ]
        for (name, change, restore, result) in changes {
            _ = try await page.evaluate(
                "(function (d) { const s = d.styleSheets[0]; \(change); return 1 })(\(ReaderPage.section))")
            if name == "declaration cap" {
                let count = try await page.evaluate("\(ReaderPage.section).styleSheets[0].cssRules[0].style.length")
                #expect(count.flatMap { Int($0) }.map { $0 > 12 } == true)
            }
            #expect(try await page.controller.inspectCurrentViewBinding() == result, "\(name)")
            _ = try await page.evaluate(
                "(function (d) { const s = d.styleSheets[0]; \(restore); return 1 })(\(ReaderPage.section))")
            // CSSOM changes are not a monotonic revision; this still grants no authority.
            #expect(try await page.controller.inspectCurrentViewBinding() == .unverified, "\(name) restored")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func viewBindingRejectsInsertedOrRemovedStylesheet(insert: Bool) async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        let change =
            insert
            ? "d.head.appendChild(d.createElement('style'))"
            : "d.getElementById('epubjs-inserted-css-').remove()"
        _ = try await page.evaluate("(function (d) { \(change); return 1 })(\(ReaderPage.section))")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsAmbiguousComputedStyleAndViewport() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated <em>text</em>.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        // Simulate computed ancestry values without altering the observed DOM or CSSOM. This
        // exercises the guard, not actual rendering, layout, font loading, or book-script behavior.
        let cases = [
            ("p", "opacity", "0"), ("p", "visibility", "hidden"), ("p", "clip-path", "inset(100%)"),
            ("p", "mask-image", "linear-gradient(transparent, transparent)"), ("p", "filter", "opacity(0)"),
            ("p", "transform", "matrix(0, 0, 0, 0, 0, 0)"), ("p", "animation-name", "fade"),
            ("p", "font-size", "0px"), ("p", "overflow-x", "hidden"),
            ("body", "overflow-x", "hidden"), ("body", "column-width", "auto"),
        ]
        for (tag, property, value) in cases {
            _ = try await page.evaluate(
                """
                (function (d) {
                  const w = d.defaultView, original = w.getComputedStyle
                  w.savedComputedStyle = original
                  w.getComputedStyle = function (element) {
                    const actual = original.call(w, element)
                    return { getPropertyValue: name => element.localName === '\(tag)' && name === '\(property)'
                      ? '\(value)' : actual.getPropertyValue(name) }
                  }
                  return 1
                })(\(ReaderPage.section))
                """)
            #expect(try await page.controller.inspectCurrentViewBinding() == .unsupported, "\(tag) \(property)")
            _ = try await page.evaluate(
                "(function (w) { w.getComputedStyle = w.savedComputedStyle; return 1 })(\(ReaderPage.section).defaultView)"
            )
        }
        // Pin the FontFaceSet wrapper: WebKit does not keep it alive, so garbage collection
        // would otherwise drop the override before inspection and report the real `loaded`. The
        // pin must stay until after the inspection and the status check below. The burst of
        // short-lived allocations (about 10 ms) triggers a collection, so a missing pin fails
        // deterministically here instead of intermittently on slow CI runners (#855).
        _ = try await page.evaluate(
            """
            (function (d) {
              d.defaultView.pinnedFonts = d.fonts
              Object.defineProperty(d.fonts, 'status', { configurable: true, value: 'loading' })
              let count = 0
              for (let i = 0; i < 1000000; i++) count += [i, { i }].length
              return count
            })(\(ReaderPage.section))
            """)
        #expect(try await page.controller.inspectCurrentViewBinding() == .unsupported, "fonts loading")
        #expect(try await page.evaluate("\(ReaderPage.section).fonts.status") == #""loading""#, "fonts override kept")
        _ = try await page.evaluate(
            "(function (d) { delete d.fonts.status; delete d.defaultView.pinnedFonts; return 1 })(\(ReaderPage.section))"
        )
        _ = try await page.evaluate(
            "(Object.defineProperty(window.realRendition.manager.views._views[0].iframe, 'clientWidth', { configurable: true, value: 0 }), 1)"
        )
        #expect(try await page.controller.inspectCurrentViewBinding() == .unsupported, "zero width")
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingDoesNotProveProgrammaticAnimationIsAbsent() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unverified)
        // A privileged control, not a book script, starts an animation with unchanged computed
        // opacity. getAnimations() is used only by the test and has no pre-allocation bound.
        _ = try await page.evaluate(
            "(function (d) { window.fixtureAnimation = d.querySelector('p').animate([{opacity: 1}, {opacity: 1}], {duration: 100000}); return 1 })(\(ReaderPage.section))"
        )
        #expect(try await page.evaluate("\(ReaderPage.section).getAnimations().length") == "1")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unverified)
        _ = try await page.evaluate("(window.fixtureAnimation.cancel(), 1)")
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsChangedWritersSandboxAndFrames() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        let cached = #"["epubcfi(/6/2!/4/2/1:0)"]"#
        let view = "window.realRendition.manager.views._views[0]"
        for mutation in [
            "\(view).settings.method = 'write'",
            "\(view).load = function () {}",
            "\(view).iframe.setAttribute('sandbox', 'allow-same-origin allow-scripts')",
            "\(view).iframe.remove()",
            "\(view).iframe.remove(), \(view).element.appendChild(\(view).iframe)",
            "\(view).iframe.replaceWith(\(view).iframe.cloneNode(false))",
        ] {
            try await armBinding(on: page)
            try await page.open("tiny", locations: cached)
            #expect(try await waitForBinding(on: page) == .unverified)
            _ = try await page.evaluate("(\(mutation), 1)")
            #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
            _ = try await page.evaluate(
                """
                (function () {
                  const view = \(view), frame = view.iframe
                  if (!frame.isConnected) {
                    const replacement = view.element.querySelector('iframe')
                    if (replacement) replacement.remove()
                    view.element.appendChild(frame)
                  }
                  return 1
                })()
                """)
        }
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsAnUnknownWriterBeforeTheFirstLoad() async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: "<p>Generated.</p>"))
        defer { page.controller.close() }
        _ = try await page.evaluate(
            """
            (function () {
              const real = window.ePub
              window.ePub = function () {
                const book = real.apply(this, arguments), renderTo = book.renderTo
                book.renderTo = function () {
                  const rendition = renderTo.apply(this, arguments)
                  rendition.started.then(function () {
                    const manager = rendition.manager, create = manager.createView
                    manager.createView = function () {
                      const view = create.apply(this, arguments), load = view.load
                      view.load = function () { window.unknownWriterCalled = true; return load.apply(this, arguments) }
                      return view
                    }
                  })
                  return rendition
                }
                return book
              }
              return 1
            })()
            """)
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await page.evaluate("window.unknownWriterCalled === true") == "true")
        #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingDoesNotReuseSameURLBookABA() async throws {
        let books = BindingBooks()
        let page = try await realEPUBJSPage(loadBook: { _ in await books.load() })
        defer { page.controller.close() }
        let cached = #"["epubcfi(/6/2!/4/2/1:0)"]"#
        try await armBinding(on: page)
        try await page.open("same", locations: cached)
        #expect(try await waitForBinding(on: page) == .unverified)
        _ = try await page.evaluate(
            "(window.firstBindingFrame = window.realRendition.manager.views._views[0].iframe, window.firstBindingDocument = window.firstBindingFrame.contentDocument, 1)"
        )
        await books.selectB(true)
        try await armBinding(on: page)
        try await page.open("same", locations: cached)
        #expect(try await waitForBinding(on: page) == .unverified)
        await books.selectB(false)
        try await armBinding(on: page)
        try await page.open("same", locations: cached)
        #expect(try await waitForBinding(on: page) == .unverified)
        #expect(
            try await page.evaluate(
                "!window.firstBindingFrame.isConnected && window.firstBindingDocument !== window.realRendition.manager.views._views[0].document"
            ) == "true")
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            #"<span><template shadowrootmode="closed">hidden</template>light</span>"#,
            #"<my-widget>custom</my-widget>"#,
            #"<p is="custom-paragraph">customized built-in</p>"#,
            #"<p onclick="window.executed = true">inline handler</p>"#,
            #"<input value="native control"/>"#,
            #"<script>window.executed = true</script><p>script</p>"#,
            #"<style>p { display: none }</style><p>hidden</p>"#,
            #"<svg xmlns="http://www.w3.org/2000/svg"><text>svg</text></svg>"#,
            #"<iframe src="about:blank"></iframe>"#,
            #"<img src="data:image/png;base64,AA=="/>"#,
        ])
    func viewBindingRejectsUnsafeAuthorContent(body: String) async throws {
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .unsupported)
        #expect(
            try await page.evaluate("document.querySelector('.epub-container iframe').getAttribute('sandbox')")
                == #""allow-same-origin""#)
        _ = try await page.evaluate(
            "(function (doc) { const target = doc.querySelector('[onclick]'); if (target) target.dispatchEvent(new Event('click')); return 1 })(\(ReaderPage.section))"
        )
        #expect(try await page.evaluate("\(ReaderPage.section).defaultView.executed === true") == "false")
        _ = try await page.evaluate(
            "(window.realRendition.manager.views._views[0].iframe.remove(), 1)"
        )
        #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
        _ = try await page.evaluate(
            "(function (view) { view.element.appendChild(view.iframe); return 1 })(window.realRendition.manager.views._views[0])"
        )
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsOversizePayload() async throws {
        let book = TinyEPUB.data(chapterBody: "<p>\(String(repeating: "x", count: 70_000))</p>")
        let page = try await realEPUBJSPage(book: book)
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .limitExceeded)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsExcessiveDepth() async throws {
        let body = String(repeating: "<span>", count: 140) + "text" + String(repeating: "</span>", count: 140)
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .limitExceeded)
    }

    @Test(.timeLimit(.minutes(1))) func viewBindingRejectsExcessiveNodeCount() async throws {
        let body = "<p>" + String(repeating: "<br/>", count: 4096) + "</p>"
        let page = try await realEPUBJSPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }
        try await armBinding(on: page)
        try await page.open("tiny", locations: #"["epubcfi(/6/2!/4/2/1:0)"]"#)
        #expect(try await waitForBinding(on: page) == .limitExceeded)
    }

    @Test(.timeLimit(.minutes(1))) func sourceInspectionRejectsInvalidLimitsAndBoundsWork() async throws {
        let book = TinyEPUB.data(chapterBody: "<p>Visible 😀 <em>cafe\u{301}</em> text.</p>")
        let page = try await inspectionPage(book: book)
        defer { page.controller.close() }

        // Unverified is a rejection, not permission to extract or a visibility or CFI claim.
        #expect(try await page.controller.inspectCurrentSource() == .unverified)
        #expect(try await page.controller.inspectCurrentSource(nodes: 0) == .invalidLimits)
        #expect(try await page.controller.inspectCurrentSource(nodes: 4097) == .invalidLimits)
        #expect(try await page.controller.inspectCurrentSource(units: 0) == .invalidLimits)
        #expect(try await page.controller.inspectCurrentSource(units: 65537) == .invalidLimits)
        #expect(try await page.controller.inspectCurrentSource(nodes: 1) == .limitExceeded)
        #expect(try await page.controller.inspectCurrentSource(units: 1) == .limitExceeded)
        for value in ["null", "{}", "{nodes: 1.5, units: 10}", "{nodes: 1, units: Infinity}"] {
            #expect(try await page.evaluate("window.absReader.inspectSource(\(value))") == #""invalidLimits""#)
        }
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            #"<p hidden="hidden">hidden</p>"#,
            #"<p style="opacity:0">hidden</p>"#,
            #"<p style="clip-path:inset(100%)">hidden</p>"#,
            #"<p style="overflow:hidden;height:0">hidden</p>"#,
            #"<style>p { display:none }</style><p>hidden</p>"#,
            #"<script>window.scriptRan = true</script><p>text</p>"#,
        ])
    func sourceInspectionRejectsUnsupportedGeneratedContent(body: String) async throws {
        let page = try await inspectionPage(book: TinyEPUB.data(chapterBody: body))
        defer { page.controller.close() }

        #expect(try await page.controller.inspectCurrentSource() == .unsupported)
        #expect(
            try await page.evaluate("document.querySelector('.epub-container iframe').getAttribute('sandbox')")
                == #""allow-same-origin""#)
        #expect(try await page.evaluate("\(ReaderPage.section).defaultView.scriptRan === true") == "false")
    }

    @Test(.timeLimit(.minutes(1))) func sourceInspectionRejectsLinkedStylesAndOversizeText() async throws {
        let css = TinyEPUB.Entry(name: "OEBPS/a.css", body: Data("p { display:none }".utf8))
        let styled = TinyEPUB.data(
            extra: [css], manifest: #"<item id="css" href="a.css" media-type="text/css"/>"#,
            chapterBody: #"<link rel="stylesheet" href="a.css"/><p>hidden</p>"#)
        let styledPage = try await inspectionPage(book: styled)
        defer { styledPage.controller.close() }
        #expect(try await styledPage.controller.inspectCurrentSource() == .unsupported)

        let long = TinyEPUB.data(chapterBody: "<p>\(String(repeating: "x", count: 1000))</p>")
        let longPage = try await inspectionPage(book: long)
        defer { longPage.controller.close() }
        #expect(try await longPage.controller.inspectCurrentSource(units: 100) == .limitExceeded)
    }

    @Test(.timeLimit(.minutes(1))) func sourceInspectionRejectsStaleSourcesAndFrames() async throws {
        let page = try await inspectionPage(book: TinyEPUB.data(chapterBody: "<p>One <em>two</em>.</p>"))
        defer { page.controller.close() }
        let section = "window.realRendition.manager.views._views[0].section"
        let cached = #"["epubcfi(/6/2!/4/2/1:0)"]"#

        _ = try await page.evaluate("(\(section).document.body.firstElementChild.setAttribute('hidden', ''), 1)")
        #expect(try await page.controller.inspectCurrentSource() == .unsupported)
        try await page.open("tiny", locations: cached)
        _ = try await page.evaluate("(\(section).document = document.implementation.createHTMLDocument('new'), 1)")
        #expect(try await page.controller.inspectCurrentSource() == .unavailable)
        try await page.open("tiny", locations: cached)
        _ = try await page.evaluate(
            "(window.realRendition.manager.views._views.push(window.realRendition.manager.views._views[0]), 1)")
        #expect(try await page.controller.inspectCurrentSource() == .ambiguous)
        _ = try await page.evaluate("(window.realRendition.manager.views._views.pop(), 1)")
        _ = try await page.evaluate("(\(ReaderPage.section).body.setAttribute('style', 'opacity:0'), 1)")
        // Even after the rendered DOM changes, unverified never authorizes that document.
        #expect(try await page.controller.inspectCurrentSource() == .unverified)
        _ = try await page.evaluate("(\(section).unload(), 1)")
        #expect(try await page.controller.inspectCurrentSource() == .unavailable)
        try await page.open("tiny", locations: cached)
        _ = try await page.evaluate(
            """
            (function () {
              const frame = window.navigatingInspectionFrame = document.querySelector('.epub-container iframe')
              window.oldInspectionDocument = frame.contentDocument
              frame.removeAttribute('srcdoc')
              frame.src = 'about:blank'
              return 1
            })()
            """)
        let navigated = """
            window.navigatingInspectionFrame.isConnected && window.navigatingInspectionFrame.contentDocument &&
            window.oldInspectionDocument !== window.navigatingInspectionFrame.contentDocument
            """
        for _ in 0..<500 {
            if try await page.evaluate(navigated) == "true" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try await page.evaluate(navigated) == "true")
        let afterNavigation = try await page.controller.inspectCurrentSource()
        #expect(afterNavigation == .unavailable || afterNavigation == .unverified)
        try await page.open("tiny", locations: cached)
        _ = try await page.evaluate("(window.oldInspectionFrame = document.querySelector('.epub-container iframe'), 1)")
        try await page.open("tiny", locations: cached)
        #expect(try await page.evaluate("window.oldInspectionFrame.isConnected") == "false")
        // A new book is still only a candidate, not an authorization for the replaced frame.
        #expect(try await page.controller.inspectCurrentSource() == .unverified)
        _ = try await page.evaluate("(document.querySelector('.epub-container iframe').remove(), 1)")
        #expect(try await page.controller.inspectCurrentSource() == .unavailable)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func closingSettlesAPendingSourceInspection(binding: Bool) async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        let operation = binding ? "inspectViewBinding" : "inspectSource"
        func inspect() async throws -> EPUBReaderController.SourceInspection {
            if binding { return try await page.controller.inspectCurrentViewBinding() }
            return try await page.controller.inspectCurrentSource()
        }
        _ = try await page.evaluate("(window.absReader.\(operation) = () => 'authorized', 1)")
        await #expect(throws: EPUBReaderController.CommandError.invalidInspectionResult) {
            try await inspect()
        }
        _ = try await page.evaluate(
            """
            (function () {
              window.inspectionArmed = false
              window.absReader.\(operation) = function () {
                window.inspectionArmed = true
                return new Promise(function () {})
              }
              return 1
            })()
            """)
        var settled = false
        let inspection = Task {
            defer { settled = true }
            return try await inspect()
        }
        defer { inspection.cancel() }
        for _ in 0..<500 {
            if try await page.evaluate("window.inspectionArmed") == "true" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try await page.evaluate("window.inspectionArmed") == "true")
        page.controller.close()
        for _ in 0..<500 where !settled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(settled)
        if settled {
            await #expect(throws: EPUBReaderController.CommandError.closed) { try await inspection.value }
        }
        await #expect(throws: EPUBReaderController.CommandError.closed) {
            try await inspect()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledInspectionRetainsTheSlotUntilWebKitReplies() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        defer { page.controller.close() }
        _ = try await page.evaluate(
            """
            (function () {
              window.absReader.inspectSource = () => new Promise(resolve => { window.finishInspection = resolve })
              window.bindingInspections = 0
              window.absReader.inspectViewBinding = () => {
                window.bindingInspections++
                return 'unavailable'
              }
              return 1
            })()
            """)
        var settled = false
        let inspection = Task {
            defer { settled = true }
            return try await page.controller.inspectCurrentSource()
        }
        defer { inspection.cancel() }
        let isArmed = "typeof window.finishInspection === 'function'"
        for _ in 0..<500 {
            if try await page.evaluate(isArmed) == "true" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try await page.evaluate(isArmed) == "true")
        await #expect(throws: EPUBReaderController.CommandError.inspectionInProgress) {
            try await page.controller.inspectCurrentViewBinding()
        }
        inspection.cancel()
        for _ in 0..<500 where !settled { try await Task.sleep(for: .milliseconds(20)) }
        try #require(settled)
        await #expect(throws: CancellationError.self) { try await inspection.value }
        await #expect(throws: EPUBReaderController.CommandError.inspectionInProgress) {
            try await page.controller.inspectCurrentViewBinding()
        }
        #expect(try await page.evaluate("window.bindingInspections") == "0")

        _ = try await page.evaluate("(window.finishInspection('unverified'), 1)")
        for _ in 0..<500 {
            do {
                #expect(try await page.controller.inspectCurrentViewBinding() == .unavailable)
                #expect(try await page.evaluate("window.bindingInspections") == "1")
                return
            } catch EPUBReaderController.CommandError.inspectionInProgress {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        Issue.record("WebKit's reply did not free the inspection slot")
    }

    /// Cached locations that aren't an array of CFIs aren't loaded; they're generated afresh.
    @Test(.timeLimit(.minutes(1))) func unusableCachedLocationsAreRegenerated() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()

        try await page.open("tiny", locations: "null")
        #expect(try await page.evaluate("window.fakeLoadedLocations === undefined") == "true")
        #expect(try await page.evaluate("window.fakeGenerated") == "true")

        try await page.open("tiny", locations: #"["epubcfi(/6/2)"]"#)
        #expect(try await page.evaluate("window.fakeLoadedLocations") == #"["epubcfi(/6/2)"]"#)
    }

    /// Replacing a book settles a display it left pending, and its pending display doesn't silence
    /// the new book's display errors.
    @Test(.timeLimit(.minutes(1))) func replacingABookSettlesItsPendingDisplay() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(displayHangs: true)
        let first = Task { try await page.open("first") }
        while try await page.evaluate("window.fakeDisplays > 0") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await page.evaluate("window.fakeOptions.displayHangs = false")

        try await page.open("second")
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(page.last("error") == nil)

        _ = try await page.evaluate("window.fakeRendition.emit('displayerror', new Error('Bad link'))")
        let error = try await page.next("error")
        #expect(error["phase"] as? String == "display")
        #expect(error["message"] as? String == "Bad link")
    }

    /// Without a navigation document epub.js has no page list, which every relocation reads.
    @Test(.timeLimit(.minutes(1))) func aBookWithoutNavigationStillHasAPageList() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(navigation: false)

        try await page.open("tiny")

        #expect(try await page.evaluate("window.fakeBook.pageList.pageFromCfi('epubcfi(/6/2)')") == "-1")
    }

    /// A book replaced before epub.js opens it (which a broken package never does) fails its `open`.
    @Test(.timeLimit(.minutes(1))) func replacingABookBeforeItOpensSettlesTheOldOpen() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(openedHangs: true)
        let first = Task { try await page.open("first") }
        while try await page.evaluate("typeof window.fakeHeldOpen") != #""function""# {
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await page.evaluate("window.fakeOptions.openedHangs = false")

        try await page.open("second")

        await #expect(throws: (any Error).self) { try await first.value }
        #expect(page.last("error") == nil)
    }

    /// Closing the reader (it was dismissed) settles an `open` that would never finish, so the
    /// task awaiting it doesn't keep the web view alive; nothing more is sent or posted.
    @Test(.timeLimit(.minutes(1))) func closingSettlesAPendingOpen() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(openedHangs: true)
        var settled = false
        let opening = Task {
            defer { settled = true }
            try await page.open("tiny")
        }
        while try await page.evaluate("typeof window.fakeHeldOpen") != #""function""# {
            try await Task.sleep(for: .milliseconds(20))
        }
        let posted = page.events.count

        page.controller.close()
        for _ in 0..<500 where !settled { try await Task.sleep(for: .milliseconds(20)) }

        #expect(settled)
        if settled { await #expect(throws: EPUBReaderController.CommandError.closed) { try await opening.value } }
        await #expect(throws: EPUBReaderController.CommandError.closed) {
            try await page.controller.send(Data(#"{"type":"next"}"#.utf8))
        }
        #expect(page.events.count == posted)
    }

    /// A section that fails to display releases epub.js's queue, so `next` and `prev` still run,
    /// whether a command displayed it or epub.js did.
    @Test(.timeLimit(.minutes(1))) func aFailedDisplayReleasesEpubJSsQueue() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(displayError: "No such section")

        await #expect(throws: (any Error).self) { try await page.open("tiny") }
        #expect(try await page.evaluate("window.fakeReleased") == "1")

        _ = try await page.evaluate("window.fakeRendition.emit('displayerror', new Error('Bad link'))")
        #expect(try await page.evaluate("window.fakeReleased") == "2")
    }

    /// The table of contents' links are relative to the package, as the spine and `relocated` are,
    /// not to the navigation document they're in.
    @Test(.timeLimit(.minutes(1))) func tableOfContentsLinksAreRelativeToThePackage() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        let toc: [[String: Any]] = [
            ["id": "one", "label": "One", "href": "../text/c1.xhtml#p2", "subitems": [["href": "c%201.xhtml"]]],
            ["id": "away", "label": "Away", "href": "https://example.com/c1.xhtml"],
        ]
        try await page.fakeEPUBJS(toc: toc, navPath: "nav/toc.xhtml")

        try await page.open("tiny")

        let items = try #require(try await page.next("toc")["items"] as? [[String: Any]])
        #expect(items.map { $0["href"] as? String } == ["text/c1.xhtml#p2", "https://example.com/c1.xhtml"])
        let subitems = try #require(items.first?["subitems"] as? [[String: Any]])
        #expect(subitems.map { $0["href"] as? String } == ["nav/c 1.xhtml"])
    }

    /// A navigation document above the package's folder: its links stay relative to the package.
    @Test(.timeLimit(.minutes(1))) func tableOfContentsLinksAboveThePackageKeepTheirParent() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        let toc: [[String: Any]] = [["id": "one", "label": "One", "href": "text/c1.xhtml#p2"]]
        try await page.fakeEPUBJS(toc: toc, navPath: "../nav.xhtml", packageDirectory: "/OEBPS/package/")

        try await page.open("tiny")

        let items = try #require(try await page.next("toc")["items"] as? [[String: Any]])
        #expect(items.map { $0["href"] as? String } == ["../text/c1.xhtml#p2"])
    }

    /// An unlinked heading (a group of chapters) stays unlinked rather than resolving to the
    /// navigation document, so the contents list gives way to its chapters.
    @Test(.timeLimit(.minutes(1))) func anUnlinkedHeadingStaysUnlinked() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        let toc: [[String: Any]] = [
            ["id": "part", "label": "Part One", "subitems": [["id": "one", "label": "One", "href": "c1.xhtml"]]],
            ["id": "blank", "label": "Blank", "href": " "],
        ]
        try await page.fakeEPUBJS(toc: toc, navPath: "toc.xhtml")

        try await page.open("tiny")

        let event = try await page.next("toc")
        let items = try #require(event["items"] as? [[String: Any]])
        #expect(items.map { $0["href"] as? String } == ["", ""])
        let message = try #require(EPUBMessageHandler.json(from: event))
        let contents = try #require(EPUBTableOfContents.decode(message))
        #expect(contents.entries == [EPUBContentsEntry(id: 0, label: "One", href: "c1.xhtml", level: 0)])
    }

    /// How a table of contents is too large: in bytes or in entries, both found while its entries
    /// are made, or only once serialised (control characters, escaped to six bytes each).
    enum OversizedTOC: String, CaseIterable {
        case bytes, entries, escaped

        var toc: [[String: Any]] {
            switch self {
            case .bytes:
                (0..<200).map { ["id": "\($0)", "label": "Chapter \($0)", "href": "c1.xhtml"] }
            case .entries:
                (0..<5).map { ["id": "\($0)", "label": "Chapter \($0)", "href": "c1.xhtml"] }
            case .escaped:
                [["id": "one", "label": "One" + String(repeating: "\u{1}", count: 40), "href": "c1.xhtml"]]
            }
        }

        var limits: String {
            switch self {
            case .bytes: "window.absReaderTOCMaxBytes = 1000"
            case .entries: "window.absReaderTOCMaxEntries = 3"
            case .escaped: "window.absReaderTOCMaxBytes = 250"
            }
        }
    }

    /// A table of contents too large for the bridge is reported as failing rather than posted
    /// (Swift would drop it), so the contents sheet doesn't wait for it for good; one over its
    /// budget is refused before it's serialised, so a crafted book can't exhaust the page's memory.
    @Test(.timeLimit(.minutes(1)), arguments: OversizedTOC.allCases)
    func anOversizedTableOfContentsIsReported(_ oversized: OversizedTOC) async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(toc: oversized.toc)
        _ = try await page.evaluate(oversized.limits)
        _ = try await page.evaluate(
            """
            (function () {
              const stringify = JSON.stringify
              window.tocSerialized = 0
              JSON.stringify = function (value) {
                if (value && value.type === 'toc') window.tocSerialized += 1
                return stringify.apply(JSON, arguments)
              }
              return 1
            })()
            """)

        try await page.open("tiny")
        let error = try await page.next("error")

        #expect(error["phase"] as? String == "toc")
        #expect(error["message"] as? String == "The table of contents is too large")
        #expect(page.last("toc") == nil)
        #expect(try await page.evaluate("window.tocSerialized") == (oversized == .escaped ? "1" : "0"))
    }

    /// A table of contents nested deeper than the bridge can carry is reported as failing rather
    /// than posted, so the contents sheet doesn't wait for it for good.
    @Test(.timeLimit(.minutes(1))) func aDeeplyNestedTableOfContentsIsReported() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        var item: [String: Any] = ["id": "deep", "label": "Deep", "href": "c1.xhtml"]
        for _ in 0..<70 { item = ["id": "level", "label": "Level", "href": "c1.xhtml", "subitems": [item]] }
        try await page.fakeEPUBJS(toc: [item])

        try await page.open("tiny")
        let error = try await page.next("error")

        #expect(error["phase"] as? String == "toc")
        #expect(error["message"] as? String == "The table of contents is nested too deeply")
        #expect(page.last("toc") == nil)
    }

    /// epub.js's `displayerror` doesn't say whose display failed, so a display queued behind one
    /// that fails still runs, rather than failing with it.
    @Test(.timeLimit(.minutes(1))) func aFailedDisplayDoesNotFailTheNextOne() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(displayError: "No such section", failTarget: "bad.xhtml")
        try await page.open("tiny")

        let bad = Task { try await page.controller.send(Data(#"{"type":"display","target":"bad.xhtml"}"#.utf8)) }
        while try await page.evaluate("typeof window.fakeFail") != #""function""# {
            try await Task.sleep(for: .milliseconds(20))
        }
        let good = Task { try await page.controller.send(Data(#"{"type":"display","target":"good.xhtml"}"#.utf8)) }
        try await Task.sleep(for: .milliseconds(300))
        _ = try await page.evaluate("window.fakeFail()")

        await #expect(throws: (any Error).self) { try await bad.value }
        await #expect(throws: Never.self) { try await good.value }
    }

    /// The blob URLs epub.js makes for a book's assets, and the bridge's rewritten style sheets, are
    /// revoked when another book replaces it.
    @Test(.timeLimit(.minutes(1))) func aClosedBooksBlobsAreRevoked() async throws {
        let manifest =
            #"<item id="a" href="a.png" media-type="image/png"/>"#
            + #"<item id="css" href="style.css" media-type="text/css"/>"#
        let extra = [
            TinyEPUB.Entry(name: "OEBPS/a.png", body: Data(count: 16)),
            TinyEPUB.Entry(name: "OEBPS/style.css", body: Data("a.png".utf8)),
        ]
        let page = try await ReaderPage(loadBook: { id in
            guard id == "first" else { throw URLError(.fileDoesNotExist) }
            return TinyEPUB.data(extra: extra, manifest: manifest)
        })
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            const ePub = window.ePub
            window.ePub = function (data, options) { return (window.testBook = ePub(data, options)) }
            const create = URL.createObjectURL
            const revoke = URL.revokeObjectURL
            window.testCreated = []
            window.testRevoked = []
            URL.createObjectURL = function (blob) { const url = create(blob); window.testCreated.push(url); return url }
            URL.revokeObjectURL = function (url) { window.testRevoked.push(url); revoke(url) }
            1
            """)
        let opening = Task { try await page.open("first") }
        defer { opening.cancel() }
        while try await page.evaluate("window.testBook !== undefined") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await page.controller.webView.callAsyncJavaScript(
            "await window.testBook.opened", arguments: [:], in: nil, contentWorld: .page)
        #expect(try await page.evaluate("window.testCreated.length") == "3")

        await #expect(throws: (any Error).self) { try await page.open("second") }

        #expect(
            try await page.evaluate("window.testCreated.every((url) => window.testRevoked.includes(url))") == "true")
    }

    /// epub.js copies an asset out of the archive once per listing, all at once, so a book listing
    /// one twice is refused.
    @Test(.timeLimit(.minutes(1))) func anAssetListedTwiceIsRefused() async throws {
        let manifest =
            #"<item id="a" href="a.png" media-type="image/png"/>"#
            + #"<item id="b" href="./a.png" media-type="image/png"/>"#
        let png = TinyEPUB.Entry(name: "OEBPS/a.png", body: Data(count: 16))
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(extra: [png], manifest: manifest) })

        await #expect(throws: (any Error).self) { try await page.open("twice") }

        let error = try #require(page.last("error"))
        #expect(error["phase"] as? String == "open")
        #expect(error["message"] as? String == "The book lists a file more than once")
    }

    /// How the real epub.js, once the book opens, rewrites `text` as a style sheet and as a
    /// section, for a book listing the assets `listed` and containing only `present`, within a
    /// rewrite `budget` (characters) if given; then the style sheet a section linking to it gets.
    /// A missing style sheet reads as empty.
    private func rewritten(
        _ text: String, listed: [String], present: [String], budget: Int = 0
    ) async throws -> [String] {
        let manifest =
            listed.map { #"<item id="i\#($0)" href="\#($0)" media-type="image/png"/>"# }.joined()
            + #"<item id="css" href="style.css" media-type="text/css"/>"#
        let extra =
            present.map { TinyEPUB.Entry(name: "OEBPS/\($0)", body: Data(count: 16)) }
            + [TinyEPUB.Entry(name: "OEBPS/style.css", body: Data(text.utf8))]
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(extra: extra, manifest: manifest) })
        // Keeps the real book, and the blobs epub.js makes, where the test can read them.
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            const ePub = window.ePub
            window.ePub = function (data, options) { return (window.testBook = ePub(data, options)) }
            const create = URL.createObjectURL
            window.testBlobs = {}
            URL.createObjectURL = function (blob) { const url = create(blob); window.testBlobs[url] = blob; return url }
            window.absReaderRewriteBudget = \(budget)
            1
            """)
        let opening = Task { try await page.open("assets") }
        defer { opening.cancel() }
        while try await page.evaluate("window.testBook !== undefined") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }

        let texts = try await page.controller.webView.callAsyncJavaScript(
            """
            await window.testBook.opened
            const resources = window.testBook.resources
            const css = resources.replacementUrls[resources.urls.indexOf('style.css')]
            const linked = resources.substitute('style.css', '/OEBPS/c1.xhtml')
            return [
              css ? await window.testBlobs[css].text() : '', resources.substitute(text, '/OEBPS/c1.xhtml'),
              window.testBlobs[linked] ? await window.testBlobs[linked].text() : linked
            ]
            """, arguments: ["text": text], contentWorld: .page)
        return try #require(texts as? [String])
    }

    /// Each asset's URL is swapped for its blob URL once, in style sheets and sections alike, not
    /// again inside the blob URLs the earlier swaps put in.
    @Test(.timeLimit(.minutes(1))) func assetURLsAreSubstitutedOnce() async throws {
        let names = ["a", "b", "c", "d"]
        let texts = try await rewritten("a b c d", listed: names, present: names)

        #expect(texts.map { $0.components(separatedBy: "blob:").count - 1 } == [4, 4, 4])
    }

    /// An asset missing from the archive stays unresolved without shifting the others onto the
    /// wrong blob URLs, as epub.js's own list of replacements does.
    @Test(.timeLimit(.minutes(1))) func aMissingAssetLeavesTheOthersMapped() async throws {
        let texts = try await rewritten("a.png b.png", listed: ["a.png", "b.png"], present: ["b.png"])

        let blob = try Regex("blob:[^ ]+")
        #expect(texts.map { $0.replacing(blob, with: "BLOB") } == ["a.png BLOB", "a.png BLOB", "a.png BLOB"])
    }

    /// A style sheet or section whose rewrite would grow past the budget is emptied (a style sheet,
    /// so sections linking to it get the empty one, not the original) or left as it was (a section).
    @Test(.timeLimit(.minutes(1))) func aRewriteOverTheBudgetIsSkipped() async throws {
        let text = Array(repeating: "a.png", count: 100).joined(separator: " ")
        let texts = try await rewritten(text, listed: ["a.png"], present: ["a.png"], budget: 1000)

        #expect(texts == ["", text, ""])
    }

    /// What all a book's style sheets grow by is budgeted too, since the book keeps them until it
    /// closes: past it, a sheet within its own budget is emptied all the same.
    @Test(.timeLimit(.minutes(1)), arguments: [(3000, 2), (0, 5)])
    func styleSheetsGrowingPastTheBooksBudgetAreEmptied(budget: Int, rewrittenSheets: Int) async throws {
        let sheets = (0..<5).map { "s\($0).css" }
        let manifest =
            #"<item id="a" href="a.png" media-type="image/png"/>"#
            + sheets.map { #"<item id="\#($0)" href="\#($0)" media-type="text/css"/>"# }.joined()
        let text = Array(repeating: "a.png", count: 20).joined(separator: " ")
        let extra =
            [TinyEPUB.Entry(name: "OEBPS/a.png", body: Data(count: 16))]
            + sheets.map { TinyEPUB.Entry(name: "OEBPS/\($0)", body: Data(text.utf8)) }
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(extra: extra, manifest: manifest) })
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            const ePub = window.ePub
            window.ePub = function (data, options) { return (window.testBook = ePub(data, options)) }
            const create = URL.createObjectURL
            window.testBlobs = {}
            URL.createObjectURL = function (blob) { const url = create(blob); window.testBlobs[url] = blob; return url }
            window.absReaderSheetsRewriteBudget = \(budget)
            1
            """)
        let opening = Task { try await page.open("sheets") }
        defer { opening.cancel() }
        while try await page.evaluate("window.testBook !== undefined") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }

        let texts = try await page.controller.webView.callAsyncJavaScript(
            """
            await window.testBook.opened
            const resources = window.testBook.resources
            return Promise.all(sheets.map(function (sheet) {
              return window.testBlobs[resources.replacementUrls[resources.urls.indexOf(sheet)]].text()
            }))
            """, arguments: ["sheets": sheets], contentWorld: .page)

        let rewritten = try #require(texts as? [String])
        #expect(rewritten.filter { $0.contains("blob:") }.count == rewrittenSheets)
        #expect(rewritten.filter(\.isEmpty).count == 5 - rewrittenSheets)
    }

    /// Opens a book with the `images` and the style `sheets` (paths in `OEBPS`, listed in this
    /// order), reading the sheet at `slow` out of the archive last, and returns, for each sheet: its
    /// rewritten blob URL, its rewritten text, the first blob URL in that text, and that blob's text.
    private func rewrittenSheets(
        _ sheets: [(path: String, text: String)], images: [String] = ["a.png"], slow: String = ""
    ) async throws -> [String: [String]] {
        let manifest =
            images.enumerated().map { #"<item id="i\#($0)" href="\#($1)" media-type="image/png"/>"# }.joined()
            + sheets.enumerated().map { #"<item id="s\#($0)" href="\#($1.path)" media-type="text/css"/>"# }.joined()
        let extra =
            images.map { TinyEPUB.Entry(name: "OEBPS/\($0)", body: Data(count: 16)) }
            + sheets.map { TinyEPUB.Entry(name: "OEBPS/\($0.path)", body: Data($0.text.utf8)) }
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(extra: extra, manifest: manifest) })
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            const ePub = window.ePub
            window.ePub = function (data, options) {
              const book = (window.testBook = ePub(data, options))
              const getText = book.archive.getText
              book.archive.getText = function (url) {
                const text = getText.apply(this, arguments)
                if (!text || !url.endsWith(\(String(reflecting: "/OEBPS/" + slow)))) return text
                return text.then((css) => new Promise((resolve) => setTimeout(() => resolve(css), 300)))
              }
              return book
            }
            const create = URL.createObjectURL
            window.testBlobs = {}
            URL.createObjectURL = function (blob) { const url = create(blob); window.testBlobs[url] = blob; return url }
            1
            """)
        let opening = Task { try await page.open("sheets") }
        defer { opening.cancel() }
        while try await page.evaluate("window.testBook !== undefined") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }

        let result = try await page.controller.webView.callAsyncJavaScript(
            """
            await window.testBook.opened
            const resources = window.testBook.resources
            const result = {}
            for (const sheet of sheets) {
              const url = resources.replacementUrls[resources.urls.indexOf(sheet)]
              const text = await window.testBlobs[url].text()
              const linked = (text.match(/blob:[^'")\\s;]+/) || [''])[0]
              result[sheet] = [url, text, linked, window.testBlobs[linked] ? await window.testBlobs[linked].text() : '']
            }
            return result
            """, arguments: ["sheets": sheets.map(\.path)], contentWorld: .page)
        return try #require(result as? [String: [String]])
    }

    /// A style sheet importing another gets the imported sheet rewritten, not its original, whose
    /// relative URLs wouldn't resolve from a blob, though epub.js rewrites them all at once and the
    /// imported one is read last.
    @Test(.timeLimit(.minutes(1))) func anImportedStyleSheetIsRewrittenFirst() async throws {
        let sheets = try await rewrittenSheets(
            [
                ("style.css", #"@import "fonts/inner.css";"#),
                ("fonts/inner.css", "body { background: url(../a.png) }"),
            ], slow: "fonts/inner.css")

        let outer = try #require(sheets["style.css"])
        let inner = try #require(sheets["fonts/inner.css"])
        #expect(outer[2] == inner[0])
        #expect(outer[3].contains("url(blob:"))
        #expect(!outer[3].contains("../a.png"))
    }

    /// Style sheets importing each other still open; the one closing the cycle gets the other's
    /// original.
    @Test(.timeLimit(.minutes(1))) func styleSheetsImportingEachOtherOpen() async throws {
        let sheets = try await rewrittenSheets([("a.css", #"@import "b.css";"#), ("b.css", #"@import "a.css";"#)])

        let a = try #require(sheets["a.css"])
        let b = try #require(sheets["b.css"])
        #expect(a[2] == b[0])
        #expect(b[3] == #"@import "b.css";"#)
    }

    /// An image whose path starts with a style sheet's (`a.css.png`) isn't taken for that sheet:
    /// the scan matches every asset longest first, as the rewrite does, so `b.css` doesn't seem to
    /// import `a.css`, and `a.css` imports `b.css` rewritten, with its image's blob URL.
    @Test(.timeLimit(.minutes(1))) func anAssetPathStartingWithASheetsIsNoImport() async throws {
        let sheets = try await rewrittenSheets(
            [("b.css", "body { background: url(a.css.png) }"), ("a.css", #"@import "b.css";"#)],
            images: ["a.css.png"])

        let a = try #require(sheets["a.css"])
        let b = try #require(sheets["b.css"])
        #expect(a[2] == b[0])
        #expect(a[3].contains("url(blob:"))
        #expect(!a[3].contains("a.css.png"))
    }

    /// A relocation is posted whenever any of its fields changes, not only its start.
    @Test(.timeLimit(.minutes(1))) func aRelocationWithANewEndIsPosted() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()
        try await page.open("tiny")

        for (end, atEnd) in [("e1", false), ("e2", true), ("e2", true)] {
            _ = try await page.evaluate(
                """
                window.fakeRendition.emit('relocated', {
                  start: { cfi: 's', href: 'c1.xhtml' }, end: { cfi: '\(end)', percentage: 0 }, atEnd: \(atEnd)
                })
                """)
        }

        let relocations = page.events.filter { $0["type"] as? String == "relocated" }
        #expect(relocations.map { $0["endCfi"] as? String } == ["e1", "e2"])
        #expect(relocations.map { $0["atEnd"] as? Bool } == [false, true])
    }

    /// A relocation says whether epub.js lays the book out right to left (its
    /// `page-progression-direction`), so taps and arrow keys turn toward the matching edge.
    @Test(.timeLimit(.minutes(1))) func aRelocationCarriesTheBooksPageDirection() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS()
        try await page.open("tiny")

        for (end, direction) in [("e1", "ltr"), ("e2", "rtl")] {
            _ = try await page.evaluate(
                """
                (window.fakeRendition.settings.direction = '\(direction)',
                window.fakeRendition.emit('relocated', {
                  start: { cfi: 's', href: 'c1.xhtml' }, end: { cfi: '\(end)', percentage: 0 }
                }))
                """)
        }

        let relocations = page.events.filter { $0["type"] as? String == "relocated" }
        #expect(relocations.map { $0["rightToLeft"] as? Bool } == [false, true])
    }

    /// Emits a relocation ending on page 1 of 2 in spine section `index`, and returns the progress
    /// the bridge posts for it.
    private func progress(on page: ReaderPage, endingInSection index: Int) async throws -> Double? {
        _ = try await page.evaluate(
            """
            window.fakeRendition.emit('relocated', {
              start: { cfi: 's', href: 'c1.xhtml', index: \(index) },
              end: { cfi: 'e', index: \(index), displayed: { page: 1, total: 2 }, percentage: 0 }
            })
            """)
        return page.last("relocated")?["progress"] as? Double
    }

    /// A spine past the limit gets no locations, and progress by section instead.
    @Test(.timeLimit(.minutes(1))) func aLongSpineGetsProgressBySection() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(spineLength: 2001)

        try await page.open("tiny")

        #expect(try await page.evaluate("window.fakeGenerated === undefined") == "true")
        #expect(try await progress(on: page, endingInSection: 1000) == 0.5)
    }

    /// Locations still generating at the deadline stop, and progress goes by section instead.
    @Test(.timeLimit(.minutes(1))) func slowLocationsFallBackToProgressBySection() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(spineLength: 4)
        _ = try await page.evaluate("window.absReaderLocationsTimeoutMs = 50")

        try await page.open("tiny")
        while try await page.evaluate("window.fakeStopped") != "true" {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(try await progress(on: page, endingInSection: 1) == 0.375)
        #expect(page.last("locationsReady") == nil)
    }

    /// A spine item whose CFI base (with its id) is past the limit gets no locations: every
    /// location would repeat it.
    @Test(.timeLimit(.minutes(1))) func aLongCFIBaseGetsProgressBySection() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(spineLength: 4, cfiBase: 513)

        try await page.open("tiny")

        #expect(try await page.evaluate("window.fakeGenerated === undefined") == "true")
        #expect(try await progress(on: page, endingInSection: 1) == 0.375)
    }

    /// Location text past the limit stops generation and is dropped; progress goes by section, and
    /// nothing is posted to cache.
    @Test(.timeLimit(.minutes(1))) func locationsPastTheOutputLimitFallBackToProgressBySection() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(spineLength: 4, locationCharacters: 1001)
        _ = try await page.evaluate("window.absReaderLocationsMaxCharacters = 1000")

        try await page.open("tiny")

        #expect(try await page.evaluate("window.fakeStopped") == "true")
        #expect(try await page.evaluate("window.fakeParsed") == "[]")
        #expect(try await progress(on: page, endingInSection: 1) == 0.375)
        #expect(page.last("locationsReady") == nil)
    }

    /// Real epub.js builds a section's locations in one go, each repeating every ancestor's id at
    /// its start and end. A chapter whose would pass the limit is skipped before that, and progress
    /// goes by section: text under a long id, or ranges each starting under one and ending in a
    /// short sibling. One with an ordinary id still gets its locations.
    @Test(.timeLimit(.minutes(1)), arguments: ["longID", "spanning", "ordinary"])
    func locationsRepeatingALongElementIDAreSkippedBeforeParsing(chapter: String) async throws {
        let lorem = String(repeating: "Lorem ipsum dolor sit amet. ", count: 100)
        let long = String(repeating: "x", count: chapter == "ordinary" ? 8 : 2000)
        let body =
            chapter == "spanning"
            ? String(repeating: #"<div id="\#(long)">a</div><p>\#(String(repeating: "y", count: 150))</p>"#, count: 60)
            : #"<div id="\#(String(repeating: long, count: 10))"><p>\#(lorem)</p></div>"#
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data(chapterBody: body) })
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            window.absReaderLocationsMaxCharacters = 100000
            const ePub = window.ePub
            window.ePub = function (data, options) {
              const book = ePub(data, options)
              // Its queue waits for animation frames, which an off-screen page never gets.
              book.locations.q.tick = function (task) { setTimeout(task, 0) }
              const parse = book.locations.parse
              book.locations.parse = function () { window.testParsed = true; return parse.apply(this, arguments) }
              // epub.js can't lay pages out off screen, so a stand-in rendition displays at once.
              book.renderTo = function () {
                const nothing = function () {}
                return {
                  settings: {}, started: Promise.resolve(), on: nothing, off: nothing, spread: nothing,
                  themes: { register: nothing, select: nothing, fontSize: nothing, font: nothing },
                  getContents: function () { return [] },
                  display: function () { return Promise.resolve() },
                  currentLocation: function () {
                    return { start: { cfi: 's', index: 0 }, end: { cfi: 'e', index: 0, displayed: { page: 1, total: 2 } } }
                  }
                }
              }
              return book
            }
            1
            """)

        try await page.open("long-id")

        if chapter != "ordinary" {
            while page.last("relocated")?["progress"] as? Double != 0.5 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try await page.evaluate("window.testParsed === undefined") == "true")
            #expect(page.last("locationsReady") == nil)
        } else {
            _ = try await page.next("locationsReady")
            #expect(try await page.evaluate("window.testParsed") == "true")
        }
    }

    /// A table of contents link to a chapter the package lists as `./c1.xhtml` keeps that href,
    /// which epub.js finds the section by.
    @Test(.timeLimit(.minutes(1))) func tableOfContentsLinksUseTheSpinesHref() async throws {
        let page = try await ReaderPage(loadBook: { _ in
            TinyEPUB.data(chapterHref: "./c1.xhtml", chapterLink: "./c1.xhtml#p2")
        })
        _ = try await page.controller.webView.evaluateJavaScript(
            """
            const ePub = window.ePub
            window.ePub = function (data, options) { return (window.testBook = ePub(data, options)) }
            1
            """)
        let opening = Task { try await page.open("dotted") }
        defer { opening.cancel() }

        let items = try #require(try await page.next("toc")["items"] as? [[String: Any]])
        let href = try #require(items.first?["href"] as? String)
        #expect(href == "./c1.xhtml#p2")
        #expect(try await page.evaluate("window.testBook.spine.get('\(href)') !== null") == "true")
    }

    /// A display epub.js starts itself (a link, say) that fails doesn't fail a display the bridge
    /// asked for after it; its failure is posted.
    @Test(.timeLimit(.minutes(1))) func epubJSsOwnDisplayFailsAlone() async throws {
        let page = try await ReaderPage(loadBook: { _ in TinyEPUB.data })
        try await page.fakeEPUBJS(displayError: "Bad link", failTarget: "link.xhtml")
        try await page.open("tiny")

        _ = try await page.evaluate("(window.fakeRendition.display('link.xhtml'), 1)")
        while try await page.evaluate("typeof window.fakeFail") != #""function""# {
            try await Task.sleep(for: .milliseconds(20))
        }
        let good = Task { try await page.controller.send(Data(#"{"type":"display","target":"good.xhtml"}"#.utf8)) }
        try await Task.sleep(for: .milliseconds(300))
        _ = try await page.evaluate("window.fakeFail()")

        await #expect(throws: Never.self) { try await good.value }
        let error = try await page.next("error")
        #expect(error["phase"] as? String == "display")
        #expect(error["message"] as? String == "Bad link")
    }

    @Test func aCommandMustBeAJSONObject() async {
        let controller = EPUBReaderController(loadBook: { _ in Data() })

        await #expect(throws: EPUBReaderController.CommandError.notAnObject) {
            try await controller.send(Data("[]".utf8))
        }
    }
}

// Native event injection shares the reader fixtures' serialized foreground-window owner.
@MainActor
extension EPUBFollowAlongTests {
    #if os(macOS)
        /// With real epub.js, a click on a section's text turns pages or shows the chrome as one in
        /// the margins does (#684). epub.js's sections are sandboxed without scripts, so WebKit runs
        /// no listener in them (epub.js's, the page's): the click is the app's recognizer's. Clicks
        /// go through a window, as the mouse's do. A double-click (a word's selection), in a section
        /// or in the margins, and a Control-click (the context menu) aren't clicks.
        @Test(.timeLimit(.minutes(1))) func aClickOnTheBooksTextIsPostedOnce() async throws {
            let page = try await EPUBWebHostTests().realEPUBJSPage()
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = page.controller.webView
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            let opening = Task { try await page.open("tiny", settings: ["margins": 10, "spread": "none"]) }
            defer { opening.cancel() }
            try await page.waitForSectionText()
            let taps = { page.events.compactMap { $0["type"] as? String == "tap" ? $0["x"] as? Double : nil } }
            func click(x: Double, clicks: Int = 1) async throws {
                let before = taps().count
                for clickCount in 1...clicks {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try #require(
                            NSEvent.mouseEvent(
                                with: type, location: CGPoint(x: x, y: 300), modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1))
                        window.sendEvent(event)
                    }
                }
                // A click waits out a double-click's interval before it's a click.
                for _ in 0..<150 where taps().count == before {
                    try await Task.sleep(for: .milliseconds(20))
                }
                // Long enough for a second post, were the click handled twice.
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(try await page.evaluate("document.elementFromPoint(500, 300).tagName") == #""IFRAME""#)

            // What WebKit does with a click in a section: no listener runs.
            _ = try await page.evaluate(
                "\(ReaderPage.section).body.dispatchEvent(new MouseEvent('click', { bubbles: true }))")
            #expect(taps().isEmpty)

            try await click(x: 500)
            #expect(taps() == [0.5])
            try await click(x: 50)
            #expect(taps() == [0.5, 0.05])

            for x in [500.0, 50] {
                try await click(x: x, clicks: 2)
            }
            #expect(taps() == [0.5, 0.05])
            // A Control-click isn't tried (sent, it would open the context menu's modal loop).
            let gestures = page.controller.gestures
            let control = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: CGPoint(x: 500, y: 300), modifierFlags: .control,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            for recognizer in gestures.recognizers {
                #expect(!gestures.gestureRecognizer(recognizer, shouldAttemptToRecognizeWith: control))
            }
            // The double-clicks selected, in the section and the page. Once that's cleared, a click
            // is a click again.
            let selections = "[\(ReaderPage.section).defaultView.getSelection(), window.getSelection()]"
            #expect(
                try await page.evaluate("\(selections).map(function (s) { return s.isCollapsed })") == "[false,false]")
            _ = try await page.evaluate("\(selections).forEach(function (s) { s.removeAllRanges() })")
            try await click(x: 500)
            #expect(taps() == [0.5, 0.05, 0.5])
        }
    #endif
}
