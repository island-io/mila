import XCTest
import AVFoundation
import Combine
import TranscriptionCore
@testable import Mila

/// A writer that fails on demand, standing in for a full disk or a pulled drive.
private final class FakeAudioWriter: RecordingAudioWriter {
    var fails = false
    private(set) var writes = 0
    let processingFormat: AVAudioFormat

    init(processingFormat: AVAudioFormat = WhisperAudioFormat.pcmFloat32) {
        self.processingFormat = processingFormat
    }

    func write(from buffer: AVAudioPCMBuffer) throws {
        if fails { throw NSError(domain: NSOSStatusErrorDomain, code: -40) }
        writes += 1
    }
}

/// Half a second of a quiet tone.
private func halfSecond() throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
    buffer.frameLength = 8_000
    let channel = try XCTUnwrap(buffer.floatChannelData?[0])
    for i in 0..<8_000 { channel[i] = 0.02 }
    return buffer
}

private let plenty: Int64 = 50_000_000_000

/// Audio that isn't being saved must be visible, and the recording must end
/// before more of it is lost.
@MainActor
final class RecordingSessionWriteFailureTests: XCTestCase {

    private var folder: URL!
    private var session: RecordingSession!
    private var writer: FakeAudioWriter!
    private var stops: [RecordingProblemCause] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("write-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        stops = []
        writer = FakeAudioWriter()
        session = RecordingSession()
        session.freeSpaceReader = { _ in plenty }
        await session.startFakeForTesting(outputURL: folder.appendingPathComponent("a.wav"))
        session.setWriterForTesting(writer)
        session.onMustStop = { [unowned self] in stops.append($0) }
    }

    override func tearDown() async throws {
        _ = await session.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func feed(_ count: Int) async throws {
        let buffer = try halfSecond()
        for _ in 0..<count { await session.consumeMic(buffer) }
        await session.problemTask?.value
    }

    func test_one_failure_warns_and_a_success_clears_it_without_publishing_the_session() async throws {
        var emissions = 0
        let sub = session.objectWillChange.sink { emissions += 1 }
        defer { sub.cancel() }

        writer.fails = true
        try await feed(1)
        XCTAssertEqual(session.meters.recordingWarning, .writeFailing(.unknown))

        writer.fails = false
        try await feed(1)
        XCTAssertNil(session.meters.recordingWarning)
        XCTAssertEqual(emissions, 0, "an App-level object must not publish while recording (#280)")
        XCTAssertEqual(stops, [])
    }

    func test_five_seconds_of_failures_ask_for_a_stop_exactly_once() async throws {
        writer.fails = true
        try await feed(9)
        XCTAssertEqual(stops, [], "4.5 s")
        try await feed(1)
        XCTAssertEqual(stops.count, 1)
        try await feed(20)
        XCTAssertEqual(stops.count, 1)
    }

    func test_a_successful_write_restarts_the_count() async throws {
        writer.fails = true
        try await feed(9)
        writer.fails = false
        try await feed(1)
        writer.fails = true
        try await feed(9)
        XCTAssertEqual(stops, [])
    }

    func test_pausing_does_not_count_as_failing() async throws {
        writer.fails = true
        try await feed(9)
        await session.pause()
        try await feed(20)
        session.resume()
        XCTAssertEqual(stops, [])
        try await feed(1)
        XCTAssertEqual(stops.count, 1)
    }

    /// `write` used to return silently when no buffer could be made.
    func test_a_buffer_that_cannot_be_created_counts_as_a_failure() async throws {
        let compressed = try XCTUnwrap(AVAudioFormat(settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]))
        session.setWriterForTesting(FakeAudioWriter(processingFormat: compressed))
        try await feed(1)
        XCTAssertNotNil(session.meters.recordingWarning)
    }

    func test_the_cause_is_a_full_disk_when_there_is_no_room() async throws {
        session.freeSpaceReader = { _ in 4_096 }
        writer.fails = true
        try await feed(1)
        XCTAssertEqual(session.meters.recordingWarning, .writeFailing(.diskFull))
    }

    func test_the_cause_is_the_drive_when_the_folder_is_gone() async throws {
        try FileManager.default.removeItem(at: folder)
        writer.fails = true
        try await feed(10)
        XCTAssertEqual(session.meters.recordingWarning, .writeFailing(.driveUnavailable))
        XCTAssertEqual(stops, [.driveUnavailable])
    }

    func test_low_space_warns_and_very_low_space_stops_once() async throws {
        session.freeSpaceReader = { _ in 900_000_000 }
        await session.checkFreeSpace()
        XCTAssertEqual(session.meters.recordingWarning, .lowSpace)
        XCTAssertEqual(stops, [])

        session.freeSpaceReader = { _ in plenty }
        await session.checkFreeSpace()
        XCTAssertNil(session.meters.recordingWarning)

        session.freeSpaceReader = { _ in 100_000_000 }
        await session.checkFreeSpace()
        await session.checkFreeSpace()
        XCTAssertEqual(stops, [.diskNearlyFull])
        _ = await session.stop()
        XCTAssertEqual(session.lastProblem, .diskNearlyFull)
    }

    func test_unreadable_free_space_neither_warns_nor_stops() async throws {
        session.freeSpaceReader = { _ in nil }
        await session.checkFreeSpace()
        XCTAssertNil(session.meters.recordingWarning)
        XCTAssertEqual(stops, [])
    }

    func test_stop_reports_the_problem_and_how_much_was_saved() async throws {
        try await feed(4)
        session.freeSpaceReader = { _ in 0 }
        writer.fails = true
        try await feed(2)
        _ = await session.stop()
        XCTAssertEqual(session.lastProblem, .diskFull)
        XCTAssertEqual(session.lastSavedSeconds, 2, accuracy: 0.001)
        XCTAssertNil(session.meters.recordingWarning)
    }

    /// Writes that failed and then worked again still cost some audio.
    func test_audio_lost_before_writes_recovered_is_reported_at_stop() async throws {
        session.freeSpaceReader = { _ in 0 }
        writer.fails = true
        try await feed(4)
        writer.fails = false
        try await feed(2)
        _ = await session.stop()
        XCTAssertEqual(session.lastProblem, .diskFull)
        XCTAssertEqual(session.lastSavedSeconds, 1, accuracy: 0.001)
    }

    func test_a_healthy_recording_reports_no_problem() async throws {
        try await feed(2)
        _ = await session.stop()
        XCTAssertNil(session.lastProblem)
    }
}

@MainActor
final class RecordingSpaceRefusalTests: XCTestCase {

    func test_a_recording_does_not_start_on_a_nearly_full_disk() async throws {
        let session = RecordingSession()
        session.freeSpaceReader = { _ in 50_000_000 }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("refused-\(UUID().uuidString).wav")
        do {
            try await session.start(source: .microphone, outputURL: url)
            XCTFail("should not start")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("disk space"), error.localizedDescription)
        }
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

final class RecordingStopMessageTests: XCTestCase {

    private func message(problem: RecordingProblemCause?, micFrames: Int = 1,
                         wallClock: TimeInterval = 600, captured: TimeInterval = 65) -> String? {
        QuickActionsController.stopMessage(problem: problem, savedSeconds: 65, source: .microphone,
                                           micFrames: micFrames, wallClock: wallClock, captured: captured)
    }

    func test_the_message_names_the_cause_and_what_was_saved() throws {
        let full = try XCTUnwrap(message(problem: .diskFull))
        XCTAssertTrue(full.contains("disk is full"), full)
        XCTAssertTrue(full.contains(formatDuration(65)), full)

        let gone = try XCTUnwrap(message(problem: .driveUnavailable))
        XCTAssertTrue(gone.contains("drive"), gone)
        XCTAssertTrue(gone.contains("aren't saved yet"), gone)

        XCTAssertNotNil(message(problem: .unknown))
    }

    /// A preventive stop loses nothing and must not claim it did.
    func test_a_stop_for_a_nearly_full_disk_does_not_report_lost_audio() throws {
        let nearly = try XCTUnwrap(message(problem: .diskNearlyFull))
        XCTAssertTrue(nearly.contains("almost full"), nearly)
        XCTAssertTrue(nearly.contains(formatDuration(65)), nearly)
        XCTAssertFalse(nearly.contains("Not all"), nearly)
    }

    /// A short recording used to be blamed on the microphone.
    func test_the_microphone_messages_do_not_replace_it() throws {
        let short = try XCTUnwrap(message(problem: .diskFull, wallClock: 600, captured: 20))
        XCTAssertTrue(short.contains("disk is full"), short)
        let none = try XCTUnwrap(message(problem: .diskFull, micFrames: 0, captured: 0))
        XCTAssertTrue(none.contains("disk is full"), none)
    }

    func test_without_a_write_problem_the_microphone_messages_are_unchanged() throws {
        XCTAssertNil(message(problem: nil, wallClock: 65, captured: 65))
        XCTAssertTrue(try XCTUnwrap(message(problem: nil, micFrames: 0)).contains("Microphone captured no audio"))
        XCTAssertTrue(try XCTUnwrap(message(problem: nil, captured: 20)).contains("capture stopped early"))
    }
}

/// The whole path through the controller's normal Stop.
@MainActor
final class RecordingWriteFailureStopTests: XCTestCase {

    private var tempRoot: URL!
    private var store: RecordingStore!
    private var session: RecordingSession!
    private var transcription: TranscriptionService!
    private var controller: QuickActionsController!
    private var writer: FakeAudioWriter!
    private var postRecording: PostRecordingCoordinator!

    override func setUp() async throws {
        tempRoot = TestSupport.makeTempRoot(label: "RecordingWriteFailureStopTests")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        let manager = TestSupport.isolatedModelManager(
            modelsDirectory: tempRoot.appendingPathComponent("Models"),
            label: "RecordingWriteFailureStopTests")
        try TestSupport.installFakeModel(into: manager)
        transcription = TranscriptionService(
            store: store, modelManager: manager,
            diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "RecordingWriteFailureStopTests.diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "RecordingWriteFailureStopTests"),
            engine: StubWhisperEngine())
        session = RecordingSession()
        session.freeSpaceReader = { _ in plenty }
        writer = FakeAudioWriter()
        let defaults = UserDefaults(suiteName: "RecordingWriteFailureStopTests.language")!
        postRecording = PostRecordingCoordinator(
            store: store, transcription: transcription,
            llm: LLMSettings(defaults: UserDefaults(suiteName: "RecordingWriteFailureStopTests.llm")!))
        controller = QuickActionsController(
            session: session, store: store, transcription: transcription,
            languageSettings: RecordingLanguageSettings(defaults: defaults),
            postRecording: postRecording)
        controller.audioReturnPollInterval = .milliseconds(20)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func startRecording() async -> URL {
        let url = store.freshAudioURL(suggestedName: "Recording")
        await controller.startFakeRecordingForTesting(outputURL: url)
        session.setWriterForTesting(writer)
        return url
    }

    /// One second of audio behind a header `AVAudioFile` never got to finish:
    /// data size 0.
    private func unfinishedWAV() -> Data {
        var wav = Data("RIFF".utf8) + Data([0, 0, 0, 0]) + Data("WAVEfmt ".utf8)
        wav += Data([16, 0, 0, 0, 3, 0, 1, 0, 0x80, 0x3e, 0, 0, 0, 0xfa, 0, 0, 4, 0, 32, 0])
        wav += Data("data".utf8) + Data([0, 0, 0, 0]) + Data(count: 64_000)
        return wav
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out")
    }

    /// Records two seconds, then fills the disk until Mila stops by itself.
    private func recordUntilTheDiskIsFull() async throws {
        let url = await startRecording()
        let buffer = try halfSecond()
        // What a full disk leaves behind: the audio saved before it filled.
        let saved = try AVAudioFile(forWriting: url, settings: buffer.format.settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
        for _ in 0..<4 {
            try saved.write(from: buffer)
            await session.consumeMic(buffer)
        }
        session.freeSpaceReader = { _ in 0 }
        writer.fails = true
        for _ in 0..<10 { await session.consumeMic(buffer) }

        try await waitUntil { !controller.isRecording && !controller.isFinalizingRecording }
    }

    func test_lasting_failures_save_the_recording_and_say_why() async throws {
        try await recordUntilTheDiskIsFull()
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertTrue(transcription.lastError?.contains("disk is full") == true,
                      transcription.lastError ?? "nil")
        XCTAssertTrue(transcription.lastError?.contains(formatDuration(2)) == true,
                      transcription.lastError ?? "nil")
        XCTAssertEqual(controller.recordingStopNotice, transcription.lastError)
    }

    func test_a_drive_that_is_gone_at_stop_is_saved_and_repaired_when_it_returns() async throws {
        let url = await startRecording()
        try unfinishedWAV().write(to: url)

        let folder = url.deletingLastPathComponent()
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere)

        await controller.stopRecording()
        XCTAssertEqual(store.recordings.count, 1, "kept in memory")
        XCTAssertTrue(transcription.lastError?.contains("aren't saved yet") == true,
                      transcription.lastError ?? "nil")

        try FileManager.default.moveItem(at: elsewhere, to: folder)
        try await waitUntil { (try? AVAudioFile(forReading: url))?.length == 16_000 }
        try await waitUntil {
            RecordingStore(rootDirectory: tempRoot).recordings.count == 1
        }
    }

    // MARK: Without the naming sheet (#288)

    private func skipNamingSheet() {
        let name = "RecordingWriteFailureStopTests.storage"
        UserDefaults().removePersistentDomain(forName: name)
        let settings = RecordingStorageSettings(defaults: UserDefaults(suiteName: name)!)
        settings.skipsNamingSheet = true
        controller.storageSettings = settings
    }

    /// Mila stops by itself: the recording is opened, and the warning is still
    /// shown, in the window and on top of other apps.
    func test_without_the_naming_sheet_a_full_disk_still_says_why() async throws {
        skipNamingSheet()
        try await recordUntilTheDiskIsFull()
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertTrue(transcription.lastError?.contains("disk is full") == true,
                      transcription.lastError ?? "nil")
        XCTAssertEqual(controller.recordingStopNotice, transcription.lastError)
        XCTAssertNil(postRecording.pending)
        XCTAssertEqual(controller.takeSavedRecordingToOpen(), store.recordings.first?.id)
    }

    func test_without_the_naming_sheet_a_drive_that_is_gone_still_says_so_and_keeps_the_recording() async throws {
        skipNamingSheet()
        let (_, reconnect) = try await stopWithoutTheDrive()
        XCTAssertTrue(transcription.lastError?.contains("aren't saved yet") == true,
                      transcription.lastError ?? "nil")
        XCTAssertEqual(controller.recordingStopNotice, transcription.lastError)
        XCTAssertNil(postRecording.pending)
        let id = try XCTUnwrap(store.recordings.first?.id)
        XCTAssertEqual(controller.takeSavedRecordingToOpen(), id)
        XCTAssertTrue(transcription.preparingTranscriptIDs.contains(id), "no Transcribe without the audio")

        try reconnect()
        try await waitUntil { RecordingStore(rootDirectory: tempRoot).recordings.map(\.id) == [id] }
        try await waitUntil { transcription.preparingTranscriptIDs.isEmpty }
    }

    /// It isn't transcribed, so once restored it has to offer Transcribe.
    func test_without_the_naming_sheet_a_trashed_recording_offers_transcribe_once_the_drive_is_back() async throws {
        skipNamingSheet()
        let (_, reconnect) = try await stopWithoutTheDrive()
        store.softDelete(try XCTUnwrap(store.recordings.first))
        try reconnect()
        try await waitUntil { !controller.isWaitingForRecordingsDrive }
        XCTAssertTrue(transcription.preparingTranscriptIDs.isEmpty)
    }

    /// The folder is back but the file isn't: the recording must still reach
    /// its end instead of waiting for the file forever.
    func test_a_drive_that_returns_without_the_file_does_not_wait_forever() async throws {
        let url = await startRecording()
        let folder = url.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        await controller.stopRecording()
        XCTAssertEqual(store.recordings.first?.status, .pending)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await waitUntil { store.recordings.first?.status == .failed }
        try await waitUntil { !controller.isWaitingForRecordingsDrive }
    }

    /// Stops with audio on a drive that is gone; returns the file and a way
    /// to bring the drive back.
    private func stopWithoutTheDrive() async throws -> (url: URL, reconnect: () throws -> Void) {
        let url = await startRecording()
        try Data(count: 8_192).write(to: url)
        let folder = url.deletingLastPathComponent()
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        await controller.stopRecording()
        XCTAssertTrue(controller.isWaitingForRecordingsDrive)
        return (url, { try FileManager.default.moveItem(at: elsewhere, to: folder) })
    }

    func test_a_recording_deleted_while_its_drive_is_away_does_not_come_back() async throws {
        let (url, reconnect) = try await stopWithoutTheDrive()
        store.permanentlyDelete(try XCTUnwrap(store.recordings.first))
        XCTAssertFalse(controller.isWaitingForRecordingsDrive, "nothing left to lose")

        try reconnect()
        try await waitUntil { !FileManager.default.fileExists(atPath: url.path) }
        XCTAssertEqual(RecordingStore(rootDirectory: tempRoot).recordings.count, 0)
    }

    /// Cancel in the rename sheet, which is up while Stop is still finishing
    /// the live transcript.
    func test_a_recording_deleted_before_stop_finishes_does_not_come_back() async throws {
        let url = await startRecording()
        try Data(count: 8_192).write(to: url)
        let folder = url.deletingLastPathComponent()
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        var wasWaiting = false
        let cancelled = postRecording.$pending.compactMap { $0 }.sink { [store, controller] recording in
            wasWaiting = controller!.isWaitingForRecordingsDrive
            store!.permanentlyDelete(recording)
        }
        defer { cancelled.cancel() }
        await controller.stopRecording()
        XCTAssertTrue(wasWaiting, "the storage folder must not change from here on")
        XCTAssertTrue(store.recordings.isEmpty)

        try FileManager.default.moveItem(at: elsewhere, to: folder)
        try await waitUntil { !FileManager.default.fileExists(atPath: url.path) }
    }

    /// As above, but the drive goes away only after Stop has looked for it.
    func test_a_recording_deleted_after_its_drive_vanished_during_the_drain_does_not_come_back() async throws {
        let url = await startRecording()
        try Data(count: 8_192).write(to: url)
        let folder = url.deletingLastPathComponent()
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        let cancelled = postRecording.$pending.compactMap { $0 }.sink { [store] recording in
            do { try FileManager.default.moveItem(at: folder, to: elsewhere) } catch { XCTFail("\(error)") }
            store!.permanentlyDelete(recording)
        }
        defer { cancelled.cancel() }
        await controller.stopRecording()
        XCTAssertTrue(store.recordings.isEmpty)

        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: elsewhere, to: folder)
        try await waitUntil { !FileManager.default.fileExists(atPath: url.path) }
    }

    /// The audio is there but its header still says 0 seconds and can't be
    /// repaired: the row must not claim nothing was recorded.
    func test_an_unrepaired_header_does_not_turn_saved_audio_into_zero_seconds() async throws {
        let url = await startRecording()
        let buffer = try halfSecond()
        for _ in 0..<4 { await session.consumeMic(buffer) }
        writer.fails = true
        await session.consumeMic(buffer)
        // Copied while still open, so the header is the one a failed close leaves.
        let open = tempRoot.appendingPathComponent("open.wav")
        let file = try AVAudioFile(forWriting: open, settings: buffer.format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        for _ in 0..<4 { try file.write(from: buffer) }
        try FileManager.default.copyItem(at: open, to: url)
        withExtendedLifetime(file) {}
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 0)

        var saved: TimeInterval?
        let presented = postRecording.$pending.compactMap { $0 }.sink { saved = $0.duration }
        defer { presented.cancel() }
        await controller.stopRecording()
        XCTAssertEqual(try XCTUnwrap(saved), 2, accuracy: 0.001)
    }

    func test_a_recording_in_the_trash_is_saved_but_not_transcribed() async throws {
        let (url, reconnect) = try await stopWithoutTheDrive()
        store.softDelete(try XCTUnwrap(store.recordings.first))

        try reconnect()
        try await waitUntil { !controller.isWaitingForRecordingsDrive }
        await controller.awaitFinalizeTails()
        XCTAssertEqual(store.recordings.first?.status, .failed)
        XCTAssertNil(store.recordings.first?.transcriptionFailureReason, "a pass ran")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}

final class RecordingWarningPanelTests: XCTestCase {

    /// A stop notice stays when the warning clears; a warning panel doesn't,
    /// even while an earlier notice is still undismissed.
    func test_a_cleared_warning_takes_down_only_a_warning_panel() {
        typealias C = RecordingWarningPanelCoordinator
        XCTAssertTrue(C.clearingHides(showingNotice: false))
        XCTAssertFalse(C.clearingHides(showingNotice: true))
    }

    /// Once per kind per recording: low space followed by failing writes is
    /// news, the same warning flickering is not.
    func test_the_panel_rises_once_per_kind_per_recording() {
        typealias C = RecordingWarningPanelCoordinator
        XCTAssertTrue(C.shouldShow(.lowSpace, shown: [], epoch: 1))
        let shown: Set<String> = [C.key(.lowSpace, epoch: 1)]
        XCTAssertFalse(C.shouldShow(.lowSpace, shown: shown, epoch: 1))
        XCTAssertTrue(C.shouldShow(.writeFailing(.unknown), shown: shown, epoch: 1))
        XCTAssertTrue(C.shouldShow(.lowSpace, shown: shown, epoch: 2))
        XCTAssertEqual(C.key(.writeFailing(.unknown), epoch: 1), C.key(.writeFailing(.diskFull), epoch: 1))
    }

    /// The first warning goes up before its cause is known.
    func test_a_panel_still_up_is_updated_with_the_cause_but_a_dismissed_one_stays_away() {
        typealias C = RecordingWarningPanelCoordinator
        let key = C.key(.writeFailing(.unknown), epoch: 1)
        XCTAssertTrue(C.shouldShow(.writeFailing(.diskFull), shown: [key], showing: key, epoch: 1))
        XCTAssertFalse(C.shouldShow(.writeFailing(.diskFull), shown: [key], showing: nil, epoch: 1))
    }

    func test_the_not_saved_panel_goes_when_only_low_space_is_left() {
        typealias C = RecordingWarningPanelCoordinator
        XCTAssertTrue(C.isOutdated(showing: C.key(.writeFailing(.diskFull), epoch: 1), by: .lowSpace, epoch: 1))
        XCTAssertFalse(C.isOutdated(showing: C.key(.lowSpace, epoch: 1), by: .writeFailing(.unknown), epoch: 1))
        XCTAssertFalse(C.isOutdated(showing: nil, by: .lowSpace, epoch: 1))
    }
}
