import ABSAppModel
import ABSCore
import ABSPlayback
import ABSUI
import SwiftUI
import Testing

@testable import Audiobookshelf

#if os(macOS)
    import AppKit

    @MainActor
    @Suite struct PlayerChapterAccessibilityTests {
        @Test(
            arguments: [DynamicTypeSize.large, .accessibility5],
            ["I", String(repeating: "A long chapter title ", count: 20)])
        func chapterTitleIsANamedButtonWithTheFullTitleAndAnAction(size: DynamicTypeSize, title: String) async throws {
            try await AccessibilityTree.with {
                var activations = 0
                let hosting = NSHostingView(
                    rootView: PlayerChapterButton(title: title) { activations += 1 }
                        .dynamicTypeSize(size)
                        .frame(width: 280))
                let window = NSWindow(
                    contentRect: CGRect(x: 0, y: 0, width: 320, height: 900), styleMask: [.titled],
                    backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                defer { window.close() }
                let label = L10n.string("HeaderChapters")
                for _ in 0..<300 where AccessibilityTree.element(labelled: label, in: hosting) == nil {
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                let element = try #require(AccessibilityTree.element(labelled: label, in: hosting))
                #expect(Self.string("accessibilityRole", of: element) == NSAccessibility.Role.button.rawValue)
                #expect(Self.string("accessibilityValue", of: element) == title)
                let frame = try #require(element.value(forKey: "accessibilityFrame") as? NSValue).rectValue
                #expect(frame.width >= 44)
                #expect(frame.height >= 44)
                let press = NSSelectorFromString("accessibilityPerformPress")
                #expect(element.responds(to: press))
                _ = element.perform(press)
                #expect(activations == 1)
            }
        }

        @Test(arguments: ["gap", "blank", "none"])
        func toolbarFallbackKeepsItsAccessibleActionAndDisabledState(kind: String) async throws {
            let playback = PreviewPlaybackControl(at: 0)
            playback.timeline = PlaybackTimeline(
                tracks: [AudioTrack(index: 1, duration: 100, mimeType: "audio/mpeg")],
                chapters: kind == "none"
                    ? []
                    : [
                        Chapter(
                            id: 0, start: kind == "gap" ? 10 : 0, end: 100, title: kind == "blank" ? " \n" : "Later")
                    ])
            let suite = "PlayerChapterAccessibilityTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = PlayerViewModel(playback: playback, settings: AppSettings(defaults: defaults))
            #expect(PlayerChapterNavigation(hasChapters: model.hasChapters, title: model.chapterTitle).title == nil)
            #expect(model.hasChapters == (kind != "none"))
            try await AccessibilityTree.with {
                var sheet: PlayerSheet?
                let hosting = NSHostingView(
                    rootView: ChaptersSlot(model: model, sheet: Binding(get: { sheet }, set: { sheet = $0 })))
                let window = NSWindow(
                    contentRect: CGRect(x: 0, y: 0, width: 320, height: 100), styleMask: [.titled],
                    backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                defer { window.close() }
                let label = L10n.string("HeaderChapters")
                for _ in 0..<300 where AccessibilityTree.element(labelled: label, in: hosting) == nil {
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                let element = try #require(AccessibilityTree.element(labelled: label, in: hosting))
                #expect(Self.string("accessibilityRole", of: element) == NSAccessibility.Role.button.rawValue)
                let enabled = element.value(forKey: "accessibilityEnabled") as? NSNumber
                #expect(enabled?.boolValue == (kind != "none"))
                if kind != "none" {
                    _ = element.perform(NSSelectorFromString("accessibilityPerformPress"))
                    #expect(sheet == .chapters)
                }
            }
        }

        private static func string(_ name: String, of element: NSObject) -> String? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue() as? String
        }
    }
#endif
