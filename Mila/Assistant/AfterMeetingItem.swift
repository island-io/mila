import Foundation

/// One thing Mila does with a finished recording, and how it went. Saved on
/// the recording, so it is never done twice.
struct AfterMeetingItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable { case slack, gmail, custom }

    enum State: String, Codable {
        /// Will be done when the summary is ready.
        case waiting
        /// Saved before anything leaves the Mac.
        case sending
        case sent
        case failed
        /// Not done, on purpose.
        case skipped
        /// It may have gone out, but nothing confirmed it. Only the user
        /// decides whether to send it again.
        case maybe
    }

    var kind: Kind
    var state: State = .waiting
    /// What the recording page says about it. While `waiting`: why it can't
    /// be done now, or nil when the summary is on its way.
    var detail: String?
    var date: Date
    /// Names the folder of the attempt that is running (see `ToolGate`).
    var attempt: UUID?

    var id: Kind { kind }
}
