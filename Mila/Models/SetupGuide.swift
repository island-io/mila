import Foundation

/// First-run setup: which step is showing, and whether to show it at all
/// (#506). The step is saved, so quitting halfway continues where it stopped.
@MainActor
final class SetupGuide: ObservableObject {
    enum Step: Int, CaseIterable {
        case welcome, ai, calendar, afterMeetings, ready
    }

    /// Nil when setup isn't open.
    @Published private(set) var step: Step?

    private let defaults: UserDefaults
    private let canUseTools: () -> Bool
    private static let stepKey = "setup.step"
    private static let doneKey = "setup.done"

    /// - Parameters:
    ///   - isNewUser: whether this Mac has never run Mila. Someone who has
    ///     been using it gets one card on Home instead of the setup.
    ///   - canUseTools: whether the connected AI can reach the calendar,
    ///     Slack and Gmail. Without one those two steps are skipped.
    init(defaults: UserDefaults = .standard, isNewUser: Bool, canUseTools: @escaping () -> Bool) {
        self.defaults = defaults
        self.canUseTools = canUseTools
        guard !defaults.bool(forKey: Self.doneKey) else { return }
        if let saved = defaults.object(forKey: Self.stepKey) as? Int {
            step = Step(rawValue: saved) ?? .welcome
        } else if isNewUser {
            show(.welcome)
        } else {
            defaults.set(true, forKey: Self.doneKey)
        }
    }

    /// The step a finished setup was opened at again. Going back from it
    /// closes setup.
    private var openedAt: Step?

    /// Opens setup at one step, from Home or the sidebar.
    func open(at step: Step) {
        openedAt = step
        show(step)
    }

    func next() {
        switch step {
        case .welcome: show(.ai)
        case .ai: show(canUseTools() ? .calendar : .ready)
        case .calendar: show(.afterMeetings)
        case .afterMeetings: show(.ready)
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
        case .ready: show(canUseTools() ? .afterMeetings : .ai)
        case .welcome, nil: break
        }
    }

    /// "Use Mila without AI".
    func skipToEnd() {
        if openedAt == nil { show(.ready) } else { finish() }
    }

    func finish() {
        defaults.set(true, forKey: Self.doneKey)
        defaults.removeObject(forKey: Self.stepKey)
        step = nil
        openedAt = nil
    }

    private func show(_ step: Step) {
        self.step = step
        // Opened again later, it doesn't have to come back after a restart.
        if !defaults.bool(forKey: Self.doneKey) { defaults.set(step.rawValue, forKey: Self.stepKey) }
    }
}
