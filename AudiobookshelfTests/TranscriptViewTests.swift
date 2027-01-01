#if os(macOS)
    import ABSCore
    import ABSData
    import ABSUI
    import AppKit
    import Observation
    import SwiftUI
    import Synchronization
    import Testing

    @testable import ABSAppModel
    @testable import Audiobookshelf

    // Share serialized foreground-window ownership with the native browser-rAF tests.
    @MainActor
    extension EPUBFollowAlongTests {
        @Test func runningTranscriptStatusIncludesItemAndProgress() {
            let message = TranscriptView.runningMessage(title: "Dune", progress: "Transcribing track 2 of 3")
            #expect(message.contains("Dune"))
            #expect(message.contains("Transcribing track 2 of 3"))
        }

        @Test(.timeLimit(.minutes(1)))
        func itemDetailOpensUnavailableTranscriptWithoutMovingPlaybackAndDismisses() async throws {
            try await AccessibilityTree.with {
                let item = ItemDetailPreviewData.book
                let detail = ItemDetailModel(
                    itemID: item.id, service: PreviewItemDetailService(item: item, behavior: .succeed),
                    cache: ProgressCache())
                await detail.load()
                let details = try #require(detail.details)
                let current = CurrentPlayback()
                let control = PreviewPlaybackControl(at: 1234)
                let server = UUID()
                control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: item.id)
                current.bind(control)
                let model = AppEnvironment.makeTranscription(playback: current)
                #expect(!model.isAvailable)
                let positionChanged = Mutex(false)
                withObservationTracking {
                    _ = control.currentTime
                } onChange: {
                    positionChanged.withLock { $0 = true }
                }
                let hosting = NSHostingView(
                    rootView: ItemDetailContent(model: detail, details: details)
                        .environment(model)
                        .environment(\.serverID, server)
                        .environment(\.currentPlayback, current))
                let window = NSWindow(
                    contentRect: CGRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled],
                    backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                let previousWindow = NSApplication.shared.keyWindow
                defer {
                    window.close()
                    previousWindow?.makeKey()
                }
                // Exercise sheet presentation from a visible host, not just an offscreen AX tree.
                window.makeKeyAndOrderFront(nil)

                @MainActor func element(_ key: String, in root: NSView) async throws -> NSObject {
                    let label = L10n.string(key)
                    for _ in 0..<300 {
                        root.layoutSubtreeIfNeeded()
                        if let element = AccessibilityTree.element(labelled: label, in: root) { return element }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    return try #require(AccessibilityTree.element(labelled: label, in: root))
                }

                @MainActor func staticText(_ key: String, in root: NSView) async throws -> NSObject {
                    let text = L10n.string(key)
                    for _ in 0..<300 {
                        root.layoutSubtreeIfNeeded()
                        if let element = AccessibilityTree.staticText(matching: text, in: root) { return element }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    return try #require(AccessibilityTree.staticText(matching: text, in: root))
                }

                @MainActor func call(_ name: String, on element: NSObject) throws -> Bool {
                    let selector = NSSelectorFromString(name)
                    try #require(element.responds(to: selector))
                    typealias Method = @convention(c) (NSObject, Selector) -> Bool
                    let method = unsafeBitCast(element.method(for: selector), to: Method.self)
                    return method(element, selector)
                }

                let entry = try await element("ButtonSessionTranscript", in: hosting)
                try #require(window.isVisible)
                try #require(hosting.window === window)
                let opened = try call("accessibilityPerformPress", on: entry)
                #expect(opened)
                for _ in 0..<300 {
                    if window.attachedSheet != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let sheet = try #require(window.attachedSheet)
                let content = try #require(sheet.contentView)
                let generate = try await element("ButtonTranscriptGenerate", in: content)
                let enabled = try call("isAccessibilityEnabled", on: generate)
                #expect(!enabled)
                _ = try await staticText("MessageTranscriptUnavailable", in: content)
                #expect(L10n.string("MessageTranscriptUnavailable") == "Not available in this build")
                _ = try await staticText("MessageTranscriptSessionOnly", in: content)
                #expect(!positionChanged.withLock { $0 })
                #expect(control.currentTime == 1234)
                #expect(!control.isPlaybackRequested)
                let done = try await element("ButtonDone", in: content)
                let dismissed = try call("accessibilityPerformPress", on: done)
                #expect(dismissed)
                for _ in 0..<300 {
                    if window.attachedSheet == nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(window.attachedSheet == nil)
                #expect(!positionChanged.withLock { $0 })
            }
        }
    }
#endif
