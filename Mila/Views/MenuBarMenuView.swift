import SwiftUI
import AppKit

/// The menu-bar icon. It observes the leaf model directly so a state change
/// re-renders the status item, not the App's scene body.
struct MenuBarStatusLabel: View {
    @ObservedObject var controller: MenuBarController

    var body: some View {
        image
            .accessibilityLabel(controller.status.accessibilityLabel)
            .help(controller.status.accessibilityLabel)
    }

    private var image: Image {
        switch controller.status.icon {
        case .mila: Image("MenuBarMark")
        case .symbol(let name): Image(systemName: name)
        }
    }
}

/// Native `.menu`-style MenuBarExtra content. Deliberately no second engine or
/// actions object: every command routes to the existing app controller.
struct MenuBarMenuView: View {
    @ObservedObject var controller: MenuBarController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let stopRequested = controller.canStop
        Text(controller.status.accessibilityLabel)
            .accessibilityIdentifier("menuBar.status")

        if let caption = controller.sourceCaption {
            Text(caption)
                .accessibilityIdentifier("menuBar.source")
        }

        Divider()

        Button(stopRequested ? "Stop Recording" : "Start Recording") {
            controller.performRecord(stopRequested: stopRequested)
        }
        .disabled(!controller.canStop && !controller.canStart)
        .accessibilityIdentifier("menuBar.record")

        // A menu-bar item does not activate the app, so a window opened from
        // here would come up behind whatever app is frontmost. The resident
        // path activates in `restoreMainWindow`; the fallback and Settings
        // activate here.
        Button("Open Mila") {
            if !controller.openMainWindow() {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .accessibilityIdentifier("menuBar.open")

        // The native Settings scene. Not `SettingsLink`: it opens the window
        // without activating the app, leaving Settings behind the frontmost
        // app. Closing that window keeps its normal close behaviour because
        // only the main window is registered with the resident controller.
        Button("Settings…") {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        .accessibilityIdentifier("menuBar.settings")

        Divider()

        Button("Quit Mila") {
            NSApp.terminate(nil)
        }
        // Same path as Cmd+Q: `gracefulShutdown` cancels capture without
        // saving the row, and orphan recovery restores the audio at launch.
        .help("Quit Mila. A recording in progress ends unsaved; Mila recovers its audio the next time it opens.")
        .accessibilityIdentifier("menuBar.quit")
    }
}
