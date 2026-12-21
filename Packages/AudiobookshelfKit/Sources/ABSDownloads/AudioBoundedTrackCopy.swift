import Darwin
import Dispatch

/// Synchronous syscall seam. Descriptors and buffers are borrowed only for each invocation.
struct AudioTrackCopyIO {
    var read: (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
    var write: (Int32, UnsafeRawPointer, Int, off_t) -> Int = { pwrite($0, $1, $2, $3) }
}

/// Descriptor-only mechanism; not a capacity reservation, source lease or fallback policy.
/// Never call inside LocalItemStore.captureLocalAudio's perform closure, a holdingItem body,
/// on the store executor or on MainActor. Admission cannot interrupt a blocked syscall.
enum AudioBoundedTrackCopy {
    static let bufferSize = 256 * 1024

    static func copy(
        source: Int32, destination: Int32, length: Int64,
        io: AudioTrackCopyIO = .init(), admit: () throws -> Void
    ) throws {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard length >= 0, off_t(exactly: length) != nil else { throw AudioTrackCopyError.invalidLength }
        var input = stat()
        var output = stat()
        guard fstat(source, &input) == 0 else { throw AudioTrackCopyError.system("stat copy source", errno) }
        guard fstat(destination, &output) == 0 else {
            throw AudioTrackCopyError.system("stat copy destination", errno)
        }
        guard input.st_mode & S_IFMT == S_IFREG, input.st_size == length,
            output.st_mode & S_IFMT == S_IFREG, output.st_size == 0
        else { throw AudioTrackCopyError.unsafeFile }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: MemoryLayout<UInt64>.alignment)
        defer { buffer.deallocate() }
        var offset: Int64 = 0
        while offset < length {
            let requested = Int(min(Int64(bufferSize), length - offset))
            let count = try operation(admit: admit) { io.read(source, buffer, requested, off_t(offset)) }
            guard count <= requested else { throw AudioTrackCopyError.invalidLength }
            guard count > 0 else { throw AudioTrackCopyError.unexpectedEOF }
            let next = try advanced(offset, by: count)
            guard next <= length else { throw AudioTrackCopyError.invalidLength }
            var written = 0
            while written < count {
                let position = try advanced(offset, by: written)
                let remaining = count - written
                let progress = try operation(admit: admit) {
                    io.write(destination, UnsafeRawPointer(buffer.advanced(by: written)), remaining, off_t(position))
                }
                guard progress <= remaining else { throw AudioTrackCopyError.invalidLength }
                guard progress > 0 else { throw AudioTrackCopyError.noProgress }
                written += progress
            }
            offset = next
        }
        // Use the same allocation for the extra-byte probe, including the zero-length case.
        let extra = try operation(admit: admit) { io.read(source, buffer, 1, off_t(length)) }
        guard extra == 0 else { throw AudioTrackCopyError.sourceGrew }
    }

    static func advanced(_ offset: Int64, by count: Int) throws -> Int64 {
        guard offset >= 0, count >= 0, let amount = Int64(exactly: count) else {
            throw AudioTrackCopyError.invalidLength
        }
        let (next, overflow) = offset.addingReportingOverflow(amount)
        guard !overflow, off_t(exactly: next) != nil else { throw AudioTrackCopyError.invalidLength }
        return next
    }

    private static func operation(admit: () throws -> Void, body: () -> Int) throws -> Int {
        while true {
            // Also runs before every partial operation and every EINTR retry.
            try admit()
            let result = body()
            if result >= 0 { return result }
            let failure = errno
            if failure == EINTR { continue }
            if failure == ENOSPC || failure == EDQUOT || failure == EFBIG {
                throw AudioTrackCopyError.capacityDeclined(failure)
            }
            throw AudioTrackCopyError.system("copy I/O", failure)
        }
    }
}
