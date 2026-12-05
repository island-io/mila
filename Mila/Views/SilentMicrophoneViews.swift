import AppKit
import Combine
import SwiftUI

// The three places a dead microphone is reported while recording (#451). All
// of them read `RecordingMeters.silentMicrophone`, which `RecordingSession`
// sets after a few seconds of exact digital silence from the microphone and
// clears the moment a real sample arrives — so none of them needs dismissing
// to go away once the user opens the lid.

/// Inline warning on the recording screen: the live transcript pane and Home.
///
/// A leaf, because it observes `RecordingMeters`, which publishes at audio
/// cadence; only this view re-renders for those ticks, and it renders nothing
/// while the microphone is fine.
struct SilentMicrophoneBanner: View {
    enum Style {
        /// Full-width strip under the live recording header, like the
        /// connection banner beside it.
        case strip
        /// Rounded card, for Home's centred column.
        case card
    }

    var style: Style = .strip
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.silentMicrophone {
            switch style {
            case .strip:
                content(warning)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
            case .card:
                content(warning)
                    .padding(12)
                    .frame(maxWidth: 420, alignment: .leading)
                    .background(Color.red.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func content(_ warning: SilentMicrophoneWarning) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "mic.slash.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(warning.title)
                    .font(.caption.weight(.semibold))
                Text(warning.message)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording.silentMicrophone")
    }
}

/// The floating recording chip's half of the warning: shown everywhere except
/// Home, where the banner is.
struct SilentMicrophoneIndicator: View {
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.silentMicrophone {
            Image(systemName: "mic.slash.fill")
                .foregroundStyle(.red)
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
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 36, height: 36)
                    .cornerRadius(8)
                Image(systemName: "mic.slash.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                    .font(.system(size: 16))
                    .offset(x: 4, y: 4)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(warning.title)
                    .font(.callout.weight(.semibold))
                Text(warning.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(action: onKeepRecording) {
                        Text("Keep recording")
                            .font(.callout.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("silentMicrophonePanel.keepRecording")

                    Button(action: onStop) {
                        Text("Stop recording")
                            .font(.callout)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("silentMicrophonePanel.stop")
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
        .background(
            ZStack {
                Rectangle().fill(.thickMaterial)
                Rectangle().fill(Color(NSColor.windowBackgroundColor).opacity(0.55))
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("silentMicrophonePanel")
    }
}
