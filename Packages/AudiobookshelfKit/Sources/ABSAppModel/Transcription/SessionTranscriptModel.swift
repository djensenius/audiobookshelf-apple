import ABSCore
import ABSData
import ABSDownloads
import ABSPlayback
import Foundation
import Observation
import Synchronization

/// First request wins; the mutex protects metadata only, never stream or Task operations.
private final class TranscriptCancellationMailbox: Sendable {
    enum Request: Sendable { case cancel, finish }
    let events = AsyncStream<Request>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let firstRequest = Mutex<Request?>(nil)

    func checkCancellation() throws {
        let cancelled = firstRequest.withLock { request in
            if case .cancel? = request { return true }
            return false
        }
        if cancelled { throw CancellationError() }
        try Task.checkCancellation()
    }

    func request(_ request: Request) {
        let accepted = firstRequest.withLock { first in
            guard first == nil else { return false }
            first = request
            return true
        }
        guard accepted else { return }
        events.continuation.yield(request)
        events.continuation.finish()
    }
}

/// All joins touching the engine or its arbitrary cancellation handlers stay off MainActor.
private final class TranscriptOwnedAttempt: Sendable {
    typealias Outcome = Result<SessionTranscriptModel.Completed, any Error>
    let mailbox: TranscriptCancellationMailbox
    let completion: AsyncStream<Outcome>
    let worker: Task<Outcome, Never>
    let listener: Task<Void, Never>
    let drain: Task<Void, Never>

    init(
        testingDidCancel: (@Sendable () -> Void)? = nil,
        operation:
            @escaping @Sendable (
                @escaping @Sendable () throws -> Void
            ) async throws -> SessionTranscriptModel.Completed
    ) {
        let mailbox = TranscriptCancellationMailbox()
        self.mailbox = mailbox
        let completed = AsyncStream<Outcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
        completion = completed.stream
        let worker = Task.detached { () -> Outcome in
            do {
                return .success(try await operation({ try mailbox.checkCancellation() }))
            } catch {
                return .failure(error)
            }
        }
        self.worker = worker
        let listener = Task.detached {
            for await request in mailbox.events.stream {
                if case .cancel = request {
                    worker.cancel()
                    // Test-only ACK after arbitrary handlers return; off-main and outside locks.
                    testingDidCancel?()
                }
            }
        }
        self.listener = listener
        drain = Task.detached {
            let outcome = await worker.value
            // A finish request is safe only after the worker returned; never overwrite cancel.
            mailbox.request(.finish)
            await listener.value
            completed.continuation.yield(outcome)
            completed.continuation.finish()
        }
    }
}

/// Owns locale installation off-main. Cancellation is delivered by a detached listener so an
/// Apple Progress cancellation handler can never block the UI actor.
private final class SpeechAssetInstallAttempt: Sendable {
    typealias Outcome = Result<SpeechAssetStatus, any Error>

    private let mailbox = TranscriptCancellationMailbox()
    private let worker: Task<Outcome, Never>
    private let listener: Task<Void, Never>
    private let drain: Task<Outcome, Never>

    init(operation: @escaping @Sendable () async throws -> SpeechAssetStatus) {
        let worker = Task.detached { () -> Outcome in
            do {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        self.worker = worker
        let mailbox = self.mailbox
        let listener = Task.detached {
            for await request in mailbox.events.stream {
                if case .cancel = request { worker.cancel() }
            }
        }
        self.listener = listener
        drain = Task.detached {
            let outcome = await worker.value
            mailbox.request(.finish)
            await listener.value
            return outcome
        }
    }

    func cancel() { mailbox.request(.cancel) }

    func outcome() async -> Outcome { await drain.value }
}

/// Observable progress for the current foreground transcription attempt. The fraction measures
/// finalized audio-timeline coverage, not processing time or an ETA; it may pause while Speech
/// produces no finalized segment.
public struct SessionTranscriptProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case checkingSession
        case preparingAudio
        case linkingAudio
        case transcribing
        case finalizing
        case cancelling
    }

    public let phase: Phase
    public let currentTrack: Int?
    public let trackCount: Int
    public let fractionCompleted: Double?

    init(phase: Phase, currentTrack: Int? = nil, trackCount: Int = 0, fractionCompleted: Double? = nil) {
        self.phase = phase
        self.currentTrack = currentTrack
        self.trackCount = trackCount
        self.fractionCompleted = fractionCompleted.map { min(max($0, 0), 1) }
    }
}

/// Why an explicit Generate request was rejected before starting work.
public enum SessionTranscriptStartIssue: Sendable, Equatable {
    case unavailable
    case alreadyRunning
    case installingSpeechAssets
    case noActiveSession
    case differentAccount
    case playbackNotReady
    case sessionNotReady
}

public enum SessionTranscriptLimitReason: Sendable, Equatable {
    case downloadedBookBytes
    case singleAudioFileBytes
    case singleAudioFileDuration
    case trackCount
    case transcriptOutput
    case downloadCapacity
    case downloadMetadata
}

public struct SessionTranscriptNotice: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case cancelled, failed, limitationReached, playbackChanged, sourceChanged, downloadRequired, snapshotBusy,
            snapshotUnavailable
    }

    public let key: MediaKey
    public let title: String?
    public let kind: Kind

    init(key: MediaKey, title: String?, kind: Kind) {
        self.key = key
        self.title = title
        self.kind = kind
    }
}

enum SessionTranscriptExecutionError: Error, Sendable {
    case playbackChanged
    case sourceChanged
    case downloadRequired
    case snapshotUnavailable
    case unexpectedCancellation
}

/// One app-owned attempt and one account- and source-fenced session-memory transcript slot.
/// The attempt outlives the transcript sheet, but not the authenticated session or app process.
@MainActor @Observable
public final class SessionTranscriptModel: SessionParticipant {
    /// Opaque, immutable capture of one completed session-memory transcript slot.
    /// Only ``SessionTranscriptModel/captureCurrentSlot()`` issues this value; callers cannot mint
    /// one. It holds only a weak reference to `LocalAudioSetBinding` so it never extends input
    /// ownership lifetime. Every use must revalidate via ``SessionTranscriptModel/isCurrent(_:)``.
    @MainActor
    public struct CurrentSlotCapture {
        public let account: SessionIdentity
        public let key: MediaKey
        public let audioItemTitle: String
        public let audioLibraryID: String?
        public let audioSourceIDs: [String]
        public let generation: UInt64

        fileprivate let owner: ObjectIdentifier
        fileprivate let session: Session
        fileprivate let binding: Binding
        fileprivate weak var audioSet: LocalAudioSetBinding?
    }

    public struct ParagraphID: Hashable, Sendable {
        public let generation: UInt64
        public let cueIndex: Int

        public init(generation: UInt64, cueIndex: Int) {
            self.generation = generation
            self.cueIndex = cueIndex
        }
    }

    public enum ScrollPhase: Sendable, Equatable { case idle, tracking, interacting, decelerating, animating }
    public private(set) var generation: UInt64 = 0
    public private(set) var isBusy = false
    public private(set) var generationProgress: SessionTranscriptProgress?
    public private(set) var notice: SessionTranscriptNotice?
    private(set) var failed = false
    private(set) var limitationReached = false
    private(set) var unavailable: SpeechAssetStatus?
    private var unavailableLocaleIdentifier: String?
    public private(set) var supportedSpeechLocales: [Locale] = []
    public private(set) var didLoadSupportedSpeechLocales = false
    private var speechAssetStatuses: [String: SpeechAssetStatus] = [:]
    private(set) var speechAssetStatus: SpeechAssetStatus?
    public private(set) var isInstallingSpeechAssets = false
    private(set) var speechAssetInstallFailed = false
    public private(set) var installingSpeechLocale: Locale?
    public private(set) var speechAssetInstallFailureLocales: Set<String> = []
    public var isAvailable: Bool { engine != nil || production?.isSupported == true }

    @ObservationIgnored private var speechAssetStatusRequestIDs: [String: UUID] = [:]
    public private(set) var speechAssetStatusLoadingLocales: Set<String> = []
    @ObservationIgnored private var speechAssetInstallAttempt: SpeechAssetInstallAttempt?

    typealias Engine = @Sendable (PlaybackTimeline) async throws -> SessionTranscriptBuffer

    struct Session: Equatable, Sendable {
        let identity: SessionIdentity
        let id: UInt64
        let activation = UUID()
    }

    @MainActor final class Binding {
        let control: (any PlayerPlaybackControlling)?
        let bindingGeneration: Int
        let startGeneration: Int
        let key: MediaKey
        let timeline: PlaybackTimeline
        let sourceAudioSet: LocalAudioSetBinding?

        init(
            control: (any PlayerPlaybackControlling)?, bindingGeneration: Int, startGeneration: Int,
            key: MediaKey, timeline: PlaybackTimeline, sourceAudioSet: LocalAudioSetBinding? = nil
        ) {
            self.control = control
            self.bindingGeneration = bindingGeneration
            self.startGeneration = startGeneration
            self.key = key
            self.timeline = timeline
            self.sourceAudioSet = sourceAudioSet
        }
    }

    struct Completed: Sendable {
        let transcript: TimedTranscript
        let binding: Binding
        let input: TranscriptionInputOwner?
        let admission: SessionTranscriptGeneration.Admission?
    }

    private struct Slot {
        let session: Session
        let binding: Binding
        let generation: UInt64
        let transcript: TimedTranscript
        let paragraphIDs: [ParagraphID]
        let input: TranscriptionInputOwner?
        let admission: SessionTranscriptGeneration.Admission?
    }

    let playback: CurrentPlayback
    private let engine: Engine?
    let production: SessionTranscriptGeneration?
    var session: Session?
    private var slot: Slot?
    private var linkingSlotGeneration: UInt64?
    private var attemptKey: MediaKey?
    private var attemptSession: Session?
    var attemptTitle: String?
    private var startIssueValue: SessionTranscriptStartIssue?
    private var startIssueKey: MediaKey?
    private var failedKey: MediaKey?
    private var limitationKey: MediaKey?
    private var limitationReasonValue: SessionTranscriptLimitReason?
    private var lastSought: ParagraphID?
    @ObservationIgnored private var testingDidCancelAttempt: (@Sendable () -> Void)?
    @ObservationIgnored private var attempt: TranscriptOwnedAttempt?
    @ObservationIgnored private var join: Task<Void, Never>?
    @ObservationIgnored var playbackObserver: Task<Void, Never>?

    /// Engine-free for previews, fixtures and hosts without account/download services.
    public init(playback: CurrentPlayback) {
        self.playback = playback
        engine = nil
        production = nil
    }

    init(playback: CurrentPlayback, engine: @escaping Engine) {
        self.playback = playback
        self.engine = engine
        production = nil
    }

    /// Trusted composition only: callers cannot inject generated text or source authority.
    public init(
        playback: CurrentPlayback, accounts: AccountManager, lifecycle: SessionLifecycle,
        downloads: DownloadManager
    ) {
        self.playback = playback
        engine = nil
        production = SessionTranscriptGeneration(accounts: accounts, lifecycle: lifecycle, downloads: downloads)
    }

    init(
        playback: CurrentPlayback, production: SessionTranscriptGeneration,
        testingDidCancelAttempt: (@Sendable () -> Void)? = nil
    ) {
        self.playback = playback
        engine = nil
        self.production = production
        self.testingDidCancelAttempt = testingDidCancelAttempt
    }

    private var attemptBelongsToCurrentSession: Bool {
        guard let session else { return false }
        return session == attemptSession
    }

    public var activeKey: MediaKey? { isBusy && attemptBelongsToCurrentSession ? attemptKey : nil }
    public var activeTitle: String? { isBusy && attemptBelongsToCurrentSession ? attemptTitle : nil }

    public func startIssue(for key: MediaKey) -> SessionTranscriptStartIssue? {
        startIssueKey == key ? startIssueValue : nil
    }

    public func failed(for key: MediaKey) -> Bool { failed && failedKey == key }
    public func limitationReached(for key: MediaKey) -> Bool { limitationReached && limitationKey == key }
    public func limitationReason(for key: MediaKey) -> SessionTranscriptLimitReason? {
        limitationKey == key ? limitationReasonValue : nil
    }
    public func notice(for key: MediaKey) -> SessionTranscriptNotice? { notice?.key == key ? notice : nil }

    public func clearStartIssue() {
        startIssueValue = nil
        startIssueKey = nil
    }

    public func clearNotice() { notice = nil }

    public func sessionDidStart(_ context: SessionContext) async {
        notice = nil
        cancel()
        clearTerminalState()
        session = Session(identity: context.identity, id: context.sessionID)
    }

    public func sessionWillEnd(_ reason: SessionEndReason) async {
        // Hide and invalidate before any suspension; never invoke arbitrary cancel handlers here.
        session = nil
        notice = nil
        cancel()
        clearTerminalState()
    }

    public func handle(scenePhase: SessionScenePhase) {
        // The app-owned attempt remains live when a view or scene leaves the foreground. iOS may
        // suspend or terminate the process; this is best-effort, not durable/background execution.
        // Session retirement still cancels and joins the attempt through sessionWillEnd().
        _ = scenePhase
    }

    public func cancel() { cancel(clearCompletedTranscript: true) }

    private func cancel(clearCompletedTranscript: Bool) {
        generation &+= 1
        if clearCompletedTranscript { slot = nil }
        lastSought = nil
        startIssueValue = nil
        startIssueKey = nil
        unavailable = nil
        unavailableLocaleIdentifier = nil
        if isBusy {
            generationProgress = SessionTranscriptProgress(phase: .cancelling)
        } else {
            generationProgress = nil
        }
        playbackObserver?.cancel()
        playbackObserver = nil
        // Never touch engine Task status locks on MainActor, including via await registration.
        attempt?.mailbox.request(.cancel)
    }

    private func clearTerminalState() {
        failed = false
        failedKey = nil
        limitationReached = false
        limitationKey = nil
        limitationReasonValue = nil
    }

    private static func limitReason(for error: any Error) -> SessionTranscriptLimitReason? {
        if let error = error as? AudioSnapshotError {
            switch error {
            case .trackLimitExceeded: .trackCount
            case .logicalBytesLimitExceeded: .downloadedBookBytes
            case .capacityUnavailable: .downloadCapacity
            default: nil
            }
        } else if let error = error as? SpeechFileError {
            switch error {
            case .fileSizeLimitExceeded, .inputLimitExceeded: .singleAudioFileBytes
            case .durationLimitExceeded: .singleAudioFileDuration
            default: nil
            }
        } else if (error as? SpeechCoarseGroupError) == .groupLimitExceeded {
            .transcriptOutput
        } else if (error as? TranscriptValidationError) == .limitExceeded {
            .transcriptOutput
        } else if let error = error as? LocalItemStore.StoreError {
            error == .audioCaptureTrackLimitExceeded
                ? .trackCount
                : error == .audioCaptureLimitExceeded ? .downloadMetadata : nil
        } else {
            nil
        }
    }

    /// The user-facing Cancel action records a scoped result before requesting joined cancellation.
    public func cancelByUser() {
        guard generationProgress?.phase != .cancelling else { return }
        if let attemptKey, isBusy {
            notice = SessionTranscriptNotice(key: attemptKey, title: attemptTitle, kind: .cancelled)
        }
        cancel(clearCompletedTranscript: false)
    }

    @discardableResult public func generate(
        for key: MediaKey, locale: Locale = .current, itemTitle: String? = nil
    ) -> Bool {
        clearStartIssue()
        func reject(_ issue: SessionTranscriptStartIssue) -> Bool {
            startIssueValue = issue
            startIssueKey = key
            return false
        }
        guard isAvailable else { return reject(.unavailable) }
        guard !isBusy else { return reject(.alreadyRunning) }
        guard !isInstallingSpeechAssets(for: locale) else { return reject(.installingSpeechAssets) }
        guard let session else { return reject(.noActiveSession) }
        guard session.identity.connectionID == key.serverConnectionID else { return reject(.differentAccount) }
        // Only the injected engine fixture needs a player timeline. Production always transcribes
        // the selected downloaded source independently; generation never changes the player.
        let originalPlayback = engine == nil ? nil : capture(key: key)
        guard engine == nil || originalPlayback != nil else { return reject(.playbackNotReady) }
        // Capture the ORIGINAL proof synchronously when the requested book is already loaded.
        let admission = production?.capture(identity: session.identity, sessionID: session.id, locale: locale)
        guard production == nil || admission != nil else { return reject(.sessionNotReady) }
        // A revoked or untrusted previous source cannot be linked or displayed. Drop that owner
        // before the next capture so its revoked candidate can be reaped; keep every valid slot.
        if let existing = slot, validTranscriptSlot(key: existing.binding.key) == nil { slot = nil }
        cancel(clearCompletedTranscript: false)
        clearStartIssue()
        notice = nil
        if failedKey == key { failed = false; failedKey = nil }
        if limitationKey == key {
            limitationReached = false
            limitationKey = nil
            limitationReasonValue = nil
        }
        let token = generation
        let candidateTitle = itemTitle ?? (playback.mediaKey == key ? playback.loadedAudioSet?.item.title : nil)
        let activeTitle = candidateTitle.flatMap { title in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        isBusy = true
        generationProgress = SessionTranscriptProgress(phase: .checkingSession)
        attemptKey = key
        attemptSession = session
        attemptTitle = activeTitle
        let timeline = originalPlayback?.timeline
        let engine = engine
        let production = production
        let reportProgress: @Sendable (SessionTranscriptProgress) async -> Void = { [weak self] value in
            await self?.recordProgress(value, generation: token)
        }
        let attempt = TranscriptOwnedAttempt(testingDidCancel: testingDidCancelAttempt) {
            [weak self] checkCancellation in
            if let engine {
                guard let originalPlayback, let timeline else { throw CancellationError() }
                var buffer = try await engine(timeline)
                await reportProgress(SessionTranscriptProgress(phase: .finalizing))
                let index = try buffer.finish(timeline: timeline)
                return Completed(transcript: index, binding: originalPlayback, input: nil, admission: nil)
            }
            guard let production, let admission, let self else { throw CancellationError() }
            let prepared = try await self.prepare(
                production: production, admission: admission, session: session, token: token, key: key,
                original: originalPlayback, checkCancellation: checkCancellation, reportProgress: reportProgress)
            do {
                try checkCancellation()
                try admission.checkPermission()
                let index: TimedTranscript
                do {
                    index = try await prepared.adapter.transcribe(
                        prepared.input, checkPlayback: prepared.checkPlayback)
                } catch {
                    let sessionCurrent = await MainActor.run {
                        self.generation == token && self.session == session && production.isCurrent(admission)
                    }
                    if sessionCurrent {
                        do {
                            try prepared.input.checkRetainedInput()
                        } catch let snapshotError as AudioSnapshotError {
                            switch snapshotError {
                            case .sourceChanged:
                                throw SessionTranscriptExecutionError.sourceChanged
                            case .cacheUnavailable:
                                throw SessionTranscriptExecutionError.snapshotUnavailable
                            default:
                                break
                            }
                        }
                        if error is CancellationError {
                            // A current attempt with a live source was cancelled internally rather
                            // than by the user or a source/session fence; don't leave a silent idle state.
                            throw SessionTranscriptExecutionError.unexpectedCancellation
                        }
                    }
                    throw error
                }
                return Completed(
                    transcript: index, binding: prepared.binding, input: prepared.input, admission: admission)
            } catch {
                // Safe no-op if the real usage scope already consumed and joined the hold.
                await prepared.input.abandonBeforeStart()
                throw error
            }
        }
        self.attempt = attempt
        let completion = attempt.completion
        join = Task { [weak self] in
            var events = completion.makeAsyncIterator()
            guard let outcome = await events.next(), let self else { return }
            if self.generation == token, self.session == session,
                admission.map({ production?.isCurrent($0) == true }) ?? true
            {
                switch outcome {
                case .success(let result):
                    if self.matches(result.binding, input: result.input) {
                        let paragraphIDs = result.transcript.cues.indices.map {
                            ParagraphID(generation: token, cueIndex: $0)
                        }
                        self.slot = Slot(
                            session: session, binding: result.binding, generation: token,
                            transcript: result.transcript, paragraphIDs: paragraphIDs,
                            input: result.input, admission: result.admission)
                    } else {
                        self.recordPlaybackChanged(key: key, title: activeTitle, generation: token)
                    }
                case .failure(let error):
                    if let attemptError = error as? SessionTranscriptExecutionError,
                        case .playbackChanged = attemptError
                    {
                        self.recordPlaybackChanged(key: key, title: activeTitle, generation: token)
                    } else if let attemptError = error as? SessionTranscriptExecutionError,
                        case .sourceChanged = attemptError
                    {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .sourceChanged)
                    } else if let attemptError = error as? SessionTranscriptExecutionError,
                        case .downloadRequired = attemptError
                    {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .downloadRequired)
                    } else if let attemptError = error as? SessionTranscriptExecutionError,
                        case .snapshotUnavailable = attemptError
                    {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .snapshotUnavailable)
                    } else if let error = error as? SpeechFileError, case .unavailable(let status) = error {
                        self.unavailable = status
                        self.unavailableLocaleIdentifier = admission.map { Self.localeKey($0.locale) }
                        if let admission {
                            let localeIdentifier = Self.localeKey(admission.locale)
                            self.speechAssetStatuses[localeIdentifier] = status
                            self.speechAssetStatus = status
                        }
                    } else if let error = error as? AudioSnapshotError, error == .sourceChanged {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .sourceChanged)
                    } else if let error = error as? AudioSnapshotError, error == .cacheUnavailable {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .snapshotUnavailable)
                    } else if let error = error as? AudioSnapshotError, error == .busy {
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .snapshotBusy)
                    } else if let limit = Self.limitReason(for: error) {
                        self.limitationReached = true
                        self.limitationKey = key
                        self.limitationReasonValue = limit
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .limitationReached)
                    } else if !(error is CancellationError) {
                        self.failed = true
                        self.failedKey = key
                        self.notice = SessionTranscriptNotice(key: key, title: activeTitle, kind: .failed)
                    }
                }
            }
            self.playbackObserver?.cancel()
            self.playbackObserver = nil
            self.attempt = nil
            self.join = nil
            self.isBusy = false
            self.generationProgress = nil
            self.attemptKey = nil
            self.attemptSession = nil
            self.attemptTitle = nil
        }
        return true
    }

    public func loadSupportedSpeechLocales() async {
        guard !didLoadSupportedSpeechLocales || supportedSpeechLocales.isEmpty else { return }
        guard let production, production.isSupported else {
            didLoadSupportedSpeechLocales = true
            return
        }
        supportedSpeechLocales = await production.supportedLocales
        didLoadSupportedSpeechLocales = true
    }

    public func assetStatus(for locale: Locale) -> SpeechAssetStatus? {
        let identifier = Self.localeKey(locale)
        if unavailableLocaleIdentifier == identifier, let unavailable { return unavailable }
        return speechAssetStatuses[identifier]
    }

    public func assetInstallFailed(for locale: Locale) -> Bool {
        speechAssetInstallFailureLocales.contains(Self.localeKey(locale))
    }

    public func isInstallingSpeechAssets(for locale: Locale) -> Bool {
        isInstallingSpeechAssets && installingSpeechLocale.map { Self.localeKey($0) == Self.localeKey(locale) } == true
    }

    public func refreshSpeechAssetStatus(for locale: Locale) async {
        guard let production, production.isSupported, !isInstallingSpeechAssets(for: locale) else { return }
        let localeIdentifier = Self.localeKey(locale)
        let requestID = UUID()
        speechAssetStatusRequestIDs[localeIdentifier] = requestID
        speechAssetStatusLoadingLocales.insert(localeIdentifier)
        defer {
            if speechAssetStatusRequestIDs[localeIdentifier] == requestID {
                speechAssetStatusRequestIDs[localeIdentifier] = nil
                speechAssetStatusLoadingLocales.remove(localeIdentifier)
            }
        }
        speechAssetStatuses[localeIdentifier] = nil
        speechAssetInstallFailureLocales.remove(localeIdentifier)
        if unavailableLocaleIdentifier == localeIdentifier {
            unavailable = nil
            unavailableLocaleIdentifier = nil
        }
        let status = await production.assetStatus(for: locale)
        guard speechAssetStatusRequestIDs[localeIdentifier] == requestID else { return }
        recordAssetStatus(status, for: locale, failed: false)
    }

    public func isRefreshingSpeechAssetStatus(for locale: Locale) -> Bool {
        speechAssetStatusLoadingLocales.contains(Self.localeKey(locale))
    }

    /// An explicit user action is required before Apple-managed locale assets are downloaded.
    public func installSpeechAssets(for locale: Locale) async {
        guard let production, production.isSupported, !isBusy, !isInstallingSpeechAssets else { return }
        let localeIdentifier = Self.localeKey(locale)
        isInstallingSpeechAssets = true
        installingSpeechLocale = locale
        speechAssetStatusRequestIDs[localeIdentifier] = nil
        speechAssetStatusLoadingLocales.remove(localeIdentifier)
        speechAssetStatuses[localeIdentifier] = .downloading
        speechAssetInstallFailureLocales.remove(localeIdentifier)
        if unavailableLocaleIdentifier == localeIdentifier {
            unavailable = nil
            unavailableLocaleIdentifier = nil
        }
        speechAssetInstallFailed = false
        speechAssetStatus = .downloading
        let attempt = SpeechAssetInstallAttempt { try await production.installAssets(for: locale) }
        speechAssetInstallAttempt = attempt
        defer {
            speechAssetInstallAttempt = nil
            isInstallingSpeechAssets = false
            installingSpeechLocale = nil
        }
        switch await attempt.outcome() {
        case .success(let status):
            recordAssetStatus(status, for: locale, failed: status != .installed && status != .downloading)
        case .failure(let error):
            if let error = error as? SpeechFileError, case .unavailable(let status) = error {
                recordAssetStatus(status, for: locale, failed: status != .downloading)
            } else if error is CancellationError {
                let status = await production.assetStatus(for: locale)
                recordAssetStatus(status, for: locale, failed: false)
            } else {
                let status = await production.assetStatus(for: locale)
                recordAssetStatus(status, for: locale, failed: status != .installed && status != .downloading)
            }
        }
    }

    private func recordAssetStatus(_ status: SpeechAssetStatus, for locale: Locale, failed: Bool) {
        let localeIdentifier = Self.localeKey(locale)
        speechAssetStatuses[localeIdentifier] = status
        speechAssetInstallFailed = failed
        if failed {
            speechAssetInstallFailureLocales.insert(localeIdentifier)
        } else {
            speechAssetInstallFailureLocales.remove(localeIdentifier)
        }
        speechAssetStatus = status
    }

    private static func localeKey(_ locale: Locale) -> String {
        locale.identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    public func cancelSpeechAssetInstall() {
        speechAssetInstallAttempt?.cancel()
    }

    public func dismiss(for key: MediaKey) {
        // The transcript sheet is not the owner of generation: the process-level AppEnvironment
        // keeps the attempt running while the listener browses other screens. Explicit Cancel and
        // session retirement still cancel. Closing a stale completed presentation only clears it.
        guard !isBusy, slot?.binding.key == key, validTranscriptSlot(key: key) == nil else { return }
        cancel()
    }

    private func recordProgress(_ value: SessionTranscriptProgress, generation token: UInt64) {
        guard generation == token, isBusy else { return }
        generationProgress = value
    }

    func startPlaybackObserver(
        binding: Binding, input: TranscriptionInputOwner?, key: MediaKey, title: String?, generation token: UInt64
    ) {
        playbackObserver?.cancel()
        playbackObserver = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.generation == token, self.isBusy {
                let change = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                // CurrentPlayback's forwarding getters observe bindingEpoch as well as the bound
                // coordinator's observable fields, so rebinds and playback replacement wake us.
                // startGeneration and currentAudioSet are intentionally not observable. The
                // coordinator also updates phase/mediaKey on ordinary start/stop paths; Speech's
                // playback checks and the final authority fence backstop this observer if an
                // otherwise valid future mutation doesn't emit an observation here.
                withObservationTracking {
                    _ = self.matches(binding, input: input)
                } onChange: {
                    change.continuation.yield(())
                    change.continuation.finish()
                }
                guard self.generation == token, self.isBusy else { return }
                guard self.matches(binding, input: input) else {
                    self.recordPlaybackChanged(key: key, title: title, generation: token)
                    return
                }
                await withTaskCancellationHandler {
                    for await _ in change.stream { break }
                } onCancel: {
                    change.continuation.finish()
                }
            }
        }
    }

    func recordPlaybackChanged(key: MediaKey, title: String?, generation token: UInt64) {
        guard generation == token, isBusy else { return }
        generation &+= 1  // Fence queued progress and any late completion before notifying the view.
        generationProgress = SessionTranscriptProgress(phase: .cancelling)
        notice = SessionTranscriptNotice(key: key, title: title, kind: .playbackChanged)
        playbackObserver?.cancel()
        playbackObserver = nil
        // Cancellation is requested through the same nonblocking mailbox as user cancellation.
        attempt?.mailbox.request(.cancel)
    }

    func waitForAttempt() async { await join?.value }

    /// Opening another book never retires the completed slot. These are gated reads, not authority
    /// to reuse historical text with a newly bound player or a different arrangement.
    public func transcript(for key: MediaKey) -> TimedTranscript? {
        validTranscriptSlot(key: key)?.transcript
    }

    /// Captures the currently valid completed session-memory slot backed by a real issued
    /// `LocalAudioSetBinding`. Fails closed when no valid slot or genuine audio-source identity exists.
    public func captureCurrentSlot() -> CurrentSlotCapture? {
        guard let slot, validPlaybackSlot(key: slot.binding.key) != nil, let input = slot.input,
            let admission = slot.admission, production?.isCurrent(admission) == true,
            playback.loadedAudioSet === input.binding
        else { return nil }
        let audioSet = input.binding
        var seenInos = Set<[UInt8]>()
        var seenSourceIndices = Set<Int>()
        for entry in audioSet.entries {
            guard entry.track.startOffset.isFinite, entry.track.startOffset >= 0,
                seenSourceIndices.insert(entry.sourceIndex).inserted,
                let ino = entry.file.serverIno, !ino.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                seenInos.insert(Array(ino.utf8)).inserted
            else { return nil }
        }
        guard !audioSet.entries.isEmpty else { return nil }
        let ordered = audioSet.entries.sorted {
            $0.track.startOffset != $1.track.startOffset
                ? $0.track.startOffset < $1.track.startOffset : $0.sourceIndex < $1.sourceIndex
        }
        let sourceIDs = ordered.compactMap(\.file.serverIno)
        guard sourceIDs.count == ordered.count else { return nil }
        return CurrentSlotCapture(
            account: slot.session.identity, key: slot.binding.key, audioItemTitle: audioSet.item.title,
            audioLibraryID: audioSet.item.libraryId, audioSourceIDs: sourceIDs, generation: slot.generation,
            owner: ObjectIdentifier(self), session: slot.session, binding: slot.binding, audioSet: audioSet)
    }

    public func isCurrent(_ capture: CurrentSlotCapture) -> Bool { currentSlot(for: capture) != nil }

    func currentTranscriptAndPlaybackTime(
        for capture: CurrentSlotCapture
    ) -> (transcript: TimedTranscript, currentTime: Double)? {
        guard let slot = currentSlot(for: capture), let control = slot.binding.control else { return nil }
        return (slot.transcript, control.currentTime)
    }

    private func currentSlot(for capture: CurrentSlotCapture) -> Slot? {
        guard ObjectIdentifier(self) == capture.owner, let audioSet = capture.audioSet,
            let slot = validPlaybackSlot(key: capture.key), slot.session == capture.session,
            slot.generation == capture.generation, slot.binding === capture.binding,
            slot.binding.control != nil,
            let input = slot.input, input.binding === audioSet, playback.loadedAudioSet === audioSet,
            let admission = slot.admission, production?.isCurrent(admission) == true
        else { return nil }
        return slot
    }

    public func currentParagraph(for key: MediaKey) -> ParagraphID? {
        guard let slot = validPlaybackSlot(key: key), playback.mediaKey == key,
            let cue = slot.transcript.cue(at: playback.currentTime),
            let index = slot.transcript.cues.firstIndex(where: { $0.start == cue.start })
        else { return nil }
        return slot.paragraphIDs[index]
    }

    public func paragraphIDs(for key: MediaKey) -> [ParagraphID] {
        validTranscriptSlot(key: key)?.paragraphIDs ?? []
    }

    public func paragraphID(at index: Int, for key: MediaKey) -> ParagraphID? {
        guard let slot = validTranscriptSlot(key: key), slot.paragraphIDs.indices.contains(index) else { return nil }
        return slot.paragraphIDs[index]
    }

    public func scrollSettled(
        from old: ScrollPhase, to new: ScrollPhase, top: ParagraphID?, linked: Bool, key: MediaKey
    ) async {
        guard linked, new == .idle, old == .interacting || old == .decelerating,
            let top, lastSought != top
        else { return }
        await seekParagraph(top, for: key)
    }

    /// Explicit paragraph taps always seek, including repeat taps to re-listen.
    /// Audio following, opening, restoring and layout never manufacture a tap.
    public func userRead(_ id: ParagraphID, for key: MediaKey) async {
        await seekParagraph(id, for: key)
    }

    /// Explicit capture-bound cue seek: tightens ``userRead(_:for:)`` to require the exact
    /// original ``CurrentSlotCapture`` (owner, session, binding, generation, loaded audio set,
    /// and production admission). Carries no EPUB or frame authority on its own; callers must
    /// enforce reader-side admission before calling. Never starts playback, retries, or writes
    /// separate progress.
    @discardableResult
    public func userRead(cueIndex: Int, for capture: CurrentSlotCapture) async -> Bool {
        await seekCue(cueIndex, for: capture)
    }

    @discardableResult
    func seekCue(_ cueIndex: Int, for capture: CurrentSlotCapture) async -> Bool {
        guard let slot = currentSlot(for: capture),
            slot.transcript.cues.indices.contains(cueIndex),
            slot.paragraphIDs.indices.contains(cueIndex)
        else { return false }
        let id = slot.paragraphIDs[cueIndex]
        guard id.generation == capture.generation, id.generation == slot.generation else { return false }
        let target = slot.transcript.cues[cueIndex].start
        guard target.isFinite, target >= 0 else { return false }
        // Same MainActor turn as the await; call the CAPTURED control, never the forwarding facade.
        lastSought = id
        guard let control = capture.binding.control else { return false }
        _ = await control.seek(to: target)
        // Nil means superseded. No retry, playback-intent restoration or separate progress write.
        return true
    }

    private func seekParagraph(_ id: ParagraphID, for key: MediaKey) async {
        guard let slot = validPlaybackSlot(key: key), let control = slot.binding.control,
            id.generation == slot.generation, slot.transcript.cues.indices.contains(id.cueIndex)
        else { return }
        let target = slot.transcript.cues[id.cueIndex].start
        // Same MainActor turn as the await; call the CAPTURED control, never the forwarding facade.
        guard matches(slot.binding, input: slot.input),
            slot.admission.map({ production?.isCurrent($0) == true }) ?? true
        else { return }
        lastSought = id
        _ = await control.seek(to: target)
        // Nil means superseded. No retry, playback-intent restoration or separate progress write.
    }

    private func validTranscriptSlot(key: MediaKey) -> Slot? {
        // Text validity is independent of the player's current load/start generation. A retained
        // input stays valid across player changes; only player-linked actions use that extra fence.
        guard let slot, slot.session == session, slot.binding.key == key,
            slot.admission.map({ production?.isCurrent($0) == true }) ?? true
        else { return nil }
        if let input = slot.input {
            guard input.binding.key == key else { return nil }
            if slot.binding.control == nil, slot.binding.sourceAudioSet !== input.binding { return nil }
            do { try input.checkRetainedInput() } catch { return nil }
            return slot
        }
        if slot.binding.control == nil {
            // The user may release the retained audio copy while keeping session-only text.
            return slot.binding.sourceAudioSet == nil ? slot : nil
        }
        // Test-only engine slots have no downloaded owner; retain their exact playback fence.
        return matches(slot.binding) ? slot : nil
    }

    private func validPlaybackSlot(key: MediaKey) -> Slot? {
        guard let slot = validTranscriptSlot(key: key), slot.binding.control != nil,
            matches(slot.binding, input: slot.input)
        else { return nil }
        if let input = slot.input, playback.loadedAudioSet !== input.binding { return nil }
        return slot
    }

    func capture(key: MediaKey) -> Binding? {
        guard playback.phase == .loaded, playback.mediaKey == key,
            let control = playback.current, let timeline = playback.timeline
        else { return nil }
        return Binding(
            control: control, bindingGeneration: playback.bindingGeneration,
            startGeneration: playback.startGeneration, key: key, timeline: timeline)
    }

    func captureDownloadedSource(_ input: TranscriptionInputOwner) -> Binding {
        let audioSet = input.binding
        let tracks = audioSet.entries.map {
            AudioTrack(startOffset: $0.track.startOffset, duration: $0.track.duration)
        }
        let chapters = audioSet.item.media.chapters.map {
            Chapter(id: $0.id, start: $0.start, end: $0.end, title: $0.title)
        }
        return Binding(
            control: nil, bindingGeneration: playback.bindingGeneration, startGeneration: playback.startGeneration,
            key: audioSet.key, timeline: PlaybackTimeline(tracks: tracks, chapters: chapters),
            sourceAudioSet: audioSet)
    }

    public func isPlaybackLinked(for key: MediaKey) -> Bool {
        validPlaybackSlot(key: key) != nil
    }

    public func hasRetainedSource(for key: MediaKey) -> Bool {
        guard let slot = validTranscriptSlot(key: key) else { return false }
        return slot.input != nil
    }

    public func canReleaseRetainedSource(for key: MediaKey) -> Bool {
        guard !isBusy, linkingSlotGeneration == nil,
            let slot = validTranscriptSlot(key: key), let input = slot.input,
            playback.loadedAudioSet !== input.binding
        else { return false }
        return true
    }

    @discardableResult
    public func releaseRetainedSource(for key: MediaKey) -> Bool {
        guard canReleaseRetainedSource(for: key), let slot = validTranscriptSlot(key: key),
            let input = slot.input
        else { return false }
        let detached = Binding(
            control: nil, bindingGeneration: slot.binding.bindingGeneration,
            startGeneration: slot.binding.startGeneration, key: slot.binding.key,
            timeline: slot.binding.timeline)
        let storage = input.cleanupStorage
        self.slot = Slot(
            session: slot.session, binding: detached, generation: slot.generation, transcript: slot.transcript,
            paragraphIDs: slot.paragraphIDs, input: nil, admission: slot.admission)
        // This MainActor task runs after the local owner references leave this call, so cleanup
        // sees the released lease and can remove the private copy without blocking the view update.
        Task { try? await storage.retryCleanup() }
        return true
    }

    public func canLinkTranscriptToCurrentPlayback(for key: MediaKey) -> Bool {
        guard !isBusy, linkingSlotGeneration == nil,
            let slot = validTranscriptSlot(key: key), slot.input != nil,
            playback.phase == .loaded, playback.mediaKey == key
        else { return false }
        return true
    }

    /// After the user explicitly loads this book, adopt the transcript's same
    /// immutable downloaded bytes so read-along and seeking use the source that was transcribed.
    @discardableResult
    public func linkTranscriptToCurrentPlayback(for key: MediaKey) async -> Bool {
        guard !isBusy, linkingSlotGeneration == nil,
            let slot = validTranscriptSlot(key: key), slot.binding.key == key,
            slot.session == session, let input = slot.input, let admission = slot.admission,
            production?.isCurrent(admission) == true, playback.mediaKey == key,
            playback.phase == .loaded, let original = capture(key: key)
        else { return false }
        let generation = slot.generation
        linkingSlotGeneration = generation
        defer {
            if linkingSlotGeneration == generation { linkingSlotGeneration = nil }
        }
        let modelGeneration = self.generation
        let session = slot.session
        let linked = await playback.linkAudioSet(input.binding)
        guard self.generation == modelGeneration, self.session == session,
            self.slot?.generation == generation, self.slot?.input === input,
            production?.isCurrent(admission) == true
        else { return false }
        do {
            try input.checkRetainedInput()
        } catch let snapshotError as AudioSnapshotError {
            if snapshotError == .sourceChanged {
                notice = SessionTranscriptNotice(key: key, title: nil, kind: .sourceChanged)
            } else if snapshotError == .cacheUnavailable {
                notice = SessionTranscriptNotice(key: key, title: nil, kind: .snapshotUnavailable)
            }
            return false
        } catch {
            return false
        }
        guard linked, self.generation == modelGeneration, self.session == session,
            production?.isCurrent(admission) == true, self.slot?.generation == generation,
            self.slot?.input === input, playback.loadedAudioSet === input.binding,
            let final = capture(key: key), matches(final, input: input)
        else { return false }
        self.slot = Slot(
            session: session, binding: final, generation: generation, transcript: slot.transcript,
            paragraphIDs: slot.paragraphIDs, input: input, admission: admission)
        lastSought = nil
        return original.key == key
    }

    func matches(_ binding: Binding, input: TranscriptionInputOwner? = nil) -> Bool {
        if let control = binding.control {
            return playback.current === control && playback.bindingGeneration == binding.bindingGeneration
                && playback.startGeneration == binding.startGeneration && playback.mediaKey == binding.key
                && playback.timeline == binding.timeline && playback.phase == .loaded
                && (input.map { playback.loadedAudioSet === $0.binding } ?? true)
        }
        // Standalone generation is fenced by its immutable issued snapshot, not unrelated playback.
        guard let input, binding.sourceAudioSet === input.binding, input.binding.key == binding.key else {
            return false
        }
        // UI reads and per-group Speech admission stay metadata-only. Full currency scans are
        // reserved for off-main source opens and track boundaries, not frequent render checks.
        do {
            try input.checkRetainedInput()
            return true
        } catch {
            return false
        }
    }
}
