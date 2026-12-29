import XCTest
@testable import Mila

@MainActor
final class SpeakerDirectoryTests: XCTestCase {

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MilaTests-SpeakerDirectory-\(UUID())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    func test_add_trims_and_rejects_empty_input() {
        let dir = SpeakerDirectory(directory: tempRoot)
        XCTAssertEqual(dir.add("  Daniel  "), "Daniel")
        XCTAssertNil(dir.add("   "))
        XCTAssertNil(dir.add(""))
        XCTAssertEqual(dir.names, ["Daniel"])
    }

    func test_add_dedupes_case_insensitively_returning_canonical_spelling() {
        let dir = SpeakerDirectory(directory: tempRoot)
        XCTAssertEqual(dir.add("Daniel"), "Daniel")
        // Re-adding with different casing must NOT create a duplicate and
        // must hand back the existing spelling — the picker relies on this
        // to land typed names on the canonical entry.
        XCTAssertEqual(dir.add("daniel"), "Daniel")
        XCTAssertEqual(dir.names, ["Daniel"])
    }

    func test_names_stay_sorted() {
        let dir = SpeakerDirectory(directory: tempRoot)
        dir.add("noa")
        dir.add("Avi")
        dir.add("dana")
        XCTAssertEqual(dir.names, ["Avi", "dana", "noa"])
    }

    func test_remove_deletes_case_insensitively() {
        let dir = SpeakerDirectory(directory: tempRoot)
        dir.add("Daniel")
        dir.remove("DANIEL")
        XCTAssertTrue(dir.names.isEmpty)
    }

    func test_matches_filters_case_insensitively_and_empty_query_returns_all() {
        let dir = SpeakerDirectory(directory: tempRoot)
        dir.add("Daniel")
        dir.add("Dana")
        dir.add("Noa")
        XCTAssertEqual(dir.matches(for: "da"), ["Dana", "Daniel"])
        XCTAssertEqual(dir.matches(for: "  "), ["Dana", "Daniel", "Noa"])
        XCTAssertEqual(dir.matches(for: "zzz"), [])
    }

    // MARK: - The row Return picks

    /// "Dan" became "Daniel", and Daniel's voice was learned from Dan.
    func test_return_adds_the_typed_name_and_not_one_that_contains_it() {
        let list = SpeakerNameRows(query: " Dan ", names: ["Dana", "Daniel", "Noa"])
        XCTAssertEqual(list.rows, [.saved("Dana"), .saved("Daniel"), .add("Dan")])
        XCTAssertEqual(list.first, .add("Dan"))
    }

    func test_return_picks_the_same_name_in_another_spelling() {
        XCTAssertEqual(SpeakerNameRows(query: "daniel", names: ["Dana", "Daniel"]).first, .saved("Daniel"))
        XCTAssertEqual(SpeakerNameRows(query: "Jose  luis", names: ["José Luis"]).first, .saved("José Luis"))
        // The other spelling can still be added.
        XCTAssertEqual(SpeakerNameRows(query: "Jose", names: ["José"]).rows, [.saved("José"), .add("Jose")])
        XCTAssertEqual(SpeakerNameRows(query: "Jose", names: ["José", "Jose"]).first, .saved("Jose"))
    }

    func test_nothing_is_picked_before_typing() {
        let list = SpeakerNameRows(query: " ", names: ["Dana", "Noa"])
        XCTAssertEqual(list.rows, [.saved("Dana"), .saved("Noa")])
        XCTAssertNil(list.first)
    }

    func test_arrow_keys_go_round() {
        let rows = ["a", "b", "c"]
        XCTAssertEqual([rows.row(from: nil, down: true), rows.row(from: "a", down: true), rows.row(from: "c", down: true)], ["a", "b", "a"])
        XCTAssertEqual([rows.row(from: nil, down: false), rows.row(from: "a", down: false)], ["c", "c"])
        XCTAssertNil([String]().row(from: nil, down: true))
    }

    /// The best match is first in the import's list, but only a name typed in
    /// full means that voice.
    func test_an_imported_voice_is_merged_only_into_the_name_that_was_typed() {
        let candidates = ["Daniel", "Dan"].map {
            SpeakerProfileImportPlan.Candidate(profile: VoiceProfile(id: UUID(), name: $0, embedding: [1, 0], sampleCount: 1, createdAt: Date(), lastSeenAt: Date()), similarity: 0.9, nameMatches: false)
        }
        XCTAssertEqual(voiceNamed("dan", in: candidates), candidates[1].id)
        XCTAssertNil(voiceNamed("da", in: candidates))
        XCTAssertNil(voiceNamed("", in: candidates))
    }

    func test_names_persist_across_instances() {
        let first = SpeakerDirectory(directory: tempRoot)
        first.add("Daniel")
        first.add("Noa")

        let second = SpeakerDirectory(directory: tempRoot)
        XCTAssertEqual(second.names, ["Daniel", "Noa"])

        second.remove("Daniel")
        let third = SpeakerDirectory(directory: tempRoot)
        XCTAssertEqual(third.names, ["Noa"])
    }

    // MARK: "Your name"

    func test_your_name_replaces_the_spelling_it_added_and_does_not_come_back() {
        let suite = "SpeakerDirectoryTests.myName"
        UserDefaults().removePersistentDomain(forName: suite)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let directory = SpeakerDirectory(directory: FileManager.default.temporaryDirectory.appendingPathComponent("names-\(UUID())"))
        directory.add("Yossi")
        var voices: Set<String> = []
        func type(_ name: String) {
            // New each time: it also has to work after a relaunch.
            SpeakerIdentitySettings(defaults: defaults).setMyName(name, in: directory) { voices.contains($0) }
        }
        type("Dna")
        XCTAssertEqual(directory.names, ["Dna", "Yossi"])
        type("dana")
        type(" Dana ")
        XCTAssertEqual(directory.names, ["Dana", "Yossi"])
        XCTAssertEqual(SpeakerIdentitySettings(defaults: defaults).myName, "Dana")
        // Leaving the field again without a change.
        directory.remove("Dana")
        type("Dana")
        XCTAssertEqual(directory.names, ["Yossi"])
        // One that was there before isn't this field's to remove.
        type("Yossi")
        type("Dana")
        XCTAssertEqual(directory.names, ["Dana", "Yossi"])
        voices = ["Dana"]
        type("Dana Cohen")
        XCTAssertEqual(directory.names, ["Dana", "Dana Cohen", "Yossi"], "Mila recognizes Dana's voice")
    }
}
