import XCTest
@testable import Mila

/// A saved voice shows its name while recording, not only after Stop.
@MainActor
final class LiveRecognisedNameTests: XCTestCase {
    private func makeDiarizer() -> LiveSpeakerDiarizer {
        let diarizer = LiveSpeakerDiarizer()
        diarizer.similarityThreshold = 0.7
        diarizer.seedPool(with: [(id: "Ann", name: "Ann", centroid: [1, 0, 0, 0], sampleCount: 9)])
        return diarizer
    }

    func test_a_voice_has_its_name_once_it_surely_matched() {
        let diarizer = makeDiarizer()
        var published = 0
        let watch = diarizer.$recognisedNames.dropFirst().sink { _ in published += 1 }
        defer { watch.cancel() }

        XCTAssertEqual(diarizer.assign(embedding: [0.6, 0.8, 0, 0]), "SPEAKER_00")
        XCTAssertEqual(diarizer.recognisedNames, [:], "only close, so it may be somebody else")
        for _ in 0..<5 { _ = diarizer.assign(embedding: [1, 0, 0, 0]) }
        XCTAssertEqual(diarizer.recognisedNames, ["SPEAKER_00": "Ann"])
        XCTAssertEqual(published, 1, "once, not for every line (#280)")

        diarizer.forgetSeededProfiles()
        XCTAssertEqual(diarizer.recognisedNames, [:])
    }

    func test_reset_forgets_the_names() {
        let diarizer = makeDiarizer()
        _ = diarizer.assign(embedding: [1, 0, 0, 0])
        diarizer.reset()
        XCTAssertEqual(diarizer.recognisedNames, [:])
    }

    /// Stop hands over `speakerNames` as typed by the user. A recognized name
    /// in there would teach the voice twice (#204).
    func test_the_name_the_user_typed_wins_and_only_that_one_is_handed_over() async throws {
        let root = TestSupport.makeTempRoot(label: "LiveRecognisedNameTests")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(
            store: RecordingStore(rootDirectory: root),
            modelManager: TestSupport.isolatedModelManager(modelsDirectory: root.appendingPathComponent("Models"),
                                                           label: "LiveRecognisedNameTests"),
            diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "LiveRecognisedNameTests.diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "LiveRecognisedNameTests"),
            engine: StubWhisperEngine())
        let live = LiveTranscriber(transcription: service)
        live.setRecognisedNames(["SPEAKER_00": "Ann", "SPEAKER_01": "Bob"])
        XCTAssertEqual(live.shownNames, ["SPEAKER_00": "Ann", "SPEAKER_01": "Bob"])
        XCTAssertEqual(live.speakerNames, [:])

        live.nameSpeaker("SPEAKER_00", "Anna")
        live.nameSpeaker("SPEAKER_01", nil)
        XCTAssertEqual(live.shownNames, ["SPEAKER_00": "Anna"], "“Back to Speaker B” holds")
        XCTAssertEqual(live.speakerNames, ["SPEAKER_00": "Anna", "SPEAKER_01": ""], "so Stop doesn't name it either")

        live.reset()
        XCTAssertEqual(live.shownNames, [:])
        await service.shutdown()
    }
}
