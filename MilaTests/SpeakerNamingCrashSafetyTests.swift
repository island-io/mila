import Combine
import TranscriptionCore
import XCTest
@testable import Mila

/// Sits where the library is encoded for `recordings.json`. Counts the
/// encodes, says how many ran on the main thread, and can stop the ones that
/// did not: while they are held, everything a speaker change writes ahead of
/// the library is on disk, and the library is not.
private final class EncodeTap: @unchecked Sendable {
    private let lock = NSCondition()
    private var total = 0
    private var onMain = 0
    private var beforeNextOnMain: (() -> Void)?
    private var refusing = false
    private var holding = false

    var totalEncodes: Int { locked { total } }
    var mainThreadEncodes: Int { locked { onMain } }

    /// Run `body` before the next encode on the main thread; nil forgets it.
    func beforeNextMainThreadEncode(_ body: (() -> Void)?) { locked { beforeNextOnMain = body } }
    func refuseEncodes(_ refuse: Bool) { locked { refusing = refuse } }

    /// Hold every encode that runs off the main thread until `release()`.
    func holdBackgroundEncodes() { locked { holding = true } }
    func release() {
        locked {
            holding = false
            lock.broadcast()
        }
    }

    func encode(_ recordings: [Recording]) throws -> Data {
        let body: (() -> Void)? = locked {
            total += 1
            guard Thread.isMainThread else {
                let deadline = Date(timeIntervalSinceNow: 10)
                while holding, lock.wait(until: deadline) {}
                return nil
            }
            onMain += 1
            defer { beforeNextOnMain = nil }
            return beforeNextOnMain
        }
        body?()
        if locked({ refusing }) { throw CocoaError(.fileWriteOutOfSpace) }
        return try RecordingStore.encodeLibrary(recordings)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Naming a speaker changes two files: the voice profile, then the library.
/// These pin that the library half never runs on the main thread, and that a
/// crash anywhere between the two leaves nothing a second naming can count
/// twice (#433).
///
/// The stores, the snapshots, the embedder and the wiring between them
/// (`VoiceProfileNaming`) are the app's own; only the Python call behind the
/// embedder is replaced. A crash is a copy of the folder taken at that
/// moment, opened by a second set of stores with nothing in memory.
@MainActor
final class SpeakerNamingCrashSafetyTests: XCTestCase {

    private var tempRoot: URL!
    private var suiteNames: [String] = []

    /// Alice's profile before the recording under test: three samples.
    private let aliceBefore: [Float] = [1, 0, 0, 0]
    /// Her voice as the recording observed it, over four utterances…
    private let aliceLive: [Float] = [0.8, 0.2, 0, 0]
    /// …and as a later extraction from the same audio hears it.
    private let aliceAgain: [Float] = [0.9, 0.1, 0.1, 0]
    private let bobLive: [Float] = [0, 0, 1, 0]

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: "SpeakerNamingCrashSafetyTests")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        for name in suiteNames { UserDefaults().removePersistentDomain(forName: name) }
        suiteNames.removeAll()
        try await super.tearDown()
    }

    // MARK: - Fixture

    /// One run of the app over `root`.
    @MainActor
    private final class Session {
        let root: URL
        let tap = EncodeTap()
        let store: RecordingStore
        let profiles: SpeakerProfileStore
        let snapshots = ObservedVoiceSnapshots()
        let settings: VoiceRecognitionSettings
        let embedder: OfflineVoiceEmbedder
        private let voices = Voices()

        final class Voices: @unchecked Sendable {
            private let lock = NSLock()
            private var byID: [String: [Float]] = [:]
            func set(_ new: [String: [Float]]) { lock.lock(); byID = new; lock.unlock() }
            func get() -> [String: [Float]] { lock.lock(); defer { lock.unlock() }; return byID }
        }

        init(root: URL, defaults: UserDefaults) {
            self.root = root
            settings = VoiceRecognitionSettings(defaults: defaults)
            settings.diarizationReady = { true }
            settings.isEnabled = true
            profiles = SpeakerProfileStore(directory: root, settings: settings)
            store = RecordingStore(rootDirectory: root,
                                   writer: RecordingLibraryWriter(encode: { [tap] in try tap.encode($0) }))
            embedder = OfflineVoiceEmbedder(store: store, snapshots: snapshots, profiles: profiles,
                                            settings: settings, matchThreshold: { 0.7 },
                                            embed: { [voices] _, _ in voices.get() })
            VoiceProfileNaming.connect(store, to: profiles, snapshots: snapshots,
                                       settings: settings, offlineEmbedder: embedder)
        }

        var recording: Recording { store.recordings[0] }

        func name(_ name: String?, _ rawID: String) {
            store.setSpeakerName(name, forSpeaker: rawID, recordingID: recording.id)
        }

        /// Name a speaker nobody has listened to since launch, so the voice
        /// is extracted from the audio again.
        func name(_ name: String, _ rawID: String, hearing voice: [Float]) async {
            voices.set([rawID: voice])
            self.name(name, rawID)
            await embedder.awaitPending()
            store.waitForPendingWrites()
        }

        /// What a batch pass does once it has segments: the row is written
        /// with new ids and no names, then the two completion hooks run.
        func pass(producing segments: [TranscriptSegment], hearing heard: [String: [Float]]) {
            var updated = recording
            let cleared = updated.speakerNames
            updated.segments = segments
            updated.speakerNames = [:]
            store.update(updated)
            voices.set(heard)
            embedder.notePassClearedSpeakerNames(cleared, for: updated.id)
            embedder.matchAfterPass(recordingID: updated.id)
        }

        func samples(_ name: String) -> Int { profiles.profile(named: name)?.sampleCount ?? 0 }
    }

    private func open(_ root: URL) -> Session {
        let suite = "SpeakerNamingCrashSafetyTests.\(UUID())"
        suiteNames.append(suite)
        return Session(root: root, defaults: UserDefaults(suiteName: suite)!)
    }

    private func segment(_ speaker: String, _ start: Double) -> TranscriptSegment {
        TranscriptSegment(start: start, end: start + 5, text: "line at \(start)", speaker: speaker)
    }

    /// A finished recording with `speakers`, each already observed (four
    /// utterances) the way the live diarizer leaves them, and a three-sample
    /// profile for Alice.
    private func makeSession(speakers: [String: [Float]]) throws -> Session {
        let root = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let s = open(root)
        let ids = speakers.keys.sorted()
        let rec = Recording(title: "Meeting", duration: 30, source: .microphone,
                            audioFileName: "meeting.wav", status: .completed,
                            segments: ids.enumerated().map { segment($1, Double($0) * 5) },
                            fullText: "…")
        s.store.add(rec)
        try Data([0]).write(to: s.store.audioURL(for: rec))
        s.profiles.updateProfile(name: "Alice", embedding: aliceBefore, sampleCount: 3)
        s.snapshots.record(ids.map { (id: $0, observedCentroid: speakers[$0]!, observedCount: 4,
                                      profileName: nil as String?) }, for: rec.id)
        return s
    }

    /// Where the crash happens, relative to the library write a speaker
    /// change ends with.
    private enum CrashPoint: CaseIterable {
        /// The profile is saved; nothing of the library write is on disk.
        case beforeTheLibraryWrite
        /// The library is written; nothing that follows it has run.
        case rightAfterTheLibraryWrite
        /// Everything the change sets off has finished.
        case afterEverything
    }

    /// Runs `change`, crashes at `point`, and starts the app again on what
    /// was on disk there.
    ///
    /// Both copies are taken on the main thread with no write in flight. A
    /// copy made from the writer's own thread overlaps what the main thread
    /// writes after handing the library over (the `.srt`), and copying a
    /// folder stops at a temporary file that is gone by the time it gets
    /// there. That left a "crash" with no library or no profiles in it.
    private func crash(_ point: CrashPoint, during change: @MainActor (Session) async -> Void,
                       in s: Session, line: UInt = #line) async throws -> Session {
        let fm = FileManager.default
        let early = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let late = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = s.root
        let encodes = s.tap.totalEncodes
        var copied: Result<Void, Error>?
        let takeEarly = { copied = Result { try fm.copyItem(at: root, to: early) } }
        // A library write on the main thread cannot be held: copy ahead of it.
        s.tap.beforeNextMainThreadEncode(takeEarly)
        s.tap.holdBackgroundEncodes()
        await change(s)
        s.tap.beforeNextMainThreadEncode(nil)
        if copied == nil { takeEarly() }
        s.tap.release()
        s.store.waitForPendingWrites()
        try copied?.get()
        try fm.copyItem(at: root, to: late)
        XCTAssertGreaterThan(s.tap.totalEncodes, encodes, "the change never wrote the library", line: line)
        switch point {
        case .beforeTheLibraryWrite:
            return open(early)
        case .rightAfterTheLibraryWrite:
            // The profile file of the first moment beside the library of the
            // second: nothing touches the profiles in between.
            let library = late.appendingPathComponent("recordings.json")
            _ = try fm.replaceItemAt(early.appendingPathComponent("recordings.json"), withItemAt: library)
            return open(early)
        case .afterEverything:
            return open(late)
        }
    }

    /// Runs `change` and starts the app again on every state it left on disk
    /// up to its last profile save: `profiles` publishes just before each
    /// save, when the file still holds the one before it.
    private func crashesBetweenProfileSaves(during change: @MainActor (Session) async -> Void,
                                            in s: Session) async throws -> [Session] {
        let fm = FileManager.default
        let root = s.root
        var copies: [Result<URL, Error>] = []
        let watch = s.profiles.$profiles.dropFirst().sink { [tempRoot] _ in
            let copy = tempRoot!.appendingPathComponent(UUID().uuidString, isDirectory: true)
            copies.append(Result {
                try fm.copyItem(at: root, to: copy)
                return copy
            })
        }
        s.tap.holdBackgroundEncodes()
        await change(s)
        watch.cancel()
        s.tap.release()
        s.store.waitForPendingWrites()
        return try copies.map { open(try $0.get()) }
    }

    /// `parts` are the observations the profile should hold, each counted once.
    private func assertProfile(_ name: String, in s: Session, _ message: String = "",
                               holds parts: (voice: [Float], count: Int)..., line: UInt = #line) {
        guard let profile = s.profiles.profile(named: name) else {
            return XCTFail("\(name) has no profile — \(message)", line: line)
        }
        XCTAssertEqual(profile.sampleCount, parts.reduce(0) { $0 + $1.count },
                       "\(name)'s sample count — \(message)", line: line)
        let total = Float(parts.reduce(0) { $0 + $1.count })
        for i in 0..<4 {
            let expected = parts.reduce(Float(0)) { $0 + $1.voice[i] * Float($1.count) } / total
            XCTAssertEqual(profile.embedding[i], expected, accuracy: 1e-4,
                           "\(name)'s voice, component \(i) — \(message)", line: line)
        }
    }

    // MARK: - Nothing encodes the library on the main thread

    /// `change` must reach the disk without encoding the library on the main
    /// thread.
    private func assertNoMainThreadEncode(_ s: Session, line: UInt = #line, _ change: () -> Void) {
        let before = s.tap.mainThreadEncodes
        change()
        XCTAssertEqual(s.tap.mainThreadEncodes - before, 0,
                       "whole-library encodes on the main thread", line: line)
        s.store.waitForPendingWrites()
        let onDisk = RecordingStore(rootDirectory: s.root).recordings.first
        XCTAssertEqual(onDisk?.speakerNames, s.recording.speakerNames, "names on disk", line: line)
        XCTAssertEqual(onDisk?.segments.map(\.speaker), s.recording.segments.map(\.speaker),
                       "speakers on disk", line: line)
    }

    func test_naming_and_unnaming_do_not_encode_the_library_on_the_main_thread() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        assertNoMainThreadEncode(s) { s.name("Alice", "SPEAKER_00") }
        XCTAssertEqual(s.recording.speakerNames, ["SPEAKER_00": "Alice"])
        assertNoMainThreadEncode(s) { s.name("Bob", "SPEAKER_00") }
        assertNoMainThreadEncode(s) { s.name(nil, "SPEAKER_00") }
        XCTAssertEqual(s.recording.speakerNames, [:])
    }

    func test_accepting_a_suggested_name_does_not_encode_the_library_on_the_main_thread() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        s.store.mergeSpeakerNameSuggestions(
            [SpeakerNameSuggestion(speaker: "SPEAKER_00", name: "Alice", evidence: "I'm Alice", origin: .transcript)],
            recordingID: s.recording.id)
        assertNoMainThreadEncode(s) {
            s.store.acceptSpeakerNameSuggestion(forSpeaker: "SPEAKER_00", recordingID: s.recording.id)
        }
        XCTAssertEqual(s.recording.speakerNames, ["SPEAKER_00": "Alice"])
    }

    func test_merging_speakers_does_not_encode_the_library_on_the_main_thread() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
        assertNoMainThreadEncode(s) {
            s.store.mergeSpeakers(from: "SPEAKER_01", into: "SPEAKER_00", recordingID: s.recording.id)
        }
        XCTAssertEqual(Set(s.recording.segments.map(\.speaker)), ["SPEAKER_00"])
    }

    func test_moving_a_speakers_last_line_does_not_encode_the_library_on_the_main_thread() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
        assertNoMainThreadEncode(s) {
            s.store.reassignSegmentSpeaker(segmentID: s.recording.segments[1].id, toSpeaker: "SPEAKER_00",
                                           recordingID: s.recording.id)
        }
        XCTAssertEqual(Set(s.recording.segments.map(\.speaker)), ["SPEAKER_00"])
    }

    func test_reattaching_a_name_does_not_encode_the_library_on_the_main_thread() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        assertNoMainThreadEncode(s) {
            s.store.reattachSpeakerName("Alice", toSpeaker: "SPEAKER_00", recordingID: s.recording.id)
        }
        XCTAssertEqual(s.recording.speakerNames, ["SPEAKER_00": "Alice"])
    }

    /// Stop on a recording with eight recognised voices. The background
    /// encode is held for the length of the loop, so what coalesces does not
    /// depend on how fast this machine encodes.
    func test_naming_many_speakers_automatically_costs_a_bounded_number_of_encodes() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        let diarizer = LiveSpeakerDiarizer()
        diarizer.similarityThreshold = 0.7
        diarizer.reset()
        let people = (0..<8).map { "Person \($0)" }
        let voice = { (i: Int) in (0..<8).map { Float($0 == i ? 1 : 0) } }
        for (i, person) in people.enumerated() {
            s.profiles.updateProfile(name: person, embedding: voice(i), sampleCount: 5)
        }
        diarizer.seedPool(with: s.profiles.seedEntries().filter { $0.name != "Alice" })
        for i in people.indices { _ = diarizer.assign(embedding: voice(i)) }
        let assigner = RecognisedSpeakerAssigner(store: s.store, diarizer: diarizer, snapshots: s.snapshots,
                                                 settings: s.settings,
                                                 profileStillStored: { s.profiles.profileExists(name: $0) })

        let (total, onMain) = (s.tap.totalEncodes, s.tap.mainThreadEncodes)
        s.tap.holdBackgroundEncodes()
        assigner.finish(recording: s.recording.id)
        s.tap.release()
        s.store.waitForPendingWrites()

        XCTAssertEqual(Set(s.recording.speakerNames.values), Set(people), "every voice was named")
        XCTAssertEqual(s.tap.mainThreadEncodes - onMain, 0, "encodes on the main thread")
        XCTAssertLessThanOrEqual(s.tap.totalEncodes - total, 2, "encodes for eight names")
        XCTAssertEqual(people.map(s.samples), Array(repeating: 6, count: 8))
    }

    // MARK: - A crash never leaves a voice counted twice

    /// Name a speaker, crash, and name them again if the name is gone.
    func test_a_named_speaker_is_counted_once_wherever_the_crash_falls() async throws {
        for point in CrashPoint.allCases {
            let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
            let after = try await crash(point, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
            guard point == .beforeTheLibraryWrite else {
                XCTAssertEqual(after.recording.speakerNames, ["SPEAKER_00": "Alice"], "\(point)")
                assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceLive, 4))
                continue
            }
            XCTAssertEqual(after.recording.speakerNames, [:], "\(point)")
            await after.name("Alice", "SPEAKER_00", hearing: aliceAgain)
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceAgain, 1))
        }
    }

    /// The same for somebody whose profile this naming created.
    func test_a_profile_the_lost_name_created_is_counted_once() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": bobLive])
        let after = try await crash(.beforeTheLibraryWrite, during: { $0.name("Bob", "SPEAKER_00") }, in: s)
        await after.name("Bob", "SPEAKER_00", hearing: bobLive)
        assertProfile("Bob", in: after, holds: (bobLive, 1))
    }

    /// The user may not repeat the lost name but correct it: the voice must
    /// not stay counted under the first one.
    func test_a_speaker_named_differently_after_the_crash_is_counted_under_the_new_name_only() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": bobLive])
        let after = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
        await after.name("Bob", "SPEAKER_00", hearing: bobLive)
        assertProfile("Bob", in: after, holds: (bobLive, 1))
        assertProfile("Alice", in: after, "the name that was lost", holds: (aliceBefore, 3))
    }

    func test_a_renamed_speaker_is_counted_once_wherever_the_crash_falls() async throws {
        for point in CrashPoint.allCases {
            let s = try makeSession(speakers: ["SPEAKER_00": bobLive])
            s.name("Alice", "SPEAKER_00")
            s.store.waitForPendingWrites()
            let after = try await crash(point, during: { $0.name("Bob", "SPEAKER_00") }, in: s)
            if point == .beforeTheLibraryWrite {
                XCTAssertEqual(after.recording.speakerNames, ["SPEAKER_00": "Alice"], "\(point)")
                await after.name("Bob", "SPEAKER_00", hearing: bobLive)
                assertProfile("Bob", in: after, "\(point)", holds: (bobLive, 1))
            } else {
                assertProfile("Bob", in: after, "\(point)", holds: (bobLive, 4))
            }
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3))
        }
    }

    /// The merge is lost, so the two speakers are back; the user names the
    /// second one instead of merging again.
    func test_a_merged_speaker_is_counted_once_wherever_the_crash_falls() async throws {
        for point in CrashPoint.allCases {
            let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
            s.name("Alice", "SPEAKER_00")
            s.store.waitForPendingWrites()
            let after = try await crash(point, during: {
                $0.store.mergeSpeakers(from: "SPEAKER_01", into: "SPEAKER_00", recordingID: $0.recording.id)
            }, in: s)
            guard point == .beforeTheLibraryWrite else {
                assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 4))
                continue
            }
            XCTAssertEqual(after.recording.segments.map(\.speaker), ["SPEAKER_00", "SPEAKER_01"], "\(point)")
            await after.name("Alice", "SPEAKER_01", hearing: aliceAgain)
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 1))
        }
    }

    /// Two clusters under one name, the first of which is on disk when the
    /// crash loses the second: only the second is counted again.
    func test_losing_one_of_two_speakers_with_the_same_name_keeps_the_other() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
        s.name("Alice", "SPEAKER_00")
        s.store.waitForPendingWrites()
        let after = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_01") }, in: s)
        XCTAssertEqual(after.recording.speakerNames, ["SPEAKER_00": "Alice"])
        await after.name("Alice", "SPEAKER_01", hearing: aliceAgain)
        assertProfile("Alice", in: after, holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 1))
    }

    /// A pass clears the names off the row and the re-match puts them back,
    /// without counting the voice again. Crash before that is on disk.
    func test_a_reattached_name_is_counted_once_wherever_the_crash_falls() async throws {
        for point in CrashPoint.allCases {
            let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
            s.name("Alice", "SPEAKER_00")
            s.store.waitForPendingWrites()
            s.pass(producing: [segment("SPEAKER_01", 0)], hearing: ["SPEAKER_01": aliceAgain])
            let after = try await crash(point, during: { await $0.embedder.awaitPending() }, in: s)
            XCTAssertEqual(s.recording.speakerNames, ["SPEAKER_01": "Alice"], "the name came back")
            guard point == .beforeTheLibraryWrite else {
                assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceLive, 4))
                continue
            }
            XCTAssertEqual(after.recording.speakerNames, [:], "\(point)")
            await after.name("Alice", "SPEAKER_01", hearing: aliceAgain)
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceAgain, 1))
        }
    }

    /// Renaming and merging save the profiles twice, once to take the voice
    /// out of the old name and once to add it to the new one.
    func test_a_crash_between_two_profile_saves_counts_nothing_twice() async throws {
        let renaming = try makeSession(speakers: ["SPEAKER_00": bobLive])
        renaming.name("Alice", "SPEAKER_00")
        renaming.store.waitForPendingWrites()
        let renamed = try await crashesBetweenProfileSaves(during: { $0.name("Bob", "SPEAKER_00") }, in: renaming)
        XCTAssertEqual(Set(renamed.map { $0.samples("Alice") }), [7, 3], "before and after the voice left Alice")
        for after in renamed {
            await after.name("Bob", "SPEAKER_00", hearing: bobLive)
            assertProfile("Bob", in: after, "renamed", holds: (bobLive, 1))
        }

        let merging = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
        merging.name("Alice", "SPEAKER_00")
        merging.name("Bob", "SPEAKER_01")
        merging.store.waitForPendingWrites()
        let merged = try await crashesBetweenProfileSaves(during: {
            $0.store.mergeSpeakers(from: "SPEAKER_01", into: "SPEAKER_00", recordingID: $0.recording.id)
        }, in: merging)
        XCTAssertEqual(Set(merged.map { $0.samples("Bob") }), [4, 0], "before and after the voice left Bob")
        for after in merged {
            await after.name("Alice", "SPEAKER_01", hearing: aliceAgain)
            assertProfile("Alice", in: after, "merged", holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 1))
        }
    }

    /// Naming the speaker again saves twice too: the lost contribution goes,
    /// then the new one arrives.
    func test_a_crash_while_a_lost_contribution_is_replaced_counts_nothing_twice() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        let second = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
        let voice = aliceAgain
        second.snapshots.record([(id: "SPEAKER_00", observedCentroid: voice, observedCount: 4,
                                  profileName: nil as String?)], for: second.recording.id)
        let crashes = try await crashesBetweenProfileSaves(during: { $0.name("Alice", "SPEAKER_00") }, in: second)
        XCTAssertEqual(Set(crashes.map { $0.samples("Alice") }), [7, 3], "before and after the lost one went")
        for after in crashes {
            await after.name("Alice", "SPEAKER_00", hearing: voice)
            assertProfile("Alice", in: after, holds: (aliceBefore, 3), (voice, 1))
        }
    }

    /// Un-naming takes the voice out before the library is written, so a
    /// crash can only lose the un-naming, never the subtraction.
    func test_an_unnamed_speaker_is_never_counted_twice() async throws {
        for point in CrashPoint.allCases {
            let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
            s.name("Alice", "SPEAKER_00")
            s.store.waitForPendingWrites()
            let after = try await crash(point, during: { $0.name(nil, "SPEAKER_00") }, in: s)
            if point == .beforeTheLibraryWrite { after.name(nil, "SPEAKER_00") }
            await after.name("Alice", "SPEAKER_00", hearing: aliceAgain)
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceAgain, 1))
        }
    }

    /// Several speakers named in a row, as the app does by itself when a
    /// recording ends, and none of it in the library when the crash comes.
    func test_a_lost_burst_of_names_is_counted_once_each() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": bobLive, "SPEAKER_02": aliceAgain])
        let copy = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        s.tap.holdBackgroundEncodes()
        s.name("Alice", "SPEAKER_00")
        s.name("Bob", "SPEAKER_01")
        s.name("Alice", "SPEAKER_02")
        try FileManager.default.copyItem(at: s.root, to: copy)
        s.tap.release()

        let after = open(copy)
        for (rawID, name, voice) in [("SPEAKER_00", "Alice", aliceLive), ("SPEAKER_01", "Bob", bobLive),
                                     ("SPEAKER_02", "Alice", aliceAgain)] {
            await after.name(name, rawID, hearing: voice)
        }
        assertProfile("Alice", in: after, holds: (aliceBefore, 3), (aliceLive, 1), (aliceAgain, 1))
        assertProfile("Bob", in: after, holds: (bobLive, 1))
    }

    /// The same crash twice: the note the second naming leaves is as good as
    /// the first one's.
    func test_crashing_again_on_the_second_naming_still_counts_once() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        let second = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
        second.snapshots.record([(id: "SPEAKER_00", observedCentroid: aliceLive, observedCount: 4,
                                  profileName: nil as String?)], for: second.recording.id)
        let third = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_00") }, in: second)
        await third.name("Alice", "SPEAKER_00", hearing: aliceAgain)
        assertProfile("Alice", in: third, holds: (aliceBefore, 3), (aliceAgain, 1))
    }

    // MARK: - …and nothing legitimate is taken back out

    /// A second cluster that really is the same person adds to the profile,
    /// in the same session and after a relaunch from any point.
    func test_a_second_speaker_given_the_same_name_still_counts() async throws {
        let same = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
        same.name("Alice", "SPEAKER_00")
        same.name("Alice", "SPEAKER_01")
        assertProfile("Alice", in: same, "same session", holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 4))

        for point in [CrashPoint.rightAfterTheLibraryWrite, .afterEverything] {
            let s = try makeSession(speakers: ["SPEAKER_00": aliceLive, "SPEAKER_01": aliceAgain])
            let after = try await crash(point, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
            await after.name("Alice", "SPEAKER_01", hearing: aliceAgain)
            assertProfile("Alice", in: after, "\(point)", holds: (aliceBefore, 3), (aliceLive, 4), (aliceAgain, 1))
        }
    }
    // MARK: - The note about a name that is not saved yet

    /// How many notes `speaker-profiles.json` holds, and for whom. Read from
    /// the file, because the file is all a crash leaves.
    private func notesOnDisk(_ s: Session) throws -> [String: Int] {
        let data = try Data(contentsOf: s.root.appendingPathComponent("speaker-profiles.json"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            (row["unsavedNames"] as? [Any]).map { (row["name"] as? String ?? "?", $0.count) }
        })
    }

    func test_the_note_is_on_disk_exactly_as_long_as_the_name_is_not() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        s.tap.holdBackgroundEncodes()
        s.name("Alice", "SPEAKER_00")
        XCTAssertEqual(try notesOnDisk(s), ["Alice": 1])
        s.tap.release()
        s.store.waitForPendingWrites()
        XCTAssertEqual(try notesOnDisk(s), [:])
        assertProfile("Alice", in: s, holds: (aliceBefore, 3), (aliceLive, 4))
    }

    func test_a_failed_library_write_keeps_the_note_until_one_succeeds() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        s.tap.refuseEncodes(true)
        s.name("Alice", "SPEAKER_00")
        s.store.waitForPendingWrites()
        XCTAssertEqual(try notesOnDisk(s), ["Alice": 1], "the name is not on disk")
        s.tap.refuseEncodes(false)
        s.store.rename(s.recording, to: "Another change")
        s.store.waitForPendingWrites()
        XCTAssertEqual(try notesOnDisk(s), [:])
    }

    /// Un-naming subtracts the contribution, so its note must not have it
    /// subtracted again after a crash. The same for a merged speaker, whose
    /// note was made under the id the merge retired.
    func test_unnaming_before_the_name_is_saved_takes_its_note_too() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": bobLive, "SPEAKER_01": aliceLive])
        s.tap.holdBackgroundEncodes()
        defer { s.tap.release() }
        s.name("Alice", "SPEAKER_01")
        s.name(nil, "SPEAKER_01")
        XCTAssertEqual(try notesOnDisk(s), [:])
        assertProfile("Alice", in: s, "un-named", holds: (aliceBefore, 3))

        s.name("Alice", "SPEAKER_01")
        s.store.mergeSpeakers(from: "SPEAKER_00", into: "SPEAKER_01", recordingID: s.recording.id)
        XCTAssertEqual(try notesOnDisk(s), ["Alice": 2])
        s.name(nil, "SPEAKER_01")
        XCTAssertEqual(try notesOnDisk(s), [:])
        assertProfile("Alice", in: s, "un-named after a merge", holds: (aliceBefore, 3))
    }

    /// Deleting the voice while its name is still being saved is final, and
    /// the confirmation that follows must not write it back.
    func test_a_profile_deleted_before_its_name_is_saved_stays_deleted() throws {
        let s = try makeSession(speakers: ["SPEAKER_00": bobLive])
        s.tap.holdBackgroundEncodes()
        s.name("Bob", "SPEAKER_00")
        s.profiles.deleteProfile(name: "Bob")
        s.tap.release()
        s.store.waitForPendingWrites()
        XCTAssertNil(open(s.root).profiles.profile(named: "Bob"))
        XCTAssertEqual(try notesOnDisk(s), [:])
    }

    /// A note left by a crash holds one recording's voice, and goes when that
    /// recording does.
    func test_deleting_the_recording_for_good_removes_a_note_a_crash_left() async throws {
        let s = try makeSession(speakers: ["SPEAKER_00": aliceLive])
        let after = try await crash(.beforeTheLibraryWrite, during: { $0.name("Alice", "SPEAKER_00") }, in: s)
        XCTAssertEqual(try notesOnDisk(after), ["Alice": 1])
        after.store.softDelete(after.recording)
        after.store.permanentlyDelete(after.recording)
        XCTAssertEqual(try notesOnDisk(after), [:])
        XCTAssertEqual(after.samples("Alice"), 7, "the profile itself is the user's to delete")
    }
}
