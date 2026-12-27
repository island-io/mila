import XCTest
import TranscriptionCore
@testable import Mila

/// What the user does to a recording while its offline speaker pass is still
/// running, or while Mila waits for the recordings drive before starting it.
/// After a live-diarizer timeout that pass runs for every recording and can
/// take many minutes, so none of it may be undone when the pass ends.
@MainActor
final class FinalizeSpeakerPassTests: XCTestCase {

    private var tempRoot: URL!
    private var store: RecordingStore!
    private var transcription: TranscriptionService!
    private var controller: QuickActionsController!

    private static let suite = "FinalizeSpeakerPassTests"

    override func setUp() async throws {
        tempRoot = TestSupport.makeTempRoot(label: Self.suite)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        try FileManager.default.createDirectory(at: store.recordingsDirectory,
                                                withIntermediateDirectories: true)

        // Speaker detection reads as set up, whatever this build bundles; the
        // pass itself is replaced.
        let python = tempRoot.appendingPathComponent("python3.11")
        try Data().write(to: python)
        let site = tempRoot.appendingPathComponent("torch-site", isDirectory: true)
        for package in ["torch", "torchaudio"] {
            let folder = site.appendingPathComponent(package, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("__init__.py"))
        }
        let defaults = UserDefaults(suiteName: "\(Self.suite).diarization")!
        defaults.set(true, forKey: "diarization.enabled")

        let manager = TestSupport.isolatedModelManager(
            modelsDirectory: tempRoot.appendingPathComponent("Models"), label: Self.suite)
        transcription = TranscriptionService(
            store: store, modelManager: manager,
            diarizationSettings: DiarizationSettings(
                defaults: defaults,
                bootstrap: DiarizationBootstrap(bundledPython: python.path, sitePackages: site)),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: Self.suite),
            engine: StubWhisperEngine())
        controller = QuickActionsController(
            session: RecordingSession(), store: store, transcription: transcription,
            languageSettings: RecordingLanguageSettings(
                defaults: UserDefaults(suiteName: "\(Self.suite).language")!),
            postRecording: PostRecordingCoordinator(
                store: store, transcription: transcription,
                llm: LLMSettings(defaults: UserDefaults(suiteName: "\(Self.suite).llm")!)))
        controller.audioReturnPollInterval = .milliseconds(20)
        XCTAssertTrue(transcription.isDiarizationConfigured, "the pass must be due to run")
    }

    override func tearDown() async throws {
        for name in ["diarization", "language", "llm"] {
            UserDefaults().removePersistentDomain(forName: "\(Self.suite).\(name)")
        }
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func addRecording() throws -> Recording {
        let url = store.recordingsDirectory.appendingPathComponent("call.wav")
        try TestSupport.writeStereo48kSineWav(at: url, durationSeconds: 0.6)
        let segments = [TranscriptSegment(start: 0, end: 2, text: "one", speaker: "SPEAKER_00"),
                        TranscriptSegment(start: 2, end: 4, text: "two", speaker: "SPEAKER_01"),
                        TranscriptSegment(start: 4, end: 6, text: "three", speaker: nil)]
        let recording = Recording(title: "call", duration: 6, source: .microphone,
                                  audioFileName: url.lastPathComponent, status: .completed,
                                  segments: segments, fullText: "one two three")
        store.add(recording)
        return recording
    }

    private func labelled(_ recording: Recording, _ speakers: [String]) -> [TranscriptSegment] {
        var out = recording.segments
        for i in out.indices { out[i].speaker = speakers[i] }
        return out
    }

    private var srtURL: URL { store.recordingsDirectory.appendingPathComponent("call.srt") }

    private func speakers(_ id: UUID) -> [String?]? {
        store.recordings.first { $0.id == id }?.segments.map(\.speaker)
    }

    func test_the_pass_fills_in_missing_labels() async throws {
        let recording = try addRecording()
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"]) }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
    }

    func test_a_recording_deleted_during_the_pass_leaves_no_subtitles() async throws {
        for passSucceeds in [true, false] {
            let recording = try addRecording()
            controller.speakerPassForTesting = { [self] in
                store.permanentlyDelete($0)
                return passSucceeds ? labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"]) : nil
            }

            controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
            await controller.awaitFinalizeTails()

            XCTAssertFalse(FileManager.default.fileExists(atPath: srtURL.path), "pass succeeds: \(passSucceeds)")
            XCTAssertFalse(transcription.isAwaitingSpeakerFinalization(recording.id))
        }
    }

    func test_speaker_corrections_made_during_the_pass_are_kept() async throws {
        let recording = try addRecording()
        controller.speakerPassForTesting = { [self] in
            store.reassignSegmentSpeaker(segmentID: $0.segments[2].id, toSpeaker: "SPEAKER_00",
                                         recordingID: $0.id)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00"])
    }

    func test_a_name_given_during_a_pass_that_fails_stays_in_the_subtitles() async throws {
        let recording = try addRecording()
        controller.speakerPassForTesting = { [self] in
            store.setSpeakerName("Alice", forSpeaker: "SPEAKER_00", recordingID: $0.id)
            return nil
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertTrue(try String(contentsOf: srtURL, encoding: .utf8).contains("Alice"))
    }

    func test_speaker_corrections_made_while_the_drive_is_away_are_kept() async throws {
        let recording = try addRecording()
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_01", "SPEAKER_01", "SPEAKER_01"]) }
        let folder = store.recordingsDirectory
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere)

        controller.finalizeTailWhenAudioIsBack(for: recording, liveTranscriptIsAuthoritative: true,
                                               driveWasGone: true, liveDiarizerTimedOut: true)
        XCTAssertTrue(transcription.isAwaitingSpeakerFinalization(recording.id))
        store.reassignSegmentSpeaker(segmentID: recording.segments[2].id, toSpeaker: "SPEAKER_00",
                                     recordingID: recording.id)
        try FileManager.default.moveItem(at: elsewhere, to: folder)

        for _ in 0..<250 where transcription.isAwaitingSpeakerFinalization(recording.id) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(transcription.isAwaitingSpeakerFinalization(recording.id), "timed out")
        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00"])
    }
}
