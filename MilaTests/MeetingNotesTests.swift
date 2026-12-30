import XCTest
@testable import Mila

/// "Notes for the AI", typed during a recording.
///
/// They came from a real mix-up: a user pasted an agenda into the permanent
/// prompt, and every later recording's summary had the first meeting in it.
/// So the notes are used for one recording's summary and are never saved in the
/// settings. For a quit during the recording see `RecordingNoteTests`.
@MainActor
final class MeetingNotesTests: XCTestCase {

    func test_notes_reach_the_summary_of_their_own_recording_only() async throws {
        let root = TestSupport.makeTempRoot(label: "MeetingNotesTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "MeetingNotesTests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let store = RecordingStore(rootDirectory: root)
        let defaults = UserDefaults(suiteName: suite)!
        let llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        llm.tool = .claude
        var prompts: [String: String] = [:]
        let summarizer = RecordingSummarizer(
            store: store, llmSettings: llm, liveAISettings: LiveAISettings(defaults: defaults),
            runLLM: { _, prompt, transcript, _, _, _, _, _, _, _, _ in
                prompts[transcript] = prompt
                return "A summary."
            })
        for text in ["planning call", "sales call"] {
            let recording = Recording(title: text, source: .microphone, audioFileName: "\(text).wav",
                                      status: .completed, fullText: text)
            store.add(recording)
            if text == "planning call" { summarizer.setMeetingNotes(" FF = feature flag \n", for: recording.id) }
            summarizer.summarizeIfNeeded(recording)
            await summarizer.awaitInFlight(recording.id)
        }
        XCTAssertEqual(prompts["planning call"]?.contains("FF = feature flag"), true)
        XCTAssertEqual(prompts["sales call"]?.contains("BACKGROUND NOTES"), false)
    }

    /// A relaunch must not bring them back.
    func test_meetingContext_isNotPersisted() {
        let suite = "MeetingNotesTests.persist"
        UserDefaults().removePersistentDomain(forName: suite)
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let first = LiveAISettings(defaults: UserDefaults(suiteName: suite)!)
        first.meetingContext = "Sensitive agenda for one meeting"

        let relaunched = LiveAISettings(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(relaunched.meetingContext, "",
                       "per-meeting notes must not survive into a new app session")
        // Belt and braces: nothing under any key in that suite holds the text.
        for (key, value) in UserDefaults(suiteName: suite)!.dictionaryRepresentation() {
            if let string = value as? String {
                XCTAssertFalse(string.contains("Sensitive agenda"),
                               "notes leaked into UserDefaults under \(key)")
            }
        }
    }
}
