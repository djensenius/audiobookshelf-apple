import ABSData
import Foundation
import Synchronization

/// The ONE owner, bound to a ``DownloadManager`` (its locations, shared store and gate), of the
/// audio sets real playback may be handed (#897). It is also the provider every local start asks.
///
/// Explicit Speech issuance can lazily install storage and return a genuine binding without
/// admitting a set through this provider. Ordinary downloads otherwise play unchanged. Native
/// iOS attempts require actual process/bundle eligibility and runtime private-origin/ACL/locality
/// qualification, then protected full copy; typed refusal remains possible. Installation through
/// ``installStorage()`` is never at launch and occurs only once per manager.
///
/// Its state is one leaf `Mutex`; nothing under it touches the file system, a gate or a player.
final class AudioSourceSets: LocalAudioSetProviding, Sendable {
    private struct State {
        var storage: AudioSnapshotStorage?
        /// At most the storage's active set and its candidate; strong, so they outlive an engine
        /// that has not loaded them yet. Currency loss retains a revoked entry, never fallback.
        var admitted: [MediaKey: OwnedAudioSnapshotSet] = [:]
    }
    private let state = Mutex(State())
    private let locations: DownloadLocations

    init(locations: DownloadLocations) { self.locations = locations }

    var storage: AudioSnapshotStorage? { state.withLock { $0.storage } }

    /// Creates this manager's snapshot namespace once; later calls return the same storage, never
    /// another origin over the same root, even after terminal storage loss. This is NOT recovery;
    /// explicit retirement/readmission remains #898 work. Unsupported/unsafe runtime checks throw.
    /// The durable Support lock survives cache-only loss; external durable-anchor replacement
    /// is outside that exclusion guarantee. Terminal storage never reacquires or repairs itself.
    /// Native-iOS physical behavior is UNVERIFIED until TestFlight feedback, not inferred here.
    @discardableResult
    func installStorage() throws -> AudioSnapshotStorage {
        if let existing = storage { return existing }
        let created = try AudioSnapshotStorage(locations: locations)
        return install(created)
    }

    /// Generated fixtures supply their own storage over the manager's root. The first one stays.
    @discardableResult
    func install(_ created: AudioSnapshotStorage) -> AudioSnapshotStorage {
        state.withLock { state in
            if let existing = state.storage { return existing }
            state.storage = created
            return created
        }
    }

    /// Makes `set`, captured by this manager's storage, the one real playback is handed for its key.
    /// Origin-bound admission (#898) is the only caller; a key already admitted must be revoked first.
    func admit(_ set: OwnedAudioSnapshotSet) throws {
        guard let storage, storage.owns(set) else { throw AudioSnapshotError.busy }
        // Outside the provider lock; a concurrent closure revokes this slot or rejects late protection.
        try set.protectPlayback()
        do {
            try state.withLock { state in
                guard state.admitted[set.key] == nil else { throw AudioSnapshotError.busy }
                state.admitted[set.key] = set
            }
        } catch {
            set.abandonUnissuedProtection()
            throw error
        }
        do {
            try set.verifyCurrent()
        } catch AudioSnapshotError.cacheUnavailable {
            // Only terminal snapshot loss retains stale authority to prevent ordinary fallback.
            throw AudioSnapshotError.cacheUnavailable
        } catch {
            // A deletion closure still drops admission. Do not resurrect its revoked owner if
            // insertion raced closeAdmissions; release the removed strong reference unlocked.
            let dropped = state.withLock { state in
                state.admitted[set.key] === set ? state.admitted.removeValue(forKey: set.key) : nil
            }
            withExtendedLifetime(dropped) {}
            throw error
        }
    }

    func admittedSet(for key: MediaKey) -> LocalAudioSetAdmission {
        guard let set = state.withLock({ $0.admitted[key] }) else { return .none }
        // Currency performs filesystem I/O and can latch all slots: never hold the provider lock.
        guard !set.isRevoked else { return .revoked }
        return .admitted(set.makeBinding())
    }

    /// Stops handing `key`'s set to new starts, as a reader's close does; nothing is revoked or
    /// unlinked, and a player that already retains the set keeps playing it.
    func withdraw(_ key: MediaKey) {
        let dropped = state.withLock { $0.admitted.removeValue(forKey: key) }
        withExtendedLifetime(dropped) {}
    }

    /// Synchronously denies every admitted or in-flight set the closed item or episode covers:
    /// drops them from admission and marks their slots revoked, before any suspension. A set a
    /// player still retains keeps only its bounded slot.
    func closeAdmissions(for closure: LocalAudioSourceGate.Closure) -> AudioSnapshotNamespace.Revocation? {
        let revoked = storage?.revokeSlots(for: closure)
        let dropped = state.withLock { state in
            let covered = state.admitted.keys.filter { LocalAudioSourceGate.covers(closure.scope.key, $0) }
            return covered.compactMap { state.admitted.removeValue(forKey: $0) }
        }
        withExtendedLifetime(dropped) {}
        return revoked
    }

    /// Unlinks the revoked sets' clones now. A failure leaves the bounded cleanup slot in place,
    /// blocking new admission until ``AudioSnapshotStorage/retryCleanup()`` succeeds.
    func unlinkRevoked() async -> (any Error)? {
        guard let storage else { return nil }
        do { try await storage.retryCleanup() } catch { return error }
        return nil
    }
}

extension DownloadManager {
    /// Explicit, lazy input issuance; no provider admission or ordinary playback change.
    /// Experimental native iOS requires qualified roots and Class-C protected full copy; unknown
    /// ACL/protection observations refuse typed. Physical behavior is UNVERIFIED until TestFlight.
    /// Account identity is independently checked by the existing shared-store capture, never
    /// supplied as a replacement for credentials.
    public func issueTranscriptionInput(
        key: MediaKey, serverAddress: String, serverUserID: String
    ) async throws -> TranscriptionInputOwner {
        let storage = try audioSets.installStorage()
        return try await storage.captureForSpeech(
            using: self, key: key, serverAddress: serverAddress, serverUserID: serverUserID)
    }
}

extension OwnedAudioSnapshotSet {
    /// Construction shared with ordinary admission; the caller already protected playback.
    func makeBinding() -> LocalAudioSetBinding {
        let entries = entries.map {
            LocalAudioSetBinding.Entry(sourceIndex: $0.sourceIndex, track: $0.track, file: $0.file, url: $0.url)
        }
        return LocalAudioSetBinding(
            id: id, key: key, item: item, entries: entries, owner: self, isRevoked: { self.isRevoked })
    }
}

/// One nonblocking, bounded cancellation mailbox, never an arbitrary revoker-thread callback.
/// The adapter owns its off-main listener and joins it before returning from the usage scope.
package final class SpeechInputCancellation: Sendable {
    let nonce = UUID()
    private let requested = Mutex(false)
    package let requests: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    package init() {
        (requests, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package func request() {
        let first = requested.withLock { value in
            if value { return false }
            value = true
            return true
        }
        if first { continuation.yield(()) }
    }

    package func finish() { continuation.finish() }
}

/// Opaque, single-use Speech input plus an explicit-only genuine playback binding. Retaining
/// this object is NOT unlink protection: the namespace Speech hold survives lost owners/ACKs.
/// No deinit or timeout claims Speech stopped. The composer must release this owner after the
/// joined session/abandonment: a cancelled but retained owner blocks the next reservation even
/// after its files are unlinked. This is bounded slot pressure, not a timeout/recovery policy.
public final class TranscriptionInputOwner: Sendable {
    private let set: OwnedAudioSnapshotSet
    private let storage: AudioSnapshotStorage
    private let cancellation: SpeechInputCancellation
    package let binding: LocalAudioSetBinding
    package var cleanupStorage: AudioSnapshotStorage { storage }

    // Only ABSDownloads can mint an owner; construction after hold installation cannot fail.
    init(set: OwnedAudioSnapshotSet, storage: AudioSnapshotStorage, cancellation: SpeechInputCancellation) {
        self.set = set
        self.storage = storage
        self.cancellation = cancellation
        binding = set.makeBinding()
    }

    /// Requests cancellation and denies fresh uses immediately. Does not acknowledge any join.
    public func cancelSpeech() { set.cancelSpeech() }

    /// Explicitly abandon a never-started issuance, e.g. failed credential/locale admission.
    /// Once running, only the actual joined usage scope may release its matching hold.
    public func abandonBeforeStart() async {
        if set.endSpeech(nonce: cancellation.nonce, running: false) {
            cancellation.finish()
            try? await storage.retryCleanup()
        }
    }

    package func checkSpeechAdmission() throws {
        try set.checkSpeech(nonce: cancellation.nonce)
    }

    package func checkRetainedInput() throws {
        try set.checkRetainedInput(nonce: cancellation.nonce)
    }

    /// Terminal currency check after the joined scope's cleanup await, not a per-group scan.
    package func verifyRetainedInput() throws { try set.verifyCurrent() }

    package func verifyBeforeSpeechTrack() throws {
        try checkSpeechAdmission()
        try set.verifyCurrent()
        try checkSpeechAdmission()
    }

    /// Consumes the issued use synchronously before exposing URLs or making the first await.
    /// The trusted body MUST join its actual prepare/runner/listener resources before returning.
    package func withSpeechUsage<Value: Sendable>(
        _ body: @Sendable ([AudioSnapshotEntry], SpeechInputCancellation) async throws -> Value
    ) async throws -> Value {
        do { try set.beginSpeech(nonce: cancellation.nonce) } catch {
            await abandonBeforeStart()
            throw error
        }
        let result: Result<Value, any Error>
        do { result = .success(try await body(set.entries, cancellation)) } catch { result = .failure(error) }
        set.endSpeech(nonce: cancellation.nonce, running: true)
        try? await storage.retryCleanup()
        return try result.get()
    }
}
