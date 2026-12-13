import Foundation
import Synchronization

/// Orders synchronous lifecycle revocation against the credential actor's expiry memory commit.
/// No I/O, await, callback or other mutex acquisition is permitted inside `commitExpiry`.
final class ActivationFence: Sendable {
    private struct State {
        var epoch: UInt64 = 0
        var readerIdentity: UUID?
    }
    private let state = Mutex(State())

    var current: UInt64 { state.withLock { $0.epoch } }

    func revoke() { state.withLock { $0.epoch += 1 } }

    func setReaderIdentity(_ identity: UUID?) { state.withLock { $0.readerIdentity = identity } }

    func readerActivation() -> ReaderAccountActivation {
        state.withLock { ReaderAccountActivation(fence: self, epoch: $0.epoch, identity: $0.readerIdentity) }
    }

    /// Metadata-only admission. Already admitted immutable historical values are not recalled.
    func admits(_ activation: ReaderAccountActivation) -> Bool {
        state.withLock {
            activation.epoch == $0.epoch && activation.identity != nil && activation.identity == $0.readerIdentity
        }
    }

    func commitExpiry(_ authority: UInt64?, _ body: () -> Int?) -> Int?? {
        state.withLock { current in
            guard authority == nil || authority == current.epoch else { return nil }
            let result = body()
            if result != nil { current.readerIdentity = nil }
            return .some(result)
        }
    }
}

/// Opaque source-owned activation captured by lifecycle start, not by a delayed reader callback.
/// Contains no bearer credentials. Equality does not itself authorize derived content.
public struct ReaderAccountActivation: Sendable, Hashable {
    let fence: ActivationFence
    let epoch: UInt64
    let identity: UUID?

    var isCurrent: Bool { fence.admits(self) }

    func hasSameSourceEpoch(as other: Self) -> Bool {
        fence === other.fence && epoch == other.epoch
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fence === rhs.fence && lhs.epoch == rhs.epoch && lhs.identity == rhs.identity
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(fence))
        hasher.combine(epoch)
        hasher.combine(identity)
    }
}
