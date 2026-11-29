import XCTest
import AVFoundation
import MilaKit
import TranscriptionCore
@testable import Mila

/// "Split Conversation Here": one recording becomes two, each with its own
/// transcript and audio.
@MainActor
final class SplitConversationTests: XCTestCase {

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: "SplitConversationTests")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    /// Four two-second lines, back to back: 0–2, 2–4, 4–6, 6–8.
    private func fourLines() -> [TranscriptSegment] {
        ["one", "two", "three", "four"].enumerated().map { i, text in
            TranscriptSegment(start: Double(i) * 2, end: Double(i) * 2 + 2,
                              text: " \(text)", speaker: i.isMultiple(of: 2) ? "SPEAKER_00" : "SPEAKER_01")
        }
    }

    private func recording(segments: [TranscriptSegment],
                           audioFileName: String = "call.wav",
                           actionItems: [ActionItem]? = nil) -> Recording {
        Recording(title: "Call",
                  duration: segments.last?.end ?? 0,
                  source: .meeting,
                  audioFileName: audioFileName,
                  status: .completed,
                  language: "en",
                  segments: segments,
                  fullText: TranscriptFormatter.joinedFullText(segments: segments),
                  actionItems: actionItems)
    }

    private func item(_ text: String, at seconds: Double) -> ActionItem {
        ActionItem(id: UUID().uuidString, text: text, speaker: nil,
                   timestampSeconds: seconds, source: .llmInferred, addedAt: Date())
    }

    // MARK: - Pure rules

    func test_split_point_is_the_end_here_cut_on_the_previous_line() throws {
        let segs = fourLines()
        let point = try XCTUnwrap(TranscriptTrim.splitPoint(at: segs[2].id, in: segs))
        XCTAssertEqual(point.cut, 4, accuracy: 0.001)
        XCTAssertEqual(point.newStart, 4, accuracy: 0.001)
        XCTAssertNil(TranscriptTrim.splitPoint(at: segs[0].id, in: segs), "first line can't split")
        XCTAssertEqual(TranscriptTrim.linesMoved(from: segs[2].id, in: segs), 2)
        XCTAssertEqual(TranscriptTrim.linesMoved(from: segs[0].id, in: segs), 0)
    }

    func test_split_point_with_a_gap_pads_the_first_part_and_keeps_the_second_whole() throws {
        let segs = [
            TranscriptSegment(start: 0, end: 2, text: " a"),
            TranscriptSegment(start: 10, end: 12, text: " b")
        ]
        let point = try XCTUnwrap(TranscriptTrim.splitPoint(at: segs[1].id, in: segs))
        XCTAssertEqual(point.cut, 2.5, accuracy: 0.001)
        XCTAssertEqual(point.newStart, 2.5, accuracy: 0.001)
    }

    func test_second_part_shifts_times_and_moves_later_action_items() throws {
        let segs = fourLines()
        let rec = recording(segments: segs,
                            actionItems: [item("early", at: 1), item("late", at: 7)])
        let second = try XCTUnwrap(rec.splittingOff(from: segs[2].id, newStart: 4,
                                                    audioFileName: "p2.wav", duration: 4))
        XCTAssertNotEqual(second.id, rec.id)
        XCTAssertEqual(second.title, "Call (part 2)")
        XCTAssertEqual(second.segments.map(\.start), [0, 2])
        XCTAssertEqual(second.fullText, "three four")
        XCTAssertEqual(second.actionItems?.map(\.text), ["late"])
        XCTAssertEqual(second.actionItems?.first?.timestampSeconds ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(second.createdAt.timeIntervalSince(rec.createdAt), 4, accuracy: 0.001)
        XCTAssertNil(second.summary)
    }

    func test_part_titles_count_up_instead_of_stacking() {
        XCTAssertEqual(Recording.nextPartTitle(after: "Call"), "Call (part 2)")
        XCTAssertEqual(Recording.nextPartTitle(after: "Call (part 2)"), "Call (part 3)")
    }

    // MARK: - Store

    func test_split_creates_a_second_recording_and_cuts_both_audios() async throws {
        let store = RecordingStore(rootDirectory: tempRoot)
        let segs = fourLines()
        let rec = recording(segments: segs)
        try TestSupport.writeSineWav(at: store.recordingsDirectory.appendingPathComponent(rec.audioFileName),
                                     durationSeconds: 8)
        store.add(rec)

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
        let result = try XCTUnwrap(outcome)

        XCTAssertEqual(result.original.segments.map(\.id), [segs[0].id, segs[1].id])
        XCTAssertEqual(result.newRecording.segments.map(\.text), [" three", " four"])
        guard case .trimmed(let duration) = result.audio else {
            return XCTFail("expected the first part's audio to be trimmed, got \(result.audio)")
        }
        XCTAssertEqual(duration, 4, accuracy: 0.01)
        XCTAssertEqual(result.newRecording.duration, 4, accuracy: 0.01)

        let first = try AVAudioFile(forReading: store.audioURL(for: result.original))
        XCTAssertEqual(Double(first.length) / first.processingFormat.sampleRate, 4, accuracy: 0.01)
        let second = try AVAudioFile(forReading: store.audioURL(for: result.newRecording))
        XCTAssertEqual(Double(second.length) / second.processingFormat.sampleRate, 4, accuracy: 0.01)
        XCTAssertEqual(try String(contentsOf: store.transcriptURL(for: result.newRecording), encoding: .utf8),
                       "three four")

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.recordingsDirectory.path)
            .filter { $0.hasPrefix(RecordingStore.audioTrimTempPrefix) }
        XCTAssertEqual(leftovers, [])

        let relaunched = RecordingStore(rootDirectory: tempRoot)
        XCTAssertEqual(relaunched.recordings.count, 2)
    }

    func test_split_without_cuttable_audio_is_refused() async {
        let store = RecordingStore(rootDirectory: tempRoot)
        let segs = fourLines()
        let rec = recording(segments: segs)
        store.add(rec)
        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertEqual(store.recordings.first?.segments.count, 4)
    }
}
