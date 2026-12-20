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

    /// What a closure covers: an item (or one episode), and either all of its local audio (`paths`
    /// is `nil`: a deletion) or only the downloaded files about to be unlinked (a cancel, purge or
    /// sweep). Paths are relative to the downloads root, compared case-insensitively.
    public struct Scope: Sendable {
        public let key: MediaKey
        public let paths: Set<String>?

        init(key: MediaKey, paths: Set<String>?) {
            self.key = key
            self.paths = paths.map { Set($0.map(LocalAudioSourceGate.fold)) }
        }

        /// Whether it covers local audio of `played` read from `files` (`nil`: not known, so any
        /// closure of the item counts). A key-wide scope covers all of the item's local audio.
        public func covers(_ played: MediaKey, files: Set<String>?) -> Bool {
            guard LocalAudioSourceGate.covers(key, played) else { return false }
            guard let paths, let files else { return true }
            return !paths.isDisjoint(with: files.map(LocalAudioSourceGate.fold))
        }
    }

    /// A playback start's permission to use `key`'s local audio, valid until a closure covering the
    /// files it ends up using begins after it, or while one is open. A closure that was already
    /// open when it was taken invalidates it for good, even once that closure has finished.
    public struct Admission: Sendable {
        public let key: MediaKey
        fileprivate let counter: UInt64
        fileprivate let during: [Scope]
    }

    /// One closure of an item, episode or some of their files; ``finish()`` reopens admission.
    public final class Closure: Sendable {
        public let scope: Scope
        fileprivate let id = UUID()
        fileprivate let gate: LocalAudioSourceGate

        fileprivate init(scope: Scope, gate: LocalAudioSourceGate) {
            self.scope = scope
            self.gate = gate
        }

        /// Reopens admission. Admissions taken before ``LocalAudioSourceGate/beginClosing(_:paths:)``
        /// or while it was open stay invalid for what it covers.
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

    public typealias Stopper = @MainActor @Sendable (Scope) -> Void

    private struct State {
        var counter: UInt64 = 0
        var floor: UInt64 = 0
        var closing: [UUID: Scope] = [:]
        var recent: [(counter: UInt64, scope: Scope)] = []
        var stoppers: [UUID: Stopper] = [:]
    }
    private let state = Mutex(State())
    private let beforeStopping: (@Sendable (Scope) async -> Void)?

    public init() { beforeStopping = nil }
    init(beforeStopping: @escaping @Sendable (Scope) async -> Void) { self.beforeStopping = beforeStopping }

    /// Opaque acknowledgment issued only after this closure's own gate ran its real stoppers.
    public struct StoppedClosure: Sendable {
        fileprivate let closure: Closure
        public func matches(_ other: Closure) -> Bool { closure === other }
    }

    static func fold(_ path: String) -> String { path.folding(options: .caseInsensitive, locale: nil) }

    /// Whether closing `closed` covers media `played`: the same item, and every episode when
    /// `closed` is the item itself.
    public static func covers(_ closed: MediaKey, _ played: MediaKey) -> Bool {
        closed.serverConnectionID == played.serverConnectionID && closed.libraryItemId == played.libraryItemId
            && (closed.episodeId == nil || closed.episodeId == played.episodeId)
    }

    /// Captures permission for `key` now; call before any `await` of a start.
    public func admit(_ key: MediaKey) -> Admission {
        state.withLock { state in
            Admission(
                key: key, counter: state.counter,
                during: state.closing.values.filter { LocalAudioSourceGate.covers($0.key, key) })
        }
    }

    /// Whether no closure covering what the admission uses (`files`, relative paths; `nil` when not
    /// known) began after it, is open, or was open when it was taken.
    public func validate(_ admission: Admission, files: Set<String>? = nil) -> Bool {
        state.withLock { state in
            guard admission.counter >= state.floor,
                !admission.during.contains(where: { $0.covers(admission.key, files: files) }),
                !state.closing.values.contains(where: { $0.covers(admission.key, files: files) }),
                !state.recent.contains(where: {
                    $0.counter > admission.counter && $0.scope.covers(admission.key, files: files)
                })
            else { return false }
            return true
        }
    }

    /// Closes `key` (an item, or one episode) synchronously, for all of its local audio or only for
    /// `paths`. Call it as soon as the key to destroy is known, before the next destructive
    /// suspension, and `finish()` the result when done.
    public func beginClosing(_ key: MediaKey, paths: Set<String>? = nil) -> Closure {
        let closure = Closure(scope: Scope(key: key, paths: paths), gate: self)
        state.withLock { state in
            state.counter += 1
            state.closing[closure.id] = closure.scope
            state.recent.append((state.counter, closure.scope))
            if state.recent.count > Self.recentLimit { state.floor = state.recent.removeFirst().counter }
        }
        return closure
    }

    /// Registers a stopper that ends the playback matching a closure. It runs on the main actor,
    /// outside the gate's lock.
    public func registerPlayer(_ stop: @escaping Stopper) -> PlayerRegistration {
        let registration = PlayerRegistration(gate: self)
        state.withLock { $0.stoppers[registration.id] = stop }
        return registration
    }

    /// Runs every registered stopper for the closure's scope. Returns when each has stopped its
    /// engine (clearing its assets); it waits for no progress save or network close.
    @discardableResult
    public func stopPlayback(for closure: Closure) async -> StoppedClosure {
        precondition(closure.gate === self)
        if let beforeStopping { await beforeStopping(closure.scope) }
        let stoppers = state.withLock { Array($0.stoppers.values) }
        let scope = closure.scope
        await MainActor.run { for stop in stoppers { stop(scope) } }
        return StoppedClosure(closure: closure)
    }

    /// Whether any closure is open (tests).
    var openClosures: Int { state.withLock { $0.closing.count } }
}

/// What the provider holds for a key.
public enum LocalAudioSetAdmission: Sendable {
    /// No set was admitted: the ordinary downloaded files play.
    case none
    case admitted(LocalAudioSetBinding)
    /// A set was admitted and then revoked and not yet withdrawn: a start fails, it never falls back.
    case revoked
}

/// Which local source a start requests (#897). Same-media play/resume keeps an adopted source.
public enum LocalAudioSetIntent: Sendable {
    /// A fresh local selection: whatever the provider has admitted now.
    case current
    /// Continuing without a set, including same-media play/resume of ordinary local files.
    case ordinary
    /// Continuing media that plays this set: the same one, never re-queried by key.
    case required(LocalAudioSetBinding)
}

/// Hands the player an already admitted audio set (#897). A fresh local selection consults it;
/// continuing an adopted source does not. Production admits no set before #898, so it answers
/// ``LocalAudioSetAdmission/none``.
public protocol LocalAudioSetProviding: Sendable {
    func admittedSet(for key: MediaKey) -> LocalAudioSetAdmission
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
    /// May perform bounded synchronous filesystem I/O (up to 128 track checks plus ancestry)
    /// and irreversibly latch storage loss. MUST be called outside ALL locks.
    public var isRevoked: Bool { revoked() }

    /// Whether `owner` is the object this binding retains (tests).
    public func retains(_ object: AnyObject) -> Bool { owner === object }

    public static func == (lhs: LocalAudioSetBinding, rhs: LocalAudioSetBinding) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
