import ABSCore
import ABSData
import Darwin
import Foundation
import Testing

@testable import ABSDownloads
@testable import Audiobookshelf

#if os(macOS)
    import func CoreServices.CSBackupIsItemExcluded
    import func CoreServices.CSBackupSetItemExcluded

    @MainActor
    @Suite(.serialized, .timeLimit(.minutes(1)))
    struct AudioSourceRootCompositionTests {
        /// Failure to qualify the actual signed test host is an unresolved gate, NOT a skip/pass.
        /// Only the fresh marked child is mutated; personal Downloads/store are never opened.
        @Test func exactOriginChildBuildsIsolatedStackAndUnsupportedProbeKeepsOrdinaryManager() async throws {
            let origin = try AudioSourceRoot.testOrigin()
            let child = try origin.makeTestChild()
            defer {
                do { try child.removeTestChild() } catch {
                    Issue.record(error, "Test child cleanup refused or failed")
                }
            }
            let root = child.url
            let suite = "AudioSourceRootCompositionTests." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            #expect(FileManager.default.fileExists(atPath: root.appending(path: ".audio-source-test-root").path))
            let locations = DownloadLocations(root: root)
            try child.validate(locations: locations)
            let parentFD = try AudioSnapshotNamespace.openDirectory(root)
            defer { close(parentFD) }
            let sourceFD = try AudioSnapshotNamespace.openDirectory(locations.downloadsRoot)
            defer { close(sourceFD) }
            try child.validateNamespaceDescriptors(parentFD: parentFD, sourceFD: sourceFD)
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try child.validateNamespaceDescriptors(parentFD: sourceFD, sourceFD: sourceFD)
            }
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try child.validateNamespaceDescriptors(parentFD: parentFD, sourceFD: parentFD)
            }
            let environment = AppEnvironment(
                settings: AppSettings(defaults: defaults), storeLocation: .inMemory,
                keychain: ConnectTestKeychain(), downloadsRoot: root,
                makeDownloadSession: { URLSession(configuration: .ephemeral, delegate: $0, delegateQueue: nil) },
                makeForegroundDownloadSession: nil, realtime: false)
            let stack = try #require(environment.downloads)
            await stack.lifecycle.launch().value
            let manager = stack.manager
            let localItems = stack.localItems
            let gate = manager.sourceGate
            // Even a legitimate marked child cannot be smuggled through the production factory.
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try stack.qualifyAudioSourceRoot() }
            #expect(environment.downloads?.manager === manager)
            #expect(environment.downloads?.localItems === localItems)
            #expect(environment.downloads?.manager.sourceGate === gate)
            #expect(manager.audioSets.storage == nil)
            #expect(try await localItems.allItems().isEmpty)
            // This internal test-only route is descriptor-derived, not a production URL override.
            let readbackFailure = AudioSnapshotError.system("backup exclusion readback", ENOTSUP)
            var storage: AudioSnapshotStorage?
            do {
                storage = try AudioSnapshotStorage(locations: locations, qualifiedRoot: child)
            } catch let error as AudioSnapshotError where error == readbackFailure {
                // Diagnostic only: record evidence for the unresolved gate, then rethrow the same failure.
                let report = BackupReadbackDiagnostic.report(child: root, childFD: parentFD)
                Issue.record(Comment(rawValue: report))
                throw error
            }
            weak var releasedStorage = storage
            #expect(manager.audioSets.storage == nil)
            let namespace = root.appending(path: "AudioSourceSets")
            #expect(try FileManager.default.contentsOfDirectory(atPath: namespace.path) == [".owner"])
            #expect(try namespace.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            #expect(throws: AudioSnapshotError.busy) {
                try AudioSnapshotStorage(locations: locations, qualifiedRoot: child)
            }
            try await storage?.retryCleanup()
            storage = nil
            try #require(releasedStorage == nil)
            try child.validate(locations: locations)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try child.makeTestChild() }
            // Zero capture directories above is fixture evidence, not production-admission proof.
            // Refuse cleanup with a missing original marker; restore only this generated fixture.
            let marker = root.appending(path: ".audio-source-test-root")
            let preservedMarker = root.appending(path: ".preserved-test-marker")
            try FileManager.default.moveItem(at: marker, to: preservedMarker)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try child.removeTestChild() }
            #expect(FileManager.default.fileExists(atPath: preservedMarker.path))
            try FileManager.default.moveItem(at: preservedMarker, to: marker)
            let renamed = root.deletingLastPathComponent().appending(path: root.lastPathComponent + ".renamed")
            try FileManager.default.moveItem(at: root, to: renamed)
            #expect(throws: AudioSnapshotError.system("open directory", ENOENT)) { try child.removeTestChild() }
            #expect(FileManager.default.fileExists(atPath: renamed.appending(path: ".audio-source-test-root").path))
            try FileManager.default.moveItem(at: renamed, to: root)
        }
    }

    /// Generated empty controls only. Neither effective ancestor state nor private metadata is acceptance.
    private enum BackupReadbackDiagnostic {
        private struct Control {
            let parent: Int32
            let fd: Int32
            let name: String
            let identity: stat
            let url: URL
        }

        static func report(child: URL, childFD: Int32) -> String {
            var lines = ["backup-setter-comparison: diagnostic only; original failure retained"]
            for label in ["F", "C"] {
                guard let control = makeControl(parent: child, parentFD: dup(childFD), label: label, lines: &lines)
                else { continue }
                defer { lines.append("\(label) cleanup=\(remove(control))") }
                guard matches(control) else {
                    lines.append("\(label) category=changed")
                    continue
                }
                lines.append("\(label) before \(snapshot(control.url))")
                guard matches(control) else {
                    lines.append("\(label) category=changed")
                    continue
                }
                let status: String
                if label == "F" {
                    do {
                        var url = URL(filePath: control.url.path)
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try url.setResourceValues(values)
                        status = "ok"
                    } catch { status = "error(\((error as NSError).code))" }
                } else {
                    status = "osStatus(\(CSBackupSetItemExcluded(control.url as CFURL, true, false)))"
                }
                lines.append("\(label) set=\(status)")
                guard matches(control) else {
                    lines.append("\(label) category=changed")
                    continue
                }
                lines.append("\(label) after \(snapshot(control.url))")
                lines.append("\(label) attribute \(attribute(control))")
            }
            // Only fixed vocabulary and bounded integers are emitted; both controls fit below this cap.
            return String(lines.joined(separator: "\n").prefix(3500))
        }

        /// Owns the duplicate parent descriptor on every path; no existing name is reused.
        private static func makeControl(
            parent: URL, parentFD: Int32, label: String, lines: inout [String]
        ) -> Control? {
            guard parentFD >= 0 else {
                lines.append("\(label) create=error(\(errno)) cleanup=notCreated")
                return nil
            }
            var retained = false
            defer { if !retained { close(parentFD) } }
            let name = "AudioSourceBackupProbe-" + UUID().uuidString
            guard mkdirat(parentFD, name, 0o700) == 0 else {
                lines.append("\(label) create=error(\(errno)) cleanup=notCreated")
                return nil
            }
            var identity = stat()
            guard fstatat(parentFD, name, &identity, AT_SYMLINK_NOFOLLOW) == 0,
                identity.st_mode & S_IFMT == S_IFDIR, identity.st_uid == geteuid(),
                identity.st_mode & 0o7777 == 0o700
            else {
                lines.append("\(label) create=changed cleanup=refusedIdentity")
                return nil
            }
            let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let control = Control(
                parent: parentFD, fd: fd, name: name, identity: identity, url: parent.appending(path: name))
            guard fd >= 0, matches(control) else {
                lines.append("\(label) create=error cleanup=\(remove(control))")
                retained = true  // remove consumed both descriptors, including the parent.
                return nil
            }
            retained = true
            lines.append("\(label) create=ok")
            return control
        }

        private static func matches(_ control: Control) -> Bool {
            var pinned = stat()
            return fstat(control.fd, &pinned) == 0
                && pinned.st_dev == control.identity.st_dev && pinned.st_ino == control.identity.st_ino
                && namedIdentityMatches(control)
        }

        private static func namedIdentityMatches(_ control: Control) -> Bool {
            var named = stat()
            return fstatat(control.parent, control.name, &named, AT_SYMLINK_NOFOLLOW) == 0
                && named.st_dev == control.identity.st_dev && named.st_ino == control.identity.st_ino
        }

        private static func remove(_ control: Control) -> String {
            defer {
                if control.fd >= 0 { close(control.fd) }
                close(control.parent)
            }
            guard namedIdentityMatches(control) else { return "refusedIdentity" }
            return unlinkat(control.parent, control.name, AT_REMOVEDIR) == 0 ? "ok" : "error(\(errno))"
        }

        private static func snapshot(_ url: URL) -> String {
            let foundation: String
            do {
                let value = try URL(filePath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
                foundation = value.isExcludedFromBackup.map { $0 ? "true" : "false" } ?? "nil"
            } catch { foundation = "error(\((error as NSError).code))" }
            var byPath: DarwinBoolean = false
            let effective = CSBackupIsItemExcluded(URL(filePath: url.path) as CFURL, &byPath)
            return "foundation=\(foundation) csEffectiveWithAncestors=\(effective) csByPath=\(byPath.boolValue)"
        }

        private static func attribute(_ control: Control) -> String {
            guard matches(control) else { return "length=unknown format=unknown category=changed" }
            let name = "com.apple.metadata:com_apple_backup_excludeItem"
            let size = fgetxattr(control.fd, name, nil, 0, 0, 0)
            guard size >= 0 else {
                return "length=unknown format=unknown category=\(errno == ENOATTR ? "missing" : "error(\(errno))")"
            }
            guard size <= 256 else { return "length=\(size) format=unknown category=overLimit" }
            var data = Data(count: size)
            let count = data.withUnsafeMutableBytes { fgetxattr(control.fd, name, $0.baseAddress, size, 0, 0) }
            guard count >= 0 else { return "length=\(size) format=unknown category=error(\(errno))" }
            guard count == size, fgetxattr(control.fd, name, nil, 0, 0, 0) == size, matches(control) else {
                return "length=\(size) format=unknown category=changed"
            }
            return classify(data)
        }

        /// Historical representation classification is diagnostic only, never an exclusion predicate.
        static func classify(_ data: Data) -> String {
            let length = "length=\(data.count)"
            guard data.count <= 256 else { return "\(length) format=unknown category=overLimit" }
            var format: PropertyListSerialization.PropertyListFormat = .binary
            guard let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format)
            else {
                return "\(length) format=unknown category=invalidPlist"
            }
            let encoding = format == .binary ? "binary" : (format == .xml ? "xml" : "openStep")
            let category: String
            if let string = value as? String {
                category = string == "com.apple.backupd" ? "scalarStringEqualsAppleBackupd" : "otherScalarString"
            } else {
                category = "otherPlistType"
            }
            return "\(length) format=\(encoding) category=\(category)"
        }
    }

    @Suite struct BackupExclusionAttributeClassifierTests {
        @Test func canonicalScalar() throws {
            let data = try plist("com.apple.backupd")
            #expect(data.count == 61)
            #expect(
                BackupReadbackDiagnostic.classify(data)
                    == "length=61 format=binary category=scalarStringEqualsAppleBackupd")
        }

        @Test func otherScalar() throws {
            let data = try PropertyListSerialization.data(fromPropertyList: "other", format: .xml, options: 0)
            #expect(
                BackupReadbackDiagnostic.classify(data)
                    == "length=\(data.count) format=xml category=otherScalarString")
        }

        @Test func dictionary() throws {
            let data = try plist(["key": true])
            #expect(
                BackupReadbackDiagnostic.classify(data)
                    == "length=\(data.count) format=binary category=otherPlistType")
        }

        @Test func malformed() {
            #expect(
                BackupReadbackDiagnostic.classify(Data([0, 1, 2]))
                    == "length=3 format=unknown category=invalidPlist")
        }

        @Test func truncated() throws {
            let data = Data(try plist("com.apple.backupd").dropLast())
            #expect(
                BackupReadbackDiagnostic.classify(data)
                    == "length=\(data.count) format=unknown category=invalidPlist")
        }

        @Test func over256() {
            #expect(
                BackupReadbackDiagnostic.classify(Data(repeating: 0, count: 257))
                    == "length=257 format=unknown category=overLimit")
        }

        private func plist(_ value: Any) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
    }
#endif
