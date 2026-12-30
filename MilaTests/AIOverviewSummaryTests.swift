import XCTest
@testable import Mila

/// The notes on a recording's page: which way they read, and how the light
/// Markdown a model writes becomes lines (`SummaryLine`).
final class AIOverviewSummaryTests: XCTestCase {

    // MARK: - Text direction

    /// The block's direction follows the AI's TEXT, not the transcription
    /// language. A Hebrew recording summarised in English (the per-recording
    /// summary language) must read left-to-right; the old rule OR'd in
    /// `recordingLanguage == "he"` and pinned it to the right edge.
    func test_direction_follows_the_summary_text_not_the_recording_language() {
        let english = "The team agreed to ship next week and Dana owns the deck."
        XCTAssertFalse(AIOverviewSection.isRTL(summary: english, items: [], recordingLanguage: "he"),
                       "an English summary on a Hebrew recording reads LTR")
        let hebrew = "הצוות הסכים לשחרר בשבוע הבא ודנה אחראית על המצגת."
        XCTAssertTrue(AIOverviewSection.isRTL(summary: hebrew, items: [], recordingLanguage: "en"),
                      "a Hebrew summary on an English recording reads RTL")

        // Action items count toward the same single verdict for the block.
        let item = ActionItem(id: "a", text: "לשלוח את המצגת", speaker: nil,
                              timestampSeconds: 0, source: .llmInferred, addedAt: Date())
        XCTAssertTrue(AIOverviewSection.isRTL(summary: nil, items: [item], recordingLanguage: "en"))
    }

    /// With nothing to read yet — "Writing the summary" —
    /// the recording language is still the fallback, so it sits
    /// on the side the summary will most likely end up on.
    func test_direction_falls_back_to_recording_language_when_there_is_no_text() {
        XCTAssertTrue(AIOverviewSection.isRTL(summary: nil, items: [], recordingLanguage: "he"))
        XCTAssertFalse(AIOverviewSection.isRTL(summary: "", items: [], recordingLanguage: "en"))
        XCTAssertTrue(AIOverviewSection.isRTL(summary: "12:30 — …", items: [], recordingLanguage: "he"),
                      "digits and punctuation alone are not a verdict either")
    }

    func test_arabic_persian_urdu_and_yiddish_read_right_to_left_and_the_rest_dont() {
        for text in ["مرحبا بالجميع في Zoom", "سلام به همه", "سب کو سلام", "גוט מאָרגן", "שלום 12:30"] {
            XCTAssertTrue(text.isPredominantlyRTL, text)
            XCTAssertTrue(AIOverviewSection.isRTL(summary: text, items: [], recordingLanguage: "en"), text)
        }
        for text in ["Привет всем", "你好", "Ça été très élégant", "Hello שלום", "Привет שלום", "٣٤ 12 🎉 — …", ""] {
            XCTAssertFalse(text.isPredominantlyRTL, text)
        }
        XCTAssertTrue(AIOverviewSection.isRTL(summary: nil, items: [], recordingLanguage: "fa"))
        XCTAssertFalse("٣٤ 12 🎉 — …".hasLetters)
        XCTAssertTrue("Привет".hasLetters)
    }

    /// Mila has Hebrew words for its headings, and none in Arabic.
    func test_the_headings_mila_adds_are_hebrew_only_above_hebrew() {
        XCTAssertTrue(AIOverviewSection.isHebrew(summary: "שלום לכולם", items: []))
        XCTAssertFalse(AIOverviewSection.isHebrew(summary: "مرحبا بالجميع", items: []))
        let item = ActionItem(id: "a", text: "إرسال العرض", speaker: nil, timestampSeconds: 0, source: .llmInferred, addedAt: Date())
        let message = MeetingMessage(Recording(title: "r", source: .meeting, audioFileName: "a.wav", language: "ar",
                                               summary: "مرحبا بالجميع", actionItems: [item]))
        XCTAssertTrue(message.html.hasPrefix("<div dir=\"rtl\""))
        XCTAssertTrue(message.html.contains("<h3>Action items</h3>"))
    }

    // MARK: - Lines

    private func texts(_ summary: String) -> [String] { SummaryLine.lines(in: summary).map(\.text) }
    private func kinds(_ summary: String) -> [SummaryLine.Kind] { SummaryLine.lines(in: summary).map(\.kind) }

    func test_a_paragraph_becomes_one_bullet_per_sentence() {
        let summary = "We shipped the beta. Dana will send the deck. Yossi books the room."
        XCTAssertEqual(texts(summary), ["We shipped the beta.", "Dana will send the deck.", "Yossi books the room."])
        XCTAssertEqual(kinds(summary), [.bullet, .bullet, .bullet])
    }

    func test_one_sentence_stays_plain_text() {
        XCTAssertEqual(SummaryLine.lines(in: "Just one short note."),
                       [SummaryLine(kind: .text, text: "Just one short note.")])
        XCTAssertEqual(SummaryLine.lines(in: "just one clause with no period"),
                       [SummaryLine(kind: .text, text: "just one clause with no period")])
    }

    /// Splitting at every full stop once broke "3.5 million" in two.
    func test_numbers_abbreviations_and_addresses_are_not_split() {
        XCTAssertEqual(texts("The budget is 3.5 million. Next review is scheduled."),
                       ["The budget is 3.5 million.", "Next review is scheduled."])
        XCTAssertEqual(texts("The sync is at 3.30 p.m. and the budget is 1.5M."),
                       ["The sync is at 3.30 p.m. and the budget is 1.5M."])
        XCTAssertEqual(texts("Check acme.com and https://example.com/path for details."),
                       ["Check acme.com and https://example.com/path for details."])
    }

    /// The page draws its own bullets, so the written markers must go.
    func test_written_bullets_lose_their_markers() {
        for marker in ["-", "*", "•", "·"] {
            let summary = "\(marker) First point.\n\(marker) Second point. Still the second."
            XCTAssertEqual(texts(summary), ["First point.", "Second point. Still the second."], marker)
            XCTAssertEqual(kinds(summary), [.bullet, .bullet], marker)
        }
    }

    func test_nested_bullets_keep_their_level() {
        XCTAssertEqual(SummaryLine.lines(in: "- a\n  - b\n\t- c").map(\.level), [0, 1, 2])
    }

    func test_headings_and_text_are_told_apart() {
        let summary = "## Decisions\n\n**Next steps**\n- did a thing\n**Topic:** test"
        XCTAssertEqual(SummaryLine.lines(in: summary), [
            SummaryLine(kind: .heading, text: "Decisions"),
            SummaryLine(kind: .heading, text: "Next steps"),
            SummaryLine(kind: .bullet, text: "did a thing"),
            SummaryLine(kind: .text, text: "**Topic:** test"),
        ])
    }

    func test_bold_is_drawn_not_written_out() {
        XCTAssertEqual(String(SummaryLine(kind: .text, text: "**Topic:** test").formatted.characters), "Topic: test")
    }

    func test_nothing_to_read_gives_no_lines() {
        XCTAssertEqual(SummaryLine.lines(in: ""), [])
        XCTAssertEqual(SummaryLine.lines(in: "  \n "), [])
    }

    func test_action_items_are_copied_as_a_list() {
        let items = ["Send the deck", "Book a room"].map {
            ActionItem(id: $0, text: $0, speaker: nil, timestampSeconds: 0, source: .llmInferred, addedAt: Date())
        }
        XCTAssertEqual(AIOverviewSection.actionItemsText(items), "• Send the deck\n• Book a room")
    }
}
