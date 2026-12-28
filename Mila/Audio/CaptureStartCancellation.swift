import CoreGraphics
import Foundation
import os

/// A one-way "stop bringing capture up" flag, shared between the main actor
/// (which trips it: `QuickActionsController.abandonStartingRecording`) and the
/// bring-up, which checks it — including from the detached CoreAudio worker in
/// `MicrophoneRecorder.realBringUp`, hence the lock rather than actor state.
///
/// It exists so a sleep / lock that arrives while a start is still in flight
/// (#328) stops capture from ever opening, instead of letting the microphone
/// — and macOS's orange privacy indicator — come on for the controller's
/// post-return cleanup to take down again. The bring-up checks it immediately
/// before the point where capture actually opens (`AVAudioEngine.start()`,
/// `SCStream.startCapture()`) and after each slow step before that.
///
/// Checking is not atomic with opening capture: a cancel that arrives after
/// the last check still sees capture come up, and the controller's existing
/// `abandonStartIfRequested` teardown remains the backstop for it.
final class CaptureStartCancellation: Sendable {
    /// Thrown by the bring-up in place of opening capture.
    struct Cancelled: Error, Equatable {}

    private enum State { case open, cancelled, screenLocked }
    private let state = OSAllocatedUnfairLock(initialState: State.open)
    private let screenIsLocked: (@Sendable () -> Bool)?

    /// `screenIsLocked`, when given, is asked at every check and trips the
    /// token. A meeting start passes it: nobody clicked Record just now, so it
    /// can't wait for macOS to deliver the lock notification.
    init(screenIsLocked: (@Sendable () -> Bool)? = nil) {
        self.screenIsLocked = screenIsLocked
    }

    var isCancelled: Bool {
        if state.withLock({ $0 != .open }) { return true }
        // Asked outside the lock, so `cancel()` never waits for the answer.
        guard let screenIsLocked, screenIsLocked() else { return false }
        state.withLock { if $0 == .open { $0 = .screenLocked } }
        return true
    }

    /// The token tripped itself because the screen was locked. Nobody called
    /// `cancel()` before that.
    var foundScreenLocked: Bool { state.withLock { $0 == .screenLocked } }

    /// Whether the screen is locked right now, or shows another user's session.
    /// With no login session to ask, the answer is yes: nobody is there to be
    /// recorded.
    static func currentScreenIsLocked() -> Bool {
        screenIsLocked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    static func screenIsLocked(session: [String: Any]?) -> Bool {
        guard let session else { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
            || session[kCGSessionOnConsoleKey as String] as? Bool == false
    }

    func cancel() { state.withLock { if $0 == .open { $0 = .cancelled } } }

    func throwIfCancelled() throws {
        if isCancelled { throw Cancelled() }
    }
}
