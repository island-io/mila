import XCTest
import TranscriptionCore
@testable import Mila

/// The batch pass decodes its audio off the main thread, so anything can
/// happen to the recording while it waits.
@MainActor
final class TranscriptionBackgroundLoadTests: XCTestCase {
    private var root: URL!
    private var store: RecordingStore!
    private var engine: LoadProbeEngine!
    private var service: TranscriptionService!

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "BackgroundLoad")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: root)
        let manager = TestSupport.isolatedModelManager(
            modelsDirectory: root.appendingPathComponent("Models"), label: "BackgroundLoad")
        try TestSupport.installFakeModel(into: manager)
        UserDefaults().removePersistentDomain(forName: "BackgroundLoad.diarization")
        engine = LoadProbeEngine()
        service = TranscriptionService(
            store: store,
            modelManager: manager,
            diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "BackgroundLoad.diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "BackgroundLoad"),
            engine: engine)
    }

    override func tearDown() async throws {
        await service.shutdown()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func test_audio_is_decoded_off_the_main_thread() async throws {
        let recording = try makeRecording()
        let threads = ThreadLog()
        let load = service.loadRecordingAudio
        service.loadRecordingAudio = { url, isCancelled in
            try await load(url) {
                threads.record(Thread.isMainThread)
                return isCancelled()
            }
        }

        service.enqueue(recording)
        await service.waitForIdle(timeout: 30)

        XCTAssertFalse(threads.values.isEmpty, "the loader must poll for a stop")
        XCTAssertFalse(threads.values.contains(true))
    }

    /// Whisper's auto-gain writes into the samples. A second reference to them
    /// anywhere would turn that write into a copy of the whole recording (#403).
    func test_samples_reach_the_engine_without_a_copy() async throws {
        let recording = try makeRecording()
        let loaded = AddressLog()
        let load = service.loadRecordingAudio
        service.loadRecordingAudio = { url, isCancelled in
            let audio = try await load(url, isCancelled)
            audio.samples.withUnsafeBufferPointer { loaded.record(UInt(bitPattern: $0.baseAddress)) }
            return audio
        }

        service.enqueue(recording)
        await service.waitForIdle(timeout: 30)

        let written = await engine.addressAfterWrite
        XCTAssertEqual(loaded.values, [try XCTUnwrap(written)])
    }

    func test_stop_during_loading_leaves_no_failure_and_loads_no_model() async throws {
        let recording = try makeRecording()
        let gate = holdLoader(.beforeDecoding)

        service.enqueue(recording)
        await fulfillment(of: [gate.entered], timeout: 30)
        XCTAssertTrue(service.deferTranscription(of: recording.id))
        gate.open()
        await service.waitForIdle(timeout: 30)

        try await assertStoppedCleanly(recording)
    }

    func test_stop_after_the_decode_starts_neither_whisper_nor_the_model_load() async throws {
        let recording = try makeRecording()
        let gate = holdLoader(.afterDecoding)

        service.enqueue(recording)
        await fulfillment(of: [gate.entered], timeout: 30)
        XCTAssertTrue(service.deferTranscription(of: recording.id))
        gate.open()
        await service.waitForIdle(timeout: 30)

        try await assertStoppedCleanly(recording)
    }

    func test_a_file_renamed_during_loading_is_still_transcribed() async throws {
        let recording = try makeRecording()
        let gate = holdLoader(.beforeDecoding)

        service.enqueue(recording)
        await fulfillment(of: [gate.entered], timeout: 30)
        var renamed = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
        let old = store.audioURL(for: renamed)
        renamed.audioFileName = "renamed-\(renamed.audioFileName)"
        try FileManager.default.moveItem(at: old, to: store.audioURL(for: renamed))
        store.update(renamed)
        gate.open()
        await service.waitForIdle(timeout: 30)

        XCTAssertEqual(store.recordings.first { $0.id == recording.id }?.status, .completed)
        XCTAssertNil(service.lastError)
    }

    func test_a_file_that_is_simply_missing_still_fails_the_recording() async throws {
        let recording = try makeRecording()
        try FileManager.default.removeItem(at: store.audioURL(for: recording))

        service.enqueue(recording)
        await service.waitForIdle(timeout: 30)

        XCTAssertEqual(store.recordings.first { $0.id == recording.id }?.status, .failed)
        XCTAssertNotNil(service.lastError)
    }

    func test_a_recording_deleted_during_loading_is_not_brought_back() async throws {
        for point in [HoldPoint.beforeDecoding, .afterDecoding] {
            let recording = try makeRecording()
            let gate = holdLoader(point)

            service.enqueue(recording)
            await fulfillment(of: [gate.entered], timeout: 30)
            store.permanentlyDelete(recording)
            gate.open()
            await service.waitForIdle(timeout: 30)

            XCTAssertNil(store.recordings.first { $0.id == recording.id }, "\(point)")
            XCTAssertNil(service.lastError, "\(point): nothing to report about a deleted recording")
            let calls = await engine.transcribeCalls
            XCTAssertEqual(calls, 0, "\(point)")
        }
    }

    func test_a_silent_recording_trashed_during_loading_is_not_deleted_for_good() async throws {
        let recording = try makeRecording(amplitude: 0)
        service.shouldAutoDropShortEmpty = { _, _ in true }
        let gate = holdLoader(.beforeDecoding)

        service.enqueue(recording)
        await fulfillment(of: [gate.entered], timeout: 30)
        store.softDelete(recording)
        gate.open()
        await service.waitForIdle(timeout: 30)

        let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id })
        XCTAssertTrue(row.isTrashed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioURL(for: row).path))
    }

    // MARK: - Helpers

    private enum HoldPoint { case beforeDecoding, afterDecoding }

    /// Make the next load wait for `gate.open()`.
    private func holdLoader(_ point: HoldPoint) -> LoadGate {
        let gate = LoadGate()
        let load = AudioConvert.loadForTranscription
        service.loadRecordingAudio = { url, isCancelled in
            if point == .beforeDecoding {
                await gate.pass()
                return try await load(url, isCancelled)
            }
            let audio = try await load(url, isCancelled)
            await gate.pass()
            return audio
        }
        return gate
    }

    private func makeRecording(amplitude: Float = 0.3) throws -> Recording {
        let url = store.freshAudioURL(suggestedName: "Load \(UUID().uuidString.prefix(8))")
        try TestSupport.writeSineWav(at: url, durationSeconds: 2, amplitude: amplitude)
        let recording = Recording(title: "Load", source: .microphone,
                                  audioFileName: url.lastPathComponent, status: .pending, language: "he")
        store.add(recording)
        return recording
    }

    private func assertStoppedCleanly(_ recording: Recording,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let row = try XCTUnwrap(store.recordings.first { $0.id == recording.id }, file: file, line: line)
        // Deferred by the user, not failed: see `markTranscriptionDeferred`.
        XCTAssertNotNil(row.transcriptionDeferredAt, file: file, line: line)
        XCTAssertNil(row.transcriptionFailureReason, file: file, line: line)
        XCTAssertNotEqual(row.status, .running, file: file, line: line)
        XCTAssertNil(service.lastError, file: file, line: line)
        let transcribes = await engine.transcribeCalls
        let loads = await engine.loadCalls
        XCTAssertEqual(transcribes, 0, file: file, line: line)
        XCTAssertEqual(loads, 0, file: file, line: line)
    }
}

/// Holds one load until the test lets it go.
private final class LoadGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "loader reached the gate")
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream(of: Void.self) }

    func pass() async {
        entered.fulfill()
        for await _ in stream { return }
    }

    func open() {
        continuation.yield()
        continuation.finish()
    }
}

private class ValueLog<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    var values: [Value] { lock.withLock { stored } }
    func record(_ value: Value) { lock.withLock { stored.append(value) } }
}

private final class ThreadLog: ValueLog<Bool>, @unchecked Sendable {}
private final class AddressLog: ValueLog<UInt>, @unchecked Sendable {}

/// Writes into the samples as `WhisperEngine`'s auto-gain does.
private actor LoadProbeEngine: TranscribingEngine {
    private(set) var loadCalls = 0
    private(set) var transcribeCalls = 0
    private(set) var addressAfterWrite: UInt?

    func loadIfNeeded(modelURL: URL, displayName: String) async throws { loadCalls += 1 }
    func shutdown() async {}

    func transcribe(samples: consuming [Float], language: String, audioCtx: Int32?,
                    progress: (@Sendable (Float) -> Void)?,
                    isCancelled: (@Sendable () -> Bool)?) async throws -> [TranscriptSegment] {
        transcribeCalls += 1
        samples.withUnsafeMutableBufferPointer { $0[0] *= 2 }
        addressAfterWrite = samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        return [TranscriptSegment(start: 0, end: 1, text: " hello")]
    }
}
