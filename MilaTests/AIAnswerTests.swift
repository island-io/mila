import XCTest
@testable import Mila

/// Reading what language models answer: JSON, often wrapped in prose or code
/// fences.
final class AIAnswerTests: XCTestCase {

    func test_parseActionItems_strict_json_array_round_trips() {
        let json = """
        [
          {"id":"a1","text":"Send the slides","speaker":"SPEAKER_00","timestamp_seconds":42.0,"source":"inferred"},
          {"id":"v1","text":"Remind Bob to file his expenses","speaker":null,"timestamp_seconds":120,"source":"voice_command"}
        ]
        """
        let items = AIAnswer.parseActionItems(from: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "a1")
        XCTAssertEqual(items[0].text, "Send the slides")
        XCTAssertEqual(items[0].speaker, "SPEAKER_00")
        XCTAssertEqual(items[0].timestampSeconds, 42.0, accuracy: 0.001)
        XCTAssertEqual(items[0].source, .llmInferred)
        XCTAssertEqual(items[1].id, "v1")
        XCTAssertNil(items[1].speaker)
        XCTAssertEqual(items[1].source, .voiceCommand)
    }

    func test_parseActionItems_extracts_array_from_prose_wrapper() {
        // The CLI sometimes prefixes "Here is the JSON:" even when told
        // to output JSON only. We pluck out the first balanced array
        // rather than insisting on a clean parse.
        let raw = """
        Here is the JSON you asked for:
        [{"id":"x","text":"Do the thing","speaker":null,"timestamp_seconds":0,"source":"inferred"}]
        That should cover it.
        """
        let items = AIAnswer.parseActionItems(from: raw)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "x")
        XCTAssertEqual(items[0].text, "Do the thing")
    }

    func test_parseActionItems_handles_code_fences() {
        let raw = """
        ```json
        [{"id":"f1","text":"Fenced item","speaker":null,"timestamp_seconds":0,"source":"inferred"}]
        ```
        """
        let items = AIAnswer.parseActionItems(from: raw)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "f1")
    }

    func test_parseActionItems_skips_items_with_missing_fields() {
        // The LLM occasionally emits items without an id or with an
        // empty text. Those are dropped rather than crashing the parser.
        let raw = """
        [
          {"text":"no id here","speaker":null,"timestamp_seconds":0,"source":"inferred"},
          {"id":"","text":"empty id","speaker":null,"timestamp_seconds":0,"source":"inferred"},
          {"id":"keep","text":"","speaker":null,"timestamp_seconds":0,"source":"inferred"},
          {"id":"good","text":"keeper","speaker":null,"timestamp_seconds":0,"source":"inferred"}
        ]
        """
        let items = AIAnswer.parseActionItems(from: raw)
        XCTAssertEqual(items.map(\.id), ["good"])
    }

    func test_parseActionItems_empty_array_yields_no_items() {
        XCTAssertTrue(AIAnswer.parseActionItems(from: "[]").isEmpty)
    }

    func test_parseActionItems_returns_empty_on_unparseable_output() {
        XCTAssertTrue(AIAnswer.parseActionItems(from: "I cannot find any action items.").isEmpty)
        XCTAssertTrue(AIAnswer.parseActionItems(from: "").isEmpty)
        XCTAssertTrue(AIAnswer.parseActionItems(from: "[unterminated").isEmpty)
    }

    func test_findFirstJSONArray_handles_nested_arrays() {
        // The outer array opens at idx 0 and closes after the inner
        // close-bracket — the parser must track depth, not just the
        // first close.
        let s = #"[{"id":"a","text":"hi","speaker":null,"timestamp_seconds":0,"source":"inferred","tags":["x","y"]}]"#
        let range = AIAnswer.findFirstJSONArray(in: s)
        XCTAssertNotNil(range)
        let extracted = String(s[range!])
        // The extracted string should round-trip through JSON decode.
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: extracted.data(using: .utf8)!))
    }

    func test_findFirstJSONArray_ignores_brackets_inside_strings() {
        // Bracket characters inside quoted strings must NOT mess with
        // depth tracking. This catches the "naive depth counter" bug.
        let s = #"prefix [{"id":"a","text":"He said [verbatim]","speaker":null,"timestamp_seconds":0,"source":"inferred"}] suffix"#
        let range = AIAnswer.findFirstJSONArray(in: s)
        XCTAssertNotNil(range)
        let extracted = String(s[range!])
        XCTAssertTrue(extracted.hasSuffix("]"))
        XCTAssertTrue(extracted.hasPrefix("["))
    }

    // MARK: - Summary and items together

    func test_parseEnvelope_reads_a_fenced_object_with_prose_around_it() {
        let parsed = AIAnswer.parseEnvelope(from: """
            Here is the result:
            ```json
            {"summary": " team sync ", "items": [{"id": "a", "text": "Send the deck"}]}
            ```
            """)
        XCTAssertEqual(parsed.summary, "team sync")
        XCTAssertEqual(parsed.items.map(\.text), ["Send the deck"])
    }

    func test_parseEnvelope_accepts_a_bare_list_of_items() {
        let parsed = AIAnswer.parseEnvelope(from: #"[{"id": "a", "text": "Send the deck"}]"#)
        XCTAssertEqual(parsed.summary, "")
        XCTAssertEqual(parsed.items.map(\.id), ["a"])
    }

    func test_parseEnvelope_finds_nothing_in_prose() {
        let parsed = AIAnswer.parseEnvelope(from: "Sorry, I can't help with that.")
        XCTAssertEqual(parsed.summary, "")
        XCTAssertTrue(parsed.items.isEmpty)
    }

    func test_findFirstJSONStructure_ignores_braces_and_quotes_inside_strings() throws {
        let raw = #"Sure: {"name": "a } and a \" quote"} done"#
        let range = try XCTUnwrap(AIAnswer.findFirstJSONStructure(in: raw, opening: "{", closing: "}"))
        XCTAssertEqual(String(raw[range]), #"{"name": "a } and a \" quote"}"#)
        XCTAssertNil(AIAnswer.findFirstJSONStructure(in: #"{"cut": "off"#, opening: "{", closing: "}"))
    }

    // MARK: - The user's notes

    func test_notes_that_are_empty_leave_the_prompt_alone() {
        XCTAssertEqual(AIAnswer.prompt("Output JSON.", withNotes: ""), "Output JSON.")
        XCTAssertEqual(AIAnswer.prompt("Output JSON.", withNotes: "  \n\t "), "Output JSON.")
    }

    /// An agenda reads like decisions already taken, so the model has to be
    /// told it is neither the transcript nor a source of action items.
    func test_notes_follow_the_prompt_and_are_marked_as_not_part_of_the_meeting() {
        let prompt = AIAnswer.prompt("Output JSON.", withNotes: "Agenda: the team in Canada.")
        XCTAssertTrue(prompt.hasPrefix("Output JSON."))
        XCTAssertTrue(prompt.contains("Agenda: the team in Canada."))
        XCTAssertTrue(prompt.contains("NOT part of the transcript"))
        XCTAssertTrue(prompt.contains("Do NOT summarise the notes"))
        XCTAssertTrue(prompt.contains("do NOT turn them into action items"))
    }
}
