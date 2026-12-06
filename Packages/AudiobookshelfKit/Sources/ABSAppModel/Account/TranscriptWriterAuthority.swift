import Foundation
import Synchronization

/// Process-local admission only, owned by one ConnectionCredentials instance. It neither stores
/// transcripts nor makes publication atomic: a check followed by a rename can race retirement.
/// Durable retirement intent, crash-safe selection, readers, startup retry and same-account
/// namespace isolation are still required. If both durable intent and deletion fail, physical
/// deletion cannot be guaranteed. A credential clear is not necessarily an explicit user logout.
/// This slice does not persist results or implement logout deletion. A nil reservation means the
/// caller must defer or decline work; it never blocks credential transitions or playback.
final class TranscriptWriterAuthority: Sendable {
    private struct Reservation {
        let generation: UUID
        var cancelled = false
    }

    private struct State {
        var current: UUID?
        var reservations: [UUID: Reservation] = [:]
        var waiters: [UUID: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    }

    // The limit applies across retired generations too: a stuck writer occupies its slot.
    private let limit: Int
    private let waiterLimit = 8
    private let state = Mutex(State())

    init(limit: Int = 4) {
        precondition(limit > 0)
        self.limit = limit
    }

    struct Capability: Sendable {
        fileprivate let authority: TranscriptWriterAuthority
        fileprivate let generation: UUID

        func reserve() -> Permit? { authority.reserve(generation) }

        /// Test hook for observing registration, without running a callback under the lock.
        var pendingDrainWaiters: Int {
            authority.state.withLock { $0.waiters[generation]?.count ?? 0 }
        }

        /// True means retired and drained. False means still active, cancelled, or waiter capacity
        /// exhausted; a caller may retry. Cancelling a waiter never completes a writer.
        func waitForRetiredDrain() async -> Bool { await authority.waitForRetiredDrain(generation) }
    }

    struct Permit: Sendable {
        fileprivate let authority: TranscriptWriterAuthority
        fileprivate let id: UUID

        /// This check is not a durable publication transaction.
        var isAuthorized: Bool { authority.isAuthorized(id) }
        func cancel() { authority.cancel(id) }
        /// Call once the writer has actually stopped, on every terminal path. Idempotent.
        func complete() { authority.complete(id) }
    }

    /// Called only by the credentials actor after it has a persisted session identity.
    func capability() -> Capability {
        let candidate = UUID()
        let generation = state.withLock { state in
            if let current = state.current { return current }
            state.current = candidate
            return candidate
        }
        return Capability(authority: self, generation: generation)
    }

    /// Does not wait for or cancel writers. The credentials actor calls this at accepted changes.
    func retire() {
        state.withLock { $0.current = nil }
    }

    private func reserve(_ generation: UUID) -> Permit? {
        let id = UUID()
        let admitted = state.withLock { state in
            guard state.current == generation, state.reservations.count < limit else { return false }
            state.reservations[id] = Reservation(generation: generation)
            return true
        }
        return admitted ? Permit(authority: self, id: id) : nil
    }

    private func isAuthorized(_ id: UUID) -> Bool {
        state.withLock { state in
            guard let reservation = state.reservations[id] else { return false }
            return !reservation.cancelled && state.current == reservation.generation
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

    private func waitForRetiredDrain(_ generation: UUID) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result: Bool? = state.withLock { state in
                    guard !Task.isCancelled, state.current != generation else { return false }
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
