import XCTest
@testable import TranscriptionCore

private func span(_ start: Double, _ end: Double) -> SpeechSpan { SpeechSpan(start: start, end: end) }

/// Records what the default chunk loop asks of an engine.
private actor RecordingEngine: TranscribingEngine {
    struct Call { var samples: [Float]; var language: String; var audioCtx: Int32? }
    private(set) var calls: [Call] = []
    /// Segments every call answers with, in chunk-relative time.
    let answer: [TranscriptSegment]

    init(answer: [TranscriptSegment] = [TranscriptSegment(start: 0, end: 1, text: " a")]) {
        self.answer = answer
    }

    func loadIfNeeded(modelURL: URL, displayName: String) {}
    func shutdown() {}

    func transcribe(samples: [Float], language: String, audioCtx: Int32?,
                    progress: (@Sendable (Float) -> Void)?,
                    isCancelled: (@Sendable () -> Bool)?) -> [TranscriptSegment] {
        calls.append(Call(samples: samples, language: language, audioCtx: audioCtx))
        progress?(0.5)
        return answer
    }
}

/// Collects callback values from any thread.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Float] = []
    var values: [Float] { lock.lock(); defer { lock.unlock() }; return stored }
    func add(_ value: Float) { lock.lock(); stored.append(value); lock.unlock() }
}

final class ChunkPlacementTests: XCTestCase {

    private func segment(_ start: Double, _ end: Double, _ text: String = "x") -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }

    func test_segments_move_to_the_chunks_place_in_the_recording() {
        let placed = SpeechChunking.place([segment(0, 2, "a"), segment(2, 3, "b")], in: span(10, 20))

        XCTAssertEqual(placed.map(\.start), [10, 12])
        XCTAssertEqual(placed.map(\.end), [12, 13])
        XCTAssertEqual(placed.map(\.text), ["a", "b"])
    }

    /// whisper can report an end past the audio it was given.
    func test_an_end_past_the_chunk_is_clamped_to_it() {
        let placed = SpeechChunking.place([segment(1, 30)], in: span(10, 15))

        XCTAssertEqual(placed.map(\.start), [11])
        XCTAssertEqual(placed.map(\.end), [15])
    }

    func test_a_segment_starting_at_or_after_the_chunk_end_is_dropped() {
        let placed = SpeechChunking.place([segment(0, 1), segment(5, 6), segment(7, 8)], in: span(10, 15))

        XCTAssertEqual(placed.map(\.start), [10])
    }

    func test_a_negative_start_and_a_backwards_end_stay_inside_the_chunk() {
        let placed = SpeechChunking.place([segment(-1, 2), segment(3, 1)], in: span(10, 15))

        XCTAssertEqual(placed.map(\.start), [10, 13])
        XCTAssertEqual(placed.map(\.end), [12, 13])
    }
}

/// The protocol's default chunk loop, used by every engine that has none of its own.
final class DefaultChunkedTranscriptionTests: XCTestCase {

    private let rate = 16_000
    /// 10 s of samples whose value is their index, so a slice says where it came from.
    private lazy var samples: [Float] = (0..<(10 * rate)).map { Float($0) }

    func test_each_chunk_is_transcribed_from_the_original_audio_with_full_context() async throws {
        let engine = RecordingEngine()

        _ = try await engine.transcribe(samples: samples, chunks: [span(1, 3), span(5, 9)],
                                        language: "he", progress: nil, isCancelled: nil)

        let calls = await engine.calls
        XCTAssertEqual(calls.map { $0.samples.count }, [2 * rate, 4 * rate])
        XCTAssertEqual(calls.map { $0.samples.first }, [Float(rate), Float(5 * rate)])
        XCTAssertEqual(calls.map(\.language), ["he", "he"])
        XCTAssertEqual(calls.map(\.audioCtx), [0, 0])
    }

    func test_segment_times_are_placed_and_only_increase() async throws {
        let engine = RecordingEngine(answer: [TranscriptSegment(start: 0, end: 99, text: " a")])

        let segments = try await engine.transcribe(samples: samples, chunks: [span(1, 3), span(3, 9)],
                                                   language: "en", progress: nil, isCancelled: nil)

        XCTAssertEqual(segments.map(\.start), [1, 3])
        XCTAssertEqual(segments.map(\.end), [3, 9])
    }

    func test_a_chunk_running_past_the_recording_is_cut_at_its_end() async throws {
        let engine = RecordingEngine()

        _ = try await engine.transcribe(samples: samples, chunks: [span(9, 12), span(13, 14)],
                                        language: "en", progress: nil, isCancelled: nil)

        let calls = await engine.calls
        XCTAssertEqual(calls.map { $0.samples.count }, [rate], "the second chunk has no audio")
    }

    func test_progress_is_weighted_by_chunk_length_and_ends_at_one() async throws {
        let engine = RecordingEngine()
        let progress = Collected()

        _ = try await engine.transcribe(samples: samples, chunks: [span(0, 2), span(2, 8)],
                                        language: "en", progress: { progress.add($0) }, isCancelled: nil)

        XCTAssertEqual(progress.values, [0.125, 0.25, 0.625, 1])
    }

    func test_cancelling_between_chunks_stops_the_pass() async {
        let engine = RecordingEngine()
        let progress = Collected()

        do {
            _ = try await engine.transcribe(samples: samples, chunks: [span(0, 2), span(2, 4), span(4, 6)],
                                            language: "en", progress: { progress.add($0) },
                                            isCancelled: { !progress.values.isEmpty })
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let calls = await engine.calls
        XCTAssertEqual(calls.count, 1)
    }
}

final class WhisperChunkedTranscriptionTests: XCTestCase {

    /// The default loop makes one engine call per chunk, and another caller's
    /// model load could land between two of them. `WhisperEngine` must run its
    /// own loop, also when called through the protocol. With no model loaded
    /// and no chunks, only its own method throws.
    func test_the_engines_own_loop_is_called_through_the_protocol() async {
        let engine: any TranscribingEngine = WhisperEngine()

        do {
            _ = try await engine.transcribe(samples: [], chunks: [], language: "en",
                                            progress: nil, isCancelled: nil)
            XCTFail("the default loop answered instead of WhisperEngine's")
        } catch {
            XCTAssertTrue(error is WhisperEngine.Error, "\(error)")
        }
    }

    // The tests below need a real model: set MILA_TINY_MODEL to ggml-tiny.bin.

    private func loadedEngine() async throws -> WhisperEngine {
        guard let path = ProcessInfo.processInfo.environment["MILA_TINY_MODEL"] else {
            throw XCTSkip("MILA_TINY_MODEL is not set")
        }
        let engine = WhisperEngine()
        try await engine.loadIfNeeded(modelURL: URL(fileURLWithPath: path), displayName: "tiny")
        return engine
    }

    /// Two copies of a speech fixture, five seconds apart, and their places.
    private func twoUtterances() throws -> (samples: [Float], chunks: [SpeechSpan]) {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/en_the_quick_brown_fox.wav")
        let speech = try WAVReader.loadSamples(url: url)
        let length = Double(speech.count) / 16_000
        let gap = [Float](repeating: 0, count: 5 * 16_000)
        return (speech + gap + speech, [span(0, length), span(length + 5, 2 * length + 5)])
    }

    func test_both_chunks_are_transcribed_at_their_own_times() async throws {
        let engine = try await loadedEngine()
        let (samples, chunks) = try twoUtterances()
        let progress = Collected()

        let segments = try await engine.transcribe(samples: samples, chunks: chunks, language: "en",
                                                   progress: { progress.add($0) }, isCancelled: nil)

        for chunk in chunks {
            let text = segments.filter { $0.start >= chunk.start && $0.end <= chunk.end }
                .map(\.text).joined().lowercased()
            XCTAssertTrue(text.contains("fox"), "\(chunk): \(segments.map { ($0.start, $0.end, $0.text) })")
        }
        XCTAssertEqual(segments.map(\.start), segments.map(\.start).sorted())
        XCTAssertEqual(progress.values, progress.values.sorted())
        XCTAssertEqual(progress.values.last, 1)
        await engine.shutdown()
    }

    func test_cancelling_stops_the_engines_own_loop() async throws {
        let engine = try await loadedEngine()
        let (samples, chunks) = try twoUtterances()
        let progress = Collected()
        let firstShare = Float(chunks[0].end / (chunks[0].end + chunks[1].end - chunks[1].start))

        do {
            _ = try await engine.transcribe(samples: samples, chunks: chunks, language: "en",
                                            progress: { progress.add($0) },
                                            isCancelled: { (progress.values.last ?? 0) >= firstShare })
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        XCTAssertLessThan(progress.values.last ?? 0, 1)
        await engine.shutdown()
    }
}
