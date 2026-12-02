import SwiftUI

/// Identifies a well-known meeting app so a saved `Recording` can show an
/// app-specific badge/label. Kept separate from `MeetingDetector.App`
/// (which drives *live* meeting detection via Core Audio bundle IDs)
/// because this type answers a different question — "which app does this
/// already-saved recording look like it came from?" — derived from what the
/// recording persisted at capture time, not from a live process.
enum MeetingApp: String, CaseIterable {
    case zoom
    case teams
    case googleMeet
    case slack

    struct Info {
        let displayName: String
        let badgeColor: Color
        /// Lowercased bundle-ID prefixes identifying this app. This is the
        /// authoritative signal: it is what Core Audio keys live meeting
        /// detection on (`MeetingDetector.App.captureBundlePrefixes`), it
        /// is not localized, and the user cannot edit it. A prefix rather
        /// than an exact ID because an app may capture under a helper
        /// bundle ID (`us.zoom.*` rather than `us.zoom.xos`).
        let bundleIDPrefixes: [String]
        /// Lowercased substring checked against a recording's `appName`,
        /// and — for capture sources only — its `title`, when no bundle ID
        /// was recorded. A *last-resort* fallback for recordings saved
        /// before `appBundleID` existed, so it must be specific enough that
        /// an unrelated app can't collide with it: `"teams"` alone also
        /// matches "TeamSpeak" and "Dream Teams".
        let matchSubstring: String
    }

    var info: Info {
        switch self {
        case .zoom:
            return Info(
                displayName: "Zoom",
                badgeColor: Color(red: 0.176, green: 0.549, blue: 1.0), // #2D8CFF
                bundleIDPrefixes: ["us.zoom"],
                matchSubstring: "zoom"
            )
        case .teams:
            return Info(
                displayName: "Microsoft Teams",
                badgeColor: Color(red: 0.384, green: 0.388, blue: 0.651), // #6264A7
                bundleIDPrefixes: ["com.microsoft.teams"],
                matchSubstring: "microsoft teams"
            )
        case .googleMeet:
            return Info(
                displayName: "Google Meet",
                badgeColor: Color(red: 0.0, green: 0.682, blue: 0.478), // #00AE7A
                // Only the synthetic ID `MeetingDetector` uses for Meet —
                // deliberately NOT the browsers that host it. A browser's
                // bundle ID says the recording came from a browser, not that
                // it came from a Google Meet call, so listing
                // `com.apple.safari` here would badge every Safari
                // system-audio capture — YouTube, a podcast, anything — as a
                // Meet meeting, and `io.island` would badge one as Meet
                // because Mila's own ID (`io.island.whisper.…`) starts with
                // it. `MeetingAppTests` pins Safari to no meeting app for
                // exactly this reason.
                //
                // The honest consequence: a browser capture the user started
                // by hand gets the generic source icon rather than a guess.
                // This case exists to keep the detector↔badge identity
                // invariant (`MeetingDetectorAppsTests`) satisfiable — every
                // detector entry must resolve to a badge — and it is no less
                // reachable than Zoom's is from an auto-started recording,
                // which persists no app identity at all.
                bundleIDPrefixes: ["meet.google.com"],
                matchSubstring: "meet.google.com"
            )
        case .slack:
            return Info(
                // "Slack", not "Slack Huddle": the bundle ID below badges
                // every capture of the Slack app, and an app-audio capture
                // of Slack is often not a huddle (a clip, a video message).
                // The live detector's own entry keeps "Slack Huddle", which
                // names what it prompts for.
                displayName: "Slack",
                badgeColor: Color(red: 0.290, green: 0.082, blue: 0.294), // #4A154B
                // The desktop app; its Electron helpers share the prefix.
                bundleIDPrefixes: ["com.tinyspeck.slackmacgap"],
                // Deliberately not the bare "slack", for the same reason
                // Teams is "microsoft teams" and not "teams": the title
                // fallback runs on every meeting recording that saved no
                // app identity (every one started from the meeting prompt
                // or the Record button), and "slack" is an everyday word in
                // meeting titles ("Slack bot rollout", "cut some slack") —
                // each would be badged a Slack recording. The cost is that a
                // legacy row whose only signal is the app name "Slack" (a
                // capture saved before `appBundleID` existed) gets the
                // generic icon instead, which it always had.
                matchSubstring: "slack huddle"
            )
        }
    }

    /// The app owning `bundleID`, if any. Matched by prefix, case-
    /// insensitively — bundle IDs are conventionally lowercase but nothing
    /// enforces it.
    static func matching(bundleID: String) -> MeetingApp? {
        let lowered = bundleID.lowercased()
        return allCases.first { app in
            app.info.bundleIDPrefixes.contains { lowered.hasPrefix($0) }
        }
    }

    /// The app whose `matchSubstring` appears in `text`, if any. Only for
    /// the string fallbacks — prefer `matching(bundleID:)` whenever a
    /// bundle ID was recorded.
    static func matching(text: String) -> MeetingApp? {
        let lowered = text.lowercased()
        return allCases.first { lowered.contains($0.info.matchSubstring) }
    }
}
