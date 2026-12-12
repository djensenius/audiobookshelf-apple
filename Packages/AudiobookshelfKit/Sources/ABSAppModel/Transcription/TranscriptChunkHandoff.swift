import Foundation
import Synchronization

/// An unwired, single-producer/single-consumer rendezvous for encoded transcript chunks.
///
/// The producer awaits each `send`, then calls `finish` only after all tracks and Speech
/// finalization succeed; on any producer error it calls `fail`. The consumer writes a delivery
/// before acknowledging it, and calls `fail` on *every* write error or cancellation, even when
/// the store will never pull again. After `receive` returns, cancellation is the caller's
/// responsibility: a cancellation handler around the write must call `fail` synchronously.
/// The consumer must release its delivery after acknowledgement. Neither endpoint may abandon
/// the handoff without reporting failure; callers must serialize operations on each endpoint.
///
/// At most one nonempty Data chunk of at most `maximumBytes` is buffered here, and at most one
/// sender and one receiver can wait. This bounds Data's logical byte count, not its backing
/// allocation (a slice can retain more), caller-supplied errors, the encoder, caller or Swift
/// runtime, Speech service, total storage, or a full book. Authority, deletion and publication
/// are not provided here.
///
/// Transitions are serialized. The first failure wins until successful finish; finish cannot
/// overtake an unacknowledged send. Acknowledgement versus cancellation/failure is decided by
/// whichever transition takes the lock first. Cancellation affects a suspended operation only;
/// a cancellation arriving after its completion cannot cancel a later operation. Invalid calls
/// are rejected without terminating the handoff. A failed handoff returns its original error.
/// A finished handoff returns EOF on every receive and rejects further sends or finishes;
/// `fail` after any terminal transition has no effect.
/// A transition owns its completions once it releases the lock: a later failure can become
/// terminal before an earlier successful delivery or acknowledgement has actually resumed.
final class TranscriptChunkHandoff: Sendable {
    enum Misuse: Error, Equatable {
        case invalidMaximum, invalidChunk, overlappingSend, overlappingReceive, invalidAcknowledgement, invalidFinish
    }

    struct Delivery: Equatable, Sendable {
        let data: Data
        fileprivate let id: UUID
    }

    private struct Sender {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Receiver {
        let id: UUID
        let continuation: CheckedContinuation<Delivery?, any Error>
    }

    private enum Terminal {
        case finished
        case failed(any Error)
    }

    private struct State {
        var terminal: Terminal?
        var sender: Sender?
        var receiver: Receiver?
        var buffer: Data?
        var deliveryID: UUID?
    }

    /// Owns removed continuations and buffers until after the state lock has been released.
    private struct Effects {
        var sender: (CheckedContinuation<Void, any Error>, Result<Void, any Error>)?
        var receiver: (CheckedContinuation<Delivery?, any Error>, Result<Delivery?, any Error>)?
        var discardedBuffer: Data?

        mutating func perform() {
            // A Data deallocator and a resumed task can both execute arbitrary code inline.
            discardedBuffer = nil
            if let (continuation, result) = sender { continuation.resume(with: result) }
            if let (continuation, result) = receiver { continuation.resume(with: result) }
        }
    }

    private let maximumBytes: Int
    private let state = Mutex(State())

    // Test synchronization only; not an endpoint or a readiness guarantee for callers.
    var hasWaitingReceiver: Bool { state.withLock { $0.receiver != nil } }
    var hasBufferedChunk: Bool { state.withLock { $0.buffer != nil } }
    var isStateLockAvailable: Bool { state.withLockIfAvailable { _ in true } ?? false }

    init(maximumBytes: Int) throws {
        guard maximumBytes > 0 else { throw Misuse.invalidMaximum }
        self.maximumBytes = maximumBytes
    }

    func send(_ data: Data) async throws {
        let id = UUID()
        // Cancellation sets this flag before trying the state lock. Registration either sees it
        // or installs a waiter that the cancellation handler subsequently removes.
        let cancelled = Mutex(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                var effects = withExtendedLifetime(data) {
                    state.withLock { state -> Effects in
                        if let terminal = state.terminal {
                            return Effects(sender: (continuation, .failure(Self.error(for: terminal))))
                        } else if state.sender != nil {
                            return Effects(sender: (continuation, .failure(Misuse.overlappingSend)))
                        } else if cancelled.withLock({ $0 }) {
                            let error = CancellationError()
                            var effects = Self.abort(&state, with: error)
                            effects.sender = (continuation, .failure(error))
                            return effects
                        } else if data.isEmpty || data.count > maximumBytes {
                            return Effects(sender: (continuation, .failure(Misuse.invalidChunk)))
                        } else {
                            state.sender = Sender(id: id, continuation: continuation)
                            let deliveryID = UUID()
                            state.deliveryID = deliveryID
                            if let receiver = state.receiver {
                                state.receiver = nil
                                return Effects(
                                    receiver: (receiver.continuation, .success(Delivery(data: data, id: deliveryID))))
                            } else {
                                state.buffer = data
                                return Effects()
                            }
                        }
                    }
                }
                effects.perform()
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            self.cancel(id: id, sender: true)
        }
    }

    func receive() async throws -> Delivery? {
        let id = UUID()
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var effects = state.withLock { state -> Effects in
                    if let terminal = state.terminal {
                        switch terminal {
                        case .finished: return Effects(receiver: (continuation, .success(nil)))
                        case .failed(let error): return Effects(receiver: (continuation, .failure(error)))
                        }
                    } else if state.receiver != nil || (state.sender != nil && state.buffer == nil) {
                        return Effects(receiver: (continuation, .failure(Misuse.overlappingReceive)))
                    } else if cancelled.withLock({ $0 }) {
                        let error = CancellationError()
                        var effects = Self.abort(&state, with: error)
                        effects.receiver = (continuation, .failure(error))
                        return effects
                    } else if let data = state.buffer, let deliveryID = state.deliveryID {
                        state.buffer = nil
                        return Effects(receiver: (continuation, .success(Delivery(data: data, id: deliveryID))))
                    } else {
                        state.receiver = Receiver(id: id, continuation: continuation)
                        return Effects()
                    }
                }
                effects.perform()
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            self.cancel(id: id, sender: false)
        }
    }

    func acknowledge(_ delivery: Delivery) throws {
        let continuation = try withExtendedLifetime(delivery) {
            try state.withLock { state in
                if let terminal = state.terminal { throw Self.error(for: terminal) }
                guard state.buffer == nil, state.deliveryID == delivery.id, let sender = state.sender else {
                    throw Misuse.invalidAcknowledgement
                }
                state.sender = nil
                state.deliveryID = nil
                return sender.continuation
            }
        }
        continuation.resume()
    }

    func finish() throws {
        let receiver = try state.withLock { state in
            if let terminal = state.terminal { throw Self.error(for: terminal) }
            guard state.sender == nil else { throw Misuse.invalidFinish }
            state.terminal = .finished
            let receiver = state.receiver
            state.receiver = nil
            return receiver
        }
        receiver?.continuation.resume(returning: nil)
    }

    /// Returns true only for the first failure of an open handoff.
    @discardableResult
    func fail(_ error: any Error) -> Bool {
        var pending = withExtendedLifetime(error) {
            state.withLock { state -> Effects? in
                guard state.terminal == nil else { return nil }
                return Self.abort(&state, with: error)
            }
        }
        guard var effects = pending else { return false }
        pending = nil
        effects.perform()
        return true
    }

    private func cancel(id: UUID, sender: Bool) {
        var pending = state.withLock { state -> Effects? in
            guard state.terminal == nil else { return nil }
            guard sender ? state.sender?.id == id : state.receiver?.id == id else { return nil }
            return Self.abort(&state, with: CancellationError())
        }
        guard var effects = pending else { return }
        pending = nil
        effects.perform()
    }

    private static func abort(_ state: inout State, with error: any Error) -> Effects {
        state.terminal = .failed(error)
        let sender = state.sender
        let receiver = state.receiver
        let buffer = state.buffer
        state.sender = nil
        state.receiver = nil
        state.buffer = nil
        state.deliveryID = nil
        return Effects(
            sender: sender.map { ($0.continuation, .failure(error)) },
            receiver: receiver.map { ($0.continuation, .failure(error)) },
            discardedBuffer: buffer)
    }

    private static func error(for terminal: Terminal) -> any Error {
        switch terminal {
        case .finished: Misuse.invalidFinish
        case .failed(let error): error
        }
    }
}
