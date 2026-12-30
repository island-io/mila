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

    // MARK: - The calendar event

    /// 8 seconds that ended now, cut in the middle.
    func test_each_part_keeps_the_meeting_only_if_it_was_then() throws {
        let segments = fourLines()
        var call = recording(segments: segments)
        func parts(from: Double, to: Double) throws -> [Bool] {
            let start = call.createdAt.addingTimeInterval(-8)
            call.meetingInvite = MeetingInvite(CalendarEvent(id: "1", title: "Weekly", start: start.addingTimeInterval(from),
                                                             end: start.addingTimeInterval(to)))
            let kept = try XCTUnwrap(call.keepingConversation(before: segments[2].id, cut: 4))
            let moved = try XCTUnwrap(call.splittingOff(from: segments[2].id, newStart: 4, audioFileName: "b.wav", duration: 4))
            return [kept.meetingInvite != nil, moved.meetingInvite != nil]
        }
        XCTAssertEqual(try parts(from: 0, to: 3), [true, false])
        XCTAssertEqual(try parts(from: 5, to: 8), [false, true])
        XCTAssertEqual(try parts(from: 0, to: 8), [true, true])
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
                                                    audioFileName: "p2.wav", duration: 4,
                                                    now: rec.createdAt.addingTimeInterval(3600)))
        XCTAssertNotEqual(second.id, rec.id)
        XCTAssertEqual(second.title, "Call (part 2)")
        XCTAssertEqual(second.segments.map(\.start), [0, 2])
        XCTAssertEqual(second.fullText, "three four")
        XCTAssertEqual(second.actionItems?.map(\.text), ["late"])
        XCTAssertEqual(second.actionItems?.first?.timestampSeconds ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(second.createdAt.timeIntervalSince(rec.createdAt), 4, accuracy: 0.001)
        XCTAssertNil(second.summary)
    }

    /// Only the first part is sent and filed, or guests get two emails.
    func test_second_part_has_nothing_left_to_send() throws {
        let segs = fourLines()
        var rec = recording(segments: segs)
        rec.afterMeeting = [AfterMeetingItem(kind: .gmail, date: Date()),
                            AfterMeetingItem(kind: .slack, state: .sent, date: Date())]
        rec.pendingOrganizing = PendingOrganizing(defaultTitle: "Call", wantsName: true, wantsFolder: true)
        let second = try XCTUnwrap(rec.splittingOff(from: segs[2].id, newStart: 4, audioFileName: "p2.wav", duration: 4))
        XCTAssertEqual(second.afterMeeting, [])
        XCTAssertNil(second.pendingOrganizing)
        let first = try XCTUnwrap(rec.keepingConversation(before: segs[2].id, cut: 4))
        XCTAssertEqual(first.afterMeeting, rec.afterMeeting)
    }

    func test_part_titles_count_up_instead_of_stacking() {
        XCTAssertEqual(Recording.nextPartTitle(after: "Call"), "Call (part 2)")
        XCTAssertEqual(Recording.nextPartTitle(after: "Call (part 2)"), "Call (part 3)")
    }

    /// A live capture is stamped when it STOPS, so "created + offset" alone
    /// would date the second part of a just-finished recording in the future.
    func test_second_part_is_never_dated_after_the_split() throws {
        let segs = fourLines()
        let rec = recording(segments: segs)
        let soon = rec.createdAt.addingTimeInterval(1)
        let early = try XCTUnwrap(rec.splittingOff(from: segs[2].id, newStart: 4,
                                                   audioFileName: "p2.wav", duration: 4, now: soon))
        XCTAssertEqual(early.createdAt, soon, "clamped to the moment of the split")
        XCTAssertGreaterThan(early.createdAt, rec.createdAt, "still sorts above the first part")

        let later = rec.createdAt.addingTimeInterval(3600)
        let late = try XCTUnwrap(rec.splittingOff(from: segs[2].id, newStart: 4,
                                                  audioFileName: "p2.wav", duration: 4, now: later))
        XCTAssertEqual(late.createdAt.timeIntervalSince(rec.createdAt), 4, accuracy: 0.001)
    }

    /// The "stopped" marker explains a `.failed` status; carrying the status
    /// without it would show a failure the user never had.
    func test_a_stopped_draft_splits_into_two_stopped_drafts() throws {
        let segs = fourLines()
        var rec = recording(segments: segs)
        let stoppedAt = Date(timeIntervalSince1970: 1_800_000_000)
        rec.status = .failed
        rec.transcriptionDeferredAt = stoppedAt
        let second = try XCTUnwrap(rec.splittingOff(from: segs[2].id, newStart: 4,
                                                    audioFileName: "p2.wav", duration: 4))
        XCTAssertEqual(second.status, .failed)
        XCTAssertEqual(second.transcriptionDeferredAt, stoppedAt)
        XCTAssertTrue(second.isTranscriptionDeferred)
    }

    /// The second part is a live row, so a trashed source must not produce one.
    func test_a_trashed_recording_has_no_second_part() {
        let segs = fourLines()
        var rec = recording(segments: segs)
        rec.deletedAt = Date()
        XCTAssertNil(rec.splittingOff(from: segs[2].id, newStart: 4,
                                      audioFileName: "p2.wav", duration: 4))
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
        XCTAssertNotNil(store.trimNotice, "a confirmed split that cannot run says so")
    }

    // MARK: - Deleted or changed while the split runs

    /// A store holding `fourLines()` over 8 s of audio.
    private func storeWithEightSecondCall() throws -> (RecordingStore, Recording, [TranscriptSegment]) {
        let store = RecordingStore(rootDirectory: tempRoot)
        let segs = fourLines()
        let rec = recording(segments: segs)
        try TestSupport.writeSineWav(at: store.recordingsDirectory.appendingPathComponent(rec.audioFileName),
                                     durationSeconds: 8)
        store.add(rec)
        return (store, rec, segs)
    }

    /// Audio files in the library folder, hidden temp files included.
    private func audioFiles(in store: RecordingStore) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: store.recordingsDirectory.path)
            .filter { ["wav", "m4a"].contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
    }

    private func audioSeconds(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// Splitting a recording in Recently Deleted would create a LIVE second
    /// part from content the user deleted.
    func test_split_of_a_recording_in_recently_deleted_is_refused() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.softDelete(rec)

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)

        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings.count, 1, "no second part")
        let original = try XCTUnwrap(store.recordings.first)
        XCTAssertTrue(original.isTrashed)
        XCTAssertEqual(original.segments.map(\.id), segs.map(\.id), "the trashed original is not trimmed")
        XCTAssertEqual(try audioSeconds(store.audioURL(for: original)), 8, accuracy: 0.01)
        XCTAssertEqual(try audioFiles(in: store), [rec.audioFileName])
        XCTAssertNil(store.trimNotice, "the user deleted it; nothing to report")
    }

    /// The delete arrives while the second part's audio is being written: the
    /// re-check after the write must see it, not save a live second part.
    func test_split_is_abandoned_when_the_recording_is_trashed_while_the_audio_is_written() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.splitAudioWriter = { [weak store] source, start, destination in
            let length = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            store?.softDelete(rec)
            return length
        }

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)

        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings.count, 1, "no second part")
        let original = try XCTUnwrap(store.recordings.first)
        XCTAssertTrue(original.isTrashed, "still in Recently Deleted")
        XCTAssertEqual(original.segments.map(\.id), segs.map(\.id), "the trashed original is not trimmed")
        XCTAssertEqual(try audioSeconds(store.audioURL(for: original)), 8, accuracy: 0.01)
        XCTAssertEqual(try audioFiles(in: store), [rec.audioFileName], "the written audio is discarded")
        XCTAssertFalse(store.audioTrimPendingIDs.contains(rec.id))

        let relaunched = RecordingStore(rootDirectory: tempRoot)
        XCTAssertEqual(relaunched.recordings.map(\.id), [rec.id])
    }

    func test_split_is_abandoned_when_the_recording_is_deleted_for_good_while_the_audio_is_written() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.splitAudioWriter = { [weak store] source, start, destination in
            let length = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            store?.permanentlyDelete(rec)
            return length
        }

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)

        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings, [])
        XCTAssertEqual(try audioFiles(in: store), [], "neither the deleted audio nor the written part survives")
    }

    /// Lines edited during the write: the part already written describes a
    /// transcript that no longer exists.
    func test_split_is_abandoned_when_lines_change_while_the_audio_is_written() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.splitAudioWriter = { [weak store] source, start, destination in
            let length = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            store?.deleteSegments([segs[3].id], recordingID: rec.id)
            return length
        }

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)

        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertEqual(store.recordings.first?.segments.map(\.id), [segs[0].id, segs[1].id, segs[2].id])
        XCTAssertNotNil(store.trimNotice)
        XCTAssertEqual(try audioFiles(in: store), [rec.audioFileName])
    }

    /// A compression turned away while the write held the file must still
    /// run when the split gives up, or the recording stays an uncompressed
    /// WAV until the next "Compress existing recordings".
    func test_a_compression_turned_away_during_an_abandoned_split_still_runs() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.splitAudioWriter = { [weak store] source, start, destination in
            let length = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            await store?.compressRecordingAudio(id: rec.id)
            XCTAssertEqual(store?.recordings.first?.audioFileName, rec.audioFileName,
                           "the compression must wait for the write")
            store?.deleteSegments([segs[3].id], recordingID: rec.id)
            return length
        }

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
        XCTAssertNil(outcome)

        var waits = 0
        while store.recordings.first?.audioFileName.hasSuffix(".m4a") != true, waits < 200 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waits += 1
        }
        XCTAssertEqual(store.recordings.first.map { ($0.audioFileName as NSString).pathExtension }, "m4a")
    }

    /// The same compression on a split that goes through: the original is
    /// compressed once its audio is cut, and so is the second part, which was
    /// cut from the same WAV but did not exist when compression was asked for.
    func test_a_compression_turned_away_during_a_split_compresses_both_parts() async throws {
        let (store, rec, segs) = try storeWithEightSecondCall()
        store.splitAudioWriter = { [weak store] source, start, destination in
            let length = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            await store?.compressRecordingAudio(id: rec.id)
            return length
        }

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
        let result = try XCTUnwrap(outcome)
        let ids = [rec.id, result.newRecording.id]

        func compressed() -> Bool {
            ids.allSatisfy { id in
                store.recordings.first { $0.id == id }?.audioFileName.hasSuffix(".m4a") == true
            }
        }
        var waits = 0
        while !compressed(), waits < 200 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waits += 1
        }
        XCTAssertTrue(compressed(), "both parts end up as .m4a: \(store.recordings.map(\.audioFileName))")
        let first = try XCTUnwrap(store.recordings.first { $0.id == rec.id })
        XCTAssertEqual(try audioSeconds(store.audioURL(for: first)), 4, accuracy: 0.1)
    }

    /// Segment times are persisted data: a finite but huge one must come back
    /// as "nothing to cut", not overflow the frame position and trap.
    func test_a_huge_start_time_writes_nothing_instead_of_crashing() async throws {
        let source = tempRoot.appendingPathComponent("long.wav")
        try TestSupport.writeSineWav(at: source, durationSeconds: 2)
        let destination = tempRoot.appendingPathComponent("out.wav")
        for start in [1e15, 1e18, 1e300] {
            let written = try await AudioTrimmer.writeSuffix(of: source, from: start, to: destination)
            XCTAssertNil(written, "start \(start)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "start \(start)")
        }
    }

    func test_split_with_huge_timestamps_is_refused_and_changes_nothing() async throws {
        let store = RecordingStore(rootDirectory: tempRoot)
        let segs = fourLines().map {
            TranscriptSegment(start: $0.start + 1e15, end: $0.end + 1e15, text: $0.text, speaker: $0.speaker)
        }
        let rec = recording(segments: segs)
        try TestSupport.writeSineWav(at: store.recordingsDirectory.appendingPathComponent(rec.audioFileName),
                                     durationSeconds: 8)
        store.add(rec)

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)

        XCTAssertNil(outcome)
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertEqual(store.recordings.first?.segments.map(\.id), segs.map(\.id))
        XCTAssertNotNil(store.trimNotice)
        XCTAssertEqual(try audioFiles(in: store), [rec.audioFileName])
    }

    /// The second part is half of an imported memo: un-selecting its Voice
    /// Memos folder moves BOTH halves to Recently Deleted, not just one.
    func test_unselecting_the_voice_memo_folder_removes_both_parts() async throws {
        let store = RecordingStore(rootDirectory: tempRoot)
        let segs = fourLines()
        var rec = recording(segments: segs)
        rec.source = .voiceMemo
        rec.voiceMemoUniqueID = "memo-1"
        rec.voiceMemoFolderUUID = "folder-A"
        try TestSupport.writeSineWav(at: store.recordingsDirectory.appendingPathComponent(rec.audioFileName),
                                     durationSeconds: 8)
        store.add(rec)

        let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
        let result = try XCTUnwrap(outcome)
        XCTAssertNil(result.newRecording.voiceMemoUniqueID, "the memo id stays with the first part")
        XCTAssertEqual(result.newRecording.voiceMemoFolderUUID, "folder-A")
        XCTAssertEqual(Set(store.voiceMemoRecordings(fromFolderID: "folder-A").map(\.id)),
                       [rec.id, result.newRecording.id])

        XCTAssertEqual(store.softDeleteVoiceMemos(fromFolderID: "folder-A"), 2)
        XCTAssertTrue(store.recordings.allSatisfy(\.isTrashed))
    }

    /// The part's audio file name comes from the title, which is the user's
    /// text: a "/" must not name a missing folder, "../" must not leave the
    /// library, and a leading "." must not hide the file (".mila-trim-" would
    /// even be swept as a trim leftover at the next launch).
    func test_a_title_that_is_not_a_safe_file_name_still_splits_inside_the_library() async throws {
        for title in ["Q3 1/2: sync", "../../escape", ".mila-trim-call"] {
            let root = tempRoot.appendingPathComponent(UUID().uuidString)
            let store = RecordingStore(rootDirectory: root)
            let segs = fourLines()
            var rec = recording(segments: segs)
            rec.title = title
            try TestSupport.writeSineWav(at: store.recordingsDirectory.appendingPathComponent(rec.audioFileName),
                                         durationSeconds: 8)
            store.add(rec)

            let outcome = await store.splitConversation(atSegment: segs[2].id, recordingID: rec.id)
            let result = try XCTUnwrap(outcome, "split of \(title)")

            let part = result.newRecording
            XCTAssertEqual(part.title, Recording.nextPartTitle(after: title), "the title itself is kept")
            XCTAssertFalse(part.audioFileName.contains("/"), title)
            XCTAssertFalse(part.audioFileName.hasPrefix("."), title)
            XCTAssertEqual(try audioSeconds(store.audioURL(for: part)), 4, accuracy: 0.01)

            let relaunched = RecordingStore(rootDirectory: root)
            let reloaded = try XCTUnwrap(relaunched.recordings.first { $0.id == part.id })
            XCTAssertTrue(FileManager.default.fileExists(atPath: relaunched.audioURL(for: reloaded).path),
                          "\(title): the part's audio survives a relaunch")
        }
    }
}
