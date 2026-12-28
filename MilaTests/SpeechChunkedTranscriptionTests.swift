import XCTest
import TranscriptionCore
@testable import Mila

/// A detector that answers with fixed speech, and can run something while it
/// is "detecting".
private actor StubSpeechDetector: SpeechDetecting {
    let answer: [SpeechSpan]?
    private(set) var callCount = 0
    private var during: (@Sendable () async -> Void)?

    init(_ answer: [SpeechSpan]?) { self.answer = answer }

    func setDuring(_ work: @escaping @Sendable () async -> Void) { during = work }

    func speechSegments(_ samples: [Float]) async -> [SpeechSpan]? {
        callCount += 1
        await during?()
        return answer
    }
}

@MainActor
final class SpeechChunkingSettingsTests: XCTestCase {

    private let suite = "SpeechChunkingSettingsTests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func test_it_is_off_until_the_user_turns_it_on() {
        let settings = SpeechChunkingSettings(defaults: defaults)

        XCTAssertFalse(settings.isOn)
        XCTAssertFalse(settings.isEnabled(for: "he"))
        XCTAssertFalse(settings.isEnabled(for: "en"))
        XCTAssertNil(defaults.object(forKey: "transcription.speechChunking"),
                     "nothing is stored until the user chooses, so a later default can reach them")
    }

    func test_the_users_choice_is_stored_and_applies_to_every_language() {
        SpeechChunkingSettings(defaults: defaults).isOn = true

        let relaunched = SpeechChunkingSettings(defaults: defaults)

        XCTAssertTrue(relaunched.isOn)
        XCTAssertTrue(relaunched.isEnabled(for: "he"))
        XCTAssertTrue(relaunched.isEnabled(for: "en"))
    }

    func test_a_default_on_language_is_chunked_until_the_user_turns_it_off() {
        let settings = SpeechChunkingSettings(defaults: defaults, defaultOnLanguages: ["en"])
        XCTAssertTrue(settings.isEnabled(for: "en"))
        XCTAssertFalse(settings.isEnabled(for: "he"))
        XCTAssertTrue(settings.isOn, "the switch must not read off while English is chunked")

        settings.isOn = false

        XCTAssertFalse(settings.isEnabled(for: "en"))
        XCTAssertFalse(SpeechChunkingSettings(defaults: defaults, defaultOnLanguages: ["en"])
            .isEnabled(for: "en"))
    }
}

/// The batch pass with speech chunking (#465), through `enqueue` and a stub engine.
@MainActor
final class SpeechChunkedTranscriptionTests: XCTestCase {

    private var tempRoot: URL!
    private var store: RecordingStore!
    private var manager: ModelManager!
    private var stub: StubWhisperEngine!
    private var defaults: UserDefaults!

    private let suite = "SpeechChunkedTranscriptionTests"
    private let speech = [SpeechSpan(start: 1, end: 2), SpeechSpan(start: 8, end: 9)]
    private let planned = [SpeechSpan(start: 0.75, end: 2.25), SpeechSpan(start: 7.75, end: 9.25)]

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: suite)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        manager = TestSupport.isolatedModelManager(
            modelsDirectory: tempRoot.appendingPathComponent("Models"), label: suite)
        try TestSupport.installFakeModel(into: manager)
        stub = StubWhisperEngine()
        UserDefaults().removePersistentDomain(forName: "\(suite).chunking")
        defaults = UserDefaults(suiteName: "\(suite).chunking")
    }

    override func tearDown() async throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        for name in ["diarization", "remote", "models", "chunking"] {
            UserDefaults().removePersistentDomain(forName: "\(suite).\(name)")
        }
        try await super.tearDown()
    }

    private func makeService(settings: SpeechChunkingSettings?,
                             detector: StubSpeechDetector?) -> TranscriptionService {
        TranscriptionService(
            store: store,
            modelManager: manager,
            diarizationSettings: DiarizationSettings(
                defaults: .init(suiteName: "\(suite).diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: suite),
            speechChunking: settings,
            speechDetector: { detector },
            engine: stub)
    }

    private func switchedOn() -> SpeechChunkingSettings {
        let settings = SpeechChunkingSettings(defaults: defaults)
        settings.isOn = true
        return settings
    }

    /// Transcribes a ten-second recording and returns its stored row.
    private func transcribe(with service: TranscriptionService,
                            _ fixture: TestRecordingFixture? = nil) async throws -> Recording {
        let fixture = try fixture ?? TestRecordingFixture.make(in: store, durationSeconds: 10)
        service.enqueue(fixture.recording)
        await service.waitForIdle()
        return try XCTUnwrap(store.recordings.first { $0.id == fixture.recording.id })
    }

    private func assertOneWholeFileCall(file: StaticString = #filePath, line: UInt = #line) async {
        let calls = await stub.transcribeCalls
        let chunkCalls = await stub.chunkCalls
        XCTAssertEqual(calls.map(\.audioCtx), [0], file: file, line: line)
        XCTAssertEqual(calls.map { $0.samples.count }, [160_000], file: file, line: line)
        XCTAssertEqual(chunkCalls.count, 0, file: file, line: line)
    }

    func test_without_a_setting_the_whole_recording_goes_to_the_engine() async throws {
        let detector = StubSpeechDetector(speech)

        _ = try await transcribe(with: makeService(settings: nil, detector: detector))

        await assertOneWholeFileCall()
        let detections = await detector.callCount
        XCTAssertEqual(detections, 0)
    }

    func test_with_the_setting_off_the_whole_recording_goes_to_the_engine() async throws {
        let detector = StubSpeechDetector(speech)
        let settings = SpeechChunkingSettings(defaults: defaults)

        _ = try await transcribe(with: makeService(settings: settings, detector: detector))

        await assertOneWholeFileCall()
        let detections = await detector.callCount
        XCTAssertEqual(detections, 0)
    }

    func test_with_the_setting_on_the_engine_gets_one_call_with_the_planned_chunks() async throws {
        await stub.setDefaultCanned([TranscriptSegment(start: 8, end: 9, text: " chunked")])
        let service = makeService(settings: switchedOn(), detector: StubSpeechDetector(speech))

        let row = try await transcribe(with: service)

        let chunkCalls = await stub.chunkCalls
        let calls = await stub.transcribeCalls
        XCTAssertEqual(chunkCalls.count, 1)
        XCTAssertEqual(chunkCalls.first?.chunks, planned)
        XCTAssertEqual(chunkCalls.first?.language, "he")
        XCTAssertEqual(chunkCalls.first?.sampleCount, 160_000)
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.segments.map(\.start), [8])
    }

    func test_no_detected_speech_falls_back_to_the_whole_recording() async throws {
        let detector = StubSpeechDetector([])
        let service = makeService(settings: switchedOn(), detector: detector)

        _ = try await transcribe(with: service)

        let detections = await detector.callCount
        XCTAssertEqual(detections, 1, "the detector must have been asked")
        await assertOneWholeFileCall()
    }

    func test_an_unavailable_detector_falls_back_to_the_whole_recording() async throws {
        _ = try await transcribe(with: makeService(settings: switchedOn(), detector: nil))

        await assertOneWholeFileCall()
    }

    func test_only_default_on_languages_are_chunked_before_the_user_chooses() async throws {
        let settings = SpeechChunkingSettings(defaults: defaults, defaultOnLanguages: ["en"])

        _ = try await transcribe(with: makeService(settings: settings,
                                                   detector: StubSpeechDetector(speech)))

        await assertOneWholeFileCall()  // the recording is Hebrew
    }

    func test_a_default_on_language_is_chunked_before_the_user_chooses() async throws {
        let settings = SpeechChunkingSettings(defaults: defaults, defaultOnLanguages: ["he"])

        _ = try await transcribe(with: makeService(settings: settings,
                                                   detector: StubSpeechDetector(speech)))

        let chunkCalls = await stub.chunkCalls
        XCTAssertEqual(chunkCalls.count, 1)
    }

    /// Detection takes a while on a long file, and the engine is shared: a
    /// dictation or a live recording can load its own model meanwhile.
    func test_the_batch_model_is_loaded_again_after_detection() async throws {
        for answer in [speech, []] {
            stub = StubWhisperEngine()
            let detector = StubSpeechDetector(answer)
            let engine = try XCTUnwrap(stub)
            let other = tempRoot.appendingPathComponent("another-model.bin")
            await detector.setDuring {
                try? await engine.loadIfNeeded(modelURL: other, displayName: "another")
            }

            _ = try await transcribe(with: makeService(settings: switchedOn(), detector: detector))

            let detections = await detector.callCount
            let used = await engine.modelAtTranscribe
            XCTAssertEqual(detections, 1, "the other model is only loaded while detecting")
            XCTAssertEqual(used, manager.url(for: .ivritLarge), "detected: \(answer)")
        }
    }

    func test_cancelling_during_detection_transcribes_nothing() async throws {
        let detector = StubSpeechDetector(speech)
        let service = makeService(settings: switchedOn(), detector: detector)
        let fixture = try TestRecordingFixture.make(in: store, durationSeconds: 10)
        let id = fixture.recording.id
        await detector.setDuring { await service.cancel(recordingID: id) }

        let row = try await transcribe(with: service, fixture)

        let chunkCalls = await stub.chunkCalls
        let calls = await stub.transcribeCalls
        XCTAssertEqual(chunkCalls.count, 0)
        XCTAssertEqual(calls.count, 0)
        XCTAssertNotEqual(row.status, .completed)
    }
}
