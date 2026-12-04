import ABSAppModel
import ABSCore
import ABSData
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Audiobookshelf

#if canImport(UIKit)
    import UIKit
#endif

/// The fractions trimmed, in order.
private final class TrimLog: Sendable {
    private let fractions = Mutex<[Double]>([])

    var all: [Double] { fractions.withLock { $0 } }

    func record(_ fraction: Double) { fractions.withLock { $0.append(fraction) } }
}

private struct LaunchTestCovers: DownloadedCoverLookup {
    let file: URL
    func downloadedCover(for key: ImageKey) async -> DownloadedCover? {
        DownloadedCover(fileURL: file, updatedAt: Int.max)
    }
}

@MainActor
@Suite struct ImageServicesTests {
    /// Services that record their trims in `log`. Each gets its own notification center, so a
    /// memory warning one test posts doesn't reach another's services while they run in parallel.
    private func makeServices(
        logging log: TrimLog, notifications: NotificationCenter = NotificationCenter()
    ) -> ImageServices {
        ImageServices(accounts: nil, trim: { log.record($0) }, notifications: notifications)
    }

    /// Runs `body` on a background queue, as the system delivers memory events.
    private func onBackgroundQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                body()
                continuation.resume()
            }
        }
    }

    private func waitFor(_ log: TrimLog, count: Int) async -> Bool {
        for _ in 0..<2_000 where log.all.count < count {
            try? await Task.sleep(for: .milliseconds(1))
        }
        return log.all.count == count
    }

    /// The launch pass may finish before the writer is even constructed. Only a valid shared
    /// snapshot protects its old cover; missing, malformed and non-shared snapshots protect none.
    @Test(arguments: ["shared", "missing", "malformed", "inMemory"])
    func launchMaintenanceUsesPersistedWidgetCover(_ scenario: String) async throws {
        let directory = URL.temporaryDirectory.appending(path: "ImageServicesTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "source.jpg")
        let bitmap = try #require(
            CGContext(
                data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let destination = try #require(
            CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(bitmap.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))

        let images = directory.appending(path: "Images")
        let seed = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: LaunchTestCovers(file: source), isOnline: { false })
        let server = UUID()
        let old = ImageKey(
            serverID: server, kind: .itemCover, entityID: "old", updatedAt: 1, bucket: .small,
            externalURL: URL(string: "https://example.com/cover?token=secret"))
        let other = ImageKey(serverID: server, kind: .itemCover, entityID: "other", updatedAt: 1, bucket: .small)
        let oldFile = try await seed.ensureCoverFile(for: old)
        let otherFile = try await seed.ensureCoverFile(for: other)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: oldFile.path)

        let snapshotFile = directory.appending(path: "snapshot.json")
        let snapshot = WidgetSnapshot(
            serverID: server, itemID: "old", title: "Title", author: "Author",
            currentTime: 1, duration: 10, isPlaying: false, cover: CoverLocator(old))
        if scenario == "malformed" {
            try Data("invalid".utf8).write(to: snapshotFile)
        } else if scenario != "missing" {
            try snapshot.write(to: snapshotFile)
        }
        let location: DataStack.Location = scenario == "inMemory" ? .inMemory : .appGroup
        let services = AppEnvironment.makeImageServices(
            accounts: nil, storeLocation: location, snapshotFileURL: snapshotFile,
            covers: CoverSource(directory: images, isOnline: { false }), diskLimit: 1)
        await services.waitForMaintenance()
        let writer = WidgetSnapshotWriter(
            fileURL: location == .appGroup ? snapshotFile : nil, reloader: NoWidgetReloads(),
            pipeline: location == .appGroup ? services.pipeline : nil)

        #expect(FileManager.default.fileExists(atPath: oldFile.path) == (scenario == "shared"))
        #expect(!FileManager.default.fileExists(atPath: otherFile.path))
        withExtendedLifetime(writer) {}
    }

    @Test func memoryEventsTrimFromABackgroundQueue() async {
        let log = TrimLog()
        let services = makeServices(logging: log)
        let trimmer = services.trimmer

        await onBackgroundQueue {
            trimmer.memoryWarning()
            trimmer.memoryPressure(.warning)
            trimmer.memoryPressure([.warning, .critical])
        }

        #expect(await waitFor(log, count: 3))
        #expect(log.all.sorted() == [0, 0, 0.5])
    }

    #if os(macOS)
        @Test func thePressureSourcesHandlerTrimsOffTheMainThread() async {
            let log = TrimLog()
            let services = makeServices(logging: log)
            let warning = ImageServices.memoryPressureHandler(event: { .warning }, calling: services.trimmer)
            let critical = ImageServices.memoryPressureHandler(event: { .critical }, calling: services.trimmer)
            let released = ImageServices.memoryPressureHandler(event: { nil }, calling: services.trimmer)

            await onBackgroundQueue {
                warning()
                critical()
                released()
            }

            #expect(await waitFor(log, count: 2))
            #expect(log.all.sorted() == [0, 0.5])
        }
    #endif

    #if os(iOS)
        @Test func aMemoryWarningPostedOffTheMainThreadEmptiesTheCache() async {
            let log = TrimLog()
            let notifications = NotificationCenter()
            let services = makeServices(logging: log, notifications: notifications)

            await onBackgroundQueue {
                notifications.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            }

            #expect(await waitFor(log, count: 1))
            #expect(log.all == [0])
            withExtendedLifetime(services) {}
        }

        @Test func enteringTheBackgroundKeepsAQuarter() async {
            let log = TrimLog()
            let services = makeServices(logging: log)

            services.didEnterBackground()

            #expect(await waitFor(log, count: 1))
            #expect(log.all == [0.25])
        }
    #endif
}
