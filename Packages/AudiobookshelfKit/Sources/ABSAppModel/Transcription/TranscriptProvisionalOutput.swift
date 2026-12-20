import Foundation

/// Awaited, provisional bytes only. No store, publication, durability or selection is implied.
/// A serial caller must await each operation and discard all output after any failure.
actor TranscriptProvisionalOutput {
    private var encoder: TranscriptCandidateEncoder
    private let sink: @Sendable (Data) async throws -> Void
    private var busy = false
    private var failed = false
    private var finished = false

    init(
        header: TranscriptCandidateHeader, limits: TranscriptCandidateLimits,
        sink: @escaping @Sendable (Data) async throws -> Void
    ) throws {
        encoder = try TranscriptCandidateEncoder(header: header, limits: limits)
        self.sink = sink
    }

    func begin() async throws {
        try await perform { (try $0.begin(), ()) }
    }

    func beginTrack(_ track: TranscriptCandidateTrack) async throws {
        try await perform { (try $0.beginTrack(track), ()) }
    }

    func append(_ run: TimedTranscriptRun) async throws {
        try await perform { (try $0.append(run), ()) }
    }

    func endTrack() async throws {
        try await perform { (try $0.endTrack(), ()) }
    }

    func finish() async throws -> TranscriptCandidateSummary {
        let summary = try await perform { try $0.end() }
        finished = true
        return summary
    }

    private func perform<Value: Sendable>(
        _ encode: (inout TranscriptCandidateEncoder) throws -> (Data, Value)
    ) async throws -> Value {
        do {
            try Task.checkCancellation()
            guard !failed, !busy, !finished else { throw TranscriptCandidateCodecError.failed }
            busy = true
            // Validate before the sink sees any bytes. Only this frame lives across the await.
            let (frame, value) = try encode(&encoder)
            try await sink(frame)
            try Task.checkCancellation()
            // A reentrant overlap can poison us while the sink is suspended.
            guard !failed else { throw TranscriptCandidateCodecError.failed }
            busy = false
            return value
        } catch {
            failed = true
            // Clearing busy after overlap is safe because failed remains sticky for every call.
            busy = false
            throw error
        }
    }
}
