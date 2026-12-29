import Foundation

/// What Mila still has to do by itself for a new recording: give it a name
/// (#504) and put it in a folder (#505).
///
/// Saved on the recording at Stop, and only while an AI is connected, so the
/// work goes on after a relaunch and older recordings are never touched.
struct PendingOrganizing: Codable, Hashable {
    /// The time-based name the recording was saved under. Any other title is
    /// the user's own and is never replaced.
    var defaultTitle: String
    var wantsName: Bool
    var wantsFolder: Bool
    /// Failed attempts. After `maxAttempts` only the user starts another.
    var attempts = 0

    static let maxAttempts = 3

    var isGivenUp: Bool { attempts >= Self.maxAttempts }
}

extension Recording {
    /// The title is a placeholder the AI is about to replace.
    var isNameTemporary: Bool {
        guard let pending = pendingOrganizing else { return false }
        return pending.wantsName && pending.attempts == 0 && title == pending.defaultTitle
    }
}
