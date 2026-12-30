import Combine
import XCTest
@testable import Mila

/// What the live transcript calls the people in it, when voices are saved from
/// earlier recordings.
@MainActor
final class LiveSpeakerLabelTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "LiveSpeakerLabelTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "LiveSpeakerLabelTests")!
        defaults.removePersistentDomain(forName: "LiveSpeakerLabelTests")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: "LiveSpeakerLabelTests")
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func seeded() -> LiveSpeakerDiarizer {
        let diarizer = LiveSpeakerDiarizer()
        diarizer.similarityThreshold = 0.7
        diarizer.seedPool(with: [("a", "Ann", [1, 0, 0, 0], 9), ("b", "Bob", [0, 1, 0, 0], 9)]
            .map { (id: $0.0, name: $0.1, centroid: $0.2, sampleCount: $0.3) })
        return diarizer
    }

    // MARK: Numbers

    /// Eight saved voices made the first stranger "Speaker I".
    func test_speakers_are_numbered_by_who_talks_first_not_by_who_is_saved() {
        let diarizer = seeded()
        XCTAssertEqual(diarizer.assign(embedding: [0, 0, 1, 0]), "SPEAKER_00", "a stranger")
        XCTAssertEqual(diarizer.assign(embedding: [0, 1, 0, 0]), "SPEAKER_01", "Bob")
        XCTAssertEqual(diarizer.assign(embedding: [0, 0, 0, 1]), "SPEAKER_02", "another stranger")
        XCTAssertEqual(diarizer.assign(embedding: [0, 0, 1, 0]), "SPEAKER_00")
        XCTAssertEqual(diarizer.currentProfiles().map(\.id).sorted(), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02"])
        XCTAssertEqual(diarizer.currentProfiles().first { $0.id == "SPEAKER_01" }?.profileName, "Bob")
    }

    // MARK: The first lines

    private func launch(_ diarizer: LiveSpeakerDiarizer, _ script: String, session: Int) async {
        await diarizer.launchDaemon(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                    session: session)
    }

    private func say(_ diarizer: LiveSpeakerDiarizer, at start: Double) {
        diarizer.submit(samples: [Float](repeating: 0.1, count: 1_600), startSeconds: start, endSeconds: start + 2)
    }

    private let answersThree = #"""
        sleep 0.3
        printf '{"ready":true}\n'
        for v in '1,0' '0,1' '1,0'; do read -r request; printf '{"embedding":[%s]}\n' "$v"; done
        read -r request
        """#

    /// The helper needs seconds to load, and the first line stayed without a name.
    func test_what_is_said_while_the_helper_loads_gets_a_speaker_too() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        let session = diarizer.beginSession()
        say(diarizer, at: 0)
        say(diarizer, at: 3)
        await launch(diarizer, answersThree, session: session)
        say(diarizer, at: 6)
        await diarizer.awaitPending()
        XCTAssertEqual(diarizer.intervals.map(\.start), [0, 3, 6])
        XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00"])
    }

    /// Nobody gets ahead of the lines that waited, not even by speaking the
    /// moment the helper is ready.
    func test_what_waited_comes_before_what_is_said_once_the_helper_is_ready() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        let session = diarizer.beginSession()
        say(diarizer, at: 0)
        say(diarizer, at: 3)
        var spoken: Task<Void, Never>?
        let ready = diarizer.$isReady.filter { $0 }.first().sink { _ in
            spoken = Task { @MainActor in self.say(diarizer, at: 6) }
        }
        await launch(diarizer, answersThree, session: session)
        await spoken?.value
        await diarizer.awaitPending()
        XCTAssertEqual(diarizer.intervals.map(\.start), [0, 3, 6])
        XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_00"])
        ready.cancel()
    }

    /// Stop never waits for a helper that is still loading, and what waited
    /// for it doesn't reach the next recording.
    func test_a_recording_that_ends_first_waits_for_nothing_and_leaves_nothing() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        _ = diarizer.beginSession()
        say(diarizer, at: 0)
        let clock = ContinuousClock(), before = clock.now
        await diarizer.awaitPending()
        XCTAssertLessThan(clock.now - before, .seconds(5))
        diarizer.stop()
        diarizer.reset()

        let session = diarizer.beginSession()
        say(diarizer, at: 9)
        await launch(diarizer, answersThree, session: session)
        await diarizer.awaitPending()
        XCTAssertEqual(diarizer.intervals.map(\.start), [9])
    }

    func test_a_helper_that_fails_to_load_keeps_nothing_waiting() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        say(diarizer, at: 0)
        await launch(diarizer, "exit 1", session: diarizer.beginSession())
        say(diarizer, at: 3)
        await diarizer.awaitPending()
        XCTAssertTrue(diarizer.intervals.isEmpty)
    }

    // MARK: Labels are not people

    private let labels = ["דובר א׳", "דובר ב'", "דובר 23", "speaker a", "Speaker B2", " SPEAKER_07 ", "\u{200F}דובר ח׳"]
    private let people = ["Speaker Johnson", "דובר", "דובר כהן", "Dana", "A"]

    func test_a_label_is_not_added_to_the_known_speakers_and_an_old_one_goes() throws {
        let file = root.appendingPathComponent("speaker-names.json")
        try JSONEncoder().encode(labels + ["Dana"]).write(to: file)
        let directory = SpeakerDirectory(directory: root)
        XCTAssertEqual(directory.names, ["Dana"])
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: file)), ["Dana"], "gone from disk")

        for label in labels { XCTAssertNil(directory.add(label), label) }
        XCTAssertEqual(directory.names, ["Dana"])
        for name in people { XCTAssertNotNil(directory.add(name), name) }
        XCTAssertEqual(Set(directory.names), Set(people))
    }

    func test_no_voice_is_saved_under_a_label_and_an_old_one_goes() throws {
        let settings = VoiceRecognitionSettings(defaults: defaults)
        settings.diarizationReady = { true }
        settings.isEnabled = true
        let voice = { (name: String) in
            VoiceProfile(id: UUID(), name: name, embedding: [1, 0], sampleCount: 2, createdAt: Date(), lastSeenAt: Date())
        }
        let file = root.appendingPathComponent("speaker-profiles.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode((labels + ["Dana"]).map(voice)).write(to: file)

        let store = SpeakerProfileStore(directory: root, settings: settings)
        XCTAssertEqual(store.profiles.map(\.name), ["Dana"])
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("דובר"), "gone from disk")

        for label in labels { store.updateProfile(name: label, embedding: [0, 1], sampleCount: 1) }
        store.renameProfile(from: "Dana", to: "Speaker C")
        XCTAssertEqual(store.profiles.map(\.name), ["Dana"])
        store.updateProfile(name: "Speaker Johnson", embedding: [0, 1], sampleCount: 1)
        XCTAssertEqual(store.profiles.count, 2)
    }
}
