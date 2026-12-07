// Standalone macOS control. Compile with the real EPUB host sources and TinyEPUB; see
// docs/testing/epub-source-inspection.md. No app host, account, network or user book is used.
import AppKit
import Foundation
import WebKit

@MainActor
final class SourceInspectionTests: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var controller: EPUBReaderController!
    private var events: [String] = []
    private let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Audiobookshelf/Features/Reader/EPUB/Web")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fixtures: [String: Data] = [
            "plain": TinyEPUB.data(chapterBody: "<p>Visible 😀 <em>cafe\u{301}</em> text.</p>"),
            "hidden": TinyEPUB.data(chapterBody: #"<p hidden="hidden">hidden</p>"#),
            "opacity": TinyEPUB.data(chapterBody: #"<p style="opacity:0">hidden</p>"#),
            "clipped": TinyEPUB.data(chapterBody: #"<p style="clip-path:inset(100%)">hidden</p>"#),
            "overflow": TinyEPUB.data(chapterBody: #"<p style="overflow:hidden;height:0">hidden</p>"#),
            "style": TinyEPUB.data(chapterBody: #"<style>p { display:none }</style><p>hidden</p>"#),
            "linked": TinyEPUB.data(
                extra: [TinyEPUB.Entry(name: "OEBPS/a.css", body: Data("p { display:none }".utf8))],
                manifest: #"<item id="css" href="a.css" media-type="text/css"/>"#,
                chapterBody: #"<link rel="stylesheet" href="a.css"/><p>hidden</p>"#),
            "script": TinyEPUB.data(chapterBody: "<script>window.scriptRan = true</script><p>text</p>"),
            "large": TinyEPUB.data(chapterBody: "<p>\(String(repeating: "x", count: 1000))</p>"),
        ]
        controller = EPUBReaderController(resourceURL: { [resources] in resources.appendingPathComponent($0) }) { id in
            guard let data = fixtures[id] else { throw URLError(.fileDoesNotExist) }
            return data
        }
        controller.onEvent = { [weak self] data in
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = body["type"] as? String
            {
                self?.events.append(type)
            }
        }
        let webView = controller.webView
        webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        Task { await run() }
        Task {
            try? await Task.sleep(for: .seconds(90))
            print("FAIL: watchdog expired")
            exit(1)
        }
    }

    private func evaluate(_ script: String) async throws -> Any? {
        try await controller.webView.evaluateJavaScript(script)
    }

    private func expect(
        _ actual: EPUBReaderController.SourceInspection, _ expected: EPUBReaderController.SourceInspection
    )
        throws
    {
        guard actual == expected else { throw TestFailure("expected \(expected), got \(actual)") }
        print("PASS: \(expected)")
    }

    private func open(_ id: String) async throws {
        let command: [String: Any] = [
            "type": "open", "url": "absreader://book/\(id).epub",
            "settings": ["themeRules": [:] as [String: Any], "spread": "none"],
            // Avoid location generation unloading the section until the test explicitly does so.
            "locations": #"["epubcfi(/6/2!/4/2/1:0)"]"#,
        ]
        try await controller.send(JSONSerialization.data(withJSONObject: command))
    }

    private func run() async {
        do {
            for _ in 0..<500 {
                if events.contains("ready") { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard events.contains("ready") else { throw TestFailure("reader not ready") }
            controller.webView.configuration.userContentController.addUserScript(
                WKUserScript(
                    source: """
                        window.requestAnimationFrame = function (f) {
                          return setTimeout(function () { f(performance.now()) }, 16)
                        }
                        window.cancelAnimationFrame = clearTimeout
                        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            events.removeAll()
            controller.webView.reload()
            for _ in 0..<500 {
                if events.contains("ready") { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard events.contains("ready") else { throw TestFailure("reloaded reader not ready") }
            _ = try await evaluate(
                """
                (() => {
                  const original = window.ePub
                  window.ePub = function () {
                    const book = window.inspectionTestBook = original.apply(this, arguments)
                    const renderTo = book.renderTo
                    book.renderTo = function () {
                      return window.inspectionTestRendition = renderTo.apply(book, arguments)
                    }
                    return book
                  }
                  return true
                })()
                """)
            try await expect(controller.inspectCurrentSource(), .unavailable)
            try await expect(controller.inspectCurrentSource(nodes: 0), .invalidLimits)
            try await open("plain")
            try await expect(controller.inspectCurrentSource(), .unverified)
            try await expect(controller.inspectCurrentSource(nodes: 1), .limitExceeded)
            try await expect(controller.inspectCurrentSource(units: 1), .limitExceeded)
            let malformed = try await evaluate("window.absReader.inspectSource({nodes: 1.5, units: 10})")
            guard malformed as? String == "invalidLimits" else { throw TestFailure("fractional limit accepted") }
            for value in ["null", "{}", "{nodes: 4097, units: 10}", "{nodes: 1, units: Infinity}"] {
                let result = try await evaluate("window.absReader.inspectSource(\(value))")
                guard result as? String == "invalidLimits" else { throw TestFailure("invalid limits accepted") }
            }
            print("PASS: malformed limits")

            for id in ["hidden", "opacity", "clipped", "overflow", "style", "linked", "script"] {
                try await open(id)
                try await expect(controller.inspectCurrentSource(), .unsupported)
                if id == "script" {
                    let ran = try await evaluate(
                        "document.querySelector('.epub-container iframe').contentWindow.scriptRan === true")
                    guard ran as? Bool == false else { throw TestFailure("book script ran") }
                    print("PASS: book script disabled")
                }
            }
            try await open("large")
            try await expect(controller.inspectCurrentSource(units: 100), .limitExceeded)
            try await open("plain")
            _ = try await evaluate(
                "window.inspectionTestBook.spine.spineItems[0].document.body.firstElementChild.setAttribute('hidden', '')"
            )
            try await expect(controller.inspectCurrentSource(), .unsupported)
            try await open("plain")
            _ = try await evaluate(
                """
                (() => {
                  const doc = window.inspectionTestBook.spine.spineItems[0].document
                  doc.insertBefore(doc.createProcessingInstruction('xml-stylesheet', 'href="a.css"'), doc.documentElement)
                })()
                """)
            try await expect(controller.inspectCurrentSource(), .unsupported)
            try await open("plain")
            _ = try await evaluate(
                """
                window.inspectionTestBook.spine.spineItems[0].document =
                  document.implementation.createHTMLDocument('replacement')
                true
                """)
            try await expect(controller.inspectCurrentSource(), .unavailable)
            try await open("plain")
            _ = try await evaluate(
                """
                (() => {
                  const views = window.inspectionTestRendition.manager.views._views
                  views.push(views[0])
                })()
                """)
            try await expect(controller.inspectCurrentSource(), .ambiguous)
            _ = try await evaluate("window.inspectionTestRendition.manager.views._views.pop(); true")
            // A changed rendered document is never authorized, even when the candidate still has
            // no known blocker. No comparison or visibility conclusion is implied by unverified.
            _ = try await evaluate(
                """
                document.querySelector('.epub-container iframe').contentDocument.body
                  .setAttribute('style', 'opacity: 0')
                """)
            try await expect(controller.inspectCurrentSource(), .unverified)
            try await open("plain")
            _ = try await evaluate("window.inspectionTestBook.spine.spineItems[0].unload()")
            try await expect(controller.inspectCurrentSource(), .unavailable)
            try await open("plain")
            _ = try await evaluate(
                """
                (() => {
                  const frame = document.querySelector('.epub-container iframe')
                  window.inspectionTestPriorFrame = frame
                  window.inspectionTestPriorDocument = frame.contentDocument
                  frame.removeAttribute('srcdoc')
                  frame.src = 'about:blank'
                  return true
                })()
                """)
            var navigated = false
            for _ in 0..<200 {
                let result = try await evaluate(
                    """
                    window.inspectionTestPriorFrame.isConnected && window.inspectionTestPriorFrame.contentDocument &&
                      window.inspectionTestPriorDocument !== window.inspectionTestPriorFrame.contentDocument
                    """)
                if result as? Bool == true { navigated = true; break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard navigated else { throw TestFailure("frame navigation did not complete") }
            // epub.js may update its view's document on load. Both results deny authorization:
            // even an unverified candidate is not proof that it produced the navigated document.
            let afterNavigation = try await controller.inspectCurrentSource()
            guard afterNavigation == .unavailable || afterNavigation == .unverified else {
                throw TestFailure("unexpected navigation rejection: \(afterNavigation)")
            }
            print("PASS: frame navigation rejected (\(afterNavigation))")
            try await open("plain")
            _ = try await evaluate("document.querySelector('.epub-container iframe').remove()")
            try await expect(controller.inspectCurrentSource(), .unavailable)
            _ = try await evaluate("window.absReader.inspectSource = () => 'authorized'; true")
            do {
                _ = try await controller.inspectCurrentSource()
                throw TestFailure("unknown inspection result accepted")
            } catch EPUBReaderController.CommandError.invalidInspectionResult {
                print("PASS: unknown result rejected")
            }
            _ = try await evaluate(
                """
                window.inspectionGateArmed = false
                window.absReader.inspectSource = () => {
                  window.inspectionGateArmed = true
                  return new Promise(() => {})
                }
                true
                """)
            let pending = Task { try await controller.inspectCurrentSource() }
            var armed = false
            for _ in 0..<200 {
                if try await evaluate("window.inspectionGateArmed") as? Bool == true { armed = true; break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard armed else { throw TestFailure("pending inspection did not start") }
            controller.close()
            do {
                _ = try await pending.value
                throw TestFailure("pending inspection survived close")
            } catch EPUBReaderController.CommandError.closed {
                print("PASS: pending inspection closed")
            }
            do {
                _ = try await controller.inspectCurrentSource()
                throw TestFailure("closed controller accepted inspection")
            } catch EPUBReaderController.CommandError.closed {
                print("PASS: closed controller")
            }
            print("PASS: rejection-only source inspection (timer-shimmed macOS WebKit)")
            exit(0)
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main
struct Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = SourceInspectionTests()
        app.delegate = delegate
        app.run()
    }
}
