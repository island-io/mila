import AppKit
import Combine
import SwiftUI

// The three places a dead microphone is reported while recording (#451). All
// of them read `RecordingMeters.silentMicrophone`, which `RecordingSession`
// sets after a few seconds of exact digital silence from the microphone and
// clears the moment a real sample arrives — so none of them needs dismissing
// to go away once the user opens the lid.

/// Inline warning on the recording screen: the live transcript and Home.
///
/// A leaf, because it observes `RecordingMeters`, which publishes at audio
/// cadence. Renders nothing while the microphone is fine.
struct SilentMicrophoneBanner: View {
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.silentMicrophone {
            RecordingNotice(icon: "mic.slash", title: warning.title, message: warning.message)
                .accessibilityIdentifier("recording.silentMicrophone")
        }
    }
}

/// The toolbar recording chip's half of the warning: shown everywhere except
/// Home, where the banner is.
struct SilentMicrophoneIndicator: View {
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.silentMicrophone {
            Image(systemName: "mic.slash")
                .foregroundStyle(Theme.red)
                .help("\(warning.title). \(warning.message)")
                .accessibilityLabel(warning.title)
                .accessibilityIdentifier("recordingChip.silentMicrophone")
        }
    }
}

/// Floating panel for a dead microphone, over whatever app is in front.
///
/// The banner and the chip only help if Mila's window is in view, and during
/// a meeting it usually isn't: the user is in Zoom, or in a room with the
/// laptop shut. So the first silent stretch of each recording also raises
/// this panel, at status-bar level like the meeting prompt. It goes away by
/// itself when the microphone comes back or the recording ends, and it is
/// shown at most once per recording — a headset muted and unmuted in turn
/// must not pop it up again and again; the banner and chip still track every
/// stretch.
@MainActor
final class SilentMicrophonePanelCoordinator: ObservableObject {
    private let session: RecordingSession
    private let actions: QuickActionsController
    private var cancellable: AnyCancellable?
    private var panel: NSPanel?
    /// `RecordingSession.captureEpoch` of the recording the panel was last
    /// raised for.
    private var shownForEpoch: Int?

    init(session: RecordingSession, actions: QuickActionsController) {
        self.session = session
        self.actions = actions
        cancellable = session.meters.$silentMicrophone
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] warning in
                self?.update(warning)
            }
    }

    /// Pure decision for raising the panel, so the once-per-recording rule is
    /// testable without a window.
    nonisolated static func shouldShowPanel(warningIsUp: Bool,
                                panelIsShowing: Bool,
                                shownForEpoch: Int?,
                                currentEpoch: Int) -> Bool {
        warningIsUp && !panelIsShowing && shownForEpoch != currentEpoch
    }

    /// The panel's size if the hosting view can't be measured: the card is
    /// 360 pt wide (see `SilentMicrophonePanelView`) and its longest message
    /// fits in this height.
    nonisolated static let fallbackPanelSize = NSSize(width: 360, height: 180)

    /// The measured size when it is usable, else `fallbackPanelSize`.
    nonisolated static func panelSize(fitting measured: NSSize) -> NSSize {
        guard measured.width >= 100, measured.height >= 60,
              measured.width.isFinite, measured.height.isFinite else { return fallbackPanelSize }
        return measured
    }

    private func update(_ warning: SilentMicrophoneWarning?) {
        guard let warning else {
            hidePanel()
            return
        }
        guard Self.shouldShowPanel(warningIsUp: true,
                                   panelIsShowing: panel != nil,
                                   shownForEpoch: shownForEpoch,
                                   currentEpoch: session.captureEpoch) else { return }
        shownForEpoch = session.captureEpoch
        present(warning)
    }

    private func present(_ warning: SilentMicrophoneWarning) {
        let view = SilentMicrophonePanelView(
            warning: warning,
            onStop: { [weak self] in
                self?.hidePanel()
                Task { @MainActor [weak self] in
                    await self?.actions.stopRecording()
                }
            },
            onKeepRecording: { [weak self] in
                self?.hidePanel()
            }
        )
        let hosting = NSHostingView(rootView: view)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.fallbackPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.contentView = hosting
        // Measured once the hosting view is in the panel, and never trusted
        // blindly: a borderless panel sized from a degenerate measurement
        // would open invisible, and this panel is shown once per recording,
        // so an invisible one is a warning lost.
        let size = Self.panelSize(fitting: hosting.fittingSize)
        panel.setContentSize(size)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 16,
                                         y: visible.maxY - size.height - 16))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1
        }
        self.panel = panel
    }

    private func hidePanel() {
        guard let panel else { return }
        self.panel = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }
}

private struct SilentMicrophonePanelView: View {
    let warning: SilentMicrophoneWarning
    let onStop: () -> Void
    let onKeepRecording: () -> Void

    var body: some View {
        RecordingPanelCard(title: warning.title, message: warning.message) {
            Button("Keep recording", action: onKeepRecording)
                .buttonStyle(.milaPrimary)
                .accessibilityIdentifier("silentMicrophonePanel.keepRecording")
            Button("Stop recording", action: onStop)
                .buttonStyle(.milaNormal)
                .accessibilityIdentifier("silentMicrophonePanel.stop")
        }
        .accessibilityIdentifier("silentMicrophonePanel")
    }
}

/// The card in a panel that floats over other apps.
struct RecordingPanelCard<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.ink)
            Text(message)
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) { actions }.padding(.top, 10)
        }
        .padding(18)
        .frame(width: 360, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(Theme.background)
                .strokeBorder(Theme.line)
        }
        .accessibilityElement(children: .contain)
    }
}
