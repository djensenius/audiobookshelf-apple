import Foundation

@testable import ABSDownloads

/// Snapshot-only generated mirror. No source/cache capability or caller-minted owner is created.
struct AudioSnapshotFixtureLayout: Sendable {
    let container: URL
    let data: URL
    let library: URL
    let support: URL
    let caches: URL
    let scratch: URL
    var ownershipAnchor: URL { support.appending(path: "ownership") }
    var owner: URL { ownershipAnchor.appending(path: ".owner") }
    var namespace: URL { caches.appending(path: "AudioSourceSets-v2") }
    var legacyV1: URL { support.appending(path: "AudioSourceSets") }
    var roots: AudioSnapshotFixtureRoots { .structuralFixture(dataDirectory: data) }

    init(container: URL) throws {
        self.container = container
        data = container.appending(path: "Data")
        library = data.appending(path: "Library")
        support = library.appending(path: "Application Support")
        caches = library.appending(path: "Caches")
        scratch = container.appending(path: "scratch")
        for directory in [data, library, support, caches, scratch] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }
}
