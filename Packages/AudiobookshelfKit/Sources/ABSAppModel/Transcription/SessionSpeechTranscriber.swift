import ABSCore
import ABSDownloads
import ABSPlayback
import Foundation

/// Session-memory only. No UI factory is installed: production composition remains CLOSED until
/// AccountManager supplies live credential/session, locale and model permission in checkAuthority.
/// This required synchronous check must be cheap and nonblocking; it runs before every prepare,
/// every provisional group and final success. It is not a default-true authorizer or storage permit.
struct SessionSpeechTranscriber: Sendable {
    struct Bounds: Sendable {
        var textBytes = 8 * 1024 * 1024
        var groups = 65_536
        var groupUTF16 = 4_096

        func validate() throws {
            guard textBytes > 0, textBytes <= 8 * 1024 * 1024, groups > 0, groups <= 65_536,
                groupUTF16 > 0, groupUTF16 <= 4_096
            else { throw SpeechFileError.invalidLimits }
        }
    }

    struct Track: Sendable {
        let sourceIndex: Int
        let url: URL
        let start: Double
        let duration: Double
    }

    typealias Stream =
        @Sendable (
            URL, Locale, SpeechFileLimits, Int, @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws -> Void

    private let locale: Locale
    private let limits: SpeechFileLimits
    private let bounds: Bounds
    private let checkAuthority: @Sendable () throws -> Void
    private let reportProgress: @Sendable (SessionTranscriptProgress) async -> Void
    private let stream: Stream

    init(
        locale: Locale, limits: SpeechFileLimits, bounds: Bounds = .init(),
        checkAuthority: @escaping @Sendable () throws -> Void,
        reportProgress: @escaping @Sendable (SessionTranscriptProgress) async -> Void = { _ in }
    ) {
        self.init(
            locale: locale, limits: limits, bounds: bounds, checkAuthority: checkAuthority,
            reportProgress: reportProgress,
            testingStream: { url, locale, limits, bytes, sink in
                try await SpeechFileTranscriber.streamCoarse(
                    localFile: url, locale: locale, limits: limits, maxGroupBytes: bytes, sink: sink)
            })
    }

    /// Internal fixture seam: tests drive real SpeechSessionRunner with controlled sessions.
    init(
        locale: Locale, limits: SpeechFileLimits, bounds: Bounds = .init(),
        checkAuthority: @escaping @Sendable () throws -> Void,
        reportProgress: @escaping @Sendable (SessionTranscriptProgress) async -> Void = { _ in },
        testingStream: @escaping Stream
    ) {
        self.locale = locale
        self.limits = limits
        self.bounds = bounds
        self.checkAuthority = checkAuthority
        self.reportProgress = reportProgress
        stream = testingStream
    }

    func transcribe(
        _ input: TranscriptionInputOwner,
        checkPlayback: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> TimedTranscript {
        // The usage scope consumes issuance even if limits/account/locale admission later fails.
        // Its ACK occurs only after the task, prepare frames, real runner and listener have joined.
        let index = try await input.withSpeechUsage { entries, cancellation in
            let result = try await Self.joined(
                requests: cancellation.requests, request: { input.cancelSpeech() },
                finish: { cancellation.finish() }
            ) {
                let tracks = entries.map {
                    Track(
                        sourceIndex: $0.sourceIndex, url: $0.url, start: $0.track.startOffset,
                        duration: $0.track.duration)
                }
                return try await transcribeTracks(
                    tracks, checkInput: { try input.checkSpeechAdmission() },
                    verifyTrack: { try input.verifyBeforeSpeechTrack() }, checkPlayback: checkPlayback,
                    reportProgress: reportProgress)
            }
            try input.checkSpeechAdmission()
            try checkAuthority()
            return result
        }
        // Cleanup/ACK itself suspends. Recheck after that final await before exposing text.
        try Task.checkCancellation()
        try input.verifyRetainedInput()
        try checkAuthority()
        return index
    }

    /// Both tasks are owned and joined. Only this off-main listener invokes Task.cancel, which
    /// can execute arbitrary synchronous cancellation handlers. Revokers only latch and yield.
    /// No onTermination callback captures input, and no detached cancellation/drain is abandoned.
    static func joined<Value: Sendable>(
        requests: AsyncStream<Void>, request: @escaping @Sendable () -> Void,
        finish: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let runner = Task.detached { try await operation() }
        let listener = Task.detached {
            for await _ in requests {
                runner.cancel()
                break
            }
        }
        return try await withTaskCancellationHandler {
            let result = await runner.result
            finish()
            await listener.value
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            request()
        }
    }

    /// Shared serial algorithm; tracks are never sorted or renumbered before Speech. Only the
    /// existing final index normalizes playback overlap/offsets, without inventing timing in gaps.
    func transcribeTracks(
        _ tracks: [Track], checkInput: @escaping @Sendable () throws -> Void,
        verifyTrack: @escaping @Sendable () throws -> Void,
        checkPlayback: @escaping @Sendable () async throws -> Void = {},
        reportProgress: @escaping @Sendable (SessionTranscriptProgress) async -> Void = { _ in }
    ) async throws -> TimedTranscript {
        try limits.validate()
        try bounds.validate()
        try checkAuthority()
        try checkInput()
        guard !tracks.isEmpty, tracks.count <= 128,
            tracks.enumerated().allSatisfy({ index, track in
                track.sourceIndex == index && track.start.isFinite && track.start >= 0
                    && track.duration.isFinite && track.duration > 0 && (track.start + track.duration).isFinite
            })
        else { throw SpeechFileError.invalidLocalFile }
        let output = Output(bounds: bounds)
        let totalDuration = tracks.reduce(0.0) { $0 + $1.duration }
        let progress = SessionTranscriptionProgressCounter(totalDuration: totalDuration)
        for (trackOffset, track) in tracks.enumerated() {
            try Task.checkCancellation()
            try checkAuthority()
            try await checkPlayback()
            try verifyTrack()
            try checkInput()
            await reportProgress(
                await progress.beginTrack(
                    number: trackOffset + 1, count: tracks.count, duration: track.duration))
            // streamCoarse.prepare opens AVAudioFile: the hold and checks above precede that open.
            try await stream(track.url, locale, limits, bounds.groupUTF16 * 4) { run in
                try Task.checkCancellation()
                try checkAuthority()
                try checkInput()
                try await checkPlayback()
                try await output.append(run, sourceIndex: track.sourceIndex)
                if let update = await progress.reportRunEnd(
                    run.end, trackDuration: track.duration, number: trackOffset + 1, count: tracks.count)
                {
                    await reportProgress(update)
                }
            }
            try await checkPlayback()
            if let update = await progress.finishTrack(number: trackOffset + 1, count: tracks.count) {
                await reportProgress(update)
            }
        }
        try Task.checkCancellation()
        try checkAuthority()
        try checkInput()
        try await checkPlayback()
        await reportProgress(SessionTranscriptProgress(phase: .finalizing))
        let timeline = PlaybackTimeline(
            tracks: tracks.map { AudioTrack(startOffset: $0.start, duration: $0.duration) }, chapters: [])
        let index = try await output.index(timeline: timeline)
        try Task.checkCancellation()
        try checkAuthority()
        try checkInput()
        return index
    }

    private actor SessionTranscriptionProgressCounter {
        private let totalDuration: Double
        private var completedDuration = 0.0
        private var currentTrackDuration = 0.0
        private var furthestAudioDuration = 0.0
        private var lastReportedPercent = -1

        init(totalDuration: Double) { self.totalDuration = totalDuration }

        func beginTrack(number: Int, count: Int, duration: Double) -> SessionTranscriptProgress {
            currentTrackDuration = duration
            let previousAudioFraction = completedDuration > 0 ? fraction(completedDuration) : nil
            return makeProgress(number: number, count: count, fraction: previousAudioFraction)
        }

        func reportRunEnd(
            _ end: Double, trackDuration: Double, number: Int, count: Int
        ) -> SessionTranscriptProgress? {
            let inTrack = min(max(end, 0), min(trackDuration, currentTrackDuration))
            furthestAudioDuration = max(furthestAudioDuration, completedDuration + inTrack)
            let value = fraction(furthestAudioDuration)
            let percent = value.map { Int($0 * 100) } ?? -1
            guard percent != lastReportedPercent else { return nil }
            lastReportedPercent = percent
            return makeProgress(number: number, count: count, fraction: value)
        }

        func finishTrack(number: Int, count: Int) -> SessionTranscriptProgress? {
            completedDuration = min(totalDuration, completedDuration + currentTrackDuration)
            furthestAudioDuration = max(furthestAudioDuration, completedDuration)
            let value = fraction(furthestAudioDuration)
            let percent = value.map { Int($0 * 100) } ?? -1
            guard percent != lastReportedPercent else { return nil }
            lastReportedPercent = percent
            return makeProgress(number: number, count: count, fraction: value)
        }

        private func fraction(_ audioSeconds: Double) -> Double? {
            guard totalDuration.isFinite, totalDuration > 0, audioSeconds.isFinite else { return nil }
            return min(max(audioSeconds / totalDuration, 0), 1)
        }

        private func makeProgress(number: Int, count: Int, fraction: Double?) -> SessionTranscriptProgress {
            SessionTranscriptProgress(
                phase: .transcribing, currentTrack: number, trackCount: count, fractionCompleted: fraction)
        }
    }

    private actor Output {
        let bounds: Bounds
        var bytes = 0
        var segments: [TimedTranscript.Segment] = []

        init(bounds: Bounds) { self.bounds = bounds }

        func append(_ run: TimedTranscriptRun, sourceIndex: Int) throws {
            let size = run.text.utf8.count
            guard segments.count < bounds.groups, size <= bounds.textBytes - bytes,
                run.text.utf16.count <= bounds.groupUTF16
            else { throw TranscriptValidationError.limitExceeded }
            bytes += size
            segments.append(.init(sourceIndex: sourceIndex, start: run.start, end: run.end, text: run.text))
        }

        func index(timeline: PlaybackTimeline) throws -> TimedTranscript {
            try TimedTranscript(segments: segments, timeline: timeline)
        }
    }
}
