import Foundation
import Combine

/// What Mila does when it notices a call: on or off as a whole, and per app
/// Ask, Auto or Off.
///
///   * `enabled` — global on/off. ON by default; the toggle lives in
///     Settings → Recording.
///   * `mode(forBundleID:)` — per app. Every app starts on **Ask**: Mila asks
///     before it records. **Auto** records after a countdown and is only ever
///     the user's own choice, made in Settings or with "Record next time by
///     default" in the prompt. **Off** ignores the app.
///
/// The modes are stored as two comma-separated lists of app IDs. The Off list
/// is the one older versions wrote for "Don't show this for X", so an app
/// silenced there stays off after an update, and every other app stays on Ask.
///
/// There used to be a 60-minute per-app *snooze* on dismiss — a workaround
/// for the old window-title detector that couldn't tell one meeting from
/// the next. `MeetingDetector` now re-arms reliably when a meeting ends
/// (mic capture stops), so "Not now" simply declines the current meeting
/// and the next one prompts again; no app-wide snooze is needed.
@MainActor
final class MeetingDetectionSettings: ObservableObject {
    enum AppMode: String, CaseIterable {
        case ask, auto, off

        var displayName: String {
            switch self {
            case .ask: return "Ask"
            case .auto: return "Auto"
            case .off: return "Off"
            }
        }
    }

    @Published private var storedEnabled: Bool
    @Published private var offBundleIDs: Set<String>
    @Published private var autoBundleIDs: Set<String>

    /// Fires after a change, on the caller's stack, with the new values already
    /// readable. `objectWillChange` fires before them, and a countdown has to
    /// stop the moment the user turns Auto off, not one run-loop turn later.
    let changes = PassthroughSubject<Void, Never>()

    /// The administrator-forced fields, if any. Empty (`ManagedSettings.empty`)
    /// unless `MilaApp` passes the system's managed preferences.
    private let managed: ManagedSettings
    private let defaults: UserDefaults

    /// The keys the per-app modes are stored under. `ManagedSettings` looks for
    /// them, because a profile that forces one overrides what the user picks.
    nonisolated static let appModeKeys = [Keys.offBundleIDs, Keys.autoBundleIDs]

    init(defaults: UserDefaults = .standard, managed: ManagedSettings = .empty) {
        self.defaults = defaults
        self.managed = managed
        // ON by default — first launch should surface the feature so
        // users discover it. The toggle in Settings flips it.
        if defaults.object(forKey: Keys.enabled) == nil {
            defaults.set(true, forKey: Keys.enabled)
        }
        self.storedEnabled = managed.meetingDetectionEnabled ?? defaults.bool(forKey: Keys.enabled)
        self.offBundleIDs = Self.list(Keys.offBundleIDs, in: defaults)
        // With the modes locked this list may be the profile's, and the user
        // couldn't turn an app off again. Neither is the user choosing to be
        // recorded, so nothing is on Auto.
        self.autoBundleIDs = managed.meetingAppModesLocked ? [] : Self.list(Keys.autoBundleIDs, in: defaults)
    }

    /// When a configuration profile locks it (`ManagedSettings`), every write
    /// is refused before anything is stored, published or persisted.
    var enabled: Bool {
        get { storedEnabled }
        set {
            guard !isManaged(.meetingDetectionEnabled) else { return }
            storedEnabled = newValue
            defaults.set(newValue, forKey: Keys.enabled)
            changes.send()
        }
    }

    /// Whether a configuration profile locks `field` (see `ManagedSettings`).
    func isManaged(_ field: ManagedField) -> Bool { managed.isManaged(field) }

    /// Whether a configuration profile stops `setMode` from having an effect.
    var appModesAreManaged: Bool { managed.meetingAppModesLocked }

    func mode(forBundleID bundleID: String) -> AppMode {
        if offBundleIDs.contains(bundleID) { return .off }
        if autoBundleIDs.contains(bundleID) { return .auto }
        return .ask
    }

    func setMode(_ mode: AppMode, forBundleID bundleID: String) {
        guard !appModesAreManaged, !bundleID.isEmpty else { return }
        offBundleIDs = mode == .off ? offBundleIDs.union([bundleID]) : offBundleIDs.subtracting([bundleID])
        autoBundleIDs = mode == .auto ? autoBundleIDs.union([bundleID]) : autoBundleIDs.subtracting([bundleID])
        defaults.set(offBundleIDs.sorted().joined(separator: ","), forKey: Keys.offBundleIDs)
        defaults.set(autoBundleIDs.sorted().joined(separator: ","), forKey: Keys.autoBundleIDs)
        changes.send()
    }

    /// What Mila does when a call starts in this app, with the overall switch
    /// counted in. Settings shows one choice per app and no overall switch.
    func effectiveMode(forBundleID bundleID: String) -> AppMode {
        enabled ? mode(forBundleID: bundleID) : .off
    }

    /// The choice made in Settings. Choosing anything but Off while detection
    /// is off turns it on for this app only, so the others keep showing Off.
    func chooseMode(_ mode: AppMode, forBundleID bundleID: String, among bundleIDs: [String]) {
        if !enabled {
            guard mode != .off, !isManaged(.meetingDetectionEnabled), !appModesAreManaged else { return }
            for other in bundleIDs where other != bundleID { setMode(.off, forBundleID: other) }
            enabled = true
        }
        setMode(mode, forBundleID: bundleID)
    }

    private static func list(_ key: String, in defaults: UserDefaults) -> Set<String> {
        Set((defaults.string(forKey: key) ?? "").split(separator: ",").map(String.init))
    }

    private enum Keys {
        static let enabled = "meetingDetection.enabled"
        static let offBundleIDs = "meetingDetection.disabledBundleIDs"
        static let autoBundleIDs = "meetingDetection.autoStartBundleIDs"
    }
}
