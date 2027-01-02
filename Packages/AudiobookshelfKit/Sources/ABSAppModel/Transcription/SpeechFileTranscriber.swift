import AVFoundation
import CoreMedia
import Foundation
import Speech
import Synchronization

/// Caller-selected limits for one local file, not limits for an entire book.
public struct SpeechFileLimits: Sendable {
    public let maxFileBytes: Int64
    public let maxFrames: Int64
    public let maxDuration: Double
    public let maxResults: Int
    public let maxEvents: Int
    public let maxRuns: Int
    public let maxTextBytes: Int

    public init(
        maxFileBytes: Int64, maxFrames: Int64, maxDuration: Double,
        maxResults: Int, maxEvents: Int, maxRuns: Int, maxTextBytes: Int
    ) {
        self.maxFileBytes = maxFileBytes
        self.maxFrames = maxFrames
        self.maxDuration = maxDuration
        self.maxResults = maxResults
        self.maxEvents = maxEvents
        self.maxRuns = maxRuns
        self.maxTextBytes = maxTextBytes
    }

    func validationLimits(duration: Double) -> TranscriptValidationLimits {
        TranscriptValidationLimits(
            duration: duration, results: maxResults, events: maxEvents, runs: maxRuns, utf8Bytes: maxTextBytes)
    }

    func validate() throws {
        guard maxFileBytes > 0, maxFrames > 0, maxDuration.isFinite, maxDuration > 0 else {
            throw SpeechFileError.invalidLimits
        }
        _ = try TranscriptAccumulator(limits: validationLimits(duration: maxDuration))
    }
}

public enum SpeechFileError: Error, Sendable, Equatable {
    case invalidLimits
    case invalidLocalFile
    case inputLimitExceeded
    case fileSizeLimitExceeded
    case durationLimitExceeded
    case unavailable(SpeechAssetStatus)
}

public enum SpeechAssetStatus: Sendable, Equatable {
    case unsupported
    case supported
    case downloading
    case installed
    case unknown
}

/// Unwired, single-file transcription. The caller must hold a genuinely immutable, stable,
/// local source for the entire call: a URL or open file descriptor alone is not such a lease.
/// The caller must independently guard publication against session/account changes.
/// A final run ending just past the file is normalized to its end within 31.25 microseconds,
/// a conservative ceiling informed by observation, not a guarantee of Speech's timing grid.
/// The end of file comes from the container-reported frame count, which some compressed
/// formats only estimate; an integral, representable rate is required, and original ordering
/// is validated.
///
/// File size and decoded duration/frame count are preflight metadata bounds, not a guarantee
/// about malformed files or Speech's internal allocation, buffering, or runtime. Transcription
/// itself never installs assets. The separate install operation below is only called from the
/// explicit user action; Apple manages any installed assets and may retain or update them.
public enum SpeechFileTranscriber {
    public static func transcribe(
        localFile: URL, locale: Locale, limits: SpeechFileLimits
    ) async throws -> [TimedTranscriptRun] {
        let (session, validation) = try await prepare(localFile: localFile, locale: locale, limits: limits)
        return try await SpeechSessionRunner.run(session, limits: validation)
    }

    /// The sink receives provisional runs only. Its caller owns private staging and must discard
    /// it on every error or cancellation; only a successful return permits a later commit.
    /// Backpressure is cooperative: do not wait for an uncooperative sink on logout or playback.
    /// This does not bound Speech/service buffers, conversion, assets, viewer memory or storage.
    static func stream(
        localFile: URL, locale: Locale, limits: SpeechFileLimits, maxRunBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        guard maxRunBytes > 0 else { throw TranscriptValidationError.invalidLimits }
        let (session, validation) = try await prepare(localFile: localFile, locale: locale, limits: limits)
        try await SpeechSessionRunner.stream(session, limits: validation, maxRunBytes: maxRunBytes, sink: sink)
    }

    /// Emits provisional, non-overlapping coarse groups for exactly one track. Transitively
    /// overlapping runs are concatenated verbatim and use their full union; adjacency and gaps
    /// remain separate. These ranges do not give word timing or alignment. The caller must
    /// separately map track-local times, stage privately, and discard everything on failure.
    /// The group and one lookahead run are each capped in UTF-8 bytes; concatenation may make
    /// temporary copies. This is not a storage quota or a bound on Swift/Speech allocations.
    /// Existing per-file input and validation work limits apply. Cancellation is cooperative.
    static func streamCoarse(
        localFile: URL, locale: Locale, limits: SpeechFileLimits, maxGroupBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        guard maxGroupBytes > 0 else { throw TranscriptValidationError.invalidLimits }
        let (session, validation) = try await prepare(localFile: localFile, locale: locale, limits: limits)
        try await SpeechSessionRunner.streamCoarse(
            session, limits: validation, maxGroupBytes: maxGroupBytes, sink: sink)
    }

    static var supportedLocales: [Locale] { get async { await SpeechTranscriber.supportedLocales } }

    static func assetStatus(for locale: Locale) async -> SpeechAssetStatus {
        guard SpeechTranscriber.isAvailable,
            let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        else { return .unsupported }
        let module = makeModule(locale: supported)
        return status(await AssetInventory.status(forModules: [module]))
    }

    /// Starts an Apple-managed locale-asset download only when explicitly called by the UI.
    static func installAssets(for locale: Locale) async throws -> SpeechAssetStatus {
        try Task.checkCancellation()
        guard SpeechTranscriber.isAvailable else { throw SpeechFileError.unavailable(.unsupported) }
        let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        try Task.checkCancellation()
        guard let supported else { throw SpeechFileError.unavailable(.unsupported) }
        let module = makeModule(locale: supported)
        let before = await AssetInventory.status(forModules: [module])
        try Task.checkCancellation()
        switch before {
        case .installed:
            return .installed
        case .unsupported:
            throw SpeechFileError.unavailable(.unsupported)
        case .downloading:
            throw SpeechFileError.unavailable(.downloading)
        case .supported:
            break
        @unknown default:
            throw SpeechFileError.unavailable(.unknown)
        }
        try Task.checkCancellation()
        let request: AssetInstallationRequest?
        do {
            request = try await AssetInventory.assetInstallationRequest(supporting: [module])
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        guard let request else {
            let after = await AssetInventory.status(forModules: [module])
            try Task.checkCancellation()
            guard after == .installed else { throw SpeechFileError.unavailable(status(after)) }
            return .installed
        }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await request.downloadAndInstall()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            request.progress.cancel()
        }
        try Task.checkCancellation()
        let after = await AssetInventory.status(forModules: [module])
        guard after == .installed else { throw SpeechFileError.unavailable(status(after)) }
        return .installed
    }

    private static func makeModule(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    private static func status(_ status: AssetInventory.Status) -> SpeechAssetStatus {
        switch status {
        case .unsupported: .unsupported
        case .supported: .supported
        case .downloading: .downloading
        case .installed: .installed
        @unknown default: .unknown
        }
    }

    private static func prepare(
        localFile: URL, locale: Locale, limits: SpeechFileLimits
    ) async throws -> (AppleSpeechFileSession, TranscriptValidationLimits) {
        try limits.validate()
        try Task.checkCancellation()
        guard localFile.isFileURL, localFile.query == nil, localFile.fragment == nil else {
            throw SpeechFileError.invalidLocalFile
        }
        let values = try localFile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else {
            throw SpeechFileError.invalidLocalFile
        }
        guard Int64(size) <= limits.maxFileBytes else { throw SpeechFileError.fileSizeLimitExceeded }
        let file = try AVAudioFile(forReading: localFile)
        let frames = file.length
        let rate = file.processingFormat.sampleRate
        let duration = try inputDuration(frames: frames, rate: rate, limits: limits)
        guard let audioEnd = speechAudioEnd(frames: frames, sampleRate: rate) else {
            throw SpeechFileError.invalidLocalFile
        }

        guard SpeechTranscriber.isAvailable else { throw SpeechFileError.unavailable(.unsupported) }
        let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        try Task.checkCancellation()
        guard let supported else { throw SpeechFileError.unavailable(.unsupported) }
        let module = makeModule(locale: supported)
        let status = await AssetInventory.status(forModules: [module])
        try Task.checkCancellation()
        try checkAssetStatus(status)
        let session = AppleSpeechFileSession(file: file, module: module, audioEnd: audioEnd)
        return (session, limits.validationLimits(duration: duration))
    }

    static func inputDuration(frames: Int64, rate: Double, limits: SpeechFileLimits) throws -> Double {
        guard speechAudioEnd(frames: frames, sampleRate: rate) != nil else { throw SpeechFileError.invalidLocalFile }
        let duration = Double(frames) / rate
        guard duration.isFinite, duration > 0 else { throw SpeechFileError.invalidLocalFile }
        guard frames <= limits.maxFrames, duration <= limits.maxDuration else {
            throw SpeechFileError.durationLimitExceeded
        }
        return duration
    }

    static func checkAssetStatus(_ status: AssetInventory.Status) throws {
        switch status {
        case .installed: break
        case .unsupported: throw SpeechFileError.unavailable(.unsupported)
        case .supported: throw SpeechFileError.unavailable(.supported)
        case .downloading: throw SpeechFileError.unavailable(.downloading)
        @unknown default: throw SpeechFileError.unavailable(.unknown)
        }
    }
}

enum SpeechCoarseGroupError: Error, Sendable, Equatable {
    case groupLimitExceeded
}

/// Access is serial: the runner awaits each input and finishes only after the session succeeds.
private actor SpeechCoarseGroups {
    private let maxBytes: Int
    private let sink: @Sendable (TimedTranscriptRun) async throws -> Void
    private var pending: TimedTranscriptRun?
    private var pendingBytes = 0

    init(maxBytes: Int, sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void) {
        self.maxBytes = maxBytes
        self.sink = sink
    }

    func accept(_ run: TimedTranscriptRun) async throws {
        try Task.checkCancellation()
        let bytes = run.text.utf8.count
        guard bytes <= maxBytes else { throw SpeechCoarseGroupError.groupLimitExceeded }
        if let current = pending {
            if run.start < current.end {
                guard bytes <= maxBytes - pendingBytes else { throw SpeechCoarseGroupError.groupLimitExceeded }
                pending = TimedTranscriptRun(
                    text: current.text + run.text, start: current.start, end: max(current.end, run.end))
                pendingBytes += bytes
                return
            }
            try await sink(current)
            try Task.checkCancellation()
        }
        pending = run
        pendingBytes = bytes
    }

    func finish() async throws {
        try Task.checkCancellation()
        do {
            if let pending { try await sink(pending) }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        pending = nil
        pendingBytes = 0
    }
}

/// One run owns one session. `cancel` must end the result stream and unblock pending work.
protocol SpeechFileSession: Sendable {
    func start() async throws
    func finish() async throws
    func cancel() async
    func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun]
    func stream(
        limits: TranscriptValidationLimits, maxRunBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws
}

/// One downloaded file is handed to SpeechAnalyzer as a single input. The app does not split
/// tracks into chunks; the conservative file and duration bounds remain in force until a separately
/// tested chunk/seam design is available.
private struct AppleSpeechFileSession: SpeechFileSession {
    let file: AVAudioFile
    let module: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let audioEnd: CMTime

    init(file: AVAudioFile, module: SpeechTranscriber, audioEnd: CMTime) {
        self.file = file
        self.module = module
        self.analyzer = SpeechAnalyzer(modules: [module])
        self.audioEnd = audioEnd
    }

    func start() async throws {
        try await analyzer.start(inputAudioFile: file, finishAfterFile: false)
    }

    func finish() async throws {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
    }

    func cancel() async {
        await analyzer.cancelAndFinishNow()
    }

    func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
        var accumulator = try TranscriptAccumulator(limits: limits)
        for try await result in module.results {
            try Task.checkCancellation()
            try accumulator.consumeSpeechResult(text: result.text, isFinal: result.isFinal, audioEnd: audioEnd)
        }
        try Task.checkCancellation()
        // The runner independently waits for successful analyzer finalization before returning.
        try accumulator.consume(.completed)
        return try accumulator.finish()
    }

    func stream(
        limits: TranscriptValidationLimits, maxRunBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: maxRunBytes)
        for try await result in module.results {
            try Task.checkCancellation()
            try await state.streamSpeechResult(
                text: result.text, isFinal: result.isFinal, audioEnd: audioEnd, sink: sink)
        }
        try Task.checkCancellation()
        try state.consume(.completed)
        try state.finish()
    }
}

/// Checks scalar widths without creating an owned String, including for non-ASCII text.
private func checkedSpeechText(_ slice: AttributedSubstring, maxBytes: Int) throws -> String {
    var bytes = 0
    for scalar in slice.unicodeScalars {
        try Task.checkCancellation()
        let width = scalar.value < 0x80 ? 1 : scalar.value < 0x800 ? 2 : scalar.value < 0x10000 ? 3 : 4
        guard width <= maxBytes - bytes else { throw TranscriptValidationError.limitExceeded }
        bytes += width
    }
    // Character iteration may expand a scalar-bounded attributed slice to the whole
    // grapheme. Copy the checked scalars instead, without crossing its run boundary.
    var text = String()
    text.reserveCapacity(bytes)
    for scalar in slice.unicodeScalars {
        try Task.checkCancellation()
        text.unicodeScalars.append(scalar)
    }
    return text
}

private func speechTimeRange(_ range: CMTimeRange?) -> CMTimeRange? {
    range.flatMap {
        $0.isValid && $0.start.isNumeric && $0.duration.isNumeric
            && $0.start.epoch == 0 && $0.duration.epoch == 0 ? $0 : nil
    }
}

func speechAudioEnd(frames: Int64, sampleRate: Double) -> CMTime? {
    // Non-integral or unrepresentable sample rates cannot establish an exact EOF.
    guard frames > 0, sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max),
        sampleRate.rounded(.towardZero) == sampleRate
    else { return nil }
    return CMTime(value: frames, timescale: Int32(sampleRate))
}

extension TranscriptAccumulator {
    mutating func consumeSpeechResult(text: AttributedString, isFinal: Bool, audioEnd: CMTime? = nil) throws {
        try consume(.result(isFinal: isFinal))
        guard isFinal else { return }
        for run in text.runs {
            try Task.checkCancellation()
            try checkNextRunCapacity()
            let slice = text[run.range]
            let text = try checkedSpeechText(slice, maxBytes: remainingTextBytes)
            let range = speechTimeRange(run.audioTimeRange)
            try consumeSpeechRun(text, range: range, audioEnd: audioEnd)
        }
    }
}

extension TranscriptValidationState {
    mutating func streamSpeechResult(
        text: AttributedString, isFinal: Bool, audioEnd: CMTime? = nil,
        sink: @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        try consume(.result(isFinal: isFinal))
        guard isFinal else { return }
        for run in text.runs {
            try Task.checkCancellation()
            try checkNextRunCapacity()
            let owned = try checkedSpeechText(text[run.range], maxBytes: nextRunTextBytes)
            let range = speechTimeRange(run.audioTimeRange)
            if let validated = try consumeSpeechRun(owned, range: range, audioEnd: audioEnd) {
                try await sink(validated)
                try Task.checkCancellation()
            }
        }
    }
}

/// A cancellation handler cannot await. This holds at most one cancellation task and joins it.
private final class SpeechCancellation: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var closed = false
        var firstFailure: (any Error)?
    }

    private let state = Mutex(State())
    private let session: any SpeechFileSession

    init(session: any SpeechFileSession) { self.session = session }

    func record(_ error: any Error) {
        state.withLock { state in
            if state.firstFailure == nil { state.firstFailure = error }
        }
    }

    var firstFailure: (any Error)? { state.withLock { $0.firstFailure } }

    func request() {
        state.withLock { state in
            if !state.closed && state.task == nil {
                state.task = Task { await session.cancel() }
            }
        }
    }

    var requested: Bool { state.withLock { $0.task != nil } }

    func closeAndWait() async {
        // After the structured children have ended, prevent a racing cancellation handler
        // from starting a new unjoined task.
        let pending = state.withLock { state in
            state.closed = true
            return state.task
        }
        await pending?.value
    }
}

enum SpeechSessionRunner {
    private enum Part<Value: Sendable>: Sendable {
        case finished
        case output(Value)
    }

    static func run(
        _ session: any SpeechFileSession, limits: TranscriptValidationLimits
    ) async throws -> [TimedTranscriptRun] {
        _ = try TranscriptAccumulator(limits: limits)
        return try await runSession(session) { try await session.collect(limits: limits) }
    }

    static func stream(
        _ session: any SpeechFileSession, limits: TranscriptValidationLimits, maxRunBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        _ = try TranscriptValidationState(limits: limits, maxRunBytes: maxRunBytes)
        try await runSession(session) {
            try await session.stream(limits: limits, maxRunBytes: maxRunBytes, sink: sink)
        }
    }

    static func streamCoarse(
        _ session: any SpeechFileSession, limits: TranscriptValidationLimits, maxGroupBytes: Int,
        sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws {
        guard maxGroupBytes > 0 else { throw TranscriptValidationError.invalidLimits }
        let groups = SpeechCoarseGroups(maxBytes: maxGroupBytes, sink: sink)
        // Bound each copied attributed run before it reaches the coalescer.
        try await stream(session, limits: limits, maxRunBytes: maxGroupBytes) { run in
            try await groups.accept(run)
        }
        try await groups.finish()
    }

    private static func runSession<Value: Sendable>(
        _ session: any SpeechFileSession, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let cancellation = SpeechCancellation(session: session)
        return try await withTaskCancellationHandler {
            let result: Result<Value, any Error>
            do {
                let output = try await withThrowingTaskGroup(of: Part<Value>.self) { group in
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            do {
                                try await session.start()
                            } catch {
                                // Start may have begun work even if it throws.
                                cancellation.record(error)
                                await session.cancel()
                                throw error
                            }
                            // A cancel concurrent with start may have happened before start took
                            // effect. Cancel again after start has returned before leaving.
                            if cancellation.requested || Task.isCancelled {
                                await session.cancel()
                                throw CancellationError()
                            }
                            try await session.finish()
                            return .finished
                        } catch {
                            cancellation.record(error)
                            cancellation.request()
                            throw error
                        }
                    }
                    group.addTask {
                        do {
                            return .output(try await operation())
                        } catch {
                            cancellation.record(error)
                            cancellation.request()
                            throw error
                        }
                    }
                    var output: Value?
                    var finished = false
                    for try await part in group {
                        switch part {
                        case .finished: finished = true
                        case .output(let value): output = value
                        }
                    }
                    guard finished, let output else { throw TranscriptValidationError.invalidSequence }
                    return output
                }
                result = .success(output)
            } catch {
                cancellation.request()
                result = .failure(cancellation.firstFailure ?? error)
            }
            if Task.isCancelled { cancellation.request() }
            await cancellation.closeAndWait()
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            cancellation.request()
        }
    }
}
