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
                store: store, transcription: transcription))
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
        for name in ["diarization", "language", "llm", "live", "voice", "storage"] {
            UserDefaults().removePersistentDomain(forName: "\(Self.suite).\(name)")
        }
        try? FileManager.default.removeItem(at: tempRoot)
    }

    /// One line per entry: its live speaker and how many seconds it lasts.
    private func addRecording(_ lines: [(speaker: String?, seconds: Double)]
                                  = [("SPEAKER_00", 2), ("SPEAKER_01", 2), (nil, 2)]) throws -> Recording {
        let url = store.recordingsDirectory.appendingPathComponent("call.wav")
        _ = try TestSupport.writeSineWav(at: url, durationSeconds: 0.6)
        var end = 0.0
        let segments = lines.map { line in
            defer { end += line.seconds }
            return TranscriptSegment(start: end, end: end + line.seconds, text: "line", speaker: line.speaker)
        }
        let recording = Recording(title: "call", duration: end, source: .microphone,
                                  audioFileName: url.lastPathComponent, status: .completed,
                                  segments: segments, fullText: "one two three")
        store.add(recording)
        return recording
    }

    private func labelled(_ recording: Recording, _ speakers: [String?]) -> [TranscriptSegment] {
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
        let recording = try addRecording([("SPEAKER_00", 2), ("SPEAKER_01", 3), (nil, 1), (nil, 2)])
        controller.speakerPassForTesting = { [self] in
            store.reassignSegmentSpeaker(segmentID: $0.segments[2].id, toSpeaker: "SPEAKER_00",
                                         recordingID: $0.id)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00", "SPEAKER_01"])
    }

    /// The pass hears two people where the user has just said there is one.
    func test_speakers_merged_during_the_pass_stay_merged() async throws {
        let recording = try addRecording([("SPEAKER_00", 2), ("SPEAKER_01", 4), (nil, 2)])
        store.setSpeakerName("Alice", forSpeaker: "SPEAKER_00", recordingID: recording.id)
        controller.speakerPassForTesting = { [self] in
            store.mergeSpeakers(from: "SPEAKER_01", into: "SPEAKER_00", recordingID: $0.id)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
        XCTAssertEqual(row.segments.prefix(2).map { $0.speaker.flatMap { row.speakerNames[$0] } }, ["Alice", "Alice"])
        XCTAssertNotNil(row.segments[2].speaker, "the missing label came in")
    }

    /// With this many live speakers the pass normally replaces all labels,
    /// because some of them are one person heard as two. A helper that was only
    /// slow at the end must not cost the recording that. The pass hears nobody
    /// in the two short lines at the end: they keep a speaker all the same.
    /// Voice recognition has given both halves of Bob his name.
    func test_after_a_timeout_too_many_live_speakers_are_still_joined() async throws {
        let recording = try addRecording([("SPEAKER_00", 2), ("SPEAKER_01", 3), ("SPEAKER_02", 2),
                                          ("SPEAKER_03", 2), (nil, 2), ("SPEAKER_02", 0.5), ("SPEAKER_04", 0.5)])
        for (id, name) in [("SPEAKER_01", "Alice"), ("SPEAKER_00", "Bob"), ("SPEAKER_02", "Bob")] {
            store.setSpeakerName(name, forSpeaker: id, recordingID: recording.id)
        }
        let named = try XCTUnwrap(store.recordings.first)
        controller.speakerPassForTesting = { [self] in
            labelled($0, ["SPEAKER_01", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01", "SPEAKER_00", nil, nil])
        }

        controller.finalizeTail(for: named, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_01", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01",
                                                "SPEAKER_00", "SPEAKER_01", "SPEAKER_02"])
        XCTAssertEqual(store.recordings.first?.speakerNames, ["SPEAKER_00": "Alice", "SPEAKER_01": "Bob"])
    }

    /// Joining them must not undo anything: a name that would disappear, or a
    /// correction made during the pass.
    func test_after_a_timeout_nothing_the_user_did_is_undone_by_joining_speakers() async throws {
        for what in ["name", "correction"] {
            let recording = try addRecording([("SPEAKER_00", 2), ("SPEAKER_01", 3), ("SPEAKER_02", 2),
                                              ("SPEAKER_03", 2), (nil, 2)])
            controller.speakerPassForTesting = { [self] in
                if what == "name" { store.setSpeakerName("Bob", forSpeaker: "SPEAKER_03", recordingID: $0.id) }
                if what == "correction" {
                    store.reassignSegmentSpeaker(segmentID: $0.segments[4].id, toSpeaker: "SPEAKER_01",
                                                 recordingID: $0.id)
                }
                return labelled($0, ["SPEAKER_01", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01", "SPEAKER_00"])
            }

            controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
            await controller.awaitFinalizeTails()

            XCTAssertEqual(speakers(recording.id),
                           ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02", "SPEAKER_03", "SPEAKER_01"], what)
            store.permanentlyDelete(recording)
        }
    }

    /// "Retry missing parts" adds lines to the transcript, also during the pass.
    func test_lines_added_during_the_pass_do_not_cost_the_others_their_labels() async throws {
        let recording = try addRecording()
        controller.speakerPassForTesting = { [self] in
            var row = $0
            row.segments.insert(TranscriptSegment(start: 1.9, end: 2, text: "recovered"), at: 1)
            store.update(row)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", nil, "SPEAKER_01", "SPEAKER_01"])
    }

    /// The same for the ordinary pass, which replaces every label.
    func test_lines_added_during_an_ordinary_pass_do_not_cost_the_others_their_labels() async throws {
        let recording = try addRecording((0..<4).map { ("SPEAKER_0\($0)", 2) })
        controller.speakerPassForTesting = { [self] in
            var row = $0
            row.segments.insert(TranscriptSegment(start: 1.9, end: 2, text: "recovered"), at: 1)
            store.update(row)
            return labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", nil, "SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
    }

    /// Turns the summary on, with an LLM that answers "summary".
    private func summarizeEveryRecording() throws -> RecordingSummarizer {
        let settings = LLMSettings(defaults: UserDefaults(suiteName: "\(Self.suite).llm")!)
        settings.tool = .claude
        let live = try XCTUnwrap(controller.liveAISettings)
        live.enabled = true
        let summarizer = RecordingSummarizer(store: store, llmSettings: settings, liveAISettings: live,
                                             runLLM: { _, _, _, _, _, _, _, _, _, _, _ in "summary" })
        controller.llmSettings = settings
        controller.summarizer = summarizer
        return summarizer
    }

    /// Nothing in Recently Deleted goes to an LLM, including one deleted while
    /// the pass was running.
    func test_a_recording_moved_to_the_trash_during_the_pass_is_not_summarized() async throws {
        let recording = try addRecording()
        let summarizer = try summarizeEveryRecording()
        controller.speakerPassForTesting = { [self] in
            store.softDelete($0)
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"], "ready for a restore")
        await summarizer.awaitInFlight(recording.id)
        let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
        XCTAssertNil(row.summary)
        XCTAssertEqual(row.audioFileName, "call.m4a", "compressed all the same")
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

    /// A line added by "Retry missing parts" is no correction, so the ordinary
    /// pass still joins the speakers.
    func test_a_line_added_while_the_drive_is_away_does_not_cancel_the_ordinary_pass() async throws {
        let recording = try addRecording((0..<4).map { ("SPEAKER_0\($0)", 2) })
        controller.speakerPassForTesting = { [self] in
            labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTailWhenAudioIsBack(for: recording, liveTranscriptIsAuthoritative: true,
                                               driveWasGone: true)
        var row = recording
        row.segments.insert(TranscriptSegment(start: 1.9, end: 2, text: "recovered"), at: 1)
        store.update(row)

        try await waitUntil("the pass is done") { [self] in
            !transcription.isAwaitingSpeakerFinalization(recording.id)
        }
        XCTAssertEqual(speakers(recording.id),
                       ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
    }

    // MARK: - Names

    /// Voice recognition as the app connects it.
    private func connectVoiceProfiles() -> (SpeakerProfileStore, ObservedVoiceSnapshots) {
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
        return (profiles, snapshots)
    }

    /// Bob was recognised but none of the lines is his. Forgetting his voice
    /// here would leave it in his profile for good, and count it again when the
    /// recording is transcribed again.
    func test_a_named_speaker_without_a_line_can_still_be_taken_out_of_the_profile() async throws {
        let recording = try addRecording()
        let (profiles, snapshots) = connectVoiceProfiles()
        let voice: [Float] = [1, 0, 0, 0]
        profiles.updateProfile(name: "Bob", embedding: voice, sampleCount: 3)
        snapshots.record([("SPEAKER_05", voice, 2, nil)], for: recording.id)
        store.setSpeakerName("Bob", forSpeaker: "SPEAKER_05", recordingID: recording.id)
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"]) }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(profiles.profile(named: "Bob")?.sampleCount, 5)
        store.setSpeakerName(nil, forSpeaker: "SPEAKER_05", recordingID: recording.id)
        XCTAssertEqual(profiles.profile(named: "Bob")?.sampleCount, 3)
    }

    /// The pass says the two live speakers are one person, and the other one
    /// spoke more. The name typed while it ran must not disappear, nor be
    /// counted twice in the voice profile, nor spread to lines nobody named.
    func test_a_name_given_during_the_pass_stays_where_it_was_put() async throws {
        let recording = try addRecording()
        let (profiles, snapshots) = connectVoiceProfiles()
        let voice: [Float] = [1, 0, 0, 0]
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
        transcribeThreeLines()
        diarizer.reset()
        await launch(helper)
        for start in [0.0, 2, 4] { askForLabel(at: start) }
    }

    private func transcribeThreeLines() {
        transcriber.start(language: "en")
        transcriber.seedForTesting([0.0, 2, 4].map {
            LiveSegment(id: UUID(), startSeconds: $0, endSeconds: $0 + 2, text: "line", speaker: nil, stable: true)
        })
    }

    private func launch(_ helper: String) async {
        await diarizer.launchDaemon(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", helper])
        XCTAssertTrue(diarizer.isReady, String(describing: diarizer.lastError))
    }

    private func askForLabel(at start: Double) {
        diarizer.submit(samples: [Float](repeating: 0.1, count: 32_000),
                        startSeconds: start, endSeconds: start + 2)
    }

    /// Like `transcribeLive`, with the first line spoken before `helper` is
    /// ready. nil: it never is.
    private func transcribeLiveWhileTheHelperLoads(_ helper: String?, resets: Int = 1) async {
        transcribeThreeLines()
        for _ in 0..<resets { diarizer.reset() }
        askForLabel(at: 0)
        await diarizer.awaitPending()
        if let helper { await launch(helper) }
        for start in [2.0, 4] { askForLabel(at: start) }
    }

    /// Stop the recording in progress and start `name` before Stop is done.
    private func stopWhileStarting(_ name: String) async throws {
        let stop = Task { await controller.stopRecording() }
        try await waitUntil("Stop frees the record button") { controller.activeJob == .none }
        try await startRecording(name)
        XCTAssertTrue(controller.isFinalizingRecording, "\(name) starts while the other one still waits")
        await stop.value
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
        try await stopWhileStarting("Second")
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

    /// The next recording can start while the stuck helper is still waited for.
    /// Its audio so far is then labelled at once, before a new helper is ready.
    /// The app resets the diarizer once at the hand-over and once more when it
    /// connects the recording.
    func test_the_next_recording_gets_the_labels_its_opening_missed() async throws {
        for resets in [0, 1] {
            for helper in [workingHelper, nil] {
                let what = "\(resets) more resets, helper ready: \(helper != nil)"
                var passes: [UUID] = []
                controller.speakerPassForTesting = { [self] in
                    passes.append($0.id)
                    return labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"])
                }
                try await startRecording("First")
                try await transcribeLiveUntilTheHelperIsStuck()
                try await stopWhileStarting("Second")
                await transcribeLiveWhileTheHelperLoads(helper, resets: resets)
                await controller.stopRecording()
                await controller.awaitFinalizeTails()

                let second = try XCTUnwrap(store.recordings.first)
                XCTAssertTrue(passes.contains(second.id), what)
                XCTAssertEqual(second.segments.map(\.speaker), ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"], what)

                // The one after it starts from nothing, as it always did.
                try await startRecording("Third")
                await transcribeLiveWhileTheHelperLoads(workingHelper)
                await controller.stopRecording()
                await controller.awaitFinalizeTails()
                let third = try XCTUnwrap(store.recordings.first)
                XCTAssertEqual(third.segments.map(\.speaker), [nil, "SPEAKER_00", "SPEAKER_00"], what)
                XCTAssertFalse(passes.contains(third.id), "an ordinary cold start is no timeout: \(what)")
            }
        }
    }

    /// A third recording started during the second one's Stop.
    func test_a_missed_opening_is_not_forgotten_when_yet_another_recording_starts() async throws {
        controller.speakerPassForTesting = { [self] in labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"]) }
        try await startRecording("First")
        try await transcribeLiveUntilTheHelperIsStuck()
        try await stopWhileStarting("Second")
        diarizer.stopWaitLimit = .seconds(10)
        await transcribeLiveWhileTheHelperLoads(
            workingHelper.replacingOccurrences(of: "  printf", with: "  sleep 0.3; printf"))
        try await stopWhileStarting("Third")
        await controller.awaitFinalizeTails()

        let second = try XCTUnwrap(store.recordings.first)
        XCTAssertEqual(second.segments.map(\.speaker), ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00"])
        await controller.stopRecording()
        await controller.awaitFinalizeTails()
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

    // MARK: - With "Save without asking for a name" on (#288)

    /// The recording's page is up from the start of Stop and says "Getting the
    /// transcript ready". That ends with Stop, however long the late pass takes
    /// and however it ends.
    func test_a_stuck_helper_does_not_keep_the_opened_page_waiting() async throws {
        let storage = RecordingStorageSettings(defaults: UserDefaults(suiteName: "\(Self.suite).storage")!)
        storage.skipsNamingSheet = true
        controller.storageSettings = storage
        for ending in ["labels", "no labels", "moved to the trash", "deleted"] {
            var letThePassFinish = false
            controller.speakerPassForTesting = { [self] in
                try? await waitUntil("the pass may finish") { letThePassFinish }
                if ending == "moved to the trash" { store.softDelete($0) }
                if ending == "deleted" { store.permanentlyDelete($0) }
                return ending == "no labels" ? nil : labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
            }
            try await startRecording(ending)
            try await transcribeLiveUntilTheHelperIsStuck()
            var waiting: [Set<UUID>] = []
            let page = transcription.$preparingTranscriptIDs.sink { waiting.append($0) }
            await controller.stopRecording()

            let id = try XCTUnwrap(controller.takeSavedRecordingToOpen(), ending)
            XCTAssertTrue(waiting.contains([id]), "\(ending): it waited during Stop")
            XCTAssertEqual(store.recordings.first { $0.id == id }?.status, .completed, ending)
            XCTAssertTrue(transcription.isAwaitingSpeakerFinalization(id), "\(ending): the pass is running")
            XCTAssertEqual(transcription.preparingTranscriptIDs, [], "\(ending): during the pass")

            letThePassFinish = true
            await controller.awaitFinalizeTails()
            XCTAssertEqual(transcription.preparingTranscriptIDs, [], "\(ending): after the pass")
            page.cancel()
        }
    }

    /// The ordinary pass, for a recording with many live speakers, also when
    /// it has to wait for the recordings drive first.
    func test_speakers_merged_on_the_opened_page_during_the_pass_stay_merged() async throws {
        for driveWasGone in [false, true] {
            let recording = try addRecording((0..<4).map { ("SPEAKER_0\($0)", 2) })
            transcription.beginPreparingTranscript(recording.id)
            controller.speakerPassForTesting = { [self] in
                store.mergeSpeakers(from: "SPEAKER_03", into: "SPEAKER_00", recordingID: $0.id)
                return labelled($0, ["SPEAKER_00", "SPEAKER_00", "SPEAKER_00", "SPEAKER_01"])
            }

            controller.finalizeTailWhenAudioIsBack(for: recording, liveTranscriptIsAuthoritative: true,
                                                   driveWasGone: driveWasGone)
            XCTAssertEqual(transcription.preparingTranscriptIDs, [], "the page allows merging")
            try await waitUntil("the pass is done") { [self] in
                !transcription.isAwaitingSpeakerFinalization(recording.id)
            }
            XCTAssertEqual(speakers(recording.id), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02", "SPEAKER_00"],
                           "drive gone: \(driveWasGone)")
        }
    }

    // MARK: - Quitting during the pass

    /// The missing labels are not made up for: transcribing the recording again
    /// adds them. Everything else is as after quitting at any other time.
    func test_quitting_during_the_pass_leaves_a_finished_recording_that_gets_its_summary() async throws {
        // Connected before the recording: older ones are left alone.
        LLMSettings(defaults: UserDefaults(suiteName: "\(Self.suite).llm")!).tool = .claude
        var oldAppIsRunning = true
        controller.speakerPassForTesting = { [self] _ in
            try? await waitUntil("the old app is gone") { !oldAppIsRunning }
            return nil
        }
        try await startRecording("Quit")
        try await transcribeLiveUntilTheHelperIsStuck()
        await controller.stopRecording()
        let id = try XCTUnwrap(store.recordings.first?.id)
        store.setSpeakerName("Alice", forSpeaker: "SPEAKER_00", recordingID: id)
        let oldApp = try XCTUnwrap(controller)
        await transcription.shutdown()

        try launchApp()
        let row = try XCTUnwrap(store.recordings.first { $0.id == id })
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.fullText, "line line line")
        XCTAssertEqual(row.segments.map(\.speaker), ["SPEAKER_00", nil, nil])
        XCTAssertEqual(row.speakerNames, ["SPEAKER_00": "Alice"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioURL(for: row).path))
        XCTAssertFalse(transcription.isAwaitingSpeakerFinalization(id))

        let summarizer = try summarizeEveryRecording()
        summarizer.backfillIfNeeded()
        await summarizer.awaitInFlight(id)
        XCTAssertEqual(store.recordings.first { $0.id == id }?.summary, "summary")
        XCTAssertNotNil(store.prepareForRetranscription(id: id), "can be transcribed again")

        oldAppIsRunning = false
        await oldApp.awaitFinalizeTails()
    }

    /// Settings → Storage → "Compress existing recordings" replaces the WAV the
    /// pass is reading.
    func test_the_audio_is_not_compressed_during_the_pass() async throws {
        let recording = try addRecording()
        let audio = { [self] in store.recordings.first { $0.id == recording.id }?.audioFileName }
        store.isTranscriptEditBlocked = { [self] in transcription.isAwaitingSpeakerFinalization($0) }
        controller.speakerPassForTesting = { [self] in
            await store.compressRecordingAudio(id: $0.id)
            XCTAssertEqual(audio(), "call.wav")
            return labelled($0, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_01"])
        }

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true, liveDiarizerTimedOut: true)
        await controller.awaitFinalizeTails()

        XCTAssertEqual(audio(), "call.m4a", "compressed once the pass is done")
    }
}
