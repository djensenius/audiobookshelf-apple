import AVFoundation
import Foundation
import Testing

@testable import ABSCore

@Suite struct LocalAudioChunkReaderTests {
    struct FixtureCase: Sendable {
        let aac: Bool
        let channels: Int
        let sampleRate: Double
    }

    static let cases: [FixtureCase] = [false, true].flatMap { aac in
        [1, 2].flatMap { channels in
            [16_000.0, 44_100.0].map { FixtureCase(aac: aac, channels: channels, sampleRate: $0) }
        }
    }

    @Test(arguments: cases)
    func generatedFilesAreReadOnDemand(_ fixture: FixtureCase) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ABSChunkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let frameCount = 5_003
        let expected = (0..<fixture.channels).map { channel in
            (0..<frameCount).map { frame in
                Int16((sin(Double(frame) * (channel == 0 ? 0.13 : 0.21)) * 12_000).rounded())
            }
        }
        let url = directory.appending(path: fixture.aac ? "generated.m4a" : "generated.wav")
        var settings: [String: Any] = [
            AVFormatIDKey: fixture.aac ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM,
            AVSampleRateKey: fixture.sampleRate,
            AVNumberOfChannelsKey: fixture.channels,
        ]
        if fixture.aac {
            settings[AVEncoderBitRateKey] = fixture.channels == 1 ? 32_000 : 64_000
        } else {
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
        }
        let output = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let data = try #require(buffer.int16ChannelData)
        for channel in 0..<fixture.channels {
            for frame in 0..<frameCount { data[channel][frame] = expected[channel][frame] }
        }
        try output.write(from: buffer)
        output.close()

        let reader = try LocalAudioChunkReader(url: url, chunkFrames: 1_024)
        #expect(reader.sampleRate == fixture.sampleRate)
        #expect(reader.channelCount == fixture.channels)
        #expect(reader.totalFrames == frameCount)
        #expect(reader.nextFrameOffset == 0)
        var decoded = Array(repeating: [Int16](), count: fixture.channels)
        var sizes: [Int] = []
        while let chunk = try reader.next() {
            #expect(chunk.frameOffset == decoded[0].count)
            #expect(chunk.sampleRate == fixture.sampleRate)
            #expect(chunk.channels.count == fixture.channels)
            #expect(chunk.frameCount <= 1_024)
            sizes.append(chunk.frameCount)
            for channel in 0..<fixture.channels {
                #expect(chunk.channels[channel].count == chunk.frameCount)
                decoded[channel].append(contentsOf: chunk.channels[channel])
            }
            #expect(reader.nextFrameOffset == decoded[0].count)
        }
        #expect(sizes == [1_024, 1_024, 1_024, 1_024, 907])
        #expect(try reader.next() == nil)
        if fixture.aac {
            let wholeFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
            let wholeBuffer = try #require(
                AVAudioPCMBuffer(pcmFormat: wholeFile.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)))
            try wholeFile.read(into: wholeBuffer, frameCount: AVAudioFrameCount(frameCount))
            #expect(wholeBuffer.frameLength == frameCount)
            let wholeData = try #require(wholeBuffer.int16ChannelData)
            let wholeDecoded = (0..<fixture.channels).map {
                Array(UnsafeBufferPointer(start: wholeData[$0], count: Int(wholeBuffer.frameLength)))
            }
            #expect(decoded == wholeDecoded)
            for channel in 0..<fixture.channels {
                let pairs = zip(expected[channel], decoded[channel])
                var product = 0.0
                var originalEnergy = 0.0
                var decodedEnergy = 0.0
                for (original, actual) in pairs {
                    let x = Double(original)
                    let y = Double(actual)
                    product += x * y
                    originalEnergy += x * x
                    decodedEnergy += y * y
                }
                #expect(product / sqrt(originalEnergy * decodedEnergy) > 0.5)
            }
            if fixture.channels == 2 { #expect(decoded[0] != decoded[1]) }
        } else {
            #expect(decoded == expected)
        }
    }

    @Test func noReadAheadAndCleanEOF() throws {
        let input = try FakeInput(length: 5)
        let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
        #expect(input.reads == 0)
        #expect(try reader.next()?.frameCount == 3)
        #expect(input.reads == 1)
        #expect(try reader.next()?.frameCount == 2)
        #expect(input.reads == 2)
        #expect(try reader.next() == nil)
        #expect(try reader.next() == nil)
        #expect(input.reads == 2)
        let empty = try FakeInput(length: 0)
        let emptyReader = try LocalAudioChunkReader(file: empty, chunkFrames: 3)
        #expect(try emptyReader.next() == nil)
        #expect(empty.reads == 0)
    }

    @Test func positiveShortReadsContinueAtTheReturnedOffset() throws {
        let input = try FakeInput(length: 5, behavior: .shortReads)
        let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
        for (offset, count) in [(0, 2), (2, 2), (4, 1)] {
            let chunk = try #require(try reader.next())
            #expect(chunk.frameOffset == offset)
            #expect(chunk.frameCount == count)
            #expect(reader.nextFrameOffset == offset + count)
        }
        #expect(try reader.next() == nil)
        #expect(input.reads == 3)
    }

    @Test func prematureEndAndOtherReadErrorsAreNotEOF() throws {
        for behavior in [FakeInput.Behavior.zero, .eof, .failure, .wrongPosition] {
            let input = try FakeInput(length: 5, behavior: behavior)
            let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
            switch behavior {
            case .zero, .eof:
                #expect(throws: LocalAudioChunkReaderError.prematureEnd) { try reader.next() }
            case .failure:
                #expect(throws: FakeInput.Failure.self) { try reader.next() }
            case .wrongPosition:
                #expect(throws: LocalAudioChunkReaderError.invalidPosition) { try reader.next() }
            case .normal, .cancelDuringRead, .shortReads:
                Issue.record("Unexpected normal behavior")
            }
            #expect(throws: LocalAudioChunkReaderError.unusableAfterReadError) { try reader.next() }
            #expect(input.reads == 1)
            #expect(reader.nextFrameOffset == 0)
        }
    }

    @Test func cancellationBetweenReadsDoesNotReadAhead() async throws {
        let task = Task {
            let input = try FakeInput(length: 5)
            let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
            #expect(try reader.next()?.frameCount == 3)
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try reader.next() }
            #expect(input.reads == 1)
            #expect(reader.nextFrameOffset == 3)
        }
        try await task.value
    }

    @Test func cancellationBeforeFirstReadDoesNotRead() async throws {
        let task = Task {
            let input = try FakeInput(length: 5)
            let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try reader.next() }
            #expect(input.reads == 0)
            #expect(reader.nextFrameOffset == 0)
        }
        try await task.value
    }

    @Test func cancellationDuringReadReturnsTheCompletedChunk() async throws {
        let task = Task {
            let input = try FakeInput(length: 5, behavior: .cancelDuringRead)
            let reader = try LocalAudioChunkReader(file: input, chunkFrames: 3)
            #expect(try reader.next()?.frameCount == 3)
            #expect(reader.nextFrameOffset == 3)
            #expect(throws: CancellationError.self) { try reader.next() }
            #expect(input.reads == 1)
        }
        try await task.value
    }

    @Test func rejectsInvalidInput() throws {
        let input = try FakeInput(length: 5)
        for size in [0, -1, LocalAudioChunkReader.maximumChunkFrames + 1] {
            #expect(throws: LocalAudioChunkReaderError.invalidChunkSize) {
                try LocalAudioChunkReader(file: input, chunkFrames: size)
            }
        }
        #expect(input.reads == 0)
        input.framePosition = 1
        #expect(throws: LocalAudioChunkReaderError.invalidPosition) {
            try LocalAudioChunkReader(file: input, chunkFrames: 3)
        }
        let multiChannel = try FakeInput(length: 5, channels: 3)
        #expect(throws: LocalAudioChunkReaderError.unsupportedFormat) {
            try LocalAudioChunkReader(file: multiChannel, chunkFrames: 3)
        }
        #expect(throws: LocalAudioChunkReaderError.nonLocalURL) {
            try LocalAudioChunkReader(url: URL(string: "https://example.invalid/file.wav")!, chunkFrames: 3)
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "ABSChunkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let badFile = directory.appending(path: "bad.wav")
        try Data("not audio".utf8).write(to: badFile)
        #expect(throws: (any Error).self) { try LocalAudioChunkReader(url: badFile, chunkFrames: 3) }
    }
}

private final class FakeInput: LocalAudioChunkInput {
    enum Behavior {
        case normal, zero, eof, failure, wrongPosition, cancelDuringRead, shortReads
    }
    struct Failure: Error {}

    let fileFormat: AVAudioFormat
    var processingFormat: AVAudioFormat { fileFormat }
    let length: AVAudioFramePosition
    var framePosition: AVAudioFramePosition = 0
    let behavior: Behavior
    var reads = 0

    init(length: Int64, channels: AVAudioChannelCount = 1, behavior: Behavior = .normal) throws {
        if channels == 3 {
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_A))
            fileFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 16_000, interleaved: false, channelLayout: layout)
        } else {
            fileFormat = try #require(
                AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: channels, interleaved: false)
            )
        }
        self.length = length
        self.behavior = behavior
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        reads += 1
        switch behavior {
        case .zero: buffer.frameLength = 0
        case .eof: throw NSError(domain: NSOSStatusErrorDomain, code: -39)
        case .failure: throw Failure()
        case .normal, .wrongPosition, .cancelDuringRead, .shortReads:
            if behavior == .cancelDuringRead { withUnsafeCurrentTask { $0?.cancel() } }
            let returned = behavior == .shortReads ? min(frameCount, 2) : frameCount
            buffer.frameLength = returned
            let channels = try #require(buffer.int16ChannelData)
            for channel in 0..<Int(fileFormat.channelCount) {
                for frame in 0..<Int(returned) { channels[channel][frame] = 0 }
            }
            framePosition += Int64(returned) + (behavior == .wrongPosition ? 1 : 0)
        }
    }
}
