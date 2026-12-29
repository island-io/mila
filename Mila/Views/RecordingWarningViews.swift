import AppKit
import Combine
import SwiftUI

// Where audio that isn't being saved is reported: the banner and the toolbar
// chip while recording, and a floating panel over whatever app is in front.
// The first two read `RecordingMeters.recordingWarning`, like the
// silent-microphone views they follow.

/// Inline warning on the recording screen: the live transcript and Home.
struct RecordingWarningBanner: View {
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.recordingWarning {
            RecordingNotice(icon: "externaldrive.badge.exclamationmark",
                            title: warning.title, message: warning.message)
                .accessibilityIdentifier("recording.saveWarning")
        }
    }
}

/// The toolbar recording chip's half of the warning.
struct RecordingWarningIndicator: View {
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        if let warning = meters.recordingWarning {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .foregroundStyle(Theme.red)
                .help("\(warning.title). \(warning.message)")
                .accessibilityLabel(warning.title)
                .accessibilityIdentifier("recordingChip.saveWarning")
        }
    }
}

/// Floating panel for audio that isn't being saved, seen from other apps.
///
/// While recording it shows the warning, once per kind per recording. When the
/// recording is stopped for it, the panel says why and stays until dismissed:
/// an automatic stop must not happen out of sight.
@MainActor
final class RecordingWarningPanelCoordinator: ObservableObject {
    private let session: RecordingSession
    private let actions: QuickActionsController
    private var subscriptions: Set<AnyCancellable> = []
    private var panel: NSPanel?
    private var shown: Set<String> = []
    /// `key` of the warning on the panel; nil for a notice or no panel.
    private var showingKey: String?
    private var showingNotice = false

    init(session: RecordingSession, actions: QuickActionsController) {
        self.session = session
        self.actions = actions
        session.meters.$recordingWarning
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update($0) }
            .store(in: &subscriptions)
        // Not deduplicated: a second recording can stop with the same text,
        // and that is news again.
        actions.$recordingStopNotice
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.showNotice($0) }
            .store(in: &subscriptions)
    }

    nonisolated static func key(_ warning: RecordingWarning, epoch: Int) -> String {
        switch warning {
        case .writeFailing: return "\(epoch).writeFailing"
        case .lowSpace: return "\(epoch).lowSpace"
        }
    }

    /// `showing` is the key of the warning on the panel now. That one is
    /// shown again: its cause is found only after the panel is up.
    nonisolated static func shouldShow(_ warning: RecordingWarning, shown: Set<String>,
                                       showing: String? = nil, epoch: Int) -> Bool {
        let key = Self.key(warning, epoch: epoch)
        return !shown.contains(key) || showing == key
    }

    /// "Not being saved" is over once only the low-space warning is left.
    nonisolated static func isOutdated(showing: String?, by warning: RecordingWarning, epoch: Int) -> Bool {
        warning == .lowSpace && showing == key(.writeFailing(.unknown), epoch: epoch)
    }

    /// The stop notice outlives the warning that is cleared at Stop.
    nonisolated static func clearingHides(showingNotice: Bool) -> Bool { !showingNotice }

    private func update(_ warning: RecordingWarning?) {
        guard let warning else {
            if Self.clearingHides(showingNotice: showingNotice) { hidePanel() }
            return
        }
        let epoch = session.captureEpoch
        guard Self.shouldShow(warning, shown: shown, showing: showingKey, epoch: epoch) else {
            if Self.isOutdated(showing: showingKey, by: warning, epoch: epoch) { hidePanel() }
            return
        }
        shown.insert(Self.key(warning, epoch: epoch))
        present(RecordingWarningPanelView(
            title: warning.title,
            message: warning.message,
            dismissTitle: "Keep recording",
            onDismiss: { [weak self] in self?.hidePanel() },
            onStop: { [weak self] in
                self?.hidePanel()
                Task { @MainActor [weak self] in await self?.actions.stopRecording() }
            }))
        showingKey = Self.key(warning, epoch: epoch)
    }

    private func showNotice(_ notice: String?) {
        guard let notice else { return }
        present(RecordingWarningPanelView(
            title: "Recording stopped",
            message: notice,
            dismissTitle: "OK",
            onDismiss: { [weak self] in
                self?.actions.recordingStopNotice = nil
                self?.hidePanel()
            },
            onStop: nil))
        showingNotice = true
    }

    private func present(_ view: RecordingWarningPanelView) {
        hidePanel()
        let hosting = NSHostingView(rootView: view)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: SilentMicrophonePanelCoordinator.fallbackPanelSize),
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
        let size = SilentMicrophonePanelCoordinator.panelSize(fitting: hosting.fittingSize)
        panel.setContentSize(size)
        if let screen = NSScreen.main {
            // Lower than the silent-microphone panel, so both can be read.
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 16,
                                         y: visible.maxY - size.height - 212))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func hidePanel() {
        panel?.orderOut(nil)
        panel = nil
        showingKey = nil
        showingNotice = false
    }
}

private struct RecordingWarningPanelView: View {
    let title: String
    let message: String
    let dismissTitle: String
    let onDismiss: () -> Void
    let onStop: (() -> Void)?

    var body: some View {
        RecordingPanelCard(title: title, message: message) {
            Button(dismissTitle, action: onDismiss)
                .buttonStyle(.milaPrimary)
                .accessibilityIdentifier("recordingWarningPanel.dismiss")
            if let onStop {
                Button("Stop recording", action: onStop)
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("recordingWarningPanel.stop")
            }
        }
        .accessibilityIdentifier("recordingWarningPanel")
    }
}
