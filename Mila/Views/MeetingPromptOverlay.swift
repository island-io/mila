import AppKit
import SwiftUI
import Combine

/// What the meeting prompt needs from the recorder. A protocol so its rules
/// can be tested without a microphone.
@MainActor
protocol MeetingRecordingActions: AnyObject {
    /// The file being recorded, or nil when nothing is.
    var meetingRecordingURL: URL? { get }
    /// That recording is over and only has to be saved.
    var isStoppingRecording: Bool { get }
    /// A recording is being set up, by anyone.
    var isStartingRecording: Bool { get }
    var canStartMeetingRecording: Bool { get }
    /// Fires when any of the above may have changed.
    var meetingRecordingChanges: AnyPublisher<Void, Never> { get }
    /// The language new recordings are made in, as set in the main window.
    var languageSettings: RecordingLanguageSettings { get }
    /// Returns the file being recorded, or nil when nothing was started.
    /// What `language` returns when the recording starts becomes the current one;
    /// nil leaves it. `automatic`, here and below: nobody clicked just now.
    func startMeetingRecording(language: () -> RecordingLanguage?, cancellation: CaptureStartCancellation,
                               automatic: Bool) async -> URL?
    func stopMeetingRecording(expectedURL: URL, automatic: Bool) async
}

extension QuickActionsController: MeetingRecordingActions {
    var meetingRecordingURL: URL? { isRecording ? session.fileURL : nil }
    var meetingRecordingChanges: AnyPublisher<Void, Never> {
        $activeJob.map { _ in () }
            .merge(with: transcription.$isPreparingModel.map { _ in () })
            .eraseToAnyPublisher()
    }
    func stopMeetingRecording(expectedURL: URL, automatic: Bool) async {
        guard meetingRecordingURL == expectedURL else { return }
        await stopRecording(automatic: automatic)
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
}

/// The prompt on screen: its countdown, and what the user is doing with it.
@MainActor
final class MeetingPromptCard: ObservableObject {
    /// How long the prompt stays up if the user doesn't interact.
    static let countdownSeconds: TimeInterval = 10
    /// How long the pointer, the keyboard or an open menu can hold a card when
    /// nothing happens on it, if an automatic start or stop waits for it. The
    /// user may have left.
    static let untouchedSeconds: TimeInterval = 30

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
    /// The language the user picked for this call, or nil for the current one.
    /// Counts only once the recording starts.
    @Published private(set) var pickedLanguage: RecordingLanguage?
    @Published var hovering = false { didSet { touched() } }
    @Published var hasKeyboardFocus = false { didSet { touched() } }
    /// The menu that is open while this prompt is up.
    @Published private(set) var openMenu: NSMenu? { didSet { touched() } }
    @Published private(set) var elapsed: TimeInterval = 0
    private var untouched: TimeInterval = 0

    private let languageSettings: RecordingLanguageSettings
    private var subscriptions: Set<AnyCancellable> = []

    init(prompt: MeetingPrompt, mode: MeetingDetectionSettings.AppMode, canChangeMode: Bool,
         languageSettings: RecordingLanguageSettings, pickedLanguage: RecordingLanguage? = nil) {
        self.prompt = prompt
        self.canChangeMode = canChangeMode
        self.offersRecordNextTime = prompt.kind == .start && !prompt.automatic
            && mode == .ask && canChangeMode
        self.languageSettings = languageSettings
        self.pickedLanguage = pickedLanguage
        guard offersLanguage else { return }
        // The last choice counts, wherever it was made.
        languageSettings.objectWillChange.sink { [weak self] in self?.pickedLanguage = nil }
            .store(in: &subscriptions)
        // The open menu is a window of its own, so the pointer leaves the card
        // to use it. AppKit doesn't say which control a menu belongs to, so any
        // menu of Mila's holds the prompt: that costs less than a prompt that
        // goes away while it is used.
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

    /// The language this call would be recorded in. Like the box, using it
    /// gives the full countdown again.
    var language: RecordingLanguage {
        get { pickedLanguage ?? languageSettings.current }
        set {
            guard !languageIsManaged else { return }
            pickedLanguage = newValue
            elapsed = 0
        }
    }

    static func menuTitle(of language: RecordingLanguage) -> String {
        "\(language.flagEmoji) \(language.displayName)"
    }
    /// Left open, it would set the language of a prompt that is gone. Any other
    /// menu of Mila's stays open.
    func closeLanguageMenu() {
        guard let openMenu, openMenu.items.map(\.title) == RecordingLanguage.allCases.map(Self.menuTitle) else { return }
        openMenu.cancelTracking()
    }

    /// The countdown waits while the user is on the card.
    var isPaused: Bool {
        let holdsUpAuto = prompt.automatic || prompt.startFailed
        return (hovering || hasKeyboardFocus || openMenu != nil)
            && !(holdsUpAuto && untouched >= Self.untouchedSeconds)
    }
    /// The pointer moved or a key was pressed.
    func touched() { untouched = 0 }
    var remaining: TimeInterval { max(0, Self.countdownSeconds - elapsed) }

    /// Move the countdown on. Returns true once the time is up.
    ///
    /// One step counts for at most a second. When Mila was too busy to draw,
    /// the user didn't see that time pass and couldn't have cancelled in it.
    func advance(by interval: TimeInterval) -> Bool {
        let step = min(max(0, interval), 1)
        untouched += step
        guard !isPaused else { return false }
        elapsed += step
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
///     only a recording it started itself, once no call on Auto is on any more.
///   * **Off** — nothing.
///
/// An automatic start can be cancelled until the microphone opens: by the user,
/// by turning Auto off, by the call ending and by the user leaving.
/// `pendingStart` holds the token that reaches the capture code for that.
///
/// The user is away when the screen is locked, the Mac sleeps or another user's
/// session is on screen. Nothing starts then, and a call that is still on is
/// asked about when they are back. Auto's recording stops without a prompt when
/// its call is over (`userLeft`).
@MainActor
final class MeetingPromptCoordinator: ObservableObject {
    /// A call in progress. It stays the same call while the detector loses and
    /// finds it again (a short microphone drop), until its end is confirmed.
    private struct Meeting {
        enum Offer {
            /// Its prompt is still to come, or is on screen.
            case due
            /// Mila was busy when it should have started: again once it isn't.
            case dueWhenMilaIsFree
            /// Asked about or recorded. Due again if the detector reports the
            /// same call once more.
            case made
            /// The user said no.
            case declined
        }

        let id = UUID()
        let app: MeetingDetector.App
        var offer = Offer.due
        /// Not even Auto may start this one by itself. A recording ran, or was
        /// tried, during the call and there was a reason it stopped; or the
        /// user was away; or it may be such a call coming back (`askUntil`).
        var mustAsk = false
        /// The language the user picked for this call. It may take more than one
        /// prompt until the call is recorded.
        var pick: Pick?
    }
    /// `until`: when a call that begins is no longer taken for the one the user
    /// picked this for. Counted from when the prompt closed: after a long call
    /// the next one is another meeting.
    private typealias Pick = (language: RecordingLanguage, until: ContinuousClock.Instant)
    /// A start that is under way, including one that is being taken back.
    private struct Start {
        let appID: String
        let automatic: Bool
        let cancellation: CaptureStartCancellation
        var pickedLanguage: RecordingLanguage?
    }
    /// A call that comes back this soon may be the same one: some apps let go of
    /// the microphone in the middle of a call.
    static let sameCallWindow: Duration = .seconds(300)

    private let detector: MeetingDetector
    private let settings: MeetingDetectionSettings
    private let actions: any MeetingRecordingActions
    /// Tests: no panel, no countdown timer, no polling of the real Mac.
    private let headless: Bool
    private let lockNotifications: NotificationCenter
    private let sleepNotifications: NotificationCenter
    private let screenIsLocked: @Sendable () -> Bool
    private let now: () -> ContinuousClock.Instant

    private var running = false
    private var away = false
    private var subscriptions: Set<AnyCancellable> = []
    /// In the order they began.
    private var meetings: [Meeting] = []
    /// Per app: its last call wasn't to be recorded by itself any more, so one
    /// that begins before this is asked about too.
    private var askUntil: [String: ContinuousClock.Instant] = [:]
    /// Per app: the language picked for its last call, in case that comes back.
    private var picksOfEndedCalls: [String: Pick] = [:]
    /// Apps that were in a call when detection was turned off. The call may
    /// still be on when it is turned on again.
    private var inCallWhenTurnedOff: Set<String> = []
    private var pendingStart: Start?
    /// The recorder is making a start's language the current one. That is no
    /// newer choice for the other calls.
    private var isUsingPick = false
    /// The recording Auto started and may stop. No longer set once the user
    /// chose to keep it.
    private var automaticRecording: (app: MeetingDetector.App, url: URL)?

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
         screenIsLocked: @escaping @Sendable () -> Bool = { CaptureStartCancellation.currentScreenIsLocked() },
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.detector = detector
        self.settings = settings
        self.actions = actions
        self.headless = headless
        self.lockNotifications = lockNotifications
        self.sleepNotifications = sleepNotifications
        self.screenIsLocked = screenIsLocked
        self.now = now
    }

    /// Safe to call again: a scene that mounts twice changes nothing.
    func start() {
        guard !running else { return }
        running = true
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
        // Chosen in the main window after it was picked in a prompt.
        actions.languageSettings.objectWillChange
            .sink { [weak self] in self?.forgetPickedLanguages() }
            .store(in: &subscriptions)

        func observe(_ name: Notification.Name, in center: NotificationCenter,
                     _ handler: @escaping (MeetingPromptCoordinator) -> Void) {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in if let self { handler(self) } }
                .store(in: &subscriptions)
        }
        observe(Notification.Name("com.apple.screenIsLocked"), in: lockNotifications) { $0.userLeft() }
        observe(Notification.Name("com.apple.screenIsUnlocked"), in: lockNotifications) { $0.userMayBeBack() }
        observe(NSWorkspace.willSleepNotification, in: sleepNotifications) { $0.userLeft() }
        observe(NSWorkspace.didWakeNotification, in: sleepNotifications) { $0.userMayBeBack() }
        observe(NSWorkspace.sessionDidResignActiveNotification, in: sleepNotifications) { $0.userLeft() }
        observe(NSWorkspace.sessionDidBecomeActiveNotification, in: sleepNotifications) { $0.userMayBeBack() }

        settingsChanged()
    }

    func stop() {
        running = false
        subscriptions.removeAll()
        hidePanel()
        cancelAutomaticStart()
        meetings.removeAll()
        automaticRecording = nil
        if !headless { detector.stop() }
    }

    // MARK: - What happened

    private func handleMeetingStart(app: MeetingDetector.App) {
        if let index = meetings.firstIndex(where: { $0.app == app }) {
            if meetings[index].offer == .made { meetings[index].offer = .due }
        } else {
            var meeting = Meeting(app: app)
            meeting.mustAsk = askUntil[app.bundleID].map { now() < $0 } == true || !userIsHere
                || detector.readsWindowTitles
            if let pick = picksOfEndedCalls[app.bundleID], now() < pick.until { meeting.pick = pick }
            meetings.append(meeting)
        }
        noteRecording()
        // A call for Auto is on again: keep recording.
        if meetings.contains(where: { $0.app == app && isForAuto($0) }),
           let prompt = card?.prompt, prompt.kind == .stop, prompt.automatic { hidePanel() }
        offerNextMeeting()
    }

    /// The inverse of `handleMeetingStart`: a meeting we were tracking went
    /// inactive. If Mila is recording, however that recording was started,
    /// offer to stop it — or stop it, when Auto started it and this was the
    /// last call on.
    private func handleMeetingEnd(app: MeetingDetector.App) {
        let recordingURL = actions.isStoppingRecording ? nil : actions.meetingRecordingURL
        if let prompt = card?.prompt, prompt.kind == .start, prompt.app == app { hidePanel() }
        if let index = meetings.firstIndex(where: { $0.app == app }) {
            let ended = meetings.remove(at: index)
            picksOfEndedCalls[app.bundleID] = ended.offer == .declined ? nil : ended.pick
            // A call that is recorded to its end is over, and the next one is new.
            if ended.offer == .declined || (ended.mustAsk && recordingURL == nil) {
                askUntil[app.bundleID] = now() + Self.sameCallWindow
            }
        }
        if pendingStart?.appID == app.bundleID { cancelAutomaticStart() }
        guard let url = recordingURL else { return offerNextMeeting() }
        guard userIsHere else { return stopIfTheCallIsOver() }
        // Another call for Auto is still on, and this recording may be the only
        // one of it.
        guard let recording = automaticRecording, recording.url == url, !meetings.contains(where: isForAuto),
              !detector.readsWindowTitles else {
            return present(MeetingPrompt(app: app, kind: .stop, automatic: false, recordingURL: url))
        }
        present(MeetingPrompt(app: recording.app, kind: .stop, automatic: true, recordingURL: url))
    }

    /// The one place that decides which call gets a prompt to start recording.
    /// Called whenever something that could be in the way has gone. The detector
    /// reports a call once, so a call is remembered as due until its turn.
    private func offerNextMeeting() {
        guard pendingStart == nil, !actions.isStartingRecording, actions.meetingRecordingURL == nil else { return }
        let due = meetings.filter {
            guard settings.mode(forBundleID: $0.app.bundleID) != .off, $0.app != card?.prompt.app else { return false }
            return $0.offer == .due || ($0.offer == .dueWhenMilaIsFree && actions.canStartMeetingRecording)
        }
        func startsItself(_ meeting: Meeting) -> Bool {
            !meeting.mustAsk && settings.mode(forBundleID: meeting.app.bundleID) == .auto
        }
        guard let next = due.first(where: startsItself) ?? due.first else { return }
        updateMeeting(next.app) { $0.offer = .due }
        present(MeetingPrompt(app: next.app, kind: .start, automatic: startsItself(next)))
    }

    /// A recording started or stopped, through any path. A prompt whose button
    /// would no longer do anything goes away.
    private func recordingChanged() {
        let url = actions.meetingRecordingURL
        if automaticRecording?.url != url { automaticRecording = nil }
        if let prompt = card?.prompt {
            switch prompt.kind {
            // A Record click that is still bringing capture up counts here: the
            // user has already chosen (#293).
            case .start: if url != nil || actions.isStartingRecording { hidePanel() }
            case .stop: if url != prompt.recordingURL { hidePanel() }
            }
        }
        noteRecording()
        offerNextMeeting()
    }

    /// A newer choice was made somewhere else.
    private func forgetPickedLanguages() {
        guard !isUsingPick else { return }
        for index in meetings.indices { meetings[index].pick = nil }
        picksOfEndedCalls.removeAll()
        pendingStart?.pickedLanguage = nil
    }

    /// The user wants Auto to record this call.
    private func isForAuto(_ meeting: Meeting) -> Bool {
        meeting.offer != .declined && settings.mode(forBundleID: meeting.app.bundleID) == .auto
    }

    /// Every call that is on now is in the recording. One that begins while a
    /// recording is being saved isn't in it. And Auto's recording doesn't settle
    /// a call it wasn't meant for: that one is asked about when it is over.
    /// While the user is away this waits (`userLeft`).
    private func noteRecording() {
        guard actions.meetingRecordingURL != nil, !actions.isStoppingRecording, userIsHere else { return }
        let automatic = automaticRecording != nil || pendingStart?.automatic == true
        if !automatic { picksOfEndedCalls.removeAll() }
        for index in meetings.indices {
            meetings[index].mustAsk = true
            if automatic ? isForAuto(meetings[index]) : meetings[index].offer != .declined {
                meetings[index].offer = .made
                meetings[index].pick = nil
            }
        }
    }

    /// Turning something off takes back what was about to happen by itself. It
    /// never stops a recording that is already running.
    private func settingsChanged() {
        func isAuto(_ appID: String) -> Bool { settings.enabled && settings.mode(forBundleID: appID) == .auto }
        if let recording = automaticRecording, !isAuto(recording.app.bundleID) { automaticRecording = nil }
        if let pendingStart, !isAuto(pendingStart.appID) { cancelAutomaticStart() }
        if settings.enabled {
            for appID in inCallWhenTurnedOff { askUntil[appID] = now() + Self.sameCallWindow }
            inCallWhenTurnedOff.removeAll()
        } else {
            inCallWhenTurnedOff.formUnion(meetings.map(\.app.bundleID))
            meetings.removeAll()
        }
        if let prompt = card?.prompt,
           prompt.automatic ? !isAuto(prompt.app.bundleID) : !mayAct(for: prompt.app.bundleID) {
            hidePanel()
            // From Auto to Ask: then ask. A start is asked about just below.
            if prompt.kind == .stop {
                present(MeetingPrompt(app: prompt.app, kind: .stop, automatic: false,
                                      recordingURL: prompt.recordingURL))
            }
        }
        if !headless {
            if settings.enabled { detector.start() } else { detector.stop() }
        }
        offerNextMeeting()
    }

    private func mayAct(for appID: String) -> Bool {
        running && settings.enabled && settings.mode(forBundleID: appID) != .off
    }

    // MARK: - While the user is away

    /// The lock state is also asked for directly, because the notification for
    /// it can arrive after the last tick of a countdown.
    private var userIsHere: Bool { !away && !screenIsLocked() }

    private func userLeft() {
        away = true
        for index in meetings.indices {
            meetings[index].mustAsk = true
            // Mila stops recording when the screen is locked or the Mac sleeps.
            // The user counts on Auto for the rest of the call, so ask then.
            if automaticRecording != nil, isForAuto(meetings[index]) { meetings[index].offer = .due }
        }
        hidePanel()
        cancelAutomaticStart()
        stopIfTheCallIsOver()
    }

    /// A Mac that wakes up can still be locked. `userIsHere` asks.
    private func userMayBeBack() {
        away = false
        noteRecording()
        offerNextMeeting()
    }

    /// Nobody would see a countdown or a question now, and the microphone would
    /// stay on after the call.
    private func stopIfTheCallIsOver() {
        guard let recording = automaticRecording, !meetings.contains(where: isForAuto) else { return }
        stopRecording(recording.url, automatic: true)
    }

    private func cancelAutomaticStart() {
        if let pendingStart, pendingStart.automatic { pendingStart.cancellation.cancel() }
    }

    // MARK: - What the prompt does

    /// Called by the countdown timer.
    func advanceCountdown(by interval: TimeInterval) {
        guard let card, card.advance(by: interval) else { return }
        if card.prompt.automatic {
            perform(card, clicked: false)
        } else {
            // Nobody answered. That is not a "no": the prompt may come back if
            // the detector sees the same call start again.
            if card.prompt.kind == .start { updateMeeting(card.prompt.app) { if $0.offer == .due { $0.offer = .made } } }
            hidePanel()
            offerNextMeeting()
        }
    }

    /// "Start transcribing" or "Stop recording" was clicked.
    ///
    /// The prompts pass their id because a card stays on screen while it fades
    /// out, and a click on it then must not act on the next prompt.
    func performPrompt(id: UUID) {
        guard let card, card.prompt.id == id else { return }
        perform(card, clicked: true)
    }

    private func perform(_ card: MeetingPromptCard, clicked: Bool) {
        let prompt = card.prompt
        hidePanel()
        guard mayAct(for: prompt.app.bundleID) else { return }
        switch prompt.kind {
        case .start:
            guard userIsHere else { return }
            startRecording(prompt, clicked: clicked)
            if card.recordNextTime { settings.setMode(.auto, forBundleID: prompt.app.bundleID) }
        case .stop:
            if let url = prompt.recordingURL { stopRecording(url, automatic: !clicked) }
        }
    }

    private func stopRecording(_ url: URL, automatic: Bool) {
        Task { await actions.stopMeetingRecording(expectedURL: url, automatic: automatic) }
    }

    /// "Not now", "Cancel", "Keep recording" or Escape.
    func declinePrompt(id: UUID) {
        guard let prompt = card?.prompt, prompt.id == id else { return }
        switch prompt.kind {
        case .start: updateMeeting(prompt.app) { $0.offer = .declined }
        case .stop:
            automaticRecording = nil
            noteRecording()
        }
        hidePanel()
        offerNextMeeting()
    }

    /// "Don't show this for X".
    func silenceApp(id: UUID) {
        guard let prompt = card?.prompt, prompt.id == id else { return }
        hidePanel()
        settings.setMode(.off, forBundleID: prompt.app.bundleID)
    }

    private func startRecording(_ prompt: MeetingPrompt, clicked: Bool) {
        // The user was faster, through the Record button or the menu bar.
        guard pendingStart == nil, actions.meetingRecordingURL == nil, !actions.isStartingRecording,
              let meeting = meetings.first(where: { $0.app == prompt.app }) else { return }
        let failed = MeetingPrompt(app: prompt.app, kind: .start, automatic: false, startFailed: true)
        guard actions.canStartMeetingRecording else {
            updateMeeting(prompt.app) { $0.offer = .dueWhenMilaIsFree }
            return present(failed)
        }
        updateMeeting(prompt.app) { $0.offer = .made; $0.mustAsk = true }
        let cancellation = CaptureStartCancellation(screenIsLocked: screenIsLocked)
        pendingStart = Start(appID: prompt.app.bundleID, automatic: prompt.automatic, cancellation: cancellation,
                             pickedLanguage: meeting.pick?.language)
        Task {
            let url = await actions.startMeetingRecording(language: { languageForStart() },
                                                          cancellation: cancellation, automatic: !clicked)
            pendingStart = nil
            // A recording the user asked for is theirs to stop as well, and
            // when it fails Mila says why in its window.
            if prompt.automatic {
                if let url {
                    automaticRecording = (prompt.app, url)
                } else if cancellation.isCancelled {
                    // Taken back, not refused by the user: ask, if there is
                    // still something to ask about.
                    if let index = meetings.firstIndex(where: { $0.id == meeting.id }) { meetings[index].offer = .due }
                } else {
                    present(failed)
                }
            }
            offerNextMeeting()
        }
    }

    /// Asked when capture is up. The recorder makes it current right away, in
    /// the same main-queue turn.
    private func languageForStart() -> RecordingLanguage? {
        isUsingPick = true
        DispatchQueue.main.async { [weak self] in self?.isUsingPick = false }
        return pendingStart?.pickedLanguage
    }

    private func updateMeeting(_ app: MeetingDetector.App, _ change: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.app == app }) else { return }
        change(&meetings[index])
    }

    // MARK: - The panel

    /// Show `prompt`, unless one is already up. Only an automatic prompt
    /// replaces another, and only one that just asks: the user counts on it.
    /// That a start failed is said first.
    private func present(_ prompt: MeetingPrompt) {
        guard userIsHere, mayAct(for: prompt.app.bundleID) else { return }
        if let shown = card?.prompt {
            guard prompt.automatic, !shown.automatic, !shown.startFailed else { return }
            hidePanel()
        }
        let card = MeetingPromptCard(prompt: prompt,
                                     mode: settings.mode(forBundleID: prompt.app.bundleID),
                                     canChangeMode: !settings.appModesAreManaged,
                                     languageSettings: actions.languageSettings,
                                     pickedLanguage: meetings.first { $0.app == prompt.app }?.pick?.language)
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
        if let card, card.prompt.kind == .start {
            let pick = card.pickedLanguage.map { ($0, now() + Self.sameCallWindow) }
            updateMeeting(card.prompt.app) { $0.pick = pick }
            card.closeLanguageMenu()
        }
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
    private let card: MeetingPromptCard

    init(rootView: MeetingPromptView) {
        card = rootView.card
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
        // The countdown goes on while a file panel of Mila's is open, so its
        // Cancel button has to work then too.
        worksWhenModal = true
        let hosting = NSHostingView(rootView: rootView)
        contentView = hosting
        setContentSize(hosting.fittingSize)
    }

    /// A borderless window can't take the keyboard unless it says so.
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown { card.touched() }
        super.sendEvent(event)
    }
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
        .onContinuousHover { _ in card.touched() }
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
                Text(MeetingPromptCard.menuTitle(of: language)).tag(language)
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
        if let more = app.alsoCovers { text += " This includes \(more)." }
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
