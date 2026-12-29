import SwiftUI
import XCTest
@testable import Mila

/// The summary, the name and the folder come from one AI call
/// (`RecordingSummarizer` with `RecordingOrganizer` and the save dialog,
/// connected as in the app). Only the AI is a stand-in.
@MainActor
final class NameWithSummaryTests: XCTestCase {
    private typealias Answer = RecordingOrganizer.Answer

    private var root: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var store: RecordingStore!
    private var llm: LLMSettings!
    private var liveAI: LiveAISettings!
    private var toasts: ToastCenter!
    private var dialog: PostRecordingCoordinator!
    private var organizer: RecordingOrganizer!
    private var summarizer: RecordingSummarizer!
    /// The prompts of the summary calls, and of the separate ones for a name.
    private var summaries: [String] = []
    private var separate: [RecordingOrganizer.Call] = []
    private var settled: [UUID] = []
    private var writeSummary: @MainActor () async throws -> String = { "" }
    private var nameIt: @MainActor () async throws -> String = { "{}" }

    private let temporary = "Recording at 14:05"
    private static let both = #"{"name": "Launch plan", "folder": "", "new_folder": "Marketing"}"#

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "NameWithSummaryTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "NameWithSummaryTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        llm.tool = .claude
        liveAI = LiveAISettings(defaults: defaults)
        (summaries, separate, settled) = ([], [], [])
        writeSummary = { Self.summary(with: Self.both) }
        nameIt = { #"{"name": "Second try", "folder": "", "new_folder": ""}"# }
        launch(RecordingStore(rootDirectory: root))
    }

    override func tearDown() async throws {
        await organizer.finish()
        store.waitForPendingWrites()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func launch(_ store: RecordingStore) {
        self.store = store
        toasts = ToastCenter()
        let service = TranscriptionService(
            store: store, modelManager: ModelManager(modelsDirectory: root.appendingPathComponent("Models"), defaults: defaults),
            diarizationSettings: DiarizationSettings(defaults: defaults),
            remoteSettings: RemoteTranscriptionSettings(defaults: defaults), engine: StubWhisperEngine())
        dialog = PostRecordingCoordinator(store: store, transcription: service)
        summarizer = RecordingSummarizer(store: store, llmSettings: llm, liveAISettings: liveAI) { [unowned self] _, prompt, _, _, _, _, _, _, _, _, _ in
            summaries.append(prompt)
            return try await writeSummary()
        }
        organizer = RecordingOrganizer(store: store, llm: llm, liveAI: liveAI, toasts: toasts, defaults: defaults) { [unowned self] call in
            separate.append(call)
            return try await nameIt()
        }
        organizer.connect(to: summarizer, saveDialog: dialog)
        organizer.onSettled = { [unowned self] in settled.append($0.id) }
        summarizer.onSummaryFinished = { [unowned self] in organizer.summaryFinished($0) }
        dialog.onSaved = { [unowned self] _ in organizer.userSaved() }
    }

    private static func summary(_ text: String = "We planned the launch.", with extra: String) -> String {
        """
        \(text)
        \(RecordingSummarizer.actionItemsSentinel)
        [{"id": "a", "text": "Book the room", "source": "inferred"}]
        \(Answer.marker)
        \(extra)
        """
    }

    @discardableResult
    private func add(_ title: String? = nil, wantsName: Bool = true, folder: String? = nil,
                     invite: MeetingInvite? = nil) -> Recording {
        let recording = Recording(
            title: title ?? temporary, duration: 120, source: .meeting, audioFileName: "\(UUID()).wav",
            status: .completed, fullText: "hello there", folder: folder,
            pendingOrganizing: PendingOrganizing(defaultTitle: temporary, wantsName: wantsName, wantsFolder: folder == nil),
            meetingInvite: invite)
        store.add(recording)
        return recording
    }

    private func invite(_ title: String) -> MeetingInvite {
        MeetingInvite(CalendarEvent(id: "1", title: title, start: Date(), end: Date()))
    }

    private func row(_ recording: Recording) -> Recording { store.recordings.first { $0.id == recording.id }! }

    private func summarize(_ recording: Recording) async {
        summarizer.summarizeIfNeeded(recording)
        await finish(recording)
    }

    private func finish(_ recording: Recording) async {
        await summarizer.awaitInFlight(recording.id)
        for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        await organizer.finish()
    }

    // MARK: One call

    func test_one_call_gives_the_summary_the_name_and_the_folder() async {
        let recording = add()
        await summarize(recording)
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertEqual(row(recording).folder, "Marketing")
        XCTAssertEqual(row(recording).summary, "We planned the launch.")
        XCTAssertEqual(row(recording).actionItems?.map(\.text), ["Book the room"])
        XCTAssertNil(row(recording).pendingOrganizing)
        XCTAssertFalse(row(recording).isNamedByUser)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertTrue(separate.isEmpty)
        XCTAssertEqual(settled, [recording.id])
        XCTAssertEqual(toasts.toasts.count, 1, "the folder, with Undo")
        toasts.toasts.first?.undo?()
        XCTAssertNil(row(recording).folder)
    }

    func test_the_same_rules_as_in_the_separate_call() async {
        llm.namePrompt = "Start with the customer."
        store.createFolder("Finance")
        writeSummary = { "Just a summary." }
        await summarize(add())
        for rule in ["name: 2 to 6 words in English", "Start with the customer.", "folder: the folder from the list",
                     "always in English", "- Finance (empty)", Answer.format] {
            XCTAssertTrue(summaries[0].contains(rule), rule)
            XCTAssertTrue(separate[0].prompt.contains(rule), rule)
        }
    }

    func test_only_what_is_missing_is_asked_for() async {
        await summarize(add("Budget", wantsName: false))
        XCTAssertFalse(summaries[0].contains("name: 2 to 6 words"))
        XCTAssertTrue(summaries[0].contains("The recording's name: Budget"))
        await summarize(add(folder: "Work"))
        XCTAssertFalse(summaries[1].contains("folder: the folder"))
        await summarize(add("Budget", wantsName: false, folder: "Work"))
        XCTAssertFalse(summaries[2].contains(Answer.marker))
        XCTAssertTrue(separate.isEmpty)
    }

    func test_no_folder_that_fits_is_an_answer_too() async {
        writeSummary = { Self.summary(with: #"{"name": "Launch plan", "folder": "", "new_folder": ""}"#) }
        let recording = add()
        await summarize(recording)
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertNil(row(recording).folder)
        XCTAssertNil(row(recording).pendingOrganizing)
        XCTAssertTrue(separate.isEmpty)
    }

    func test_a_new_folder_in_another_language_is_still_made_english() async {
        writeSummary = { Self.summary(with: #"{"name": "Launch plan", "folder": "", "new_folder": "שיווק"}"#) }
        nameIt = { #"{"new_folder": "Marketing"}"# }
        let recording = add()
        await summarize(recording)
        XCTAssertEqual(row(recording).folder, "Marketing")
    }

    func test_the_calendar_and_the_user_win() async {
        let meeting = add(invite: invite("Weekly sync"))
        await summarize(meeting)
        XCTAssertFalse(summaries[0].contains("name: 2 to 6 words"))
        XCTAssertEqual(row(meeting).title, "Weekly sync")

        // The event is found only now.
        organizer.findInvite = { [unowned self] _ in invite("Design review") }
        let found = add()
        await summarize(found)
        XCTAssertEqual(row(found).title, "Design review")

        organizer.findInvite = { _ in nil }
        let (named, filed) = (add(), add())
        writeSummary = { [unowned self] in
            store.rename(row(named), to: "Hiring")
            store.assign(row(filed), toFolder: "Work")
            return Self.summary(with: Self.both)
        }
        await summarize(named)
        await summarize(filed)
        XCTAssertEqual(row(named).title, "Hiring")
        XCTAssertTrue(row(named).isNamedByUser)
        XCTAssertEqual(row(filed).folder, "Work")
        XCTAssertEqual(summaries.count, 4, "neither needs another summary")
        XCTAssertTrue(separate.isEmpty)
    }

    // MARK: Custom prompts

    func test_a_prompt_with_the_title_costs_one_call_too() async {
        liveAI.summaryPrompt = "Write a haiku about {{TITLE}}."
        summarizer.awaitAutomaticUpdates = { [unowned self] id, includingTitle in
            includingTitle ? await organizer.nameFromCalendar(id) : false
        }
        let recording = add()
        writeSummary = { [unowned self] in
            // The dialog is saved with a typed name while the AI is busy, and
            // someone asks for the summary once more.
            store.rename(row(recording), to: "Hiring")
            store.createFolder("New")
            summarizer.regenerate(row(recording))
            return Self.summary("A haiku.", with: Self.both)
        }
        await summarize(recording)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(separate.count, 1, "only for the folder, because of the new one")
        XCTAssertFalse(separate[0].prompt.contains("name: 2 to 6 words"))
        separate = []
        XCTAssertTrue(summaries[0].hasPrefix("Write a haiku about (the name you choose for this recording below)."))
        XCTAssertEqual(row(recording).summary, "A haiku.")
        XCTAssertEqual(row(recording).title, "Hiring")

        organizer.findInvite = { [unowned self] _ in invite("Weekly sync") }
        writeSummary = { Self.summary(with: Self.both) }
        let meeting = add()
        await summarize(meeting)
        XCTAssertTrue(summaries[1].contains("a haiku about Weekly sync."))
        XCTAssertEqual(row(meeting).title, "Weekly sync")
        XCTAssertEqual(summaries.count, 2)
        XCTAssertTrue(separate.isEmpty)
    }

    // MARK: Garbled answers

    func test_nothing_of_the_name_is_left_in_the_summary() {
        let (sentinel, marker) = (RecordingSummarizer.actionItemsSentinel, Answer.marker)
        let text = "We planned the launch.\n\n- Dana books the room."
        let items = #"[{"id": "a", "text": "Book the room", "source": "inferred"}]"#
        let json = #"{"name": "Launch plan", "folder": "Work", "new_folder": ""}"#
        let shapes: [String: String] = [
            "as asked": "\(text)\n\(sentinel)\n\(items)\n\(marker)\n\(json)",
            "name before the items": "\(text)\n\n\(marker)\n\(json)\n\n\(sentinel)\n\(items)",
            "name first": "\(marker)\n\(json)\n\n\(text)\n\n\(sentinel)\n\(items)",
            "summary last": "\(sentinel)\n\(items)\n\(marker)\n\(json)\n\n\(text)",
            "bold marker": "\(text)\n\n**\(marker)**\n\(json)\n\(sentinel)\n\(items)",
            "code blocks": "\(text)\n\(marker)\n```json\n\(json)\n```\n\(sentinel)\n```json\n\(items)\n```",
            "on one line": "\(text)\n\(marker) \(json)\n\(sentinel)\n\(items)",
            "no marker": "\(text)\n\n\(json)\n\(sentinel)\n\(items)",
            "no marker, code block": "\(text)\n\n```json\n\(json)\n```\n\(sentinel)\n\(items)",
            "no marker, after the items": "\(text)\n\(sentinel)\n\(items)\n\(json)",
            "its own heading": "\(text)\n\n### Name and folder\n\n\(json)\n\n\(sentinel)\n\(items)",
            "lines": "\(text)\n\n\(marker)\nname: Launch plan\nfolder: Work\nnew_folder:\n\(sentinel)\n\(items)",
            "lines without a marker": "\(text)\n\n**Name:** Launch plan\n**Folder:** Work\n\n\(sentinel)\n\(items)",
            "lines first": "Name: Launch plan\nFolder: Work\n\n\(text)\n\(sentinel)\n\(items)",
            "in a list": "\(text)\n\(sentinel)\n\(items)\n\(marker)\n[\(json)]",
            "wrapped": "\(text)\n\n{\"recording\": \(json)}\n\(sentinel)\n\(items)",
            "on more lines": "\(text)\n\(marker)\n{\n  \"name\": \"Launch plan\",\n  \"folder\": \"Work\",\n  \"new_folder\": \"\"\n}\n\(sentinel)\n\(items)",
            "not closed": "\(text)\n\(sentinel)\n\(items)\n\(marker)\n{\"name\": \"Launch plan\", \"folder\": \"Work\"",
            "single quotes": "\(text)\n{'name': 'Launch plan', 'folder': 'Work', 'new_folder': ''}\n\(sentinel)\n\(items)",
            "one JSON object": #"{"summary": "We planned the launch.\n\n- Dana books the room.", "items": \#(items), "name": "Launch plan", "folder": "Work", "new_folder": ""}"#,
            "JSON, name first": #"{"name": "Launch plan", "folder": "Work", "summary": "We planned the launch.\n\n- Dana books the room.", "items": \#(items)}"#,
            "JSON, nested": #"{"summary": "We planned the launch.\n\n- Dana books the room.", "items": \#(items), "filing": \#(json)}"#,
            "JSON and then ours": "{\"summary\": \"We planned the launch.\\n\\n- Dana books the room.\", \"items\": \(items)}\n\(marker)\n\(json)",
            "a line under it": "\(text)\n\n---\n\(marker)\n\(json)\n\(sentinel)\n\(items)",
        ]
        for (shape, raw) in shapes {
            let (body, answer) = Answer.take(from: raw)
            let parsed = RecordingSummarizer.parseSummaryAndItems(from: body)
            XCTAssertEqual(parsed.summary, text, shape)
            XCTAssertEqual(parsed.items.map(\.text), ["Book the room"], shape)
            XCTAssertEqual(answer, Answer(name: "Launch plan", folder: "Work"), shape)
        }
    }

    func test_broken_answers() {
        let text = "We planned the launch."
        let quotes = Answer.take(from: "\(text)\n\(Answer.marker)\n" + #"{"name": "The "Big" plan", "folder": "", "new_folder": ""}"#)
        XCTAssertEqual(quotes.rest.trimmingCharacters(in: .whitespacesAndNewlines), text)
        XCTAssertEqual(quotes.answer?.name, #"The "Big" plan"#)

        let blob = #"{"summary": "They said "go" to it.", "name": "Launch plan", "folder": "Work", "items": []}"#
        let (body, answer) = Answer.take(from: blob)
        XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, #"They said "go" to it."#)
        XCTAssertEqual(answer?.name, "Launch plan")

        for nothing in ["\(text)\n\(Answer.marker)", "\(text)\n\(Answer.marker)\n", "\(text)\n\(Answer.marker)\n{}", text] {
            let taken = Answer.take(from: nothing)
            XCTAssertEqual(taken.rest.trimmingCharacters(in: .whitespacesAndNewlines), text)
            XCTAssertNil(taken.answer)
        }
        let one = Answer.take(from: "\(text)\nname: Launch plan")
        XCTAssertEqual(one.rest.trimmingCharacters(in: .whitespacesAndNewlines), text)
        XCTAssertEqual(one.answer?.name, "Launch plan")
    }

    /// What the meeting was about can look like it.
    func test_a_summary_that_mentions_names_and_folders_stays_whole() {
        for text in ["Name: Dana\nName: Yossi\nBoth agreed.",
                     "The config is {\"name\": \"mila\", \"version\": \"2\"} for now.",
                     "Files go in the folder: Marketing.\nName: undecided",
                     "Customer:\n```json\n{\"id\": 4, \"name\": \"Acme\"}\n```\nDone.",
                     "## Name and folder rules\n\nThey changed.",
                     "Use {braces} and {\"a\": 1}."] {
            let raw = "\(text)\n\(RecordingSummarizer.actionItemsSentinel)\n[]\n\(Answer.marker)\n\(Self.both)"
            let (body, answer) = Answer.take(from: raw)
            XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, text)
            XCTAssertEqual(answer?.name, "Launch plan")
        }
    }

    /// The marker for the action items came first, and no summary at all.
    func test_the_name_alone_is_never_the_summary() async {
        let json = #"{"name": "Launch plan", "folder": "Work", "new_folder": ""}"#
        let item = #"{"id": "a", "text": "Book the room", "source": "inferred"}"#
        let sentinel = RecordingSummarizer.actionItemsSentinel
        let shapes = [
            "no items": "\(sentinel)\n[]\n\(json)",
            "items": "\(sentinel)\n[\(item)]\n\n\(json)",
            "code blocks": "\(sentinel)\n```json\n[]\n```\n```json\n\(json)\n```",
            "heading": "\(sentinel)\n[]\n\n### Name and folder\n\(json)",
            "lines": "\(sentinel)\n[]\nname: Launch plan\nfolder: Work\nnew_folder:",
            "in a list": "\(sentinel)\n[]\n[\(json)]",
            "not closed": "\(sentinel)\n[]\n" + #"{"name": "Launch plan", "folder": "Work""#,
            "in the items": "\(sentinel)\n[\(item), \(json)]",
        ]
        for (shape, raw) in shapes {
            let (body, answer) = Answer.take(from: raw)
            let parsed = RecordingSummarizer.parseSummaryAndItems(from: body)
            XCTAssertEqual(parsed.summary, "", shape)
            XCTAssertEqual(parsed.items.count, raw.contains("Book") ? 1 : 0, shape)
            XCTAssertEqual(answer, Answer(name: "Launch plan", folder: "Work"), shape)
        }
        // The summary really is last, without the marker for the name.
        let (body, answer) = Answer.take(from: "\(sentinel)\n[\(item)]\n\(json)\n\nWe planned the launch.")
        XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, "We planned the launch.")
        XCTAssertEqual(answer?.name, "Launch plan")

        writeSummary = { "\(sentinel)\n[]\n\(Self.both)" }
        let recording = add()
        await summarize(recording)
        XCTAssertNil(row(recording).summary)
        XCTAssertNotNil(summarizer.failures[recording.id])
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertTrue(separate.isEmpty)
    }

    /// A meeting about an API, in JSON that is broken by the quotes in it.
    func test_names_inside_a_broken_json_summary_stay_there() {
        let texts = [#"The API returns "id": 4, "name": "Acme" for each row. Dana checks it."#,
                     #"It sends {"type": "customer", "name": "Acme"} for each row. Dana checks it."#,
                     #"It sends {"name": "Acme", "folder": "Sales"} for each row. Dana checks it."#,
                     #"A 6" pipe, then {"name": "Acme"} for each row. Dana checks it."#,
                     #"It ends with "x}" and then {"name": "Acme"} for each row."#,
                     #"It sends "type": "customer", "name": "Acme""#,
                     #"It sends {"type": "customer", "name": "Acme"}"#,
                     "The \"config\" is:\n  \"name\": \"Acme\",\n  \"folder\": \"Sales\"\nand Dana checks it."]
        let fields = #""name": "Launch plan", "folder": "Work", "new_folder": """#
        for text in texts {
            let shapes: [(String, named: Bool)] = [
                (#"{"summary": "\#(text)", "items": []}"#, false),
                (#"{"summary": "\#(text)"}"#, false),
                (#"{"summary": "\#(text)", \#(fields), "items": []}"#, true),
                (#"{"summary": "\#(text)", "items": [], \#(fields)}"#, true),
                (#"{"summary": "\#(text)", \#(fields)}"#, true),
                (#"{\#(fields), "summary": "\#(text)", "items": []}"#, true),
                ("```json\n{\n  \"summary\": \"\(text)\",\n  \"name\": \"Launch plan\",\n  \"folder\": \"Work\",\n  \"items\": []\n}\n```", true),
            ]
            for (raw, named) in shapes {
                let (body, answer) = Answer.take(from: raw)
                XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, text, raw)
                XCTAssertEqual(answer, named ? Answer(name: "Launch plan", folder: "Work") : nil, raw)
            }
        }
        // Cut off, or with a sentence behind it, and without the items.
        for text in texts + ["We planned the launch."] {
            let start = #"{"summary": "\#(text)", "name": "Launch plan", "#
            for (end, folder) in [(#""folder": "Wo"#, ""), (#""folder": "Work", "new_fo"#, "Work"), (#""folder":"#, ""),
                                  (#""folder": "Work"} Tell me if it should be "shorter"."#, "Work"),
                                  ("\"folder\": \"Work\"\n}\n\nTell me if it should be shorter.", "Work")] {
                let (body, answer) = Answer.take(from: start + end)
                XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, text, start + end)
                XCTAssertEqual(answer, Answer(name: "Launch plan", folder: folder), start + end)
            }
        }
        for end in ["", #"" for each"#, #""} for each row. Dana checks it."#, #""} for each row. Dana checks it."}"#] {
            let raw = #"{"summary": "It sends {"type": "customer", "name": "Acme"# + end
            let (body, answer) = Answer.take(from: raw)
            XCTAssertEqual(body, raw)
            XCTAssertNil(answer, raw)
        }
        // Not asked for, so it is all the summary's.
        let raw = #"{"summary": "It has "type": "x", "name": "Acme", as "folder": "y" said.", "items": []}"#
        XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: raw).summary,
                       #"It has "type": "x", "name": "Acme", as "folder": "y" said."#)
    }

    func test_json_on_more_lines_with_text_around_it() {
        for end in ["\n}", "}", ",\n  \"new_folder\": \"\"}"] {
            let raw = """
                Here is the summary you asked for:

                {
                  "summary": "We planned the \\"big\\" launch.",
                  "items": [],
                  "name": "Launch plan",
                  "folder": "Work"\(end)

                Tell me if it should be shorter.
                """
            let (body, answer) = Answer.take(from: raw)
            XCTAssertEqual(RecordingSummarizer.parseSummaryAndItems(from: body).summary, #"We planned the "big" launch."#)
            XCTAssertEqual(answer, Answer(name: "Launch plan", folder: "Work"))
        }
    }

    // MARK: Folders

    /// Neither summary could know about the folder the other one led to.
    func test_two_summaries_at_once_share_a_folder() async {
        let (first, second) = (add(), add())
        let gate = TestGate()
        writeSummary = { [unowned self] in
            let isFirst = summaries.count == 1
            await gate.wait()
            return Self.summary(with: isFirst ? #"{"name": "Dana", "folder": "", "new_folder": "Interviews"}"#
                                              : #"{"name": "Yossi", "folder": "", "new_folder": "Candidate Interviews"}"#)
        }
        nameIt = { #"{"name": "", "folder": "Interviews", "new_folder": ""}"# }
        summarizer.summarizeIfNeeded(first)
        await until { summaries.count == 1 }
        summarizer.summarizeIfNeeded(second)
        await until { summaries.count == 2 }
        gate.open()
        await finish(first)
        await finish(second)
        XCTAssertEqual([first, second].map { row($0).folder }, ["Interviews", "Interviews"])
        XCTAssertEqual(store.folders, ["Interviews"])
        XCTAssertEqual(Set([first, second].map { row($0).title }), ["Dana", "Yossi"])
        XCTAssertEqual(separate.count, 1)
        XCTAssertTrue(separate[0].prompt.contains("- Interviews: "))
        XCTAssertFalse(separate[0].prompt.contains("name: 2 to 6 words"), "only the folder")
        XCTAssertEqual(separate[0].transcript, "", "the summary is enough")
        XCTAssertNil(row(second).pendingOrganizing)
    }

    /// Asking for the summary again meanwhile doesn't hide that.
    func test_a_folder_made_meanwhile_is_seen_after_a_second_request() async {
        let recording = add()
        writeSummary = { [unowned self] in
            store.createFolder("Launches")
            summarizer.regenerate(row(recording))
            return Self.summary(with: Self.both)
        }
        nameIt = { #"{"folder": "Launches"}"# }
        await summarize(recording)
        XCTAssertEqual(row(recording).folder, "Launches")
        XCTAssertEqual([summaries.count, separate.count], [1, 1])
    }

    func test_undoing_a_delete_during_the_folders_translation_still_files_it() async {
        writeSummary = { Self.summary(with: #"{"name": "Launch plan", "folder": "", "new_folder": "שיווק"}"#) }
        let recording = add()
        nameIt = { [unowned self] in
            if separate.count == 1 { store.softDelete(row(recording)) }
            return #"{"new_folder": "Marketing"}"#
        }
        await summarize(recording)
        XCTAssertNil(row(recording).folder)
        XCTAssertTrue(settled.isEmpty)
        store.restore(row(recording))
        await finish(recording)
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertEqual(row(recording).folder, "Marketing")
        XCTAssertNil(row(recording).pendingOrganizing)
        XCTAssertEqual(settled, [recording.id])
    }

    // MARK: The separate call

    func test_an_answer_without_a_name_is_followed_by_one_call_for_it() async {
        let answers = ["Just a summary.", Self.summary(with: #"{"name": "", "folder": "", "new_folder": "Marketing"}"#),
                       Self.summary(with: "sorry")]
        for (index, answer) in answers.enumerated() {
            (summaries, separate) = ([], [])
            writeSummary = { answer }
            let recording = add()
            var isShown = false
            nameIt = { [unowned self] in
                isShown = organizer.isNaming(row(recording))
                return #"{"name": "Second try", "folder": "", "new_folder": ""}"#
            }
            await summarize(recording)
            XCTAssertEqual(row(recording).title, "Second try")
            XCTAssertEqual(row(recording).folder, index == 1 ? "Marketing" : nil)
            XCTAssertNil(row(recording).pendingOrganizing)
            XCTAssertEqual([summaries.count, separate.count], [1, 1])
            XCTAssertTrue(isShown)
            XCTAssertEqual(separate[0].prompt.contains("new_folder: only"), index != 1)
        }
    }

    func test_a_failed_summary_is_followed_by_a_name() async {
        writeSummary = { throw LLMRunnerError.timedOut(seconds: 300) }
        let recording = add()
        await summarize(recording)
        XCTAssertEqual(row(recording).title, "Second try")
        XCTAssertEqual(separate.map(\.transcript), ["hello there"])
    }

    // MARK: The save dialog

    func test_a_name_that_is_there_before_save_is_shown_and_used() async {
        let recording = add()
        dialog.present(recording, defaultTitle: temporary)
        XCTAssertEqual(dialog.suggestedName, "")
        await summarize(recording)
        XCTAssertEqual(dialog.suggestedName, "Launch plan")
        XCTAssertEqual(row(recording).title, temporary, "not before the user saves")
        XCTAssertNil(row(recording).folder)

        dialog.save(name: dialog.suggestedName)
        XCTAssertEqual(row(recording).title, "Launch plan")
        await finish(recording)
        XCTAssertFalse(row(recording).isNamedByUser)
        XCTAssertEqual(row(recording).folder, "Marketing")
        XCTAssertNil(row(recording).pendingOrganizing)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertTrue(separate.isEmpty)
        // The next dialog starts empty.
        dialog.present(add(), defaultTitle: temporary)
        XCTAssertEqual(dialog.suggestedName, "")
    }

    func test_a_name_that_comes_after_save_is_given_then() async {
        let recording = add()
        dialog.present(recording, defaultTitle: temporary)
        let gate = TestGate()
        writeSummary = { await gate.wait(); return Self.summary(with: Self.both) }
        summarizer.summarizeIfNeeded(recording)
        await until { summaries.count == 1 }
        dialog.save(name: "")
        XCTAssertNil(dialog.pending)
        XCTAssertEqual(row(recording).title, temporary)
        gate.open()
        await finish(recording)
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertFalse(row(recording).isNamedByUser)
        XCTAssertTrue(separate.isEmpty)
    }

    func test_a_typed_name_wins_over_the_suggested_one() async {
        let recording = add()
        dialog.present(recording, defaultTitle: temporary)
        await summarize(recording)
        dialog.save(name: "Hiring")
        await finish(recording)
        XCTAssertEqual(row(recording).title, "Hiring")
        XCTAssertTrue(row(recording).isNamedByUser)
        XCTAssertEqual(row(recording).folder, "Marketing")
        XCTAssertTrue(separate.isEmpty)
    }

    func test_the_dialog_suggests_the_calendars_name() async {
        let known = add(invite: invite("Weekly sync"))
        dialog.present(known, defaultTitle: temporary)
        XCTAssertEqual(dialog.suggestedName, "Weekly sync", "at once")
        dialog.save(name: "Weekly sync")
        XCTAssertFalse(row(known).isNamedByUser)

        organizer.findInvite = { [unowned self] _ in invite("Design review") }
        let found = add()
        dialog.present(found, defaultTitle: temporary)
        await summarize(found)
        XCTAssertEqual(dialog.suggestedName, "Design review")
        dialog.save(name: "Design review")
        await finish(found)
        XCTAssertEqual(row(found).title, "Design review")
    }

    /// The field itself, in a window that is never put on screen.
    func test_the_name_field_never_replaces_what_was_typed() async throws {
        let connections = ToolConnections(program: FakeClaude(), assistantName: { "Claude" }, openURL: { _ in },
                                          defaults: defaults)
        func open() async throws -> (NSWindow, NSTextView, Recording) {
            let recording = add()
            dialog.present(recording, defaultTitle: temporary)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 260), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: SaveRecordingDialog(recording: recording)
                .environmentObject(dialog).environmentObject(CalendarEvents(connections: connections)))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            func field(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                return view.subviews.lazy.compactMap(field).first
            }
            XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(field(in: view))))
            try await Task.sleep(for: .milliseconds(100))
            return (window, try XCTUnwrap(window.firstResponder as? NSTextView), recording)
        }
        func type(_ text: String, _ editor: NSTextView) async {
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try? await Task.sleep(for: .milliseconds(100))
        }

        var (window, editor, recording) = try await open()
        dialog.suggest("Launch plan", for: recording.id)
        await until { editor.string == "Launch plan" && editor.selectedRange().length == 11 }
        await type("Hiring", editor)
        XCTAssertEqual(editor.string, "Hiring", "typing replaces the suggestion")
        dialog.suggest("Launch plan 2", for: recording.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(editor.string, "Hiring")
        window.contentView = nil
        await until { dialog.pending == nil }
        XCTAssertEqual(row(recording).title, "Hiring")
        XCTAssertTrue(row(recording).isNamedByUser)

        (window, editor, recording) = try await open()
        await type("Hi", editor)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        dialog.suggest("Launch plan", for: recording.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(editor.string, "Hi")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        window.contentView = nil
        await until { dialog.pending == nil }

        (window, editor, recording) = try await open()
        dialog.suggest("Launch plan", for: recording.id)
        await until { editor.string == "Launch plan" }
        window.contentView = nil
        await until { dialog.pending == nil }
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertFalse(row(recording).isNamedByUser)
    }

    func test_discard_ends_it() async {
        let recording = add()
        dialog.present(recording, defaultTitle: temporary)
        await summarize(recording)
        dialog.discard()
        await organizer.finish()
        XCTAssertTrue(store.recordings.isEmpty)
        XCTAssertTrue(store.folders.isEmpty)
        XCTAssertTrue(settled.isEmpty)
    }

    // MARK: Later

    func test_quitting_before_the_answer_was_used() async {
        // With the dialog still open, so the name is only in memory.
        let recording = add()
        dialog.present(recording, defaultTitle: temporary)
        await summarize(recording)
        store.waitForPendingWrites()
        (summaries, separate) = ([], [])
        launch(RecordingStore(rootDirectory: root))
        summarizer.backfillIfNeeded()
        organizer.resume()
        await finish(recording)
        XCTAssertEqual(row(recording).title, "Second try")
        XCTAssertEqual([summaries.count, separate.count], [0, 1])

        // While the summary was written.
        let gate = TestGate()
        writeSummary = { await gate.wait(); return "" }
        let next = add()
        summarizer.summarizeIfNeeded(next)
        await until { summaries.count == 1 }
        store.waitForPendingWrites()
        let old = summarizer
        (summaries, separate) = ([], [])
        writeSummary = { Self.summary(with: Self.both) }
        launch(RecordingStore(rootDirectory: root))
        summarizer.backfillIfNeeded()
        organizer.resume()
        await finish(next)
        XCTAssertEqual(row(next).title, "Launch plan")
        XCTAssertEqual([summaries.count, separate.count], [1, 0])
        old?.cancel(recordingID: next.id)
        gate.open()
    }

    func test_reprocess_takes_one_call_and_never_the_old_name() async throws {
        let recording = add()
        // The first summary is still being written when it is processed again.
        writeSummary = { [unowned self] in
            XCTAssertNotNil(store.prepareForReprocessing(id: recording.id, withAI: true))
            return Self.summary(with: #"{"name": "Old name", "folder": "", "new_folder": "Old"}"#)
        }
        await summarize(recording)
        XCTAssertEqual(row(recording).title, temporary)
        XCTAssertNil(row(recording).folder)

        var done = row(recording)
        (done.status, done.fullText, done.retranscriptionPriorState) = (.completed, "something else", nil)
        store.update(done)
        writeSummary = { Self.summary("New summary.", with: Self.both) }
        summarizer.regenerate(row(recording))
        await finish(recording)
        XCTAssertEqual(row(recording).title, "Launch plan")
        XCTAssertEqual(row(recording).summary, "New summary.")
        XCTAssertEqual(summaries.count, 2)
        XCTAssertTrue(separate.isEmpty)
    }
}
