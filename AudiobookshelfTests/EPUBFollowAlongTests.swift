import AVFoundation
import Foundation
import Testing

/// Foreground browser-rAF controls for raw AVPlayer, not the app's AudioEngine.
/// No user media, network, Speech or production extraction. One track, zero start offset only.
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct EPUBFollowAlongTests {
    typealias Fixture = EPUBFollowAlongFixture

    private func utf16(_ value: Any?) -> [UInt16]? {
        (value as? String).map { Array($0.utf16) }
    }

    @Test func generatedCFIsFollowRawPlayerWhilePlayingAndIndependentSelectionSeeks() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.start()
        #expect(fixture.captureSummary["originalRAF"] as? Bool == true)
        #expect(fixture.captureSummary["hidden"] as? Bool == false)
        #expect(utf16(fixture.captureSummary["text"]) == Array((Fixture.first + Fixture.second).utf16))
        #expect((fixture.captureSummary["nodes"] as? Int ?? 0) >= 6)
        let mapping = try await fixture.align(fixture.transcript.cues.map(\.segment.text))
        #expect(mapping["status"] as? String == "exact-unique-ordered")
        #expect(mapping["confidence"] as? String == "synthetic-exact-only")
        let anchors = try #require(mapping["anchors"] as? [[String: Any]])
        try #require(anchors.count == 2)
        #expect(anchors[0]["start"] as? Int == 0)
        #expect(anchors[0]["end"] as? Int == Fixture.first.utf16.count)
        #expect(anchors[1]["start"] as? Int == Fixture.first.utf16.count)
        #expect(anchors[1]["end"] as? Int == (Fixture.first + Fixture.second).utf16.count)
        #expect(anchors[1]["startNodeOffset"] as? Int == 0)
        #expect(utf16(anchors[1]["startNodeText"]) == Array("Beyond the ".utf16))
        #expect(anchors.allSatisfy { ($0["cfi"] as? String)?.hasPrefix("epubcfi(") == true })
        #expect(anchors[0]["cfi"] as? String != anchors[1]["cfi"] as? String)

        let pausedSeeks = [(0.25, Fixture.first, 0), (2.25, Fixture.second, 1), (0.5, Fixture.first, 0)]
        for (time, text, index) in pausedSeeks {
            try await fixture.seek(time)
            #expect(abs(fixture.player.currentTime().seconds - time) < 0.02)
            let highlight = try await fixture.highlight()
            #expect(highlight["status"] as? String == "highlighted")
            #expect(utf16(highlight["text"]) == Array(text.utf16))
            #expect(highlight["cfi"] as? String == anchors[index]["cfi"] as? String)
            #expect(highlight["start"] as? Int == anchors[index]["start"] as? Int)
            #expect(highlight["end"] as? Int == anchors[index]["end"] as? Int)
            #expect((highlight["rects"] as? Int ?? 0) > 0)
            #expect((highlight["marks"] as? Int ?? 0) > 0)
        }

        // Independently built text-node endpoints; NOT a stored CFI put back into Selection.
        let selected = try await fixture.js("return fixtureControl.selectSecondParagraph()")
        #expect(selected["status"] as? String == "selected")
        #expect(utf16(selected["text"]) == Array(Fixture.second.utf16))
        let reverse = try await fixture.seekSelection()
        #expect(reverse["start"] as? Int == Fixture.first.utf16.count)
        #expect(reverse["end"] as? Int == (Fixture.first + Fixture.second).utf16.count)
        #expect((reverse["cfi"] as? String)?.hasPrefix("epubcfi(") == true)
        #expect(abs(fixture.player.currentTime().seconds - 2) < 0.02)
        #expect(utf16(try await fixture.highlight()["text"]) == Array(Fixture.second.utf16))

        // Periodic AVPlayer callbacks must change the actual attached highlight WHILE playing.
        try await fixture.seek(1.2)
        try await fixture.startFollowing()
        fixture.player.play()
        try await fixture.wait("first live cue") {
            fixture.liveError != nil
                || (fixture.liveWasPlaying && self.utf16(fixture.liveHighlight["text"]) == Array(Fixture.first.utf16))
        }
        try #require(fixture.liveError == nil)
        #expect((fixture.liveTime ?? .infinity) < 2)
        #expect(fixture.player.rate > 0)
        try await fixture.wait("second live cue") {
            fixture.liveError != nil
                || (fixture.liveWasPlaying && self.utf16(fixture.liveHighlight["text"]) == Array(Fixture.second.utf16))
        }
        try #require(fixture.liveError == nil)
        #expect(fixture.player.rate > 0)
        #expect((fixture.liveTime ?? 0) >= 2)
        #expect(fixture.player.currentTime().seconds < 4)
        #expect(fixture.liveHighlight["cfi"] as? String == anchors[1]["cfi"] as? String)
        #expect((fixture.liveHighlight["marks"] as? Int ?? 0) > 0)
        #expect(fixture.liveUpdateCount >= 2)
        #expect(fixture.maximumInFlightUpdates == 1)
        #expect(fixture.pendingTimeCount <= 1)
        let updatesAtClose = fixture.liveUpdateCount
        fixture.close()  // While playing: cancels observer/task, detaches reader, invalidates publication.
        await fixture.settleFollowing()
        #expect(!fixture.hasTimeObserver)
        #expect(fixture.pendingTimeCount == 0)
        #expect(fixture.inFlightUpdates == 0)
        #expect(fixture.liveUpdateCount == updatesAtClose)
        #expect(fixture.player.rate == 0)
    }

    @Test func mismatchedRepeatedReorderedAndNativeBoundedControlsDoNotGuess() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.start()
        #expect(try await fixture.align(["Not in this generated book."])["status"] as? String == "mismatch")
        #expect(try await fixture.align(["A bell."])["status"] as? String == "ambiguous")
        #expect(try await fixture.align([Fixture.second, Fixture.first])["status"] as? String == "reordered")
        let oversized: [[String]] = [
            Array(repeating: Fixture.first, count: 17),
            [String(repeating: "x", count: 4097)],
            [""], [],
        ]
        for texts in oversized {
            _ = try await fixture.align([Fixture.first, Fixture.second])
            #expect(try await fixture.highlight()["status"] as? String == "highlighted")
            let transfers = fixture.alignmentArgumentTransfers
            let rejection = try await fixture.align(texts)
            #expect(rejection["status"] as? String == "limit")
            #expect(rejection["boundary"] as? String == "native")
            #expect(fixture.alignmentArgumentTransfers == transfers)
            #expect(try await fixture.highlight()["status"] as? String == "no-cue")
        }
        _ = try await fixture.align([Fixture.first, Fixture.second])
        _ = try await fixture.js("return fixtureControl.mutate()")
        #expect(try await fixture.highlight()["status"] as? String == "stale")
        #expect(try await fixture.align([Fixture.first])["status"] as? String == "stale")
    }

    @Test func replacementAndActiveFrameNavigationInvalidateIdenticalText() async throws {
        let replacement = try Fixture()
        defer { replacement.close() }
        try await replacement.start()
        _ = try await replacement.align([Fixture.first, Fixture.second])
        #expect(try await replacement.highlight()["status"] as? String == "highlighted")
        try await replacement.startFollowing()
        try await replacement.open("replacement-890")
        #expect(!replacement.hasTimeObserver)
        #expect(replacement.inFlightUpdates == 0)
        #expect(try await replacement.highlight()["status"] as? String == "stale")
        #expect(try await replacement.js("return fixtureControl.selection()")["status"] as? String == "stale")
        replacement.close()

        let navigation = try Fixture()
        defer { navigation.close() }
        try await navigation.start()
        _ = try await navigation.align([Fixture.first, Fixture.second])
        #expect(try await navigation.highlight()["status"] as? String == "highlighted")
        try await navigation.startFollowing()
        navigation.player.play()
        _ = try await navigation.js("return fixtureControl.navigateFrame()")
        var changed = false
        for _ in 0..<100 {
            changed = try await navigation.js("return fixtureControl.frameChanged()")["changed"] as? Bool == true
            if changed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(changed)
        try await navigation.wait("navigation retires live observer") {
            navigation.liveError != nil || !navigation.hasTimeObserver
        }
        #expect(navigation.liveError == nil)
        #expect(navigation.liveHighlight["status"] as? String == "stale")
        await navigation.settleFollowing()
        #expect(navigation.inFlightUpdates == 0)
        #expect(try await navigation.highlight()["status"] as? String == "stale")
        #expect(try await navigation.js("return fixtureControl.selection()")["status"] as? String == "stale")
    }

    @Test func oversizedStaleDOMRejectsBeforeSnapshotSerialization() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.start()
        _ = try await fixture.align([Fixture.first, Fixture.second])
        _ = try await fixture.js("return fixtureControl.inflate()")
        #expect(try await fixture.highlight()["status"] as? String == "stale")
    }

    @Test func sandboxMustHaveExactlyTheProductionToken() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.start()
        _ = try await fixture.align([Fixture.first, Fixture.second])
        _ = try await fixture.js(
            """
            document.querySelector('iframe').setAttribute('sandbox', 'allow-same-origin allow-popups')
            return {}
            """)
        #expect(try await fixture.highlight()["status"] as? String == "stale")
    }
}
