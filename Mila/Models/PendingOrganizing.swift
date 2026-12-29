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
    /// The user asked for the recording to be processed again: the current
    /// name, whoever gave it but the user, is replaced, and the summary is
    /// written even where Mila would not do it by itself.
    var isRedo: Bool?
    /// The user asked for the first transcript of a recording that had none, so
    /// it gets a summary however old it is. Nothing else changes.
    var isAsked: Bool?
    /// With `isRedo`: the name to replace is still the time-based one.
    var isFirstName: Bool?

    static let maxAttempts = 3

    var isGivenUp: Bool { attempts >= Self.maxAttempts }
}

extension Recording {
    /// The user asked for the transcript, with an AI connected.
    var wasAskedFor: Bool { pendingOrganizing?.isRedo == true || pendingOrganizing?.isAsked == true }

    /// When this came into Mila. A Voice Memo is dated by when it was recorded,
    /// so for one the name of its audio tells: Mila made that file.
    var arrivedAt: Date {
        voiceMemoUniqueID == nil ? createdAt : RecordingStore.mintedDate(ofAudioFileName: audioFileName) ?? createdAt
    }

    /// The title is a placeholder the AI is about to replace.
    var isNameTemporary: Bool {
        guard let pending = pendingOrganizing else { return false }
        return (pending.isRedo != true || pending.isFirstName == true) && pending.wantsName && pending.attempts == 0 && title == pending.defaultTitle
    }
}
