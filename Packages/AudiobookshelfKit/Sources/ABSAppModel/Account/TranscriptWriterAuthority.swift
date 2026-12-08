import Foundation
import Synchronization

/// Process-local only. A check followed by a rename can race retirement; this is not durable
/// publication or logout deletion. Durable retirement intent, crash-safe selection, readers,
/// startup retry and same-account namespace isolation remain necessary (#820). If both durable
/// intent and deletion fail, physical deletion cannot be guaranteed.
///
/// Replacement and removal temporarily deny admission and authorization while the Keychain
/// operation is in flight. A failed operation restores the same generation; denial is not always
/// retirement. A successful operation retires the old generation before reopening admission.
///
/// Concurrent credential actors quarantine their connection until all owners go away. A failed
/// clear, or a successful write while quarantined, also leaves a bounded connection tombstone
/// across owner lifetimes. Only a successful fresh sign-in by a provably sole, unquarantined
/// owner clears it. Exhausting either registry capacity permanently denies admission process-wide;
/// it cannot safely recover merely because owners went away. None of this affects auth.
final class TranscriptWriterRegistry: Sendable {
    static let shared = TranscriptWriterRegistry()

    private struct Owner {
        var count: Int
        var quarantined: Bool
        var current: UUID?
        var pendingMutations: Int
    }

    private struct Reservation {
        let connection: UUID
        let generation: UUID
        var cancelled = false
    }

    private struct State {
        var owners: [UUID: Owner] = [:]
        var uncertain: Set<UUID> = []
        var overflow = false  // Sticky for this process.
        var reservations: [UUID: Reservation] = [:]
        var waiters: [UUID: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    }

    private let ownerLimit: Int
    private let uncertaintyLimit: Int
    private let reservationLimit: Int
    private let waiterLimit: Int
    private let state = Mutex(State())

    init(ownerLimit: Int = 128, uncertaintyLimit: Int = 128, reservationLimit: Int = 4, waiterLimit: Int = 8) {
        precondition(ownerLimit > 0 && uncertaintyLimit > 0 && reservationLimit > 0 && waiterLimit > 0)
        self.ownerLimit = ownerLimit
        self.uncertaintyLimit = uncertaintyLimit
        self.reservationLimit = reservationLimit
        self.waiterLimit = waiterLimit
    }

    /// A registration belongs only to the credential actor, not its capabilities or permits.
    final class Registration: Sendable {
        fileprivate let registry: TranscriptWriterRegistry
        fileprivate let connection: UUID
        fileprivate let tracked: Bool

        fileprivate init(registry: TranscriptWriterRegistry, connection: UUID, tracked: Bool) {
            self.registry = registry
            self.connection = connection
            self.tracked = tracked
        }

        deinit { registry.unregister(connection, tracked: tracked) }

        func capability() -> Capability? { registry.capability(connection, tracked: tracked) }
        func beginMutation() { registry.beginMutation(connection, tracked: tracked) }
        func endMutation() { registry.endMutation(connection, tracked: tracked) }
        func retire() { registry.retire(connection, tracked: tracked) }
        func didWrite() { registry.didWrite(connection, tracked: tracked) }
        func didSignIn() { registry.didSignIn(connection, tracked: tracked) }
        func failedClear() { registry.failedClear(connection) }
        var usesSharedRegistry: Bool { registry === TranscriptWriterRegistry.shared }
    }

    struct Capability: Sendable {
        fileprivate let registry: TranscriptWriterRegistry
        fileprivate let connection: UUID
        fileprivate let generation: UUID

        /// A nil reservation means defer or decline work; it never blocks sign-in or playback.
        func reserve() -> Permit? { registry.reserve(connection, generation: generation) }

        /// Test hook for observing registration, without running a callback under the lock.
        var pendingDrainWaiters: Int {
            registry.state.withLock { $0.waiters[generation]?.count ?? 0 }
        }

        /// True means retired and drained. False means active, cancelled, or waiter capacity
        /// exhausted; a caller may retry. Cancelling a waiter never completes a writer.
        func waitForRetiredDrain() async -> Bool {
            await registry.waitForRetiredDrain(connection, generation: generation)
        }
    }

    struct Permit: Sendable {
        fileprivate let registry: TranscriptWriterRegistry
        fileprivate let id: UUID

        /// False can be temporary during a mutation; this is not a durable publication transaction.
        var isAuthorized: Bool { registry.isAuthorized(id) }
        func cancel() { registry.cancel(id) }
        /// Call once the writer has actually stopped, on every terminal path. Idempotent.
        func complete() { registry.complete(id) }
    }

    func register(_ connection: UUID) -> Registration {
        let tracked = state.withLock { state in
            if var owner = state.owners[connection] {
                owner.count += 1
                owner.quarantined = true
                owner.current = nil
                state.owners[connection] = owner
                return true
            }
            guard state.owners.count < ownerLimit else {
                state.overflow = true
                for id in state.owners.keys {
                    state.owners[id]?.current = nil
                }
                return false
            }
            state.owners[connection] = Owner(count: 1, quarantined: false, current: nil, pendingMutations: 0)
            return true
        }
        return Registration(registry: self, connection: connection, tracked: tracked)
    }

    private func unregister(_ connection: UUID, tracked: Bool) {
        state.withLock { state in
            if tracked, var owner = state.owners[connection] {
                owner.count -= 1
                if owner.count == 0 {
                    state.owners[connection] = nil
                } else {
                    // A survivor may have stale credentials, even when it is now the sole owner.
                    owner.current = nil
                    state.owners[connection] = owner
                }
            }
        }
    }

    /// Called only after the actor has an available persisted credential identity.
    private func capability(_ connection: UUID, tracked: Bool) -> Capability? {
        let candidate = UUID()
        let generation: UUID? = state.withLock { state in
            guard tracked, !state.overflow, !state.uncertain.contains(connection),
                var owner = state.owners[connection], !owner.quarantined, owner.pendingMutations == 0
            else {
                return nil
            }
            let generation = owner.current ?? candidate
            owner.current = generation
            state.owners[connection] = owner
            return generation
        }
        return generation.map { Capability(registry: self, connection: connection, generation: $0) }
    }

    private func beginMutation(_ connection: UUID, tracked: Bool) {
        guard tracked else { return }
        state.withLock { $0.owners[connection]?.pendingMutations += 1 }
    }

    private func endMutation(_ connection: UUID, tracked: Bool) {
        guard tracked else { return }
        state.withLock { $0.owners[connection]?.pendingMutations -= 1 }
    }

    private func retire(_ connection: UUID, tracked: Bool) {
        guard tracked else { return }
        state.withLock { $0.owners[connection]?.current = nil }
    }

    /// Called only after a successful Keychain write or delete. A competing actor might have
    /// cached an older identity, even if it joined and left while this write was in progress.
    private func didWrite(_ connection: UUID, tracked: Bool) {
        state.withLock { state in
            guard tracked, state.owners[connection]?.quarantined == true else { return }
            markUncertain(connection, state: &state)
        }
    }

    /// The actor invokes this immediately after its fresh-identity write succeeds. Registration
    /// and this check share a lock, but the Keychain call itself is outside it.
    private func didSignIn(_ connection: UUID, tracked: Bool) {
        state.withLock { state in
            guard tracked, let owner = state.owners[connection] else { return }
            state.owners[connection]?.current = nil
            if !state.overflow && owner.count == 1 && !owner.quarantined {
                state.uncertain.remove(connection)
            } else {
                markUncertain(connection, state: &state)
            }
        }
    }

    private func failedClear(_ connection: UUID) {
        state.withLock { markUncertain(connection, state: &$0) }
    }

    private func markUncertain(_ connection: UUID, state: inout State) {
        state.owners[connection]?.current = nil
        guard !state.uncertain.contains(connection) else { return }
        guard state.uncertain.count < uncertaintyLimit else {
            state.overflow = true
            for id in state.owners.keys { state.owners[id]?.current = nil }
            return
        }
        state.uncertain.insert(connection)
    }

    private func reserve(_ connection: UUID, generation: UUID) -> Permit? {
        let id = UUID()
        let admitted = state.withLock { state in
            guard !state.overflow, state.owners[connection]?.current == generation,
                state.owners[connection]?.pendingMutations == 0,
                state.reservations.count < reservationLimit
            else { return false }
            state.reservations[id] = Reservation(connection: connection, generation: generation)
            return true
        }
        return admitted ? Permit(registry: self, id: id) : nil
    }

    private func isAuthorized(_ id: UUID) -> Bool {
        state.withLock { state in
            guard let reservation = state.reservations[id] else { return false }
            return !state.overflow && !reservation.cancelled
                && state.owners[reservation.connection]?.current == reservation.generation
                && state.owners[reservation.connection]?.pendingMutations == 0
        }
    }

    private func cancel(_ id: UUID) {
        state.withLock { $0.reservations[id]?.cancelled = true }
    }

    private func complete(_ id: UUID) {
        let waiters: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            guard let reservation = state.reservations.removeValue(forKey: id) else { return [] }
            guard !state.reservations.values.contains(where: { $0.generation == reservation.generation }) else {
                return []
            }
            return state.waiters.removeValue(forKey: reservation.generation).map { Array($0.values) } ?? []
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    private func waitForRetiredDrain(_ connection: UUID, generation: UUID) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result: Bool? = state.withLock { state in
                    guard !Task.isCancelled, state.owners[connection]?.current != generation else { return false }
                    guard state.reservations.values.contains(where: { $0.generation == generation }) else {
                        return true
                    }
                    guard state.waiters.values.reduce(0, { $0 + $1.count }) < waiterLimit else { return false }
                    state.waiters[generation, default: [:]][id] = continuation
                    return nil
                }
                if let result { continuation.resume(returning: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                let waiter = state.waiters[generation]?.removeValue(forKey: id)
                if state.waiters[generation]?.isEmpty == true { state.waiters[generation] = nil }
                return waiter
            }
            waiter?.resume(returning: false)
        }
    }
}
