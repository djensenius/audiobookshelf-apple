import ABSCore
import ABSData
import ABSDownloads
import ABSPlayback
import Foundation

/// Module-owned admission and real input/Speech composition. No caller-supplied text in production.
@MainActor
final class SessionTranscriptGeneration {
    struct Admission: Sendable {
        let ready: ReadySession
        let activation: ReaderAccountActivation
        let address: String
        let userID: String
        let locale: Locale

        /// Mutex-only activation check, plus the worker's cancellation flag. No account I/O here.
        func checkPermission() throws {
            try Task.checkCancellation()
            guard activation.isCurrent else { throw CancellationError() }
        }
    }

    private let accounts: AccountManager
    private let lifecycle: SessionLifecycle
    let downloads: DownloadManager
    private let testingBeforeCredentialRead: (@Sendable () async -> Void)?
    private let testingSpeech: SessionSpeechTranscriber.Stream?
    private let speechLocales: @Sendable () async -> [Locale]
    private let speechAssetStatus: @Sendable (Locale) async -> SpeechAssetStatus
    private let installSpeechAssets: @Sendable (Locale) async throws -> SpeechAssetStatus

    var isSupported: Bool {
        #if os(macOS)
            true
        #elseif os(iOS)
            // Attempt eligibility only, never origin/protection/assets or physical enforcement proof.
            // The issuer still performs every runtime check; fixtures cannot expose this path.
            testingSpeech == nil && AudioSourceRoot.isNativeIOSAttemptSupported
        #else
            false
        #endif
    }

    init(accounts: AccountManager, lifecycle: SessionLifecycle, downloads: DownloadManager) {
        self.accounts = accounts
        self.lifecycle = lifecycle
        self.downloads = downloads
        testingSpeech = nil
        testingBeforeCredentialRead = nil
        speechLocales = { await SpeechFileTranscriber.supportedLocales }
        speechAssetStatus = { await SpeechFileTranscriber.assetStatus(for: $0) }
        installSpeechAssets = { try await SpeechFileTranscriber.installAssets(for: $0) }
    }

    /// Test-only Speech boundary; all credential admission, capture, ownership and linking stay real.
    init(
        accounts: AccountManager, lifecycle: SessionLifecycle, downloads: DownloadManager,
        testingBeforeCredentialRead: (@Sendable () async -> Void)? = nil,
        testingSpeech: @escaping SessionSpeechTranscriber.Stream,
        testingSpeechLocales: @escaping @Sendable () async -> [Locale] = { [Locale(identifier: "en-US")] },
        testingSpeechAssetStatus: @escaping @Sendable (Locale) async -> SpeechAssetStatus = { _ in .installed },
        testingInstallSpeechAssets: @escaping @Sendable (Locale) async throws -> SpeechAssetStatus = { _ in .installed }
    ) {
        self.accounts = accounts
        self.lifecycle = lifecycle
        self.downloads = downloads
        self.testingSpeech = testingSpeech
        self.testingBeforeCredentialRead = testingBeforeCredentialRead
        speechLocales = testingSpeechLocales
        speechAssetStatus = testingSpeechAssetStatus
        installSpeechAssets = testingInstallSpeechAssets
    }

    var supportedLocales: [Locale] { get async { await speechLocales() } }

    func assetStatus(for locale: Locale) async -> SpeechAssetStatus {
        await speechAssetStatus(locale)
    }

    func installAssets(for locale: Locale) async throws -> SpeechAssetStatus {
        try await installSpeechAssets(locale)
    }

    func requireInstalledAssets(for admission: Admission) async throws {
        try admission.checkPermission()
        guard isCurrent(admission) else { throw CancellationError() }
        let status = await speechAssetStatus(admission.locale)
        try admission.checkPermission()
        guard isCurrent(admission) else { throw CancellationError() }
        guard status == .installed else { throw SpeechFileError.unavailable(status) }
    }

    func capture(identity: SessionIdentity, sessionID: UInt64, locale: Locale = .current) -> Admission? {
        guard let ready = lifecycle.readerContentReadiness?.session,
            ready.identity.connectionID == identity.connectionID,
            ready.identity.userID.utf8.elementsEqual(identity.userID.utf8), ready.sessionID == sessionID,
            let activation = ready.readerActivation, activation.isCurrent,
            let connection = accounts.activeConnection, connection.id == identity.connectionID,
            connection.userId.utf8.elementsEqual(identity.userID.utf8)
        else { return nil }
        return Admission(
            ready: ready, activation: activation, address: connection.address,
            userID: connection.userId, locale: locale)
    }

    func isCurrent(_ admission: Admission) -> Bool {
        guard admission.activation.isCurrent,
            lifecycle.isReady(identity: admission.ready.identity, sessionID: admission.ready.sessionID),
            let connection = accounts.activeConnection, connection.id == admission.ready.identity.connectionID,
            connection.address.utf8.elementsEqual(admission.address.utf8),
            connection.userId.utf8.elementsEqual(admission.userID.utf8)
        else { return false }
        return true
    }

    func checkCredentials(_ admission: Admission) async throws {
        try admission.checkPermission()
        guard isCurrent(admission) else { throw CancellationError() }
        // Only an existing access token read; never refresh, network or change saved credentials.
        // The tuple (and bearer) are discarded in this expression, not retained by an attempt.
        let beforeRead = testingBeforeCredentialRead
        guard
            try await accounts.downloadAccess(
                for: admission.ready.identity.connectionID,
                read: { client in
                    if let beforeRead { await beforeRead() }
                    return await client.currentAccessToken()
                }) != nil
        else { throw AccountError.notSignedIn }
        try admission.checkPermission()
        guard isCurrent(admission) else { throw CancellationError() }
    }

    func transcriber(
        admission: Admission, checkCancellation: @escaping @Sendable () throws -> Void,
        reportProgress: @escaping @Sendable (SessionTranscriptProgress) async -> Void
    ) -> SessionSpeechTranscriber {
        let limits = SpeechFileLimits(
            maxFileBytes: AudioSnapshotStorage.maximumLogicalBytes, maxFrames: Int64(86_400) * 192_000,
            maxDuration: 86_400, maxResults: 131_072, maxEvents: 262_145,
            maxRuns: 65_536, maxTextBytes: 8 * 1024 * 1024)
        let checkAuthority: @Sendable () throws -> Void = {
            try checkCancellation()
            try admission.checkPermission()
        }
        if let testingSpeech {
            return SessionSpeechTranscriber(
                locale: admission.locale, limits: limits, checkAuthority: checkAuthority,
                reportProgress: reportProgress, testingStream: testingSpeech)
        }
        return SessionSpeechTranscriber(
            locale: admission.locale, limits: limits, checkAuthority: checkAuthority,
            reportProgress: reportProgress)
    }
}

extension SessionTranscriptModel {
    struct Prepared: Sendable {
        let input: TranscriptionInputOwner
        let binding: Binding
        let adapter: SessionSpeechTranscriber
        let checkPlayback: @Sendable () async throws -> Void
    }

    func prepare(
        production: SessionTranscriptGeneration, admission: SessionTranscriptGeneration.Admission,
        session: Session, token: UInt64, key: MediaKey, original: Binding?,
        checkCancellation: @escaping @Sendable () throws -> Void,
        reportProgress: @escaping @Sendable (SessionTranscriptProgress) async -> Void
    ) async throws -> Prepared {
        @MainActor func checkOriginal() throws {
            try checkCancellation()
            try admission.checkPermission()
            guard generation == token, self.session == session, production.isCurrent(admission) else {
                throw CancellationError()
            }
            if let original, !matches(original) {
                recordPlaybackChanged(key: original.key, title: attemptTitle, generation: token)
                throw SessionTranscriptExecutionError.playbackChanged
            }
        }
        if let original {
            startPlaybackObserver(
                binding: original, input: nil, key: original.key, title: attemptTitle, generation: token)
        }
        try checkOriginal()
        await reportProgress(SessionTranscriptProgress(phase: .checkingSession))
        try await production.checkCredentials(admission)
        try checkOriginal()
        // Check locale assets before acquiring/linking audio so a missing model cannot unload playback.
        try await production.requireInstalledAssets(for: admission)
        try checkOriginal()
        await reportProgress(SessionTranscriptProgress(phase: .preparingAudio))
        // DownloadManager's actor owns capture; no UI/account object or callback enters its locks.
        let input: TranscriptionInputOwner
        do {
            input = try await production.downloads.issueTranscriptionInput(
                key: key, serverAddress: admission.address, serverUserID: admission.userID)
        } catch AudioSnapshotError.unsupportedPlatform {
            throw SpeechFileError.unavailable(.unsupported)
        } catch LocalItemStore.StoreError.itemNotFound, LocalItemStore.StoreError.incompleteDownload {
            throw SessionTranscriptExecutionError.downloadRequired
        }
        func checkRetainedInput() throws {
            do {
                try input.checkRetainedInput()
            } catch let snapshotError as AudioSnapshotError {
                switch snapshotError {
                case .sourceChanged: throw SessionTranscriptExecutionError.sourceChanged
                case .cacheUnavailable: throw SessionTranscriptExecutionError.snapshotUnavailable
                default: throw snapshotError
                }
            }
        }
        do {
            try checkOriginal()
            guard let original else {
                // Transcribing another downloaded book must not touch the unrelated player.
                let binding = captureDownloadedSource(input)
                let checkSource: @Sendable () async throws -> Void = { [weak self] in
                    let current = await MainActor.run { () -> Bool in
                        guard let self, self.generation == token, self.session == session,
                            production.isCurrent(admission)
                        else { return false }
                        return self.matches(binding, input: input)
                    }
                    guard current else { throw SessionTranscriptExecutionError.sourceChanged }
                }
                return Prepared(
                    input: input, binding: binding,
                    adapter: production.transcriber(
                        admission: admission, checkCancellation: checkCancellation,
                        reportProgress: reportProgress),
                    checkPlayback: checkSource)
            }
            playbackObserver?.cancel()
            playbackObserver = nil
            await reportProgress(SessionTranscriptProgress(phase: .linkingAudio))
            // Own and join this unstructured MainActor command: cancelling Speech preparation
            // must not cancel a playback reload after teardown. New player commands still win.
            let link = Task { @MainActor in
                try checkOriginal()  // Recheck admission before a delayed task starts any link.
                return await self.playback.linkAudioSet(input.binding)
            }
            let linked = try await link.value
            try checkCancellation()
            try admission.checkPermission()
            try checkRetainedInput()
            guard generation == token, self.session == session, production.isCurrent(admission) else {
                throw CancellationError()
            }
            guard playback.current === original.control, playback.bindingGeneration == original.bindingGeneration,
                playback.mediaKey == original.key, playback.timeline == original.timeline
            else {
                recordPlaybackChanged(key: original.key, title: attemptTitle, generation: token)
                throw SessionTranscriptExecutionError.playbackChanged
            }
            guard linked else {
                try checkRetainedInput()
                if playback.startGeneration != original.startGeneration || playback.phase != .loaded
                    || playback.pendingPlayKey != nil
                {
                    recordPlaybackChanged(key: original.key, title: attemptTitle, generation: token)
                    throw SessionTranscriptExecutionError.playbackChanged
                }
                throw GenerationError.linkFailed
            }
            guard playback.startGeneration == original.startGeneration &+ 1 else {
                recordPlaybackChanged(key: original.key, title: attemptTitle, generation: token)
                throw SessionTranscriptExecutionError.playbackChanged
            }
            // A successful explicit link increments startGeneration. Snapshot only AFTER it.
            try checkRetainedInput()
            guard playback.loadedAudioSet === input.binding, let final = capture(key: original.key),
                matches(final, input: input)
            else {
                recordPlaybackChanged(key: original.key, title: attemptTitle, generation: token)
                throw SessionTranscriptExecutionError.playbackChanged
            }
            let activeTitle = attemptTitle
            startPlaybackObserver(
                binding: final, input: input, key: original.key, title: activeTitle, generation: token)
            let checkPlayback: @Sendable () async throws -> Void = { [weak self] in
                let state = await MainActor.run { () -> Bool? in
                    guard let self, self.generation == token, self.session == session else { return nil }
                    return self.matches(final, input: input)
                }
                guard let state else { throw CancellationError() }
                guard state else {
                    await MainActor.run {
                        self?.recordPlaybackChanged(key: original.key, title: activeTitle, generation: token)
                    }
                    throw SessionTranscriptExecutionError.playbackChanged
                }
            }
            return Prepared(
                input: input, binding: final,
                adapter: production.transcriber(
                    admission: admission, checkCancellation: checkCancellation, reportProgress: reportProgress),
                checkPlayback: checkPlayback)
        } catch {
            // Abandonment can do blocking cleanup; join it off-main even on stale/cancelled work.
            await Self.abandon(input)
            throw error
        }
    }

    private enum GenerationError: Error { case linkFailed }

    nonisolated private static func abandon(_ input: TranscriptionInputOwner) async {
        await input.abandonBeforeStart()
    }
}
