import ABSCore
import ABSPlayback
import Foundation

@testable import ABSAppModel

/// Original synthetic text and public metadata only. No Speech, audio bytes or fabricated clip-validity flag.
enum ExactWindowFixtures {
    static let words = ["amber", "birch", "cedar", "dawn", "elm", "fern", "grove", "heath"]
    static let passage = words.joined(separator: " ")
    static let second = "iris juniper kelp larch moss nettle oak pine"

    static func transcript(_ texts: [String], gap: Double = 0, start: Double = 0) throws -> TimedTranscript {
        let segments = texts.enumerated().map { index, text in
            let time = start + Double(index) * (1 + gap)
            return TimedTranscript.Segment(sourceIndex: 0, start: time, end: time + 1, text: text)
        }
        let duration = start + Double(texts.count) * (1 + gap) + 1
        return try TimedTranscript(
            segments: segments,
            timeline: PlaybackTimeline(tracks: [AudioTrack(startOffset: 0, duration: duration)], chapters: []))
    }

    static func window(_ texts: [String], gap: Double = 0, start: Double = 0) throws -> AlignmentWindow {
        let transcript = try transcript(texts, gap: gap, start: start)
        return try AlignmentWindow(transcript: transcript, cueIndices: 0..<transcript.cues.count)
    }

    static func align(
        _ text: String, _ cues: [String], budget: ExactWindowMatcher.Budget = .init()
    ) throws -> ExactWindowAlignment {
        ExactWindowMatcher.align(
            section: try AlignmentFixtures.section([text]), window: try window(cues), budget: budget)
    }

    static func windowRejection(_ transcript: TimedTranscript, _ indices: Range<Int>) -> ExactAlignmentRejection? {
        do throws(ExactAlignmentRejection) {
            _ = try AlignmentWindow(transcript: transcript, cueIndices: indices)
            return nil
        } catch { return error }
    }

    /// Short, distinct alphabetic scalars keep actual default raw-block cap fixtures inside the section cap.
    /// Hangul is not in the tokenizer's named barrier blocks. This fixture makes no Korean-language claim.
    static func rawBlocks(_ count: Int) -> (section: String, cues: [String]) {
        var left: [String] = []
        var right: [String] = []
        for index in 0..<count {
            let letter = String(Unicode.Scalar(0xAC00 + index)!)
            left.append("a b c \(letter) x")
            right.append("a b c \(letter) y")
        }
        var cues: [String] = []
        for start in stride(from: 0, to: count, by: 100) {
            cues.append(right[start..<min(start + 100, count)].joined(separator: " "))
        }
        return (left.joined(separator: " "), cues)
    }
}
