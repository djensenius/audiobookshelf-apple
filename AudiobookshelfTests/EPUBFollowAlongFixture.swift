import ABSCore
import ABSPlayback
import AVFoundation
import Foundation
import WebKit

@testable import Audiobookshelf

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

/// Test-owned original bytes only, using raw AVPlayer, not the app's AudioEngine.
/// Global cue time equals player-item time ONLY for this one track with zero start offset.
@MainActor
final class EPUBFollowAlongFixture {
    nonisolated static let first = "The lantern 😀 meets cafe\u{301}."
    nonisolated static let second = "Beyond the bridge, stars return. A bell. A bell."
    nonisolated static let body =
        "<p>The lantern 😀 <em>meets cafe\u{301}</em>.</p>"
        + "<p>Beyond the <strong>bridge</strong>, stars return. A bell. A bell.</p>"
    let controller: EPUBReaderController
    let player = AVPlayer()
    let transcript: TimedTranscript
    #if os(iOS)
        private let window: UIWindow
        private weak var previousWindow: UIWindow?
    #elseif os(macOS)
        private let window: NSWindow
        private weak var previousWindow: NSWindow?
    #endif
    private let audioURL: URL
    private var ready = false
    private(set) var currentCFI: String?
    private(set) var relocationCount = 0
    private(set) var locationsReadyCount = 0
    private var closed = false
    private var instrumentationInstalled = false
    private var timeObserver: Any?
    private var followTask: Task<Void, Never>?
    private var pendingTime: Double?
    private var followEpoch = 0
    private struct JavaScriptCall {
        let continuation: CheckedContinuation<String, any Error>
        let watchdog: Task<Void, Never>
    }
    private var javascriptCalls: [UUID: JavaScriptCall] = [:]
    private(set) var captureSummary: [String: Any] = [:]
    private(set) var alignmentArgumentTransfers = 0
    private(set) var liveHighlight: [String: Any] = [:]
    private(set) var liveTime: Double?
    private(set) var liveWasPlaying = false
    private(set) var liveUpdateCount = 0
    private(set) var liveError: String?
    private(set) var inFlightUpdates = 0
    private(set) var maximumInFlightUpdates = 0
    var hasTimeObserver: Bool { timeObserver != nil }
    var pendingTimeCount: Int { pendingTime == nil ? 0 : 1 }

    enum Failure: Error { case timeout(String), unavailableForeground(String), invalidResult }

    init(bookData: Data? = nil, readerController: EPUBReaderController? = nil) throws {
        let timeline = PlaybackTimeline(tracks: [AudioTrack(duration: 4)], chapters: [])
        transcript = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 0, end: 2, text: Self.first),
                .init(sourceIndex: 0, start: 2, end: 4, text: Self.second),
            ], timeline: timeline)
        audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("epub-890-\(UUID()).wav")
        try Self.silence().write(to: audioURL)
        // No audio-session category, activation or route changes. The owned player is muted.
        player.isMuted = true
        player.replaceCurrentItem(with: AVPlayerItem(url: audioURL))
        controller =
            readerController
            ?? EPUBReaderController { id in
                guard id == "original-890" || id == "replacement-890" else { throw URLError(.fileDoesNotExist) }
                return bookData ?? TinyEPUB.data(chapterBody: Self.body)
            }
        #if os(iOS)
            guard
                let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })
            else {
                controller.close()
                player.replaceCurrentItem(with: nil)
                try? FileManager.default.removeItem(at: audioURL)
                throw Failure.unavailableForeground("init: no foreground-active UIWindowScene")
            }
            previousWindow = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            let host = UIViewController()
            window.rootViewController = host
            window.makeKeyAndVisible()
            controller.webView.frame = host.view.bounds
            controller.webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.addSubview(controller.webView)
        #elseif os(macOS)
            // Own window only: no activation-policy, global activation or security changes.
            previousWindow = NSApplication.shared.keyWindow
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = controller.webView
            window.makeKeyAndOrderFront(nil)
        #endif
        let previousEvent = controller.onEvent
        controller.onEvent = { [weak self] data in
            previousEvent(data)
            let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if event?["type"] as? String == "ready" { self?.ready = true }
            if event?["type"] as? String == "locationsReady" { self?.locationsReadyCount += 1 }
            if event?["type"] as? String == "relocated" {
                self?.currentCFI = event?["startCfi"] as? String
                self?.relocationCount += 1
            }
        }
    }

    private var isForeground: Bool {
        guard !closed, controller.webView.window === window else { return false }
        #if os(iOS)
            return !window.isHidden && window.windowScene?.activationState == .foregroundActive
        #elseif os(macOS)
            return window.isVisible && NSApplication.shared.isActive
        #endif
    }

    private func requireForeground(_ phase: String) throws {
        if isForeground { return }
        let attached = controller.webView.window === window
        #if os(iOS)
            let state = "hidden=\(window.isHidden), scene=\(String(describing: window.windowScene?.activationState))"
        #elseif os(macOS)
            let state = "visible=\(window.isVisible), appActive=\(NSApplication.shared.isActive)"
        #endif
        throw Failure.unavailableForeground("\(phase): closed=\(closed), attached=\(attached), \(state)")
    }

    func close() {
        guard !closed else { return }
        closed = true
        retireFollowing()
        player.pause()
        player.replaceCurrentItem(with: nil)
        // Detach the view and close the page even if a cancelled WebKit call completes late.
        controller.webView.removeFromSuperview()
        controller.close()
        let calls = javascriptCalls.values
        javascriptCalls = [:]
        for call in calls {
            call.watchdog.cancel()
            call.continuation.resume(throwing: Failure.invalidResult)
        }
        #if os(iOS)
            window.isHidden = true
            previousWindow?.makeKey()
        #elseif os(macOS)
            window.close()
            previousWindow?.makeKey()
        #endif
        try? FileManager.default.removeItem(at: audioURL)
    }

    /// Actual production bundle, without the privileged follow-along instrumentation.
    func startUninstrumentedReader(beforeOpen: String? = nil, settings: [String: Any]? = nil) async throws {
        try await wait("reader ready") { self.ready }
        try requireForeground("before uninstrumented open")
        if let beforeOpen { _ = try await js(beforeOpen) }
        try await open("original-890", settings: settings)
        try await wait("reader location") { self.currentCFI != nil }
        try requireForeground("after uninstrumented open")
        _ = try await js("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return {}")
    }

    func start() async throws {
        try await wait("reader ready") { self.ready }
        try requireForeground("before reader instrumentation")
        _ = try await js(Self.instrumentation)
        instrumentationInstalled = true
        try await open("original-890")
        captureSummary = try await js(
            "return await fixtureControl.capture(expected)", arguments: ["expected": Self.first + Self.second])
        try requireForeground("after section capture")
        try await wait("AVPlayer ready") { self.player.currentItem?.status == .readyToPlay }
    }

    func open(_ id: String, settings: [String: Any]? = nil) async throws {
        if instrumentationInstalled { try await stopFollowing() }
        let watchdog = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            controller.close()
        }
        defer { watchdog.cancel() }
        try await controller.send(
            JSONSerialization.data(withJSONObject: [
                "type": "open", "url": "absreader://book/\(id).epub",
                "settings": settings ?? ["spread": "none", "themeRules": [:]],
                "locations": "[\"epubcfi(/6/2!/4/2/1:0)\"]",
            ]))
    }

    private nonisolated static func isBoundedText(_ text: String) -> Bool {
        !text.isEmpty && text.utf16.prefix(4097).count <= 4096
    }

    func align(_ texts: [String]) async throws -> [String: Any] {
        try await stopFollowing()
        // Check before WebKit serialization. Rejections send NO caller text, but clear old anchors.
        guard !texts.isEmpty, texts.count <= 16, texts.allSatisfy(Self.isBoundedText) else {
            return try await js("return fixtureControl.rejectAlignment()")
        }
        alignmentArgumentTransfers += 1
        return try await js("return fixtureControl.align(texts)", arguments: ["texts": texts])
    }

    private func highlight(at time: Double, epoch: Int? = nil) async throws -> [String: Any] {
        try requireForeground("highlight")
        guard time.isFinite else { throw Failure.invalidResult }
        let text = transcript.cue(at: time)?.segment.text
        guard text.map(Self.isBoundedText) ?? true else { throw Failure.invalidResult }
        var arguments: [String: Any] = ["text": text as Any? ?? NSNull()]
        let source: String
        if let epoch {
            arguments["epoch"] = epoch
            source = "return fixtureControl.follow(text, epoch)"
        } else {
            source = "return fixtureControl.highlight(text)"
        }
        return try await js(source, arguments: arguments)
    }

    func highlight() async throws -> [String: Any] {
        try await highlight(at: player.currentTime().seconds)
    }

    /// One observer, one drain task, one in-flight update and one coalesced latest time.
    func startFollowing() async throws {
        try await stopFollowing()
        try requireForeground("start periodic observer")
        _ = try await js("return fixtureControl.beginFollow(epoch)", arguments: ["epoch": followEpoch])
        liveHighlight = [:]
        liveError = nil
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 8000), queue: .main
        ) { [weak self] time in
            // AVPlayer delivers this callback on the explicitly requested main queue.
            MainActor.assumeIsolated { self?.enqueue(time.seconds) }
        }
    }

    private func enqueue(_ time: Double) {
        guard !closed, timeObserver != nil, time.isFinite else { return }
        pendingTime = time
        guard followTask == nil else { return }
        let epoch = followEpoch
        followTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { followTask = nil }
            while let time = pendingTime, !Task.isCancelled, !closed, epoch == followEpoch {
                pendingTime = nil
                inFlightUpdates += 1
                maximumInFlightUpdates = max(maximumInFlightUpdates, inFlightUpdates)
                let result: [String: Any]
                do {
                    result = try await highlight(at: time, epoch: epoch)
                } catch {
                    inFlightUpdates -= 1
                    guard !closed, epoch == followEpoch, !Task.isCancelled else { return }
                    liveError = String(describing: error)
                    retireFollowing()
                    return
                }
                inFlightUpdates -= 1
                guard !closed, epoch == followEpoch, !Task.isCancelled else { return }
                liveHighlight = result
                liveTime = time
                liveWasPlaying = player.rate > 0
                liveUpdateCount += 1
                if result["status"] as? String == "stale" {
                    retireFollowing()
                    return
                }
            }
        }
    }

    private func retireFollowing() {
        followEpoch += 1
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        pendingTime = nil
        followTask?.cancel()
        // Keep the task reference until its WebKit callback settles: cancellation isn't abortion.
    }

    func settleFollowing() async { await followTask?.value }

    func stopFollowing() async throws {
        retireFollowing()
        await settleFollowing()
        if !closed { _ = try await js("return fixtureControl.endFollow()") }
    }

    func seek(_ seconds: Double) async throws {
        let finished = await player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 8000), toleranceBefore: .zero, toleranceAfter: .zero)
        guard finished else { throw Failure.invalidResult }
    }

    func seekSelection() async throws -> [String: Any] {
        let selection = try await js("return fixtureControl.selection()")
        guard let text = selection["text"] as? String,
            let cue = transcript.cues.first(where: { $0.segment.text.utf16.elementsEqual(text.utf16) })
        else { throw Failure.invalidResult }
        try await seek(cue.start)
        return selection
    }

    func js(_ source: String, arguments: [String: Any] = [:]) async throws -> [String: Any] {
        guard !closed else { throw Failure.invalidResult }
        let id = UUID()
        let string: String = try await withCheckedThrowingContinuation { continuation in
            let watchdog = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled, self?.javascriptCalls[id] != nil else { return }
                self?.finishJavaScript(id, .failure(Failure.timeout("javascript")))
                self?.close()
            }
            javascriptCalls[id] = JavaScriptCall(continuation: continuation, watchdog: watchdog)
            controller.webView.callAsyncJavaScript(
                "return JSON.stringify(await (async () => { \(source) })())",
                arguments: arguments, in: nil, in: .page
            ) { [weak self] result in
                MainActor.assumeIsolated {
                    self?.finishJavaScript(
                        id,
                        result.flatMap { value in
                            guard let string = value as? String else { return .failure(Failure.invalidResult) }
                            return .success(string)
                        })
                }
            }
        }
        guard let result = try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any] else {
            throw Failure.invalidResult
        }
        return result
    }

    private func finishJavaScript(_ id: UUID, _ result: Result<String, any Error>) {
        guard let call = javascriptCalls.removeValue(forKey: id) else { return }
        call.watchdog.cancel()
        call.continuation.resume(with: result)
    }

    func wait(_ phase: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure.timeout(phase) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Four seconds of original mono PCM silence, generated rather than downloaded.
    private static func silence() -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data {
            var value = value.littleEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        let samples = Data(repeating: 0, count: 4 * 8000 * 2)
        var result = Data("RIFF".utf8) + le(UInt32(36 + samples.count)) + Data("WAVEfmt ".utf8)
        result += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1))
        result += le(UInt32(8000)) + le(UInt32(16000)) + le(UInt16(2)) + le(UInt16(16))
        return result + Data("data".utf8) + le(UInt32(samples.count)) + samples
    }

    // Privileged test-bundle instrumentation, never a production extraction or reader command.
    static let instrumentation = #"""
        const real = window.ePub
        const raf = window.requestAnimationFrame
        const nativeRAF = typeof raf === 'function' && Function.prototype.toString.call(raf).includes('[native code]')
        if (!nativeRAF || document.hidden !== false || document.visibilityState !== 'visible') {
          throw Error('Native foreground animation scheduler required: ' + JSON.stringify({
            nativeRAF, hidden: document.hidden, visibilityState: document.visibilityState
          }))
        }
        let revision = 0, active = null, captured = null, anchors = [], highlighted = null, markElement = null
        let liveEpoch = null
        window.ePub = function () {
          const book = real.apply(this, arguments), render = book.renderTo
          revision++
          book.renderTo = function () {
            const rendition = render.apply(book, arguments)
            active = { book, rendition, revision }
            return rendition
          }
          return book
        }
        // Bound the WHOLE live light DOM before building a serialized snapshot, including stale mutations.
        // No outerHTML/innerHTML serialization is used. Attribute values are read before charging length.
        function snapshot(doc) {
          if (!doc.documentElement) return null
          const stack = [doc.documentElement], records = []
          let count = 0, units = 0, attributes = 0
          while (stack.length) {
            const node = stack.pop()
            if (++count > 256) return null
            if (node.nodeType === Node.TEXT_NODE) {
              if (node.length > 16384 - units) return null
              units += node.length
              records.push(['text', node.data])
            } else if (node.nodeType === Node.ELEMENT_NODE) {
              if (node.attributes.length > 128 - attributes) return null
              attributes += node.attributes.length
              const attrs = []
              for (const attr of node.attributes) {
                if (attr.name.length + attr.value.length > 16384 - units) return null
                units += attr.name.length + attr.value.length
                attrs.push([attr.name, attr.value])
              }
              units += node.nodeName.length
              if (units > 16384) return null
              records.push(['element', node.nodeName, attrs, node.childNodes.length])
            } else return null
            if (node.childNodes.length > 256 - count - stack.length) return null
            for (let index = node.childNodes.length - 1; index >= 0; index--) stack.push(node.childNodes[index])
          }
          return JSON.stringify(records)
        }
        function foreground(doc) {
          return nativeRAF && window.requestAnimationFrame === raf && document.hidden === false &&
            document.visibilityState === 'visible' && doc.hidden === false && doc.visibilityState === 'visible'
        }
        function liveViews() {
          const manager = active && active.rendition.manager
          const views = manager && manager.views && manager.views._views
          return Array.isArray(views) ? views : null
        }
        function current() {
          if (!captured || !active || active !== captured.active || revision !== captured.revision) return false
          const views = liveViews()
          if (!views || views.length !== 1 || views[0] !== captured.view || !captured.view.displayed ||
              captured.view.iframe !== captured.frame || captured.view.document !== captured.doc ||
              !captured.frame.isConnected || !captured.view.contents ||
              captured.frame.getAttribute('sandbox') !== 'allow-same-origin' ||
              captured.frame.contentDocument !== captured.doc || captured.view.contents.document !== captured.doc ||
              !foreground(captured.doc)) return false
          const live = snapshot(captured.doc)
          return live !== null && live === captured.snapshot
        }
        function clear() {
          if (highlighted && captured && current()) {
            captured.active.rendition.annotations.remove(highlighted, 'highlight')
          } else if (markElement) markElement.remove()
          highlighted = null; markElement = null
        }
        function endpoint(offset, start) {
          let cursor = 0
          for (const node of captured.nodes) {
            if (start ? offset < cursor + node.length : offset <= cursor + node.length) {
              return [node, offset - cursor]
            }
            cursor += node.length
          }
          throw Error('Out of range')
        }
        function range(start, end) {
          const a = endpoint(start, true), b = endpoint(end, false), selected = captured.doc.createRange()
          selected.setStart(a[0], a[1]); selected.setEnd(b[0], b[1]); return selected
        }
        function offsets(selected) {
          const body = captured.doc.body
          if (!body.contains(selected.startContainer) || !body.contains(selected.endContainer)) {
            throw Error('Selection outside captured body')
          }
          const prefix = captured.doc.createRange()
          prefix.selectNodeContents(body)
          prefix.setEnd(selected.startContainer, selected.startOffset)
          const start = prefix.toString().length
          prefix.setEnd(selected.endContainer, selected.endOffset)
          return { start, end: prefix.toString().length }
        }
        function roundtrip(selected) {
          const contents = captured.view.contents, cfi = contents.cfiFromRange(selected), back = contents.range(cfi)
          if (!back || back.startContainer !== selected.startContainer || back.endContainer !== selected.endContainer ||
              back.startOffset !== selected.startOffset || back.endOffset !== selected.endOffset ||
              back.toString() !== selected.toString()) throw Error('CFI roundtrip failed')
          return cfi
        }
        window.fixtureControl = {
          capture: async function (expected) {
            if (!nativeRAF || document.hidden !== false) throw Error('Native visible scheduler required')
            await Promise.race([
              new Promise(resolve => raf(() => raf(resolve))),
              new Promise((_, reject) => setTimeout(() => reject(Error('No foreground animation frames')), 5000))
            ])
            const views = liveViews()
            if (!views || views.length !== 1) throw Error('Missing or ambiguous view array')
            const view = views[0]
            if (!view || !view.displayed || !view.iframe || !view.contents) throw Error('Unavailable rendered view')
            const frame = view.iframe, doc = frame.contentDocument
            if (!frame.isConnected || !doc || view.document !== doc || view.contents.document !== doc) {
              throw Error('Active frame/document mismatch')
            }
            if (frame.getAttribute('sandbox') !== 'allow-same-origin') throw Error('Unsafe sandbox')
            if (!foreground(doc)) throw Error('Document hidden or scheduler replaced')
            const baseline = snapshot(doc)
            if (baseline === null) throw Error('DOM limit/unsupported node')
            if (doc.querySelector('script') || doc.body.querySelector('style,link') || doc.adoptedStyleSheets.length) {
              throw Error('Unsupported source')
            }
            const nodes = [], walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ALL)
            let node, count = 0, text = ''
            while ((node = walker.nextNode())) {
              if (++count > 128) throw Error('Node limit')
              if (node.nodeType === Node.ELEMENT_NODE) {
                if (!['P','EM','STRONG'].includes(node.tagName.toUpperCase()) || node.attributes.length) {
                  throw Error('Unsupported markup')
                }
                const style = doc.defaultView.getComputedStyle(node)
                if (style.opacity !== '1' || style.visibility !== 'visible' || style.display === 'none' ||
                    style.clipPath !== 'none' || style.transform !== 'none') throw Error('Unsupported style')
              } else if (node.nodeType === Node.TEXT_NODE) {
                if (node.length > 4096 - text.length) throw Error('Text limit')
                nodes.push(node); text += node.data
              } else throw Error('Unsupported node')
            }
            if (text !== expected || !doc.fonts || doc.fonts.status !== 'loaded' ||
                frame.getBoundingClientRect().width <= 0 || doc.documentElement.clientHeight <= 0) {
              throw Error('Fixture mismatch/layout unavailable')
            }
            captured = { active, revision, view, frame, doc, nodes, text, snapshot: baseline }
            if (!current()) throw Error('Not current/visible')
            return { status: 'captured', text, nodes: nodes.length, originalRAF: nativeRAF, hidden: doc.hidden }
          },
          rejectAlignment: function () { clear(); anchors = []; return { status: 'limit', boundary: 'native' } },
          align: function (texts) {
            clear(); anchors = []
            if (!current()) return { status: 'stale' }
            if (!Array.isArray(texts) || !texts.length || texts.length > 16) return { status: 'limit' }
            let previous = 0, result = []
            for (const text of texts) {
              if (typeof text !== 'string' || !text.length || text.length > 4096) return { status: 'limit' }
              const start = captured.text.indexOf(text)
              if (start < 0) return { status: 'mismatch', confidence: 'none' }
              if (captured.text.indexOf(text, start + 1) >= 0) return { status: 'ambiguous', confidence: 'none' }
              if (start < previous) return { status: 'reordered', confidence: 'none' }
              const end = start + text.length, selected = range(start, end), cfi = roundtrip(selected)
              result.push({ text, start, end, cfi,
                startNodeOffset: selected.startOffset, startNodeText: selected.startContainer.data })
              previous = end
            }
            anchors = result
            return { status: 'exact-unique-ordered', confidence: 'synthetic-exact-only', anchors }
          },
          highlight: function (text) {
            clear()
            if (!current()) { anchors = []; return { status: 'stale' } }
            const anchor = anchors.find(a => a.text === text)
            if (!anchor) return { status: 'no-cue' }
            const selected = captured.view.contents.range(anchor.cfi), bounds = offsets(selected)
            const cfi = roundtrip(selected)
            if (bounds.start !== anchor.start || bounds.end !== anchor.end || selected.toString() !== anchor.text) {
              throw Error('Changed CFI boundaries/text')
            }
            const annotation = active.rendition.annotations.highlight(cfi, {}, null, 'fixture-follow',
              { fill: '#ffff00', 'fill-opacity': '0.4', 'mix-blend-mode': 'multiply' })
            highlighted = cfi
            const mark = annotation.mark
            if (!mark || !mark.element || !mark.element.isConnected || !mark.element.querySelector('rect')) {
              throw Error('No attached highlight')
            }
            markElement = mark.element
            return { status: 'highlighted', text: selected.toString(), cfi, start: bounds.start, end: bounds.end,
              rects: selected.getClientRects().length, marks: mark.element.querySelectorAll('rect').length }
          },
          beginFollow: function (epoch) { liveEpoch = epoch; return {} },
          endFollow: function () { liveEpoch = null; clear(); return {} },
          follow: function (text, epoch) {
            if (epoch !== liveEpoch) return { status: 'stale' }
            return this.highlight(text)
          },
          selectSecondParagraph: function () {
            // Independent of anchors/CFIs/endpoint(): equivalent to selecting paragraph 2's text nodes.
            if (!current()) return { status: 'stale' }
            const paragraph = captured.doc.body.children[1]
            const first = paragraph.firstChild, last = paragraph.lastChild
            if (first.nodeType !== Node.TEXT_NODE || last.nodeType !== Node.TEXT_NODE) throw Error('Fixture structure')
            const selected = captured.doc.createRange(), selection = captured.doc.defaultView.getSelection()
            selected.setStart(first, 0); selected.setEnd(last, last.length)
            selection.removeAllRanges(); selection.addRange(selected)
            return this.selection()
          },
          selection: function () {
            if (!current()) return { status: 'stale' }
            const selection = captured.doc.defaultView.getSelection()
            if (selection.rangeCount !== 1) return { status: 'no-selection' }
            const selected = selection.getRangeAt(0), bounds = offsets(selected), cfi = roundtrip(selected)
            const anchor = anchors.find(a => a.start === bounds.start && a.end === bounds.end &&
              a.text === selection.toString())
            return anchor ? { status: 'selected', text: selection.toString(), cfi,
              start: bounds.start, end: bounds.end } : { status: 'unmapped' }
          },
          navigateFrame: function () {
            captured.frame.srcdoc = '<html><body>Different document</body></html>'; return {}
          },
          mutate: function () { captured.doc.body.firstChild.append('changed'); return {} },
          inflate: function () { captured.doc.body.firstChild.append('x'.repeat(65536)); return {} },
          frameChanged: function () { return { changed: captured.frame.contentDocument !== captured.doc } }
        }
        return { installed: true }
        """#
}
