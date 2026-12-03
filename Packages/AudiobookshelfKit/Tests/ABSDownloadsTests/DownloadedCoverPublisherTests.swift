import ABSAPI
import Foundation
import Testing

@testable import ABSData
@testable import ABSDownloads

@Suite(.timeLimit(.minutes(1))) struct DownloadedCoverPublisherTests {
    private let old = Data("old-cover".utf8)
    private let new = Data("complete-new-cover".utf8)

    /// Force the copy path regardless of the machine's volume layout. At each partial-copy
    /// boundary readers still see either the entire old file or no destination.
    @Test(arguments: [false, true])
    func crossVolumeStagingDoesNotPublishPartialBytes(replacing: Bool) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "incoming")
        let destination = root.appending(path: "media/cover.jpg")
        try new.write(to: source)
        if replacing { try old.write(to: destination) }
        let publisher = DownloadedCoverPublisher(stage: { [old, new] source, staged in
            let directory = staged.deletingLastPathComponent()
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            #expect(directory.deletingLastPathComponent() == destination.deletingLastPathComponent())
            try Data(new.prefix(3)).write(to: staged)
            #expect((try? Data(contentsOf: destination)) == (replacing ? old : nil))
            try new.write(to: staged)
            #expect((try? Data(contentsOf: destination)) == (replacing ? old : nil))
            try FileManager.default.removeItem(at: source)
        })

        try publisher.publish(at: source, to: destination)

        #expect(try Data(contentsOf: destination) == new)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        try expectOnlyDestination(in: destination.deletingLastPathComponent(), exists: true)
        #if os(iOS)
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            #expect(attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test(arguments: [false, true], [false, true])
    func failedStagingOrCommitPreservesDestinationAndCleansUp(replacing: Bool, failCommit: Bool) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "incoming")
        let destination = root.appending(path: "media/cover.jpg")
        try new.write(to: source)
        if replacing { try old.write(to: destination) }
        let publisher = DownloadedCoverPublisher(
            stage: { [new] _, staged in
                try (failCommit ? new : Data(new.prefix(3))).write(to: staged)
                if !failCommit { throw POSIXError(.ENOSPC) }
            },
            commit: { _, _ in throw POSIXError(.ENOSPC) })

        do {
            try publisher.publish(at: source, to: destination)
            Issue.record("Expected publication to fail")
        } catch {
            #expect(DownloadLocations.isOutOfSpace(error))
        }

        #expect((try? Data(contentsOf: destination)) == (replacing ? old : nil))
        try expectOnlyDestination(in: destination.deletingLastPathComponent(), exists: replacing)
    }

    @Test func openDescriptorsKeepTheirBytesAcrossReplacementAndDeletion() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "media/cover.jpg")
        let source = root.appending(path: "incoming")
        try old.write(to: destination)
        try new.write(to: source)
        let oldReader = try FileHandle(forReadingFrom: destination)
        defer { try? oldReader.close() }

        try DownloadedCoverPublisher().publish(at: source, to: destination)
        let newReader = try FileHandle(forReadingFrom: destination)
        defer { try? newReader.close() }
        #expect(try oldReader.readToEnd() == old)
        #expect(try newReader.readToEnd() == new)

        try FileManager.default.removeItem(at: destination)
        try oldReader.seek(toOffset: 0)
        try newReader.seek(toOffset: 0)
        #expect(try oldReader.readToEnd() == old)
        #expect(try newReader.readToEnd() == new)
        try expectOnlyDestination(in: destination.deletingLastPathComponent(), exists: false)
    }

    /// Exercise the actual rename failure rather than just the injected failure seam.
    @Test func renameFailureDoesNotRemoveAnExistingDirectory() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "incoming")
        let destination = root.appending(path: "media/cover.jpg")
        try new.write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let existing = destination.appending(path: "keep")
        try old.write(to: existing)

        #expect(throws: (any Error).self) {
            try DownloadedCoverPublisher().publish(at: source, to: destination)
        }

        #expect(try Data(contentsOf: existing) == old)
        try expectOnlyDestination(in: destination.deletingLastPathComponent(), exists: true)
    }

    /// Both session types must route an explicit cover target through the publisher, even
    /// before record finalization (a cover-only record without an item is discarded).
    enum Session: CaseIterable, Sendable {
        case newBackground, newForeground, adoptedBackground
    }

    @Test(arguments: Session.allCases, [false, true])
    func enginePublishesCoversInForegroundAndBackground(session: Session, failCommit: Bool) async throws {
        let foreground = session == .newForeground
        let restored = session == .adoptedBackground
        let gate = StubGate()
        defer { gate.open() }
        let harness = try await DownloadHarness(customHeaders: foreground ? ["X-Test": "cover"] : [:]) {
            [new] _ in
            if restored { return .status(200, body: new, contentType: "image/jpeg", gate: gate) }
            return .status(200, body: new, contentType: "image/jpeg")
        }
        let destination = harness.fileURL("li_1/cover.jpg")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if failCommit {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        }
        let original = failCommit ? destination.appending(path: "keep") : destination
        try old.write(to: original)
        let reader = try FileHandle(forReadingFrom: original)
        defer { try? reader.close() }
        let partID = UUID()
        _ = try await harness.store.upsertRecord(
            DownloadRecordDTO(
                key: MediaKey(serverConnectionID: harness.connectionID, libraryItemId: "li_1"),
                mediaType: .podcast, title: "Show", relativeDirectory: "li_1",
                media: LocalMediaSnapshot(metadata: .init(title: "Show")),
                parts: [
                    DownloadPartDTO(
                        id: partID, kind: .cover, serverPath: DownloadRequests.coverPath(itemID: "li_1", updatedAt: 0),
                        filename: "cover.jpg", mimeType: "image/jpeg", expectedBytes: 0, bytesWritten: 0,
                        destinationRelativePath: "li_1/cover.jpg", state: .queued)
                ]))
        let base = harness.base
        let engine = harness.makeEngine(
            retryPolicy: .init(baseDelay: .zero, maxDelay: .zero, maxRetries: 0),
            hasForegroundSession: foreground,
            prepare: { stub in
                if restored {
                    let url = URL(string: base + DownloadRequests.coverPath(itemID: "li_1", updatedAt: 0))!
                    stub.leaveTask(URLRequest(url: url), description: partID.uuidString)
                }
            })
        if restored {
            #expect(await engine.attachSurvivingTransfers())
            gate.open()
        } else {
            await engine.start(partIDs: [partID])
        }
        if failCommit {
            let update = await engine.next { if case .partFailed = $0 { true } else { false } }
            guard case .partFailed(partID, _, let code, _, let willRetry) = update else {
                Issue.record("Expected cover publication failure")
                return
            }
            #expect(code == .fileSystem)
            #expect(!willRetry)
            #expect(try Data(contentsOf: original) == old)
        } else {
            let update = await engine.next { if case .recordDiscarded = $0 { true } else { false } }
            guard case .recordDiscarded(let record) = update else {
                Issue.record("Expected discarded cover-only record")
                return
            }
            #expect(record.parts.map(\.state) == [.completed])
            #expect(try Data(contentsOf: destination) == new)
        }
        #expect(try reader.readToEnd() == old)
        try expectOnlyDestination(in: destination.deletingLastPathComponent(), exists: true)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root.appending(path: "media"), withIntermediateDirectories: true)
        return root
    }

    private func expectOnlyDestination(in parent: URL, exists: Bool) throws {
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
                == (exists ? ["cover.jpg"] : []))
    }
}
