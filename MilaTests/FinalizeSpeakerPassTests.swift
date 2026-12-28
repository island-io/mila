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
    private var transcriber: LiveTranscriber!
    private var diarizer: LiveSpeakerDiarizer!

    private static let suite = "FinalizeSpeakerPassTests"

    override func setUp() async throws {
        tempRoot = TestSupport.makeTempRoot(label: Self.suite)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try launchApp()
    }

    /// Everything over `tempRoot`, as a launch of Mila would build it.
    private func launchApp() throws {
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
        let liveSettings = LiveAISettings(defaults: UserDefaults(suiteName: "\(Self.suite).live")!)
        liveSettings.enabled = false
        liveSettings.forceLiveAIOnLowEndHardware = true
        transcriber = LiveTranscriber(transcription: transcription)
        diarizer = LiveSpeakerDiarizer()
        controller.liveAISettings = liveSettings
        controller.liveTranscriber = transcriber
        controller.liveDiarizer = diarizer
        diarizer.stopWaitLimit = .milliseconds(500)
        diarizer.killDelay = .milliseconds(200)
        XCTAssertTrue(transcription.isDiarizationConfigured, "the pass must be due to run")
    }

    override func tearDown() async throws {
        diarizer.stop()
        for name in ["diarization", "language", "llm", "live", "voice"] {
            UserDefaults().removePersistentDomain(forName: "\(Self.suite).\(name)")
        }
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func addRecording(lines: Int = 3) throws -> Recording {
        let url = store.recordingsDirectory.appendingPathComponent("call.wav")
        try TestSupport.writeStereo48kSineWav(at: url, durationSeconds: 0.6)
        let segments = [TranscriptSegment(start: 0, end: 2, text: "one", speaker: "SPEAKER_00"),
                        TranscriptSegment(start: 2, end: 4, text: "two", speaker: "SPEAKER_01"),
                        TranscriptSegment(start: 4, end: 6, text: "three", speaker: nil),
                        TranscriptSegment(start: 6, end: 8, text: "four", speaker: nil)].prefix(lines)
        let recording = Recording(title: "call", duration: 6, source: .microphone,
                                  audioFileName: url.lastPathComponent, status: .completed,
                                  segments: Array(segments), fullText: "one two three")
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

    /// One corrected line must not cost all the others their label.
    func test_the_pass_still_labels_the_lines_nobody_corrected() async throws {
        let recording = try addRecording(lines: 4)
        controller.speakerPassForTesting = { [self] in
            store.reassignSegmentSpeaker(segmentID: $0.segments[2].id, toSpeaker: "SPEAKER_00",
                                         recordingID: $0.id)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00", "SPEAKER_01"])
    }

    /// Nothing in Recently Deleted goes to an LLM, including one deleted while
    /// the pass was running.
    func test_a_recording_moved_to_the_trash_during_the_pass_is_not_summarized() async throws {
        let recording = try addRecording()
        let settings = LLMSettings(defaults: UserDefaults(suiteName: "\(Self.suite).llm")!)
        settings.tool = .claude
        let live = try XCTUnwrap(controller.liveAISettings)
        live.enabled = true
        let summarizer = RecordingSummarizer(store: store, llmSettings: settings, liveAISettings: live,
                                             runLLM: { _, _, _, _, _, _, _, _, _, _, _ in "summary" })
        controller.llmSettings = settings
        controller.summarizer = summarizer
        controller.speakerPassForTesting = { [self] in
            store.softDelete($0)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"], "ready for a restore")
        await summarizer.awaitInFlight(recording.id)
        XCTAssertNil(store.recordings.first { $0.id == recording.id }?.summary)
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
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"]) }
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

    // MARK: - Names

    /// The pass says the two live speakers are one person, and the other one
    /// spoke more. The name typed while it ran must not disappear, nor be
    /// counted twice in the voice profile, nor spread to lines nobody named.
    func test_a_name_given_during_the_pass_stays_where_it_was_put() async throws {
        let recording = try addRecording()
        let voice: [Float] = [1, 0, 0, 0]
        let settings = VoiceRecognitionSettings(defaults: UserDefaults(suiteName: "\(Self.suite).voice")!)
        settings.diarizationReady = { true }
        settings.isEnabled = true
        let profiles = SpeakerProfileStore(directory: tempRoot, settings: settings)
        let snapshots = ObservedVoiceSnapshots()
        VoiceProfileNaming.connect(
            store, to: profiles, snapshots: snapshots, settings: settings,
            offlineEmbedder: OfflineVoiceEmbedder(store: store, snapshots: snapshots, profiles: profiles,
                                                  settings: settings, matchThreshold: { 0.7 },
                                                  embed: { _, _ in [:] }))
        controller.onSpeakerIDsRekeyed = { snapshots.remapSpeakerIDs($1, in: $0) }
        profiles.updateProfile(name: "Alice", embedding: voice, sampleCount: 3)
        snapshots.record([("SPEAKER_00", [0, 1, 0, 0], 2, nil), ("SPEAKER_01", voice, 2, nil)],
                         for: recording.id)
        controller.speakerPassForTesting = { [self] in
            store.setSpeakerName("Alice", forSpeaker: "SPEAKER_01", recordingID: $0.id)
            return labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
        XCTAssertEqual(row.segments.map { $0.speaker.flatMap { row.speakerNames[$0] } }, [nil, "Alice", nil])
        XCTAssertEqual(row.segments[0].speaker, row.segments[2].speaker, "the missing label came in")
        XCTAssertNotNil(row.segments[0].speaker)
        XCTAssertEqual(profiles.profile(named: "Alice")?.sampleCount, 5, "her voice is counted once")

        store.setSpeakerName(nil, forSpeaker: try XCTUnwrap(row.segments[1].speaker), recordingID: row.id)
        XCTAssertEqual(profiles.profile(named: "Alice")?.sampleCount, 3, "and can still be taken back")
    }

    // MARK: - From Stop to the late labels

    /// Labels one utterance, then never answers again and ignores SIGTERM.
    private var stuckHelper: String {
        """
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        printf '{"ready":true}\\n'
        IFS= read -r line
        printf '{"embedding":[1,0,0]}\\n'
        exec sleep 60
        """
    }

    private var pidFile: URL { tempRoot.appendingPathComponent("helper.pid") }

    private let workingHelper = """
        printf '{"ready":true}\\n'
        while IFS= read -r line; do
          case "$line" in *shutdown*) exit 0 ;; esac
          printf '{"embedding":[1,0,0]}\\n'
        done
        """

    private func startRecording(_ name: String) async throws {
        let url = store.freshAudioURL(suggestedName: name)
        try TestSupport.writeStereo48kSineWav(at: url, durationSeconds: 0.6)
        await controller.startFakeRecordingForTesting(outputURL: url)
        XCTAssertTrue(controller.isRecording)
    }

    /// Three lines of live transcript, each sent to `helper` for a label.
    private func transcribeLive(labelledBy helper: String) async {
        let starts = [0.0, 2, 4]
        transcriber.start(language: "en")
        transcriber.seedForTesting(starts.map {
            LiveSegment(id: UUID(), startSeconds: $0, endSeconds: $0 + 2, text: "line", speaker: nil, stable: true)
        })
        diarizer.reset()
        await diarizer.launchDaemon(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", helper])
        XCTAssertTrue(diarizer.isReady, String(describing: diarizer.lastError))
        for start in starts {
            diarizer.submit(samples: [Float](repeating: 0.1, count: 32_000),
                            startSeconds: start, endSeconds: start + 2)
        }
    }

    private func transcribeLiveUntilTheHelperIsStuck() async throws {
        await transcribeLive(labelledBy: stuckHelper)
        try await waitUntil("the first label") { diarizer.intervals.count == 1 }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out: \(what)")
    }

    func test_a_stuck_helper_does_not_hold_up_stop_or_the_next_recording() async throws {
        var passes: [UUID] = []
        var letThePassFinish = false
        controller.speakerPassForTesting = { [self] in
            passes.append($0.id)
            try? await waitUntil("the pass may finish") { letThePassFinish }
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        try await startRecording("First")
        try await transcribeLiveUntilTheHelperIsStuck()
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))

        let pressed = Date()
        let stop = Task { await controller.stopRecording() }
        try await waitUntil("Stop frees the record button") { controller.activeJob == .none }
        try await startRecording("Second")
        XCTAssertTrue(controller.isFinalizingRecording, "the second one starts while the first still waits")
        await stop.value
        XCTAssertLessThan(Date().timeIntervalSince(pressed), 5)

        let first = try XCTUnwrap(store.recordings.first)
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(first.segments.map(\.speaker), ["SPEAKER_00", nil, nil], "the label it had is kept")
        XCTAssertTrue(transcription.isAwaitingSpeakerFinalization(first.id))
        try await waitUntil("the stuck helper is gone") { kill(pid, 0) != 0 }

        await transcribeLive(labelledBy: workingHelper)
        await diarizer.awaitPending()
        XCTAssertEqual(diarizer.intervals.count, 3, "the next recording's helper works")
        letThePassFinish = true
        await controller.awaitFinalizeTails()
        XCTAssertEqual(speakers(first.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])

        await controller.stopRecording()
        await controller.awaitFinalizeTails()
        let second = try XCTUnwrap(store.recordings.first { $0.id != first.id })
        XCTAssertEqual(second.segments.map(\.speaker), ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"])
        XCTAssertEqual(passes, [first.id], "the second recording needs no late pass")
    }

    /// Both at once: the drive is unplugged at Stop (#484) and the helper is
    /// stuck. The labels have to wait for the audio, not be given up.
    func test_the_late_labels_come_in_once_an_unplugged_drive_is_back() async throws {
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"]) }
        try await startRecording("Unplugged")
        try await transcribeLiveUntilTheHelperIsStuck()
        let elsewhere = tempRoot.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: store.recordingsDirectory, to: elsewhere)

        await controller.stopRecording()
        let recording = try XCTUnwrap(store.recordings.first)
        XCTAssertTrue(controller.isWaitingForRecordingsDrive)
        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", nil, nil])

        try FileManager.default.moveItem(at: elsewhere, to: store.recordingsDirectory)
        try await waitUntil("the labels") { speakers(recording.id) == ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"] }
        XCTAssertFalse(controller.isWaitingForRecordingsDrive)
    }

    // MARK: - Quitting during the pass

    func test_labels_cut_short_by_quitting_come_in_after_a_relaunch() async throws {
        try await startRecording("Quit")
        try await transcribeLiveUntilTheHelperIsStuck()
        controller.speakerPassForTesting = { [self] in
            store.setSpeakerName("Alice", forSpeaker: "SPEAKER_00", recordingID: $0.id)
            await transcription.shutdown()
            return nil
        }
        await controller.stopRecording()
        await controller.awaitFinalizeTails()
        let id = try XCTUnwrap(store.recordings.first?.id)

        try launchApp()
        XCTAssertEqual(speakers(id), ["SPEAKER_00", nil, nil])
        var passes = 0
        controller.speakerPassForTesting = { [self] in
            passes += 1
            return labelled($0, ["SPEAKER_01", "SPEAKER_00", "SPEAKER_00"])
        }
        await controller.resumeSpeakerPasses()
        XCTAssertEqual(speakers(id), ["SPEAKER_01", "SPEAKER_00", "SPEAKER_00"])
        XCTAssertEqual(store.recordings.first?.speakerNames, ["SPEAKER_01": "Alice"])

        try launchApp()
        controller.speakerPassForTesting = { _ in passes += 1; return nil }
        await controller.resumeSpeakerPasses()
        XCTAssertEqual(passes, 1, "done once is done")
    }

    /// What the user corrected before quitting isn't known any more, so the
    /// labels there are must all be kept.
    func test_a_pass_run_after_a_relaunch_changes_no_label_and_a_failed_one_is_not_repeated() async throws {
        for passSucceeds in [true, false] {
            var recording = try addRecording()
            recording.awaitsSpeakerPass = true
            store.update(recording)
            controller.speakerPassForTesting = { [self] in
                passSucceeds ? labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"]) : nil
            }

            await controller.resumeSpeakerPasses()

            let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
            XCTAssertEqual(row.segments.map(\.speaker),
                           ["SPEAKER_00", "SPEAKER_01", passSucceeds ? "SPEAKER_00" : nil])
            XCTAssertFalse(row.awaitsSpeakerPass)
        }
    }
}
