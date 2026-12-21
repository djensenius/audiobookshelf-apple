import Foundation
import Testing

@testable import ABSDownloads

@Suite struct AudioSourceRootPathsTests {
    private func directory(_ path: String) -> URL {
        URL(filePath: path, directoryHint: .isDirectory)
    }

    private func tuple(_ home: String) throws -> AudioSourceRootPaths {
        try .ios(
            home: directory(home), support: directory(home + "/Library/Application Support"),
            caches: directory(home + "/Library/Caches"))
    }

    @Test(arguments: ["/var/mobile/Example", "/private/var/mobile/Example", "/arbitrary/generated/home"])
    func consistentTuplesAreDataNotOriginAuthority(home: String) throws {
        let paths = try tuple(home)
        let canonical = home.hasPrefix("/var/") ? "/private" + home : home
        #expect(paths.osHome.path == home)
        #expect(paths.osSupport.path == home + "/Library/Application Support")
        #expect(paths.osCaches.path == home + "/Library/Caches")
        #expect(paths.home.path == canonical)
        #expect(paths.support.path == canonical + "/Library/Application Support")
        #expect(paths.caches.path == canonical + "/Library/Caches")
        #expect(paths.acceptsDownloads(directory(home + "/Library/Application Support/Downloads")))
        #expect(paths.acceptsDownloads(directory(canonical + "/Library/Application Support/Downloads")))
    }

    @Test(arguments: 0..<8)
    func mixedTrustedOSSystemSpellingsAssociate(aliases: Int) throws {
        let homeAlias = aliases & 1 != 0
        let supportAlias = aliases & 2 != 0
        let cachesAlias = aliases & 4 != 0
        let raw = "/var/mobile/Example"
        let canonical = "/private" + raw
        let paths = try AudioSourceRootPaths.ios(
            home: directory(homeAlias ? raw : canonical),
            support: directory((supportAlias ? raw : canonical) + "/Library/Application Support"),
            caches: directory((cachesAlias ? raw : canonical) + "/Library/Caches"))
        #expect(paths.home.path == canonical)
        #expect(paths.support.path == canonical + "/Library/Application Support")
        #expect(paths.caches.path == canonical + "/Library/Caches")
        #expect(paths.acceptsDownloads(directory(canonical + "/Library/Application Support/Downloads")))
        // Actual OS directory-hint shapes, across all eight raw/canonical combinations.
        #expect(paths.acceptsDownloads(DownloadLocations(root: paths.osSupport).downloadsRoot))
        #expect(paths.acceptsDownloads(DownloadLocations(root: paths.support).downloadsRoot))
        // Only raw OS Support and canonical Support count: do not invent the reverse alias.
        #expect(paths.acceptsDownloads(directory(raw + "/Library/Application Support/Downloads")) == supportAlias)
    }

    @Test(arguments: [
        "/var/mobile/Example-sibling/Library/Application Support",
        "/var/mobile/Exampl/Library/Application Support",
        "/var/mobile/Other/Library/Application Support",
        "/var/mobile/Example/Library/Application Support-extra",
        "/var/mobile/Example/Documents/Library/Application Support",
        "/external/selected/Library/Application Support",
    ])
    func supportMustBeExactSameHomeDescendant(support: String) {
        #expect(throws: AudioSnapshotError.unsafeNamespace) {
            try AudioSourceRootPaths.ios(
                home: directory("/var/mobile/Example"), support: directory(support),
                caches: directory("/var/mobile/Example/Library/Caches"))
        }
    }

    @Test(arguments: [
        "/var/mobile/Other/Library/Caches", "/var/mobile/Example-sibling/Library/Caches",
        "/var/mobile/Example/Library/Caches-extra", "/external/selected/Library/Caches",
        "/var/mobile/Example/Library/Application Support/Caches",
    ])
    func cachesMustBeExactSameHomeDescendant(caches: String) {
        #expect(throws: AudioSnapshotError.unsafeNamespace) {
            try AudioSourceRootPaths.ios(
                home: directory("/var/mobile/Example"),
                support: directory("/var/mobile/Example/Library/Application Support"), caches: directory(caches))
        }
    }

    @Test(arguments: [
        "/var/mobile/Group Containers/generated", "/var/mobile/Shared/AppGroup/generated",
        "/var/mobile/Shared-AppGroup/generated", "/external/Group Containers/generated",
    ])
    func groupAndSharedTopologyIsRejectedAsHygieneNotAttestation(home: String) {
        #expect(throws: AudioSnapshotError.unsafeNamespace) { try tuple(home) }
    }

    @Test(arguments: [
        "relative/home", "file:///", "file://host/var/mobile/Example", "file://localhost/var/mobile/Example",
        "file:///var/mobile/Example?query", "file:///var/mobile/Example#fragment",
        "file:///var/mobile/./Example", "file:///var/mobile/../Example", "file:///var/mobile/%2e/Example",
        "file:///var/mobile/%2e%2e/Example", "file:///var/mobile/Exam%00ple",
        "file:///var//mobile/Example", "https://example.invalid/var/mobile/Example",
    ])
    func ambiguousOrNonlocalOSInputRejectsInEveryPosition(spelling: String) throws {
        let invalid = try #require(URL(string: spelling))
        let valid = try tuple("/var/mobile/Example")
        for position in 0..<3 {
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try AudioSourceRootPaths.ios(
                    home: position == 0 ? invalid : valid.osHome,
                    support: position == 1 ? invalid : valid.osSupport,
                    caches: position == 2 ? invalid : valid.osCaches)
            }
        }
    }

    @Test func emptyURLIsAbsentOrRejectedInEveryPosition() throws {
        let empty = URL(string: "")
        if let invalid = empty {
            let valid = try tuple("/var/mobile/Example")
            for position in 0..<3 {
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try AudioSourceRootPaths.ios(
                        home: position == 0 ? invalid : valid.osHome,
                        support: position == 1 ? invalid : valid.osSupport,
                        caches: position == 2 ? invalid : valid.osCaches)
                }
            }
        } else {
            #expect(empty == nil)
        }
    }

    @Test(arguments: [
        "file:///var/mobile/Example/Library/Application%20Support/Downloads?query",
        "file:///var/mobile/Example/Library/Application%20Support/Downloads#fragment",
        "file://localhost/var/mobile/Example/Library/Application%20Support/Downloads",
        "file:///var/mobile/Example/Library/Application%20Support/./Downloads",
        "file:///var/mobile/Example/Library/Application%20Support/x/../Downloads",
        "file:///var/mobile/Example/Library/Application%20Support/Down%00loads",
        "file:///var/mobile/Example/Library/Application%20Support/Downloads/child",
        "file:///var/mobile/Example/Library/Application%20Support/Downloads-extra",
        "file:///other-alias/Library/Application%20Support/Downloads",
        "file:///var/mobile/Example-sibling/Library/Application%20Support/Downloads",
    ])
    func callerSpellingIsNotResolvedOrNormalized(spelling: String) throws {
        let paths = try tuple("/var/mobile/Example")
        #expect(!paths.acceptsDownloads(try #require(URL(string: spelling))))
    }

    @Test func canonicalOnlyOSInputDoesNotAuthorizeRawCallerAlias() throws {
        let paths = try tuple("/private/var/mobile/Example")
        #expect(!paths.acceptsDownloads(directory("/var/mobile/Example/Library/Application Support/Downloads")))
        let relative = URL(string: "Downloads", relativeTo: paths.support)
        #expect(!paths.acceptsDownloads(try #require(relative)))
    }

    @Test func sameHomeAssociationUsesUTF8NotUnicodeEquivalence() throws {
        // Do not use filePath construction: it can erase the distinction before entry.
        func exactDirectory(_ encodedPath: String) throws -> URL {
            let url = try #require(URL(string: "file://" + encodedPath))
            let decoded = try #require(encodedPath.removingPercentEncoding)
            try #require(url.path(percentEncoded: true).utf8.elementsEqual(encodedPath.utf8))
            try #require(url.path(percentEncoded: false).utf8.elementsEqual(decoded.utf8))
            return url
        }
        func exactTuple(_ home: String) throws -> AudioSourceRootPaths {
            try .ios(
                home: exactDirectory(home), support: exactDirectory(home + "/Library/Application%20Support"),
                caches: exactDirectory(home + "/Library/Caches"))
        }
        let composed = "/generated/caf%C3%A9"
        let decomposed = "/generated/cafe%CC%81"
        #expect(throws: AudioSnapshotError.unsafeNamespace) {
            try AudioSourceRootPaths.ios(
                home: exactDirectory(composed),
                support: exactDirectory(decomposed + "/Library/Application%20Support"),
                caches: exactDirectory(composed + "/Library/Caches"))
        }
        #expect(try exactTuple(composed) != exactTuple(decomposed))
        let paths = try exactTuple(composed)
        #expect(paths.acceptsDownloads(try exactDirectory(composed + "/Library/Application%20Support/Downloads")))
        #expect(!paths.acceptsDownloads(try exactDirectory(decomposed + "/Library/Application%20Support/Downloads")))
    }

    @Test func retainedRawSpellingsRemainPartOfDataEquality() throws {
        let raw = try tuple("/var/mobile/Example")
        let canonical = try tuple("/private/var/mobile/Example")
        #expect(raw != canonical)
        #expect(raw == (try tuple("/var/mobile/Example")))
    }
}
