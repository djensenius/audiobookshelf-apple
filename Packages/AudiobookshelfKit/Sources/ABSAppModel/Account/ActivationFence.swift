import Synchronization

/// Orders synchronous lifecycle revocation against the credential actor's expiry memory commit.
/// No I/O, await, callback or other mutex acquisition is permitted inside `ifCurrent`.
final class ActivationFence: Sendable {
    private let epoch = Mutex<UInt64>(0)

    var current: UInt64 { epoch.withLock { $0 } }

    func revoke() { epoch.withLock { $0 += 1 } }

    func ifCurrent<Result>(_ authority: UInt64?, _ body: () -> Result) -> Result? {
        epoch.withLock { current in
            guard authority == nil || authority == current else { return nil }
            return body()
        }
    }
}
