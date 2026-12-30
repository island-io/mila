import XCTest
@testable import Mila

final class FilterRecordingsTests: XCTestCase {
    private func rec(_ title: String, _ text: String = "") -> Recording {
        Recording(title: title, source: .microphone, audioFileName: "\(UUID()).wav", fullText: text)
    }

    func test_empty_or_blank_query_returns_everything() {
        let all = [rec("A"), rec("B")]
        XCTAssertEqual(filterRecordings(all, search: "").count, 2)
        XCTAssertEqual(filterRecordings(all, search: "   ").count, 2)
    }

    func test_matches_title_or_transcript_case_insensitively() {
        let a = rec("Budget sync", "nothing relevant")
        let b = rec("Standup", "we discussed the BUDGET today")
        let c = rec("Lunch", "pizza")
        let hits = filterRecordings([a, b, c], search: "budget")
        XCTAssertEqual(Set(hits.map(\.id)), [a.id, b.id])
    }

    func test_diacritics_do_not_hide_a_match() {
        let a = rec("Café planning")
        XCTAssertEqual(filterRecordings([a], search: "cafe").count, 1)
        XCTAssertEqual(filterRecordings([a], search: "CAFÉ").count, 1)
    }

    func test_hebrew_niqqud_does_not_hide_a_match() {
        let pointed = rec("שָׁלוֹם עולם")
        let plain = rec("שלום עולם")
        XCTAssertEqual(filterRecordings([pointed], search: "שלום").count, 1)
        XCTAssertEqual(filterRecordings([plain], search: "שָׁלוֹם").count, 1)
    }

    func test_case_folding_does_not_follow_the_users_locale() {
        // Turkish case rules would map "I" to dotless "ı" and miss this.
        let a = rec("INVOICE Review")
        XCTAssertEqual(filterRecordings([a], search: "invoice").count, 1)
    }

    func test_finds_who_spoke_and_who_shared_it() {
        var named = rec("Weekly")
        named.speakerNames = ["SPEAKER_00": "Zoë", "SPEAKER_01": "דנה"]
        var shared = rec("Plan")
        shared.sharedBy = "Robin"
        let all = [named, shared, rec("Lunch")]
        XCTAssertEqual(filterRecordings(all, search: "zoe").map(\.id), [named.id])
        XCTAssertEqual(filterRecordings(all, search: "דנה").map(\.id), [named.id])
        XCTAssertEqual(filterRecordings(all, search: "robin").map(\.id), [shared.id])
        XCTAssertTrue(filterRecordings(all, search: "SPEAKER_00").isEmpty)
    }

    // MARK: - What a row says

    func test_a_row_says_waiting_until_its_turn() {
        var recording = rec("Weekly")
        func says(_ text: String) -> Bool {
            RecordingRowLabel.details(of: recording, isNaming: false).hasSuffix(" · " + text)
        }
        recording.status = .pending
        XCTAssertTrue(says("Waiting"))
        recording.status = .running
        XCTAssertTrue(says("Transcribing…"))
    }

    func test_an_imported_file_is_not_called_system_audio() {
        let named = Date(timeIntervalSince1970: 1_800_000_000)
        func source(_ file: String, _ source: RecordingSource = .systemAudio, app: String? = nil,
                    after seconds: TimeInterval = 1) -> String {
            var recording = Recording(title: "Talk", createdAt: named.addingTimeInterval(seconds),
                                      source: source, audioFileName: file)
            recording.appName = app
            return recording.sourceName
        }
        let ending = " 2027-01-15T08-00-00Z-0A1B2C"
        XCTAssertEqual(source("Talk\(ending).m4a"), "Imported file")
        XCTAssertEqual(source("System Audio\(ending).m4a"), "System audio")
        XCTAssertEqual(source("Music\(ending).m4a", app: "Music"), "System audio")
        XCTAssertEqual(source("Talk\(ending).m4a", after: -600), "System audio", "a part of a split")
        XCTAssertEqual(source("old.m4a"), "System audio")
        XCTAssertEqual(source("Talk\(ending).m4a", .microphone), "Microphone")
    }

    func test_query_is_trimmed_and_non_matches_are_dropped() {
        let a = rec("Roadmap")
        XCTAssertEqual(filterRecordings([a], search: "  road ").count, 1)
        XCTAssertTrue(filterRecordings([a], search: "zzz").isEmpty)
    }
}
