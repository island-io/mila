import SwiftUI
import XCTest
@testable import Mila

@MainActor
final class VisualsControllerTests: XCTestCase {

    private final class FakeTalk: TalkCapture {
        var words = "", startError: Error?
        var talks: [TalkRange] = []
        var cancels = 0
        func start() async throws { if let startError { throw startError } }
        func finish() async throws -> String { words }
        func cancel() { cancels += 1 }
    }

    /// Answers by hand, so a test decides when.
    private final class FakeAI {
        var asked: [(prompt: String, transcript: String)] = []
        var answers: [Result<String, Error>] = []
        var gate: CheckedContinuation<Void, Never>?
        var waits = false

        func ask(_ prompt: String, _ transcript: String) async throws -> String {
            asked.append((prompt, transcript))
            let answer = answers.isEmpty ? .success("{\"slides\":[]}") : answers.removeFirst()
            if waits { await withCheckedContinuation { gate = $0 } }
            return try answer.get()
        }

        func open() { gate?.resume(); gate = nil }
    }

    private struct Down: Error {}

    private let ai = FakeAI(), talk = FakeTalk()
    private var lines: [VisualsLine] = [.init(start: 1, speaker: "Dana", text: "The limit is 500")]

    private func make(isLive: Bool = true, board: VisualBoard = .init(), limit: Duration = .seconds(60)) -> VisualsController {
        let ai = ai
        let controller = VisualsController(isLive: isLive, board: board, capture: talk, talkLimit: limit) {
            try await ai.ask($0, $1)
        }
        controller.lines = { [unowned self] in self.lines }
        return controller
    }

    private func answer(_ limit: String, id: String = "s1", title: String = "Refund", note: String = "") -> Result<String, Error> {
        .success("""
        {"slides":[{"id":"\(id)","kind":"flow","title":"\(title)","nodes":[{"id":"a","text":"Ask"},\
        {"id":"b","text":"Over \(limit)?","question":true}],"edges":[{"from":"a","to":"b"}]}],"note":"\(note)"}
        """)
    }

    private func limit(_ controller: VisualsController) -> String? { controller.slide?.nodes.last?.text }

    private func say(_ words: String, to controller: VisualsController) async {
        talk.words = words
        controller.startTalking()
        await controller.settle()
        controller.finishTalking()
        await controller.settle()
    }

    private func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(4)) }
        XCTAssertTrue(done(), what)
    }

    // MARK: Paused while talking

    func test_a_pause_ends_a_talk_without_a_complaint() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("700")]
        visuals.draw(); await visuals.settle()

        talk.words = ""
        visuals.startTalking(); await visuals.settle()
        XCTAssertEqual(visuals.state, .listening)
        visuals.finishTalking(quietly: true); await visuals.settle()
        XCTAssertEqual(visuals.state, .idle)

        // What was said before the pause counts.
        talk.words = "Make it 700"
        visuals.startTalking(); await visuals.settle()
        visuals.finishTalking(quietly: true); await visuals.settle()
        XCTAssertEqual(limit(visuals), "Over 700?")
        visuals.finishTalking(quietly: true)
        XCTAssertEqual(visuals.state, .idle, "nothing to end")
    }

    func test_the_message_about_the_pause_goes_with_the_pause() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        talk.startError = LiveTalk.pausedProblem
        visuals.startTalking(); await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("The recording is paused. Resume it to say a change."))
        visuals.recordingResumed()
        XCTAssertEqual(visuals.state, .idle)

        talk.startError = Down()
        visuals.startTalking(); await visuals.settle()
        visuals.recordingResumed()
        guard case .failed = visuals.state else { return XCTFail("another problem stays: \(visuals.state)") }
    }

    func test_new_lines_are_counted_only_from_a_drawing_on() async {
        let visuals = make()
        XCTAssertNil(visuals.newLinesNote(2))
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        XCTAssertEqual(visuals.newLinesNote(0), "Up to date")
        XCTAssertEqual(visuals.newLinesNote(1), "1 new line since this drawing")
        XCTAssertEqual(visuals.newLinesNote(2), "2 new lines since this drawing")
    }

    // MARK: Deleted lines

    func test_a_deleted_line_takes_only_the_drawings_that_cover_it() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("700")]
        visuals.draw(); await visuals.settle()
        lines.append(.init(start: 65, speaker: nil, text: "Make it 700"))
        visuals.draw(); await visuals.settle()
        XCTAssertEqual(visuals.board.versions.count, 2)

        visuals.linesRemoved(from: 90)
        XCTAssertEqual(limit(visuals), "Over 700?", "not drawn yet")
        visuals.linesRemoved(from: 65)
        XCTAssertEqual(limit(visuals), "Over 500?")
        visuals.linesRemoved(from: 1)
        XCTAssertFalse(visuals.hasSlides)
        XCTAssertNil(visuals.finish())
    }

    /// A spoken change is made from the newest lines too, which the drawing
    /// before it didn't have.
    func test_a_line_a_spoken_change_was_made_from_takes_that_version_with_it() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("700")]
        visuals.draw(); await visuals.settle()
        lines.append(.init(start: 65, speaker: nil, text: "Make it 700"))
        await say("Add what they just said", to: visuals)
        XCTAssertEqual(limit(visuals), "Over 700?")
        XCTAssertEqual(visuals.newLineCount(in: lines.map(\.start)), 1, "still to be drawn")

        visuals.linesRemoved(from: 65)
        XCTAssertEqual(limit(visuals), "Over 500?")
    }

    func test_a_drawing_under_way_starts_again_without_the_deleted_line() async {
        let visuals = make()
        lines.append(.init(start: 65, speaker: nil, text: "My salary"))
        ai.answers = [answer("salary"), answer("500")]
        ai.waits = true
        visuals.draw()
        await wait("asked") { ai.gate != nil }
        let first = ai.gate
        ai.gate = nil
        lines.removeLast()
        visuals.linesRemoved(from: 65)
        XCTAssertEqual(visuals.state, .drawing)
        await wait("asked again") { ai.gate != nil }
        first?.resume()
        ai.open()
        await visuals.settle()
        XCTAssertEqual(limit(visuals), "Over 500?")
        XCTAssertEqual(visuals.board.versions.count, 1)
        XCTAssertFalse(ai.asked[1].transcript.contains("salary"))
    }

    func test_deleting_lines_of_a_saved_recording_drops_its_drawings_and_a_change_under_way() async {
        let visuals = make(isLive: false)
        var saved: [VisualBoard] = []
        visuals.onChange = { saved.append($0) }
        ai.answers = [answer("500"), answer("700")]
        visuals.draw(); await visuals.settle()
        ai.waits = true
        talk.words = "Make it 700"
        visuals.startTalking(); await visuals.settle()
        visuals.finishTalking()
        await wait("asked") { ai.gate != nil }
        visuals.linesRemoved()
        XCTAssertEqual(visuals.state, .idle)
        ai.open()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(visuals.hasSlides)
        XCTAssertEqual(saved.count, 1, "the late answer isn't saved")
    }

    // MARK: Drawing

    func test_draws_and_counts_only_new_lines() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw()
        XCTAssertEqual(visuals.state, .drawing)
        await visuals.settle()
        XCTAssertEqual(visuals.state, .idle)
        XCTAssertEqual(limit(visuals), "Over 500?")
        XCTAssertEqual(ai.asked[0].transcript, "[00:01] Dana: The limit is 500")

        lines.append(.init(start: 65, speaker: nil, text: "And Dana approves"))
        XCTAssertEqual(visuals.newLineCount(in: lines.map(\.start)), 1)
        visuals.draw()
        await visuals.settle()
        XCTAssertEqual(ai.asked[1].transcript, "(before) [00:01] Dana: The limit is 500\n[01:05] And Dana approves")
        XCTAssertEqual(visuals.newLineCount(in: lines.map(\.start)), 0)
        // Nothing new to draw is not a new version.
        XCTAssertEqual(visuals.board.versions.count, 1)
        XCTAssertEqual(visuals.version?.note, "Nothing new to draw")
    }

    func test_nothing_said_yet_asks_nobody() {
        lines = []
        let visuals = make()
        visuals.draw()
        XCTAssertEqual(visuals.state, .failed("There is no transcript to draw yet."))
        XCTAssertTrue(ai.asked.isEmpty)
    }

    func test_failure_keeps_the_drawing_and_can_be_tried_again() async {
        let visuals = make()
        ai.answers = [answer("500"), .failure(Down()), .success("no idea"), answer("700")]
        visuals.draw(); await visuals.settle()
        visuals.draw(); await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("The AI didn't answer."))
        XCTAssertEqual(limit(visuals), "Over 500?")
        visuals.tryAgain(); await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("The answer wasn't a drawing."))
        visuals.tryAgain(); await visuals.settle()
        XCTAssertEqual(visuals.state, .idle)
        XCTAssertEqual(limit(visuals), "Over 700?")
    }

    func test_past_recording_is_drawn_from_the_whole_transcript_and_saved() async {
        lines.append(.init(start: 65, speaker: nil, text: "Bye"))
        let visuals = make(isLive: false)
        var saved: [VisualBoard] = []
        visuals.onChange = { saved.append($0) }
        ai.answers = [answer("500"), answer("600")]
        visuals.draw(); await visuals.settle()
        visuals.draw(); await visuals.settle()
        XCTAssertEqual(ai.asked[1].transcript, "[00:01] Dana: The limit is 500\n[01:05] Bye")
        XCTAssertEqual(saved.map(\.versions.count), [1, 2])
        XCTAssertEqual(saved.last, visuals.board)
    }

    // MARK: Late answers

    func test_answer_for_the_last_recording_is_dropped() async {
        let visuals = make()
        ai.waits = true
        ai.answers = [answer("500")]
        visuals.draw()
        await wait("asked") { ai.gate != nil }
        visuals.reset()
        ai.open()
        await visuals.settle()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(visuals.board.isEmpty)
        XCTAssertEqual(visuals.state, .idle)
    }

    // MARK: Changes by voice

    func test_spoken_change_is_drawn_and_told_to_every_later_drawing() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("1000", note: "Changed the limit to 1000"), answer("1000")]
        visuals.draw(); await visuals.settle()
        await say("make the limit 1000", to: visuals)
        XCTAssertEqual(limit(visuals), "Over 1000?")
        XCTAssertEqual(visuals.version?.note, "Changed the limit to 1000")
        XCTAssertEqual(visuals.changedParts, ["b"])

        lines.append(.init(start: 65, speaker: nil, text: "Next"))
        visuals.draw(); await visuals.settle()
        XCTAssertTrue(ai.asked[2].prompt.contains("\"make the limit 1000\""))
        XCTAssertTrue(ai.asked[2].prompt.contains("Over 1000?"))
        XCTAssertEqual(visuals.board.latest?.changes, ["make the limit 1000"])
    }

    func test_heard_words_are_shown_while_changing() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        ai.waits = true
        talk.words = " add  a step\n"
        visuals.startTalking()
        XCTAssertTrue(visuals.isListening)
        visuals.finishTalking()
        XCTAssertEqual(visuals.state, .changing(heard: nil))
        await wait("asked") { ai.gate != nil }
        XCTAssertEqual(visuals.state, .changing(heard: "add a step"))
        ai.open()
        await visuals.settle()
    }

    // MARK: Writing a change

    func test_a_written_change_reaches_the_drawing_and_the_later_ones() async {
        let visuals = make()
        visuals.write("too early")
        XCTAssertEqual(visuals.state, .idle, "nothing to change yet")
        ai.answers = [answer("500"), answer("1000", note: "Changed the limit to 1000")]
        visuals.draw(); await visuals.settle()
        visuals.write("  ")
        XCTAssertEqual(visuals.state, .idle)

        visuals.write(" make the limit\n1000 ")
        XCTAssertEqual(visuals.state, .changing(heard: "make the limit 1000"))
        visuals.write("one at a time")
        await visuals.settle()
        XCTAssertEqual(limit(visuals), "Over 1000?")
        XCTAssertEqual(visuals.board.latest?.changes, ["make the limit 1000"])
        XCTAssertNil(visuals.typed)
        XCTAssertEqual(ai.asked.count, 2)
        XCTAssertTrue(ai.asked[1].prompt.contains("and wrote:\n\"make the limit 1000\""))
        XCTAssertFalse(ai.asked[1].prompt.contains("speech recognition"))
    }

    /// The text box takes the words back, and "Try again" sends them again
    /// instead of opening the microphone.
    func test_a_written_change_that_failed_can_be_sent_again() async {
        let visuals = make()
        ai.answers = [answer("500"), .failure(Down()), .success("{\"slides\":[]}"), answer("700")]
        visuals.draw(); await visuals.settle()
        visuals.write("make it 700"); await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("The AI didn't answer."))
        XCTAssertEqual(visuals.typed, "make it 700")
        visuals.tryAgain(); await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("Nothing changed for “make it 700”. Try writing it another way."))
        visuals.tryAgain(); await visuals.settle()
        XCTAssertEqual(limit(visuals), "Over 700?")
        XCTAssertNil(visuals.typed)
    }

    /// In a narrow window "Show transcript" takes the text box away for a while.
    func test_what_is_typed_and_not_sent_is_still_there_when_the_text_box_comes_back() async throws {
        let visuals = make()
        func textBox() async throws -> (NSWindow, NSTextField) {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ChangeField(visuals: visuals).frame(width: 400)))
            window.isReleasedWhenClosed = false
            func find(_ view: NSView?) -> NSTextField? {
                (view as? NSTextField) ?? view?.subviews.lazy.compactMap { find($0) }.first
            }
            for _ in 0..<100 where find(window.contentView) == nil {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            return (window, try XCTUnwrap(find(window.contentView)))
        }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        }

        let (first, box) = try await textBox()
        box.stringValue = "make it 700"
        box.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: box))
        try await wait { visuals.draft == "make it 700" }
        XCTAssertEqual(visuals.draft, "make it 700")
        first.close()

        let (second, again) = try await textBox()
        defer { second.close() }
        try await wait { again.stringValue == "make it 700" }
        XCTAssertEqual(again.stringValue, "make it 700")

        _ = visuals.finish()
        XCTAssertEqual(visuals.draft, "", "the next recording starts empty")
    }

    func test_a_spoken_change_after_a_written_one_is_told_apart() async {
        let visuals = make()
        ai.answers = [answer("500"), .failure(Down()), answer("700")]
        visuals.draw(); await visuals.settle()
        visuals.write("make it 600"); await visuals.settle()
        await say("make it 700", to: visuals)
        XCTAssertTrue(ai.asked[2].prompt.contains("said, out loud"))
    }

    func test_nothing_heard_changes_nothing() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        let board = visuals.board
        await say("  ", to: visuals)
        XCTAssertEqual(visuals.state, .failed("Mila heard nothing, so nothing changed."))
        XCTAssertEqual(visuals.board, board)
        XCTAssertEqual(ai.asked.count, 1)
    }

    func test_cancel_asks_nobody() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        visuals.startTalking()
        visuals.cancelTalking()
        await visuals.settle()
        XCTAssertEqual(visuals.state, .idle)
        XCTAssertEqual(talk.cancels, 1)
        XCTAssertEqual(ai.asked.count, 1)
    }

    func test_forgotten_talk_ends_by_itself() async {
        let visuals = make(limit: .milliseconds(20))
        ai.answers = [answer("500"), answer("700")]
        visuals.draw(); await visuals.settle()
        talk.words = "make it 700"
        visuals.startTalking()
        await wait("changed") { limit(visuals) == "Over 700?" }
    }

    func test_microphone_problem_is_shown() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.draw(); await visuals.settle()
        talk.startError = TalkProblem(message: "No microphone.")
        visuals.startTalking()
        await visuals.settle()
        XCTAssertEqual(visuals.state, .failed("No microphone."))
    }

    // MARK: Versions

    func test_change_from_an_earlier_version_continues_from_it() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("600"), answer("700"), answer("550")]
        visuals.draw(); await visuals.settle()
        await say("make it 600", to: visuals)
        await say("make it 700", to: visuals)
        visuals.back(); visuals.back()
        XCTAssertEqual(limit(visuals), "Over 500?")
        XCTAssertTrue(visuals.changedParts.isEmpty)
        await say("make it 550", to: visuals)

        XCTAssertTrue(ai.asked[3].prompt.contains("Over 500?"))
        XCTAssertFalse(ai.asked[3].prompt.contains("make it 700"))
        XCTAssertEqual(visuals.version?.changes, ["make it 550"])
        XCTAssertEqual(visuals.board.versions.count, 5)
        XCTAssertFalse(visuals.canGoForward)
        visuals.back()
        XCTAssertEqual(limit(visuals), "Over 500?")
        visuals.latest()
        XCTAssertEqual(limit(visuals), "Over 550?")
    }

    func test_saying_undo_goes_back_one_version() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("600"), .success("{\"undo\":true}")]
        visuals.draw(); await visuals.settle()
        await say("make it 600", to: visuals)
        await say("undo that", to: visuals)
        XCTAssertEqual(limit(visuals), "Over 500?")
        XCTAssertEqual(visuals.version?.changes, [])
        XCTAssertEqual(visuals.board.versions.count, 3)
    }

    func test_new_topic_adds_a_slide_and_shows_it() async {
        let visuals = make()
        ai.answers = [answer("500"), answer("9", id: "s2", title: "Hiring")]
        visuals.draw(); await visuals.settle()
        lines.append(.init(start: 65, speaker: nil, text: "Now hiring"))
        visuals.draw(); await visuals.settle()
        XCTAssertEqual(visuals.slides.map(\.title), ["Refund", "Hiring"])
        XCTAssertEqual(visuals.slide?.title, "Hiring")
        XCTAssertEqual(visuals.version?.note, "Added “Hiring”")
    }

    // MARK: Stop

    func test_finish_hands_over_the_board_with_the_talks_and_starts_clean() async {
        let visuals = make()
        ai.answers = [answer("500")]
        visuals.isOpen = true
        visuals.draw(); await visuals.settle()
        talk.talks = [TalkRange(start: 4, end: 6)]
        let board = visuals.finish()
        XCTAssertEqual(board?.versions.count, 1)
        XCTAssertEqual(board?.talks, [TalkRange(start: 4, end: 6)])
        XCTAssertTrue(visuals.board.isEmpty)
        XCTAssertFalse(visuals.isOpen)
        talk.talks = []
        XCTAssertNil(visuals.finish())
    }
}
