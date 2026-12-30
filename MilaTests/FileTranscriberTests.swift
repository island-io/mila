import XCTest
import AVFoundation
@testable import Mila

@MainActor
final class FileTranscriberTests: XCTestCase {

    private var tempRoot: URL!
    private var store: RecordingStore!

    override func setUp() {
        super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: "FileTranscriberTests")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    func test_imports_a_stereo_48k_wav_and_reencodes_to_mono_16k() async throws {
        let source = tempRoot.appendingPathComponent("source.wav")
        try TestSupport.writeStereo48kSineWav(at: source, durationSeconds: 1.0)

        let recording = try await FileTranscriber.importFile(at: source, into: store)

        XCTAssertEqual(recording.title, "source")
        XCTAssertEqual(recording.source, .systemAudio)
        XCTAssertEqual(recording.status, .pending)
        XCTAssertEqual(recording.duration, 1.0, accuracy: 0.05)

        let destURL = store.audioURL(for: recording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destURL.path))

        let outFile = try AVAudioFile(forReading: destURL)
        XCTAssertEqual(outFile.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(outFile.processingFormat.channelCount, 1)
        XCTAssertGreaterThan(outFile.length, Int64(15_000),
                             "Expected ~16k frames after downsample")
    }

    func test_imports_a_mono_16k_wav_unchanged() async throws {
        let source = tempRoot.appendingPathComponent("native.wav")
        try TestSupport.writeSineWav(at: source, durationSeconds: 0.5)

        let recording = try await FileTranscriber.importFile(at: source, into: store)
        XCTAssertEqual(recording.duration, 0.5, accuracy: 0.05)

        let outFile = try AVAudioFile(forReading: store.audioURL(for: recording))
        XCTAssertEqual(outFile.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(outFile.processingFormat.channelCount, 1)
    }

    /// The last of the import's reads asks for 16,963 frames here and gets
    /// 16,384. Counting the frames asked for made this import 36 ms too long.
    /// Most lengths don't do this: 400,000 frames, the one in #376, reads
    /// back in full when it is read in the import's chunks.
    func test_duration_matches_the_audio_when_a_read_comes_back_short() async throws {
        let source = tempRoot.appendingPathComponent("short-read.wav")
        try TestSupport.writeSineWav(at: source, durationSeconds: 1_000_003.5 / 16_000)
        let frames = try AVAudioFile(forReading: source).length
        XCTAssertEqual(frames, 1_000_003)

        let recording = try await FileTranscriber.importFile(at: source, into: store)

        XCTAssertEqual(recording.duration, Double(frames) / 16_000, accuracy: 0.5 / 16_000)
        XCTAssertEqual(try AVAudioFile(forReading: store.audioURL(for: recording)).length, frames)
    }

    // MARK: - Files that can't be imported

    private func whyNot(_ url: URL, file: StaticString = #filePath, line: UInt = #line) async -> String? {
        do {
            _ = try await FileTranscriber.importFile(at: url, into: store)
            XCTFail("it was imported", file: file, line: line)
            return nil
        } catch {
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.recordingsDirectory.path))?
                .filter { $0.hasSuffix(".wav") } ?? [], [], "left behind", file: file, line: line)
            return error.localizedDescription
        }
    }

    private func write(_ name: String, _ data: Data = Data()) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func test_says_in_plain_words_why_a_file_cannot_be_imported() async throws {
        let noise = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let missing = await whyNot(tempRoot.appendingPathComponent("missing.wav"))
        XCTAssertEqual(missing, "The file isn't there anymore.")
        let empty = await whyNot(try write("empty.mp3"))
        XCTAssertEqual(empty, "The file is empty.")
        let unknown = await whyNot(try write("talk.mkv", noise))
        XCTAssertEqual(unknown, "Mila can't read this kind of file. Convert it to MP3 or MP4 and try again.")
        let damaged = await whyNot(try write("talk.mp4", noise))
        XCTAssertEqual(damaged, "The file seems to be damaged.")

        let silent = tempRoot.appendingPathComponent("nothing.wav")
        try TestSupport.writeSineWav(at: silent, durationSeconds: 0)
        let nothing = await whyNot(silent)
        XCTAssertEqual(nothing, "There is no sound in this file.")
    }

    /// It opens, and the reading fails half way. What was written until then
    /// came back as a "Recovered recording" on the next launch.
    func test_a_file_damaged_in_the_middle_leaves_nothing_behind() async throws {
        let url = tempRoot.appendingPathComponent("talk.flac")
        try {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 176_400))
            buffer.frameLength = 176_400
            for i in 0..<176_400 { buffer.floatChannelData?[0][i] = sin(Float(i * i % 9_973)) * 0.5 }
            try file.write(from: buffer)
        }()
        var data = try Data(contentsOf: url)
        for i in data.count / 2..<data.count * 3 / 4 { data[i] ^= 0x5A }
        try data.write(to: url)

        let reason = await whyNot(url)
        XCTAssertEqual(reason, "The file seems to be damaged.")
        XCTAssertTrue(store.recordings.isEmpty)
        XCTAssertTrue(RecordingStore(rootDirectory: tempRoot).recordings.isEmpty)
    }

    func test_offers_only_what_it_can_read() {
        let exts = Set(FileTranscriber.allowedExtensions)
        XCTAssertTrue(exts.isSuperset(of: ["wav", "mp3", "m4a", "mp4", "mov", "flac", "ogg"]))
        XCTAssertTrue(exts.isDisjoint(with: ["mkv", "webm"]))
    }
}
