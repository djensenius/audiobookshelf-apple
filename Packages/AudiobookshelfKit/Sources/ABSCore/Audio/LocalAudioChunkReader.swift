import AVFoundation
import Foundation

/// One decoded, non-interleaved Int16 chunk. Offsets count frames in the decoded file,
/// not playback timeline seconds or compressed packets.
public struct LocalAudioChunk: Sendable {
    public let frameOffset: Int64
    public let sampleRate: Double
    public let channels: [[Int16]]

    public var frameCount: Int { channels.first?.count ?? 0 }
}

public enum LocalAudioChunkReaderError: Error, Equatable {
    case nonLocalURL
    case invalidChunkSize
    case unsupportedFormat
    case invalidPosition
    case bufferAllocationFailed
    case prematureEnd
    case unusableAfterReadError
}

/// A synchronous, pull-based reader for local mono or stereo linear PCM and AAC files.
///
/// The caller must keep the file stable and accessible for this reader's lifetime: this
/// type does not acquire a download lease or prevent replacement/deletion. Each call
/// decodes at most `chunkFrames` frames into planar Int16 at the file's native sample
/// rate and channel count. It does not resample or downmix. Only output per call is
/// bounded; caller retention and AVFoundation's internal buffering are not bounded here.
///
/// This object is deliberately non-Sendable. Use it from one isolation domain and do
/// not call it concurrently. Cancellation is checked before each synchronous read;
/// a read already in progress cannot be interrupted. A successful read is returned even
/// if cancellation occurs during it, so decoded frames are not silently discarded.
///
/// Decoded frame offsets are not guaranteed to match AVPlayer time, particularly for
/// compressed files with priming, padding, or edits. Format conversion for speech
/// modules, privacy/consent, and actual transcription are separate work. Other codecs,
/// streaming, DRM, and all variants of WAV or AAC are not guaranteed to work.
public final class LocalAudioChunkReader {
    /// Bounds each returned chunk to at most 65,536 frames per channel.
    public static let maximumChunkFrames = 65_536

    public let sampleRate: Double
    public let channelCount: Int
    public let totalFrames: Int64
    public private(set) var nextFrameOffset: Int64 = 0

    private let file: any LocalAudioChunkInput
    private let chunkFrames: AVAudioFrameCount
    private var failed = false

    public convenience init(url: URL, chunkFrames: Int) throws {
        guard url.isFileURL else { throw LocalAudioChunkReaderError.nonLocalURL }
        guard (1...Self.maximumChunkFrames).contains(chunkFrames) else {
            throw LocalAudioChunkReaderError.invalidChunkSize
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        try self.init(file: file, chunkFrames: chunkFrames)
    }

    // The small input boundary also permits deterministic read-error and cancellation tests.
    init(file: any LocalAudioChunkInput, chunkFrames: Int) throws {
        guard (1...Self.maximumChunkFrames).contains(chunkFrames) else {
            throw LocalAudioChunkReaderError.invalidChunkSize
        }
        let source = file.fileFormat
        let processing = file.processingFormat
        let formatID = source.streamDescription.pointee.mFormatID
        guard (formatID == kAudioFormatLinearPCM || formatID == kAudioFormatMPEG4AAC),
            source.sampleRate.isFinite, source.sampleRate > 0,
            (1...2).contains(source.channelCount),
            processing.sampleRate == source.sampleRate,
            processing.channelCount == source.channelCount,
            processing.commonFormat == .pcmFormatInt16, !processing.isInterleaved,
            file.length >= 0
        else {
            throw LocalAudioChunkReaderError.unsupportedFormat
        }
        guard file.framePosition == 0 else { throw LocalAudioChunkReaderError.invalidPosition }
        self.file = file
        self.chunkFrames = AVAudioFrameCount(chunkFrames)
        sampleRate = source.sampleRate
        channelCount = Int(source.channelCount)
        totalFrames = file.length
    }

    /// Returns nil only after all declared decoded frames have been returned.
    /// Read errors make this reader unusable because the source position may have changed.
    public func next() throws -> LocalAudioChunk? {
        try Task.checkCancellation()
        guard !failed else { throw LocalAudioChunkReaderError.unusableAfterReadError }
        guard file.framePosition == nextFrameOffset else {
            failed = true
            throw LocalAudioChunkReaderError.invalidPosition
        }
        guard nextFrameOffset < totalFrames else { return nil }
        let count = AVAudioFrameCount(min(Int64(chunkFrames), totalFrames - nextFrameOffset))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
            throw LocalAudioChunkReaderError.bufferAllocationFailed
        }
        do {
            try file.read(into: buffer, frameCount: count)
        } catch {
            failed = true
            let nsError = error as NSError
            if nsError.domain == NSOSStatusErrorDomain && nsError.code == -39 {
                throw LocalAudioChunkReaderError.prematureEnd
            }
            throw error
        }
        let readFrames = Int64(buffer.frameLength)
        guard readFrames > 0 else {
            failed = true
            throw LocalAudioChunkReaderError.prematureEnd
        }
        guard readFrames <= Int64(count), file.framePosition == nextFrameOffset + readFrames,
            let data = buffer.int16ChannelData
        else {
            failed = true
            throw LocalAudioChunkReaderError.invalidPosition
        }
        let channels = (0..<channelCount).map {
            Array(UnsafeBufferPointer(start: data[$0], count: Int(readFrames)))
        }
        let chunk = LocalAudioChunk(frameOffset: nextFrameOffset, sampleRate: sampleRate, channels: channels)
        nextFrameOffset += readFrames
        return chunk
    }
}

protocol LocalAudioChunkInput {
    var fileFormat: AVAudioFormat { get }
    var processingFormat: AVAudioFormat { get }
    var length: AVAudioFramePosition { get }
    var framePosition: AVAudioFramePosition { get }
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
}

extension AVAudioFile: LocalAudioChunkInput {}
