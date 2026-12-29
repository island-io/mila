import Foundation

/// The drawing of one conversation: a running recording or a past one. Draws
/// only when asked, and a failure never costs the drawing on screen.
///
/// Publishes on clicks and when an answer arrives, never while people talk.
@MainActor
final class VisualsController: ObservableObject {
    enum State: Equatable {
        case idle
        case drawing
        case listening
        /// With the words, once they are known.
        case changing(heard: String?)
        case failed(String)
    }

    /// Sends a prompt and a transcript to the AI and returns its answer.
    typealias Ask = @MainActor (_ prompt: String, _ transcript: String) async throws -> String

    @Published private(set) var board = VisualBoard()
    @Published private(set) var state: State = .idle
    /// The version on screen; nil is the latest.
    @Published private(set) var viewed: Int?
    @Published private(set) var selectedSlideID: String?
    /// Whether the live page shows the drawing.
    @Published var isOpen = false

    let isLive: Bool
    /// The transcript right now.
    var lines: () -> [VisualsLine] = { [] }
    /// Called after every new version, to save it.
    var onChange: (VisualBoard) -> Void = { _ in }
    /// Turns an error of `ask` into words for the user.
    var explain: (Error) -> String = { _ in "The AI didn't answer." }

    private let ask: Ask
    private let capture: any TalkCapture
    /// A forgotten "Done talking" must not keep the meeting out of the transcript.
    private let talkLimit: Duration

    private var task: Task<Void, Never>?
    private var limitTask: Task<Void, Never>?
    /// Goes up whenever a run stops counting; its answer is then dropped.
    private var run = 0
    private var again: ((VisualsController) -> Void)?
    /// The change the user typed, until the drawing has it. The text box takes
    /// it back when it failed.
    private(set) var typed: String?
    /// What is in the text box and not sent. In a narrow window the box goes
    /// away while the transcript shows.
    var draft = ""

    init(isLive: Bool, board: VisualBoard = .init(), capture: any TalkCapture,
         talkLimit: Duration = .seconds(60), ask: @escaping Ask) {
        self.isLive = isLive
        self.board = board
        self.capture = capture
        self.talkLimit = talkLimit
        self.ask = ask
    }

    // MARK: What is on screen

    var index: Int? { viewed ?? board.versions.indices.last }
    var version: VisualBoard.Version? { index.map { board.versions[$0] } }
    var slides: [Slide] { version?.slides ?? [] }
    var slide: Slide? { slides.first { $0.id == selectedSlideID } ?? slides.first }
    var hasSlides: Bool { !board.isEmpty }

    var isBusy: Bool {
        switch state {
        case .drawing, .changing: return true
        case .idle, .listening, .failed: return false
        }
    }

    var isListening: Bool { state == .listening }

    /// What is new on the slide on screen. Only the latest version shows it.
    var changedParts: Set<String> {
        guard viewed == nil, let slide, board.versions.count > 1 else { return [] }
        let before = board.versions[board.versions.count - 2].slides
        return SlideChanges(from: before, to: slides).parts[slide.id] ?? []
    }

    /// Lines said since the drawing on screen.
    func newLineCount(in starts: some Sequence<Double>) -> Int {
        guard let version else { return starts.reduce(0) { n, _ in n + 1 } }
        let covered = version.coveredUntil ?? -1
        return starts.reduce(0) { $1 > covered ? $0 + 1 : $0 }
    }

    /// Beside the button that draws. Nothing before the first drawing.
    func newLinesNote(_ count: Int) -> String? {
        guard hasSlides else { return nil }
        return count == 0 ? "Up to date" : "\(count) new line\(count == 1 ? "" : "s") since this drawing"
    }

    func select(_ id: String) { selectedSlideID = id }

    var canGoBack: Bool { (index ?? 0) > 0 }
    var canGoForward: Bool { viewed != nil }

    func back() {
        guard let index, index > 0 else { return }
        view(index - 1)
    }

    func forward() {
        guard let viewed else { return }
        view(viewed + 1)
    }

    func latest() { view(board.versions.count - 1) }

    private func view(_ index: Int) {
        guard board.versions.indices.contains(index), !isBusy else { return }
        viewed = index == board.versions.count - 1 ? nil : index
        if case .failed = state { state = .idle }
    }

    // MARK: Drawing

    /// The first drawing, the new lines of a running recording, or the whole
    /// conversation again for a past one.
    func draw() {
        guard !isBusy, !isListening else { return }
        typed = nil
        let lines = lines()
        guard !lines.isEmpty else { return fail("There is no transcript to draw yet.") { $0.draw() } }
        let base = index, version = version
        let current = version?.slides ?? [], changes = version?.changes ?? []
        let isUpdate = isLive && version != nil

        let prompt: String, sent: [VisualsLine]
        var before = 0
        if version == nil {
            prompt = VisualsPrompt.first()
            sent = lines
        } else if isUpdate {
            let covered = version?.coveredUntil ?? -1
            let old = lines.filter { $0.start <= covered }.suffix(4)
            before = old.count
            sent = old + lines.filter { $0.start > covered }
            prompt = VisualsPrompt.update(current: current, changes: changes)
        } else {
            sent = lines
            prompt = VisualsPrompt.again(current: current, changes: changes)
        }
        let transcript = sent.enumerated()
            .map { ($0 < before ? "(before) " : "") + $1.written }.joined(separator: "\n")
        let until = lines.map(\.start).max()

        start(.drawing) { [weak self] run in
            await self?.answer(run, prompt: prompt, transcript: transcript, retry: { $0.draw() }) { me, answer in
                guard !answer.slides.isEmpty || isUpdate else {
                    return me.fail(version == nil ? "There is nothing to draw yet." : "Mila couldn't draw that again.") { $0.draw() }
                }
                let slides = SlideMerge.merge(answer, into: current, mode: isUpdate ? .update : .replace)
                let diff = SlideChanges(from: current, to: slides)
                let note: String
                if version == nil {
                    note = me.isLive ? "Drawn from what was said so far" : "Drawn from the whole transcript"
                } else {
                    note = isUpdate ? diff.note : "Drawn again from the whole transcript"
                }
                me.apply(.init(slides: slides, note: note, coveredUntil: until, changes: changes), from: base, diff: diff)
            }
        }
    }

    // MARK: Asking for a change

    /// Whether a change can be asked for now.
    var canChange: Bool { hasSlides && !isBusy && !isListening }

    func write(_ text: String) {
        guard canChange, let words = VisualsAnswer.line(text, 600) else { return }
        typed = words
        start(.changing(heard: words)) { [weak self] run in await self?.change(words, run: run) }
    }

    func startTalking() {
        guard canChange else { return }
        typed = nil
        start(.listening) { [weak self, capture] run in
            do {
                try await capture.start()
                guard let self, self.run == run else { return }
                self.limitTask = Task { [weak self, talkLimit = self.talkLimit] in
                    try? await Task.sleep(for: talkLimit)
                    guard !Task.isCancelled else { return }
                    self?.finishTalking()
                }
            } catch {
                guard let self, self.run == run else { return }
                self.fail(error.localizedDescription) { $0.startTalking() }
            }
        }
    }

    /// `quietly`: the recording was paused, so having heard nothing is no failure.
    func finishTalking(quietly: Bool = false) {
        guard isListening else { return }
        limitTask?.cancel()
        start(.changing(heard: nil)) { [weak self, capture] run in
            do {
                let words = try await capture.finish()
                guard let self, self.run == run else { return }
                self.board.talks = self.talks
                guard let words = VisualsAnswer.line(words, 600) else {
                    if quietly { return self.state = .idle }
                    return self.fail("Mila heard nothing, so nothing changed.") { $0.startTalking() }
                }
                await self.change(words, run: run)
            } catch {
                guard let self, self.run == run else { return }
                self.fail(error.localizedDescription) { $0.startTalking() }
            }
        }
    }

    func cancelTalking() {
        guard isListening else { return }
        stop()
        capture.cancel()
        board.talks = talks
        state = .idle
    }

    /// The paused recording goes on, so a change can be said after all.
    func recordingResumed() {
        guard state == .failed(LiveTalk.pausedProblem.message) else { return }
        state = .idle
        again = nil
    }

    private func change(_ words: String, run: Int) async {
        guard let base = index, let version else { return }
        let isTyped = typed != nil
        state = .changing(heard: words)
        let retry: (VisualsController) -> Void = { me in
            me.start(.changing(heard: words)) { [weak me] run in await me?.change(words, run: run) }
        }
        let prompt = VisualsPrompt.change(current: version.slides, showing: slide?.id, changes: version.changes, request: words, isTyped: isTyped)
        let heard = lines().map(\.start).max()
        await answer(run, prompt: prompt, transcript: recentTranscript(), retry: retry) { me, answer in
            if answer.isUndo { return me.undo(from: base, again: isTyped ? retry : { $0.startTalking() }) }
            let slides = SlideMerge.merge(answer, into: version.slides, mode: .change)
            let diff = SlideChanges(from: version.slides, to: slides)
            guard !diff.isSame else {
                return isTyped
                    ? me.fail("Nothing changed for “\(words)”. Try writing it another way.", again: retry)
                    : me.fail("Nothing changed for “\(words)”. Try saying it another way.") { $0.startTalking() }
            }
            me.apply(.init(slides: slides, note: answer.note.isEmpty ? "Changed the drawing" : answer.note,
                           coveredUntil: version.coveredUntil, heardUntil: heard, changes: version.changes + [words]),
                     from: base, diff: diff)
        }
    }

    private func undo(from base: Int, again: @escaping (VisualsController) -> Void) {
        guard base > 0 else { return fail("There is nothing to take back.", again: again) }
        var version = board.versions[base - 1]
        version.id = UUID()
        version.note = "Went back one version"
        apply(version, from: base, diff: SlideChanges(from: board.versions[base].slides, to: version.slides))
    }

    /// The end of the transcript, enough to know what a change is about.
    private func recentTranscript() -> String {
        var length = 0
        return lines().reversed().map(\.written).prefix { length += $0.count + 1; return length <= 12_000 }
            .reversed().joined(separator: "\n")
    }

    // MARK: Failures

    func tryAgain() {
        guard case .failed = state, let again else { return }
        state = .idle
        again(self)
    }

    private func fail(_ message: String, again: @escaping (VisualsController) -> Void) {
        self.again = again
        state = .failed(message)
    }

    // MARK: Runs

    /// Asks, checks the answer and hands it over, unless this run stopped counting.
    private func answer(_ run: Int, prompt: String, transcript: String,
                        retry: @escaping (VisualsController) -> Void,
                        then use: (VisualsController, VisualsAnswer) -> Void) async {
        do {
            let answer = try VisualsAnswer.parse(await ask(prompt, transcript))
            guard self.run == run else { return }
            use(self, answer)
        } catch {
            guard self.run == run else { return }
            fail(error is VisualsAnswer.Problem ? "The answer wasn't a drawing." : explain(error), again: retry)
        }
    }

    private func start(_ state: State, _ body: @escaping @MainActor (Int) async -> Void) {
        stop()
        self.state = state
        let run = run
        task = Task { await body(run) }
    }

    private func stop() {
        run += 1
        task?.cancel()
        task = nil
        limitTask?.cancel()
        limitTask = nil
    }

    private func apply(_ version: VisualBoard.Version, from base: Int?, diff: SlideChanges) {
        let isOnOldVersion = base != board.versions.indices.last, shown = slide?.id
        if diff.isSame, !isOnOldVersion, !board.isEmpty {
            board.markCovered(until: version.coveredUntil, note: version.note)
        } else {
            board.add(version, from: base)
        }
        viewed = nil
        typed = nil
        state = .idle
        selectedSlideID = diff.slideToShow(current: shown)
        onChange(board)
    }

    private var talks: [TalkRange] { isLive ? capture.talks : board.talks }

    // MARK: Deleted lines

    /// The user deleted a line that started at `start`, or, with nil, any lines
    /// of a saved recording, whose times can differ from those drawn live.
    /// Drawings that cover them go, and so does an answer still on its way.
    func linesRemoved(from start: Double? = nil) {
        let wasDrawing = state == .drawing, count = board.versions.count
        board.forgetDrawings(covering: start)
        if !isListening || board.isEmpty {
            stop()
            capture.cancel()
            state = .idle
            again = nil
        }
        board.talks = talks
        if board.versions.count != count { viewed = nil }
        if wasDrawing { draw() }
    }

    // MARK: A recording starts and ends

    /// Forgets everything, for the next recording.
    func reset() {
        stop()
        capture.cancel()
        board = VisualBoard()
        draft = ""
        state = .idle
        viewed = nil
        selectedSlideID = nil
        isOpen = false
        again = nil
        typed = nil
    }

    /// Stops listening and drawing, and returns what to save with the
    /// recording. A drawing that isn't ready yet is dropped.
    func finish() -> VisualBoard? {
        capture.cancel()
        var board = board
        board.talks = talks
        reset()
        return board.hasNothingToSave ? nil : board
    }

    /// For tests: waits for the current run.
    func settle() async {
        while let task {
            await task.value
            if self.task == task { self.task = nil }
        }
    }
}
