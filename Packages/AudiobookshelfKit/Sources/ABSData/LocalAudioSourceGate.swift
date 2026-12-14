import Foundation
import Synchronization

/// Linearizes real local playback against the physical removal of downloaded audio (#897).
///
/// A playback start captures an ``Admission`` before its first suspension and never looks one up
/// again. A deletion calls ``beginClosing(_:)`` once it knows the key, before its next
/// destructive `await`: every earlier admission for that item or episode is then invalid, and so
/// is every later one until ``Closure/finish()``. ``stopPlayback(for:)`` stops the matching real
/// coordinators (which clears their engines' assets) and returns without waiting for any progress
/// or network close, so the deletion can unlink immediately afterwards.
///
/// The state is protected by one leaf `Mutex`: nothing inside it suspends, touches the file
/// system, calls a stopper or runs user code. Closing the item `K` covers its episodes; closing
/// one episode covers only that episode.
public final class LocalAudioSourceGate: Sendable {
    /// The most recent closures kept; an older admission fails closed rather than growing this.
    static let recentLimit = 256

    /// A playback start's permission to use `key`'s local audio, valid until a closure covers it.
    public struct Admission: Sendable, Hashable {
        public let key: MediaKey
        fileprivate let counter: UInt64
    }

    /// One deletion's closure of an item or episode; ``finish()`` reopens it for new admissions.
    public final class Closure: Sendable {
        public let key: MediaKey
        fileprivate let id = UUID()
        private let gate: LocalAudioSourceGate

        fileprivate init(key: MediaKey, gate: LocalAudioSourceGate) {
            self.key = key
            self.gate = gate
        }

        /// Reopens admission. Admissions taken before ``LocalAudioSourceGate/beginClosing(_:)`` stay invalid.
        public func finish() { gate.state.withLock { $0.closing[id] = nil } }
    }

    /// Keeps a coordinator's stopper registered until released or destroyed.
    public final class PlayerRegistration: Sendable {
        fileprivate let id = UUID()
        private let gate: LocalAudioSourceGate

        fileprivate init(gate: LocalAudioSourceGate) { self.gate = gate }

        public func unregister() { gate.state.withLock { $0.stoppers[id] = nil } }
        deinit { gate.state.withLock { $0.stoppers[id] = nil } }
    }

    public typealias Stopper = @MainActor @Sendable (MediaKey) -> Void

    private struct State {
        var counter: UInt64 = 0
        var floor: UInt64 = 0
        var closing: [UUID: MediaKey] = [:]
        var recent: [(counter: UInt64, key: MediaKey)] = []
        var stoppers: [UUID: Stopper] = [:]
    }
    private let state = Mutex(State())

    public init() {}

    /// Whether closing `closed` covers media `played`: the same item, and every episode when
    /// `closed` is the item itself.
    public static func covers(_ closed: MediaKey, _ played: MediaKey) -> Bool {
        closed.serverConnectionID == played.serverConnectionID && closed.libraryItemId == played.libraryItemId
            && (closed.episodeId == nil || closed.episodeId == played.episodeId)
    }

    /// Captures permission for `key` now; call before any `await` of a start.
    public func admit(_ key: MediaKey) -> Admission {
        Admission(key: key, counter: state.withLock { $0.counter })
    }

    /// Whether no closure covering the admission's media began after it or is still open.
    public func validate(_ admission: Admission) -> Bool {
        state.withLock { state in
            guard admission.counter >= state.floor,
                !state.closing.values.contains(where: { Self.covers($0, admission.key) }),
                !state.recent.contains(where: { $0.counter > admission.counter && Self.covers($0.key, admission.key) })
            else { return false }
            return true
        }
    }

    /// Closes `key` (an item, or one episode) synchronously. Call it as soon as the key to destroy
    /// is known, before the next destructive suspension, and `finish()` the result when done.
    public func beginClosing(_ key: MediaKey) -> Closure {
        let closure = Closure(key: key, gate: self)
        state.withLock { state in
            state.counter += 1
            state.closing[closure.id] = key
            state.recent.append((state.counter, key))
            if state.recent.count > Self.recentLimit { state.floor = state.recent.removeFirst().counter }
        }
        return closure
    }

    /// Registers a stopper that ends the playback matching a closed key. It runs on the main actor,
    /// outside the gate's lock.
    public func registerPlayer(_ stop: @escaping Stopper) -> PlayerRegistration {
        let registration = PlayerRegistration(gate: self)
        state.withLock { $0.stoppers[registration.id] = stop }
        return registration
    }

    /// Runs every registered stopper for the closure's key. Returns when each has stopped its
    /// engine (clearing its assets); it waits for no progress save or network close.
    public func stopPlayback(for closure: Closure) async {
        let stoppers = state.withLock { Array($0.stoppers.values) }
        let key = closure.key
        await MainActor.run { for stop in stoppers { stop(key) } }
    }

    /// Whether any closure is open (tests).
    var openClosures: Int { state.withLock { $0.closing.count } }
}

/// Hands the player an already admitted audio set (#897). It is consulted by every local start;
/// `nil` means "play the ordinary downloaded files". Nothing in production admits a set before #898.
public protocol LocalAudioSetProviding: Sendable {
    func admittedSet(for key: MediaKey) -> LocalAudioSetBinding?
}

/// One issued audio set retained by real playback: the entries of the SAME captured bytes in their
/// original source-array order, and the owner object whose lifetime is the set's use. The issuer
/// (``LocalAudioSetProviding``) is the only trusted source; `package` access does not prove it, so
/// the binding also reports whether the issuer revoked it.
public final class LocalAudioSetBinding: Sendable, Hashable {
    public struct Entry: Sendable {
        /// Position in the original `item.media.audioTracks` array; never renumbered.
        public let sourceIndex: Int
        public let track: LocalMediaSnapshot.AudioTrack
        public let file: LocalFileDTO
        public let url: URL

        package init(sourceIndex: Int, track: LocalMediaSnapshot.AudioTrack, file: LocalFileDTO, url: URL) {
            self.sourceIndex = sourceIndex
            self.track = track
            self.file = file
            self.url = url
        }
    }

    public let id: UUID
    public let key: MediaKey
    /// The frozen item the set was captured from; its DTOs are never normalized.
    public let item: LocalLibraryItemDTO
    public let entries: [Entry]
    private let owner: AnyObject & Sendable
    private let revoked: @Sendable () -> Bool

    package init(
        id: UUID, key: MediaKey, item: LocalLibraryItemDTO, entries: [Entry], owner: AnyObject & Sendable,
        isRevoked: @escaping @Sendable () -> Bool
    ) {
        self.id = id
        self.key = key
        self.item = item
        self.entries = entries
        self.owner = owner
        revoked = isRevoked
    }

    /// Whether the issuer revoked the set; checked at each use, never refreshed by key.
    public var isRevoked: Bool { revoked() }

    /// Whether `owner` is the object this binding retains (tests).
    public func retains(_ object: AnyObject) -> Bool { owner === object }

    public static func == (lhs: LocalAudioSetBinding, rhs: LocalAudioSetBinding) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
