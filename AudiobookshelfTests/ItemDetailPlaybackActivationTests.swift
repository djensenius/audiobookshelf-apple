#if os(macOS)
    import ABSAppModel
    import ABSCore
    import ABSData
    import ABSPlayback
    import ABSUI
    import AppKit
    import SwiftUI
    import Testing

    @testable import Audiobookshelf

    /// Now Playing activation can outlive the audio start and the screen's play task.
    @MainActor
    private final class HeldNowPlayingActivation: NowPlayingHandle {
        private let gate = AsyncStream<Void>.makeStream()
        private(set) var isHeld = false
        private(set) var returned = false

        func invalidate() { release() }
        func release() { gate.continuation.finish() }

        func claimSystemPrimary(while isStillWanted: @MainActor () -> Bool) async {
            isHeld = true
            for await _ in gate.stream {}
            isHeld = false
            returned = true
        }
    }

    @MainActor
    @Suite(.timeLimit(.minutes(1)))
    struct ItemDetailPlaybackActivationTests {
        @Test(arguments: [false, true])
        func loadedPlaybackCanResumeOrReplayWhileActivationHoldsTheScreensPlayTask(ended: Bool) async throws {
            try await AccessibilityTree.with {
                let item = ItemDetailPreviewData.book
                let model = ItemDetailModel(
                    itemID: item.id, service: PreviewItemDetailService(item: item, behavior: .succeed),
                    cache: ProgressCache())
                await model.load()
                let details = try #require(model.details)
                let current = CurrentPlayback()
                let control = PreviewPlaybackControl(loaded: false)
                current.bind(control)
                let server = UUID()
                let activation = HeldNowPlayingActivation()
                defer { activation.release() }
                var starts = 0
                let play = PlayItemAction { itemID, _, _ in
                    starts += 1
                    control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: itemID)
                    control.session = PlaybackSession(id: "first", libraryItemId: itemID, mediaType: .book)
                    control.phase = .loaded
                    control.currentTime = 1234
                    control.duration = 2000
                    await control.resume(rewindingBy: nil)
                    await activation.claimSystemPrimary { control.isPlaybackRequested }
                }
                let hosting = NSHostingView(
                    rootView: ItemDetailContent(model: model, details: details)
                        .environment(\.serverID, server)
                        .environment(\.currentPlayback, current)
                        .environment(\.playItem, play))
                let window = NSWindow(
                    contentRect: CGRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled],
                    backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                defer { window.close() }

                @MainActor func button(_ key: String) async throws -> NSObject {
                    let label = L10n.string(key)
                    for _ in 0..<300 {
                        hosting.layoutSubtreeIfNeeded()
                        if let element = AccessibilityTree.element(labelled: label, in: hosting) {
                            return element
                        }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    return try #require(AccessibilityTree.element(labelled: label, in: hosting))
                }

                // SwiftUI's nodes implement these selectors without declaring NSAccessibility conformance.
                @MainActor func call(_ name: String, on element: NSObject) throws -> Bool {
                    let selector = NSSelectorFromString(name)
                    try #require(element.responds(to: selector))
                    typealias Method = @convention(c) (NSObject, Selector) -> Bool
                    let method = unsafeBitCast(element.method(for: selector), to: Method.self)
                    return method(element, selector)
                }

                let initial = try await button("ButtonPlay")
                #expect(try call("isAccessibilityEnabled", on: initial))
                #expect(try call("accessibilityPerformPress", on: initial))
                let pause = try await button("ButtonPause")
                #expect(activation.isHeld)
                #expect(!activation.returned)
                #expect(control.isPlaying)
                #expect(try call("isAccessibilityEnabled", on: pause))
                if ended {
                    control.isPlaying = false
                    control.isPlaybackRequested = false
                    control.currentTime = control.duration
                    control.isAtEnd = true
                } else {
                    #expect(try call("accessibilityPerformPress", on: pause))
                }
                #expect(!control.isPlaybackRequested)
                #expect(!control.isPlaying)
                #expect(activation.isHeld)
                let paused = try await button(ended ? "ButtonItemDetailPlayAgain" : "ButtonItemDetailResume")
                #expect(try call("isAccessibilityEnabled", on: paused))
                let intent = control.playbackIntentRevision
                // Both taps present the same ended/paused snapshot before either task dispatches.
                #expect(try call("accessibilityPerformPress", on: paused))
                #expect(try call("accessibilityPerformPress", on: paused))
                let resumed = try await button("ButtonPause")
                #expect(try call("isAccessibilityEnabled", on: resumed))
                #expect(control.isPlaying)
                #expect(control.currentTime == (ended ? 0 : 1234))
                #expect(control.playbackIntentRevision == intent + 1)
                #expect(control.session?.id == "first")
                #expect(activation.isHeld)
                #expect(!activation.returned)
                #expect(starts == 1)
            }
        }
    }
#endif
