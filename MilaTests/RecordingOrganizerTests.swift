import XCTest
@testable import Mila

/// Names and folders the AI gives to new recordings (`RecordingOrganizer`).
/// Only the AI itself is a stand-in.
@MainActor
final class RecordingOrganizerTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var store: RecordingStore!
    private var llm: LLMSettings!
    private var toasts: ToastCenter!
    private var organizer: RecordingOrganizer!
    private var calls: [RecordingOrganizer.Call] = []
    private var settled: [UUID] = []
    /// What the AI does when asked.
    private var respond: @MainActor () async throws -> String = { "{}" }

    private let temporary = "Recording at 14:05"
    private struct Offline: LocalizedError { var errorDescription: String? { "You are offline." } }
    private let limitReached = OpenAIRequestError.server(status: 429, message: "slow down")

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "RecordingOrganizerTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "RecordingOrganizerTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        store = RecordingStore(rootDirectory: root)
        llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        llm.tool = .claude
        toasts = ToastCenter()
        (calls, settled) = ([], [])
        organizer = makeOrganizer()
        answer(name: "Launch plan", folder: "", newFolder: "")
    }

    override func tearDown() async throws {
        await organizer.finish()
        store.waitForPendingWrites()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func makeOrganizer(store other: RecordingStore? = nil) -> RecordingOrganizer {
        let organizer = RecordingOrganizer(
            store: other ?? store, llm: llm, liveAI: LiveAISettings(defaults: defaults),
            toasts: toasts, defaults: defaults,
            runLLM: { [unowned self] call in
                calls.append(call)
                return try await respond()
            })
        organizer.onSettled = { [unowned self] in settled.append($0.id) }
        return organizer
    }

    private func answer(name: String = "", folder: String = "", newFolder: String = "") {
        let object = ["name": name, "folder": folder, "new_folder": newFolder]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        respond = { json }
    }

    private func invite(_ title: String) -> MeetingInvite {
        MeetingInvite(CalendarEvent(id: "1", title: title, start: Date(), end: Date(),
                                    people: [.init(email: "dana@example.com", name: "Dana")]))
    }

    /// A recording as Stop saves it. Nil `pending`: made before an AI was connected.
    @discardableResult
    private func add(_ title: String? = nil, wantsName: Bool = true, folder: String? = nil,
                     summary: String? = "We planned the launch.", text: String = "hello there") -> UUID {
        let recording = Recording(
            title: title ?? temporary, duration: 120, source: .meeting, audioFileName: "\(UUID()).wav",
            status: .completed, fullText: text, folder: folder, summary: summary,
            pendingOrganizing: PendingOrganizing(defaultTitle: temporary, wantsName: wantsName,
                                                 wantsFolder: folder == nil))
        store.add(recording)
        return recording.id
    }

    private func row(_ id: UUID) -> Recording { store.recordings.first { $0.id == id }! }

    private func organize(_ id: UUID) async {
        organizer.summaryFinished(row(id))
        await organizer.finish()
    }

    /// Lets work that is waiting for the main queue run.
    private func settle() async {
        for _ in 0..<3 {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        await organizer.finish()
    }

    // MARK: - Another AI

    /// The user agreed to send it to the AI there was then, not to this one.
    func test_what_an_earlier_ai_did_not_finish_is_not_sent_to_the_next() async {
        for isRedo in [nil, true] as [Bool?] {
            llm.tool = .claude
            respond = { throw Offline() }
            let id = add()
            store.setPendingOrganizing(for: id) { $0?.isRedo = isRedo }
            await organize(id)
            XCTAssertNotNil(row(id).pendingOrganizing)
            // Changing the AI is not a break: it goes on with this one.
            llm.tool = .gemini
            await settle()
            XCTAssertNotNil(row(id).pendingOrganizing)

            llm.tool = .none
            llm.tool = .cursor
            await settle()
            calls = []
            store.waitForPendingWrites()
            let relaunched = makeOrganizer(store: RecordingStore(rootDirectory: root))
            relaunched.resume()
            await relaunched.finish()
            XCTAssertEqual(calls.count, 0, "redo: \(isRedo == true)")
            XCTAssertNil(row(id).pendingOrganizing)
        }
    }

    /// Without the AI's part it is still written to Obsidian and sent on.
    func test_a_recording_in_the_save_dialog_goes_on_after_the_ai_was_changed() async {
        var isOpen = true
        organizer.isWaitingForUser = { _ in isOpen }
        let id = add()
        await organize(id)
        llm.tool = .none
        llm.tool = .cursor
        await settle()
        XCTAssertEqual(settled, [])
        isOpen = false
        organizer.userSaved()
        await organizer.finish()
        XCTAssertEqual(settled, [id])
        XCTAssertEqual(calls.count, 0)
    }

    // MARK: - Names

    func test_a_new_recording_gets_a_name_from_its_summary() async {
        let id = add()
        XCTAssertTrue(row(id).isNameTemporary)
        await organize(id)
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertNil(row(id).pendingOrganizing)
        XCTAssertEqual(calls.map(\.summary), ["We planned the launch."])
        XCTAssertEqual(calls.map(\.transcript), [""], "the summary is enough")
        XCTAssertEqual(calls.map(\.model), ["claude-haiku-5-5"])
        XCTAssertEqual(settled, [id])
        XCTAssertTrue(toasts.toasts.isEmpty, "a name needs no message")
    }

    func test_without_a_summary_the_transcript_is_sent() async {
        await organize(add(summary: nil))
        XCTAssertEqual(calls.map(\.transcript), ["hello there"])
    }

    func test_a_name_from_the_user_is_never_replaced() async {
        // Typed before the AI was asked.
        let before = add("Dana's birthday", wantsName: false)
        // Typed on the recording's page, which leaves the mark as it is.
        let onThePage = add()
        store.rename(row(onThePage), to: "Budget")
        // Typed while the AI was thinking.
        let meanwhile = add()
        await organize(before)
        await organize(onThePage)
        respond = { [unowned self] in
            store.rename(row(meanwhile), to: "Hiring")
            return #"{"name": "Launch plan"}"#
        }
        await organize(meanwhile)
        XCTAssertEqual([before, onThePage, meanwhile].map { row($0).title }, ["Dana's birthday", "Budget", "Hiring"])
        XCTAssertFalse(calls[0].prompt.contains("name: 2 to 6 words"), "not even asked for")
    }

    // MARK: - Re-process

    /// A finished recording the AI named earlier, processed again.
    private func reprocessed(_ title: String = "Launch plan", namedByUser: Bool = false,
                             text: String = "hello there") -> UUID {
        let recording = Recording(title: title, source: .meeting, audioFileName: "\(UUID()).wav",
                                  status: .completed, fullText: text, summary: "Old summary.",
                                  isNamedByUser: namedByUser)
        store.add(recording)
        let prepared = store.prepareForReprocessing(id: recording.id, language: "he", withAI: true)
        XCTAssertEqual(prepared?.status, .pending)
        XCTAssertEqual(prepared?.language, "he")
        return recording.id
    }

    private func finish(_ id: UUID) {
        var done = row(id)
        (done.status, done.retranscriptionPriorState) = (.completed, nil)
        store.update(done)
    }

    private func setSummary(_ summary: String?, _ id: UUID) {
        var changed = row(id)
        changed.summary = summary
        store.update(changed)
    }

    func test_reprocessing_replaces_the_name_and_can_be_undone() async throws {
        answer(name: "Budget review")
        let id = reprocessed()
        XCTAssertFalse(row(id).isNameTemporary, "it has a real name until there is a new one")
        finish(id)
        await organize(id)
        XCTAssertEqual(row(id).title, "Budget review")
        XCTAssertNil(row(id).pendingOrganizing)
        XCTAssertNil(row(id).folder, "asked for a name only")

        let toast = try XCTUnwrap(toasts.toasts.last)
        XCTAssertEqual(toast.text, "Renamed to \u{201C}Budget review\u{201D}")
        toasts.undo(toast)
        XCTAssertEqual(row(id).title, "Launch plan")
        // Now it is the user's choice.
        XCTAssertTrue(row(id).isNamedByUser)
    }

    func test_reprocessing_keeps_a_name_the_user_typed() async {
        let typed = reprocessed("Dana's birthday", namedByUser: true)
        finish(typed)
        await organize(typed)
        // Typed on the page while it was being processed again.
        let meanwhile = reprocessed()
        store.rename(row(meanwhile), to: "Hiring")
        finish(meanwhile)
        await organize(meanwhile)
        XCTAssertEqual([typed, meanwhile].map { row($0).title }, ["Dana's birthday", "Hiring"])
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(row(typed).pendingOrganizing)
    }

    /// The user asked, so it isn't held back like work Mila does by itself.
    func test_reprocessing_names_even_while_nothing_runs_by_itself() async {
        answer(name: "Budget review")
        let id = reprocessed()
        finish(id)
        llm.noteFailure(limitReached)
        XCTAssertFalse(llm.runsByItself)
        await organize(id)
        XCTAssertEqual(row(id).title, "Budget review")
    }

    func test_a_stopped_or_failed_reprocess_leaves_the_name_alone() async {
        let stopped = reprocessed()
        store.markTranscriptionDeferred(stopped)
        let failed = reprocessed()
        var settled = row(failed)
        settled.settleFailedPass(reason: "no")
        store.update(settled)
        for id in [stopped, failed] {
            XCTAssertEqual(row(id).status, .completed)
            XCTAssertNil(row(id).pendingOrganizing)
        }
    }

    /// Named for the summary prompt, but not filed yet, when the user asks.
    func test_reprocessing_an_unfinished_recording_makes_everything_again() async {
        let id = add("Launch plan", wantsName: false)
        XCTAssertNotNil(store.prepareForReprocessing(id: id, withAI: true))
        XCTAssertEqual(row(id).pendingOrganizing?.isRedo, true, "or a paused AI writes no new summary")
        finish(id)
        llm.noteFailure(limitReached)
        answer(name: "Budget review", newFolder: "Finance")
        await organize(id)
        XCTAssertEqual(row(id).title, "Budget review")
        XCTAssertEqual(row(id).folder, "Finance", "still owed from the first time")
    }

    func test_the_first_real_name_needs_no_message_after_a_reprocess_either() async {
        let id = add(folder: "Work")
        XCTAssertNotNil(store.prepareForReprocessing(id: id, withAI: true))
        XCTAssertTrue(row(id).isNameTemporary)
        finish(id)
        await organize(id)
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    /// Stopped or failed, so the recording is back to what it was: waiting
    /// for its first name.
    func test_a_stopped_reprocess_goes_back_to_what_was_still_to_do() async throws {
        llm.noteFailure(limitReached)
        let id = add()
        await organize(id)
        let before = row(id).pendingOrganizing
        XCTAssertNotNil(store.prepareForReprocessing(id: id, withAI: true))
        // The limit is over, but the new transcript isn't there yet.
        llm.noteSuccess()
        await settle()
        XCTAssertTrue(calls.isEmpty)
        store.waitForPendingWrites()
        let reopened = RecordingStore(rootDirectory: root)
        reopened.markTranscriptionDeferred(id)
        XCTAssertEqual(reopened.recordings.first?.pendingOrganizing, before, "also after a relaunch")

        store.markTranscriptionDeferred(id)
        XCTAssertEqual(row(id).pendingOrganizing, before)
        await settle()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertEqual(settled, [id])
    }

    /// An answer about the old transcript must not use up the request.
    func test_reprocessing_while_the_ai_is_still_naming_it() async {
        let id = add()
        respond = { [unowned self] in
            XCTAssertNotNil(store.prepareForReprocessing(id: id, withAI: true))
            return #"{"name": "Old name"}"#
        }
        await organize(id)
        // Its first summary, which was still being written.
        await organize(id)
        XCTAssertEqual(row(id).title, temporary)
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(settled.isEmpty)

        answer(name: "Budget review")
        finish(id)
        await organize(id)
        XCTAssertEqual(row(id).title, "Budget review")
        XCTAssertEqual(settled, [id])
    }

    /// The calendar name a summary prompt with `{{TITLE}}` asks for has no turn
    /// in the queue, and can come back after the new transcript is there.
    func test_reprocessing_while_the_calendar_is_read_for_the_summary() async {
        let id = add(folder: "Work")
        organizer.findInvite = { [unowned self] _ in
            XCTAssertNotNil(store.prepareForReprocessing(id: id, withAI: true))
            // A summary of the old transcript that only starts now.
            let asked = await organizer.nameFromCalendar(id)
            XCTAssertFalse(asked)
            finish(id)
            return invite("Old event")
        }
        var isNamed = await organizer.nameFromCalendar(id)
        XCTAssertFalse(isNamed)
        XCTAssertEqual(row(id).title, temporary)
        XCTAssertNil(row(id).meetingInvite)
        XCTAssertEqual(row(id).pendingOrganizing?.wantsName, true)

        organizer.findInvite = { [unowned self] _ in invite("Budget review") }
        isNamed = await organizer.nameFromCalendar(id)
        XCTAssertTrue(isNamed)
        XCTAssertEqual(row(id).title, "Budget review")
        XCTAssertTrue(calls.isEmpty, "the calendar is enough")
    }

    func test_reprocessing_without_an_ai_only_transcribes() {
        let recording = Recording(title: "Plan", source: .meeting, audioFileName: "a.wav", status: .completed, fullText: "hi")
        store.add(recording)
        XCTAssertEqual(store.prepareForReprocessing(id: recording.id, withAI: false)?.status, .pending)
        XCTAssertNil(row(recording.id).pendingOrganizing)
    }

    /// Mila quit after the new transcript and before the new summary.
    func test_a_reprocess_goes_on_after_a_relaunch() async {
        let id = reprocessed()
        finish(id)
        store.waitForPendingWrites()
        let reopened = RecordingStore(rootDirectory: root)
        let relaunched = makeOrganizer(store: reopened)
        var summaries: [UUID] = []
        relaunched.writeSummary = { summaries.append($0.id) }
        relaunched.resume()
        await relaunched.finish()
        XCTAssertEqual(summaries, [id])
    }

    /// The new summary failed, so the one on the recording is about the
    /// transcript that is gone.
    func test_a_reprocess_never_names_from_the_old_summary() async {
        answer(name: "Budget review")
        let failed = reprocessed(text: "new words")
        finish(failed)
        await organize(failed)
        XCTAssertEqual(calls.last?.summary, "")
        XCTAssertEqual(calls.last?.transcript, "new words")

        let written = reprocessed()
        finish(written)
        setSummary("New summary.", written)
        await organize(written)
        XCTAssertEqual(calls.last?.summary, "New summary.")

        // The old transcript's summary, written while the new transcript was made.
        let late = reprocessed(text: "new words")
        setSummary("Late summary.", late)
        organizer.summaryFinished(row(late))
        finish(late)
        await organize(late)
        XCTAssertEqual(calls.last?.summary, "")
    }

    /// The same when Mila quit in between: only a summary that came after the
    /// launch is known to be new.
    func test_a_reprocess_after_a_relaunch_never_names_from_the_old_summary() async {
        for new in [nil, "New summary."] {
            let id = reprocessed(text: "new words")
            finish(id)
            store.waitForPendingWrites()
            let relaunched = makeOrganizer()
            relaunched.writeSummary = { [unowned self] in
                if let new { setSummary(new, $0.id) }
                relaunched.summaryFinished(row($0.id))
            }
            relaunched.resume()
            await relaunched.finish()
            XCTAssertEqual(calls.last?.summary, new ?? "")
            XCTAssertEqual(calls.last?.transcript, new == nil ? "new words" : "")
        }
    }

    func test_a_reprocess_without_an_earlier_summary_goes_on_after_a_relaunch() async {
        let id = reprocessed()
        finish(id)
        setSummary(nil, id)
        let relaunched = makeOrganizer()
        var summaries: [UUID] = []
        relaunched.writeSummary = { summaries.append($0.id) }
        relaunched.resume()
        XCTAssertEqual(summaries, [id])
        store.setPendingOrganizing(for: id) { $0?.attempts = PendingOrganizing.maxAttempts }
        relaunched.resume()
        await relaunched.finish()
        XCTAssertEqual(summaries, [id], "given up")
    }

    /// Its summary is still being written, or never was.
    func test_an_undeleted_reprocess_gets_its_summary_first() async {
        let id = reprocessed()
        finish(id)
        setSummary(nil, id)
        var summaries: [UUID] = []
        organizer.writeSummary = { summaries.append($0.id) }
        store.delete(row(id))
        store.restore(row(id))
        await organizer.finish()
        XCTAssertEqual(summaries, [id])
        XCTAssertTrue(calls.isEmpty)
    }

    func test_a_calendar_event_gives_the_name() async {
        organizer.findInvite = { [unowned self] _ in invite("Weekly sync") }
        answer(name: "Something else")
        let id = add()
        await organize(id)
        XCTAssertEqual(row(id).title, "Weekly sync")
    }

    /// Noted, so a summary next week still gets it without another look.
    func test_what_the_calendar_says_is_sent_and_kept() async {
        var looks = 0
        organizer.findInvite = { [unowned self] _ in looks += 1; return invite("Weekly sync") }
        let id = add()
        await organize(id)
        XCTAssertTrue(calls[0].prompt.contains("Title: Weekly sync"))
        XCTAssertTrue(calls[0].prompt.contains("Invited: Dana"))
        store.waitForPendingWrites()
        XCTAssertEqual(RecordingStore(rootDirectory: root).recordings.first?.meetingInvite?.title, "Weekly sync")

        store.setPendingOrganizing(for: id) { $0 = PendingOrganizing(defaultTitle: "", wantsName: false, wantsFolder: true) }
        await organize(id)
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[1].prompt.contains("Title: Weekly sync"))
        XCTAssertEqual(looks, 1, "it is known already")
    }

    /// Kept, so the next summary has it. `CalendarEvents` answers only for
    /// recordings Mila made.
    func test_a_reprocess_keeps_the_event_it_looked_up() async {
        organizer.findInvite = { [unowned self] _ in invite("Weekly sync") }
        let id = reprocessed()
        finish(id)
        await organize(id)
        XCTAssertEqual(row(id).title, "Weekly sync")
        XCTAssertEqual(row(id).meetingInvite?.title, "Weekly sync")
    }

    func test_a_name_can_be_in_hebrew() async {
        answer(name: "תכנון ההשקה")
        let id = add(text: "שלום לכולם, היום נדבר על ההשקה")
        await organize(id)
        XCTAssertEqual(row(id).title, "תכנון ההשקה")
        XCTAssertTrue(calls[0].prompt.contains("words in Hebrew"))
    }

    func test_names_arrive_clean() {
        for raw in ["Launch plan", "\"Launch plan\"", "“Launch plan”.", "  Launch plan. \nBecause they planned it.",
                    "**Launch plan**", "# Launch plan", "`Launch plan`", "_Launch plan_"] {
            XCTAssertEqual(RecordingOrganizer.title(from: raw), "Launch plan", raw)
        }
        XCTAssertEqual(RecordingOrganizer.title(from: "Learning C#"), "Learning C#")
        XCTAssertEqual(RecordingOrganizer.title(from: " \n "), "")
        XCTAssertEqual(RecordingOrganizer.title(from: String(repeating: "a", count: 300)).count, 120)
    }

    func test_a_label_is_not_part_of_the_name() {
        for raw in ["**Suggested title:** \"Launch plan\"", "Suggested title: Launch plan", "Title: **Launch plan**",
                    "Here's a title: **\"Launch plan\"**", "**Suggested title: \"Launch plan\"**", "**Title**: Launch plan", "Title: **Launch** plan",
                    "**הצעת כותרת:** Launch plan", "הצעה לכותרת: **Launch plan**", "I'd suggest: **Launch plan**"] {
            XCTAssertEqual(RecordingOrganizer.recordingName(from: raw), "Launch plan", raw)
            if raw.contains("**") { XCTAssertTrue(RecordingOrganizer.isUncleanedAnswer(raw), raw) }
        }
        for name in ["**Q3** review", "Review **Q3**", "**Q3** review **final**", "Title: Launch plan", "2 ** 8"] {
            XCTAssertFalse(RecordingOrganizer.isUncleanedAnswer(name), "may be what the user typed: \(name)")
        }
        for name in ["Launch: the plan", "Naming the new product", "Domain name: what we pay"] {
            XCTAssertEqual(RecordingOrganizer.recordingName(from: name), name)
        }
        XCTAssertEqual(RecordingOrganizer.recordingName(from: "A few options, from most to least literal:"), "")
    }

    func test_an_answer_may_have_text_around_it() {
        let answer = RecordingOrganizer.Answer("Sure!\n```json\n{\"name\": \"Launch plan\", \"folder\": null}\n```")
        XCTAssertEqual(answer?.name, "Launch plan")
        XCTAssertEqual(answer?.folder, "")
        XCTAssertNil(RecordingOrganizer.Answer("Launch plan"))
    }

    // MARK: - Folders

    func test_a_folder_that_fits_is_used() async {
        store.createFolder("1:1")
        store.createFolder("Customers")
        // The way an AI writes it, and the folder that is meant.
        for (said, isNew, folder) in [("Customers", false, "Customers"), ("customers", false, "Customers"),
                                      ("1:1s", true, "1:1"), ("1-1", true, "1:1"), ("Customer", true, "Customers")] {
            answer(name: "A call", folder: isNew ? "" : said, newFolder: isNew ? said : "")
            let id = add()
            await organize(id)
            XCTAssertEqual(row(id).folder, folder, said)
        }
        XCTAssertEqual(store.folders, ["1:1", "Customers"], "no second folder for the same thing")
    }

    /// Several can be on their way, and the message comes minutes later.
    func test_the_message_says_which_recording_was_filed() async {
        store.createFolder("Customers")
        answer(name: "A call", folder: "Customers")
        await organize(add())
        XCTAssertEqual(toasts.toasts.last?.text, "Filed in Customers", "there is only one")
        await organize(add())
        XCTAssertEqual(toasts.toasts.last?.text, "Filed \u{201C}A call\u{201D} in Customers")
        answer(name: "", folder: "Customers")
        await organize(add("Weekly planning with the whole product team", wantsName: false))
        XCTAssertEqual(toasts.toasts.last?.text, "Filed \u{201C}Weekly planning with the whole…\u{201D} in Customers")
    }

    /// The calendar has nothing better than "Meeting" for these.
    func test_a_meeting_without_a_title_gets_its_name_from_the_ai() async throws {
        let event = try XCTUnwrap(CalendarEvent.parse(#"""
            {"events": [{"id": "1", "start": {"dateTime": "2026-12-01T10:00:00Z"}, "end": {"dateTime": "2026-12-01T10:30:00Z"},
                         "attendees": [{"email": "dana@example.com", "displayName": "Dana"}]}]}
            """#).first)
        XCTAssertEqual(event.title, "Meeting")
        organizer.findInvite = { _ in MeetingInvite(event) }
        answer(name: "Launch plan")
        let id = add()
        await organize(id)
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertFalse(calls[0].prompt.contains("Title: "))
        XCTAssertTrue(calls[0].prompt.contains("Dana"))
    }

    // MARK: English folder names

    func test_a_new_folder_is_named_in_english_whatever_the_meeting_is_in() async {
        respond = { [unowned self] in
            calls.count == 1 ? #"{"name": "שיחה על עיצוב", "new_folder": "עיצוב"}"# : #"{"new_folder": "Design"}"#
        }
        let id = add(text: "שלום לכולם, היום נדבר על העיצוב")
        await organize(id)
        XCTAssertTrue(calls[0].prompt.contains("always in English"))
        XCTAssertEqual(row(id).title, "שיחה על עיצוב", "names stay in the meeting's language")
        XCTAssertEqual(row(id).folder, "Design")
        XCTAssertEqual(store.folders, ["Design"])
        XCTAssertEqual(calls.map(\.transcript).last, "עיצוב")
        XCTAssertEqual(calls.count, 2)
    }

    func test_a_name_that_stays_in_another_language_makes_no_folder() async {
        for second in [#"{"new_folder": "Дизайн"}"#, "no idea"] {
            calls = []
            respond = { [unowned self] in calls.count == 1 ? #"{"name": "A call", "new_folder": "עיצוב"}"# : second }
            let id = add()
            await organize(id)
            XCTAssertEqual(row(id).title, "A call")
            XCTAssertNil(row(id).folder)
            XCTAssertEqual(store.folders, [])
            XCTAssertNil(row(id).pendingOrganizing, "nothing is still owed")
            XCTAssertEqual(calls.count, 2, "asked once more, not again and again")
        }
    }

    /// A problem with the AI is not an answer: the folder is still to do.
    func test_a_folder_name_that_could_not_be_translated_is_asked_for_again() async {
        for problem in [Offline() as Error, limitReached] {
            calls = []
            respond = { [unowned self] in
                if calls.count == 2 { throw problem }
                return #"{"name": "A call", "new_folder": "עיצוב"}"#
            }
            let id = add()
            await organize(id)
            XCTAssertEqual(row(id).title, "A call")
            XCTAssertNil(row(id).folder)
            XCTAssertEqual(row(id).pendingOrganizing?.wantsFolder, true)
            answer(newFolder: "Design")
            llm.noteSuccess()
            organizer.retry(id)
            await organizer.finish()
            XCTAssertEqual(row(id).folder, "Design")
        }
    }

    /// The recording still has its temporary name: that comes first.
    func test_a_folder_name_that_could_not_be_translated_does_not_hold_up_the_name() async {
        respond = { [unowned self] in
            if calls.count == 1 { return #"{"name": "", "new_folder": "עיצוב"}"# }
            if calls.count == 2 { throw Offline() }
            return #"{"name": "Launch plan", "new_folder": "Design"}"#
        }
        let id = add()
        await organize(id)
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertEqual(row(id).folder, "Design")
        XCTAssertNil(row(id).pendingOrganizing)
        XCTAssertEqual(calls.count, 3)
    }

    func test_a_folder_the_user_named_in_another_language_is_used_as_it_is() async {
        store.createFolder("עיצוב")
        for answered in [("עיצוב", ""), ("", "עיצוב")] {
            calls = []
            answer(name: "A call", folder: answered.0, newFolder: answered.1)
            let id = add()
            await organize(id)
            XCTAssertEqual(row(id).folder, "עיצוב")
            XCTAssertEqual(calls.count, 1)
        }
        XCTAssertEqual(store.folders, ["עיצוב"])
    }

    func test_which_names_are_in_latin_letters() {
        for name in ["Design", "1:1", "Café", "Q3 / 2026", ""] { XCTAssertTrue(RecordingOrganizer.isInLatinLetters(name), name) }
        for name in ["עיצוב", "Дизайн", "設計", "Design עיצוב", "تصميم"] { XCTAssertFalse(RecordingOrganizer.isInLatinLetters(name), name) }
    }

    func test_a_folder_from_the_user_is_never_replaced() async {
        store.createFolder("Work")
        answer(name: "A call", folder: "Work")
        let before = add(folder: "Family")
        await organize(before)
        XCTAssertEqual(row(before).folder, "Family")
        XCTAssertFalse(calls[0].prompt.contains("new_folder: only when"), "not even asked for")

        let meanwhile = add()
        respond = { [unowned self] in
            store.assign(row(meanwhile), toFolder: "Family")
            return #"{"name": "A call", "folder": "Work"}"#
        }
        await organize(meanwhile)
        XCTAssertEqual(row(meanwhile).folder, "Family")
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func test_undo_removes_a_new_folder_only_when_it_is_empty() async throws {
        for hasOther in [false, true] {
            answer(name: "A call", newFolder: "Design")
            let id = add()
            await organize(id)
            XCTAssertEqual(row(id).folder, "Design")
            XCTAssertEqual(store.folders, ["Design"])
            let toast = try XCTUnwrap(toasts.toasts.last)
            XCTAssertEqual(toast.text, "Made a new folder, Design, and filed \(hasOther ? "\u{201C}A call\u{201D}" : "this") there")

            if hasOther { store.assign(row(add()), toFolder: "Design") }
            toasts.undo(toast)
            XCTAssertNil(row(id).folder)
            XCTAssertEqual(row(id).title, "A call", "the name stays")
            XCTAssertEqual(store.folders, hasOther ? ["Design"] : [])
        }
    }

    func test_undo_leaves_a_recording_the_user_moved_since() async throws {
        store.createFolder("Work")
        answer(name: "A call", folder: "Work")
        let id = add()
        await organize(id)
        store.assign(row(id), toFolder: "Family")
        toasts.undo(try XCTUnwrap(toasts.toasts.last))
        XCTAssertEqual(row(id).folder, "Family")
        XCTAssertTrue(store.folders.contains("Work"))
    }

    /// One at a time, so the second one sees the folder the first one made.
    func test_two_recordings_of_a_kind_share_the_new_folder() async {
        answer(name: "A call", newFolder: "Design")
        let (first, second) = (add(), add())
        organizer.summaryFinished(row(first))
        organizer.summaryFinished(row(second))
        await organizer.finish()
        XCTAssertEqual([first, second].map { row($0).folder }, ["Design", "Design"])
        XCTAssertFalse(calls[0].prompt.contains("- Design"))
        XCTAssertTrue(calls[1].prompt.contains("- Design: \"A call\""))
    }

    func test_the_ai_learns_from_folders_the_user_corrected() async {
        store.createFolder("Work")
        answer(name: "Dentist", folder: "Work")
        let moved = add()
        await organize(moved)
        store.assign(row(moved), toFolder: "Family")
        answer(name: "Karaoke", folder: "Work")
        let removed = add()
        await organize(removed)
        XCTAssertTrue(calls[1].prompt.contains("- \"Dentist\" belongs in Family, not in Work"))
        store.assign(row(removed), toFolder: nil)

        // Also after a relaunch.
        organizer = makeOrganizer()
        await organize(add())
        XCTAssertTrue(calls[2].prompt.contains("- \"Dentist\" belongs in Family, not in Work"))
        XCTAssertTrue(calls[2].prompt.contains("- \"Karaoke\" does not belong in Work"))
    }

    // MARK: - When

    func test_it_waits_until_the_save_dialog_is_closed() async {
        var isOpen = true
        organizer.isWaitingForUser = { _ in isOpen }
        let id = add()
        await organize(id)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(settled.isEmpty, "not sent anywhere before it is saved")

        isOpen = false
        organizer.userSaved()
        await organizer.finish()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertEqual(settled, [id])
    }

    /// A dialog left open doesn't hold up the next recording.
    func test_another_recording_goes_ahead_of_an_open_dialog() async {
        let (open, next) = (add(), add())
        organizer.isWaitingForUser = { $0 == open }
        await organize(open)
        await organize(next)
        XCTAssertEqual(row(next).title, "Launch plan")
        XCTAssertEqual(row(open).title, temporary)
    }

    func test_a_discarded_recording_gets_nothing() async {
        // While it waits, and while the AI is thinking.
        organizer.isWaitingForUser = { _ in true }
        let waiting = add()
        await organize(waiting)
        store.permanentlyDelete(row(waiting))
        organizer.isWaitingForUser = { _ in false }
        organizer.userSaved()
        await organizer.finish()
        XCTAssertTrue(calls.isEmpty)

        let asked = add()
        respond = { [unowned self] in
            store.permanentlyDelete(row(asked))
            return #"{"name": "A call", "new_folder": "Design"}"#
        }
        await organize(asked)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(store.folders, [])
        XCTAssertTrue(toasts.toasts.isEmpty)
        XCTAssertTrue(organizer.failures.isEmpty)
        XCTAssertTrue(settled.isEmpty)
    }

    func test_a_recording_in_recently_deleted_gets_nothing() async {
        let id = add()
        store.softDelete(row(id))
        await organize(id)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(settled.isEmpty)
    }

    func test_undoing_a_delete_names_it_after_all() async {
        // The summary was ready while it was deleted.
        let early = add()
        store.softDelete(row(early))
        await organize(early)
        // Deleted while the AI was answering.
        let late = add()
        let answer = respond
        respond = { [unowned self] in
            respond = answer
            store.softDelete(row(late))
            return try await answer()
        }
        await organize(late)
        XCTAssertEqual(settled, [])
        XCTAssertEqual([early, late].map { row($0).title }, [temporary, temporary])

        store.restore(row(early))
        store.restore(ids: [late])
        await settle()
        XCTAssertEqual([early, late].map { row($0).title }, ["Launch plan", "Launch plan"])
        XCTAssertEqual(Set(settled), [early, late])
        XCTAssertEqual(settled.count, 2)
    }

    func test_undoing_a_delete_from_an_earlier_launch_names_it() async {
        let id = add()
        store.softDelete(row(id))
        organizer = makeOrganizer()
        organizer.resume()
        store.restore(row(id))
        await settle()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertEqual(settled, [id])
    }

    func test_undoing_a_delete_still_waits_for_the_summary() async {
        let id = add(summary: nil)
        store.softDelete(row(id))
        store.restore(row(id))
        await settle()
        XCTAssertTrue(calls.isEmpty)
        await organize(id)
        XCTAssertEqual(row(id).title, "Launch plan")
    }

    func test_it_continues_after_a_relaunch() async throws {
        let id = add()
        let old = add("From before the AI")
        store.setPendingOrganizing(for: old) { $0 = nil }
        // Its summary isn't written yet: the summarizer brings it in.
        let unsummarized = add(summary: nil)
        store.waitForPendingWrites()

        let relaunched = RecordingStore(rootDirectory: root)
        store = relaunched
        organizer = makeOrganizer(store: relaunched)
        organizer.resume()
        await organizer.finish()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertEqual(row(old).title, "From before the AI")
        XCTAssertEqual(row(unsummarized).title, temporary)
        XCTAssertEqual(calls.count, 1)
    }

    func test_nothing_is_asked_without_an_ai() async {
        llm.tool = .none
        let id = add()
        await organize(id)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(row(id).pendingOrganizing)
        XCTAssertEqual(settled, [id], "still sent on")
    }

    // MARK: - Problems

    func test_a_failure_is_told_and_given_up_after_three() async {
        let id = add()
        for attempt in 1...3 {
            respond = { throw attempt == 2 ? Offline() : LLMRunnerError.timedOut(seconds: 60) }
            await organize(id)
            XCTAssertEqual(row(id).pendingOrganizing?.attempts, attempt)
            XCTAssertNotNil(organizer.failures[id])
        }
        XCTAssertEqual(organizer.failures[id], "Claude didn't answer in time. Try again.")
        XCTAssertEqual(row(id).title, temporary)
        XCTAssertFalse(row(id).isNameTemporary, "the name it has is the name it keeps")
        XCTAssertEqual(settled, [id, id, id], "a failure doesn't hold up what comes after")

        await organize(id)
        organizer.resume()
        await organizer.finish()
        XCTAssertEqual(calls.count, 5, "only the user starts another")

        answer(name: "Launch plan")
        organizer.retry(id)
        await organizer.finish()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertNil(organizer.failures[id])
    }

    // MARK: Slow and empty answers

    func test_a_slow_answer_is_given_up_after_a_minute_and_asked_for_again_once() async {
        llm.cliTimeout = 300
        respond = { [unowned self] in
            if calls.count == 1 { throw LLMRunnerError.timedOut(seconds: 60) }
            return #"{"name": "Launch plan"}"#
        }
        let id = add()
        await organize(id)
        XCTAssertEqual(calls.map(\.timeout), [60, 300], "slow twice is a slow model, not a stuck one")
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertTrue(organizer.failures.isEmpty)

        llm.cliTimeout = 45
        (calls, respond) = ([], { throw LLMRunnerError.timedOut(seconds: 45) })
        let slow = add()
        await organize(slow)
        XCTAssertEqual(calls.map(\.timeout), [45, 45], "the user's own limit when it is shorter")
        XCTAssertEqual(row(slow).pendingOrganizing?.attempts, 1, "at the next launch again")
        XCTAssertNotNil(organizer.failures[slow])

        llm.cliTimeout = 600
        calls = []
        answer(name: "Launch plan")
        await organize(add())
        XCTAssertEqual(calls.map(\.timeout), [600], "allowed by the user, for a slow model")

        llm.cliTimeout = 300
        llm.tool = .openaiCompatible
        (llm.openAIBaseURL, llm.openAIModelName) = ("http://localhost:1234/v1", "local")
        calls = []
        await organize(add())
        XCTAssertEqual(calls.map(\.timeout), [300], "a model on this Mac can need minutes")
    }

    // MARK: "Naming…"

    func test_naming_is_shown_while_the_ai_is_asked_for_a_name() async {
        let id = add()
        XCTAssertFalse(organizer.isNaming(row(id)))
        var during: [Bool] = []
        respond = { [unowned self] in
            during.append(organizer.isNaming(row(id)))
            store.rename(row(id), to: "Budget")
            during.append(organizer.isNaming(row(id)))
            throw LLMRunnerError.emptyOutput
        }
        await organize(id)
        XCTAssertEqual(during, [true, false], "gone when the user names it")
        XCTAssertFalse(organizer.isNaming(row(id)))

        let failed = add()
        respond = { throw LLMRunnerError.emptyOutput }
        await organize(failed)
        XCTAssertNotNil(organizer.failures[failed])
        XCTAssertFalse(organizer.isNaming(row(failed)))

        let named = add("Budget", wantsName: false)
        respond = { [unowned self] in
            XCTAssertFalse(organizer.isNaming(row(named)), "only a folder")
            return "{}"
        }
        await organize(named)
    }

    func test_an_empty_name_is_asked_for_once_more() async {
        for first in [#"{"name": "", "folder": "", "new_folder": ""}"#, "There is too little here to name."] {
            calls = []
            respond = { [unowned self] in calls.count == 1 ? first : #"{"name": "Buying milk"}"# }
            let id = add(summary: "A short note.", text: "Buy milk")
            await organize(id)
            XCTAssertEqual(row(id).title, "Buying milk")
            XCTAssertNil(row(id).pendingOrganizing)
            XCTAssertEqual(calls.count, 2)
            XCTAssertTrue(calls[1].prompt.contains("needs a name"))
            XCTAssertEqual(calls[1].summary, "A short note.")
            XCTAssertEqual(calls[1].transcript, "Buy milk", "one line says little")
        }
    }

    func test_a_name_that_stays_empty_is_still_owed() async {
        respond = { #"{"name": "", "folder": "", "new_folder": "Shopping"}"# }
        let id = add()
        await organize(id)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(row(id).title, temporary)
        XCTAssertEqual(row(id).folder, "Shopping", "what did come back is used")
        XCTAssertEqual(row(id).pendingOrganizing?.attempts, 1)
        XCTAssertEqual(settled, [id])
        // The next launch.
        (calls, organizer) = ([], makeOrganizer())
        answer(name: "Buying milk", folder: "Other")
        organizer.resume()
        await organizer.finish()
        XCTAssertEqual(row(id).title, "Buying milk")
        XCTAssertEqual(row(id).folder, "Shopping")
    }

    /// Only a folder was asked for, and none is a good answer.
    func test_no_folder_is_no_reason_to_ask_again() async {
        answer()
        let id = add("Budget", wantsName: false)
        await organize(id)
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(row(id).pendingOrganizing)
    }

    func test_quitting_while_the_name_is_on_its_way() async throws {
        let id = add()
        let gate = TestGate()
        respond = { await gate.wait(); return #"{"name": "Too late"}"# }
        organizer.summaryFinished(row(id))
        await until { calls.count == 1 }
        store.waitForPendingWrites()
        // The files as they are now, as after a crash.
        let copy = root.deletingLastPathComponent().appendingPathComponent("copy-\(UUID())")
        try FileManager.default.copyItem(at: root, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let reopened = RecordingStore(rootDirectory: copy)
        answer(name: "Launch plan")
        let relaunched = makeOrganizer(store: reopened)
        relaunched.resume()
        await relaunched.finish()
        XCTAssertEqual(reopened.recordings.first?.title, "Launch plan")
        XCTAssertNil(reopened.recordings.first?.pendingOrganizing)
        gate.open()
    }

    func test_an_unreadable_answer_is_a_failure() async {
        respond = { "I'd call it Launch plan." }
        let id = add()
        await organize(id)
        XCTAssertEqual(row(id).title, temporary)
        XCTAssertEqual(organizer.failures[id], "Claude gave no answer. Try again.")
    }

    func test_try_again_writes_a_missing_summary_first() {
        var asked: [UUID] = []
        organizer.writeSummary = { asked.append($0.id) }
        let id = add(summary: nil)
        organizer.retry(id)
        XCTAssertEqual(asked, [id])
        XCTAssertTrue(calls.isEmpty)
    }

    // MARK: - Usage limit

    func test_it_waits_while_the_usage_limit_is_reached() async {
        llm.noteFailure(limitReached)
        let id = add()
        await organize(id)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(row(id).pendingOrganizing?.attempts, 0)
        XCTAssertTrue(settled.isEmpty)

        llm.noteSuccess()
        await settle()
        XCTAssertEqual(row(id).title, "Launch plan")
    }

    /// The limit can also be reached by this very call. That is not the
    /// recording's fault, so it is done when the limit is over.
    func test_a_recording_that_hits_the_limit_is_done_when_the_limit_is_over() async {
        respond = { [unowned self] in throw limitReached }
        let id = add()
        await organize(id)
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(llm.isPaused)
        XCTAssertEqual(row(id).pendingOrganizing?.attempts, 0)
        XCTAssertNotNil(organizer.failures[id], "its page says why it has no name")
        XCTAssertTrue(settled.isEmpty)

        answer(name: "Launch plan")
        llm.noteSuccess()
        await settle()
        XCTAssertEqual(row(id).title, "Launch plan")
        XCTAssertNil(organizer.failures[id])
        XCTAssertEqual(settled, [id])
    }

    /// Recorded during the pause, so it has no summary yet. The name should
    /// come from the summary, and what is sent on should have it.
    func test_after_a_pause_the_summary_comes_first() async {
        llm.noteFailure(limitReached)
        let id = add(summary: nil)
        await organize(id)
        llm.noteSuccess()
        await settle()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(settled.isEmpty)

        var summarized = row(id)
        summarized.summary = "We planned the launch."
        store.update(summarized)
        await organize(id)
        XCTAssertEqual(calls.map(\.summary), ["We planned the launch."])
        XCTAssertEqual(settled, [id])
    }

    func test_turning_the_ai_off_during_a_pause_lets_the_recording_go() async {
        llm.noteFailure(limitReached)
        let id = add(summary: nil)
        await organize(id)
        llm.tool = .none
        await settle()
        XCTAssertNil(row(id).pendingOrganizing)
        XCTAssertEqual(settled, [id])
    }

    /// "Try again" is a click, so it asks right away.
    func test_try_again_asks_even_during_a_pause() async {
        llm.noteFailure(limitReached)
        let id = add()
        organizer.retry(id)
        await organizer.finish()
        XCTAssertEqual(row(id).title, "Launch plan")
    }
}
