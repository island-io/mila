import AppKit
import XCTest
@testable import Mila

/// Text is laid out by its first letter, so a Hebrew line that starts with an
/// English word needs a mark, and a name in the other language must not pull
/// the line around.
final class TextDirectionTests: XCTestCase {
    private let rtl = "\u{200F}", ltr = "\u{200E}"

    func test_a_hebrew_line_that_starts_in_english_is_marked() {
        XCTAssertEqual("API מוכן ביום שני.".directed(in: true), rtl + "API מוכן ביום שני.")
        XCTAssertEqual("הכול מוכן, API גם.".directed(in: true), "הכול מוכן, API גם.")
        XCTAssertEqual("Beta של العربية".directed(in: true), rtl + "Beta של العربية")
    }

    func test_english_stays_left_to_right() {
        XCTAssertEqual("Ship the API on Monday.".directed(in: true), "Ship the API on Monday.")
        XCTAssertEqual("דנה owns the deck and sends it.".directed(in: false), ltr + "דנה owns the deck and sends it.")
        XCTAssertEqual("12:30".directed(in: true), "12:30")
    }

    /// Each paragraph of a mixed summary on its own.
    func test_paragraphs_are_marked_one_by_one() {
        XCTAssertEqual("API מוכן\nAll good\n\nהכול".directed(in: true), rtl + "API מוכן\nAll good\n\nהכול")
    }

    func test_a_hebrew_name_does_not_move_an_english_line() {
        let line = String(SpeakerLine.content(name: "דנה", text: "Hello, everyone.", isRTL: false, size: 15).characters)
        XCTAssertEqual(line, ltr + "\u{2068}דנה\u{2069}  Hello, everyone.")
    }

    func test_an_english_name_does_not_move_a_hebrew_line() {
        let line = String(SpeakerLine.content(name: "Dana", text: "API מוכן.", isRTL: true, size: 15).characters)
        XCTAssertTrue(line.hasPrefix(rtl + "\u{2068}Dana\u{2069}  "), line)
    }

    func test_a_line_without_a_speaker_is_marked() {
        let line = String(SpeakerLine.content(name: nil, text: "API מוכן.", isRTL: true, size: 15).characters)
        XCTAssertEqual(line, rtl + "API מוכן.")
    }

    func test_copied_text_has_no_marks() {
        let pasteboard = NSPasteboard(name: .init("TextDirectionTests.\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString(rtl + "\u{2068}Dana\u{2069}  \u{2067}API מוכן.\u{2069}", forType: .string)
        TextDirection.removeMarks(from: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Dana  API מוכן.")
    }
}
