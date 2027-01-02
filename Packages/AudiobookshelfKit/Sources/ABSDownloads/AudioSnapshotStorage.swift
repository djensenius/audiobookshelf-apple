import ABSCore
import ABSData
import Darwin
import Foundation
import Synchronization

package enum AudioSnapshotError: Error, Equatable {
    case unsupportedPlatform, unsafeSource, unsafeNamespace, invalidMetadata, sourceChanged
    case trackLimitExceeded, logicalBytesLimitExceeded
    case capacityUnavailable, busy, cacheUnavailable
    case system(String, Int32)
}

/// A producer-issued immutable capture, NOT playback installation or mapping permission.
/// Retain this entire object for all lazy opens. URLs are historical after revocation; future
/// consumers must check currency at use, not reacquire by key. No public revision constructor.
package final class OwnedAudioSnapshotSet: Sendable {
    package let id: UUID
    package let key: MediaKey
    package let item: LocalLibraryItemDTO
    package let entries: [AudioSnapshotEntry]
    package let logicalBytes: Int64
    fileprivate let namespace: AudioSnapshotNamespace

    fileprivate init(id: UUID, key: MediaKey, capture: AudioSnapshotCapture, namespace: AudioSnapshotNamespace) {
        self.id = id
        self.key = key
        self.item = capture.item
        self.entries = capture.entries
        self.logicalBytes = capture.logicalBytes
        self.namespace = namespace
    }

    /// Performs bounded synchronous filesystem I/O (up to 128 track checks plus ancestry).
    /// Call outside ALL locks. Failure irreversibly revokes this namespace, including other slots.
    package var isRevoked: Bool { namespace.isRevoked(id) }
    func verifyCurrent() throws { try namespace.verifyIssued(id) }
    func protectPlayback() throws { try namespace.protectPlayback(id) }
    func abandonUnissuedProtection() { namespace.abandonUnissuedProtection(id) }
    func beginSpeech(nonce: UUID) throws { try namespace.beginSpeech(id, nonce: nonce) }
    func checkSpeech(nonce: UUID) throws { try namespace.checkSpeech(id, nonce: nonce) }
    func checkRetainedInput(nonce: UUID) throws { try namespace.checkRetainedInput(id, nonce: nonce) }
    func cancelSpeech() { namespace.cancelSpeech(id) }
    @discardableResult
    func endSpeech(nonce: UUID, running: Bool) -> Bool {
        namespace.endSpeech(id, nonce: nonce, running: running)
    }

    /// Revocation denies new use. Unissued captures unlink immediately; an exposed source requires
    /// its matching gate stop acknowledgment (or final owner release) before any reaper can unlink.
    package func revokeAndUnlink() throws { try namespace.revoke(id) }

    // No unlink/user callback here. Final namespace FD closure happens outside its mutex.
    deinit { namespace.released(id) }
}

/// Bounded immutable capture; explicit Speech issuance does not install ordinary playback.
package actor AudioSnapshotStorage {
    package static let maximumTracks = 128
    /// A conservative session-snapshot cap. Keep this unchanged until real-device memory,
    /// storage and duration behavior justify relaxing the experimental bound.
    package static let maximumLogicalBytes: Int64 = 4 * 1024 * 1024 * 1024
    private let namespace: AudioSnapshotNamespace
    private let capacity: any StorageCapacityProviding
    private let creationMode: AudioSnapshotCreationMode
    private var capturing = false

    /// Exact source origin only; ownership precedes all disposable-cache work.
    /// Native iOS attempts retain runtime origin/ACL/protection refusal; not hardware attestation.
    package init(locations: DownloadLocations) throws {
        namespace = try AudioSnapshotNamespace(locations: locations)
        capacity = VolumeStorageCapacity(locations: locations)
        creationMode = .native
    }

    /// Internal fixtures select capabilities/data, never inject a lock or trusted descriptor.
    init(
        locations: DownloadLocations, fixture: AudioSnapshotFixtureRoots,
        capacity: any StorageCapacityProviding, hooks: AudioSnapshotNamespace.Hooks = .init(),
        creationMode: AudioSnapshotCreationMode = .clone
    ) throws {
        namespace = try AudioSnapshotNamespace(locations: locations, fixture: fixture, hooks: hooks)
        self.capacity = capacity
        self.creationMode = creationMode
    }

    /// Captures through `manager`, whose gate decides whether a deletion closed the media meanwhile.
    /// Ordinary low-level capture retains its existing fixture semantics. Speech alone requires
    /// the manager's installed storage via captureForSpeech; unrelated storage is never issued.
    func capture(
        using manager: DownloadManager, key: MediaKey, serverAddress: String, serverUserID: String
    ) async throws -> OwnedAudioSnapshotSet {
        try await capture(
            using: manager, key: key, serverAddress: serverAddress, serverUserID: serverUserID, speech: nil)
    }

    func captureForSpeech(
        using manager: DownloadManager, key: MediaKey, serverAddress: String, serverUserID: String
    ) async throws -> TranscriptionInputOwner {
        guard manager.audioSets.storage === self else { throw AudioSnapshotError.unsafeNamespace }
        let speech = SpeechInputCancellation()
        let set = try await capture(
            using: manager, key: key, serverAddress: serverAddress, serverUserID: serverUserID, speech: speech)
        // Non-failing construction: later failures belong to issued abandonment or usage.
        return TranscriptionInputOwner(set: set, storage: self, cancellation: speech)
    }

    private func capture(
        using manager: DownloadManager, key: MediaKey, serverAddress: String, serverUserID: String,
        speech: SpeechInputCancellation?
    ) async throws -> OwnedAudioSnapshotSet {
        guard !capturing else { throw AudioSnapshotError.busy }
        capturing = true
        defer { capturing = false }
        // Before any suspension, like a playback start: a deletion after this invalidates the capture.
        let admission = manager.sourceGate.admit(key)
        let directory = try namespace.reserve(key: key)
        defer { namespace.finishCreating(directory) }
        do {
            // Capacity and namespace preparation occur OUTSIDE manager/store capture exclusion.
            let available: Int64
            do { available = try await capacity.availableCapacity() } catch {
                throw AudioSnapshotError.capacityUnavailable
            }
            guard available >= DownloadManager.storageHeadroom else { throw AudioSnapshotError.capacityUnavailable }
            let namespace = namespace
            switch creationMode {
            case .clone:
                // Existing bounded macOS clone path, including ordinary retained-reader behavior.
                let capture = try await manager.captureLocalAudio(
                    key: key, serverAddress: serverAddress, serverUserID: serverUserID, namespace: namespace
                ) { item in
                    try AudioSnapshotCapture.captureUnderExternalCreator(
                        item: item, key: key, namespace: namespace, directory: directory, capacity: available)
                }
                return try Self.issue(
                    capture: capture, manager: manager, admission: admission, namespace: namespace,
                    directory: directory, key: key, speech: speech)
            case .protectedCopy(let fileSystem, let makeIO):
                // Turn 1: all descriptors open under the same executor as immutable publication.
                let frozen = try await manager.captureLocalAudio(
                    key: key, serverAddress: serverAddress, serverUserID: serverUserID, namespace: namespace
                ) { item in
                    let frozen = try AudioSnapshotCapture.freeze(
                        item: item, key: key, namespace: namespace, capacity: available)
                    guard manager.sourceGate.validate(admission, files: Set(frozen.files.map(\.relativePath))) else {
                        throw AudioSnapshotError.sourceChanged
                    }
                    return frozen
                }
                defer { withExtendedLifetime(frozen) {} }
                // Turn 2: no item hold or store executor across the bounded full copy.
                let copied = try await AudioSnapshotCapture.protectedCopy(
                    frozen: frozen, namespace: namespace, directory: directory, gate: manager.sourceGate,
                    admission: admission, fileSystem: fileSystem, makeIO: makeIO)
                // Turn 3: original admission, account/pending/DTO checks and original named inodes.
                // The hold is installed before this short turn returns and the outer creator can end.
                return try await manager.captureLocalAudio(
                    key: key, serverAddress: serverAddress, serverUserID: serverUserID, namespace: namespace
                ) { item in
                    try Task.checkCancellation()
                    guard manager.sourceGate.validate(admission, files: Set(frozen.files.map(\.relativePath))) else {
                        throw AudioSnapshotError.sourceChanged
                    }
                    try frozen.verifyFinal(item: item, namespace: namespace)
                    try namespace.commitCapture(directory, files: copied.files)
                    return try Self.issue(
                        capture: copied.capture, manager: manager, admission: admission, namespace: namespace,
                        directory: directory, key: key, speech: speech)
                }
            }
        } catch {
            namespace.released(directory.id)
            namespace.finishCreating(directory)
            // A cleanup failure remains in its slot and blocks new admission; it is NOT lost
            // when the primary capture error is rethrown. retryCleanup surfaces it separately.
            try? namespace.reap()
            // A gate closure can race a metadata `busy` check, e.g. between source validation
            // and Speech-hold installation. Preserve its more actionable source-change result.
            if let snapshotError = error as? AudioSnapshotError, snapshotError == .busy,
                !manager.sourceGate.validate(admission)
            {
                throw AudioSnapshotError.sourceChanged
            }
            // Preserve cancellation and other typed errors; only disk/quota declines are capacity.
            if case AudioTrackCopyError.capacityDeclined(let code) = error,
                code == ENOSPC || code == EDQUOT
            {
                throw AudioSnapshotError.capacityUnavailable
            }
            throw error
        }
    }

    /// All fallible validation precedes the atomic Speech hold. No throw after installation.
    private nonisolated static func issue(
        capture: AudioSnapshotCapture, manager: DownloadManager, admission: LocalAudioSourceGate.Admission,
        namespace: AudioSnapshotNamespace, directory: AudioSnapshotNamespace.Directory,
        key: MediaKey, speech: SpeechInputCancellation?
    ) throws -> OwnedAudioSnapshotSet {
        try Task.checkCancellation()
        let set = OwnedAudioSnapshotSet(id: directory.id, key: key, capture: capture, namespace: namespace)
        guard manager.sourceGate.validate(admission, files: Set(set.entries.map(\.file.relativePath))) else {
            try? set.revokeAndUnlink()
            throw AudioSnapshotError.sourceChanged
        }
        try namespace.verifyIssued(directory.id)
        if let speech {
            try set.protectPlayback()
            do { try namespace.installSpeechHold(directory.id, cancellation: speech) } catch {
                set.abandonUnissuedProtection()
                throw error
            }
        }
        return set
    }

    /// Budget bookkeeping only, NOT an engine-installation receipt or account admission.
    package func promoteCandidate(_ set: OwnedAudioSnapshotSet) throws {
        guard set.namespace === namespace else { throw AudioSnapshotError.unsafeNamespace }
        try namespace.promoteCandidate(set.id)
    }
    package func retryCleanup() throws { try namespace.reap() }

    /// Whether `set` was captured into this storage's namespace.
    nonisolated package func owns(_ set: OwnedAudioSnapshotSet) -> Bool { set.namespace === namespace }

    nonisolated func revokeSlots(for closure: LocalAudioSourceGate.Closure) -> AudioSnapshotNamespace.Revocation {
        namespace.revoke(for: closure)
    }
}

/// Immutable descriptors are held until every set releases this owner. Mutable slot state is
/// protected by `state`; a unique operation token serializes filesystem mutation OUTSIDE it.
/// Source traversal/cloning retains independent owned FDs; clone facts are appended under state,
/// then checked outside it. Published captures have immutable nonempty facts and a fixed generation.
final class AudioSnapshotNamespace: @unchecked Sendable {
    /// Shared immutable FD ownership keeps unlocked validation snapshots alive during reaping.
    /// Slots are removed only while a local snapshot retains this object outside the mutex.
    final class Directory: Sendable {
        let id: UUID
        let fd: Int32
        let url: URL

        init(id: UUID, fd: Int32, url: URL) {
            self.id = id
            self.fd = fd
            self.url = url
        }

        deinit { if fd >= 0 { close(fd) } }
    }
    struct Hooks: Sendable {
        var beforeCapture: (@Sendable () async throws -> Void)? = nil
        // After freeze/open-all, before copy, outside store/item holds and every metadata lock.
        var beforeProtectedCopy: (@Sendable () async throws -> Void)? = nil
        var beforeClone: @Sendable (Int) throws -> Void = { _ in }
        var beforeRecordClone: @Sendable () throws -> Void = {}
        var verifyClone: @Sendable (Int) throws -> Void = { _ in }
        var beforeRemove: @Sendable () throws -> Void = {}
        // Internal deterministic failure seam; production always performs the real checks too.
        var beforeCurrency: @Sendable () throws -> Void = {}
        var identityRecordingError: Int32? = nil
        var ownerEvent: (@Sendable (AudioSnapshotOwnerEvent) -> Void)? = nil
    }
    /// Exact generations revoked by one closure; only its matching stop may authorize unlink.
    struct Revocation: Sendable {
        fileprivate let namespace: AudioSnapshotNamespace
        fileprivate let closure: LocalAudioSourceGate.Closure
        fileprivate let slots: Set<UUID>

        func authorizeUnlink(after stopped: LocalAudioSourceGate.StoppedClosure) {
            guard stopped.matches(closure) else { return }
            namespace.state.withLock { state in
                for id in slots { state.slots[id]?.unlinkAuthorized = true }
            }
        }
    }
    private struct SpeechHold {
        let cancellation: SpeechInputCancellation
        var running = false
    }
    private struct Slot {
        var speechHold: SpeechHold?
        var key: MediaKey?
        var directory: Directory
        var released = false
        var revoked = false
        var unlinked = false
        var unlinkAuthorized = true  // Unissued captures have no engine consumer.
        var files: [CapturedFileIdentity] = []
        // Creation seal of the ONE unsealed owned writer; retained for failed-growth cleanup.
        var unsealedFile: String?
        var creating = true
        var committed = false
        var generation = UUID()
    }
    enum CurrencyFailure: Sendable, Equatable {
        case provenLoss, unsafeMetadata, inconclusive(Int32)

        static func classify(_ error: any Error) -> Self {
            if case AudioSnapshotError.system(_, let code) = error {
                switch code {
                case ENOENT, ESTALE: return .provenLoss
                case EMFILE, ENFILE, ENOMEM, EINTR, EIO: return .inconclusive(code)
                default: return .unsafeMetadata
                }
            }
            return .unsafeMetadata
        }
    }

    private struct State {
        var slots: [UUID: Slot] = [:]
        var active: UUID?
        var cleanupFailed = false
        var operation: UUID?
        var currencyFailure: CurrencyFailure?
        var cacheUnavailable: Bool { currencyFailure != nil }
    }
    private let state = Mutex(State())
    private let root: URL
    private let rootFD: Int32
    private let sourceFD: Int32
    private let owner: AudioSnapshotOwnership
    private let roots: AudioSnapshotRoots
    private let destination: AudioSnapshotDestination
    private let locations: DownloadLocations
    let device: dev_t
    let hooks: Hooks

    init(
        locations: DownloadLocations, fixture: AudioSnapshotFixtureRoots? = nil, hooks: Hooks = .init()
    ) throws {
        #if !os(macOS) && !os(iOS)
            throw AudioSnapshotError.unsupportedPlatform
        #else
            #if os(iOS)
                // Refuse BEFORE resolving even a generated Data URL or touching any fixture path.
                guard fixture == nil, AudioSourceRoot.isNativeIOSAttemptSupported else {
                    throw AudioSnapshotError.unsupportedPlatform
                }
            #endif
            self.hooks = hooks
            self.locations = locations
            let roots = try AudioSnapshotRoots(locations: locations, fixture: fixture)
            // iOS opens relative to qualified Support, never through a raw /var alias.
            let source = try roots.openSourceDirectory(locations.downloadsRoot)
            var transferred = false
            defer { if !transferred { close(source) } }
            try roots.validateSource(locations, sourceFD: source)
            let owner = try roots.acquireOwner(observer: hooks.ownerEvent)
            // The first cache qualification/open/marker check occurs only AFTER ownership.
            let destination = try roots.openDestination()
            let root = destination.url.appending(path: roots.namespaceLeaf)
            let fd = try roots.withValidatedScope { scope in
                try owner.validate(in: scope)
                return try destination.withDescriptor(in: scope) { parent in
                    if mkdirat(parent, roots.namespaceLeaf, 0o700) != 0, errno != EEXIST {
                        throw AudioSnapshotError.system("mkdir namespace", errno)
                    }
                    let fd = openat(parent, roots.namespaceLeaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw AudioSnapshotError.system("open namespace", errno) }
                    do {
                        let info = try Self.checkDirectory(fd, privateAccess: true)
                        let cache = try Self.checkDirectory(parent)
                        let sourceInfo = try Self.checkDirectory(source)
                        guard info.st_dev == cache.st_dev, sourceInfo.st_dev == info.st_dev else {
                            throw AudioSnapshotError.system("snapshot volume identity", EXDEV)
                        }
                        try Self.verifyRoot(parent: parent, leaf: roots.namespaceLeaf, rootFD: fd)
                        do { try Self.reclaimAbandoned(root: root, rootFD: fd, hooks: hooks) } catch AudioSnapshotError
                            .unsafeNamespace
                        {
                            throw AudioSnapshotError.system("abandoned namespace policy", EINVAL)
                        }
                        try owner.validate(in: scope)
                        try destination.withDescriptor(in: scope) { currentParent in
                            try Self.verifyRoot(parent: currentParent, leaf: roots.namespaceLeaf, rootFD: fd)
                        }
                        return fd  // Independently opened owned FD, not the borrowed cache FD.
                    } catch { close(fd); throw error }
                }
            }
            self.roots = roots
            self.owner = owner
            self.destination = destination
            self.root = root
            rootFD = fd
            sourceFD = source
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                let failure = errno
                close(fd)
                throw AudioSnapshotError.system("fstat namespace", failure)
            }
            device = info.st_dev
            transferred = true
        #endif
    }

    deinit {
        owner.observeNamespaceDeinit()
        close(sourceFD)
        close(rootFD)
        // Owner/cache capabilities close only after this body, outside namespace state.
    }

    func reserve(key: MediaKey) throws -> Directory {
        try verifyCaptureSource()
        try verifyCurrency()
        try reap()
        let token = UUID()
        let id = UUID()
        let placeholder = Directory(id: id, fd: -1, url: root.appending(path: id.uuidString))
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard state.operation == nil, !state.cleanupFailed, state.slots.count < 2,
                !state.slots.values.contains(where: { $0.revoked || $0.directory.id != state.active })
            else { throw AudioSnapshotError.busy }
            state.operation = token
            state.slots[id] = Slot(key: key, directory: placeholder, released: true)
        }
        var created = false
        var fd: Int32 = -1
        do {
            guard mkdirat(rootFD, id.uuidString, 0o700) == 0 else {
                throw AudioSnapshotError.system("mkdir set", errno)
            }
            created = true
            fd = openat(rootFD, id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.system("open set", errno) }
            guard try Self.checkDirectory(fd, privateAccess: true).st_dev == device else {
                throw AudioSnapshotError.unsafeNamespace
            }
            let directory = Directory(id: id, fd: fd, url: placeholder.url)
            state.withLock { state in
                precondition(state.operation == token)
                state.slots[id]?.directory = directory
                state.slots[id]?.released = false
                state.operation = nil
            }
            withExtendedLifetime(placeholder) {}
            return directory
        } catch {
            state.withLock { state in
                precondition(state.operation == token)
                if created {
                    state.slots[id]?.directory = Directory(id: id, fd: fd, url: placeholder.url)
                    state.slots[id]?.creating = false
                } else {
                    state.slots[id] = nil
                }
                state.operation = nil
            }
            withExtendedLifetime(placeholder) {}
            throw error
        }
    }

    /// A handoff must first stop/release ALL old engine/input owners, then reap, then promote.
    /// A retained revoked old owner deliberately blocks promotion, not just new capture.
    func promoteCandidate(_ id: UUID) throws {
        try verifyCurrency(id, requireCommitted: true)
        try reap()
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard state.operation == nil, let slot = state.slots[id], !slot.revoked, !slot.released,
                state.active == nil || state.active == id
            else { throw AudioSnapshotError.busy }
            state.active = id
        }
    }

    func isRevoked(_ id: UUID) -> Bool {
        do { try verifyCurrency(id, requireCommitted: true); return false } catch { return true }
    }

    func released(_ id: UUID) {
        // Ordinary engine/source/binding retains the set. Speech independently requires its joined
        // ACK: even final set destruction must never clear that hold.
        state.withLock {
            $0.slots[id]?.released = true
            $0.slots[id]?.unlinkAuthorized = true
        }
    }

    func protectPlayback(_ id: UUID) throws {
        try verifyCurrency(id, requireCommitted: true)
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard let slot = state.slots[id], !slot.revoked, !slot.released, !slot.unlinked,
                slot.unlinkAuthorized
            else {
                throw AudioSnapshotError.busy
            }
            state.slots[id]?.unlinkAuthorized = false
        }
    }

    /// Only the unique protector whose provider insertion failed may abandon an unissued slot.
    func abandonUnissuedProtection(_ id: UUID) { state.withLock { $0.slots[id]?.unlinkAuthorized = true } }

    func installSpeechHold(_ id: UUID, cancellation: SpeechInputCancellation) throws {
        try state.withLock { state in
            guard !state.cacheUnavailable, let slot = state.slots[id], slot.creating, slot.committed,
                !slot.revoked, !slot.released, !slot.unlinked, slot.speechHold == nil
            else { throw AudioSnapshotError.busy }
            state.slots[id]?.speechHold = SpeechHold(cancellation: cancellation)
        }
    }

    func beginSpeech(_ id: UUID, nonce: UUID) throws {
        try state.withLock { state in
            guard !state.cacheUnavailable, let slot = state.slots[id], !slot.revoked, !slot.released,
                !slot.unlinked, let hold = slot.speechHold, hold.cancellation.nonce == nonce, !hold.running
            else { throw AudioSnapshotError.busy }
            state.slots[id]?.speechHold?.running = true
        }
    }

    /// Metadata only; per-group admission must not rescan the filesystem or nest locks.
    func checkSpeech(_ id: UUID, nonce: UUID) throws {
        try state.withLock { state in
            guard !state.cacheUnavailable, let slot = state.slots[id], !slot.revoked, !slot.released,
                !slot.unlinked, slot.speechHold?.cancellation.nonce == nonce
            else { throw AudioSnapshotError.busy }
        }
    }

    /// Metadata-only validity for a retained transcript source. The joined Speech hold has
    /// intentionally ended by publication, but explicit player-linking may still use the owner.
    func checkRetainedInput(_ id: UUID, nonce: UUID) throws {
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard let slot = state.slots[id], !slot.revoked, !slot.released, !slot.unlinked else {
                throw AudioSnapshotError.sourceChanged
            }
            guard slot.speechHold == nil || slot.speechHold?.cancellation.nonce == nonce else {
                throw AudioSnapshotError.busy
            }
        }
    }

    /// Running ACK is a trusted claim that the outer adapter joined ALL resources. Abandonment
    /// acknowledges only an issued use, never a running operation. Lost/wrong ACKs retain the slot.
    @discardableResult
    func endSpeech(_ id: UUID, nonce: UUID, running: Bool) -> Bool {
        let removed = state.withLock { state -> SpeechHold? in
            guard let hold = state.slots[id]?.speechHold, hold.cancellation.nonce == nonce,
                hold.running == running
            else { return nil }
            state.slots[id]?.speechHold = nil
            return hold
        }
        withExtendedLifetime(removed) {}
        return removed != nil
    }

    /// Revocation denies fresh use; it never authorizes unlink of an exposed playback source.
    func revoke(for closure: LocalAudioSourceGate.Closure) -> Revocation {
        let (revocation, signals) = state.withLock { state in
            let ids = Set(
                state.slots.filter {
                    $0.value.key.map { LocalAudioSourceGate.covers(closure.scope.key, $0) } == true
                }.keys)
            for id in ids { state.slots[id]?.revoked = true }
            return (
                Revocation(namespace: self, closure: closure, slots: ids),
                ids.compactMap { state.slots[$0]?.speechHold?.cancellation }
            )
        }
        for signal in signals { signal.request() }
        return revocation
    }

    func cancelSpeech(_ id: UUID) {
        let signal = state.withLock { state in
            state.slots[id]?.revoked = true
            return state.slots[id]?.speechHold?.cancellation
        }
        signal?.request()
    }

    func revoke(_ id: UUID) throws {
        cancelSpeech(id)
        try reap()
    }

    func reap() throws {
        let token = UUID()
        try state.withLock { state in
            guard state.operation == nil else { throw AudioSnapshotError.busy }
            state.operation = token
        }
        do {
            while let slot = state.withLock({ state in
                state.slots.values.first {
                    !$0.creating && $0.speechHold == nil && $0.unlinkAuthorized
                        && ($0.released || $0.revoked) && (!$0.unlinked || $0.released)
                }
            }) {
                // No hooks, filesystem calls, FD closes or consumer destruction under state.
                if !slot.unlinked {
                    // Loss never grants unlink authority. This branch still requires the original
                    // gate ACK/final release; replacement roots are never traversed.
                    try Self.remove(
                        directory: slot.directory, files: slot.files, unsealedFile: slot.unsealedFile,
                        rootFD: rootFD, hooks: hooks)
                }
                state.withLock { state in
                    precondition(state.operation == token)
                    let id = slot.directory.id
                    state.slots[id]?.unlinked = true
                    if state.slots[id]?.released == true {
                        state.slots[id] = nil
                        if state.active == id { state.active = nil }
                    }
                }
                withExtendedLifetime(slot) {}
            }
            state.withLock { state in
                precondition(state.operation == token)
                state.cleanupFailed = false
                state.operation = nil
            }
        } catch {
            state.withLock { state in
                precondition(state.operation == token)
                state.cleanupFailed = true
                state.operation = nil
            }
            throw error
        }
    }

    private static func verifyRoot(parent: Int32, leaf: String, rootFD: Int32) throws {
        let pinned = try checkDirectory(rootFD, privateAccess: true)
        let cache = try checkDirectory(parent)
        var named = stat()
        guard fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw AudioSnapshotError.system("stat namespace", errno)
        }
        guard named.st_dev == pinned.st_dev, named.st_ino == pinned.st_ino,
            named.st_mode == pinned.st_mode, pinned.st_dev == cache.st_dev
        else { throw AudioSnapshotError.unsafeNamespace }
    }

    private static func reclaimAbandoned(root: URL, rootFD: Int32, hooks: Hooks) throws {
        let scan = openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw AudioSnapshotError.system("open cleanup listing", errno) }
        guard let stream = fdopendir(scan) else { close(scan); throw AudioSnapshotError.unsafeNamespace }
        defer { closedir(stream) }
        var directories: [(Directory, [CapturedFileIdentity])] = []
        // Preflight EVERY set before any unlink. Unknown names never become deletion authority.
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw AudioSnapshotError.system("read cleanup listing", errno) }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard directories.count < 2, let id = UUID(uuidString: name), id.uuidString == name else {
                throw AudioSnapshotError.unsafeNamespace
            }
            let fd = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.unsafeNamespace }
            let directory = Directory(id: id, fd: fd, url: root.appending(path: name))
            guard try namedSetExists(directory, rootFD: rootFD),
                try checkDirectory(fd, privateAccess: true).st_dev == checkDirectory(rootFD, privateAccess: true).st_dev
            else { throw AudioSnapshotError.unsafeNamespace }
            var files: [CapturedFileIdentity] = []
            for name in try knownFiles(in: fd) {
                let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw AudioSnapshotError.unsafeNamespace }
                defer { close(file) }
                let info = try checkFile(file)
                var named = stat()
                guard fstatat(fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                    CapturedFileIdentity(name: name, info: info).matches(named),
                    info.st_dev == (try checkDirectory(fd, privateAccess: true)).st_dev
                else { throw AudioSnapshotError.unsafeNamespace }
                files.append(CapturedFileIdentity(name: name, info: info))
            }
            directories.append((directory, files))
        }
        for (directory, files) in directories {
            try remove(directory: directory, files: files, rootFD: rootFD, hooks: hooks)
        }
    }

    /// Enumerate before deleting anything, refusing unknown names and oversized namespaces.
    static func knownFiles(in fd: Int32) throws -> [String] {
        let scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw AudioSnapshotError.system("open set listing", errno) }
        guard let stream = fdopendir(scan) else {
            close(scan)
            throw AudioSnapshotError.system("open set stream", errno)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw AudioSnapshotError.system("read set listing", errno) }
                return names
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard names.count < AudioSnapshotStorage.maximumTracks, let index = Int(name),
                (0..<AudioSnapshotStorage.maximumTracks).contains(index), String(index) == name
            else { throw AudioSnapshotError.unsafeNamespace }
            names.append(name)
        }
    }

    private static func namedSetExists(_ directory: Directory, rootFD: Int32) throws -> Bool {
        var named = stat()
        guard fstatat(rootFD, directory.id.uuidString, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw AudioSnapshotError.system("stat cleanup set", errno)
        }
        // A provisional directory that could not be opened has no proven ownership: preserve it.
        guard directory.fd >= 0 else { throw AudioSnapshotError.unsafeNamespace }
        let pinned = try checkDirectory(directory.fd, privateAccess: true)
        guard named.st_dev == pinned.st_dev, named.st_ino == pinned.st_ino,
            named.st_mode == pinned.st_mode, named.st_uid == pinned.st_uid
        else { throw AudioSnapshotError.unsafeNamespace }
        return true
    }

    private static func remove(
        directory: Directory, files: [CapturedFileIdentity], unsealedFile: String? = nil,
        rootFD: Int32, hooks: Hooks
    ) throws {
        try hooks.beforeRemove()
        guard try namedSetExists(directory, rootFD: rootFD) else { return }
        let names = try knownFiles(in: directory.fd)
        let expected = Dictionary(uniqueKeysWithValues: files.map { ($0.name, $0) })
        guard names.allSatisfy({ expected[$0] != nil }) else { throw AudioSnapshotError.unsafeNamespace }
        for file in files {
            var info = stat()
            if fstatat(directory.fd, file.name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw AudioSnapshotError.system("stat cleanup clone", errno)
            }
            let owned = file.name == unsealedFile ? file.matchesOwnedInode(info) : file.matches(info)
            guard owned, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                info.st_nlink == 1
            else { throw AudioSnapshotError.unsafeNamespace }
            guard unlinkat(directory.fd, file.name, 0) == 0 else {
                if errno == ENOENT { continue }
                throw AudioSnapshotError.system("unlink clone", errno)
            }
        }
        // Recheck immediately before rmdir: never remove an empty same-name foreign replacement.
        guard try namedSetExists(directory, rootFD: rootFD) else { return }
        if unlinkat(rootFD, directory.id.uuidString, AT_REMOVEDIR) != 0, errno != ENOENT {
            throw AudioSnapshotError.system("remove set", errno)
        }
    }

    func verifySourceRoot(_ url: URL) throws {
        let fd = try roots.openSourceDirectory(url)
        defer { close(fd) }
        var actual = stat()
        var expected = stat()
        guard fstat(fd, &actual) == 0, fstat(sourceFD, &expected) == 0,
            actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino
        else { throw AudioSnapshotError.unsafeSource }
    }

    private func verifyCaptureSource() throws {
        // Source loss rejects this capture only. Issued clones deliberately outlive Downloads.
        // Keep these original source errors outside the terminal snapshot-currency catch.
        do {
            try verifySourceRoot(locations.downloadsRoot)
            try roots.validateSource(locations, sourceFD: sourceFD)
        } catch {
            let sourceError = error
            // validate(locations:) also checks ancestry. Independently establish snapshot
            // currency once, without feeding the source error into its latch/classifier.
            // A generation-only busy result does not rewrite the original source error.
            do { try verifyCurrency() } catch AudioSnapshotError.busy {}
            throw sourceError
        }
    }

    func verifyDestination(_ directory: Directory) throws {
        try verifyCaptureSource()
        try verifyCurrency(directory.id)
    }

    /// Completion runs after capture's source/clone FDs close, including every throwing path.
    func finishCreating(_ directory: Directory) {
        state.withLock { $0.slots[directory.id]?.creating = false }
    }

    /// Record immediately after fstat, including provisional captures that later fail validation.
    /// Unrecorded/unknown names are preserved by cleanup, never guessed to be ours.
    func recordClone(_ file: CapturedFileIdentity, in directory: Directory) throws {
        try record(file, in: directory, unsealed: false)
    }

    func recordWriter(_ file: CapturedFileIdentity, in directory: Directory) throws {
        try record(file, in: directory, unsealed: true)
    }

    private func record(_ file: CapturedFileIdentity, in directory: Directory, unsealed: Bool) throws {
        try hooks.beforeRecordClone()
        if let code = hooks.identityRecordingError {
            throw AudioSnapshotError.system("record clone identity", code)
        }
        try state.withLock { state in
            guard let slot = state.slots[directory.id], slot.creating, !slot.committed,
                slot.unsealedFile == nil, slot.files.count < AudioSnapshotStorage.maximumTracks,
                file.name == String(slot.files.count)
            else { throw AudioSnapshotError.busy }
            state.slots[directory.id]?.files.append(file)
            state.slots[directory.id]?.unsealedFile = unsealed ? file.name : nil
            state.slots[directory.id]?.generation = UUID()
            // Even a concurrent latch must retain ownership facts for this just-created file.
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
        }
    }

    /// Metadata only, safe between copy chunks. No filesystem/callback/gate work under state.
    func checkCreating(_ directory: Directory) throws {
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard let slot = state.slots[directory.id], slot.creating,
                !slot.revoked, !slot.released, !slot.unlinked, !slot.committed
            else { throw AudioSnapshotError.sourceChanged }
        }
    }

    /// Writer.finish has closed its FD and validated final identity, length and protection.
    /// Replace creation facts before another leaf or any size-sensitive commit/currency check.
    func sealWriter(_ sealed: CapturedFileIdentity, in directory: Directory) throws {
        try state.withLock { state in
            guard let slot = state.slots[directory.id], slot.creating, !slot.committed,
                slot.unsealedFile == sealed.name, let creation = slot.files.last,
                creation.name == sealed.name, creation.device == sealed.device,
                creation.inode == sealed.inode, creation.mode == sealed.mode,
                creation.owner == sealed.owner, creation.links == sealed.links, sealed.size > 0
            else { throw AudioSnapshotError.busy }
            state.slots[directory.id]?.files[slot.files.count - 1] = sealed
            state.slots[directory.id]?.unsealedFile = nil
            state.slots[directory.id]?.generation = UUID()
            guard !state.cacheUnavailable, !slot.revoked, !slot.released else { throw AudioSnapshotError.busy }
        }
    }

    func verifyIssued(_ id: UUID) throws { try verifyCurrency(id, requireCommitted: true) }

    func commitCapture(_ directory: Directory, files: [CapturedFileIdentity]) throws {
        try verifyDestination(directory)
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard let slot = state.slots[directory.id], !slot.revoked, !slot.released,
                !slot.committed, slot.unsealedFile == nil,
                !files.isEmpty, files.count <= AudioSnapshotStorage.maximumTracks,
                slot.files == files
            else { throw AudioSnapshotError.busy }
            state.slots[directory.id]?.committed = true
            state.slots[directory.id]?.generation = UUID()
        }
        try verifyCurrency(directory.id, requireCommitted: true)
    }

    /// Inconclusive errors are deliberately terminal too. Repaired paths or same-manager
    /// installation cannot resurrect an observed input authority. Never call under any lock.
    private func verifyCurrency(_ id: UUID? = nil, requireCommitted: Bool = false) throws {
        let slots = try state.withLock { state -> [Slot] in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            if let id {
                guard let slot = state.slots[id], !slot.revoked, !slot.released, !slot.unlinked,
                    !requireCommitted || (slot.committed && !slot.files.isEmpty)
                else { throw AudioSnapshotError.busy }
                return [slot]
            }
            return state.slots.values.filter { !$0.revoked && !$0.released && !$0.unlinked }
        }
        var checkingSlot: UUID?
        do {
            try hooks.beforeCurrency()
            try roots.withValidatedScope { scope in
                try owner.validate(in: scope)
                try destination.withDescriptor(in: scope) { parent in
                    try Self.verifyRoot(parent: parent, leaf: roots.namespaceLeaf, rootFD: rootFD)
                    guard try Self.checkDirectory(rootFD, privateAccess: true).st_dev == device else {
                        throw AudioSnapshotError.unsafeNamespace
                    }
                }
            }
            for slot in slots {
                checkingSlot = slot.directory.id
                guard try Self.namedSetExists(slot.directory, rootFD: rootFD) else {
                    throw AudioSnapshotError.unsafeNamespace
                }
                for file in slot.files {
                    // Only the creating writer may grow. Cleanup uses the same exact inode
                    // facts after a failure; committed/ordinary leaves ALWAYS compare size.
                    let growing = slot.creating && slot.unsealedFile == file.name
                    func matches(_ info: stat) -> Bool {
                        growing ? file.matchesOwnedInode(info) : file.matches(info)
                    }
                    var named = stat()
                    guard fstatat(slot.directory.fd, file.name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw AudioSnapshotError.system("stat current clone", errno)
                    }
                    guard matches(named) else { throw AudioSnapshotError.unsafeNamespace }
                    let clone = openat(
                        slot.directory.fd, file.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard clone >= 0 else { throw AudioSnapshotError.system("open current clone", errno) }
                    defer { close(clone) }
                    let pinned = try Self.checkFile(clone)  // Includes the current extended ACL.
                    guard matches(pinned) else { throw AudioSnapshotError.unsafeNamespace }
                    var after = stat()
                    guard fstatat(slot.directory.fd, file.name, &after, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw AudioSnapshotError.system("restat current clone", errno)
                    }
                    guard matches(after) else { throw AudioSnapshotError.unsafeNamespace }
                }
            }
        } catch {
            let (unavailable, signals) = state.withLock { state -> (Bool, [SpeechInputCancellation]) in
                // Ignore a track/set observation invalidated by deliberate concurrent cleanup.
                // Root/owner failure always latches. Appending clone facts cannot invalidate a
                // failed observation of earlier immutable facts; success needs an exact generation.
                if let checkingSlot {
                    guard let slot = state.slots[checkingSlot], !slot.revoked, !slot.released, !slot.unlinked
                    else { return (state.cacheUnavailable, []) }
                }
                state.currencyFailure = CurrencyFailure.classify(error)
                for id in Array(state.slots.keys) { state.slots[id]?.revoked = true }
                return (true, state.slots.values.compactMap { $0.speechHold?.cancellation })
            }
            for signal in signals { signal.request() }
            throw unavailable ? AudioSnapshotError.cacheUnavailable : AudioSnapshotError.busy
        }
        try state.withLock { state in
            guard !state.cacheUnavailable else { throw AudioSnapshotError.cacheUnavailable }
            guard
                slots.allSatisfy({ snapshot in
                    state.slots[snapshot.directory.id].map {
                        $0.generation == snapshot.generation && !$0.revoked && !$0.released && !$0.unlinked
                    } == true
                })
            else { throw AudioSnapshotError.busy }
        }
    }

    func openSource(_ path: String) throws -> Int32 {
        let components = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !components.isEmpty,
            components.allSatisfy({
                !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46]) && !$0.contains(0)
            })
        else {
            throw AudioSnapshotError.unsafeSource
        }
        var directory = dup(sourceFD)
        guard directory >= 0 else { throw AudioSnapshotError.system("dup root", errno) }
        defer { close(directory) }
        for component in components.dropLast() {
            let fd = openat(
                directory, String(decoding: component, as: UTF8.self), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.unsafeSource }
            close(directory)
            directory = fd
            _ = try Self.checkDirectory(fd)
        }
        let fd = openat(
            directory, String(decoding: components.last!, as: UTF8.self), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        guard fd >= 0 else { throw AudioSnapshotError.unsafeSource }
        return fd
    }

    static func openDirectory(_ url: URL, searchOnly: Bool = false) throws -> Int32 {
        guard url.isFileURL, url.query == nil, url.fragment == nil, url.host == nil || url.host == "",
            !url.path.utf8.contains(0), url.path.hasPrefix("/")
        else { throw AudioSnapshotError.system("directory URL policy", EINVAL) }
        guard
            url.path.utf8.split(separator: UInt8(ascii: "/")).allSatisfy({
                !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46])
            })
        else { throw AudioSnapshotError.unsafeNamespace }
        // One kernel traversal rejects symlinks anywhere, without opening ancestor contents.
        // Both flags are public in supported macOS/iOS SDKs. Search-only ancestors
        // permit relative descent and metadata checks without reading their contents.
        let access = searchOnly ? O_SEARCH : O_RDONLY
        let fd = open(url.path, access | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSnapshotError.system("open directory", errno) }
        do {
            _ = try checkDirectory(fd)
            return fd
        } catch { close(fd); throw error }
    }

    @discardableResult static func checkDirectory(_ fd: Int32, privateAccess: Bool = false) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AudioSnapshotError.system("fstat directory", errno) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw AudioSnapshotError.system("directory owner or write policy", EACCES)
        }
        guard !privateAccess || info.st_mode & 0o777 == 0o700 else {
            throw AudioSnapshotError.system("private directory access policy", EACCES)
        }
        try checkACL(fd)
        return info
    }

    static func checkFile(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7022 == 0
        else { throw AudioSnapshotError.unsafeSource }
        try checkACL(fd)
        return info
    }

    enum ACLObservation {
        case missing(error: Int32)
        case firstEntry(result: Int32, error: Int32)
    }

    /// Observation policy only, not a filesystem substitute or capability constructor.
    static func requireEmptyACL(_ observation: ACLObservation) throws {
        switch observation {
        case .missing(let error):
            if error == ENOENT { return }
            // Intentionally changes macOS unsupported-volume errors from unsafe to unsupported.
            // UNIX03 Darwin has distinct ENOTSUP (45) and EOPNOTSUPP (102).
            if error == ENOTSUP || error == EOPNOTSUPP || error == ENOSYS {
                throw AudioSnapshotError.unsupportedPlatform
            }
        case .firstEntry(let result, let error):
            if result == -1 && error == EINVAL { return }
        }
        throw AudioSnapshotError.unsafeSource
    }

    private static func checkACL(_ fd: Int32) throws {
        #if os(macOS) || os(iOS)
            try requireEmptyACL(observeACL(fd))
        #else
            throw AudioSnapshotError.unsupportedPlatform
        #endif
    }

    #if os(macOS) || os(iOS)
        private static func observeACL(_ fd: Int32) -> ACLObservation {
            errno = 0
            let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
            let queryError = errno
            guard let acl else { return .missing(error: queryError) }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            errno = 0
            let result = acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
            let entryError = errno
            return .firstEntry(result: result, error: entryError)
        }
    #endif
}
