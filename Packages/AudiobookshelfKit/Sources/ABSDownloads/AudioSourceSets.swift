import ABSData
import Foundation
import Synchronization

/// The ONE owner, bound to a ``DownloadManager`` (its locations, shared store and gate), of the
/// audio sets real playback may be handed (#897). It is also the provider every local start asks.
///
/// Nothing admits a set in production yet: #898 supplies the origin-bound admission, so
/// ``admittedSet(for:)`` answers `nil` and ordinary downloads play unchanged. The storage
/// namespace is installed only by that later admission (``installStorage()``), never at launch, and
/// only once per manager.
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
    /// explicit retirement/readmission remains #898 work. Throws without protected creation (iOS).
    /// The durable Support lock survives cache-only loss; external durable-anchor replacement
    /// is outside that exclusion guarantee. Terminal storage never reacquires or repairs itself.
    /// Final actual-host storage/lease qualification (#927) remains required before enablement.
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
        let entries = set.entries.map {
            LocalAudioSetBinding.Entry(sourceIndex: $0.sourceIndex, track: $0.track, file: $0.file, url: $0.url)
        }
        return .admitted(
            LocalAudioSetBinding(
                id: set.id, key: set.key, item: set.item, entries: entries, owner: set, isRevoked: { set.isRevoked }))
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
