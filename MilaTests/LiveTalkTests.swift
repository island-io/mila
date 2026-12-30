import XCTest
import TranscriptionCore
@testable import Mila

/// What is said to Mila between "Say a change" and "Done talking" (#476) is
/// used for the drawing and never becomes part of the meeting.
@MainActor
final class LiveTalkTests: XCTestCase {
    private var root: URL!
    private var store: RecordingStore!
    private var engine: StubWhisperEngine!
    private var service: TranscriptionService!
    private var transcriber: LiveTranscriber!

    private let meeting = [Float](repeating: 0.05, count: 19_200)
    private let toMila = [Float](repeating: 0.07, count: 32_000)
    private let pause = [Float](repeating: 0, count: 16_000)

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "LiveTalkTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: root)
        let manager = TestSupport.isolatedModelManager(modelsDirectory: root.appendingPathComponent("Models"), label: "LiveTalkTests")
        try TestSupport.installFakeModel(into: manager)
        engine = StubWhisperEngine()
        service = TranscriptionService(
            store: store, modelManager: manager,
            diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "LiveTalkTests.diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "LiveTalkTests"),
            engine: engine)
        transcriber = LiveTranscriber(transcription: service)
    }

    override func tearDown() async throws {
        _ = transcriber.stop()
        await service.shutdown()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func startWithVAD() -> () -> [(samples: [Float], start: Double)] {
        var heard: [(samples: [Float], start: Double)] = []
        transcriber.useVAD = true
        transcriber.onUtteranceCaptured = { samples, start, _ in heard.append((samples, start)) }
        transcriber.start(language: "en")
        return { heard }
    }

    func test_words_said_to_mila_reach_no_utterance_and_the_clock_goes_on() async {
        let heard = startWithVAD()
        transcriber.ingest((meeting + pause)[...])
        XCTAssertTrue(transcriber.beginTalk())
        transcriber.ingest(toMila[...])
        XCTAssertEqual(transcriber.endTalk(), toMila)
        transcriber.ingest((meeting + pause)[...])
        await transcriber.transcribeNow()

        XCTAssertEqual(heard().count, 2)
        XCTAssertFalse(heard().contains { $0.samples.contains(0.07) })
        XCTAssertEqual(transcriber.talkRanges, [TalkRange(start: 2.2, end: 4.2)])
        XCTAssertGreaterThanOrEqual(heard().last?.start ?? 0, 4.19)
    }

    func test_an_unfinished_sentence_of_the_meeting_is_kept() async {
        let heard = startWithVAD()
        transcriber.ingest(meeting[...])
        XCTAssertTrue(transcriber.beginTalk())
        await transcriber.transcribeNow()
        XCTAssertEqual(heard().count, 1)
    }

    func test_fixed_windows_hear_silence_instead() async {
        await engine.setDefaultCanned([])
        transcriber.useVAD = false
        transcriber.start(language: "en")
        transcriber.ingest(meeting[...])
        XCTAssertTrue(transcriber.beginTalk())
        transcriber.ingest(toMila[...])
        transcriber.endTalk()
        transcriber.ingest(meeting[...])
        await transcriber.transcribeNow()

        let sent = await engine.transcribeCalls.last?.samples ?? []
        XCTAssertTrue(sent.contains(0.05))
        XCTAssertFalse(sent.contains(0.07))
        XCTAssertEqual(transcriber.talkRanges, [TalkRange(start: 1.2, end: 3.2)])
    }

    func test_stop_ends_a_talk_and_keeps_its_range_until_the_next_recording() {
        _ = startWithVAD()
        XCTAssertTrue(transcriber.beginTalk())
        transcriber.ingest(toMila[...])
        _ = transcriber.stop()
        XCTAssertEqual(transcriber.talkRanges, [TalkRange(start: 0, end: 2)])
        XCTAssertFalse(transcriber.beginTalk(), "nothing is running")
        transcriber.reset()
        XCTAssertTrue(transcriber.talkRanges.isEmpty)
    }

    /// The open drawing would otherwise save the slides again.
    func test_a_deleted_line_reaches_the_drawing_on_screen() async throws {
        let defaults = UserDefaults(suiteName: "LiveTalkTests.hub")!
        defaults.removePersistentDomain(forName: "LiveTalkTests.hub")
        let hub = VisualsHub(store: store, transcriber: transcriber, transcription: service, session: RecordingSession(),
                             language: RecordingLanguageSettings(defaults: defaults),
                             llm: LLMSettings(defaults: defaults, apiKeyKeychainKey: "LiveTalkTests"),
                             liveAI: LiveAISettings(defaults: defaults))
        let lines = [TranscriptSegment(start: 0, end: 1, text: "keep"), TranscriptSegment(start: 2, end: 3, text: "remove")]
        let slide = Slide(id: "s1", kind: .text, title: "T", text: "remove")
        let recording = Recording(title: "Call", source: .microphone, audioFileName: "call.wav", status: .completed,
                                  segments: lines, fullText: "keep remove",
                                  visuals: VisualBoard(versions: [.init(slides: [slide], note: "n")]))
        store.add(recording)
        let past = hub.controller(for: recording)
        XCTAssertNotNil(store.deleteSegments([lines[1].id], recordingID: recording.id))
        XCTAssertFalse(past.hasSlides)

        await engine.setDefaultCanned(lines)
        transcriber.start(language: "en")
        transcriber.ingest([Float](repeating: 0.3, count: 32_000)[...])
        await transcriber.transcribeNow()
        hub.live.draw()
        await hub.live.settle()
        guard case .failed = hub.live.state else { return XCTFail("no AI is connected: \(hub.live.state)") }
        transcriber.removeSegment(id: try XCTUnwrap(transcriber.segments.last).id)
        XCTAssertEqual(hub.live.state, .idle)
    }

    /// Transcribing the recording again reads the file, which still has the words.
    func test_transcribing_again_leaves_the_talk_out() async throws {
        let url = store.freshAudioURL(suggestedName: "Talk")
        try TestSupport.writeSineWav(at: url, durationSeconds: 1)
        let recording = Recording(title: "Call", source: .microphone, audioFileName: url.lastPathComponent,
                                  status: .pending, language: "en",
                                  visuals: VisualBoard(talks: [TalkRange(start: 1, end: 3)]))
        store.add(recording)
        let audio = [Float](repeating: 0.05, count: 16_000) + toMila + [Float](repeating: 0.05, count: 16_000)
        service.loadRecordingAudio = { _, _ in (audio, 0.07) }

        service.enqueue(recording)
        await service.waitForIdle(timeout: 30)

        let calls = await engine.transcribeCalls
        let samples = try XCTUnwrap(calls.first?.samples)
        XCTAssertTrue(samples[..<16_000].contains { $0 != 0 })
        XCTAssertFalse(samples[16_000..<48_000].contains { $0 != 0 })
    }
}
