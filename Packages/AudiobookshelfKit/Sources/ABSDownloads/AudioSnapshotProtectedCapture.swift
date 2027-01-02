import ABSData
import Foundation

/// Internal algorithm selection, not a public source capability or clone-error fallback.
/// Native iOS selects Class-C protected full copy only after runtime origin qualification.
enum AudioSnapshotCreationMode: Sendable {
    case clone
    case protectedCopy(
        any AudioProtectedTrackFileSystem & Sendable,
        io: @Sendable () -> AudioTrackCopyIO = { .init() })

    static var native: Self {
        #if os(iOS) && !targetEnvironment(macCatalyst)
            .protectedCopy(FoundationAudioProtectedTrackFileSystem())
        #else
            .clone
        #endif
    }
}

extension AudioSnapshotCapture {
    /// Explicit concurrent executor: never the store executor, storage actor or MainActor.
    /// The outer storage operation retains every source FD and the creator until final issuance.
    @concurrent static func protectedCopy(
        frozen: FrozenAudioSnapshotSources, namespace: AudioSnapshotNamespace,
        directory: AudioSnapshotNamespace.Directory, gate: LocalAudioSourceGate,
        admission: LocalAudioSourceGate.Admission,
        fileSystem: any AudioProtectedTrackFileSystem & Sendable,
        makeIO: @Sendable () -> AudioTrackCopyIO
    ) async throws -> (capture: AudioSnapshotCapture, files: [CapturedFileIdentity]) {
        let paths = Set(frozen.files.map(\.relativePath))
        func checkAdmission() throws {
            try Task.checkCancellation()
            try namespace.checkCreating(directory)
            guard gate.validate(admission, files: paths) else { throw AudioSnapshotError.sourceChanged }
        }
        // Test-only suspension after ALL FDs open; outside store/item holds and all locks.
        if let barrier = namespace.hooks.beforeProtectedCopy { try await barrier() }
        try checkAdmission()
        var entries: [AudioSnapshotEntry] = []
        var sealed: [CapturedFileIdentity] = []
        for index in frozen.tracks.indices {
            try checkAdmission()
            // No active writer now: previous leaves have already been resealed.
            try namespace.verifyDestination(directory)
            let writer = try AudioProtectedTrackCopy.create(
                parentFD: directory.fd, parentURL: directory.url, device: namespace.device,
                leaf: index, fileSystem: fileSystem,
                record: { try namespace.recordWriter($0, in: directory) })
            try AudioBoundedTrackCopy.copy(
                source: frozen.descriptors[index], destination: writer.descriptor,
                length: frozen.lengths[index], io: makeIO(), admit: checkAdmission)
            let identity = try writer.finish(length: frozen.lengths[index])
            try namespace.sealWriter(identity, in: directory)
            sealed.append(identity)
            entries.append(
                AudioSnapshotEntry(
                    sourceIndex: index, track: frozen.tracks[index], file: frozen.files[index],
                    url: directory.url.appending(path: String(index)), byteLength: frozen.lengths[index]))
        }
        try checkAdmission()
        return (
            AudioSnapshotCapture(item: frozen.item, entries: entries, logicalBytes: frozen.logicalBytes), sealed
        )
    }
}
