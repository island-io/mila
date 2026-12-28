import XCTest
import Combine
@testable import Mila

/// The detector's debounced active→inactive transition, which emits
/// `meetingEnded` so a momentary mic drop doesn't read as the end of a call.
/// What Mila does with it — the stop prompt — is in `MeetingAutoRecordingTests`.
@MainActor
final class MeetingStopPromptTests: XCTestCase {

    // MARK: - Detector transition (debounce)

    /// A single inactive poll must NOT fire `meetingEnded` — that's the
    /// brief mic-drop case (mute/unmute, device switch) we deliberately
    /// ride out. `endConfirmationPolls: 2` means two consecutive inactive
    /// polls are required.
    func test_brief_drop_does_not_fire_meeting_ended() {
        let detector = MeetingDetector(endConfirmationPolls: 2)
        var ended: [MeetingDetector.App] = []
        let cancellable = detector.meetingEnded.sink { ended.append($0) }
        defer { cancellable.cancel() }

        let zoom = MeetingDetector.supportedApps[0]
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])  // active
        detector.simulatePollForTesting(activeBundleIDs: [])               // 1 inactive
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])  // recovered

        XCTAssertTrue(ended.isEmpty,
                      "A single inactive poll before recovery must not fire meetingEnded")
    }

    /// Sustained inactivity (>= `endConfirmationPolls`) fires exactly once.
    func test_sustained_inactivity_fires_meeting_ended_once() {
        let detector = MeetingDetector(endConfirmationPolls: 2)
        var ended: [MeetingDetector.App] = []
        let cancellable = detector.meetingEnded.sink { ended.append($0) }
        defer { cancellable.cancel() }

        let zoom = MeetingDetector.supportedApps[0]
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])  // active
        detector.simulatePollForTesting(activeBundleIDs: [])               // 1 inactive
        detector.simulatePollForTesting(activeBundleIDs: [])               // 2 inactive → fire
        detector.simulatePollForTesting(activeBundleIDs: [])               // still inactive, no re-fire

        XCTAssertEqual(ended.map(\.bundleID), [zoom.bundleID],
                       "Sustained inactivity should fire meetingEnded exactly once")
    }

    /// A meeting that never went active can't "end".
    func test_never_active_never_fires_meeting_ended() {
        let detector = MeetingDetector(endConfirmationPolls: 2)
        var ended: [MeetingDetector.App] = []
        let cancellable = detector.meetingEnded.sink { ended.append($0) }
        defer { cancellable.cancel() }

        detector.simulatePollForTesting(activeBundleIDs: [])
        detector.simulatePollForTesting(activeBundleIDs: [])
        detector.simulatePollForTesting(activeBundleIDs: [])

        XCTAssertTrue(ended.isEmpty,
                      "An app that was never in a meeting should never fire meetingEnded")
    }

    /// Leaving and rejoining produces a fresh `meetingEnded` the second
    /// time too (the end-detector re-arms on each fresh active run).
    func test_rejoin_then_end_fires_meeting_ended_again() {
        let detector = MeetingDetector(endConfirmationPolls: 2)
        var ended: [MeetingDetector.App] = []
        let cancellable = detector.meetingEnded.sink { ended.append($0) }
        defer { cancellable.cancel() }

        let zoom = MeetingDetector.supportedApps[0]
        // First meeting + end.
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])
        detector.simulatePollForTesting(activeBundleIDs: [])
        detector.simulatePollForTesting(activeBundleIDs: [])  // fire #1
        // Second meeting + end.
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])
        detector.simulatePollForTesting(activeBundleIDs: [])
        detector.simulatePollForTesting(activeBundleIDs: [])  // fire #2

        XCTAssertEqual(ended.count, 2,
                       "Re-joining and ending a second meeting should fire meetingEnded again")
    }

    // MARK: - Browser (title-only) detection

    /// Apps with empty `captureBundlePrefixes` (browsers running Google
    /// Meet) are detected by window title only. Verify they exist in
    /// `supportedApps` and that the state machine handles them the same
    /// way as mic-capture apps.
    func test_browser_apps_have_title_hints_and_empty_capture_prefixes() {
        let browsers = MeetingDetector.supportedApps.filter {
            $0.captureBundlePrefixes.isEmpty
        }
        XCTAssertFalse(browsers.isEmpty,
                       "At least one browser should be in supportedApps for Google Meet")
        for app in browsers {
            XCTAssertFalse(app.meetingTitleHints.isEmpty,
                           "\(app.displayName) has empty prefixes but also empty title hints — it can never be detected")
        }
    }

    func test_browser_app_triggers_meeting_started_via_state_machine() throws {
        let detector = MeetingDetector(endConfirmationPolls: 2)
        var started: [MeetingDetector.App] = []
        let cancellable = detector.meetingStarted.sink { started.append($0) }
        defer { cancellable.cancel() }

        let meet = try XCTUnwrap(MeetingDetector.supportedApps.first {
            $0.bundleID == "meet.google.com"
        })
        detector.simulatePollForTesting(activeBundleIDs: [meet.bundleID])

        XCTAssertEqual(started.map(\.bundleID), [meet.bundleID],
                       "A browser app should trigger meetingStarted the same as any other app")
    }
}
