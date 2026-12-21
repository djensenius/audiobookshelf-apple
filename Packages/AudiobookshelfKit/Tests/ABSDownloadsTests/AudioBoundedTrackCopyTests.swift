import Darwin
import Foundation
import Testing

@testable import ABSDownloads

#if os(macOS)
    @Suite(.timeLimit(.minutes(1))) struct AudioBoundedTrackCopyTests {
        private enum Denied: Error { case admission }

        private final class Files {
            let root: URL
            let source: Int32
            let destination: Int32
            let bytes: Data

            init(length: Int = 600_000) throws {
                root = FileManager.default.temporaryDirectory.appending(path: "bounded-copy-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                bytes = Data((0..<length).map { UInt8($0 % 251) })
                let input = root.appending(path: "source")
                let output = root.appending(path: "destination")
                try bytes.write(to: input)
                try Data().write(to: output)
                source = open(input.path, O_RDWR | O_CLOEXEC)
                destination = open(output.path, O_RDWR | O_CLOEXEC)
                try #require(source >= 0 && destination >= 0)
            }

            deinit {
                close(source)
                close(destination)
                try? FileManager.default.removeItem(at: root)
            }

            func copy(io: AudioTrackCopyIO = .init(), admit: () throws -> Void = {}) throws {
                try AudioBoundedTrackCopy.copy(
                    source: source, destination: destination, length: Int64(bytes.count), io: io, admit: admit)
            }

            func output() throws -> Data {
                try Data(contentsOf: root.appending(path: "destination"))
            }
        }

        @Test func partialOperationsAndEINTRCopyExactBytesWithoutMovingSharedOffsets() throws {
            let files = try Files()
            try #require(lseek(files.source, 7, SEEK_SET) == 7)
            try #require(lseek(files.destination, 11, SEEK_SET) == 11)
            var reads = 0
            var writes = 0
            var admissions = 0
            let io = AudioTrackCopyIO(
                read: { fd, buffer, count, offset in
                    reads += 1
                    if reads == 1 { errno = EINTR; return -1 }
                    return pread(fd, buffer, min(count, 70_001), offset)
                },
                write: { fd, buffer, count, offset in
                    writes += 1
                    if writes == 1 { errno = EINTR; return -1 }
                    return pwrite(fd, buffer, min(count, 17_003), offset)
                })
            try files.copy(io: io) { admissions += 1 }
            #expect(try files.output() == files.bytes)
            #expect(admissions == reads + writes)
            #expect(lseek(files.source, 0, SEEK_CUR) == 7)
            #expect(lseek(files.destination, 0, SEEK_CUR) == 11)
            #expect(fcntl(files.source, F_GETFD) >= 0)
            #expect(fcntl(files.destination, F_GETFD) >= 0)
        }

        @Test func oneStableAllocationAcrossChunksAndGrowthProbe() throws {
            let files = try Files()
            var base: UnsafeMutableRawPointer?
            var requests: [Int] = []
            var readOffsets: [off_t] = []
            var writeOffsets: [off_t] = []
            let io = AudioTrackCopyIO(
                read: { fd, buffer, count, offset in
                    if let base { #expect(buffer == base) } else { base = buffer }
                    requests.append(count)
                    readOffsets.append(offset)
                    return pread(fd, buffer, count, offset)
                },
                write: { fd, buffer, count, offset in
                    #expect(buffer == UnsafeRawPointer(base!))
                    writeOffsets.append(offset)
                    return pwrite(fd, buffer, count, offset)
                })
            try files.copy(io: io)
            #expect(requests == [262_144, 262_144, 75_712, 1])
            #expect(readOffsets == [0, 262_144, 524_288, 600_000])
            #expect(writeOffsets == [0, 262_144, 524_288])
            #expect(try files.output() == files.bytes)
        }

        @Test(arguments: ["zero-read", "zero-write", "early-eof", "growth"])
        func zeroProgressEOFAndGrowthDecline(_ kind: String) throws {
            let files = try Files(length: 10)
            var reads = 0
            let io = AudioTrackCopyIO(
                read: { fd, buffer, count, offset in
                    reads += 1
                    if kind == "zero-read" { return 0 }
                    if kind == "early-eof", reads == 1 { _ = ftruncate(fd, 0) }
                    if kind == "growth", offset == 10 {
                        var byte: UInt8 = 9
                        _ = pwrite(fd, &byte, 1, 10)
                    }
                    return pread(fd, buffer, count, offset)
                },
                write: { fd, buffer, count, offset in
                    if kind == "zero-write" { return 0 }
                    return pwrite(fd, buffer, count, offset)
                })
            let expected: AudioTrackCopyError =
                kind == "growth"
                ? .sourceGrew
                : (kind == "zero-write" ? .noProgress : .unexpectedEOF)
            #expect(throws: expected) { try files.copy(io: io) }
            #expect(try files.output().count == (kind == "growth" ? 10 : 0))
            #expect(fcntl(files.source, F_GETFD) >= 0 && fcntl(files.destination, F_GETFD) >= 0)
        }

        @Test func initialAdmissionDenialPerformsNoIOOrPayloadWrite() throws {
            let files = try Files()
            var calls = 0
            let io = AudioTrackCopyIO(
                read: { _, _, _, _ in
                    calls += 1; return 0
                },
                write: { _, _, _, _ in
                    calls += 1; return 0
                })
            #expect(throws: Denied.self) { try files.copy(io: io) { throw Denied.admission } }
            #expect(calls == 0)
            #expect(try files.output().isEmpty)
        }

        @Test(arguments: ["chunk", "partial-write", "eintr"])
        func revokedAdmissionStopsBeforeNextOperation(_ kind: String) throws {
            let files = try Files()
            var revoked = false
            var calls = 0
            var callsAtRevocation = 0
            let io = AudioTrackCopyIO(
                read: { fd, buffer, count, offset in
                    calls += 1
                    if kind == "eintr" {
                        revoked = true
                        callsAtRevocation = calls
                        errno = EINTR
                        return -1
                    }
                    return pread(fd, buffer, count, offset)
                },
                write: { fd, buffer, count, offset in
                    calls += 1
                    let result = pwrite(fd, buffer, kind == "partial-write" ? 3 : count, offset)
                    revoked = true
                    callsAtRevocation = calls
                    return result
                })
            #expect(throws: Denied.self) {
                try files.copy(io: io) { if revoked { throw Denied.admission } }
            }
            #expect(calls == callsAtRevocation)
            let expected = kind == "eintr" ? 0 : (kind == "partial-write" ? 3 : 262_144)
            #expect(try files.output() == files.bytes.prefix(expected))
        }

        @Test(arguments: [ENOSPC, EDQUOT, EFBIG]) func quotaErrorsAreTypedAndKeepPartialLeaf(_ code: Int32) throws {
            let files = try Files(length: 10)
            var writes = 0
            let io = AudioTrackCopyIO(write: { fd, buffer, count, offset in
                writes += 1
                if writes == 1 { return pwrite(fd, buffer, min(count, 3), offset) }
                errno = code
                return -1
            })
            #expect(throws: AudioTrackCopyError.capacityDeclined(code)) { try files.copy(io: io) }
            #expect(try files.output() == files.bytes.prefix(3))
            #expect(fcntl(files.destination, F_GETFD) >= 0)
        }

        @Test func arithmeticOverflowAndInvalidLengthsDecline() throws {
            #expect(throws: AudioTrackCopyError.invalidLength) { try AudioBoundedTrackCopy.advanced(.max, by: 1) }
            #expect(throws: AudioTrackCopyError.invalidLength) { try AudioBoundedTrackCopy.advanced(0, by: -1) }
            #expect(throws: AudioTrackCopyError.invalidLength) { try AudioBoundedTrackCopy.advanced(-1, by: 1) }
            let files = try Files(length: 1)
            #expect(throws: AudioTrackCopyError.invalidLength) {
                try AudioBoundedTrackCopy.copy(source: files.source, destination: files.destination, length: -1) {}
            }
            #expect(try files.output().isEmpty)
        }

        @Test func nonemptyDestinationAndMismatchedSourceDeclineBeforeAdmission() throws {
            let files = try Files(length: 1)
            var admissions = 0
            #expect(throws: AudioTrackCopyError.unsafeFile) {
                try AudioBoundedTrackCopy.copy(source: files.source, destination: files.destination, length: 2) {
                    admissions += 1
                }
            }
            var byte: UInt8 = 1
            try #require(pwrite(files.destination, &byte, 1, 0) == 1)
            #expect(throws: AudioTrackCopyError.unsafeFile) { try files.copy { admissions += 1 } }
            #expect(admissions == 0)
        }

        @Test func nonregularDescriptorsDeclineBeforeIO() throws {
            let files = try Files(length: 0)
            let directory = open(files.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(directory >= 0)
            defer { close(directory) }
            var operations = 0
            let io = AudioTrackCopyIO(
                read: { _, _, _, _ in
                    operations += 1; return 0
                },
                write: { _, _, _, _ in
                    operations += 1; return 0
                })
            #expect(throws: AudioTrackCopyError.unsafeFile) {
                try AudioBoundedTrackCopy.copy(
                    source: directory, destination: files.destination, length: 0, io: io
                ) {}
            }
            #expect(throws: AudioTrackCopyError.unsafeFile) {
                try AudioBoundedTrackCopy.copy(
                    source: files.source, destination: directory, length: 0, io: io
                ) {}
            }
            #expect(operations == 0)
        }

        @Test func emptySourceStillChecksAdmissionAndProbesGrowth() throws {
            let files = try Files(length: 0)
            var admissions = 0
            try files.copy { admissions += 1 }
            #expect(admissions == 1)
            #expect(try files.output().isEmpty)
        }
    }
#endif
