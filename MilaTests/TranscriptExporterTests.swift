import XCTest
import TranscriptionCore
@testable import Mila

@MainActor
final class TranscriptExporterTests: XCTestCase {

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: "TranscriptExporterTests")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    private func makeRecording(segments: [TranscriptSegment]) -> Recording {
        Recording(
            title: "Demo",
            duration: 2.0,
            source: .systemAudio,
            audioFileName: "Demo.wav",
            status: .completed,
            language: "en",
            segments: segments,
            fullText: segments.map(\.text).joined()
        )
    }

    func test_srt_body_emits_one_entry_per_non_blank_segment() {
        let rec = makeRecording(segments: [
            .init(start: 0.0, end: 1.2, text: "Hello"),
            .init(start: 1.2, end: 2.4, text: " "),       // blank — must be skipped
            .init(start: 2.4, end: 3.6, text: " World")
        ])

        let body = TranscriptExporter.srtBody(for: rec)
        // Two non-blank segments -> two SRT entries, sequential numbering.
        XCTAssertTrue(body.contains("1\n00:00:00,000 --> 00:00:01,200\nHello"))
        XCTAssertTrue(body.contains("2\n00:00:02,400 --> 00:00:03,600\nWorld"))
        XCTAssertFalse(body.contains("3\n"))
    }

    func test_srt_body_calls_speakers_what_the_page_calls_them() {
        var rec = makeRecording(segments: [
            .init(start: 0.0, end: 1.0, text: "Hi", speaker: "SPEAKER_00"),
            .init(start: 1.0, end: 2.0, text: "Hello", speaker: "SPEAKER_01")
        ])
        rec.speakerNames = ["SPEAKER_00": "Daniel"]

        let body = TranscriptExporter.srtBody(for: rec)
        XCTAssertTrue(body.contains("Daniel: Hi"),
                      "Named speaker must export under the assigned name")
        let label = "SPEAKER_01".friendlySpeakerLabel(language: rec.transcriptLanguage)
        XCTAssertTrue(body.contains("\(label): Hello"), body)
        XCTAssertFalse(body.contains("SPEAKER_"), body)
        // Copied text says the same.
        XCTAssertEqual(rec.shownSpeakerNames, ["SPEAKER_00": "Daniel", "SPEAKER_01": label])
    }

    /// Two people under one label were joined in one paragraph.
    func test_a_label_the_user_gave_to_somebody_else_is_not_used_again() {
        var rec = makeRecording(segments: [
            .init(start: 0.0, end: 1.0, text: "Hi", speaker: "SPEAKER_00"),
            .init(start: 1.0, end: 2.0, text: "Hello", speaker: "SPEAKER_01"),
            .init(start: 2.0, end: 3.0, text: "Hey", speaker: "SPEAKER_02")
        ])
        rec.speakerNames = ["SPEAKER_00": "speaker b "]
        XCTAssertEqual(rec.shownSpeakerNames, ["SPEAKER_00": "speaker b", "SPEAKER_01": "Speaker 2", "SPEAKER_02": "Speaker C"])
        XCTAssertEqual("SPEAKER_01".displaySpeakerName(names: rec.speakerNames, language: "en"), "Speaker 2", "the page")
        XCTAssertEqual("SPEAKER_01".displaySpeakerName(names: ["SPEAKER_00": "דובר ב׳"], language: "he"), "דובר 2")
        XCTAssertEqual("SPEAKER_01".displaySpeakerName(names: ["SPEAKER_00": "Speaker B", "SPEAKER_02": "Speaker 2"], language: "en"), "Speaker 102")
        // Its own name takes nothing from it.
        XCTAssertEqual("SPEAKER_01".unnamedSpeakerLabel(names: ["SPEAKER_01": "Speaker B"], language: "en"), "Speaker B")
    }

    func test_srt_body_uses_commas_for_decimal_separator() {
        let rec = makeRecording(segments: [
            .init(start: 1.5, end: 2.5, text: "Hi")
        ])
        let body = TranscriptExporter.srtBody(for: rec)
        // SRT spec uses commas, not periods, between seconds and milliseconds.
        XCTAssertTrue(body.contains("00:00:01,500 --> 00:00:02,500"))
        XCTAssertFalse(body.contains("00:00:01.500"))
    }

    /// Regression: timestamps within 0.5ms below a minute boundary used to
    /// emit an invalid `:60` seconds field — hours/minutes were truncated
    /// from the raw double while the seconds field was rounded by printf,
    /// so 59.9996 printed as "00:00:60,000" instead of "00:01:00,000".
    /// Local whisper sits on a 10ms grid, but the remote path passes
    /// through the server's full-precision floats.
    func test_srt_time_rounds_up_across_minute_boundary() {
        let rec = makeRecording(segments: [
            .init(start: 59.9996, end: 3599.9996, text: "Boundary")
        ])
        let body = TranscriptExporter.srtBody(for: rec)
        XCTAssertTrue(body.contains("00:01:00,000 --> 01:00:00,000"),
                      "Rounding must carry into minutes/hours; got: \(body)")
        XCTAssertFalse(body.contains(":60,"),
                       "An SRT seconds field can never be 60: \(body)")
    }

    func test_srt_body_prefixes_speaker_labels_when_present() {
        var seg1 = TranscriptSegment(start: 0, end: 1, text: "Hello")
        seg1.speaker = "SPEAKER_00"
        var seg2 = TranscriptSegment(start: 1, end: 2, text: "Hi")
        seg2.speaker = "SPEAKER_01"
        let rec = makeRecording(segments: [seg1, seg2])

        let body = TranscriptExporter.srtBody(for: rec)
        XCTAssertTrue(body.contains("\("SPEAKER_00".friendlySpeakerLabel(language: rec.transcriptLanguage)): Hello"))
        XCTAssertTrue(body.contains("\("SPEAKER_01".friendlySpeakerLabel(language: rec.transcriptLanguage)): Hi"))
    }

    func test_srt_body_is_empty_when_no_segments() {
        let rec = makeRecording(segments: [])
        XCTAssertTrue(TranscriptExporter.srtBody(for: rec).isEmpty)
    }

    func test_writeSRT_to_url_throws_when_recording_has_no_segments() {
        let rec = makeRecording(segments: [])
        let url = tempRoot.appendingPathComponent("out.srt")
        XCTAssertThrowsError(try TranscriptExporter.writeSRT(for: rec, to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "No file should be created when there's nothing to write")
    }

    func test_writeSRT_to_url_writes_file_to_explicit_destination() throws {
        let rec = makeRecording(segments: [
            .init(start: 0.0, end: 1.0, text: "Line one"),
            .init(start: 1.0, end: 2.0, text: "Line two")
        ])
        let dest = tempRoot.appendingPathComponent("subtitles.srt")
        try TranscriptExporter.writeSRT(for: rec, to: dest)

        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        let written = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertTrue(written.contains("Line one"))
        XCTAssertTrue(written.contains("Line two"))
    }

    // MARK: - Raw-segments variant (mid-recording export, issue #65)

    func test_srt_body_for_raw_segments_matches_recording_variant() {
        let segments: [TranscriptSegment] = [
            .init(start: 0.0, end: 1.2, text: "Hello", speaker: "SPEAKER_00"),
            .init(start: 1.2, end: 2.4, text: " "),       // blank — must be skipped
            .init(start: 2.4, end: 3.6, text: "World")
        ]
        let recording = makeRecording(segments: segments)
        let body = TranscriptExporter.srtBody(for: segments, language: recording.transcriptLanguage)
        // The recording-based variant delegates here — both must agree.
        XCTAssertEqual(body, TranscriptExporter.srtBody(for: recording))
        XCTAssertTrue(body.contains("1\n00:00:00,000 --> 00:00:01,200\n\("SPEAKER_00".friendlySpeakerLabel(language: recording.transcriptLanguage)): Hello"))
        XCTAssertTrue(body.contains("2\n00:00:02,400 --> 00:00:03,600\nWorld"))
    }

    func test_writeSRT_raw_segments_writes_file_to_explicit_destination() throws {
        let segments: [TranscriptSegment] = [
            .init(start: 0.0, end: 1.0, text: "Live line one"),
            .init(start: 1.0, end: 2.0, text: "Live line two")
        ]
        let dest = tempRoot.appendingPathComponent("live.srt")
        try TranscriptExporter.writeSRT(segments: segments, to: dest)

        let written = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertTrue(written.contains("Live line one"))
        XCTAssertTrue(written.contains("Live line two"))
    }

    func test_writeSRT_raw_segments_throws_when_empty() {
        let url = tempRoot.appendingPathComponent("empty-live.srt")
        XCTAssertThrowsError(try TranscriptExporter.writeSRT(segments: [], to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "No file should be created when there's nothing to write")
    }

    func test_sidecar_writeSRT_removes_stale_file_for_empty_segments() throws {
        // Mimic the "re-transcription came back empty" path: there's an old
        // sidecar from a prior successful run, the new run produced no
        // segments, the exporter should erase the stale file rather than
        // leave it pointing at the previous transcript.
        let rec = makeRecording(segments: [])
        let sidecarURL = tempRoot.appendingPathComponent("Demo.srt")
        try "stale".write(to: sidecarURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        TranscriptExporter.writeSRT(for: rec, in: tempRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
    }
}
