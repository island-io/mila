import XCTest
import AVFoundation
import TranscriptionCore
@testable import Mila

/// A recording is decoded one chunk at a time, so loading it costs one copy of
/// its audio rather than two or three.
final class ChunkedAudioDecodingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chunked-decoding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Same samples as a whole-file decode

    func test_16kHz_mono_matches_a_whole_file_decode() throws {
        try assertChunkedMatchesWholeFile(writeTone(rate: 16_000, channels: 1, seconds: 3.3))
    }

    func test_48kHz_stereo_matches_a_whole_file_decode() throws {
        try assertChunkedMatchesWholeFile(writeTone(rate: 48_000, channels: 2, seconds: 3.3))
    }

    func test_44_1kHz_matches_a_whole_file_decode() throws {
        try assertChunkedMatchesWholeFile(writeTone(rate: 44_100, channels: 1, seconds: 3.3))
    }

    func test_m4a_matches_a_whole_file_decode() throws {
        try assertChunkedMatchesWholeFile(writeTone(rate: 16_000, channels: 1, seconds: 3.3, m4a: true))
    }

    func test_lengths_around_a_chunk_edge() throws {
        // 0.5 s chunks at 48 kHz are 24,000 frames.
        for frames in [23_999, 24_000, 24_001] {
            try assertChunkedMatchesWholeFile(
                writeTone(rate: 48_000, channels: 1, frames: frames))
        }
    }

    func test_an_empty_file_loads_as_no_samples() throws {
        let url = try writeTone(rate: 48_000, channels: 1, frames: 0)
        XCTAssertEqual(try AudioConvert.loadAsWhisperSamples(url: url, chunkSeconds: 0.5), [])
    }

    func test_a_range_that_crosses_chunk_edges_matches() throws {
        let url = try writeTone(rate: 48_000, channels: 2, seconds: 3.3)
        let file = try AVAudioFile(forReading: url)
        file.framePosition = 19_200   // 0.4 s
        let input = try XCTUnwrap(AudioConvert.readFrames(from: file, count: 62_400))   // to 1.7 s
        let expected = AudioConvert.samples(from: try AudioConvert.toWhisperFormat(input))

        let ranged = try AudioConvert.loadAsWhisperSamples(url: url, from: 0.4, to: 1.7, chunkSeconds: 0.5)

        assertSame(ranged, expected)
    }

    // MARK: - Read errors

    func test_a_read_error_in_the_middle_throws() {
        let source = FailingReader(frames: 80_000)
        source.failOnCall = 3
        XCTAssertThrowsError(try decode(source, chunkFrames: 16_000))
    }

    func test_a_read_error_in_the_last_second_keeps_the_audio() throws {
        // 4.5 s of audio; the fifth 1 s chunk, half a second long, fails.
        let source = FailingReader(frames: 72_000)
        source.failOnCall = 5
        XCTAssertEqual(try decode(source, chunkFrames: 16_000).count, 64_000)
    }

    /// Less than a second of file and a read that fails outright: there is no
    /// audio to keep, and an empty result would pass for a silent recording.
    func test_a_read_error_with_nothing_read_throws() {
        let source = FailingReader(frames: 8_000)
        source.failOnCall = 1
        XCTAssertThrowsError(try decode(source, chunkFrames: 16_000))
    }

    /// No memory for a chunk is not the end of the file: ending there would
    /// pass off what was read so far as the whole recording.
    func test_a_chunk_that_cannot_be_allocated_throws() throws {
        // 200 million frames of 8 interleaved channels need 6.4 GB in one
        // buffer, past the 32-bit byte count, so AVFAudio returns nil.
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 8))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   interleaved: true, channelLayout: layout)
        XCTAssertNil(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 200_000_000))
        XCTAssertThrowsError(try AudioConvert.forEachWhisperChunk(
            count: 200_000_000, format: format, chunkFrames: 200_000_000,
            atEnd: { false }, read: { _, _ in XCTFail("nothing to read into") },
            body: { _ in }))
    }

    /// The short read of #376 inside a chunk: the frames it leaves out are
    /// collected, and a failure of THAT read counts like any other.
    func test_a_short_read_is_completed_within_each_chunk() throws {
        let source = FailingReader(frames: 80_000)
        source.shortBy = 100
        XCTAssertEqual(try decode(source, chunkFrames: 16_000), source.data)
    }

    func test_cancelling_stops_the_decode_between_chunks() {
        let source = FailingReader(frames: 80_000)
        XCTAssertThrowsError(try AudioConvert.forEachWhisperChunk(
            count: 80_000, format: source.format, chunkFrames: 16_000,
            atEnd: { source.atEnd }, read: source.read,
            isCancelled: { source.calls >= 2 },
            body: { _ in })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(source.calls, 2)
    }

    // MARK: - Diarizer input

    func test_temporary_wav_holds_the_loader_samples() throws {
        let url = try writeTone(rate: 16_000, channels: 1, seconds: 65, m4a: true)

        let temp = try AudioCompressor.decodeToTempWAV(url)
        defer { try? FileManager.default.removeItem(at: temp) }

        assertSame(try AudioConvert.loadAsWhisperSamples(url: temp),
                   try AudioConvert.loadAsWhisperSamples(url: url))
    }

    // MARK: - Helpers

    /// The decode as it was before chunking: one buffer for the whole file.
    private func wholeFileSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let input = try AudioConvert.readFrames(from: file, count: file.length) else { return [] }
        return AudioConvert.samples(from: try AudioConvert.toWhisperFormat(input))
    }

    private func assertChunkedMatchesWholeFile(_ url: URL,
                                               file: StaticString = #filePath,
                                               line: UInt = #line) throws {
        let expected = try wholeFileSamples(url)
        XCTAssertFalse(expected.isEmpty, file: file, line: line)
        let chunked = try AudioConvert.loadAsWhisperSamples(url: url, chunkSeconds: 0.5)
        assertSame(chunked, expected, file: file, line: line)
    }

    /// Same length and, everywhere (chunk edges and the last samples
    /// included), the same value.
    private func assertSame(_ actual: [Float], _ expected: [Float],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        guard actual.count == expected.count else { return }
        var worst: Float = 0
        var at = 0
        for i in actual.indices where abs(actual[i] - expected[i]) > worst {
            worst = abs(actual[i] - expected[i])
            at = i
        }
        XCTAssertLessThan(worst, 1e-4, "at sample \(at)", file: file, line: line)
    }

    private func decode(_ source: FailingReader, chunkFrames: AVAudioFrameCount) throws -> [Float] {
        var result: [Float] = []
        try AudioConvert.forEachWhisperChunk(
            count: AVAudioFramePosition(source.data.count), format: source.format,
            chunkFrames: chunkFrames, atEnd: { source.atEnd }, read: source.read,
            body: { result += AudioConvert.samples(from: $0) })
        return result
    }

    private func writeTone(rate: Double, channels: AVAudioChannelCount,
                           seconds: Double = 0, frames: Int? = nil,
                           m4a: Bool = false) throws -> URL {
        let count = frames ?? Int(rate * seconds)
        let url = directory.appendingPathComponent("\(UUID().uuidString).\(m4a ? "m4a" : "wav")")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                 channels: channels, interleaved: false))
        let settings: [String: Any] = m4a
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
               AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 32_000]
            : format.settings
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            guard count > 0 else { return }
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                        frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(channels) {
                // A sweep, so a shifted or repeated chunk cannot look right.
                for i in 0..<count {
                    let t = Double(i) / rate
                    buffer.floatChannelData![channel][i] =
                        0.3 * Float(sin(2 * .pi * (200 + 150 * t) * t))
                }
            }
            try file.write(from: buffer)
        }
        return url
    }

    /// Stands in for `AVAudioFile.read(into:frameCount:)` on a 16 kHz mono file.
    private final class FailingReader {
        let format = WhisperAudioFormat.pcmFloat32
        let data: [Float]
        var position = 0
        var calls = 0
        var failOnCall: Int?
        /// Every other call leaves this many frames for the next one.
        var shortBy = 0

        init(frames: Int) { data = (0..<frames).map { Float($0 % 1000) / 2000 } }

        var atEnd: Bool { position >= data.count }

        func read(_ buffer: AVAudioPCMBuffer, _ frameCount: AVAudioFrameCount) throws {
            calls += 1
            if calls == failOnCall { throw NSError(domain: "FailingReader", code: 1) }
            var n = min(Int(frameCount), data.count - position)
            if shortBy > 0, calls % 2 == 1, n > shortBy { n -= shortBy }
            data.withUnsafeBufferPointer {
                buffer.floatChannelData![0].update(from: $0.baseAddress! + position, count: n)
            }
            buffer.frameLength = AVAudioFrameCount(n)
            position += n
        }
    }
}
