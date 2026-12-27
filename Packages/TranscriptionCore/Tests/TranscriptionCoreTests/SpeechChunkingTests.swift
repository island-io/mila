import XCTest
@testable import TranscriptionCore

final class SpeechChunkPlanTests: XCTestCase {

    private func span(_ start: Double, _ end: Double) -> SpeechSpan {
        SpeechSpan(start: start, end: end)
    }

    private func assertChunks(_ chunks: [SpeechSpan], _ expected: [SpeechSpan],
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(chunks.count, expected.count, "\(chunks)", file: file, line: line)
        for (got, want) in zip(chunks, expected) {
            XCTAssertEqual(got.start, want.start, accuracy: 1e-9, "\(chunks)", file: file, line: line)
            XCTAssertEqual(got.end, want.end, accuracy: 1e-9, "\(chunks)", file: file, line: line)
        }
    }

    func test_no_speech_gives_no_chunks() {
        assertChunks(SpeechChunking.plan(segments: [], duration: 60), [])
    }

    func test_one_segment_is_padded_on_both_sides() {
        assertChunks(SpeechChunking.plan(segments: [span(10, 12)], duration: 60),
                     [span(9.75, 12.25)])
    }

    func test_segments_three_seconds_apart_are_joined() {
        assertChunks(SpeechChunking.plan(segments: [span(10, 12), span(15, 17)], duration: 60),
                     [span(9.75, 17.25)])
    }

    func test_segments_more_than_three_seconds_apart_stay_separate() {
        assertChunks(SpeechChunking.plan(segments: [span(10, 12), span(15.5, 17)], duration: 60),
                     [span(9.75, 12.25), span(15.25, 17.25)])
    }

    func test_segments_are_not_joined_past_28_seconds() {
        assertChunks(SpeechChunking.plan(segments: [span(0.5, 20), span(21, 30)], duration: 60),
                     [span(0.25, 20.25), span(20.75, 30.25)])
    }

    func test_overlapping_padding_is_split_at_the_midpoint() {
        assertChunks(SpeechChunking.plan(segments: [span(0, 27), span(27.2, 35)], duration: 60),
                     [span(0, 27.1), span(27.1, 35.25)])
    }

    func test_long_speech_is_split_every_27_and_a_half_seconds() {
        assertChunks(SpeechChunking.plan(segments: [span(5, 75)], duration: 100),
                     [span(4.75, 32.5), span(32.5, 60), span(60, 75.25)])
    }

    func test_padding_is_clamped_to_the_file() {
        assertChunks(SpeechChunking.plan(segments: [span(0.1, 9.9)], duration: 10),
                     [span(0, 10)])
    }

    func test_a_segment_past_the_end_of_the_file_is_dropped() {
        assertChunks(SpeechChunking.plan(segments: [span(1, 2), span(10.5, 11)], duration: 10),
                     [span(0.75, 2.25)])
    }

    func test_random_segments_give_ordered_non_overlapping_chunks_that_cover_all_speech() {
        var rng = SeededGenerator(seed: 42)
        for _ in 0..<500 {
            var time = 0.0
            var segments: [SpeechSpan] = []
            for _ in 0..<Int.random(in: 1...30, using: &rng) {
                time += Double.random(in: 0.01...8, using: &rng)
                let length = Double.random(in: 0.25...40, using: &rng)
                segments.append(span(time, time + length))
                time += length
            }
            let duration = time + Double.random(in: 0...2, using: &rng)
            let chunks = SpeechChunking.plan(segments: segments, duration: duration)

            var previousEnd = 0.0
            for chunk in chunks {
                XCTAssertGreaterThanOrEqual(chunk.start, previousEnd - 1e-9)
                XCTAssertLessThanOrEqual(chunk.end, duration + 1e-9)
                XCTAssertGreaterThanOrEqual(chunk.end - chunk.start, 0.1)
                XCTAssertLessThanOrEqual(chunk.end - chunk.start, 28 + 1e-9)
                previousEnd = chunk.end
            }
            for segment in segments {
                for step in 0...20 {
                    let point = segment.start + (segment.end - segment.start) * Double(step) / 20
                    XCTAssertTrue(chunks.contains { $0.start - 1e-9 <= point && point <= $0.end + 1e-9 },
                                  "speech at \(point) is in no chunk")
                }
            }
        }
    }
}

final class DetectionCopyTests: XCTestCase {

    private let rate = 16_000

    /// A 440 Hz tone whose RMS level is `db` dBFS.
    private func tone(_ db: Float, seconds: Int) -> [Float] {
        let amplitude = Float(2).squareRoot() * pow(10, db / 20)
        return (0..<(rate * seconds)).map { amplitude * sin(2 * .pi * 440 * Float($0) / Float(rate)) }
    }

    private func silence(seconds: Int) -> [Float] {
        [Float](repeating: 0, count: rate * seconds)
    }

    /// RMS level of the middle of a section, away from the gain ramps at its edges.
    private func level(_ samples: [Float], fromSecond: Int, toSecond: Int) -> Float {
        let part = samples[(fromSecond * rate)..<(toSecond * rate)]
        let meanSquare = part.reduce(Float(0)) { $0 + $1 * $1 } / Float(part.count)
        return 10 * log10(meanSquare)
    }

    /// Quiet background the detector should leave alone: well above digital
    /// silence, so it is the noise floor, as in a real room.
    private func room(seconds: Int) -> [Float] { tone(-70, seconds: seconds) }

    func test_quiet_speech_is_raised_and_loud_speech_is_left_alone() {
        let input = room(seconds: 5) + tone(-20, seconds: 5) + room(seconds: 5)
            + tone(-55, seconds: 5) + room(seconds: 5)

        let copy = SpeechChunking.detectionCopy(input)

        XCTAssertEqual(copy.count, input.count)
        XCTAssertEqual(level(copy, fromSecond: 6, toSecond: 9), -20, accuracy: 0.5)
        XCTAssertEqual(level(copy, fromSecond: 16, toSecond: 19), -23, accuracy: 0.5)
        XCTAssertEqual(level(copy, fromSecond: 1, toSecond: 4), -70, accuracy: 0.5, "the room is not raised")
    }

    /// Speech 38 dB below the target is raised all the way, as long as it is
    /// more than 12 dB above the floor.
    func test_speech_far_below_the_target_is_raised_to_it() {
        let input = tone(-74, seconds: 10) + tone(-61, seconds: 5) + tone(-74, seconds: 10)

        let copy = SpeechChunking.detectionCopy(input)

        XCTAssertEqual(level(copy, fromSecond: 11, toSecond: 14), -23, accuracy: 0.5)
    }

    /// A recording that is half digital silence must not make its room noise
    /// look like speech: silence says nothing about the room's noise floor.
    func test_digital_silence_does_not_set_the_noise_floor() {
        let input = silence(seconds: 30) + tone(-60, seconds: 10) + tone(-20, seconds: 5) + tone(-60, seconds: 10)

        let copy = SpeechChunking.detectionCopy(input)

        XCTAssertEqual(level(copy, fromSecond: 32, toSecond: 38), -60, accuracy: 0.5)
    }

    /// A one-second quiet remark between stretches of room noise gets its whole
    /// boost; averaging the boost with the unboosted frames around it leaves a
    /// fraction, and the detector does not hear it.
    func test_a_short_quiet_remark_gets_its_full_boost() {
        let input = room(seconds: 10) + tone(-50, seconds: 1) + room(seconds: 10)

        let copy = SpeechChunking.detectionCopy(input)

        XCTAssertEqual(level(copy, fromSecond: 10, toSecond: 11), -23, accuracy: 1)
    }

    func test_audio_below_minus_75_dBFS_is_not_raised() {
        let input = silence(seconds: 5) + tone(-90, seconds: 5) + silence(seconds: 5)

        XCTAssertEqual(SpeechChunking.detectionCopy(input), input)
    }

    /// Only audio more than 12 dB above the file's noise floor counts as something to raise.
    func test_audio_close_to_the_noise_floor_is_not_raised() {
        let input = tone(-60, seconds: 10) + tone(-55, seconds: 5) + tone(-60, seconds: 10)

        XCTAssertEqual(SpeechChunking.detectionCopy(input), input)
    }

    func test_boosted_peaks_are_clipped_to_full_scale() {
        var input = room(seconds: 5) + tone(-55, seconds: 5) + room(seconds: 5)
        input[7 * rate] = 0.9

        let copy = SpeechChunking.detectionCopy(input)

        XCTAssertEqual(copy[7 * rate], 1)
        XCTAssertTrue(copy.allSatisfy { abs($0) <= 1 })
    }

    func test_digital_silence_and_empty_input() {
        XCTAssertEqual(SpeechChunking.detectionCopy(silence(seconds: 3)), silence(seconds: 3))
        XCTAssertEqual(SpeechChunking.detectionCopy([]), [])
    }
}

/// Deterministic generator so a failing random case can be reproduced.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
