import ABSCore
import ABSData
import Darwin
import Foundation
import Testing

import func CoreServices.CSBackupIsItemExcluded

@testable import ABSDownloads
@testable import Audiobookshelf

#if os(macOS)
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
                let failedNamespace = root.appending(path: "AudioSourceSets")
                let report = await BackupReadbackDiagnostic.report(
                    namespace: failedNamespace, child: root, childFD: parentFD)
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

    /// Diagnostic only: not proof, not a fallback and not production policy. It touches only the generated
    /// namespace and fresh probe directories it creates in the marked test child (through a dup of the test's
    /// pinned FD) and in the OS-provided temporary directory of this already sandbox-qualified process. The
    /// temporary directory is a diagnostic control only, never a root candidate. It reports fixed labels,
    /// Bool?/NSError domain+code, counts and lengths: no paths or values. Flag lines come first; the optional
    /// xattr section is last and size-bounded so a CI comment cut cannot drop the set, flag or cleanup lines.
    @MainActor
    private enum BackupReadbackDiagnostic {
        private struct Control {
            let label: String
            let parent: Int32
            let name: String
            let identity: stat
            let url: URL
        }

        static func report(namespace: URL, child: URL, childFD: Int32) async -> String {
            var lines = ["backup-readback-diagnostic v2: diagnostic only, not proof, not a fallback"]
            var controls: [Control] = []
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            let childParent = dup(childFD)
            if let control = makeControl("childProbe", parentFD: childParent, parent: child, lines: &lines) {
                controls.append(control)
            }
            let temporaryParent = open(temporary.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if let control = makeControl("tempProbe", parentFD: temporaryParent, parent: temporary, lines: &lines) {
                controls.append(control)
            }
            let subjects = [(label: "namespace", url: namespace)] + controls.map { (label: $0.label, url: $0.url) }
            for control in controls { lines.append("\(control.label) set=\(setFlag(control.url))") }
            lines += snapshot("t0", subjects)
            try? await Task.sleep(for: .seconds(1))
            lines += snapshot("t+1s", subjects)
            lines.append("namespace repeatedSet=\(setFlag(namespace))")
            lines += snapshot("afterRepeatedSet", subjects)
            let attributes = subjects.map { "xattr \($0.label): \(xattrSummary($0.url.path))" }
            for control in controls { lines.append("\(control.label) cleanup=\(remove(control))") }
            var text = lines.joined(separator: "\n")
            var omitted = 0
            for line in attributes {
                if text.utf8.count + line.utf8.count < 3600 { text += "\n" + line } else { omitted += 1 }
            }
            return text + "\nxattrLinesOmitted=\(omitted) (reportBytesBeforeFooter=\(text.utf8.count))"
        }

        /// `parentFD` is owned by this call: it is stored in the control or closed on every failure path.
        private static func makeControl(
            _ label: String, parentFD: Int32, parent: URL, lines: inout [String]
        ) -> Control? {
            guard parentFD >= 0 else {
                lines.append("\(label) create=failed(open parent errno \(errno))")
                return nil
            }
            let name = "AudioSourceBackupProbe-" + UUID().uuidString
            guard mkdirat(parentFD, name, 0o700) == 0 else {
                lines.append("\(label) create=failed(mkdir errno \(errno))")
                close(parentFD)
                return nil
            }
            var identity = stat()
            guard fstatat(parentFD, name, &identity, AT_SYMLINK_NOFOLLOW) == 0,
                identity.st_mode & S_IFMT == S_IFDIR
            else {
                _ = unlinkat(parentFD, name, AT_REMOVEDIR)  // The fresh UUID name was created exclusively above.
                lines.append("\(label) create=failed(identity)")
                close(parentFD)
                return nil
            }
            return Control(
                label: label, parent: parentFD, name: name, identity: identity, url: parent.appending(path: name))
        }

        private static func remove(_ control: Control) -> String {
            defer { close(control.parent) }
            var current = stat()
            guard fstatat(control.parent, control.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                current.st_dev == control.identity.st_dev, current.st_ino == control.identity.st_ino
            else { return "not-removed(identity mismatch or missing)" }
            return unlinkat(control.parent, control.name, AT_REMOVEDIR) == 0 ? "ok" : "failed(errno \(errno))"
        }

        private static func failure(_ error: Error) -> String {
            let nsError = error as NSError  // Domain and code only: Foundation messages can carry paths.
            return "err(\(nsError.domain):\(nsError.code))"
        }

        private static func setFlag(_ url: URL) -> String {
            var target = URL(filePath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do {
                try target.setResourceValues(values)
                return "ok"
            } catch { return failure(error) }
        }

        private static func value(_ url: URL) -> String {
            do {
                let flag = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
                return flag.map { $0 ? "true" : "false" } ?? "nil"
            } catch { return failure(error) }
        }

        private static func snapshot(_ stage: String, _ subjects: [(label: String, url: URL)]) -> [String] {
            subjects.map { subject in
                let path = subject.url.path
                let plain = URL(filePath: path)
                var byPath: DarwinBoolean = false
                // Public CoreServices query: effective state including ancestors, comparison data only.
                let effective = CSBackupIsItemExcluded(plain as CFURL, &byPath)
                return "\(stage) \(subject.label): plain=\(value(plain))"
                    + " dirHint=\(value(URL(filePath: path, directoryHint: .isDirectory)))"
                    + " resolved=\(value(plain.resolvingSymlinksInPath()))"
                    + " csEffectiveWithAncestors=\(effective) csByPath=\(byPath.boolValue)"
            }
        }

        /// Names and value lengths only, capped at 4 KiB of names, 32 names and 128 bytes per name.
        private static func xattrSummary(_ path: String) -> String {
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return "open-failed(errno \(errno))" }
            defer { close(fd) }
            let size = flistxattr(fd, nil, 0, 0)
            guard size >= 0 else { return "list-failed(errno \(errno))" }
            guard size <= 4096 else { return "list-over-4KiB" }
            var buffer = [CChar](repeating: 0, count: size)
            guard size == 0 || flistxattr(fd, &buffer, size, 0) == size else { return "list-changed-or-failed" }
            let names = buffer.split(separator: 0).map { slice in
                String(decoding: slice.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            let shown = names.prefix(32).map { name in
                name.utf8.count <= 128 ? "\(name):\(fgetxattr(fd, name, nil, 0, 0, 0))" : "name-over-128"
            }
            return "count=\(names.count) listBytes=\(size) [\(shown.joined(separator: ","))]"
        }
    }
#endif
