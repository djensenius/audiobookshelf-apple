import Foundation

/// OS-directory association DATA only. Even a consistent supplied tuple conveys no authority.
/// Only the private origin factory may pair fresh OS values with descriptor-owned eligibility.
struct AudioSourceRootPaths: Sendable, Equatable {
    let osHome: URL
    let osSupport: URL
    let osCaches: URL
    let home: URL
    let support: URL
    let caches: URL

    static func ios(home: URL, support: URL, caches: URL) throws -> Self {
        let canonicalHome = try canonicalOSDirectory(home)
        let canonicalSupport = try canonicalOSDirectory(support)
        let canonicalCaches = try canonicalOSDirectory(caches)
        guard
            equal(canonicalSupport, canonicalHome.appending(path: "Library/Application Support")),
            equal(canonicalCaches, canonicalHome.appending(path: "Library/Caches"))
        else { throw AudioSnapshotError.unsafeNamespace }
        return Self(
            osHome: home, osSupport: support, osCaches: caches,
            home: canonicalHome, support: canonicalSupport, caches: canonicalCaches)
    }

    func acceptsDownloads(_ url: URL) -> Bool {
        guard (try? Self.directoryPath(url)) != nil else { return false }
        return Self.equal(url, osSupport.appending(path: "Downloads"))
            || Self.equal(url, support.appending(path: "Downloads"))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        equal(lhs.osHome, rhs.osHome) && equal(lhs.osSupport, rhs.osSupport)
            && equal(lhs.osCaches, rhs.osCaches) && equal(lhs.home, rhs.home)
            && equal(lhs.support, rhs.support) && equal(lhs.caches, rhs.caches)
    }

    /// This spelling map is ONLY for trusted OS inputs, never caller-selected paths.
    private static func canonicalOSDirectory(_ url: URL) throws -> URL {
        let path = try directoryPath(url)
        let components = path.split(separator: "/")
        // Hygiene, not sandbox attestation. The installed native-app OS sandbox is assumed.
        guard !components.contains("Group Containers"), !components.contains("Shared"),
            !components.contains("AppGroup"), !components.contains("Shared-AppGroup")
        else { throw AudioSnapshotError.unsafeNamespace }
        let canonical = path.hasPrefix("/var/") ? "/private" + path : path
        // A filePath initializer can change Unicode bytes to the filesystem spelling.
        var directoryComponents = URLComponents()
        directoryComponents.scheme = "file"
        directoryComponents.path = canonical == "/" ? canonical : canonical + "/"
        guard let directory = directoryComponents.url else { throw AudioSnapshotError.unsafeNamespace }
        return directory
    }

    private static func directoryPath(_ url: URL) throws -> String {
        guard url.baseURL == nil, url.isFileURL,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.host == nil || components.host == "",
            components.user == nil, components.password == nil, components.port == nil,
            components.query == nil, components.fragment == nil,
            let raw = components.percentEncodedPath.removingPercentEncoding,
            raw.hasPrefix("/"), !raw.utf8.contains(0)
        else { throw AudioSnapshotError.unsafeNamespace }
        let parts = raw.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard parts.count > 1,
            parts.dropFirst().dropLast(raw.hasSuffix("/") ? 1 : 0).allSatisfy({
                !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46])
            })
        else { throw AudioSnapshotError.unsafeNamespace }
        // Compare the validated decoded bytes, ignoring only a directory's final slash.
        return raw.hasSuffix("/") && raw != "/" ? String(raw.dropLast()) : raw
    }

    private static func equal(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = try? directoryPath(lhs), let right = try? directoryPath(rhs) else { return false }
        return left.utf8.elementsEqual(right.utf8)
    }
}
