import XCTest
@testable import TranscriptionCore

private actor StubDetector: SpeechDetecting {
    let answer: [SpeechSpan]?
    private(set) var heard: [Float] = []

    init(_ answer: [SpeechSpan]?) { self.answer = answer }

    func speechSegments(_ samples: [Float]) -> [SpeechSpan]? {
        heard = samples
        return answer
    }
}

/// `SpeechChunking.chunks` answers nil when the caller should transcribe the
/// whole file as before.
final class SpeechChunkingDetectionTests: XCTestCase {

    private let tenSeconds = [Float](repeating: 0, count: 160_000)

    func test_a_failed_detector_gives_no_chunks() async {
        let chunks = await SpeechChunking.chunks(for: tenSeconds, detector: StubDetector(nil))

        XCTAssertNil(chunks)
    }

    func test_no_detected_speech_gives_no_chunks() async {
        let chunks = await SpeechChunking.chunks(for: tenSeconds, detector: StubDetector([]))

        XCTAssertNil(chunks)
    }

    /// Speech the planner drops entirely must not become "transcribe nothing".
    func test_speech_only_past_the_end_gives_no_chunks() async {
        let detector = StubDetector([SpeechSpan(start: 11, end: 12)])

        let chunks = await SpeechChunking.chunks(for: tenSeconds, detector: detector)

        XCTAssertNil(chunks)
    }

    func test_detected_speech_is_planned_against_the_recording_length() async {
        let detector = StubDetector([SpeechSpan(start: 8, end: 9.9)])

        let chunks = await SpeechChunking.chunks(for: tenSeconds, detector: detector)

        XCTAssertEqual(chunks, [SpeechSpan(start: 7.75, end: 10)])
    }

    func test_the_detector_hears_the_loudness_normalised_copy() async {
        let quietTone = (0..<80_000).map { 0.002 * sin(Float($0) * 0.17) }
        // Room noise about 14 dB below the tone: the floor the tone is raised from.
        let room = (0..<80_000).map { 0.0004 * sin(Float($0) * 0.05) }
        let samples = room + quietTone + room
        let detector = StubDetector([])

        _ = await SpeechChunking.chunks(for: samples, detector: detector)

        let heard = await detector.heard
        XCTAssertEqual(heard, SpeechChunking.detectionCopy(samples))
        XCTAssertNotEqual(heard, samples)
    }
}
