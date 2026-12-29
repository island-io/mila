import AppKit

/// Setup: which step is showing, and whether to show it at all (#506). New
/// users go through it at the first launch, and people who used Mila before
/// it existed once, at the first launch that has it. The step is saved, so
/// quitting halfway continues where it stopped.
///
/// Everything Mila wants to ask someone who upgrades belongs in here, or in
/// one card on Home when it has to wait. Never in a window of its own.
@MainActor
final class SetupGuide: ObservableObject {
    /// The numbers are saved, so a new step gets a new one.
    enum Step: Int {
        case welcome = 0, ai, calendar, afterMeetings, ready
        /// Only for someone who has recordings without a folder.
        case folders = 5
    }

    /// Nil when setup isn't open.
    @Published private(set) var step: Step?
    /// Someone who already used Mila is going through it.
    private(set) var isUpgrade = false

    private let defaults: UserDefaults
    private let isTestRun: Bool
    private let canUseTools: () -> Bool
    private let sorter: FolderSorter?
    private static let stepKey = "setup.step"
    private static let upgradeKey = "setup.isUpgrade"
    /// Not `setup.done`: test versions of 2.0 also set that one for people
    /// who never saw the setup.
    private static let finishedKey = "setup.finished"

    /// - Parameters:
    ///   - isNewUser: whether this Mac has never run Mila.
    ///   - isTestRun: nothing is shown by itself, and nothing is saved.
    ///   - canUseTools: whether the connected AI can reach the calendar,
    ///     Slack and Gmail. Without one those two steps are skipped.
    init(defaults: UserDefaults = .standard, isNewUser: Bool, isTestRun: Bool = false,
         sorter: FolderSorter? = nil, canUseTools: @escaping () -> Bool) {
        self.defaults = defaults
        self.isTestRun = isTestRun
        self.sorter = sorter
        self.canUseTools = canUseTools
        guard !isTestRun, !defaults.bool(forKey: Self.finishedKey) else { return }
        if let saved = defaults.object(forKey: Self.stepKey) as? Int {
            isUpgrade = defaults.bool(forKey: Self.upgradeKey)
            let step = Step(rawValue: saved) ?? .welcome
            show(step == .folders && !asksAboutFolders ? .ready : step)
        } else {
            isUpgrade = !isNewUser
            defaults.set(isUpgrade, forKey: Self.upgradeKey)
            show(.welcome)
        }
        // They have nothing to sort: Mila files what they record.
        if !isUpgrade { sorter?.endOffer() }
    }

    /// The steps, for the bars at the bottom.
    var steps: [Step] {
        [.welcome, .ai, .calendar, .afterMeetings] + (isUpgrade ? [.folders] : []) + [.ready]
    }

    /// The step a finished setup was opened at again. Going back from it
    /// closes setup.
    private var openedAt: Step?

    /// Opens setup at one step, from Home or the sidebar.
    func open(at step: Step) {
        // Not finished yet, only hidden by a recording: go on from here.
        if self.step == nil { openedAt = step }
        show(step)
    }

    func next() {
        switch step {
        case .welcome: show(.ai)
        case .ai: show(canUseTools() ? .calendar : afterTools)
        case .calendar: show(.afterMeetings)
        case .afterMeetings: show(afterTools)
        case .folders: show(.ready)
        case .ready: finish()
        case nil: break
        }
    }

    func back() {
        if step == openedAt { return finish() }
        switch step {
        case .ai: show(.welcome)
        case .calendar: show(.ai)
        case .afterMeetings: show(.calendar)
        // The question about folders was answered.
        case .folders, .ready: show(canUseTools() ? .afterMeetings : .ai)
        case .welcome, nil: break
        }
    }

    private var shownAt = Date.distantPast

    /// A double click on "Continue" must not also answer the question that
    /// comes up under the pointer.
    func isDoubleClick(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(shownAt) < NSEvent.doubleClickInterval
    }

    private var asksAboutFolders: Bool { isUpgrade && sorter?.offer != nil }
    private var afterTools: Step { asksAboutFolders ? .folders : .ready }

    /// "Use Mila without AI".
    func skipToEnd() {
        if openedAt == nil { show(.ready) } else { finish() }
    }

    /// Also for leaving early: it isn't shown again.
    func finish() {
        if !isTestRun {
            defaults.set(true, forKey: Self.finishedKey)
            for key in [Self.stepKey, Self.upgradeKey] { defaults.removeObject(forKey: key) }
        }
        step = nil
        openedAt = nil
        isUpgrade = false
    }

    private func show(_ step: Step) {
        self.step = step
        shownAt = Date()
        // Opened again later, it doesn't have to come back after a restart.
        if !isTestRun, !defaults.bool(forKey: Self.finishedKey) { defaults.set(step.rawValue, forKey: Self.stepKey) }
    }
}

extension LLMSettings {
    /// Call at launch. Connecting an AI is for new recordings: without this,
    /// everything recorded so far would be sent to it at once.
    func leaveRecordingsAlone(in store: RecordingStore, defaults: UserDefaults = .standard) {
        guard !isConfigured, !store.recordings.isEmpty || store.libraryLoadIssue != nil else { return }
        // `turnOnAutomaticAI` looks for it when an AI is connected.
        defaults.set(true, forKey: "llm.automatic.summariesWereOff")
    }
}
