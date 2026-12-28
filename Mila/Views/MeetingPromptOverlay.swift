import AppKit
import SwiftUI
import Combine

/// What the meeting prompt needs from the recorder. A protocol so its rules
/// can be tested without a microphone.
@MainActor
protocol MeetingRecordingActions: AnyObject {
    /// The file being recorded, or nil when nothing is.
    var meetingRecordingURL: URL? { get }
    /// A recording is being set up, by anyone.
    var isStartingRecording: Bool { get }
    var canStartMeetingRecording: Bool { get }
    /// Fires when any of the above may have changed.
    var meetingRecordingChanges: AnyPublisher<Void, Never> { get }
    /// The language new recordings are made in, as set in the main window.
    var languageSettings: RecordingLanguageSettings { get }
    /// Returns the file being recorded, or nil when nothing was started.
    func startMeetingRecording(cancellation: CaptureStartCancellation) async -> URL?
    func stopMeetingRecording(expectedURL: URL) async
}

extension QuickActionsController: MeetingRecordingActions {
    var meetingRecordingURL: URL? { isRecording ? session.fileURL : nil }
    var meetingRecordingChanges: AnyPublisher<Void, Never> {
        $activeJob.map { _ in () }.eraseToAnyPublisher()
    }
    func stopMeetingRecording(expectedURL: URL) async {
        guard meetingRecordingURL == expectedURL else { return }
        await stopRecording()
    }
}

/// One prompt, as the coordinator decided it.
struct MeetingPrompt: Identifiable {
    enum Kind { case start, stop }

    let id = UUID()
    let app: MeetingDetector.App
    let kind: Kind
    /// The countdown does the action. Otherwise it only closes the prompt.
    let automatic: Bool
    /// The recording a stop prompt is about.
    var recordingURL: URL?
    /// A start was just tried and nothing is recording.
    var startFailed = false
    /// What the user had picked in the prompt whose start failed.
    var pickedLanguage: RecordingLanguage?
}

/// The prompt on screen: its countdown, and what the user is doing with it.
@MainActor
final class MeetingPromptCard: ObservableObject {
    /// How long the prompt stays up if the user doesn't interact.
    static let countdownSeconds: TimeInterval = 10

    let prompt: MeetingPrompt
    /// Whether the user can change what happens for this app. False when a
    /// configuration profile would override the change.
    let canChangeMode: Bool
    let offersRecordNextTime: Bool

    /// "Record next time by default". Counts only together with "Start
    /// transcribing". Using it gives the user the full countdown again, so
    /// ticking it without the mouse over the card doesn't race the clock.
    @Published var recordNextTime = false {
        didSet { elapsed = 0 }
    }
    /// The language picked on this card, or nil while the user hasn't touched
    /// it. Counts only once the recording starts. Like the box, using it gives
    /// the full countdown again.
    @Published private(set) var pickedLanguage: RecordingLanguage? {
        didSet { elapsed = 0 }
    }
    @Published var hovering = false
    @Published var hasKeyboardFocus = false
    /// The menu that is open while this prompt is up.
    @Published private(set) var openMenu: NSMenu?
    @Published private(set) var elapsed: TimeInterval = 0

    private let languageSettings: RecordingLanguageSettings
    private var subscriptions: Set<AnyCancellable> = []

    init(prompt: MeetingPrompt, mode: MeetingDetectionSettings.AppMode, canChangeMode: Bool,
         languageSettings: RecordingLanguageSettings) {
        self.prompt = prompt
        self.canChangeMode = canChangeMode
        self.offersRecordNextTime = prompt.kind == .start && !prompt.automatic
            && mode == .ask && canChangeMode
        self.languageSettings = languageSettings
        self.pickedLanguage = prompt.pickedLanguage
        guard offersLanguage else { return }
        languageSettings.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        // The open menu is a window of its own, so the pointer leaves the card
        // to use it. AppKit doesn't say which control a menu belongs to; any
        // other menu of Mila's holds the prompt just as harmlessly.
        let center = NotificationCenter.default
        center.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] in self?.openMenu = $0.object as? NSMenu }
            .store(in: &subscriptions)
        center.publisher(for: NSMenu.didEndTrackingNotification)
            .sink { [weak self] _ in self?.openMenu = nil }
            .store(in: &subscriptions)
    }

    var offersLanguage: Bool { prompt.kind == .start }
    var languageIsManaged: Bool { languageSettings.isManaged(.recordingLanguage) }

    /// The language this call would be recorded in. Until the user picks one
    /// here it follows the main window.
    var language: RecordingLanguage {
        get { pickedLanguage ?? languageSettings.current }
        set {
            guard !languageIsManaged else { return }
            pickedLanguage = newValue
        }
    }

    /// The countdown waits while the user is on the card.
    var isPaused: Bool { hovering || hasKeyboardFocus || openMenu != nil }
    var remaining: TimeInterval { max(0, Self.countdownSeconds - elapsed) }

    /// Move the countdown on. Returns true once the time is up.
    ///
    /// One step counts for at most a second. When Mila was too busy to draw,
    /// the user didn't see that time pass and couldn't have cancelled in it.
    func advance(by interval: TimeInterval) -> Bool {
        guard !isPaused else { return false }
        elapsed += min(max(0, interval), 1)
        return remaining == 0
    }
}

/// Decides when to ask about a meeting and when to record one, and shows the
/// floating prompt for both.
///
/// Per app (`MeetingDetectionSettings.AppMode`):
///   * **Ask** — a prompt offers to record when a call starts, and to stop when
///     it ends. Ignoring it changes nothing: it closes after ten seconds.
///   * **Auto** — the same prompts, but the countdown does the action. It stops
///     only the recording it started itself for that same call; for any other
///     recording it asks.
///   * **Off** — nothing.
///
/// An automatic start can be cancelled until the microphone opens: by the user,
/// by turning Auto off, by the call ending, by locking the screen and by sleep.
/// `automaticStart` holds the token that reaches the capture code for that.
@MainActor
final class MeetingPromptCoordinator: ObservableObject {
    /// A call in progress. It stays the same call while the detector loses and
    /// finds it again (a short microphone drop), until its end is confirmed.
    private struct Meeting {
        let id = UUID()
        /// The user said no to recording this call, so it isn't offered again.
        var declined = false
        /// A recording ran, or was tried, during this call. If it stopped, the
        /// user or Mila had a reason: a new one is offered, never started.
        var recordingUsed = false
    }
    private struct AutomaticRecording {
        let appID: String
        let meetingID: UUID
        let url: URL
    }

    private let detector: MeetingDetector
    private let settings: MeetingDetectionSettings
    private let actions: any MeetingRecordingActions
    /// Tests: no panel, no countdown timer, no polling of the real Mac.
    private let headless: Bool
    private let lockNotifications: NotificationCenter
    private let sleepNotifications: NotificationCenter
    private let screenIsLocked: @Sendable () -> Bool

    private var running = false
    private var screenLocked = false
    private var asleep = false
    private var subscriptions: Set<AnyCancellable> = []
    private var meetings: [String: Meeting] = [:]
    /// Set until the start is over, so also while a cancelled one is taken back.
    private var automaticStart: (appID: String, cancellation: CaptureStartCancellation)?
    /// Auto calls that began while another automatic start was in the way. The
    /// detector reports a call once, so they are remembered here.
    private var waiting: [MeetingDetector.App] = []
    private var automaticRecording: AutomaticRecording?

    /// The prompt on screen, if any. Never more than one. Not `@Published`:
    /// this object is an App-level `@StateObject`, and only the card's own view
    /// needs to redraw.
    private(set) var card: MeetingPromptCard?
    private var window: NSPanel?
    private var windowSubscriptions: Set<AnyCancellable> = []

    init(detector: MeetingDetector,
         settings: MeetingDetectionSettings,
         actions: any MeetingRecordingActions,
         headless: Bool = false,
         lockNotifications: NotificationCenter = DistributedNotificationCenter.default(),
         sleepNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         screenIsLocked: @escaping @Sendable () -> Bool = { CaptureStartCancellation.currentScreenIsLocked() }) {
        self.detector = detector
        self.settings = settings
        self.actions = actions
        self.headless = headless
        self.lockNotifications = lockNotifications
        self.sleepNotifications = sleepNotifications
        self.screenIsLocked = screenIsLocked
    }

    /// Safe to call again: a scene that mounts twice changes nothing.
    func start() {
        guard !running else { return }
        running = true
        screenLocked = screenIsLocked()
        // Delivered on the spot, not a run-loop turn later: a call that ended or
        // a mode that was turned off must win over a countdown that is running
        // out. The detector and the settings are main-actor objects too.
        detector.meetingStarted.sink { [weak self] in self?.handleMeetingStart(app: $0) }
            .store(in: &subscriptions)
        detector.meetingEnded.sink { [weak self] in self?.handleMeetingEnd(app: $0) }
            .store(in: &subscriptions)
        settings.changes.sink { [weak self] in self?.settingsChanged() }
            .store(in: &subscriptions)
        // This one fires before the new value is readable, hence the hop. It
        // covers the Record button, the menu bar, hotkeys, sleep, and Mila
        // stopping a recording it can't save.
        actions.meetingRecordingChanges.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.recordingChanged() }
            .store(in: &subscriptions)

        func observe(_ name: Notification.Name, in center: NotificationCenter,
                     _ handler: @escaping (MeetingPromptCoordinator) -> Void) {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in if let self { handler(self) } }
                .store(in: &subscriptions)
        }
        observe(Notification.Name("com.apple.screenIsLocked"), in: lockNotifications) {
            $0.screenLocked = true
            $0.cancelEverythingPending()
        }
        observe(Notification.Name("com.apple.screenIsUnlocked"), in: lockNotifications) {
            $0.screenLocked = false
        }
        observe(NSWorkspace.willSleepNotification, in: sleepNotifications) {
            $0.asleep = true
            $0.cancelEverythingPending()
        }
        observe(NSWorkspace.didWakeNotification, in: sleepNotifications) { $0.asleep = false }

        settingsChanged()
    }

    func stop() {
        running = false
        subscriptions.removeAll()
        cancelEverythingPending()
        meetings.removeAll()
        automaticRecording = nil
        if !headless { detector.stop() }
    }

    // MARK: - What happened

    private func handleMeetingStart(app: MeetingDetector.App) {
        let appID = app.bundleID
        if meetings[appID] == nil {
            meetings[appID] = Meeting()
            // Someone joined again. The recording that is still running belongs
            // to the call before, so this call's end only asks about it.
            if automaticRecording?.appID == appID { automaticRecording = nil }
        }
        markRecordingUsed()
        let mode = settings.mode(forBundleID: appID)
        // A call is on again: keep recording it.
        if mode != .off, let prompt = card?.prompt, prompt.kind == .stop, prompt.automatic { hidePanel() }
        guard let meeting = meetings[appID], !meeting.declined else { return }
        let automatic = mode == .auto && !meeting.recordingUsed
        if automatic, automaticStart != nil || card?.prompt.automatic == true {
            if card?.prompt.app != app, !waiting.contains(app) { waiting.append(app) }
            return
        }
        // A Record click that is still bringing capture up counts as
        // recording here: the user has already chosen (#293).
        guard actions.meetingRecordingURL == nil, !actions.isStartingRecording else { return }
        present(MeetingPrompt(app: app, kind: .start, automatic: automatic))
    }

    /// Give the next waiting call its countdown, once nothing is in its way.
    private func presentWaitingMeeting() {
        guard card == nil, automaticStart == nil, !waiting.isEmpty,
              actions.meetingRecordingURL == nil, !actions.isStartingRecording else { return }
        present(MeetingPrompt(app: waiting.removeFirst(), kind: .start, automatic: true))
    }

    /// The inverse of `handleMeetingStart`: a meeting we were tracking went
    /// inactive. If Mila is recording, however that recording was started,
    /// offer to stop it — or stop it, when Auto started it for this meeting.
    private func handleMeetingEnd(app: MeetingDetector.App) {
        let appID = app.bundleID
        let ended = meetings.removeValue(forKey: appID)
        waiting.removeAll { $0 == app }
        if let prompt = card?.prompt, prompt.kind == .start, prompt.app == app { hidePanel() }
        if automaticStart?.appID == appID { cancelAutomaticStart() }
        guard let url = actions.meetingRecordingURL else { return presentWaitingMeeting() }
        // Another call is still on, and this recording may be the only one of it.
        let inAnotherCall = meetings.keys.contains { settings.mode(forBundleID: $0) != .off }
        let ownsRecording = automaticRecording.map {
            $0.appID == appID && $0.meetingID == ended?.id && $0.url == url
        } ?? false
        present(MeetingPrompt(app: app, kind: .stop, automatic: ownsRecording && !inAnotherCall,
                              recordingURL: url))
    }

    /// A recording started or stopped, through any path. A prompt whose button
    /// would no longer do anything goes away.
    private func recordingChanged() {
        markRecordingUsed()
        let url = actions.meetingRecordingURL
        if automaticRecording?.url != url { automaticRecording = nil }
        guard let prompt = card?.prompt else { return }
        switch prompt.kind {
        case .start: if url != nil || actions.isStartingRecording { hidePanel() }
        case .stop: if url != prompt.recordingURL { hidePanel() }
        }
    }

    private func markRecordingUsed() {
        // An automatic start under way is only about its own call so far.
        guard actions.meetingRecordingURL != nil
                || (actions.isStartingRecording && automaticStart == nil) else { return }
        for appID in meetings.keys { meetings[appID]?.recordingUsed = true }
        waiting.removeAll()
    }

    /// Turning something off takes back what was about to happen by itself. It
    /// never stops a recording that is already running.
    private func settingsChanged() {
        func isAuto(_ appID: String) -> Bool { settings.enabled && settings.mode(forBundleID: appID) == .auto }
        if let prompt = card?.prompt,
           prompt.automatic ? !isAuto(prompt.app.bundleID) : !mayAct(for: prompt.app.bundleID) {
            hidePanel()
        }
        if let start = automaticStart, !isAuto(start.appID) { cancelAutomaticStart() }
        if let recording = automaticRecording, !isAuto(recording.appID) { automaticRecording = nil }
        waiting.removeAll { !isAuto($0.bundleID) }
        if settings.enabled {
            if !headless { detector.start() }
        } else {
            meetings.removeAll()
            if !headless { detector.stop() }
        }
        presentWaitingMeeting()
    }

    /// The lock state is also asked for directly, because the notification for
    /// it can arrive after the last tick of a countdown.
    private func mayAct(for appID: String) -> Bool {
        running && !asleep && !screenLocked && !screenIsLocked()
            && settings.enabled && settings.mode(forBundleID: appID) != .off
    }

    private func cancelEverythingPending() {
        waiting.removeAll()
        hidePanel()
        cancelAutomaticStart()
    }

    private func cancelAutomaticStart() {
        automaticStart?.cancellation.cancel()
    }

    // MARK: - What the prompt does

    /// Called by the countdown timer.
    func advanceCountdown(by interval: TimeInterval) {
        guard let card, card.advance(by: interval) else { return }
        if card.prompt.automatic {
            performPrompt(id: card.prompt.id)
        } else {
            // Nobody answered. That is not a "no": the prompt may come back if
            // the detector sees the same call start again.
            hidePanel()
            presentWaitingMeeting()
        }
    }

    /// "Start transcribing" or "Stop recording": clicked, or reached by an
    /// automatic countdown.
    ///
    /// The prompts pass their id because a card stays on screen while it fades
    /// out, and a click on it then must not act on the next prompt.
    func performPrompt(id: UUID) {
        guard let card, card.prompt.id == id else { return }
        let prompt = card.prompt
        hidePanel()
        guard mayAct(for: prompt.app.bundleID) else { return }
        switch prompt.kind {
        case .start:
            if card.recordNextTime { settings.setMode(.auto, forBundleID: prompt.app.bundleID) }
            startRecording(prompt, pickedLanguage: card.pickedLanguage)
        case .stop:
            guard let url = prompt.recordingURL else { return }
            Task { await actions.stopMeetingRecording(expectedURL: url) }
        }
    }

    /// "Not now", "Cancel", "Keep recording" or Escape.
    func declinePrompt(id: UUID) {
        guard let prompt = card?.prompt, prompt.id == id else { return }
        if prompt.kind == .start { meetings[prompt.app.bundleID]?.declined = true }
        hidePanel()
        presentWaitingMeeting()
    }

    /// "Don't show this for X".
    func silenceApp(id: UUID) {
        guard let prompt = card?.prompt, prompt.id == id else { return }
        hidePanel()
        settings.setMode(.off, forBundleID: prompt.app.bundleID)
    }

    private func startRecording(_ prompt: MeetingPrompt, pickedLanguage: RecordingLanguage?) {
        let appID = prompt.app.bundleID
        // The user was faster, through the Record button or the menu bar.
        guard actions.meetingRecordingURL == nil, !actions.isStartingRecording else { return }
        let failed = MeetingPrompt(app: prompt.app, kind: .start, automatic: false, startFailed: true,
                                   pickedLanguage: pickedLanguage)
        guard actions.canStartMeetingRecording else { return present(failed) }

        let cancellation = CaptureStartCancellation(screenIsLocked: screenIsLocked)
        guard prompt.automatic else {
            // The user asked for this one, so it is theirs to stop as well.
            Task { _ = await record(in: pickedLanguage, cancellation: cancellation) }
            return
        }
        guard let meetingID = meetings[appID]?.id else { return }
        meetings[appID]?.recordingUsed = true
        automaticStart = (appID, cancellation)
        Task {
            let url = await record(in: pickedLanguage, cancellation: cancellation)
            automaticStart = nil
            if !cancellation.isCancelled {
                if let url {
                    automaticRecording = AutomaticRecording(appID: appID, meetingID: meetingID, url: url)
                } else {
                    present(failed)
                }
            }
            presentWaitingMeeting()
        }
    }

    /// Start recording, in `language` if the user picked one. It is set before
    /// the start, because the live transcription reads it as soon as capture is
    /// up, and put back when nothing was recorded.
    private func record(in language: RecordingLanguage?, cancellation: CaptureStartCancellation) async -> URL? {
        let settings = actions.languageSettings
        let previous = settings.current
        if let language { settings.current = language }
        let url = await actions.startMeetingRecording(cancellation: cancellation)
        if url == nil, let language, settings.current == language { settings.current = previous }
        return url
    }

    // MARK: - The panel

    /// Show `prompt`, unless one is already up. Only an automatic prompt
    /// replaces another, and only one that just asks: the user counts on it.
    private func present(_ prompt: MeetingPrompt) {
        guard mayAct(for: prompt.app.bundleID) else { return }
        if let shown = card?.prompt {
            guard prompt.automatic, !shown.automatic else { return }
            hidePanel()
        }
        let card = MeetingPromptCard(prompt: prompt,
                                     mode: settings.mode(forBundleID: prompt.app.bundleID),
                                     canChangeMode: !settings.appModesAreManaged,
                                     languageSettings: actions.languageSettings)
        self.card = card
        if !headless { showPanel(for: card) }
    }

    private func showPanel(for card: MeetingPromptCard) {
        let id = card.prompt.id
        let view = MeetingPromptView(
            card: card,
            onPrimary: { [weak self] in self?.performPrompt(id: id) },
            onDismiss: { [weak self] in self?.declinePrompt(id: id) },
            onSilenceApp: { [weak self] in self?.silenceApp(id: id) }
        )
        let panel = MeetingPromptPanel(rootView: view)
        positionTopTrailing(panel)
        // The card grows when its menu opens. Keep its top edge in place.
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: panel)
            .sink { [weak self, weak panel] _ in if let panel { self?.positionTopTrailing(panel) } }
            .store(in: &windowSubscriptions)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.publisher(for: name, object: panel)
                .sink { [weak panel, weak card] _ in card?.hasKeyboardFocus = panel?.isKeyWindow == true }
                .store(in: &windowSubscriptions)
        }
        // 30 fps is smooth for the progress bar without being wasteful.
        var lastTick = ContinuousClock.now
        Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                let now = ContinuousClock.now
                self?.advanceCountdown(by: (now - lastTick) / .seconds(1))
                lastTick = now
            }
            .store(in: &windowSubscriptions)

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1
        }
        window = panel
        // VoiceOver doesn't notice a panel that opens in another app's space,
        // and the user has ten seconds.
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(view.titleText). \(view.subtitleText)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    private func hidePanel() {
        // Left open, it would set the language of a prompt that is gone.
        card?.openMenu?.cancelTracking()
        card = nil
        windowSubscriptions.removeAll()
        guard let panel = window else { return }
        window = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }

    private func positionTopTrailing(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 16,
                                           y: visible.maxY - 16))
    }
}

/// The floating window around the card.
final class MeetingPromptPanel: NSPanel {
    init(rootView: MeetingPromptView) {
        super.init(contentRect: NSRect(origin: .zero, size: NSSize(width: 360, height: 168)),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        // In the ⌃F6 window cycle, so the keyboard can reach it.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .participatesInCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovable = false
        // Clicking a button leaves the keyboard with the app the user is in.
        becomesKeyOnlyIfNeeded = true
        let hosting = NSHostingView(rootView: rootView)
        contentView = hosting
        setContentSize(hosting.fittingSize)
    }

    /// A borderless window can't take the keyboard unless it says so.
    override var canBecomeKey: Bool { true }
}

/// The sleek body of the prompt, with the progress bar across the top acting as
/// the countdown. The coordinator runs the countdown; `card` pauses it while the
/// user is on the card.
struct MeetingPromptView: View {
    @ObservedObject var card: MeetingPromptCard
    let onPrimary: () -> Void
    let onDismiss: () -> Void
    let onSilenceApp: () -> Void

    @State private var expanded = false

    private var app: MeetingDetector.App { card.prompt.app }
    private var kind: MeetingPrompt.Kind { card.prompt.kind }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Progress bar lives at the TOP of the card now: it reads
            // as "time is running out from here downward" — and crucially
            // it sits INSIDE the rounded corners (the whole VStack gets
            // clipped to the card shape below) so the bar never extends
            // past the card edge.
            progressBar
            content
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)
            if expanded {
                Divider().opacity(0.4)
                expandedActions
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        .background(cardBackground)
        // Clip everything (including the progress bar) to the card's
        // shape so the bar doesn't bleed past the corners.
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
        // Both buttons and the language menu fit on one line in the start prompt.
        .frame(width: card.offersLanguage ? 400 : 360)
        .onHover { card.hovering = $0 }
        // No identifier here: it would replace those of the controls inside.
    }

    /// Accessibility-identifier prefix, distinct per kind so UI tests can
    /// target the start prompt and the stop prompt independently.
    private var identifierPrefix: String {
        switch kind {
        case .start: return "meetingPrompt"
        case .stop:  return "meetingStopPrompt"
        }
    }

    var titleText: String {
        switch kind {
        case .start: return "\(app.displayName) meeting detected"
        case .stop:  return "\(app.displayName) meeting ended"
        }
    }

    var subtitleText: String {
        if card.prompt.automatic {
            let action = kind == .start ? "Starting" : "Stopping"
            let seconds = Int(card.remaining.rounded(.up))
            return "\(action) recording in \(seconds)…\(card.isPaused ? " (paused)" : "")"
        }
        if card.prompt.startFailed { return "Recording didn't start. You can try again." }
        switch kind {
        case .start: return "Want Mila to transcribe this call?"
        case .stop:  return "Stop recording now?"
        }
    }

    private var primaryButtonText: String {
        switch kind {
        case .start: return card.prompt.automatic ? "Start now" : "Start transcribing"
        case .stop:  return card.prompt.automatic ? "Stop now" : "Stop recording"
        }
    }

    private var dismissButtonText: String {
        switch kind {
        case .start: return card.prompt.automatic ? "Cancel" : "Not now"
        case .stop:  return "Keep recording"
        }
    }

    /// Brighter card fill — `regularMaterial` skews dark on macOS in
    /// dark mode and against bright backgrounds reads as "faded notice
    /// you can ignore." Layering a near-opaque window background tint
    /// on top of `thickMaterial` keeps the vibrant feel while making
    /// the card itself clearly foreground.
    private var cardBackground: some View {
        ZStack {
            Rectangle().fill(.thickMaterial)
            Rectangle().fill(Color(NSColor.windowBackgroundColor).opacity(0.55))
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 12) {
            // App icon — uses Mila's app icon to anchor brand identity.
            // The Mila wordmark + meeting-detection feature is what this
            // prompt represents; showing Zoom's icon could be mistaken
            // for a Zoom notification.
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 36)
                .cornerRadius(8)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(titleText)
                        .font(.callout.weight(.semibold))
                    Spacer()
                    // Its one item turns the app off, which a profile can forbid.
                    if card.canChangeMode {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                expanded.toggle()
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("More options")
                        .accessibilityLabel("More options")
                        .accessibilityIdentifier("\(identifierPrefix).chevron")
                    }
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if card.offersRecordNextTime {
                    Toggle("Record next time by default", isOn: $card.recordNextTime)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .help(recordNextTimeHelp)
                        .accessibilityIdentifier("\(identifierPrefix).recordNextTime")
                        .padding(.top, 2)
                }

                HStack(spacing: 8) {
                    Button(action: onPrimary) {
                        Text(primaryButtonText)
                            .font(.callout.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("\(identifierPrefix).primary")

                    Button(action: onDismiss) {
                        Text(dismissButtonText)
                            .font(.callout)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("\(identifierPrefix).dismiss")

                    if card.offersLanguage {
                        Spacer(minLength: 0)
                        languagePicker
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private var languagePicker: some View {
        Picker("Recording language", selection: $card.language) {
            ForEach(RecordingLanguage.allCases) { language in
                Text("\(language.flagEmoji) \(language.displayName)").tag(language)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .disabled(card.languageIsManaged)
        .help(card.languageIsManaged
              ? "Language of this recording — \(ManagedSettings.note.lowercased())"
              : "Language of this recording, and of the next ones until you change it")
        .accessibilityIdentifier("\(identifierPrefix).language")
    }

    /// What ticking the box means, before the user agrees to it.
    var recordNextTimeHelp: String {
        var text = "Mila will start recording your next \(app.displayName) meeting by itself, "
            + "after a \(Int(MeetingPromptCard.countdownSeconds))-second countdown you can cancel."
        if app.isBrowserHosted { text += " This includes other calls in your browser." }
        return text + " To change it back, go to Settings → Meetings."
    }

    private var expandedActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onSilenceApp) {
                HStack(spacing: 6) {
                    Image(systemName: "bell.slash")
                        .font(.caption)
                    Text("Don't show this for \(app.displayName)")
                        .font(.callout)
                }
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(identifierPrefix).silence")

            Text("You can re-enable this in Settings → Meetings.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                Rectangle()
                    .fill(card.isPaused ? Color.secondary : Color.accentColor)
                    .frame(width: geo.size.width * CGFloat(progressFraction))
                    .animation(.linear(duration: 1.0 / 30.0), value: progressFraction)
            }
        }
        .frame(height: 3)
        // Don't clip the bar to a separate rounded rect — the parent
        // already clips the whole card to its corner radius, which is
        // what keeps the bar from bleeding past the edges.
    }

    private var progressFraction: Double {
        card.remaining / MeetingPromptCard.countdownSeconds
    }
}
