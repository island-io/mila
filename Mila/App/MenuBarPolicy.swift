import Foundation

/// Pure menu-bar state and policy. Kept free of SwiftUI/AppKit so the whole
/// state machine — including every capture source and the idle/blocked
/// combinations — can be unit-tested without a running app or a status item.
///
/// The menu is a leaf observer of this state. It deliberately never reads
/// `TranscriptionService.progress`, `RecordingSession.meters` or the elapsed
/// clock: those publish at audio/timer cadence and must not gain a new
/// App-level subscriber (`AppSceneChurnTests`, #280). Processing is derived
/// from the service's deduplicated job IDs/state only.
enum MenuBarStatus: String, CaseIterable, Equatable {
    case stopping
    case starting
    case paused
    case recording
    case preparing
    case processing
    case importing
    case chooseSource
    case ready

    /// The full menu-bar/status-menu sentence. Always names Mila and the
    /// state, so the status item remains meaningful with VoiceOver and in a
    /// crowded menu bar.
    var accessibilityLabel: String { "Mila — \(title)" }

    var title: String {
        switch self {
        case .stopping: return "Stopping Recording"
        case .starting: return "Starting Recording"
        case .paused: return "Recording Paused"
        case .recording: return "Recording"
        case .preparing: return "Preparing Model"
        case .processing: return "Processing"
        case .importing: return "Busy Importing"
        case .chooseSource: return "Choose Audio Source"
        case .ready: return "Ready"
        }
    }

    enum Icon: Hashable {
        /// The microphone of the app icon, drawn for the menu bar's size.
        case mila
        case symbol(String)
    }

    /// One distinct shape per state. Shape, not colour, carries the
    /// state so the icon is still readable without colour perception.
    var icon: Icon {
        switch self {
        case .stopping: return .symbol("stop.circle")
        case .starting: return .symbol("mic")
        case .paused: return .symbol("pause.circle")
        case .recording: return .symbol("record.circle")
        case .preparing: return .symbol("hourglass")
        case .processing: return .symbol("gearshape")
        case .importing: return .symbol("arrow.down.doc")
        case .chooseSource: return .symbol("mic.slash")
        case .ready: return .mila
        }
    }

    /// True for the two states in which the user's capture is live (running
    /// or paused) and Stop must stay available.
    var isCapturing: Bool {
        self == .recording || self == .paused
    }
}

/// Everything the policy needs, expressed in existing controller/session
/// types so tests can drive the exact `.recordingApp` / `.recordingMic`
/// sources that are hard to bring up on CI.
struct MenuBarStatusInput {
    var activeJob: QuickActionsController.ActiveJob = .none
    var sessionState: RecordingSession.State = .idle
    var isStoppingRecording = false
    var isModelPreparationBlockingStart = false
    /// A share import or a file import is in progress. Shown in the status
    /// only, not a Start gate: Home's Record button has no share-import gate
    /// either, and a file import already holds Start through its
    /// `.importingFile` job.
    var isImporting = false
    /// Transcription/diarization job state — never `progress`.
    var isTranscriptionBusy = false
    var microphoneEnabled = true
    var appAudioEnabled = true
}

/// UI in the main window that waits for the user, split by what raised it,
/// because that decides whether revealing a hidden window may take focus
/// (`MenuBarPolicy.reveal(from:to:userIsActing:)`).
struct MenuBarBlockingState: Equatable {
    /// A prompt that follows something the user did: a permission alert
    /// after a Start, the rename sheet after a Stop, an import they opened.
    var userPrompt = false
    /// An alert Mila raised on its own: `TranscriptionService.lastError`,
    /// which a failed remote-server check or the live transcriber sets in
    /// the middle of a recording, while the user is in another app (a call).
    /// Also the rename sheet after a meeting's automatic stop.
    var backgroundAlert = false

    var isBlocking: Bool { userPrompt || backgroundAlert }
}

/// How `MenuBarWindowController.revealIfHidden(_:)` brings a hidden main
/// window back.
enum MenuBarRevealMode: Equatable {
    /// Key, front and Mila active, as Open Mila does. For a prompt the
    /// user's own action raised: they are already dealing with Mila.
    case activating
    /// In front of other apps' windows, without activating Mila or making
    /// the window key. For an alert Mila raised on its own: visible, while
    /// keystrokes keep going to the app the user is in.
    case withoutFocus
}

enum MenuBarPolicy {
    /// The reveal a change in blocking UI calls for, if any. Each kind
    /// fires on its own false→true edge, so a prompt that follows the
    /// user's action still reveals with focus while an earlier background
    /// alert is up. A background alert that comes up while one of the
    /// menu's own actions is in flight (`userIsActing`) is the result of
    /// that click, a refused Start typically, and takes focus like a prompt.
    static func reveal(from old: MenuBarBlockingState,
                       to new: MenuBarBlockingState,
                       userIsActing: Bool) -> MenuBarRevealMode? {
        if new.userPrompt && !old.userPrompt { return .activating }
        if new.backgroundAlert && !old.backgroundAlert {
            return userIsActing ? .activating : .withoutFocus
        }
        return nil
    }

    /// Priority: a stop or start in flight, then active capture (paused or
    /// running), then model preparation, imports and background
    /// transcription work, then the idle states. Active capture deliberately
    /// outranks preparation/processing: the user's recording is the thing
    /// they must still be able to stop from the menu. Importing outranks
    /// processing because a file import transcribes as it goes, and its
    /// `.importingFile` job is what holds Start: the title has to name that.
    static func status(for input: MenuBarStatusInput) -> MenuBarStatus {
        if input.isStoppingRecording || input.sessionState == .stopping {
            return .stopping
        }
        if case .starting = input.activeJob {
            return .starting
        }
        if isCaptureJob(input.activeJob) {
            return input.sessionState == .paused ? .paused : .recording
        }
        if input.isModelPreparationBlockingStart {
            return .preparing
        }
        if input.isImporting {
            return .importing
        }
        if input.isTranscriptionBusy {
            return .processing
        }
        if !input.microphoneEnabled && !input.appAudioEnabled {
            return .chooseSource
        }
        return .ready
    }

    /// Start is available only for an idle controller with a usable source.
    /// The controller's own start paths keep their guards; this mirrors the
    /// existing visible Home-button gates instead of adding new state to the
    /// capture internals.
    static func canStart(_ input: MenuBarStatusInput) -> Bool {
        guard input.activeJob == .none else { return false }
        // The same two stop signals `status` and `canStop` read, so Start is
        // never offered under a "Stopping Recording" title.
        guard !input.isStoppingRecording, input.sessionState != .stopping else { return false }
        guard !input.isModelPreparationBlockingStart else { return false }
        return input.microphoneEnabled || input.appAudioEnabled
    }

    /// Stop is offered for every active capture source and for paused
    /// capture; it routes straight to `QuickActionsController.stopRecording`.
    static func canStop(_ input: MenuBarStatusInput) -> Bool {
        guard !input.isStoppingRecording, input.sessionState != .stopping else { return false }
        return isCaptureJob(input.activeJob)
    }

    /// True once a stop has handed the job back: no capture job and no stop
    /// in progress. `QuickActionsController.stopRecording` gets here before
    /// its live-pipeline drain, which can take many more seconds, and a new
    /// recording may start from this point on (issue #356).
    static func stopHasHandedBack(_ input: MenuBarStatusInput) -> Bool {
        !isCaptureJob(input.activeJob)
            && !input.isStoppingRecording
            && input.sessionState != .stopping
    }

    static func isCaptureJob(_ job: QuickActionsController.ActiveJob) -> Bool {
        switch job {
        case .recordingMic, .recording, .recordingApp:
            return true
        case .none, .starting, .importingFile:
            return false
        }
    }

    static let chooseSourceCaption = "Turn on Microphone or App audio in Open Mila to start."

    /// Caption describing exactly what Start will capture, or why it can't.
    /// Deliberately absent while capture is live or changing, so the menu
    /// never claims a source that is not the one currently being captured.
    /// It follows `canStart`, not the status: "Start records …" only when
    /// Start is enabled, and nothing when something else holds it (model
    /// preparation, a file import), because the status already names that.
    /// A missing source is always explained, since it would still hold
    /// Start once the rest clears.
    static func sourceCaption(for input: MenuBarStatusInput) -> String? {
        switch status(for: input) {
        case .stopping, .starting, .paused, .recording:
            return nil
        case .preparing, .importing, .processing, .chooseSource, .ready:
            break
        }
        guard input.microphoneEnabled || input.appAudioEnabled else { return chooseSourceCaption }
        guard canStart(input) else { return nil }
        switch (input.microphoneEnabled, input.appAudioEnabled) {
        case (true, true): return "Start records the microphone and app audio."
        case (true, false): return "Start records the microphone."
        default: return "Start records app audio."
        }
    }
}

/// State-aware copy for the once-only first-close explanation. The idle copy
/// must never imply a recording is running.
struct MenuBarFirstCloseNotice: Equatable {
    static let title = "Mila keeps running"

    let title: String
    let message: String

    static func forStatus(_ status: MenuBarStatus) -> MenuBarFirstCloseNotice {
        let idle = "You can reopen Mila, start a recording, or quit from the Mila icon in the menu bar."
        let message: String
        switch status {
        case .recording:
            message = idle + " Your recording will continue while this window is closed."
        case .paused:
            message = idle + " Your recording will stay paused."
        case .starting, .stopping, .preparing, .processing, .importing:
            message = idle + " Work in progress will continue."
        case .chooseSource, .ready:
            message = idle
        }
        return MenuBarFirstCloseNotice(title: Self.title, message: message)
    }
}

/// The two Home source preferences Start reads. Defaults match HomeView's
/// `@AppStorage` defaults (both ON); a persisted user choice always wins.
enum MenuBarSourceSettings {
    static let microphoneKey = "home.record.microphone"
    static let appAudioKey = "home.record.withSystemAudio"

    static func read(from defaults: UserDefaults) -> (microphone: Bool, appAudio: Bool) {
        (readBool(microphoneKey, defaults: defaults),
         readBool(appAudioKey, defaults: defaults))
    }

    private static func readBool(_ key: String, defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: key) != nil else { return true }
        return defaults.bool(forKey: key)
    }
}

/// The persisted first-close acknowledgement, on injectable defaults so a UI
/// test can use a test-owned suite instead of the user's real preferences.
struct MenuBarFirstCloseStore {
    static let explainedKey = "menuBar.didExplainBackgroundRunning"

    let defaults: UserDefaults

    var hasExplained: Bool { defaults.bool(forKey: Self.explainedKey) }

    /// Set only after the user acknowledges the explanation with Continue.
    func markExplained() {
        defaults.set(true, forKey: Self.explainedKey)
    }
}

enum MenuBarDefaults {
    static let uiTestSuitePrefix = "Mila.MenuBarUITests."
    static let uiTestSuiteArgument = "--ui-test-menu-bar-suite="

    static func uiTestSuiteName(for id: UUID) -> String {
        uiTestSuitePrefix + id.uuidString
    }

    /// `--ui-test-menu-bar-suite=<UUID>` returns a TEST-OWNED defaults suite.
    /// The fixed prefix keeps it inside the test namespace and UUID
    /// validation stops an arbitrary string being used as a suite name.
    /// Anything malformed, or the flag absent, keeps production behaviour.
    static func resolve(arguments: [String] = CommandLine.arguments) -> UserDefaults {
        guard let argument = arguments.first(where: { $0.hasPrefix(uiTestSuiteArgument) }) else {
            return .standard
        }
        let raw = String(argument.dropFirst(uiTestSuiteArgument.count))
        guard let id = UUID(uuidString: raw) else { return .standard }
        return UserDefaults(suiteName: uiTestSuiteName(for: id)) ?? .standard
    }
}
