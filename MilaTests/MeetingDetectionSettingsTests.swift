import XCTest
import Combine
@testable import Mila

@MainActor
final class MeetingDetectionSettingsTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let suite = "MeetingDetectionSettingsTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    func test_enabled_defaults_on_for_first_launch() {
        let s = MeetingDetectionSettings(defaults: freshDefaults())
        XCTAssertTrue(s.enabled, "Detection should default ON so users discover it")
    }

    /// What an existing user has on disk before this version: maybe an app they
    /// silenced, and nothing about Auto.
    func test_an_update_changes_nothing() {
        let defaults = freshDefaults()
        defaults.set("us.zoom.xos", forKey: "meetingDetection.disabledBundleIDs")
        let s = MeetingDetectionSettings(defaults: defaults)
        XCTAssertEqual(s.mode(forBundleID: "us.zoom.xos"), .off)
        XCTAssertEqual(s.mode(forBundleID: "meet.google.com"), .ask)

        defaults.set(false, forKey: "meetingDetection.enabled")
        XCTAssertFalse(MeetingDetectionSettings(defaults: defaults).enabled)
    }

    func test_each_mode_replaces_the_last_and_survives_a_relaunch() {
        let defaults = freshDefaults()
        let s = MeetingDetectionSettings(defaults: defaults)
        s.setMode(.auto, forBundleID: "meet.google.com")
        for mode in [MeetingDetectionSettings.AppMode.auto, .off, .auto, .ask, .off, .ask] {
            s.setMode(mode, forBundleID: "us.zoom.xos")
            let reloaded = MeetingDetectionSettings(defaults: defaults)
            XCTAssertEqual(s.mode(forBundleID: "us.zoom.xos"), mode)
            XCTAssertEqual(reloaded.mode(forBundleID: "us.zoom.xos"), mode)
            XCTAssertEqual(reloaded.mode(forBundleID: "meet.google.com"), .auto, "the other app keeps its own")
        }
    }

    func test_an_empty_app_id_is_ignored() {
        let s = MeetingDetectionSettings(defaults: freshDefaults())
        s.setMode(.off, forBundleID: "")
        XCTAssertEqual(s.mode(forBundleID: ""), .ask)
    }

    /// The prompt relies on this to stop a countdown before it can act.
    func test_a_change_is_announced_at_once_with_the_new_value_readable() {
        let s = MeetingDetectionSettings(defaults: freshDefaults())
        var seen: [String] = []
        let observation = s.changes.sink { seen.append("\(s.enabled) \(s.mode(forBundleID: "us.zoom.xos"))") }
        defer { observation.cancel() }
        s.setMode(.auto, forBundleID: "us.zoom.xos")
        s.setMode(.off, forBundleID: "us.zoom.xos")
        s.enabled = false
        XCTAssertEqual(seen, ["true auto", "true off", "false off"])
    }

    // MARK: - Detection off altogether

    private let apps = ["us.zoom.xos", "meet.google.com", "com.microsoft.teams2"]

    /// Settings has no separate on/off switch: with detection off, every app
    /// shows Off.
    func test_with_detection_off_every_app_is_off() {
        let s = MeetingDetectionSettings(defaults: freshDefaults())
        s.setMode(.auto, forBundleID: apps[0])
        XCTAssertEqual(apps.map(s.effectiveMode), [.auto, .ask, .ask])
        s.enabled = false
        XCTAssertEqual(apps.map(s.effectiveMode), [.off, .off, .off])
    }

    func test_choosing_a_mode_turns_detection_on_for_that_app_only() {
        let defaults = freshDefaults()
        let s = MeetingDetectionSettings(defaults: defaults)
        s.enabled = false
        s.chooseMode(.off, forBundleID: apps[0], among: apps)
        XCTAssertFalse(s.enabled, "Off is what it already was")

        s.chooseMode(.ask, forBundleID: apps[1], among: apps)
        for s in [s, MeetingDetectionSettings(defaults: defaults)] {
            XCTAssertTrue(s.enabled)
            XCTAssertEqual(apps.map(s.effectiveMode), [.off, .ask, .off])
        }
        s.chooseMode(.auto, forBundleID: apps[2], among: apps)
        XCTAssertEqual(apps.map(s.effectiveMode), [.off, .ask, .auto], "the others keep theirs")
    }

    func test_a_profile_that_turns_detection_off_cannot_be_overruled() {
        for managed in [ManagedSettings(meetingDetectionEnabled: false), .init(meetingAppModesLocked: true)] {
            let defaults = freshDefaults()
            defaults.set(false, forKey: "meetingDetection.enabled")
            let s = MeetingDetectionSettings(defaults: defaults, managed: managed)
            s.chooseMode(.auto, forBundleID: apps[0], among: apps)
            XCTAssertFalse(s.enabled)
            XCTAssertEqual(apps.map(s.effectiveMode), [.off, .off, .off])
        }
    }

    // MARK: - A configuration profile

    /// Forcing Mila's own key is no choice the user made, so it can't turn on
    /// recording. The apps it turns off stay off.
    func test_a_profile_cannot_put_an_app_on_auto() {
        let defaults = freshDefaults()
        defaults.set("us.zoom.xos", forKey: "meetingDetection.autoStartBundleIDs")
        defaults.set("com.microsoft.teams2", forKey: "meetingDetection.disabledBundleIDs")
        let s = MeetingDetectionSettings(defaults: defaults, managed: .init(meetingAppModesLocked: true))
        XCTAssertEqual(s.mode(forBundleID: "us.zoom.xos"), .ask)
        XCTAssertEqual(s.mode(forBundleID: "com.microsoft.teams2"), .off)
    }

    func test_locked_modes_refuse_every_change() {
        let defaults = freshDefaults()
        let s = MeetingDetectionSettings(defaults: defaults, managed: .init(meetingAppModesLocked: true))
        var announced = false
        let observation = s.changes.sink { announced = true }
        defer { observation.cancel() }
        s.setMode(.auto, forBundleID: "us.zoom.xos")
        s.setMode(.off, forBundleID: "us.zoom.xos")
        XCTAssertTrue(s.appModesAreManaged)
        XCTAssertEqual(s.mode(forBundleID: "us.zoom.xos"), .ask)
        XCTAssertFalse(announced)
        XCTAssertNil(defaults.string(forKey: "meetingDetection.disabledBundleIDs"))
    }

    func test_only_the_two_mode_keys_lock_the_modes() {
        struct Profile: ManagedPreferencesSource {
            let forced: [String: Any]
            func forcedValue(forKey key: String) -> Any? { forced[key] }
        }
        for key in ["meetingDetection.autoStartBundleIDs", "meetingDetection.disabledBundleIDs"] {
            XCTAssertTrue(ManagedSettings.parse(Profile(forced: [key: "us.zoom.xos"])).0.meetingAppModesLocked, key)
        }
        let detectionOnly = ManagedSettings.parse(Profile(forced: ["meetingDetection": ["enabled": true]])).0
        XCTAssertEqual(detectionOnly.meetingDetectionEnabled, true)
        XCTAssertFalse(detectionOnly.meetingAppModesLocked)
    }
}
