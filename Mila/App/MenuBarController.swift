import Foundation
import Combine

/// App-lifetime menu-bar model. Owned by `MilaAppDelegate` — not by the
/// transient menu content — so an in-flight Start/Stop task outlives the menu
/// closing. It is a leaf `ObservableObject`: only the status label and menu
/// content observe it, never the App's scene body.
@MainActor
final class MenuBarController: ObservableObject {
    /// Live wiring supplied once by `MilaApp`. Kept behind a tiny seam so the
    /// action bindings and failure recovery can be tested without an
    /// AVAudioEngine or a real main window.
    @MainActor
    struct Runtime {
        var input: @MainActor () -> MenuBarStatusInput
        var start: @MainActor (_ microphone: Bool, _ appAudio: Bool) async -> Void
        var stop: @MainActor () async -> Void
        /// True once an accepted start has actually claimed the job.
        var startBegan: @MainActor () -> Bool
        /// Any existing UI state that needs the main window on screen
        /// (errors, permission alerts, rename/import sheets), split by
        /// whether the user's own action raised it.
        var blockingState: @MainActor () -> MenuBarBlockingState
        /// Reveals the resident main window only if it is hidden/minimized,
        /// with or without taking focus.
        var revealIfHidden: @MainActor (MenuBarRevealMode) -> Void
        /// Restores the registered main window; false when there is none.
        var restoreMainWindow: @MainActor () -> Bool
    }

    @Published private(set) var status: MenuBarStatus = .ready
    @Published private(set) var canStart = false
    @Published private(set) var canStop = false
    @Published private(set) var sourceCaption: String?
    @Published private(set) var isConfigured = false

    private var runtime: Runtime?
    private var settingsDefaults: UserDefaults
    private var observations: Set<AnyCancellable> = []
    private var defaultsObserver: NSObjectProtocol?
    private var actionInFlight = false
    /// Which action holds `actionInFlight`. A Stop gives the guard up early
    /// (see `stopAwaitingHandBack`), so its own late finish must not clear
    /// the guard of an action that started after it.
    private var actionGeneration = 0
    /// A menu Stop holds the guard only until the controller hands the job
    /// back. `stopRecording` keeps running through the live-pipeline drain
    /// after that (seconds, or a minute with a slow server) while a new
    /// recording is already allowed (issue #356); holding the guard for the
    /// drain left an enabled Start that did nothing.
    private var stopAwaitingHandBack = false
    /// Testable read-only view of the single-action guard. Kept out of the
    /// published surface so it never drives UI updates.
    var isPerformingAction: Bool { actionInFlight }
    private var lastBlockingState = MenuBarBlockingState()
    private var hasRefreshed = false

    init(settingsDefaults: UserDefaults = .standard) {
        self.settingsDefaults = settingsDefaults
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// Wire the live dependencies and start observing only low-frequency
    /// state publishers. High-frequency transcription progress and the
    /// session meters are deliberately absent.
    ///
    /// `opened` fires when a recording is saved and opened without the naming
    /// sheet (#288). A hidden window comes back for it, as it does for the
    /// sheet. Nothing waits for an answer, though, so it takes focus only when
    /// the Stop was the menu's own.
    func configure(runtime: Runtime,
                   changes: [AnyPublisher<Void, Never>] = [],
                   opened: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()) {
        self.runtime = runtime
        isConfigured = true

        observations.removeAll()
        for change in changes {
            change
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.refresh() }
                .store(in: &observations)
        }
        opened
            // Read before the hop: the hand-back that comes with this event
            // releases the menu's Stop.
            .map { [weak self] in
                self?.actionInFlight == true ? MenuBarRevealMode.activating : .withoutFocus
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.runtime?.revealIfHidden($0) }
            .store(in: &observations)
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        refresh()
    }

    /// Recompute the leaf's published state. Safe to call from any of the
    /// subscribed low-frequency publishers and from tests.
    ///
    /// Publishes only what changed. This runs on every `UserDefaults` write
    /// in the process (window-frame autosave included) and on every publish
    /// of the observed controllers, and an `@Published` assignment fires
    /// `objectWillChange` even when the value is the same — which would
    /// redraw the status item each time.
    func refresh() {
        refresh(userIsActing: actionInFlight)
    }

    /// `userIsActing`: one of the menu's own actions is in flight, so
    /// blocking UI that comes up now is the result of the user's click
    /// (see `MenuBarPolicy.reveal(from:to:userIsActing:)`).
    private func refresh(userIsActing: Bool) {
        guard let runtime else {
            publish(status: .ready, canStart: false, canStop: false, sourceCaption: nil)
            return
        }
        let input = currentInput(runtime)
        if stopAwaitingHandBack && MenuBarPolicy.stopHasHandedBack(input) {
            // The drain still running inside `stop()` is not the menu's to
            // wait for: from here a Start is accepted everywhere else too.
            stopAwaitingHandBack = false
            actionInFlight = false
        }
        publish(status: MenuBarPolicy.status(for: input),
                canStart: MenuBarPolicy.canStart(input),
                canStop: MenuBarPolicy.canStop(input),
                sourceCaption: MenuBarPolicy.sourceCaption(for: input))

        let blocking = runtime.blockingState()
        if hasRefreshed,
           let mode = MenuBarPolicy.reveal(from: lastBlockingState, to: blocking,
                                           userIsActing: userIsActing) {
            runtime.revealIfHidden(mode)
        }
        lastBlockingState = blocking
        hasRefreshed = true
    }

    private func publish(status: MenuBarStatus, canStart: Bool, canStop: Bool, sourceCaption: String?) {
        if self.status != status { self.status = status }
        if self.canStart != canStart { self.canStart = canStart }
        if self.canStop != canStop { self.canStop = canStop }
        if self.sourceCaption != sourceCaption { self.sourceCaption = sourceCaption }
    }

    var recordTitle: String {
        canStop ? "Stop Recording" : "Start Recording"
    }

    /// Fresh status for the first-close copy. Reads the live input directly so
    /// the explanation agrees with the recording even if the menu's published
    /// snapshot is a runloop turn behind.
    func currentStatus() -> MenuBarStatus {
        guard let runtime else { return .ready }
        return MenuBarPolicy.status(for: currentInput(runtime))
    }

    /// Preserve the intent captured with the displayed menu title. Revalidate
    /// against live state before execution; a stale Start or Stop must never
    /// turn into its opposite when another surface changes capture state.
    func performRecord(stopRequested: Bool) {
        guard let runtime, !actionInFlight else { return }
        let input = currentInput(runtime)

        if stopRequested {
            guard MenuBarPolicy.canStop(input) else { refresh(); return }
            let action = beginAction()
            stopAwaitingHandBack = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishAction(action) }
                guard MenuBarPolicy.canStop(self.currentInput(runtime)) else { return }
                await runtime.stop()
            }
            return
        }

        guard MenuBarPolicy.canStart(input) else { refresh(); return }
        let sources = MenuBarSourceSettings.read(from: settingsDefaults)
        let action = beginAction()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishAction(action) }
            // The Task can start a runloop turn after the menu click. Check
            // again before entering the shared toggle, which can also Stop.
            guard MenuBarPolicy.canStart(self.currentInput(runtime)) else { return }
            await runtime.start(sources.microphone, sources.appAudio)
            // A refused start with no error state must not leave the user
            // staring at a menu that silently did nothing. A permission/error
            // transition is revealed exactly once by `finishAction(_:)`'s
            // blocking-state refresh instead (never twice).
            if !runtime.startBegan() && !runtime.blockingState().isBlocking {
                runtime.revealIfHidden(.activating)
            }
        }
    }

    /// Menu "Open Mila". Returns false so the view can fall back to
    /// `openWindow(id:)` if the resident window was never registered.
    @discardableResult
    func openMainWindow() -> Bool {
        runtime?.restoreMainWindow() ?? false
    }

    private func beginAction() -> Int {
        actionGeneration &+= 1
        actionInFlight = true
        return actionGeneration
    }

    private func finishAction(_ action: Int) {
        // Blocking UI the action raised is still the user's doing in this
        // last refresh, though the guard is released first.
        let wasActing = action == actionGeneration && actionInFlight
        // A Stop that already handed the guard back finishes after its drain;
        // by then a newer action may own the guard.
        if action == actionGeneration {
            actionInFlight = false
            stopAwaitingHandBack = false
        }
        refresh(userIsActing: wasActing)
    }

    private func currentInput(_ runtime: Runtime) -> MenuBarStatusInput {
        var input = runtime.input()
        let sources = MenuBarSourceSettings.read(from: settingsDefaults)
        input.microphoneEnabled = sources.microphone
        input.appAudioEnabled = sources.appAudio
        return input
    }
}
