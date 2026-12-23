import SwiftUI
import AppKit
import AVFoundation
import Combine
import OSLog
import Sparkle
import TranscriptionCore

/// File-scope destination for the launch-recovery sweep, matching the
/// convention in `RecordingStore` / `TranscriptionService`. The rest of this
/// file constructs `os.Logger` inline at each site; those lines are UI-test
/// seams and Live AI wiring, and are left as they are.
private let appLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                            category: "MilaApp")

/// Wraps Sparkle's `SPUStandardUpdaterController` so SwiftUI menu items can
/// observe `canCheckForUpdates` and disable themselves while a check is
/// already in flight. Created once at app launch — Sparkle starts its
/// scheduled background poll immediately (interval comes from
/// `SUScheduledCheckInterval` in Info.plist).
///
/// It ALSO drives the custom pre-update "What's New" popup. When Sparkle's
/// scheduled background poll finds a newer valid version, we intercept it
/// via the gentle-reminder delegate hooks: `availableUpdate` is published so
/// `ContentView` can present `WhatsNewPopup` instead of Sparkle's stock
/// "update available" window. "Update Now" calls back into Sparkle's normal
/// install flow; "Later" dismisses. A USER-initiated "Check for Updates…"
/// (from the app menu) always uses Sparkle's standard UI — we only swap in
/// the custom popup for the silent scheduled discovery, which is where the
/// enticement matters.
///
/// Content for the popup comes from the appcast item's release notes
/// (`SUAppcastItem.itemDescription`): the installed app can't carry a
/// not-yet-released version's local notes, so "populate every new version"
/// means writing per-release highlights into each appcast `<description>`.
@MainActor
final class UpdaterViewModel: NSObject, ObservableObject,
                              SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    /// Implicitly-unwrapped because Sparkle wires its delegates at
    /// controller-construction time and holds them weakly, so the controller
    /// can only be built AFTER `super.init()` makes `self` available as the
    /// delegate. It's always non-nil by the end of `init`.
    private(set) var controller: SPUStandardUpdaterController!
    @Published var canCheckForUpdates = false

    /// Mirrors Sparkle's own `automaticallyChecksForUpdates` (persisted by
    /// Sparkle in the host bundle's defaults — we deliberately do NOT keep a
    /// second user default for it, per `SPUUpdater.h`). Kept in sync via KVO so
    /// the Settings toggle reflects changes Sparkle makes itself (e.g. the
    /// second-launch permission prompt). Write through
    /// `setAutomaticallyChecksForUpdates(_:)`.
    @Published var automaticallyChecksForUpdates = true

    /// UserDefaults key for the "Enable beta version" opt-in. Read live by
    /// `allowedChannels(for:)` and by the pre-release guard in
    /// `updater(_:shouldProceedWithUpdate:updateCheck:)`; written by the toggle
    /// in Settings → General ▸ Updates.
    static let betaChannelDefaultsKey = "updates.betaChannel"

    /// The update we want the custom popup to show. Non-nil iff a scheduled
    /// poll found a newer version we haven't already shown the user.
    /// `ContentView` binds a `.sheet(item:)` to this.
    @Published var availableUpdate: WhatsNewUpdate?

    /// True while a user-initiated check is in flight. During this window we
    /// let Sparkle's STANDARD UI handle everything (the menu command is an
    /// explicit ask — no enticement needed) instead of swapping in the popup.
    private var userInitiatedCheckInFlight = false

    private let gate: WhatsNewGate

    /// `defaults` is injectable so tests can isolate the "last seen version"
    /// persistence. In the app it's `.standard`.
    init(defaults: UserDefaults = .standard) {
        self.gate = WhatsNewGate(defaults: defaults)
        super.init()
        // Sparkle wires its delegates at controller-construction time (they
        // can't be reassigned afterward) and holds them weakly, so the
        // controller can only be built now that `self` exists to act as the
        // delegate. Starting the updater here kicks off the scheduled poll
        // (interval from `SUScheduledCheckInterval` in Info.plist).
        self.controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canCheckForUpdates)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$automaticallyChecksForUpdates)

        // UI-test seam: force the "What's New" popup to appear with fixture
        // release-notes content, without needing a live appcast / a newer
        // published version. Exercised by
        // `WhatsNewPopupUITests.test_whats_new_popup_shows_highlights_and_update_button`.
        if CommandLine.arguments.contains("--ui-test-show-whats-new") {
            self.availableUpdate = WhatsNewUpdate(
                displayVersion: "9.9.9",
                releaseNotesHTML: """
                <h2>What's New</h2>
                <ul>
                  <li>Live AI meeting summaries are now faster and more accurate</li>
                  <li>Speaker labels stay stable across long recordings</li>
                  <li>New diagnostic report export for easier bug reports</li>
                </ul>
                """
            )
        }
    }

    /// Write-through for the "Automatically check for updates" toggle. Sparkle
    /// persists the value itself; the KVO mirror above pushes it back into
    /// `automaticallyChecksForUpdates` so the UI stays consistent.
    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
    }

    /// User picked "Check for Updates…" from the menu. Flag it so the
    /// gentle-reminder delegate lets Sparkle's standard UI run, then check.
    func checkForUpdates() {
        userInitiatedCheckInFlight = true
        controller.checkForUpdates(nil)
    }

    /// "Update Now" from the custom popup. Re-enter Sparkle's flow: it has
    /// the found update cached, so this brings up the standard install/confirm
    /// path immediately. We mark this as user-initiated so we don't recurse
    /// into the custom popup again.
    func proceedWithUpdate() {
        markSeenAndClear()
        userInitiatedCheckInFlight = true
        controller.checkForUpdates(nil)
    }

    /// "Later" / ESC on the popup. Remember this version as seen so the next
    /// scheduled poll doesn't immediately re-pop it, and drop the model.
    func dismissUpdate() {
        markSeenAndClear()
    }

    private func markSeenAndClear() {
        if let version = availableUpdate?.displayVersion {
            gate.markSeen(version: version)
        }
        availableUpdate = nil
    }

    // MARK: - SPUUpdaterDelegate

    /// Which appcast channels this app is willing to update to. Sparkle always
    /// includes the default (stable) channel; returning `["beta"]` additionally
    /// opts the user into items tagged `<sparkle:channel>beta</sparkle:channel>`.
    /// So stable users never see beta releases, while users who enable the beta
    /// toggle get betas AND stable. Read live from defaults so flipping the
    /// toggle takes effect on the next check — no relaunch needed.
    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UserDefaults.standard.bool(forKey: Self.betaChannelDefaultsKey) ? ["beta"] : []
    }

    /// Pure version classifier: does this marketing version string denote a
    /// pre-release? Matches the `-beta` / `-alpha` / `-rc` suffix conventions
    /// this project actually tags with (`1.9.2-beta.1`), case-insensitively.
    /// A plain `1.9.2` — or an empty/unknown string, which must never be
    /// treated as a beta — is not a pre-release.
    ///
    /// The marker has to be a *complete* token, guarded on both sides, because
    /// anything we can't positively classify must fail open:
    /// - a leading `-`, so a build named `Alpharetta` (`1.0.0 Alpharetta`) or a
    ///   `-superbeta` suffix isn't misread;
    /// - and nothing but a non-letter after it, so an unknown label like
    ///   `1.0.0-betamax` or `1.0.0-alphabet` is treated as unclassifiable
    ///   (allowed) rather than silently refused. A digit still counts as a
    ///   terminator so the common `1.9.2-beta1` spelling keeps matching,
    ///   alongside `-beta`, `-beta.1` and `-beta-1`.
    ///
    /// Kept `static`, `nonisolated` and side-effect-free so it's callable from
    /// Sparkle's nonisolated delegate callbacks and unit-testable without
    /// constructing an updater (see `UpdaterPrereleaseGuardTests`).
    nonisolated static func isPrerelease(_ shortVersionString: String) -> Bool {
        let v = shortVersionString.lowercased()
        return ["-beta", "-alpha", "-rc"].contains { marker in
            var searchStart = v.startIndex
            while let hit = v.range(of: marker, range: searchStart..<v.endIndex) {
                // A complete token: end-of-string, or followed by something
                // that isn't a letter (`.`, `-`, `+`, a digit, whitespace…).
                if hit.upperBound == v.endIndex || !v[hit.upperBound].isLetter {
                    return true
                }
                searchStart = hit.upperBound
            }
            return false
        }
    }

    /// Defensive, client-side beta gate — the last line of defence in front of
    /// `allowedChannels(for:)`.
    ///
    /// Channel filtering is only as good as the appcast: an item tagged
    /// `<sparkle:channel>beta</sparkle:channel>` is hidden from users who
    /// haven't opted in, but an item that is a beta and *forgot* the tag lands
    /// in the DEFAULT channel and is therefore offered to everyone. That is
    /// exactly what happened when `1.9.2-beta.1` was published without the
    /// channel element: every stable user was offered a beta regardless of the
    /// opt-in. The feed and the publishing pipeline were fixed separately —
    /// this hook makes the client refuse such an item anyway, so a single
    /// mis-tagged release can't push betas at people again.
    ///
    /// `shouldProceedWithUpdate` is the right hook: per `SPUUpdaterDelegate.h`,
    /// throwing here means "the user is not shown this updateItem nor is the
    /// update downloaded or installed" — it gates *offering* the update, unlike
    /// `didFindValidUpdate` (informational, too late) or the user-driver hooks
    /// (which only choose which UI presents an update that's already been
    /// accepted). It runs for both scheduled and user-initiated checks.
    nonisolated func updater(
        _ updater: SPUUpdater,
        shouldProceedWithUpdate updateItem: SUAppcastItem,
        updateCheck: SPUUpdateCheck
    ) throws {
        guard !UserDefaults.standard.bool(forKey: Self.betaChannelDefaultsKey) else { return }
        // Check both: `displayVersionString` is the marketing version users see
        // (`1.9.2-beta.1`), but a feed may only carry `sparkle:version`.
        let candidates = [updateItem.displayVersionString, updateItem.versionString]
        guard candidates.contains(where: { Self.isPrerelease($0) }) else { return }

        os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
            .error("""
            Refusing update \(updateItem.displayVersionString, privacy: .public) \
            (\(updateItem.versionString, privacy: .public)): it is a pre-release \
            and this user has not opted into the beta channel. The appcast item \
            is probably missing <sparkle:channel>beta</sparkle:channel>.
            """)
        throw NSError(
            domain: "io.island.mila.updates",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "\(updateItem.displayVersionString) is a pre-release build. "
                + "Enable “Receive beta versions” in Settings ▸ General to install betas."]
        )
    }

    /// Sparkle found a newer valid version. Capture its release notes for the
    /// custom popup. This fires for both scheduled and user-initiated checks;
    /// `standardUserDriverShouldHandleShowingScheduledUpdate` decides which UI
    /// actually shows.
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        let notes = item.itemDescription
        Task { @MainActor in
            // A user-initiated "Check for Updates…" (menu command, or
            // "Update Now" from the popup) is owned end-to-end by Sparkle's
            // STANDARD driver — it puts up its own "update available" window.
            // If we ALSO recorded the custom popup here, BOTH would appear.
            // Bail in that case so exactly one UI shows. The silent scheduled
            // background poll leaves this flag false, so the custom popup
            // still owns that path.
            guard !self.userInitiatedCheckInFlight else { return }
            guard self.gate.shouldShow(availableVersion: version) else { return }
            self.availableUpdate = WhatsNewUpdate(
                displayVersion: version,
                releaseNotesHTML: notes
            )
        }
    }

    // MARK: - SPUStandardUserDriverDelegate

    /// Opt into gentle reminders so Sparkle asks us (below) whether to handle
    /// scheduled-update UI itself.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Return `false` for a SCHEDULED (background-poll) discovery so the
    /// delegate (our custom `WhatsNewPopup`) owns presentation instead of
    /// Sparkle's stock window.
    ///
    /// This method is NOT called for user-initiated checks — per
    /// `SPUStandardUserDriverDelegate.h`, "the standard user driver always
    /// handles those." So we must NOT branch on `immediateFocus`: it merely
    /// reflects whether the app was launched recently / the system is idle
    /// (a common path), NOT whether the check was user-initiated. Branching
    /// on it was why Sparkle's stock window ALSO popped on the launch poll.
    ///
    /// We only return `false` when the gate says we'd actually show a popup
    /// for this version. If the gate would suppress the popup (e.g. the user
    /// already dismissed this version), let Sparkle's standard UI handle it so
    /// a scheduled discovery never ends up with no UI at all.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        let version = update.displayVersionString
        return MainActor.assumeIsolated {
            !self.gate.shouldShow(availableVersion: version)
        }
    }

    /// Called when an update CHECK CYCLE finishes — update scheduled, no
    /// update found, dismissed/skipped, or aborted (per `SPUUpdaterDelegate.h`).
    /// Reset the user-initiated flag here so the NEXT scheduled poll is treated
    /// as scheduled again. We use this terminal callback rather than
    /// `standardUserDriverWillHandleShowingUpdate` (which fires BEFORE the
    /// update window appears and not at all for "no update found", which would
    /// leave the flag stuck `true` after a user check that finds nothing).
    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        Task { @MainActor in
            self.userInitiatedCheckInFlight = false
        }
    }
}

extension Notification.Name {
    /// Posted from `ContentView` whenever NavigationSplitView's column
    /// visibility flips (the user toggled the sidebar). The
    /// `MilaAppDelegate` listens so it can re-run the
    /// "freeze sidebar to withinWindow blending" chrome hack on the
    /// freshly-added NSVisualEffectViews — without that, opening the
    /// sidebar shows a frame of the default behindWindow material
    /// (which looks like a flicker).
    static let milaSidebarVisibilityDidChange = Notification.Name("milaSidebarVisibilityDidChange")
}

@main
struct MilaApp: App {
    @NSApplicationDelegateAdaptor(MilaAppDelegate.self) private var appDelegate

    @StateObject private var store: RecordingStore
    @StateObject private var storageSettings: RecordingStorageSettings
    @StateObject private var modelManager: ModelManager
    @StateObject private var transcription: TranscriptionService
    @StateObject private var dictation: DictationController
    @StateObject private var actions: QuickActionsController
    @StateObject private var session: RecordingSession
    @StateObject private var hotkeySettings: HotkeySettings
    @StateObject private var languageSettings: RecordingLanguageSettings
    @StateObject private var audioInputSettings: AudioInputSettings
    @StateObject private var inputLevelMonitor: InputLevelMonitor
    @StateObject private var llmSettings: LLMSettings
    @StateObject private var postRecording: PostRecordingCoordinator
    @StateObject private var diarizationSettings: DiarizationSettings
    @StateObject private var remoteTranscriptionSettings: RemoteTranscriptionSettings
    @StateObject private var speechChunkingSettings: SpeechChunkingSettings
    @StateObject private var meetingDetectionSettings: MeetingDetectionSettings
    @StateObject private var meetingDetector: MeetingDetector
    @StateObject private var meetingPrompt: MeetingPromptCoordinator
    /// Raises the floating "your microphone is off" panel (#451). Publishes
    /// nothing; a `@StateObject` only to live as long as the app.
    @StateObject private var silentMicrophonePanel: SilentMicrophonePanelCoordinator
    @StateObject private var liveAISettings: LiveAISettings
    @StateObject private var liveTranscriber: LiveTranscriber
    @StateObject private var liveSpeakerDiarizer: LiveSpeakerDiarizer
    @StateObject private var liveAISession: LiveAISession
    /// Generates a one-shot LLM summary for every finished recording
    /// whenever the user's LLM CLI is configured (Live AI mode no
    /// longer gates this). Held as a `@StateObject` so it survives
    /// SwiftUI redraws and so its in-flight task table survives
    /// alongside everything else.
    @StateObject private var recordingSummarizer: RecordingSummarizer
    /// Obsidian vault destination + its exporter. The exporter is held as a
    /// StateObject purely so it stays alive — the completion hooks capture it
    /// weakly.
    @StateObject private var obsidianVaultSettings: ObsidianVaultSettings
    @StateObject private var mcpAccessSettings: MCPAccessSettings
    /// Managed Claude CLI install + guided login (issue #271). App-wide because
    /// the Settings scene renders it and `LLMRunner` runs against what it
    /// installed; a second instance would mean two views of one install.
    @StateObject private var claudeSetupSettings: ClaudeSetupSettings
    @StateObject private var obsidianExporter: ObsidianExporter
    @StateObject private var voiceMemosSettings: VoiceMemosSettings
    @StateObject private var voiceMemosImporter: VoiceMemosImporter
    /// Persistent, app-wide list of speaker names — the pick-list behind
    /// the transcript's speaker rename popover.
    @StateObject private var speakerDirectory: SpeakerDirectory
    /// Settings → Speakers → "Your name" (issue #348). Read by the speaker
    /// name suggester; one publish per edit, never per audio buffer.
    @StateObject private var speakerIdentitySettings: SpeakerIdentitySettings
    /// Applies double-clicked `.milaconfig` files (with a confirmation sheet).
    @StateObject private var configImporter: MilaConfigImporter
    /// Imports double-clicked `.milashare` bundles — a recording another Mila
    /// user shared — with a confirmation sheet. Publishes only on user
    /// actions (open / confirm / cancel), never at audio or timer cadence.
    @StateObject private var shareImporter: RecordingShareImporter
    /// Mirrors the live transcript to `live/current.json` for external
    /// tools (mila-mcp). Not observed by any view; held as a StateObject
    /// purely so it survives SwiftUI re-inits like the other singletons.
    @StateObject private var liveSidecarWriter: LiveTranscriptSidecarWriter
    @StateObject private var updater = UpdaterViewModel()
    /// Opt-in switch for cross-recording voice recognition (off by default).
    @StateObject private var voiceRecognitionSettings: VoiceRecognitionSettings
    /// Persisted voice fingerprints behind that feature. Inert — nothing
    /// read, nothing written — until the setting above is turned on.
    @StateObject private var speakerProfileStore: SpeakerProfileStore

    init() {
        // RecordingStore's no-arg init handles the legacy migration and
        // opens at the default Application Support location. The
        // storage-settings instance owns the security-scoped bookmark
        // resolution; we apply any user override by calling
        // `relocateRecordings(to:)` once both are constructed.
        let store = RecordingStore()
        let storage = RecordingStorageSettings()
        if let custom = storage.customDirectory {
            store.relocateRecordings(to: custom)
        }
        let mgr = ModelManager(modelsDirectory: store.modelsDirectory)
        // Diarization is OFF by default. The live diarizer runs a
        // continuous pyannote (torch) subprocess that embeds every
        // utterance during recording — a heavy, separate-process CPU draw
        // that competes with the app and was a major contributor to the
        // "high CPU on long recordings" reports. Speaker labels are worth
        // it for some users, so it stays one toggle away in Settings ▸
        // Diarization (enabling it triggers the one-time torch download);
        // we just don't pay that cost for everyone by default. Users who
        // previously toggled it either way have an explicit value
        // persisted, which shadows this default. Passed as a ctor argument
        // rather than registered on `UserDefaults.standard` because the
        // unit-test process loads MilaApp as TEST_HOST — a global
        // registration would leak into tests and fire DiarizationSettings'
        // launch-time checkDeps subprocess, starving the cooperative
        // thread pool that timing-sensitive tests depend on.
        //
        // One-time force-off migration: flipping the default only helps
        // users with no persisted value. To stop the pyannote subprocess
        // CPU draw for EVERYONE on upgrade — including those who had
        // explicitly enabled it — turn it off exactly once, guarded by a
        // versioned flag. Anyone who re-enables it in Settings afterward
        // keeps their choice (the flag stops the migration re-running).
        let diarForceOffKey = "diarization.forcedOffMigration.v1"
        if UserDefaults.standard.object(forKey: diarForceOffKey) == nil {
            UserDefaults.standard.set(false, forKey: "diarization.enabled")
            UserDefaults.standard.set(true, forKey: diarForceOffKey)
        }
        // Settings an administrator locked via a configuration profile (MDM),
        // read once here and handed to every settings object that carries a
        // `.milaconfig` field. Precedence: managed > `.milaconfig` > the
        // user's own choice. See `ManagedSettings` and docs/mdm.md (#360).
        let managedSettings = ManagedSettings.loadFromSystem()
        let diarSettings = DiarizationSettings(defaultEnabledIfUnset: false,
                                               managed: managedSettings)
        // Remote transcription backend (opt-in, off by default). Constructed
        // here so the same instance backs both the Settings UI and the
        // transcription router.
        let remoteSettings = RemoteTranscriptionSettings(managed: managedSettings)
        // Cutting batch transcription at its silences (#465). Off until the
        // user turns it on; the batch pass gets its own detector instance.
        let speechChunking = SpeechChunkingSettings()
        let svc = TranscriptionService(store: store,
                                       modelManager: mgr,
                                       diarizationSettings: diarSettings,
                                       remoteSettings: remoteSettings,
                                       speechChunking: speechChunking,
                                       speechDetector: { () -> (any SpeechDetecting)? in
                                           Bundle.main.path(forResource: "ggml-silero-v5.1.2", ofType: "bin")
                                               .flatMap { try? SileroVAD(modelPath: $0) }
                                       })
        let session = RecordingSession()
        let langSettings = RecordingLanguageSettings(managed: managedSettings)
        let audioSettings = AudioInputSettings()
        let inputMonitor = InputLevelMonitor()
        inputMonitor.preferredUID = audioSettings.preferredUID
        let llm = LLMSettings()
        let coordinator = PostRecordingCoordinator(store: store, transcription: svc, llm: llm)
        let actions = QuickActionsController(session: session,
                                             store: store,
                                             transcription: svc,
                                             languageSettings: langSettings,
                                             postRecording: coordinator)
        let hotkeys = HotkeySettings()
        // UI-test bypass for the hardware gate: hosted macos-26 runners
        // sometimes report as MacBook Air via `hw.model`, which trips
        // the Live AI gate and stops the live-transcript fixture/RTL
        // routes from rendering. When the UI-test flags are set, force
        // a non-Air capability so `isLiveAIAvailable` returns true for
        // every downstream check (ContentView routing,
        // wireLiveAIPipeline, etc.) — the production hardware gate is
        // untouched in real launches. Centralising the bypass here is
        // simpler and less error-prone than sprinkling
        // `CommandLine.arguments` checks at every gate.
        //
        // App-hosted unit tests (`MilaTests`, TEST_HOST = Mila.app) get the
        // same override: `AppSceneChurnTests` drives this App's real
        // recording pipeline, and `wireLiveAIPipeline`'s `.recording` branch
        // gates on `isLiveAIAvailable` — on a runner that reports as an Air
        // the pipeline would silently not wire and the test would skip. The
        // app process of an XCUITest run does not load `XCTestCase`, so UI
        // tests are unaffected by this clause; they keep the arg-based one.
        let uiTestForcesLiveAI =
            CommandLine.arguments.contains("--ui-test-rtl-live-hebrew")
            || CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-test-inject-fixture-wav=") })
            || NSClassFromString("XCTestCase") != nil
        let liveAICapabilities: SystemCapabilities = uiTestForcesLiveAI
            ? SystemCapabilities(
                modelIdentifier: SystemCapabilities.live.modelIdentifier,
                marketingName: "MacBook Pro",
                isMacBookAir: false,
                physicalRamGB: SystemCapabilities.live.physicalRamGB,
                performanceCoreCount: SystemCapabilities.live.performanceCoreCount
            )
            : .live
        let liveAI = LiveAISettings(capabilities: liveAICapabilities, managed: managedSettings)
        let liveTrans = LiveTranscriber(transcription: svc)
        // Dictation gets its OWN LiveTranscriber instance so triggering
        // a dictation overlay while a meeting recording is in flight
        // (or vice versa) doesn't clobber the other's buffer / tick
        // task. They share the underlying TranscriptionService — the
        // engine itself serialises whisper calls per-actor — but the
        // streaming state stays independent.
        let dictationTrans = LiveTranscriber(transcription: svc)
        // UI-test seed for the Hebrew RTL alignment regression test
        // (see `DetailLayoutUITests.test_hebrew_live_segments_hug_right_edge_with_sidebar_open`).
        // We do this AFTER constructing the live transcriber rather
        // than inside its init so the seed doesn't depend on whatever
        // order Swift evaluates the @MainActor isolation of init vs
        // CommandLine population — putting it here makes it deterministic.
        os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
            .log("MilaApp.init args=\(CommandLine.arguments.joined(separator: " "), privacy: .public)")
        // UI-test launch args that override persisted settings so the
        // workflow can pick the recording language without depending on
        // whatever the host's UserDefaults happens to have.
        if CommandLine.arguments.contains("--ui-test-recording-lang-en") {
            langSettings.current = .english
        } else if CommandLine.arguments.contains("--ui-test-recording-lang-he") {
            langSettings.current = .hebrew
        }
        // Force the "All Transcriptions" sidebar section EXPANDED when seeding
        // a recording for UI tests. `sidebar.allTranscriptions.expanded` is
        // @AppStorage-backed and is NOT reset by `--ui-test-clean-store` (that
        // only swaps the recordings store), so its value leaks across runs and
        // the seeded recording's inline row was present or absent
        // nondeterministically. Pinning it true makes
        // `sidebar.recording.Seed Recording` deterministically reachable, which
        // removes the select-vs-expand flake in
        // `DetailLayoutUITests.test_recording_detail_renders_within_window_bounds`.
        if CommandLine.arguments.contains("--ui-test-seed-recording") {
            UserDefaults.standard.set(true, forKey: "sidebar.allTranscriptions.expanded")
        }
        // CI E2E: point LLMSettings at a Claude CLI installed on the
        // runner. With ANTHROPIC_API_KEY set in the env, the CLI
        // authenticates non-interactively and Live AI's session loop
        // runs for real instead of being silently skipped because
        // `isConfigured == false`.
        if let arg = CommandLine.arguments.first(where: {
            $0.hasPrefix("--ui-test-llm-claude=")
        }) {
            let path = String(arg.dropFirst("--ui-test-llm-claude=".count))
            llm.tool = .claude
            llm.executablePath = path
        }
        // CI E2E: swap whichever language-best model the catalog would
        // normally pick out for a small `ggml-tiny.bin` so cold-load +
        // transcribe stays under ~10s instead of 60-200s.
        if let arg = CommandLine.arguments.first(where: {
            $0.hasPrefix("--ui-test-tiny-model-path=")
        }) {
            let path = String(arg.dropFirst("--ui-test-tiny-model-path=".count))
            mgr.setTestModelOverride(URL(fileURLWithPath: path))
        }
        if CommandLine.arguments.contains("--ui-test-rtl-live-hebrew") {
            liveTrans.seedForTesting([
                LiveSegment(id: UUID(), startSeconds: 0, endSeconds: 2,
                            text: "שלום לכולם וברוכים הבאים לפגישה",
                            speaker: nil, stable: true),
                LiveSegment(id: UUID(), startSeconds: 2, endSeconds: 5,
                            text: "היום נסקור את התוכנית לרבעון הבא",
                            speaker: nil, stable: true),
                LiveSegment(id: UUID(), startSeconds: 5, endSeconds: 8,
                            text: "ונחלק את העבודה בין החברים",
                            speaker: nil, stable: true)
            ])
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("seeded \(liveTrans.segments.count, privacy: .public) Hebrew segments for UI test")
        }
        let liveDiar = LiveSpeakerDiarizer()
        let liveSession = LiveAISession(llmSettings: llm, liveAISettings: liveAI)
        let speakerIdentity = SpeakerIdentitySettings()
        let summarizer = RecordingSummarizer(store: store,
                                             llmSettings: llm,
                                             liveAISettings: liveAI,
                                             myName: { [speakerIdentity] in speakerIdentity.resolvedName })
        // Speaker-name SUGGESTIONS (issue #348): "Your name" for the one voice
        // on a mic-only recording, and names the transcript states, offered
        // for one-click accept. Runs once per fresh completion, after that
        // recording's summary attempt settles (`markPending` below and in
        // `finalizeTail`, `suggestIfPending` in `onSummaryFinished`). Owned
        // by `actions` (strong, like its other late-bound collaborators);
        // every closure here holds it weakly.
        let nameSuggester = SpeakerNameSuggester(store: store,
                                                 llmSettings: llm,
                                                 liveAISettings: liveAI,
                                                 identity: speakerIdentity)
        // Obsidian vault destination. When enabled, a completed recording is
        // written into the vault as a Markdown note (summary + action items,
        // transcript fallback) once its summary is ready, then optionally
        // committed + pushed to git. Off by default.
        let obsidianSettings = ObsidianVaultSettings()
        // Opt-in gate for the bundled mila-mcp helper. Constructing it
        // mirrors the persisted flag back out to `mcp-access.json`, so the
        // helper's view of consent re-converges on every launch.
        //
        // The readiness half is bound to the store: consent alone isn't
        // enough, because a `store-location.json` write that failed after a
        // relocation would leave the helper reading the OLD store and
        // answering from it. `storeIsDiscoverable` is a closure, not a
        // snapshot, so it is re-consulted on every mirror — the store is
        // already constructed above, and the launch-time relocation on line
        // ~379 has already run, so the first mirror sees the real verdict.
        //
        // `store` is captured STRONGLY on purpose. A weak capture that went
        // nil would fall back to the `?? true` default and quietly re-open
        // the gate — a fail-open in the one place that must not have one.
        // There is no cycle: the store's callback below holds `mcpAccess`
        // weakly, and both objects are `@StateObject`-lived anyway.
        let mcpAccess = MCPAccessSettings(storeIsDiscoverable: {
            store.storeLocationIsDiscoverable
        })
        // A mid-session relocation can flip discoverability either way, and
        // the helper's gate must follow immediately rather than at the next
        // launch. The store only calls this when the verdict actually
        // changes, so a normal relocation doesn't rewrite the gate file.
        store.onStoreLocationDiscoverabilityChanged = { [weak mcpAccess] in
            mcpAccess?.refreshMirror()
        }
        // Settings → AI Provider → "Set up Claude" (issue #271). `openURL` is
        // injected rather than reached for inside the model: that keeps AppKit
        // out of the settings layer, and it is the seam the tests use to prove
        // the guided login never opens a browser under test.
        let claudeSetup = ClaudeSetupSettings(openURL: { url in
            NSWorkspace.shared.open(url)
        })
        let obsidian = ObsidianExporter(settings: obsidianSettings)
        // Write the note once the summary state is final. Gated on `pending`
        // so a launch-time backfill sweep never re-files the back-catalogue.
        summarizer.onSummaryFinished = { [weak obsidian, weak nameSuggester] rec in
            // First, and independent of Obsidian: a no-op unless a fresh
            // completion marked this recording (never for backfill).
            nameSuggester?.suggestIfPending(rec)
            guard let obsidian, obsidian.isPending(rec.id) else { return }
            obsidian.export(rec)
            obsidian.clearPending(rec.id)
        }
        // Wire the post-transcription summary hook. Fires for every
        // recording that the queue successfully completes — the
        // summarizer's own `shouldSummarize` gate skips work if a
        // live summary already landed, if the LLM CLI isn't
        // configured, or if the transcript came up empty.
        //
        // When `wasRetranscription` is true the recording had an old
        // summary referring to the previous transcript; we force-
        // regenerate so the user doesn't end up with a stale summary
        // that disagrees with what the segments now say.
        // Live-transcript sidecar for external tools (mila-mcp). Anchored
        // to the store's original root so tests / UI-test temp stores stay
        // isolated from the user's real app-support directory.
        //
        // Constructed HERE, above `onTranscriptionCompleted`, because that hook
        // captures it to publish the deferred batch handoff. It only needs
        // `store`; the `actions` wiring stays further down with the rest.
        let sidecarWriter = LiveTranscriptSidecarWriter(root: store.originalRootDirectory)
        sidecarWriter.cleanupAtLaunch()
        // Lines the user cut from a saved transcript (#357) must not stay
        // readable in the completed live snapshot mila-mcp serves; a no-op
        // unless that snapshot is this recording's.
        store.onTranscriptLinesRemoved = { [weak sidecarWriter] rec in
            sidecarWriter?.dropRetainedLines(afterEditOf: rec.id)
        }
        // The post-stop speaker pass writes a stop-time copy of the segments
        // back when it finishes, so a trim must wait for it (#357).
        store.isTranscriptEditBlocked = { [weak svc] id in
            svc?.isAwaitingSpeakerFinalization(id) ?? false
        }
        svc.onTranscriptionCompleted = { [weak summarizer, weak llm, weak obsidianSettings, weak obsidian, weak sidecarWriter, weak nameSuggester] rec, wasRetranscription in
            // Speaker-name suggestions for this pass's (re-keyed) speakers,
            // once the summary attempt below settles. With no summarizer
            // there is no settle signal to wait for, so run them now rather
            // than leave a mark nothing will consume.
            if summarizer != nil {
                nameSuggester?.markPending(rec.id)
            } else {
                nameSuggester?.suggest(recordingID: rec.id)
            }
            // A recording whose live transcript wasn't final closed its live
            // sidecar WITHOUT a handoff id, because at Stop the batch worker
            // hadn't produced the transcript yet. It just did — so publish the
            // handoff now, completing what `finish(…, transcriptIsFinal:
            // false)` deferred. A no-op unless this is that exact recording
            // and its snapshot is still the one on disk; see `attachHandoff`.
            sidecarWriter?.attachHandoff(forRecording: rec.id)
            // Obsidian export is driven off the summarizer's completion hook.
            // Mark this fresh completion pending so the hook knows to write it
            // (backfilled recordings are never marked, hence never re-filed).
            let obsidianOn = (obsidianSettings?.enabled == true) && (obsidianSettings?.vaultURL != nil)
            if wasRetranscription {
                // `regenerate` bypasses the "already has a summary" gate by
                // design (it's also the manual on-demand path), so it does
                // NOT consult `summaryEnabled` itself. Guard the AUTOMATIC
                // re-transcription trigger here so a transcript-only user
                // doesn't get a summary regenerated behind their back.
                guard llm?.summaryEnabled ?? true else {
                    // No summary will be regenerated — export immediately with
                    // the transcript fallback (no summarizer hook to wait for).
                    if obsidianOn { obsidian?.export(rec) }
                    // No summarizer hook here either, so settle the pending
                    // speaker-name suggestions now.
                    nameSuggester?.suggestIfPending(rec)
                    return
                }
                if obsidianOn { obsidian?.markPending(rec.id) }
                summarizer?.regenerate(rec)
            } else {
                if obsidianOn { obsidian?.markPending(rec.id) }
                summarizer?.summarizeIfNeeded(rec)
            }
        }
        // Cross-recording voice recognition. Opt-in and off by default:
        // `voiceSettings.isConfigured` is the single gate, and it means
        // "the user turned it on AND diarization can actually produce
        // embeddings" — see `.claude/rules/feature-gates.md`. Readiness is
        // injected as a closure so the settings object can read the
        // diarization gate without being able to mutate it.
        let voiceSettings = VoiceRecognitionSettings()
        voiceSettings.diarizationReady = { [weak diarSettings] in
            diarSettings?.isConfigured ?? false
        }
        _voiceRecognitionSettings = StateObject(wrappedValue: voiceSettings)
        let profileStoreRef = SpeakerProfileStore(settings: voiceSettings)
        _speakerProfileStore = StateObject(wrappedValue: profileStoreRef)
        let voiceSnapshots = ObservedVoiceSnapshots()
        voiceSnapshots.clearOnOptOut(of: voiceSettings)
        // …and the third holder of copied voice data: the live pool. The two
        // lines above unload the profiles (`SpeakerProfileStore`'s own
        // observer) and drop the snapshots, but `seedPool` handed the
        // diarizer its own copy of every centroid at record-start, so the
        // feature becoming unusable mid-recording otherwise leaves `assign`
        // matching against stored voices for the rest of it. The write gates
        // stop the result being persisted; they do not stop it being *read*,
        // and the user still watches their transcript auto-fill with names
        // from a feature that is no longer on.
        //
        // Exactly the deletion path's problem, so it gets the deletion
        // path's remedy — see `addDeletionObserver` below. This one is the
        // broader of the two, so it forgets every seeded entry rather than
        // named ones.
        //
        // Registered on the **gate**, not the toggle. `isConfigured` is
        // `isEnabled && diarizationReady`, and either half closing revokes
        // the feature just as completely: turning diarization off in
        // Settings mid-recording used to fire nothing at all, so the pool
        // went on recognising stored voices (#215). `trackDiarizationReadiness`
        // below is what lets the settings object notice the second half.
        voiceSettings.addConfiguredObserver { [weak liveDiar] nowConfigured in
            guard !nowConfigured else { return }
            liveDiar?.forgetSeededProfiles()
        }
        // The readiness half of that gate lives on `DiarizationSettings`, and
        // `diarizationReady` above only *reads* it — nothing tells this
        // object when the answer changes. Both publishers are needed:
        // `isConfigured` there is `isEnabled && (hasBundledRuntime ?
        // bootstrap.isReady : status.isGood)`, so the bootstrap's readiness
        // is a genuinely separate source of truth (`nuclearRepair` clears it
        // without touching the settings object at all).
        voiceSettings.trackDiarizationReadiness(diarSettings.objectWillChange,
                                                diarSettings.bootstrap.objectWillChange)
        // Auto-naming + the per-recording snapshot, driven by the finalize
        // drain rather than by observing `isRecording`. The drain hands over
        // the id of the recording that actually finished, and calls
        // synchronously inside the window where the diarizer pool still
        // belongs to it — see `RecognisedSpeakerAssigner`.
        let assigner = RecognisedSpeakerAssigner(store: store,
                                                diarizer: liveDiar,
                                                snapshots: voiceSnapshots,
                                                settings: voiceSettings,
                                                profileStillStored: { name in
                                                    profileStoreRef.profileExists(name: name)
                                                })
        // Deleting voice profiles has to reach the recording that is already
        // running, not just memory and the file. The pool was seeded from
        // these profiles at record-start and keeps its own copy of every
        // centroid, so without this the rest of the recording goes on
        // matching the erased voice and `assigner.finish` writes it back at
        // stop — the deleted file reappears, holding the same person's
        // fingerprint. Same immediacy as the opt-out path above.
        profileStoreRef.addDeletionObserver { [weak liveDiar] deletion in
            switch deletion {
            case .all: liveDiar?.forgetSeededProfiles()
            case .named(let names): liveDiar?.forgetSeededProfiles(named: names)
            }
        }
        actions.onRecordingFinalized = { [assigner] recordingID, liveSpeakerNames in
            assigner.finish(recording: recordingID, liveSpeakerNames: liveSpeakerNames)
        }
        // The offline re-diarize pass re-keys every `SPEAKER_NN`, so the
        // snapshot `finish` just took is keyed to ids that no longer mean the
        // same voices. The observations move with the names, on the same
        // dominance mapping — dropping them instead would leave every
        // re-diarized recording's profile contributions impossible to
        // un-name away, which is the correction #237 exists for.
        actions.onSpeakerIDsRekeyed = { recordingID, newToOld in
            voiceSnapshots.remapSpeakerIDs(newToOld, in: recordingID)
        }
        // Save a voice profile when a speaker is named — if the live
        // diarizer observed that speaker *in that recording*, persist it.
        // The store refuses writes while the feature is off; the guard here
        // means an opted-out user's voice isn't so much as looked up.
        //
        // Resolved through the per-recording snapshot keyed on
        // `recordingID`, never against the live pool. `SPEAKER_00` restarts from zero on every
        // `reset()`, so a live-pool lookup silently returned the *current*
        // recording's speaker for a name applied to an older one — writing a
        // stranger's voice into the named profile. A recording with no
        // snapshot resolves to nil and persists nothing, which is the honest
        // answer: its pool is gone.
        //
        // The snapshot holds what was observed in that recording, not the
        // pool's matching centroid — for a seeded speaker the latter carries
        // weight already stored on disk, and folding it back counts it twice.
        // This is the only place voice profiles are written, so a recognised
        // speaker merges exactly once per recording.
        let voiceLog = os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "VoiceProfile")
        // Voice recognition for the recordings the live pool never covered —
        // imports, batch-transcribed files, anything from before the feature
        // was switched on. Extracted into its own object rather than written
        // inline here: it writes to speaker labels and voice profiles across
        // an `await` that spans a Python process, and closures in an `App`
        // initializer cannot be unit-tested. See `OfflineVoiceEmbedder`.
        let offlineEmbedder = OfflineVoiceEmbedder(
            store: store,
            snapshots: voiceSnapshots,
            profiles: profileStoreRef,
            settings: voiceSettings,
            // The user's own similarity slider, not `match`'s default. Someone
            // who tightened it because of false matches should get the tighter
            // threshold everywhere recognition happens, not only live.
            matchThreshold: { [weak liveAI] in
                liveAI?.speakerSimilarityThreshold ?? 0.55
            },
            embed: { url, spans in
                let pythonPath = await MainActor.run { diarSettings.pythonPath }
                var segments: [String: (start: Double, end: Double)] = [:]
                for span in spans { segments[span.rawID] = (start: span.start, end: span.end) }
                return try await SpeakerDiarizer.embedSpeakers(
                    wavURL: url, pythonPath: pythonPath, speakerSegments: segments)
            })
        store.onSpeakerNamed = { [offlineEmbedder] recordingID, rawID, name in
            guard voiceSettings.isConfigured else { return }
            if let observed = voiceSnapshots.observation(forSpeaker: rawID,
                                                         in: recordingID) {
                // Snapshot exists (live or batch) — save immediately.
                profileStoreRef.updateProfile(
                    name: name,
                    embedding: observed.observedCentroid,
                    sampleCount: observed.observedCount
                )
            } else {
                // No observation for this speaker (an old recording, an
                // import, or a batch pass whose extraction hasn't landed).
                // Extract one on demand from their longest segment.
                offlineEmbedder.learnNamedSpeaker(recordingID: recordingID,
                                                  rawID: rawID, name: name)
            }
        }

        // A raw `SPEAKER_NN` whose audio became another speaker's hands its
        // observation over with it. Two things depend on this: the id comes
        // back (`splitSegmentSpeaker` mints the lowest free number) and would
        // otherwise resolve to the previous speaker's voice, and the store
        // has just moved the source's profile contribution to the target, so
        // the target's snapshot has to account for it or a later un-name
        // cannot reverse the whole thing.
        store.onSpeakerIDAbsorbed = { recordingID, sourceRawID, targetRawID in
            voiceSnapshots.absorb(speaker: sourceRawID, into: targetRawID, in: recordingID)
        }

        // Reverse a profile merge when a speaker is un-named or renamed.
        // Looks up the snapshot for what was merged when the speaker was
        // originally named; if available, subtracts that observation from
        // the old profile. If the snapshot has been evicted, the name is
        // still cleared but the profile is left untouched (safe default).
        store.onSpeakerUnnamed = { recordingID, rawID, previousName in
            guard voiceSettings.isConfigured else { return }
            if let observed = voiceSnapshots.observation(forSpeaker: rawID,
                                                         in: recordingID) {
                profileStoreRef.subtractObservation(
                    name: previousName,
                    embedding: observed.observedCentroid,
                    sampleCount: observed.observedCount)
            } else {
                // No observation held: the snapshot was evicted (the LRU holds
                // 20 recordings), or this speaker's was never taken. Leaving
                // the profile alone is the safe direction, but it is not a
                // clean outcome — whatever this speaker contributed when they
                // were named STAYS under `previousName`, and the asymmetry is
                // real: `onSpeakerNamed` can still *add*, through
                // `OfflineVoiceEmbedder.learnNamedSpeaker`, which extracts a
                // fresh observation on demand, while nothing can subtract one
                // that is no longer held. So corrections here degrade to
                // under-correcting, never to removing the wrong thing.
                voiceLog.log("un-name: no snapshot for \(rawID, privacy: .public) — profile keeps this recording's contribution")
            }
        }

        // A pass that produced segments re-keyed every `SPEAKER_NN`, so the
        // service clears `speakerNames` wholesale — and that clear fires no
        // hook, leaving every name's voice-profile contribution with no label
        // left to un-name. This hands those pairs to the matcher wired just
        // below, which runs immediately after it: a name that comes back by
        // voice is then re-attached to the contribution the profile already
        // holds, instead of folding a second observation of the same
        // recording in beside a stranded one (island-io/mila#260).
        svc.onPassClearedSpeakerNames = { [offlineEmbedder] recordingID, previousNames in
            offlineEmbedder.notePassClearedSpeakerNames(previousNames, for: recordingID)
        }

        // Batch voice matching: after any transcription completes, embed
        // each speaker's longest segment and match against stored voice
        // profiles. Uses embedSpeakers (embedding model only, ~0.5s)
        // instead of the full pyannote pipeline (30-60min).
        //
        // It also *invalidates* whatever snapshot the recording held —
        // unconditionally, and that is the point. A pass that reaches this
        // hook re-keyed every `SPEAKER_NN`, so the embeddings held under
        // those ids no longer denote the same voices. See `matchAfterPass`.
        let existingCallback = svc.onTranscriptionCompleted
        svc.onTranscriptionCompleted = { [offlineEmbedder] rec, wasRetranscription in
            existingCallback?(rec, wasRetranscription)
            offlineEmbedder.matchAfterPass(recordingID: rec.id)
        }

        // The summary the callback above starts waits, bounded, for the
        // names this match writes and (when its prompt uses `{{TITLE}}`) for
        // the auto-title job, so neither arrives mid-call and makes it run
        // twice. The match is registered in the same synchronous turn as the
        // summary request, before the summary's task body can run. See
        // `RecordingSummarizer.awaitAutomaticUpdates`.
        summarizer.awaitAutomaticUpdates = { [weak offlineEmbedder, weak coordinator] recordingID, includingTitle in
            var waited = await offlineEmbedder?.awaitMatch(for: recordingID) ?? false
            if includingTitle, await coordinator?.awaitAutoTitle(for: recordingID) ?? false {
                waited = true
            }
            return waited
        }

        // Auto-drop accidental short+empty captures (issue #61). A recording
        // that finishes transcription with no text AND under the user's
        // minimum-duration threshold (Settings ▸ Storage, default 5s, 0 = keep
        // all) is a hotkey misfire / silence clip — permanently drop it so it
        // never spams the list. Reads the live threshold each time so a
        // Settings change takes effect on the next recording without relaunch.
        svc.shouldAutoDropShortEmpty = { [weak storage] duration, transcript in
            storage?.shouldAutoDrop(duration: duration, transcript: transcript) ?? false
        }
        // Late-bind the live-AI dependencies onto `actions` so it can
        // attach summary/items to the saved Recording and skip the
        // rename sheet when Live AI was running.
        actions.llmSettings = llm
        actions.liveAISettings = liveAI
        actions.liveAISession = liveSession
        actions.liveTranscriber = liveTrans
        actions.liveDiarizer = liveDiar
        actions.summarizer = summarizer
        actions.storageSettings = storage
        actions.obsidianSettings = obsidianSettings
        actions.obsidianExporter = obsidian
        actions.speakerNameSuggester = nameSuggester
        // Discard un-exports: the note can already be in the vault by the time
        // the user throws the recording away.
        coordinator.obsidianExporter = obsidian
        actions.liveSidecarWriter = sidecarWriter
        let meetingSettings = MeetingDetectionSettings(managed: managedSettings)
        let detector = MeetingDetector()
        let promptCoordinator = MeetingPromptCoordinator(
            detector: detector,
            settings: meetingSettings,
            actions: actions
        )
        let silentMicPanel = SilentMicrophonePanelCoordinator(session: session, actions: actions)
        // Applies `.milaconfig` files. Given the settings objects it's allowed
        // to mutate; the open event is routed in from `MilaAppDelegate`.
        let configImporter = MilaConfigImporter(
            remote: remoteSettings,
            language: langSettings,
            liveAI: liveAI,
            diarization: diarSettings,
            meetingDetection: meetingSettings,
            managed: managedSettings
        )
        let speakerDirectory = SpeakerDirectory()
        // Imports `.milashare` bundles. Given the store it writes to, the
        // storage cap, and the voice-profile objects the import sheet's
        // per-speaker merge needs; `isRecordingBusy` keeps it from replacing
        // a recording that is mid-transcription.
        let shareImporter = RecordingShareImporter(
            store: store,
            storageSettings: storage,
            profileStore: profileStoreRef,
            voiceRecognition: voiceSettings,
            similarityThreshold: { [weak liveAI] in liveAI?.speakerSimilarityThreshold ?? 0.55 },
            speakerDirectory: speakerDirectory,
            isRecordingBusy: { [weak svc] id in
                guard let svc else { return false }
                return svc.activeRecordingID == id || svc.pendingIDs.contains(id)
            }
        )
        _store = StateObject(wrappedValue: store)
        _storageSettings = StateObject(wrappedValue: storage)
        _modelManager = StateObject(wrappedValue: mgr)
        _transcription = StateObject(wrappedValue: svc)
        _diarizationSettings = StateObject(wrappedValue: diarSettings)
        _remoteTranscriptionSettings = StateObject(wrappedValue: remoteSettings)
        _speechChunkingSettings = StateObject(wrappedValue: speechChunking)
        _session = StateObject(wrappedValue: session)
        _actions = StateObject(wrappedValue: actions)
        _hotkeySettings = StateObject(wrappedValue: hotkeys)
        _languageSettings = StateObject(wrappedValue: langSettings)
        _audioInputSettings = StateObject(wrappedValue: audioSettings)
        _inputLevelMonitor = StateObject(wrappedValue: inputMonitor)
        _llmSettings = StateObject(wrappedValue: llm)
        _postRecording = StateObject(wrappedValue: coordinator)
        _meetingDetectionSettings = StateObject(wrappedValue: meetingSettings)
        _meetingDetector = StateObject(wrappedValue: detector)
        _meetingPrompt = StateObject(wrappedValue: promptCoordinator)
        _silentMicrophonePanel = StateObject(wrappedValue: silentMicPanel)
        _liveAISettings = StateObject(wrappedValue: liveAI)
        _liveTranscriber = StateObject(wrappedValue: liveTrans)
        _liveSpeakerDiarizer = StateObject(wrappedValue: liveDiar)
        _liveAISession = StateObject(wrappedValue: liveSession)
        _recordingSummarizer = StateObject(wrappedValue: summarizer)
        _obsidianVaultSettings = StateObject(wrappedValue: obsidianSettings)
        _mcpAccessSettings = StateObject(wrappedValue: mcpAccess)
        _claudeSetupSettings = StateObject(wrappedValue: claudeSetup)
        _obsidianExporter = StateObject(wrappedValue: obsidian)
        // Voice Memos (iPhone) folder integration. Settings are opt-in and
        // default-off; the importer wires up its FSEvents watcher + initial
        // backfill from its `start()` launch task (below), so constructing
        // it here is cheap (no DB / filesystem work in init).
        let vmSettings = VoiceMemosSettings()
        let vmImporter = VoiceMemosImporter(store: store,
                                            transcription: svc,
                                            settings: vmSettings,
                                            languageSettings: langSettings)
        _voiceMemosSettings = StateObject(wrappedValue: vmSettings)
        _voiceMemosImporter = StateObject(wrappedValue: vmImporter)
        _speakerDirectory = StateObject(wrappedValue: speakerDirectory)
        _speakerIdentitySettings = StateObject(wrappedValue: speakerIdentity)
        _configImporter = StateObject(wrappedValue: configImporter)
        _shareImporter = StateObject(wrappedValue: shareImporter)
        _liveSidecarWriter = StateObject(wrappedValue: sidecarWriter)
        let dictationController = DictationController(store: store,
                                                      transcription: svc,
                                                      hotkeySettings: hotkeys,
                                                      liveTranscriber: dictationTrans)
        dictationController.storageSettings = storage
        _dictation = StateObject(wrappedValue: dictationController)

        // Hand the delegate what its quit, sleep and screen-lock paths stop
        // NOW, not when the main window first appears (`wireDelegate()`, which
        // sets the same objects again). The dictation hotkeys are registered
        // above, so a dictation can start before any window exists, and a
        // quit then skipped `beginShutdown()` and the dictation cancel, and
        // left the Whisper context for `exit()` to tear down (#437). The
        // delegate holds these weakly; the `@StateObject`s above own them.
        // The importers stay with `wireDelegate()`, which drains the opens
        // buffered until the window is up.
        appDelegate.transcription = svc
        appDelegate.session = session
        appDelegate.dictation = dictationController
        appDelegate.modelManager = mgr
        appDelegate.actions = actions

        // Seed the local-model retention BEFORE any `.task` can call
        // `prewarm`. Live transcription needs the weights warm; a batch-only
        // session must not load them at launch. A remote-backend user has no
        // local model to keep either way. Later changes go through
        // `syncLocalModelRetention()` (the `.onChange` modifiers in `body`),
        // which releases a warm model when live transcription is switched
        // off and re-warms when it is switched back on.
        svc.retainsLocalModel = Self.localModelRetentionRequired(
            livePipelineEnabled: liveAI.runsLivePipeline,
            recordingRunsLivePipeline: false,
            recordingActive: false,
            stoppingOrFinalizing: false,
            remoteActive: remoteSettings.isActive)

        #if DEBUG
        // Hand every App-level object to the churn probe by property name,
        // so `AppSceneChurnTests` can say WHICH object re-evaluated this App
        // body too often. `SpeakerDirectory` and `UpdaterViewModel` are built
        // inline above and are not listed; neither publishes during a
        // recording.
        AppSceneChurnProbe.shared.registerAppLevelObjects(
            session: session,
            actions: actions,
            [
                .of("voiceRecognitionSettings", voiceSettings),
                .of("speakerProfileStore", profileStoreRef),
                .of("store", store),
                .of("storageSettings", storage),
                .of("modelManager", mgr),
                .of("transcription", svc),
                .of("diarizationSettings", diarSettings),
                .of("remoteTranscriptionSettings", remoteSettings),
                .of("speechChunkingSettings", speechChunking),
                .of("session", session),
                .of("actions", actions),
                .of("hotkeySettings", hotkeys),
                .of("languageSettings", langSettings),
                .of("audioInputSettings", audioSettings),
                .of("inputLevelMonitor", inputMonitor),
                .of("llmSettings", llm),
                .of("postRecording", coordinator),
                .of("meetingDetectionSettings", meetingSettings),
                .of("meetingDetector", detector),
                .of("meetingPrompt", promptCoordinator),
                .of("silentMicrophonePanel", silentMicPanel),
                .of("liveAISettings", liveAI),
                .of("liveTranscriber", liveTrans),
                .of("liveSpeakerDiarizer", liveDiar),
                .of("liveAISession", liveSession),
                .of("recordingSummarizer", summarizer),
                .of("obsidianVaultSettings", obsidianSettings),
                .of("mcpAccessSettings", mcpAccess),
                .of("claudeSetupSettings", claudeSetup),
                .of("obsidianExporter", obsidian),
                .of("voiceMemosSettings", vmSettings),
                .of("voiceMemosImporter", vmImporter),
                .of("speakerIdentitySettings", speakerIdentity),
                .of("configImporter", configImporter),
                .of("shareImporter", shareImporter),
                .of("liveSidecarWriter", sidecarWriter),
                .of("dictation", dictationController)
            ])
        #endif
    }

    var body: some Scene {
        // Counts this evaluation for `AppSceneChurnTests` (DEBUG only; a
        // no-op call in release). Every `@StateObject` above re-evaluates
        // this body when it publishes, and each evaluation re-diffs every
        // scene below — see `AppSceneChurnProbe` for why that is counted.
        let _ = AppSceneChurnProbe.noteBodyEvaluation()
        WindowGroup("Mila", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(storageSettings)
                .environmentObject(modelManager)
                .environmentObject(transcription)
                .environmentObject(dictation)
                .environmentObject(actions)
                .environmentObject(session)
                // The session's live readouts ride on their own object so a
                // per-buffer meter tick never re-publishes `session` (#280).
                .environmentObject(session.meters)
                .environmentObject(hotkeySettings)
                .environmentObject(languageSettings)
                .environmentObject(audioInputSettings)
                .environmentObject(inputLevelMonitor)
                .environmentObject(inputLevelMonitor.meter)
                .environmentObject(llmSettings)
                .environmentObject(postRecording)
                .environmentObject(diarizationSettings)
                .environmentObject(remoteTranscriptionSettings)
                .environmentObject(speechChunkingSettings)
                .environmentObject(liveAISettings)
                .environmentObject(liveTranscriber)
                .environmentObject(liveSpeakerDiarizer)
                .environmentObject(liveAISession)
                .environmentObject(updater)
                .frame(minWidth: 1000, minHeight: 640)
                .task { ensureDefaultModelsInstalled() }
                .task { prewarmDefaultModel() }
                // Observe the combined decision once: six separate modifiers
                // push this large window expression past Swift's type-check limit.
                // `initial: true` re-syncs whenever this window (re)appears:
                // the app keeps running with the window closed, and a value
                // that changed meanwhile (live transcription toggled in
                // Settings) would otherwise never fire `onChange` again.
                .onChange(of: needsWarmLocalModel, initial: true) { _, _ in
                    syncLocalModelRetention()
                }
                .task { await diarizationSettings.runHealthCheck() }
                .task { await diarizationSettings.runStartupCheckDepsIfNeeded() }
                .task { await diarizationSettings.startAutoBootstrapIfNeeded() }
                .onAppear { wireDelegate() }
                .task { maybeRelocateBundle() }
                .task { await enqueueRecoveredRecordings() }
                .task { startMeetingDetectionIfNeeded() }
                .task { await simulateMeetingEndedIfRequested() }
                .task { await simulateSilentMicrophoneIfRequested() }
                .task {
                    #if DEBUG
                    seedUITestTranscriptIfRequested()
                    #endif
                    startLivePipelineWiringOnce()
                }
                .task { await injectFixtureWavIfRequested() }
                .task { await runFinalizeRegressionIfRequested() }
                .task { recordingSummarizer.backfillIfNeeded() }
                .task { voiceMemosImporter.start() }
                .environmentObject(recordingSummarizer)
                .environmentObject(meetingDetectionSettings)
                .environmentObject(voiceMemosSettings)
                .environmentObject(voiceMemosImporter)
                .environmentObject(speakerDirectory)
                .environmentObject(speakerIdentitySettings)
                .environmentObject(voiceRecognitionSettings)
                .environmentObject(speakerProfileStore)
                .environmentObject(configImporter)
                .sheet(item: Binding(
                    get: { configImporter.pending },
                    set: { if $0 == nil { configImporter.cancel() } }
                )) { pending in
                    MilaConfigConfirmationView(
                        pending: pending,
                        onApply: { configImporter.confirm() },
                        onCancel: { configImporter.cancel() }
                    )
                }
                .alert(
                    "Couldn't import configuration",
                    isPresented: Binding(
                        get: { configImporter.errorMessage != nil },
                        set: { if !$0 { configImporter.errorMessage = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text(configImporter.errorMessage ?? "")
                }
                .environmentObject(shareImporter)
                .sheet(item: Binding(
                    get: { shareImporter.pending },
                    set: { if $0 == nil { shareImporter.cancel() } }
                )) { pending in
                    RecordingShareConfirmationView(
                        importer: shareImporter,
                        pending: pending,
                        onImport: { Task { await shareImporter.confirm() } },
                        onCancel: { shareImporter.cancel() }
                    )
                }
                .alert(
                    "Couldn't import shared recording",
                    isPresented: Binding(
                        get: { shareImporter.errorMessage != nil },
                        set: { if !$0 { shareImporter.errorMessage = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text(shareImporter.errorMessage ?? "")
                }
                .environmentObject(obsidianVaultSettings)
                .environmentObject(mcpAccessSettings)
                .environmentObject(claudeSetupSettings)
                .environmentObject(obsidianExporter)
                // Register ONLY this window with the resident controller:
                // X hides it (keeping the recording and view state alive)
                // instead of destroying it. Settings/panels are untouched.
                .background(MenuBarMainWindowBridge(controller: appDelegate.menuBarWindow))
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                // While the previous ⌘N (or Record click) is still bringing
                // capture up, say so and refuse a second press: the
                // controller drops it anyway, but a greyed "Starting…" item
                // is the only feedback a keyboard user gets that the first
                // press registered (#293). `actions` is a `@StateObject` on
                // this App, so its one-shot `.starting` publish re-evaluates
                // this menu like any other job transition already does.
                Button(actions.isStartingRecording ? "Starting Recording…" : "New Voice Memo") {
                    Task { await actions.toggleVoiceMemo() }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(actions.isStartingRecording)
                Button("Open Audio File…") {
                    Task { await actions.openFiles() }
                }
                .keyboardShortcut("o", modifiers: .command)
                // Separate from "Open Audio File…" on purpose: that path
                // re-transcribes whatever it is given, this one imports a
                // colleague's transcript as-is.
                Button("Import Shared Recording…") {
                    shareImporter.openInteractively()
                }
            }
            CommandMenu("Dictation") {
                Button("English Dictation (\(hotkeySettings.binding(for: .dictateEnglish).displayName))") {
                    Task { await dictation.toggle(action: .dictateEnglish) }
                }
                Button("Hebrew Dictation (\(hotkeySettings.binding(for: .dictateHebrew).displayName))") {
                    Task { await dictation.toggle(action: .dictateHebrew) }
                }
            }
            // Surface the diagnostic-report action under Help so a user
            // with a bug to report can hand off a zip without us asking
            // for ad-hoc Console.app exports or screenshots.
            CommandGroup(after: .help) {
                Button("Save Diagnostic Report…") {
                    Task { await saveDiagnosticReport() }
                }
            }
        }

        // Resident menu-bar control. A leaf scene: it observes the app
        // delegate's model, never re-evaluating this App body on each state
        // change (and never subscribing to progress/meters).
        MenuBarExtra {
            MenuBarMenuView(controller: appDelegate.menuBar)
        } label: {
            MenuBarStatusLabel(controller: appDelegate.menuBar)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView()
                .environmentObject(store)
                .environmentObject(storageSettings)
                .environmentObject(modelManager)
                .environmentObject(hotkeySettings)
                .environmentObject(transcription)
                .environmentObject(audioInputSettings)
                .environmentObject(inputLevelMonitor)
                .environmentObject(inputLevelMonitor.meter)
                .environmentObject(actions)
                .environmentObject(llmSettings)
                .environmentObject(diarizationSettings)
                .environmentObject(remoteTranscriptionSettings)
                .environmentObject(speechChunkingSettings)
                .environmentObject(meetingDetectionSettings)
                .environmentObject(liveAISettings)
                .environmentObject(voiceMemosSettings)
                .environmentObject(voiceMemosImporter)
                .environmentObject(speakerDirectory)
                .environmentObject(speakerIdentitySettings)
                .environmentObject(voiceRecognitionSettings)
                .environmentObject(speakerProfileStore)
                .environmentObject(configImporter)
                .environmentObject(shareImporter)
                // Settings ▸ General shows the Sparkle-backed
                // "Automatically check for updates" toggle, so the Settings
                // scene needs the same single updater instance the main window
                // and the menu command use — never a second one.
                .environmentObject(updater)
                .environmentObject(obsidianVaultSettings)
                .environmentObject(mcpAccessSettings)
                .environmentObject(claudeSetupSettings)
                .environmentObject(obsidianExporter)
                // The live-transcription toggle lives here, and this window
                // can be open while the main window is closed (whose own
                // `onChange` then isn't running). Syncing from both scenes is
                // idempotent: `syncLocalModelRetention` only prewarms on a
                // false → true change of `retainsLocalModel`.
                .onChange(of: needsWarmLocalModel, initial: true) { _, _ in
                    syncLocalModelRetention()
                }
        }
        // Settings used to be pinned to 700×560 by a rigid `.frame` inside
        // `SettingsView`; since #177 it is a resizable sidebar window whose
        // content declares min/ideal/max instead. `.contentSize` is what
        // turns those declarations into the window's own resize limits —
        // without it the window would not honour the minimum and could be
        // dragged narrower than the destinations can lay out in.
        .windowResizability(.contentSize)
    }

    /// Build a diagnostic zip and let the user pick where to save it.
    /// Errors surface through the standard transcription.lastError alert
    /// — there's already plumbing for showing a one-shot error toast,
    /// no need to invent a new error-presentation path for this menu
    /// item.
    private func saveDiagnosticReport() async {
        do {
            _ = try await DiagnosticReporter.saveReportInteractively(
                store: store,
                diarization: diarizationSettings
            )
        } catch {
            transcription.lastError = "Could not build diagnostic report: \(error.localizedDescription)"
        }
    }

    /// One-time per launch: if the bundle is installed at the legacy
    /// IslandWhisper.app path, offer the user a rename-and-relaunch.
    /// See `BundleRelocator` for the why + safety constraints (only
    /// runs against /Applications or ~/Applications, never overwrites
    /// an existing Mila.app at the destination, persists a skip flag
    /// if the user declines).
    private static var didCheckBundleRename = false
    private func maybeRelocateBundle() {
        guard !Self.didCheckBundleRename else { return }
        Self.didCheckBundleRename = true
        BundleRelocator.relocateIfNeeded()
    }

    #if DEBUG
    /// Keep the initial window launch on the ordinary seeded-recording path.
    /// Add the trim fixture once the main content has mounted.
    private func seedUITestTranscriptIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.contains("--ui-test-clean-store"),
              arguments.contains("--ui-test-seed-recording"),
              ProcessInfo.processInfo.environment["MILA_UI_TEST_SEED_TRANSCRIPT_LINES"] == "1",
              store.recordings.count == 1,
              var seed = store.recordings.first,
              seed.audioFileName == "seed.wav",
              seed.segments.isEmpty else { return }
        seed.segments = [
            TranscriptSegment(start: 0, end: 0.5, text: "First seeded transcript line."),
            TranscriptSegment(start: 0.5, end: 1, text: "Second seeded transcript line.")
        ]
        seed.fullText = seed.segments.map(\.text).joined(separator: " ")
        store.update(seed)
    }
    #endif

    private func wireDelegate() {
        appDelegate.transcription = transcription
        appDelegate.session = session
        appDelegate.dictation = dictation
        appDelegate.modelManager = modelManager
        appDelegate.actions = actions
        // Route `.milaconfig` / `.milashare` opens through their importers,
        // and drain any that arrived during a cold launch (before this
        // wiring ran).
        appDelegate.configImporter = configImporter
        appDelegate.shareImporter = shareImporter
        appDelegate.configureMenuBar(actions: actions,
                                     transcription: transcription,
                                     liveAISettings: liveAISettings,
                                     session: session,
                                     postRecording: postRecording,
                                     shareImporter: shareImporter,
                                     configImporter: configImporter,
                                     store: store)
        appDelegate.flushBufferedOpens()
        // Normally already done at launch; a no-op then.
        appDelegate.startScreenLockObserversIfNeeded()
        appDelegate.startWindowChromeObserversIfNeeded()
    }

    /// Start the meeting-detection background poll + bind it to the
    /// user's enabled toggle. Called once from the main `WindowGroup`
    /// `.task` so the work is tied to the app's lifetime rather than
    /// to any single view.
    private func startMeetingDetectionIfNeeded() {
        meetingPrompt.start()
        meetingPrompt.bindEnabledChanges()
    }

    /// CI/UI-test seam for the end-of-meeting STOP prompt. With
    /// `--ui-test-simulate-meeting-ended` present we start a fake
    /// recording (no AVAudioEngine / no real Zoom) and then fire the
    /// detector's `meetingEnded` subject for Zoom, exercising the exact
    /// production path: `MeetingPromptCoordinator.handleMeetingEnd` →
    /// `showStopPanel`. The UI test then asserts the stop prompt
    /// (`meetingStopPrompt.*`) appears. Mirrors the
    /// `--ui-test-inject-fixture-wav=` injection style used elsewhere.
    @MainActor
    private func simulateMeetingEndedIfRequested() async {
        guard CommandLine.arguments.contains("--ui-test-simulate-meeting-ended") else { return }
        // Let `startMeetingDetectionIfNeeded` mount the coordinator's
        // `meetingEnded` subscription before we fire the event.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mila-fake-recording-\(UUID().uuidString).wav")
        await actions.startFakeRecordingForTesting(outputURL: outputURL)
        // Give the fake recording a moment to flip `actions.isRecording`.
        try? await Task.sleep(nanoseconds: 300_000_000)
        if let zoom = MeetingDetector.supportedApps.first {
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("simulate-meeting-ended: firing meetingEnded for \(zoom.displayName, privacy: .public)")
            meetingDetector.meetingEnded.send(zoom)
        }
    }

    /// CI/UI-test seam for the dead-microphone warning (#451). With
    /// `--ui-test-simulate-silent-microphone` present we start a fake
    /// recording and push 6 s of exact zeros through the session's REAL mic
    /// path (`consumeMic`), with the lid reported closed — so the detector,
    /// the diagnosis, the floating panel, the banner and the chip all run as
    /// in production. The only things faked are the microphone and the lid,
    /// neither of which a CI runner has.
    @MainActor
    private func simulateSilentMicrophoneIfRequested() async {
        guard CommandLine.arguments.contains("--ui-test-simulate-silent-microphone") else { return }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mila-fake-recording-\(UUID().uuidString).wav")
        session.lidClosedProvider = { true }
        await actions.startFakeRecordingForTesting(outputURL: outputURL)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let zeros = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000) else { return }
        zeros.frameLength = 8_000
        zeros.floatChannelData?[0].update(repeating: 0, count: 8_000)
        for _ in 0..<12 {
            await session.consumeMic(zeros)
        }
    }

    /// Wire the Live AI pipeline. Observes `RecordingSession.state` and
    /// starts/stops the live transcriber, diarizer, and LLM session
    /// when a recording is in flight + the feature is enabled +
    /// LLM is configured.
    ///
    /// CI E2E injection seam. If `--ui-test-inject-fixture-wav=PATH`
    /// is present, kicks off a fake recording (no AVAudioEngine) and
    /// pumps the WAV's samples through `session.onLiveSamples` at the
    /// real-time 16kHz rate. The rest of the pipeline (VAD →
    /// transcriber → diarizer → LiveAISession) runs exactly as in
    /// production because they all observe `session.state` / get
    /// wired by `wireLiveAIPipeline`'s `.recording` branch.
    ///
    /// Avoids depending on a real microphone or BlackHole (which
    /// doesn't reliably route audio on macos-26 CI runners).
    ///
    /// The injected samples are run through `AdaptiveGainController`
    /// before being handed to `onLiveSamples` so the E2E exercises the
    /// same gain stage that `MicrophoneRecorder` applies on a real
    /// mic. Without this the AGC e2e would be meaningless (the WAV
    /// would reach the live VAD un-boosted regardless of the toggle).
    /// `--ui-test-disable-agc` lets the test inject the raw, un-boosted
    /// signal to verify AGC is what's bridging the gap.
    @MainActor
    private func injectFixtureWavIfRequested() async {
        // The finalize-regression seam reuses `--ui-test-inject-fixture-wav=`
        // but drives its own start/pump/stop cycle through
        // `QuickActionsController`; if both ran they'd both flip
        // `session.state` and fight over the fake recording. Defer entirely
        // to `runFinalizeRegressionIfRequested` when that flag is present.
        guard !CommandLine.arguments.contains("--ui-test-finalize-regression") else { return }
        guard let arg = CommandLine.arguments.first(where: {
            $0.hasPrefix("--ui-test-inject-fixture-wav=")
        }) else { return }
        let wavPath = String(arg.dropFirst("--ui-test-inject-fixture-wav=".count))
        guard FileManager.default.fileExists(atPath: wavPath) else {
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("inject-fixture: WAV missing at \(wavPath, privacy: .public)")
            return
        }
        let agcEnabled = !CommandLine.arguments.contains("--ui-test-disable-agc")
        // Hand wireLiveAIPipeline a moment to mount its $state observer
        // BEFORE we flip session.state — otherwise we'd transition to
        // .recording before there's a listener to react.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let sessionRef = session
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mila-fake-recording-\(UUID().uuidString).wav")
        // Start through QuickActionsController, NOT session directly. Routing
        // via `startFakeRecordingForTesting` sets `activeJob = .recording` so
        // `actions.isRecording` flips true — which is what
        // `ContentView.shouldShowLiveAIRecordingView` keys off to swap Home
        // for `LiveAIRecordingView`. Calling `session.startFakeForTesting`
        // alone only moves `session.state` to `.recording` (enough to wire the
        // live transcriber via `wireLiveAIPipeline`), but leaves `activeJob ==
        // .none`, so the app stays on Home and the `liveTranscript.*` a11y
        // elements never mount — the throughput/AGC E2Es then time out waiting
        // for a `liveTranscript.segment` that exists only in the (background)
        // pipeline, never in the view tree.
        await actions.startFakeRecordingForTesting(outputURL: outputURL)
        // Wait for wireLiveAIPipeline to install onLiveSamples (it
        // does so once the .recording case fires). Poll up to ~3s.
        for _ in 0..<60 {
            if sessionRef.onLiveSamples != nil { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
            .log("inject-fixture: pumping \(wavPath, privacy: .public) agc=\(agcEnabled ? "on" : "off", privacy: .public)")
        await Self.pumpFixtureWAV(path: wavPath, to: sessionRef, agcEnabled: agcEnabled)
    }

    /// CI E2E seam for the "record while the previous recording finalizes"
    /// regression (PR `fix/record-while-finalizing`). Distinct from
    /// `injectFixtureWavIfRequested` — that one pumps a single recording
    /// forever for the throughput/AGC tests; this one is TEST-DRIVEN: the UI
    /// test taps the real Record button to start / stop each recording, and
    /// this seam supplies the audio so a recording produces real live
    /// segments without a mic. It lets the UI test assert that:
    ///
    ///   1. Stop #1 frees the Record button quickly (Phase A is bounded and
    ///      `isFinalizingRecording` clears the moment the live pipeline is
    ///      drained — it is NOT held across the heavy Phase B tail). In the
    ///      buggy pre-PR code the flag was held by a blanket `defer` across
    ///      the whole finalize, so a second Start was blocked until the tail
    ///      finished.
    ///   2. Recording #2 can start and finalize while #1's heavy tail
    ///      (rediarize / SRT / summarize / transcode, or batch enqueue) is
    ///      still settling in the background, and BOTH recordings end up in
    ///      the store with their live transcripts intact (neither clobbers
    ///      the other — the id-keyed `finalizeTasks` ownership model).
    ///
    /// Triggered by `--ui-test-finalize-regression`. The button tap is
    /// routed to `QuickActionsController.startFakeRecordingForTesting`
    /// (which skips AVAudioEngine) by the `toggleRecord` interception. This
    /// task just watches `session.$state`: each time a recording starts it
    /// kicks a ONE-SHOT finite fixture pump so the live transcriber produces
    /// real segments. (The post-record rename sheet is suppressed under the
    /// same flag in `PostRecordingCoordinator.present`, so Home and the
    /// Record button stay reachable for the next tap without any dismiss
    /// dance here.)
    ///
    /// Reuses the same `--ui-test-inject-fixture-wav=` /
    /// `--ui-test-tiny-model-path=` launch args as the throughput test so
    /// the workflow wiring is shared.
    @MainActor
    private func runFinalizeRegressionIfRequested() async {
        guard CommandLine.arguments.contains("--ui-test-finalize-regression") else { return }
        guard let arg = CommandLine.arguments.first(where: {
            $0.hasPrefix("--ui-test-inject-fixture-wav=")
        }) else { return }
        let wavPath = String(arg.dropFirst("--ui-test-inject-fixture-wav=".count))
        guard FileManager.default.fileExists(atPath: wavPath) else {
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("finalize-regression: WAV missing at \(wavPath, privacy: .public)")
            return
        }
        let sessionRef = session
        var pumpTask: Task<Void, Never>?
        // Watch for the test tapping Record (→ .recording) and Stop
        // (→ .stopping → .idle). On each fresh .recording, pump the fixture
        // once so the live transcriber produces real segments.
        for await state in sessionRef.$state.values {
            switch state {
            case .recording:
                guard pumpTask == nil else { break }
                os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                    .log("finalize-regression: .recording — arming one-shot fixture pump")
                pumpTask = Task { @MainActor in
                    // Wait for wireLiveAIPipeline to install onLiveSamples
                    // on the .recording transition before pumping (≤ ~3s).
                    for _ in 0..<60 {
                        if sessionRef.onLiveSamples != nil { break }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    await Self.pumpFixtureWAVOnce(path: wavPath, to: sessionRef, agcEnabled: true)
                }
            case .paused, .stopping:
                break
            case .idle:
                pumpTask?.cancel()
                pumpTask = nil
            }
        }
    }

    /// Like `pumpFixtureWAV` but pumps the fixture exactly ONCE and returns
    /// (no infinite loop). Used by the finalize-regression seam, which needs
    /// each recording to have a finite tail it can stop on. The fixture is
    /// only ~5-10s so a recording's worth of segments lands quickly even on
    /// CI's slow first whisper cold-load.
    private static func pumpFixtureWAVOnce(path: String,
                                           to session: RecordingSession,
                                           agcEnabled: Bool) async {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let (samples, sampleRate) = Self.decodeWAV(data: data) else {
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("finalize-regression: failed to decode WAV at \(path, privacy: .public)")
            return
        }
        let agc = AdaptiveGainController(sampleRate: sampleRate, enabled: agcEnabled)
        let chunkSamples = Int(sampleRate * 0.02)  // 20ms
        let startedAt = Date()
        var pumped = 0
        var pausedFor: TimeInterval = 0
        var offset = 0
        while offset < samples.count {
            if Task.isCancelled { return }
            pausedFor += await Self.waitWhilePaused(session)
            if Task.isCancelled { return }
            let end = min(offset + chunkSamples, samples.count)
            var chunk = Array(samples[offset..<end])
            if agcEnabled {
                chunk = agc.process(chunk)
            }
            session.onLiveSamples?(ArraySlice(chunk))
            offset = end
            pumped += chunk.count
            let elapsedTarget = Double(pumped) / sampleRate
            let elapsedReal = Date().timeIntervalSince(startedAt) - pausedFor
            if elapsedTarget > elapsedReal {
                let napNs = UInt64((elapsedTarget - elapsedReal) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: napNs)
            }
        }
    }

    /// Hold an injection pump while the session is paused, and report how
    /// long the hold lasted.
    ///
    /// The pumps feed `session.onLiveSamples` directly, which sits
    /// DOWNSTREAM of `RecordingSession`'s paused capture gate — so without
    /// this they'd keep pushing fixture audio into the live transcriber
    /// across a pause, and any UI test of pause/resume would be asserting
    /// against behaviour production doesn't have. Returning the paused
    /// duration lets the caller shift its real-time pacing baseline; without
    /// that it would think it had fallen behind and dump the whole paused
    /// span in one un-paced burst on resume.
    private static func waitWhilePaused(_ session: RecordingSession) async -> TimeInterval {
        guard session.state == .paused else { return 0 }
        let began = Date()
        while session.state == .paused, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return Date().timeIntervalSince(began)
    }

    /// Read a 16kHz mono WAV from disk and feed it to
    /// `session.onLiveSamples` in 20ms chunks paced at real-time.
    /// Supports the two WAV variants the fixture generator emits:
    /// 16-bit PCM (afconvert / our concat path) and 32-bit float
    /// (RecordingSession's own output format).
    ///
    /// When `agcEnabled` is true, every chunk passes through a fresh
    /// `AdaptiveGainController` first — mirrors the path a real mic
    /// takes through `MicrophoneRecorder`, which is what makes the
    /// AGC-recovery E2E meaningful for a deliberately quiet fixture.
    private static func pumpFixtureWAV(path: String,
                                       to session: RecordingSession,
                                       agcEnabled: Bool) async {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        // Locate the "data" chunk — afconvert emits a standard
        // RIFF/WAVE so the data chunk starts at byte 44 in practice,
        // but parsing it lets us tolerate fmt chunks of different
        // sizes (e.g. with an `fact` chunk for float WAVs).
        guard let (samples, sampleRate) = Self.decodeWAV(data: data) else {
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("inject-fixture: failed to decode WAV at \(path, privacy: .public)")
            return
        }
        // Match MicrophoneRecorder: one controller for the lifetime of
        // the (fake) recording, so attack/release smoothing accumulates
        // across chunks. `enabled=false` makes it a bit-for-bit
        // passthrough — exactly what the negative AGC test wants.
        let agc = AdaptiveGainController(sampleRate: sampleRate, enabled: agcEnabled)
        let chunkSamples = Int(sampleRate * 0.02)  // 20ms
        let startedAt = Date()
        var pumped = 0
        var pausedFor: TimeInterval = 0
        // Loop the fixture indefinitely — the test runs for ~2 min but
        // our generated fixture is only ~70s. Without looping, segments
        // plateau halfway through the test and the "no 30s stall"
        // assertion would trip on what's actually just "audio ran out".
        // Real conversations don't stop after 70s either.
        while !Task.isCancelled {
            var offset = 0
            while offset < samples.count {
                if Task.isCancelled { return }
                // Mirror the production capture gate — see `waitWhilePaused`.
                pausedFor += await Self.waitWhilePaused(session)
                if Task.isCancelled { return }
                let end = min(offset + chunkSamples, samples.count)
                // Copy out the chunk so we can mutate it in place
                // through AGC without touching the source array.
                var chunk = Array(samples[offset..<end])
                if agcEnabled {
                    chunk = agc.process(chunk)
                }
                session.onLiveSamples?(ArraySlice(chunk))
                offset = end
                pumped += chunk.count
                // Pace ourselves: stay one chunk's worth ahead of wall
                // clock so VAD / whisper run at real-time speed. The paused
                // span doesn't count as wall clock we've fallen behind.
                let elapsedTarget = Double(pumped) / sampleRate
                let elapsedReal = Date().timeIntervalSince(startedAt) - pausedFor
                if elapsedTarget > elapsedReal {
                    let napNs = UInt64((elapsedTarget - elapsedReal) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: napNs)
                }
            }
            os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                .log("inject-fixture: looping, pumped=\(pumped, privacy: .public) samples so far gain=\(agc.currentGain, privacy: .public)")
        }
    }

    /// Minimal RIFF/WAVE decoder. Returns mono Float32 samples in
    /// [-1, 1] + the sample rate, or nil on parse failure. Handles
    /// both 16-bit PCM and 32-bit float; collapses stereo to mono.
    private static func decodeWAV(data: Data) -> (samples: [Float], sampleRate: Double)? {
        guard data.count > 44 else { return nil }
        guard data.prefix(4) == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8) else { return nil }
        var idx = 12
        var fmtTag: UInt16 = 0
        var channels: UInt16 = 1
        var sampleRate: UInt32 = 16_000
        var bitsPerSample: UInt16 = 16
        var dataStart = -1
        var dataLen = 0
        while idx + 8 <= data.count {
            let id = String(data: data[idx..<idx+4], encoding: .ascii) ?? ""
            let size = Int(data[idx+4..<idx+8].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
            let payloadStart = idx + 8
            switch id {
            case "fmt ":
                fmtTag = data[payloadStart..<payloadStart+2].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
                channels = data[payloadStart+2..<payloadStart+4].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
                sampleRate = data[payloadStart+4..<payloadStart+8].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                bitsPerSample = data[payloadStart+14..<payloadStart+16].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
            case "data":
                dataStart = payloadStart
                dataLen = size
            default:
                break
            }
            idx = payloadStart + size
            if dataStart >= 0 { break }
        }
        guard dataStart >= 0, dataStart + dataLen <= data.count else { return nil }
        let payload = data[dataStart..<dataStart+dataLen]
        var samples: [Float] = []
        if fmtTag == 1 && bitsPerSample == 16 {
            // 16-bit PCM
            let count = dataLen / 2
            samples.reserveCapacity(count / Int(channels))
            payload.withUnsafeBytes { raw in
                let i16 = raw.bindMemory(to: Int16.self)
                if channels == 1 {
                    for i in 0..<count {
                        samples.append(Float(i16[i]) / 32768.0)
                    }
                } else {
                    let frames = count / Int(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<Int(channels) {
                            sum += Float(i16[f * Int(channels) + c]) / 32768.0
                        }
                        samples.append(sum / Float(channels))
                    }
                }
            }
        } else if fmtTag == 3 && bitsPerSample == 32 {
            // 32-bit float
            let count = dataLen / 4
            samples.reserveCapacity(count / Int(channels))
            payload.withUnsafeBytes { raw in
                let f32 = raw.bindMemory(to: Float.self)
                if channels == 1 {
                    for i in 0..<count {
                        samples.append(f32[i])
                    }
                } else {
                    let frames = count / Int(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<Int(channels) {
                            sum += f32[f * Int(channels) + c]
                        }
                        samples.append(sum / Float(channels))
                    }
                }
            }
        } else {
            return nil
        }
        return (samples, Double(sampleRate))
    }

    /// Start `wireLiveAIPipeline` exactly once, for the life of the app.
    ///
    /// It used to run as the main window's own `.task`, which SwiftUI cancels
    /// when that window closes — and Mila keeps running and recording with its
    /// window closed (menu bar, hotkey, meeting prompt). With the observer gone
    /// nothing armed the live transcriber for the next recording, while
    /// `session.onLiveSamples` could still point at it: the next windowless
    /// meeting was saved from whatever the transcriber held — in builds before
    /// #317 an earlier meeting's whole transcript, copied into every later
    /// recording until relaunch; since then at most the last ~30 s of the
    /// buffer, saved as final. Reopening the window started a SECOND copy whose
    /// first `.recording` event called `transcriber.start()` mid-recording and
    /// wiped the live transcript so far, and every extra window added another.
    ///
    /// So the window's `.task` only kicks it off; the loop runs in an
    /// unstructured task the delegate holds, which a closing window does not
    /// cancel and a reopening one does not duplicate.
    @MainActor
    private func startLivePipelineWiringOnce() {
        guard appDelegate.livePipelineWiring == nil else { return }
        appDelegate.livePipelineWiring = Task { @MainActor in
            await wireLiveAIPipeline()
        }
    }

    /// MilaApp is a struct so we can't `[weak self]` here — but every
    /// dependency is a `@StateObject` (reference type), which is what
    /// the closures actually need. Captured directly by reference.
    ///
    /// Runs for the life of the app — start it only through
    /// `startLivePipelineWiringOnce()`.
    @MainActor
    private func wireLiveAIPipeline() async {
        let transcriber = liveTranscriber
        let diarizer = liveSpeakerDiarizer
        let aiSession = liveAISession
        let aiSettings = liveAISettings
        let llmSettingsRef = llmSettings
        let diarSettings = diarizationSettings
        let langSettings = languageSettings
        let sessionRef = session
        // `actions` captured weakly so the .idle handler can read
        // its `isFinalizingRecording` flag to decide whether the
        // drain belongs here (sleep/lock/quit path) or to
        // `stopRecording` (Stop-button path).
        let actionsRef: QuickActionsController? = actions
        let sidecarWriter = liveSidecarWriter

        var feedTask: Task<Void, Never>?
        var aiEnabledCancellable: AnyCancellable?

        // Neural-VAD gate, loaded lazily once and reused across
        // recordings (this loop is long-lived). The bundled Silero
        // model is ~0.9 MB; load it the first time a recording opts in
        // and cache the result. `loadAttempted` keeps a failed load
        // (missing/corrupt model) from retrying every recording — on
        // failure we simply run without the gate (today's behaviour).
        var sileroVAD: SileroVAD?
        var sileroVADLoadAttempted = false

        // Hardware gate: re-checked PER-RECORDING (not at function
        // level) so the user can toggle `forceLiveAIOnLowEndHardware`
        // mid-session and have the next recording pick up the change.
        // The old function-level early-return meant flipping the
        // override required an app relaunch (flagged by Cursor on
        // baeeb8c: "wireLiveAIPipeline runs once at launch and returns
        // immediately when isLiveAIAvailable is false. Toggling
        // forceLiveAIOnLowEndHardware updates isLiveAIAvailable but
        // never starts the session observer").
        //
        // The state observer below runs forever now; the `.recording`
        // branch is where we gate — on the per-recording decision
        // `QuickActionsController.recordingRunsLivePipeline`, which folds in
        // both this hardware gate and the user's "Transcribe while
        // recording" setting.

        // Epoch of the capture this observer has already seen a `.recording`
        // for. `nil` until the first recording.
        var wiredCaptureEpoch: Int?
        // Epoch of the capture whose live pipeline was actually WIRED (the
        // `wireCapture` body ran for it). What the `.idle` teardown keys on:
        // a capture that never got the live pipeline — it started during the
        // previous recording's drain and ended before the hand-over — owns
        // none of the singletons, so tearing them down would cut into the
        // drain that does.
        var liveWiredEpoch: Int?
        // A capture that started during the previous recording's drain
        // (issue #356): its epoch, and the live audio held for it until the
        // drain releases the live pipeline.
        var deferredWireEpoch: Int?
        var deferredHold: LiveSampleHold?

        /// Wire the live pipeline to the capture now in progress, then replay
        /// any audio held for it while the previous recording's drain owned
        /// the pipeline. Synchronous — no suspension point anywhere in it —
        /// so the held audio reaches the transcriber before any newly
        /// captured sample can, in order, and the VAD's sample clock (which
        /// dates every utterance) starts at the recording's true zero.
        func wireCapture(replaying held: LiveSampleHold?) {
            liveWiredEpoch = sessionRef.captureEpoch
            // Decided once, at record start, by the controller (see
            // `recordingRunsLivePipeline`) — re-reading the settings here
            // could disagree with the recording view, which keys on the
            // same decision. The fallback only covers a host with no
            // controller.
            let runsLive = actionsRef?.recordingRunsLivePipeline ?? aiSettings.runsLivePipeline
            guard runsLive else {
                // No live pipeline for this recording: the hardware is
                // below the Live AI bar with no override, or the user
                // switched off "Transcribe while recording" to keep the
                // CPU free during the call. Recording still runs via
                // RecordingSession; QuickActionsController enqueues a
                // post-record transcribe on stop. We just skip the live
                // pipeline setup.
                //
                // BUT: clear the transcriber's `segments` and the
                // diarizer's pool first. Without this, a stale live
                // transcript from a previous recording would still be
                // sitting in memory; `stopRecording` would snapshot it
                // onto the new recording and could mark it `.completed`
                // without ever running batch transcription. Cursor
                // flagged on 62e1c3b. (`stop()` alone does NOT clear
                // `segments` — that is `reset()`. The controller already
                // did this at record start; repeating it is harmless.)
                transcriber.reset()
                // `stop()` too: a drain that handed over to this recording
                // may have kept the diarizer daemon warm for it
                // (`retireLiveDiarizerAfterDrain`), and a recording with
                // no live pipeline must not leave ~1 GB of pyannote idling.
                diarizer.stop()
                diarizer.reset()
                sessionRef.onLiveSamples = nil
                // Also clear LiveAISession so its rolling `summary`
                // and `actionItems` from a previous override-enabled
                // recording don't leak onto this gated capture.
                // `stopRecording` reads aiSession.summary /
                // actionItems unconditionally; without this reset,
                // a previous Live AI session's output would attach
                // to a recording that never ran the LLM loop.
                // Cursor flagged on c95d2bb.
                aiSession.cancel()
                // Still surface the recording to external pollers
                // (mila-mcp): they get an honest "recording, but no
                // live text" status instead of silence.
                sidecarWriter.begin(title: nil, source: nil, liveAvailable: false)
                os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                    .log("wireLiveAIPipeline: .recording skipped — live pipeline off for this recording (hardwareAllows=\(aiSettings.isLiveAIAvailable, privacy: .public) transcribeWhileRecording=\(aiSettings.transcribeWhileRecording, privacy: .public) model=\(aiSettings.capabilities.marketingName, privacy: .public))")
                return
            }
            // Open the live-transcript sidecar for this recording so
            // external tools (mila-mcp) can follow the meeting; the
            // feed loop below streams content into it.
            sidecarWriter.begin(title: nil, source: nil, liveAvailable: true)
            // Live transcription runs on every recording — it's how
            // the recording UI shows the live transcript pane even
            // when AI mode is off. Apply the user's tick-interval
            // setting before start() so the running loop picks it
            // up (default 5s, settable in Settings → AI Features).
            transcriber.chunkSeconds = aiSettings.chunkSeconds
            transcriber.useVAD = aiSettings.useVAD
            // Attach the neural-VAD speech gate (drops noise-only
            // utterances before whisper). Only meaningful on the VAD
            // path; the fixed-timer path has no per-utterance gate.
            if aiSettings.useNeuralVAD && aiSettings.useVAD {
                if !sileroVADLoadAttempted {
                    sileroVADLoadAttempted = true
                    if let vadPath = Bundle.main.path(forResource: "ggml-silero-v5.1.2", ofType: "bin") {
                        sileroVAD = try? SileroVAD(modelPath: vadPath)
                    }
                    if sileroVAD == nil {
                        os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                            .error("Neural VAD enabled but Silero model failed to load — running without the gate")
                    }
                }
                transcriber.speechGate = sileroVAD
            } else {
                transcriber.speechGate = nil
            }
            // Wire each VAD-bounded utterance into the speaker
            // diarizer. Without this, diarizer.process is never
            // called, intervals stays empty, and segments never
            // get a speaker label.
            transcriber.onUtteranceCaptured = { [weak diarizer] samples, start, end in
                // Use `submit` (chained, trackable) rather than a
                // detached task — at end-of-recording we need to
                // `awaitPending()` so the final utterance's
                // speaker label is attached before the transcript
                // is saved.
                diarizer?.submit(samples: samples, startSeconds: start, endSeconds: end)
            }
            transcriber.start(language: langSettings.current.rawValue)
            print("wireLiveAIPipeline: .recording — installing onLiveSamples → liveTranscriber.ingest")
            sessionRef.onLiveSamples = { [weak transcriber] samples in
                // The callback is invoked synchronously from
                // RecordingSession.write (already @MainActor), so we
                // can ingest directly without spawning a Task —
                // hopping through a detached Task here was dropping
                // the ArraySlice on some Swift-concurrency edge.
                transcriber?.ingest(samples)
            }
            // NOTE: the Live AI session is reset deterministically at
            // record-start in QuickActionsController (`liveAISession?.start()`),
            // NOT here. Driving the reset off this async `.recording`
            // observer risked the transition being coalesced under load,
            // leaving the previous recording's session live so its first
            // tick `--resume`d the prior meeting → cross-recording bleed.
            // By the time this runs, the session has already been freshly
            // started for this recording.
            diarizer.reset()
            // Seed the embedding pool with known voices only when the
            // user opted in. `seedEntries()` refuses on its own too, and
            // while off it has nothing to hand over regardless (the
            // profiles file is never loaded) — three independent reasons
            // an opted-out recording starts from a blank pool.
            if voiceRecognitionSettings.isConfigured {
                diarizer.seedPool(with: speakerProfileStore.seedEntries())
            }
            diarizer.similarityThreshold = aiSettings.speakerSimilarityThreshold
            // Detach the diarizer start so a quick stop-after-start
            // doesn't block the state observer on pyannote cold-init.
            // The session token (claimed synchronously HERE) lets a
            // stop() that lands before/while the detached body runs
            // supersede it — otherwise a fast start→stop recording
            // booted the ~1 GB daemon after the recording ended and
            // left it idling.
            let diarSession = diarizer.beginSession()
            Task.detached(priority: .userInitiated) { [diarizer, diarSettings] in
                await diarizer.start(diarization: diarSettings, session: diarSession)
            }
            // Watch for off→on transitions on the Live AI toggle.
            // The feed loop only kicks when new segments land, so
            // a user who toggles Live AI on mid-recording would
            // otherwise wait up to one chunk before the LLM sees
            // anything. Mirror the feed-loop's gate here so an
            // immediate feed runs the moment the toggle flips.
            aiEnabledCancellable?.cancel()
            aiEnabledCancellable = aiSettings.enabledPublisher
                .dropFirst()
                .filter { $0 }
                .sink { [weak transcriber, weak aiSession] _ in
                    guard llmSettingsRef.isConfigured else { return }
                    if let text = transcriber?.formattedTranscript, !text.isEmpty {
                        // User just flipped Live AI on — bypass the
                        // min-interval floor for instant feedback.
                        aiSession?.feed(transcript: text, immediate: true)
                    }
                }

            feedTask?.cancel()
            feedTask = Task { @MainActor [weak transcriber, weak diarizer, weak aiSession, weak sidecarWriter, aiSettings, llmSettingsRef] in
                var lastFed = ""
                // Mirrors `LiveTranscriber.deletionCount`, which resets to
                // 0 in `start()` — and this task is rebuilt per recording,
                // so both sides start from 0 together.
                var lastDeletionCount = 0
                guard let transcriber else { return }
                for await _ in transcriber.$segments.values {
                    if Task.isCancelled { break }
                    // Recompute each tick — Live AI is whatever
                    // the toggle currently says. Recording started
                    // with it off + flipped on → ticks fire from
                    // now on. Recording started with it on +
                    // flipped off → ticks stop; the LLM session
                    // preserves whatever it has produced so far.
                    let aiActive = aiSettings.enabled && llmSettingsRef.isConfigured
                        && !llmSettingsRef.liveAIDisabledByRemoteOpenAI
                    // Speaker labels are a transcription feature,
                    // not an LLM feature — apply them whenever the
                    // diarizer has produced intervals, regardless
                    // of whether the user has the LLM CLI
                    // configured.
                    if let diarizer {
                        transcriber.applySpeakerLabels(diarizer.intervals)
                    }
                    // Mirror the tick to the on-disk live sidecar
                    // (throttled + deduped inside the writer).
                    let liveSegments = transcriber.segments.map {
                        TranscriptSegment(start: $0.startSeconds, end: $0.endSeconds,
                                          text: $0.text, speaker: $0.speaker)
                    }
                    sidecarWriter?.update(segments: liveSegments,
                                          speakerNames: transcriber.speakerNames)
                    // A per-line delete removes text the LLM session may
                    // already have been sent, and every tick after the
                    // first is `claude --resume`, which carries the whole
                    // earlier conversation — so the session has to be
                    // ABANDONED, not merely re-prompted (issue #239).
                    //
                    // Checked outside the `aiActive` gate on purpose: a
                    // deletion made while Live AI is toggled off must still
                    // invalidate the session that produced the summary the
                    // user is looking at, because toggling back on resumes
                    // that same conversation.
                    let deletions = transcriber.deletionCount
                    if deletions != lastDeletionCount {
                        lastDeletionCount = deletions
                        aiSession?.noteTranscriptEdited()
                    }
                    if aiActive {
                        let text = transcriber.formattedTranscript
                        // Deliberately no `!text.isEmpty` guard. `lastFed`
                        // starts empty too, so the only way to reach
                        // `feed("")` is a transition from non-empty to
                        // empty — the user deleting the last remaining
                        // line. That has to land, or `latestTranscript`
                        // keeps the pre-deletion text and the stop-time
                        // final tick summarises what was just removed.
                        // Past that point it costs nothing: `scheduleKick`
                        // returns early on an empty transcript.
                        if text != lastFed {
                            lastFed = text
                            aiSession?.feed(transcript: text)
                        }
                    }
                }
            }
            if let held {
                os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                    .log("wireLiveAIPipeline: replaying \(held.sampleCount, privacy: .public) live samples held during the previous recording's drain")
                held.replay(into: transcriber)
            }
        }

        // State changes and the end of a drain, as ONE ordered, buffered
        // stream. Two reasons it is not `sessionRef.$state.values`:
        //  * that drops values published while this loop is busy, and a
        //    dropped state is a capture left unwired or a teardown missed;
        //  * a capture that starts during the previous recording's drain is
        //    wired when that drain ends (`isFinalizingRecording` clearing),
        //    which is not a session state at all. Waiting for it INSIDE the
        //    loop would stop the loop observing the session meanwhile — so
        //    it arrives here as an event instead, in order with the rest.
        // `@Published` emits on willSet, so a `.drainReleased` event is
        // processed only after the flag's `didSet` (`releaseLivePipeline()`:
        // singletons cleared, Live AI session started) has run.
        enum PipelineEvent {
            case state(RecordingSession.State)
            case drainReleased
        }
        let (events, eventSink) = AsyncStream.makeStream(of: PipelineEvent.self)
        let stateSubscription = sessionRef.$state.sink { eventSink.yield(.state($0)) }
        let drainSubscription = actionsRef?.$isFinalizingRecording
            .dropFirst()
            .filter { !$0 }
            .sink { _ in eventSink.yield(.drainReleased) }

        for await event in events {
            let state: RecordingSession.State
            switch event {
            case .drainReleased:
                guard let epoch = deferredWireEpoch else { continue }
                // Another drain already holds the pipeline again; its own
                // release will bring us back here.
                if actionsRef?.isFinalizingRecording == true { continue }
                let held = deferredHold
                deferredWireEpoch = nil
                deferredHold = nil
                // Wire only the capture the audio was held for, and only if
                // it is still running. One that ended first was stopped
                // without the live pipeline (`stopRecording` saw
                // `isAwaitingLivePipeline`) and is batch-transcribed.
                let capturing = sessionRef.state == .recording || sessionRef.state == .paused
                guard capturing, epoch == sessionRef.captureEpoch else {
                    if sessionRef.state == .idle { sessionRef.onLiveSamples = nil }
                    os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                        .log("wireLiveAIPipeline: held capture ended before the live pipeline was released — not wiring it")
                    continue
                }
                wireCapture(replaying: held)
                continue
            case .state(let newState):
                state = newState
            }
            switch state {
            case .recording:
                // `.recording` is published twice per recording that gets
                // paused: once at start, once on resume. Only the first is a
                // new recording — re-running the setup below on a resume
                // would call `transcriber.start()`, which resets `segments` /
                // `fullText` and wipes the entire transcript the user has
                // been reading. Keyed on the session's capture epoch, which
                // only moves on a real `start()`.
                if wiredCaptureEpoch == sessionRef.captureEpoch { break }
                // Events are buffered, so this one can be processed after the
                // capture it announced has already stopped (a very fast
                // start → stop). Wiring then would begin a sidecar and boot a
                // diarizer daemon for a recording that is over.
                guard sessionRef.state == .recording || sessionRef.state == .paused else { break }
                wiredCaptureEpoch = sessionRef.captureEpoch
                // Recording started while the PREVIOUS recording's Stop is
                // still draining the live pipeline (issue #356 — a new
                // recording no longer waits for that drain). The transcriber,
                // diarizer, Live AI session and sidecar all still belong to
                // the drain, which is reading them to save the last meeting:
                // wiring them now would reset that meeting's transcript under
                // it. Hold this recording's live audio instead; the
                // `.drainReleased` event wires it and replays the hold.
                // Capture itself is not waiting — the WAV gets every sample.
                if actionsRef?.isFinalizingRecording == true {
                    let hold = LiveSampleHold()
                    sessionRef.onLiveSamples = { samples in hold.append(samples) }
                    deferredHold = hold
                    deferredWireEpoch = sessionRef.captureEpoch
                    os.Logger(subsystem: "io.island.whisper.IslandWhisper", category: "MilaApp")
                        .log("wireLiveAIPipeline: .recording — previous recording still draining; holding live audio until it releases the live pipeline")
                    break
                }
                wireCapture(replaying: nil)
            case .paused:
                // A pause suspends capture but keeps the whole live
                // pipeline intact — RecordingSession simply drops incoming
                // audio while paused, so the transcriber / diarizer / feed
                // loop just see a gap and pick back up on resume. No
                // teardown (that only happens on `.idle`).
                //
                // A capture still waiting for the hand-over has no
                // transcriber to mark the pause in (`pauseRecording` skips
                // `pauseBoundary()` for it), so the hold records it and the
                // replay closes the utterance there instead.
                deferredHold?.markPause()
            case .stopping:
                // Don't tear down yet — RecordingSession.stop() still
                // flushes the buffered system-audio tail during
                // `.stopping`, calling write() (and onLiveSamples) one or
                // two more times. We need `onLiveSamples` and the
                // transcriber to remain live so the last chunk lands in the
                // live pane and produces a final Live AI update. Cleanup
                // happens when state lands at `.idle`.
                break
            case .idle:
                // A capture that ended while still waiting for the hand-over
                // (`.drainReleased` handles the case where the release comes
                // first): drop its hold, nothing to wire any more.
                deferredWireEpoch = nil
                deferredHold = nil
                feedTask?.cancel()
                feedTask = nil
                aiEnabledCancellable?.cancel()
                aiEnabledCancellable = nil
                // Coordination with QuickActionsController.stopRecording:
                // when the user hits the Stop button, stopRecording
                // sets `isFinalizingRecording = true` and runs an
                // inline drain (transcribeNow + LLM feed +
                // diarizer.awaitPending + applySpeakerLabels) so it
                // can snapshot final state, write the saved
                // Recording, and only THEN tear down the live
                // pipelines. If we ran the drain here too, the two
                // paths would race — `transcriber.stop()` could fire
                // before stopRecording reads `liveTranscriber?.
                // segments`, wiping the snapshot to empty.
                //
                // So: when stopRecording owns the lifecycle, this
                // handler does only session-level cleanup (clear
                // onLiveSamples). When stopRecording is NOT the
                // trigger — sleep / lock-screen / app-quit /
                // cancelAll — we run the full drain here so the
                // tail doesn't get lost.
                //
                // And only for a capture this observer actually wired: one
                // that never got the live pipeline (it started during the
                // previous recording's drain) owns none of the singletons,
                // and that drain may still be reading them.
                let stopRecordingOwnsFinalize = actionsRef?.isFinalizingRecording == true
                let endedCaptureWasWired = liveWiredEpoch == sessionRef.captureEpoch
                liveWiredEpoch = nil
                if endedCaptureWasWired && !stopRecordingOwnsFinalize {
                    // Force one last whisper pass on whatever's in
                    // the buffer so the tail of the meeting (up to
                    // ~chunkSeconds since the previous tick) makes
                    // it into the live pane and the saved Live AI
                    // snapshot.
                    await transcriber.transcribeNow()
                    // Same idea for the LLM: if new segments just
                    // landed and Live AI is on, push one final feed.
                    if aiSettings.enabled && llmSettingsRef.isConfigured {
                        let text = transcriber.formattedTranscript
                        if !text.isEmpty {
                            // Final teardown flush — bypass the floor so
                            // the saved snapshot covers up to stop.
                            aiSession.feed(transcript: text, immediate: true)
                        }
                    }
                    _ = transcriber.stop()
                    // Drain the diarizer's chained background work
                    // BEFORE killing the daemon. The daemon stays
                    // alive until every queued embed has landed; if
                    // we stop()'d first, pending continuations would
                    // resume with `error: "stopped"` and the final
                    // utterance would lose its speaker label.
                    await diarizer.awaitPending()
                    diarizer.stop()
                    // This branch owns the whole teardown, so kill the Live
                    // AI session with the rest of it: otherwise a tick
                    // deferred by the min-interval floor can still wake and
                    // spawn a `claude` child while the app is tearing down
                    // AVAudioEngine (CodeRabbit on #113). Safe to clear
                    // `summary` / `actionItems` here — the paths that
                    // reach this branch are `cancelAll()` at app
                    // termination, which by design does NOT flush a WAV or
                    // assemble a Recording (the orphan WAV is recovered on
                    // next launch instead), and a start abandoned by sleep /
                    // lock while it was still `.starting` (#321), which
                    // discards its WAV — so there is no snapshot to protect.
                    // The abandoned start keeps `activeJob` at `.starting`
                    // until this drain has cleared `onLiveSamples`, so it
                    // cannot overlap the next recording's start. Sleep and
                    // screen-lock of an ACTIVE recording both route through
                    // `stopRecording`, which owns finalize and cancels the
                    // session itself once its snapshot is stored.
                    aiSession.cancel()
                    // Close the live sidecar with no handoff id — this
                    // teardown path (sleep/lock/quit/cancelAll) has no
                    // saved Recording yet; the Stop-button path closes
                    // it from stopRecording with the real id instead.
                    sidecarWriter.finish(recordingID: nil)
                }
                // Note: no aiSession.cancel() out here, outside the branch
                // above — this handler fires during `session.stop()`,
                // BEFORE QuickActionsController has read .summary /
                // .actionItems for the saved Recording, and `cancel()`
                // clears both. When `stopRecording` owns finalize it
                // cancels the session itself, after its snapshot is
                // safely in the store; it's the only path that knows
                // when that is.
                sessionRef.onLiveSamples = nil
            }
        }
        withExtendedLifetime((stateSubscription, drainSubscription)) {}
    }

    /// Recovery decision for one recording left over from a previous
    /// session, factored out of `enqueueRecoveredRecordings` so the launch
    /// sweep is unit-testable without the App/SwiftUI lifecycle.
    enum RecoveryAction: Equatable {
        case reenqueue    // hand back to the transcription worker
        case markFailed   // audio is gone — stop the row from retrying
        case leaveAlone   // terminal / already settled
    }

    /// `.running` (died mid-transcription) and `.pending` (queued but never
    /// started) are both mid-flight leftovers the fresh worker won't resume
    /// on its own: re-enqueue when the `.wav` survives, else `.failed`.
    /// `.completed` / `.failed` are terminal and left untouched.
    static func recoveryAction(status: TranscriptionStatus, wavExists: Bool) -> RecoveryAction {
        switch status {
        case .running, .pending:
            return wavExists ? .reenqueue : .markFailed
        case .completed, .failed:
            return .leaveAlone
        }
    }

    /// Crash-recovery sweep + stale-status cleanup. Two things happen
    /// here at launch:
    ///   1. Any recording left mid-flight from a previous session is
    ///      re-enqueued — both `.running` (the app died while whisper was
    ///      mid-transcription OR the stop-time live-drain in
    ///      `QuickActionsController` was still in flight) and `.pending`
    ///      (queued but never started before the app quit). The worker on
    ///      this fresh process boots with an empty queue and won't touch
    ///      either unless we hand it back, so a `.pending` row would
    ///      otherwise sit in the Queue forever showing "Queued" and a
    ///      `.running` row would never advance. `.running` is first reset to
    ///      `.pending`; both are re-enqueued provided the `.wav` is still on
    ///      disk. If the WAV is gone we fall back to `.failed` so the row
    ///      doesn't loop forever trying to read a missing file.
    ///   2. Orphan .wav files re-attached by RecordingStore as
    ///      `.pending` are enqueued for transcription so the user
    ///      gets a usable transcript on the next launch without
    ///      having to do anything.
    /// The silent-/short-audio rejection inside TranscriptionService
    /// no longer pops a modal alert; the recording is just marked
    /// `.failed` in the list so empty orphans don't nag the user at
    /// launch.
    private func enqueueRecoveredRecordings() async {
        // 1. Resurrect stale mid-flight recordings. The current process
        //    hasn't started its worker loop yet, so anything still flagged
        //    `.running` (died mid-transcription) or `.pending` (queued but
        //    never started) is a leftover the new worker won't resume on its
        //    own. `enqueue` is idempotent, so a row also re-attached as a
        //    recovered orphan in step 2 is still enqueued at most once.
        let fm = FileManager.default
        // Collect the status changes and re-enqueues, then persist once at the
        // end. `store.update(_:)` rewrites the whole recordings file per call,
        // so a large synced library (dozens of stale `.pending` rows) would
        // otherwise fire a burst of synchronous full-file writes on launch.
        var statusChanged: [Recording] = []
        var toEnqueue: [Recording] = []
        for recording in store.recordings
        where recording.status == .running || recording.status == .pending {
            let wavURL = store.audioURL(for: recording)
            var fixed = recording
            switch Self.recoveryAction(status: recording.status,
                                       wavExists: fm.fileExists(atPath: wavURL.path)) {
            case .reenqueue:
                // Audio still on disk: re-queue for a fresh batch run rather
                // than stranding the row at `.failed` (no self-serve recovery
                // path). `.running` is reset to `.pending`; an already
                // `.pending` row is re-enqueued as-is.
                // A crash skips AVAudioFile.close(), so the WAV header still
                // advertises 0 audio frames — the transcription reader would
                // see an empty file. Rewrite the size fields from the physical
                // length first so the recovered run actually gets the audio.
                // Off the main actor: the repair is blocking file I/O, and in
                // an iCloud-backed recordings folder opening a dataless `.wav`
                // can stall for seconds. Awaited here, so the file is repaired
                // before this row reaches `toEnqueue` (and the `enqueue` pass
                // below).
                await WAVHeaderRepair.repairInBackground(at: wavURL)
                if fixed.status != .pending {
                    fixed.status = .pending
                    statusChanged.append(fixed)
                }
                // `audioFileName` is derived from the recording's TITLE
                // (`RecordingStore.freshAudioURL(suggestedName:)`), so logging
                // it publicly publishes the meeting name. The UUID is the safe
                // correlation key; the status is app state. (Issue #213.)
                appLog.log("""
                    re-enqueuing stale \(recording.status.rawValue, privacy: .public) \
                    recording \(recording.id, privacy: .public) \
                    (\(recording.audioFileName, privacy: .private))
                    """)
                toEnqueue.append(fixed)
            case .markFailed:
                // A re-run that can't run keeps the earlier transcript, so
                // the row goes back to describing it; anything else becomes
                // `.failed`. Consumes `retranscriptionPriorState` either way
                // (`Recording.settleFailedPass`).
                fixed.settleFailedPass(reason: Recording.missingAudioFailureReason)
                statusChanged.append(fixed)
                appLog.log("""
                    reset stale \(recording.status.rawValue, privacy: .public) \
                    recording \(recording.id, privacy: .public) \
                    (\(recording.audioFileName, privacy: .private)) to \
                    .\(fixed.status.rawValue, privacy: .public) (WAV missing)
                    """)
            case .leaveAlone:
                break  // unreachable given the `where` filter above
            }
        }
        store.updateAll(statusChanged)          // single persist for the whole sweep
        // Recovered rows are re-runs of transcriptions that were already
        // in flight before the app quit — never a fresh capture. Mark them
        // as re-transcriptions so the issue-#61 auto-drop gate can't delete
        // one (e.g. a mid-retranscribe of an empty-transcript recording that
        // crashed) just because the recovered rerun comes back short + empty.
        toEnqueue.forEach { transcription.enqueue($0, isRetranscription: true) }

        // 2. Auto-enqueue recovered orphans.
        let ids = store.consumePendingRecoveryIDs()
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let recording = store.recordings.first(where: { $0.id == id }) else { continue }
            // Orphan WAVs from a crash have an unfinalized header (see the
            // reenqueue branch above) — repair it, off the main actor, before
            // the batch run reads it. Awaited so this recording is only
            // enqueued once its own repair has finished.
            await WAVHeaderRepair.repairInBackground(at: store.audioURL(for: recording))
            appLog.log("""
                re-enqueuing recovered recording \(recording.id, privacy: .public) \
                (\(recording.audioFileName, privacy: .private))
                """)
            transcription.enqueue(recording)
        }
    }

    /// Kick the engine's `loadIfNeeded` on the user's default model: at
    /// launch, and from `syncLocalModelRetention` whenever retention turns
    /// back on (live transcription switched on, or a recording that runs
    /// live starting while it was off). The first time whisper.cpp loads a model with
    /// a sibling `-encoder.mlmodelc` on a given device, CoreML
    /// compiles the mlmodelc for that hardware — ~13s peg on M-series
    /// the very first time, then fully cached. Doing this at launch
    /// (rather than on the user's first Record press) means the
    /// preparation banner shows BEFORE the user reaches for the
    /// button, and any too-eager Record press during the window finds
    /// the model already loaded.
    private func prewarmDefaultModel(forLiveRecording: Bool = false) {
        // Skip prewarm under any XCTest hosting (UI or unit tests). No test
        // relies on a launch-time warm — the transcription E2E tests pass
        // `--ui-test-tiny-model-path=` and load on demand — so warming the
        // (potentially multi-GB) default model here just burns CPU/IO on
        // every test launch and creates a whisper/Metal context that XCTest
        // never frees (it exits via `exit()`, bypassing `gracefulShutdown()`),
        // which is what prints the ggml-metal teardown backtrace at process
        // exit. This used to be guarded by `--uitests` alone, which covers
        // XCUITest, but `MilaTests` is an app-hosted unit test bundle
        // (`TEST_HOST` = Mila.app in project.yml) — SwiftUI's `.task`
        // modifiers, prewarm included, run there too, just without that flag.
        guard !isRunningUnderXCTest else { return }
        // No local weights to warm when the remote backend is selected.
        guard !remoteTranscriptionSettings.isActive else { return }
        // Batch-only mode (live transcription OFF) must not preload the
        // model at launch. The first real transcription after Stop loads it.
        // The exception is a recording that already snapshotted the live
        // pipeline: it runs live whatever the setting says now, so it needs
        // the model warm even after the user switched live transcription off.
        guard liveAISettings.runsLivePipeline || forLiveRecording else { return }
        transcription.prewarm(language: languageSettings.current.rawValue)
    }

    /// Pure decision behind `syncLocalModelRetention`. Factored out so the
    /// settings/session transition matrix is unit-testable without a running
    /// app: the case that matters most is live transcription ON at record
    /// start and switched OFF mid-recording — the recording must keep its warm
    /// model until it stops and its drain finishes, then release it.
    ///
    /// `stoppingOrFinalizing` retains on its own, even for a recording that
    /// never ran the live pipeline, on purpose: since #356 a new recording can
    /// start during the previous one's drain, and the new start overwrites
    /// `recordingRunsLivePipeline` with ITS decision (provisionally in
    /// `beginStarting`, the moment the start is accepted, then for real in
    /// `prepareLivePipeline`) while the old live drain still needs the model.
    /// The cost in batch-only mode is only that a release waits for finalize
    /// to clear.
    static func localModelRetentionRequired(
        livePipelineEnabled: Bool,
        recordingRunsLivePipeline: Bool,
        recordingActive: Bool,
        stoppingOrFinalizing: Bool,
        remoteActive: Bool
    ) -> Bool {
        guard !remoteActive else { return false }
        return livePipelineEnabled
            || stoppingOrFinalizing
            || (recordingRunsLivePipeline && recordingActive)
    }

    /// All inputs to residency participate in one observed decision. A live
    /// recording keeps its snapshotted pipeline through Stop even when the
    /// user changes the setting to OFF partway through the recording.
    private var needsWarmLocalModel: Bool {
        let postStop = actions.isStoppingRecording || actions.isFinalizingRecording
        return Self.localModelRetentionRequired(
            livePipelineEnabled: liveAISettings.runsLivePipeline,
            recordingRunsLivePipeline: actions.recordingRunsLivePipeline,
            recordingActive: recordingCaptureActive,
            stoppingOrFinalizing: postStop,
            remoteActive: remoteTranscriptionSettings.isActive)
    }

    /// A capture is up or being brought up. The bring-up counts:
    /// `prepareLivePipeline` snapshots `recordingRunsLivePipeline` BEFORE
    /// `session.start`, which can take seconds on a Bluetooth mic (#291)
    /// while `session.state` is still `.idle`. Without it, switching live
    /// transcription off in that window released the model the recording
    /// was about to run live on. Pairing it with `recordingRunsLivePipeline`
    /// is sound only because `beginStarting` refreshes that flag the moment
    /// a start begins; before that refresh, the permission check would have
    /// read the previous recording's decision.
    private var recordingCaptureActive: Bool {
        session.state == .recording || session.state == .paused
            || actions.isStartingRecording
    }

    /// Apply preference changes synchronously. Turning retention back on also
    /// warms the model for live transcription; cleanup rechecks the latest
    /// decision so a queued OFF cleanup cannot undo a subsequent ON change.
    private func syncLocalModelRetention() {
        let retains = needsWarmLocalModel
        let wasRetaining = transcription.retainsLocalModel
        transcription.updateLocalModelRetention(retains)
        if retains, !wasRetaining {
            prewarmDefaultModel(
                forLiveRecording: actions.recordingRunsLivePipeline && recordingCaptureActive)
        }
    }

    /// True when the process is hosting an XCTest run — either an XCUITest
    /// (keyed off the `--uitests` / `--ui-test-*` launch arguments the UI
    /// test targets pass) or an app-hosted unit test bundle (`MilaTests`),
    /// which loads `XCTestCase` directly into this process via
    /// `BUNDLE_LOADER`/`TEST_HOST` — no launch argument marks that case, so
    /// `XCTestCase`'s presence is the only reliable signal.
    /// `XCTestConfigurationFilePath`, the usual env-var check for "is this
    /// process under XCTest," is present but empty for app-hosted unit
    /// tests on this toolchain — verified empirically, not a documented
    /// contract — so it can't be used here.
    private var isRunningUnderXCTest: Bool {
        CommandLine.arguments.contains { $0 == "--uitests" || $0.hasPrefix("--ui-test") }
            || NSClassFromString("XCTestCase") != nil
    }

    /// Pre-download the two default models on first launch:
    ///   - ivrit.ai large-v3 (Hebrew dictation, ~3 GB)
    ///   - OpenAI turbo (English dictation, ~1.6 GB)
    /// We start them in parallel — `ModelManager` queues them through the
    /// same `URLSession` so they don't actually saturate the network, and
    /// the in-app banner shows whichever is currently selected.
    private func ensureDefaultModelsInstalled() {
        // Skip entirely under XCTest hosting (unit or UI) — same rationale
        // as `prewarmDefaultModel()`: `MilaTests` is app-hosted, so this
        // `.task` runs for real during ordinary unit test runs too. Without
        // this guard it calls `setSelected`/`download` on the production
        // `ModelManager`, which is backed by `UserDefaults.standard` (see
        // `MilaApp.body`'s `ModelManager(modelsDirectory:)` call) — every
        // `xcodebuild test` invocation would mutate the real app's declined
        // models / selected model and could kick off real network downloads.
        guard !isRunningUnderXCTest else { return }
        // Skip the multi-GB local model downloads + CoreML prep entirely for
        // users who've opted into the remote backend — they don't need any
        // local weights. (The Models tab still offers manual downloads, and
        // switching back to local re-triggers this on next launch.)
        guard !remoteTranscriptionSettings.isActive else { return }
        // Establish the default selection only on a fresh install. Re-asserting
        // it on every launch overwrote whatever the user picked in Settings →
        // Models (#266); once deletion started sticking (#263) it also kept
        // re-selecting a model that is no longer on disk, which is the first
        // step into the dead end in #264. `ModelManager.init` already restores
        // a persisted selection on its own, so there is nothing to do here
        // once the user has made one. The declined check still guards the
        // fresh-install case — a user can delete a model without ever having
        // explicitly chosen one.
        if !modelManager.hasPersistedSelection,
           !modelManager.isDeclined(WhisperModel.ivritLarge) {
            modelManager.setSelected(WhisperModel.ivritLarge)
        }
        for model in [WhisperModel.ivritLarge, WhisperModel.openaiTurbo] {
            if !modelManager.isInstalled(model)
                && !modelManager.isDeclined(model)
                && modelManager.downloads[model.name] == nil {
                modelManager.download(model)
            }
        }
        // Pick up any sibling `-encoder.mlmodelc` that's missing for an
        // already-installed `.bin`. New users get the CoreML zip via the
        // post-`.bin`-install hook in ModelManager; this catches the
        // upgrade case (existing 1.7 users who already have the .bin on
        // disk from a previous run).
        modelManager.ensureCoreMLInstalled()
    }
}

/// Owns the graceful shutdown sequence.
///
/// The on-disk crash reports (IvritWhisper-2026-05-08-*.ips) all show the
/// same backtrace: `[NSApp terminate:]` -> `exit()` -> `__cxa_finalize_ranges`
/// -> `~vector<unique_ptr<ggml_metal_device>>` -> `ggml_metal_rsets_free`
/// -> `ggml_abort` (because the rsets-init dispatch block hadn't completed
/// yet). The fix is to release the `whisper_full` context and tear down the
/// recording / dictation / network stacks while we're still in a normal
/// runtime state, BEFORE letting `terminate:` call `exit()`.
@MainActor
final class MilaAppDelegate: NSObject, NSApplicationDelegate {
    weak var transcription: TranscriptionService?
    weak var session: RecordingSession?
    weak var dictation: DictationController?
    weak var modelManager: ModelManager?
    weak var actions: QuickActionsController?
    weak var configImporter: MilaConfigImporter?
    weak var shareImporter: RecordingShareImporter?

    /// Resident window + menu-bar leaf. Both live for the app's lifetime with
    /// the delegate, not with a window/menu that can close. Neither is an
    /// App-level `@StateObject`, so their publishes never re-evaluate
    /// `MilaApp.body`.
    let menuBar = MenuBarController()
    let menuBarWindow: MenuBarWindowController

    override convenience init() {
        self.init(menuBarWindow: MenuBarWindowController(defaults: MenuBarDefaults.resolve()))
    }

    /// Tests pass a controller with a no-op `activate` and their own
    /// defaults suite, so a restore never pulls the test host to the front.
    init(menuBarWindow: MenuBarWindowController) {
        self.menuBarWindow = menuBarWindow
        super.init()
    }

    private var didShutDown = false
    private var screenLockObserversInstalled = false
    private var windowChromeObserversInstalled = false
    /// The live-pipeline observer (`MilaApp.wireLiveAIPipeline`), held here so
    /// it lives as long as the app. See `MilaApp.startLivePipelineWiringOnce`.
    var livePipelineWiring: Task<Void, Never>?
    /// `.milaconfig` / `.milashare` URLs delivered by a cold launch
    /// (double-click while Mila was not running) before `wireDelegate()`
    /// connected the importers. Drained by `flushBufferedOpens()`.
    private var bufferedOpenURLs: [URL] = []

    /// Split a batch of opened URLs by the document type Mila claims for
    /// them. Anything else is dropped — Mila declares exactly these two in
    /// `CFBundleDocumentTypes`. Pure, so it is unit-testable without AppKit.
    nonisolated static func partition(_ urls: [URL]) -> (config: [URL], share: [URL]) {
        var config: [URL] = []
        var share: [URL] = []
        for url in urls {
            switch url.pathExtension.lowercased() {
            case MilaConfig.fileExtension: config.append(url)
            case ShareManifest.fileExtension: share.append(url)
            default: continue
            }
        }
        return (config, share)
    }

    /// macOS calls this when the user double-clicks / drops a file the app
    /// declares it opens (`CFBundleDocumentTypes` in Info.plist).
    func application(_ application: NSApplication, open urls: [URL]) {
        let (configURLs, shareURLs) = Self.partition(urls)
        guard !configURLs.isEmpty || !shareURLs.isEmpty else { return }
        Task { @MainActor in
            self.route(configURLs: configURLs, shareURLs: shareURLs)
        }
    }

    /// Hand each URL to its importer, or buffer it until that importer is
    /// wired (cold launch). Buffered URLs re-enter through `partition`, so
    /// the two paths cannot disagree about who handles what.
    @MainActor
    private func route(configURLs: [URL], shareURLs: [URL]) {
        if let importer = configImporter {
            configURLs.forEach { importer.handleOpen($0) }
        } else {
            bufferedOpenURLs.append(contentsOf: configURLs)
        }
        if let importer = shareImporter {
            shareURLs.forEach { importer.handleOpen($0) }
        } else {
            bufferedOpenURLs.append(contentsOf: shareURLs)
        }
    }

    /// Deliver any opens that arrived before the importers were wired.
    @MainActor
    func flushBufferedOpens() {
        guard !bufferedOpenURLs.isEmpty else { return }
        let urls = bufferedOpenURLs
        bufferedOpenURLs.removeAll()
        let (configURLs, shareURLs) = Self.partition(urls)
        route(configURLs: configURLs, shareURLs: shareURLs)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // From launch, not from the main window's first appearance — see
        // `startScreenLockObserversIfNeeded`.
        startScreenLockObserversIfNeeded()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit (Cmd+Q or the menu item) must never show the background
        // explanation or hide a window on the way out.
        menuBarWindow.beginTermination()
        if didShutDown { return .terminateNow }
        didShutDown = true
        Task { @MainActor [weak self] in
            await self?.gracefulShutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Closing every window must not end the app: capture and background
    /// transcription keep running behind the menu-bar icon. Explicit still,
    /// even though macOS does not generally quit non-document apps.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock click / `open` on the running app brings the SAME resident window
    /// back (deminiaturizing first), rather than creating a second window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // AppKit should only handle reopening if we have no resident window.
        !menuBarWindow.restoreMainWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarWindow.beginTermination()
        // Backstop: if `applicationShouldTerminate` was bypassed (e.g. a force
        // quit through the dock), we still get a chance to free the metal
        // context here. A second call is a no-op via `didShutDown`.
        if !didShutDown {
            didShutDown = true
            Task { @MainActor [weak self] in await self?.gracefulShutdown() }
        }
    }

    /// Wire the menu-bar leaf to the existing controllers. Idempotent — the
    /// main window's `.onAppear` can run more than once.
    func configureMenuBar(actions: QuickActionsController,
                          transcription: TranscriptionService,
                          liveAISettings: LiveAISettings,
                          session: RecordingSession,
                          postRecording: PostRecordingCoordinator,
                          shareImporter: RecordingShareImporter,
                          configImporter: MilaConfigImporter,
                          store: RecordingStore) {
        guard !menuBar.isConfigured else { return }
        menuBarWindow.statusProvider = { [weak menuBar] in
            menuBar?.currentStatus() ?? .ready
        }
        menuBarWindow.blockingStateProvider = {
            Self.blockingUIState(actions: actions,
                                 transcription: transcription,
                                 postRecording: postRecording,
                                 shareImporter: shareImporter,
                                 configImporter: configImporter,
                                 store: store).isBlocking
        }

        let runtime = MenuBarController.Runtime(
            input: {
                MenuBarStatusInput(
                    activeJob: actions.activeJob,
                    sessionState: session.state,
                    isStoppingRecording: actions.isStoppingRecording,
                    isModelPreparationBlockingStart: actions.modelPreparationBlocksRecordStart,
                    isImporting: shareImporter.isImporting
                        || shareImporter.isStaging
                        || Self.isFileImport(actions.activeJob),
                    isTranscriptionBusy: Self.hasTranscriptionWork(transcription)
                )
            },
            start: { microphone, appAudio in
                await actions.toggleRecord(microphone: microphone, appAudio: appAudio)
            },
            stop: {
                await actions.stopRecording()
            },
            startBegan: {
                actions.isRecording || actions.isStartingRecording
            },
            blockingState: {
                Self.blockingUIState(actions: actions,
                                     transcription: transcription,
                                     postRecording: postRecording,
                                     shareImporter: shareImporter,
                                     configImporter: configImporter,
                                     store: store)
            },
            revealIfHidden: { [weak self] mode in
                self?.menuBarWindow.revealIfHidden(mode)
            },
            restoreMainWindow: { [weak self] in
                self?.menuBarWindow.restoreMainWindow() ?? false
            }
        )
        menuBar.configure(runtime: runtime,
                          changes: [
                              actions.objectWillChange.eraseToAnyPublisher(),
                              session.objectWillChange.eraseToAnyPublisher(),
                              postRecording.objectWillChange.eraseToAnyPublisher(),
                              shareImporter.objectWillChange.eraseToAnyPublisher(),
                              configImporter.objectWillChange.eraseToAnyPublisher(),
                              store.objectWillChange.eraseToAnyPublisher(),
                              liveAISettings.$transcribeWhileRecording.map { _ in () }.eraseToAnyPublisher(),
                              liveAISettings.$forceLiveAIOnLowEndHardware.map { _ in () }.eraseToAnyPublisher(),
                              Self.menuBarTranscriptionChanges(transcription)
                          ])
    }

    /// Menu-relevant transcription changes only. Deliberately excludes
    /// `$progress`: the menu derives Processing from the deduplicated job
    /// IDs/state below, and an `objectWillChange` subscription would wake it
    /// at whisper's progress cadence.
    static func menuBarTranscriptionChanges(_ service: TranscriptionService) -> AnyPublisher<Void, Never> {
        let publishers: [AnyPublisher<Void, Never>] = [
            service.$activeRecordingID.map { _ in () }.eraseToAnyPublisher(),
            service.$pendingIDs.map { _ in () }.eraseToAnyPublisher(),
            service.$stoppingRecordingID.map { _ in () }.eraseToAnyPublisher(),
            service.$diarizingRecordingID.map { _ in () }.eraseToAnyPublisher(),
            service.$speakerFinalizationPendingIDs.map { _ in () }.eraseToAnyPublisher(),
            service.$isPreparingModel.map { _ in () }.eraseToAnyPublisher(),
            service.$lastError.map { _ in () }.eraseToAnyPublisher()
        ]
        var merged = publishers[0]
        for publisher in publishers.dropFirst() {
            merged = merged.merge(with: publisher).eraseToAnyPublisher()
        }
        return merged
    }

    /// `activeJob` intentionally has no URL-free accessor for its import case,
    /// so the controller's file-import state is detected from the job itself.
    static func isFileImport(_ job: QuickActionsController.ActiveJob) -> Bool {
        if case .importingFile = job { return true }
        return false
    }

    /// Deduplicated job IDs/state only. Never `TranscriptionService.progress`;
    /// adding that here would reintroduce the #280 class of App-level churn
    /// through a new observer.
    static func hasTranscriptionWork(_ service: TranscriptionService) -> Bool {
        service.activeRecordingID != nil
            || service.stoppingRecordingID != nil
            || service.diarizingRecordingID != nil
            || !service.speakerFinalizationPendingIDs.isEmpty
            || !service.pendingIDs.isEmpty
    }

    /// Existing blocking UI in ContentView. The leaf observes this set and
    /// reveals the resident window when one appears while it is hidden,
    /// leaving the original alerts/sheets/errors untouched.
    ///
    /// Split by what raised it, because that decides whether the reveal may
    /// take focus (`MenuBarPolicy.reveal(from:to:userIsActing:)`).
    /// `transcription.lastError` is a background alert: a failed remote
    /// server check seconds after Start, or "Live transcription failed",
    /// sets it mid-recording with no user action, typically while the user
    /// is in a call, so it shows the window without activating Mila. One
    /// raised while a menu Start or Stop is still in flight (a refused
    /// Start) counts as the user's and takes focus. Everything else here
    /// follows something the user just did and keeps the activating reveal.
    ///
    /// Only UI that waits for the user belongs here. `postRecording`'s
    /// activity banner is left out even when it is an error: `postStatus`
    /// clears it after 5 s, so revealing a hidden window for it stole focus
    /// for a toast that was gone by the time anyone looked. And because the
    /// reveal fires on the set's false→true edge, a banner already up hid
    /// the edge of a real prompt appearing behind it.
    ///
    /// Nor does the What's New sheet (`UpdaterViewModel.availableUpdate`):
    /// Sparkle's scheduled background check sets it with no user action, so
    /// revealing for it pulled the window forward and took keyboard focus in
    /// the middle of whatever the user was doing (a call, typically). The
    /// value stays set until the user answers the sheet, so nothing is lost
    /// by waiting for them to open the window.
    static func blockingUIState(actions: QuickActionsController,
                                transcription: TranscriptionService,
                                postRecording: PostRecordingCoordinator,
                                shareImporter: RecordingShareImporter,
                                configImporter: MilaConfigImporter,
                                store: RecordingStore) -> MenuBarBlockingState {
        let userPrompt = actions.microphonePermissionMissing
            || actions.screenRecordingPermissionMissing
            || actions.sleepInterruption != nil
            || actions.noSoundWarningShown
            || postRecording.pending != nil
            || configImporter.pending != nil
            || configImporter.errorMessage != nil
            || shareImporter.pending != nil
            || shareImporter.errorMessage != nil
            || store.trimNotice != nil
            || actions.isAppPickerShown
        return MenuBarBlockingState(userPrompt: userPrompt,
                                    backgroundAlert: transcription.lastError != nil)
    }

    /// Subscribe to the events that affect a live recording:
    ///   1. `willSleepNotification` — system about to sleep (lid close on
    ///      battery, sleep menu, low-battery). We have ~1–2 s to flush
    ///      the WAV and tag the recording so the wake-up alert can show
    ///      duration + "stopped because the Mac slept".
    ///   2. `didWakeNotification` — system woke. Surfaces the alert.
    ///   3. `com.apple.screenIsLocked` (distributed center) — explicit
    ///      Lock Screen / hot corner. Stops the recording for privacy
    ///      (no in-flight buffering past a deliberately-secured screen)
    ///      but does NOT fire the sleep alert: this is a user action,
    ///      not an interruption.
    ///
    /// We deliberately stopped observing `screensDidSleepNotification`:
    /// it fires for the display sleep timer too, and now that we hold an
    /// IOPMAssertion while recording, the user expects the recording to
    /// keep running when they walk away from the keyboard.
    ///
    /// `SleepGuard` also holds a `PreventUserIdleDisplaySleep` assertion
    /// while recording, which suppresses the idle screensaver/auto-lock.
    /// So `com.apple.screenIsLocked` now only fires for the *deliberate*
    /// locks above — the automatic "lock after X minutes" that used to
    /// cut meeting captures short no longer reaches this observer.
    ///
    /// We stop recording rather than discard it: the user's working
    /// assumption is "the conversation is over, I want the bit I captured
    /// saved + transcribed", not "throw it away". Dictation IS discarded
    /// because there is no recipient app to paste into once the screen is
    /// locked.
    ///
    /// Installed at launch (`applicationDidFinishLaunching`), not when the
    /// main window first appears: the dictation hotkeys work from launch and
    /// a recording can start from the menu bar, so a lock or sleep before any
    /// window is open must still stop them (#437).
    ///
    /// Idempotent — `wireDelegate()` also calls it, every time SwiftUI
    /// re-runs `.onAppear`, and we MUST NOT register two observers for the
    /// same event.
    func startScreenLockObserversIfNeeded() {
        guard !screenLockObserversInstalled else { return }
        screenLockObserversInstalled = true

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self,
            selector: #selector(handleWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // Screen-lock from Control Center / hot corner posts here. macOS
        // does NOT publish this via NSWorkspace — it's only on the
        // distributed center, under a string name. Without this observer,
        // recordings would only stop on lid close, not on "Lock Screen".
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreenLock(_:)),
            name: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil
        )
    }

    /// The window-chrome observers. Wired with the main window
    /// (`wireDelegate()`), as before, so the first pass below still finds
    /// that window. Idempotent for the same reason as the lock observers.
    func startWindowChromeObserversIfNeeded() {
        guard !windowChromeObserversInstalled else { return }
        windowChromeObserversInstalled = true

        // Kill the inconsistent toolbar separator (a thin hairline that
        // appears under the toolbar in the detail pane but not in the
        // sidebar, looks broken). NavigationSplitView re-applies the
        // toolbar configuration on every layout pass, so a single set
        // via NSViewRepresentable doesn't stick — we have to reapply
        // whenever a window becomes key.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(stripToolbarSeparator(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        // Apply once now in case the main window is already key by the
        // time observers are installed.
        for window in NSApp.windows {
            applyChrome(to: window)
        }

        // Re-apply on every sidebar visibility flip so the freshly-
        // added NSVisualEffectView in the reopened sidebar gets its
        // blending mode pinned to .withinWindow before the user sees
        // the default .behindWindow material flash through.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSidebarVisibilityChange(_:)),
            name: .milaSidebarVisibilityDidChange,
            object: nil
        )
    }

    @objc private func handleSidebarVisibilityChange(_ notification: Notification) {
        // SwiftUI hasn't necessarily finished re-creating the AppKit
        // hierarchy by the time the visibility flip fires — defer to
        // the next runloop spin so our walk catches the new view.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for window in NSApp.windows {
                self.applyChrome(to: window)
            }
        }
    }

    @objc private func stripToolbarSeparator(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        applyChrome(to: window)
    }

    /// Whether `applyChrome` must leave a window alone.
    ///
    /// Pure and `static` so the decision is unit-testable without an
    /// `NSWindow` — see `WindowChromeExemptionTests`. The two exemptions
    /// are deliberately different shapes, because identifiers turn out
    /// to be a usable discriminator for only one of them:
    ///
    /// - **Settings** is matched on its identifier, lowercased. SwiftUI
    ///   names that window `com_apple_SwiftUI_Settings_window` — capital
    ///   `S`. The original guard tested `id.contains("settings")`, which
    ///   is case-sensitive and therefore never matched, so the early
    ///   return never fired and this whole method ran on the Settings
    ///   window on every `didBecomeKeyNotification` (#207). Lowercasing
    ///   once and comparing is what actually honours the intent.
    ///
    /// - **Panels** are matched on their *class*, not their identifier,
    ///   and this replaces the old `id.contains("alert")` arm rather
    ///   than merely case-correcting it. That arm could never have
    ///   worked: an `NSAlert`'s window is an `_NSAlertPanel` whose
    ///   identifier is an opaque AppKit nib id — `_NS:87` when probed on
    ///   macOS 26 — containing no recognisable substring in any case,
    ///   and not something to depend on across OS versions. A bare
    ///   `NSPanel` and an `NSOpenPanel` report no identifier at all, so
    ///   `if let id = window.identifier` fell through for them too and
    ///   they were also being restyled. Alerts, open/save panels, and
    ///   the dictation overlay are all `NSPanel`s, and none of them
    ///   wants a toolbar-separator tweak; the main window is a plain
    ///   `NSWindow`, so it is unaffected.
    /// `nonisolated` because it is pure — it touches no delegate state and
    /// needs no main-actor context, which is also what lets the unit tests
    /// call it synchronously.
    nonisolated static func isChromeExempt(identifier: String?, isPanel: Bool) -> Bool {
        if isPanel { return true }
        guard let identifier else { return false }
        return identifier.lowercased().contains("settings")
    }

    /// Apply Mila's window chrome tweaks to a single NSWindow. Strips
    /// the hairline separator that renders below the toolbar in the
    /// detail pane but stops at the sidebar splitter — looks like a
    /// broken half-divider.
    ///
    /// Both `titlebarSeparatorStyle` (the modern, macOS 11+ property)
    /// and the deprecated `NSToolbar.showsBaselineSeparator` are zeroed
    /// out because they govern different layers — depending on the
    /// macOS version + SwiftUI version, either or both can produce the
    /// line. Setting both is harmless and covers everything.
    private func applyChrome(to window: NSWindow) {
        if Self.isChromeExempt(identifier: window.identifier?.rawValue,
                               isPanel: window is NSPanel) {
            return
        }
        // Belt and suspenders: queue the property change behind any
        // SwiftUI layout passes that might be re-applying the default
        // separator style.
        DispatchQueue.main.async {
            window.titlebarSeparatorStyle = .none
            window.toolbar?.showsBaselineSeparator = false
            // (Tried `setAutorecalculatesContentBorderThickness` here
            // too — it only works on the deprecated "textured" window
            // style and throws NSInvalidArgumentException on regular
            // windows. Don't add it back.)

            // Freeze the sidebar's vibrant material so it stops
            // shifting color when the user drags the window across
            // other apps. Cross-app color sampling is what
            // NSVisualEffectView with `.behindWindow` blending mode
            // does — switching the sidebar's effect views to
            // `.withinWindow` makes them sample only Mila's own
            // content, which is uniform, so the card stays a stable
            // gray. The card's shape (rounded corners, floating
            // inset) is untouched.
            if let contentView = window.contentView {
                self.freezeSidebarMaterials(in: contentView)
            }
        }
    }

    /// Locate the NSSplitView under `view` and switch every
    /// NSVisualEffectView in its sidebar pane to `.withinWindow`
    /// blending. Restricting the walk to the sidebar pane (the first
    /// arranged subview of the split view) is what makes this safe to
    /// run repeatedly — we don't touch the detail pane's chrome.
    private func freezeSidebarMaterials(in view: NSView) {
        if let split = view as? NSSplitView,
           let sidebar = split.arrangedSubviews.first {
            applyWithinWindowBlending(to: sidebar)
            return
        }
        for sub in view.subviews {
            freezeSidebarMaterials(in: sub)
        }
    }

    private func applyWithinWindowBlending(to view: NSView) {
        if let effect = view as? NSVisualEffectView {
            // `.withinWindow` blends with content layered behind this
            // view inside the same window, not whatever's behind the
            // window itself. The visual on top of the material — text,
            // icons, selection highlights — is unaffected.
            effect.blendingMode = .withinWindow
        }
        for sub in view.subviews {
            applyWithinWindowBlending(to: sub)
        }
    }

    /// System is about to sleep (lid close on battery, low battery, sleep
    /// menu). We race the system sleep timer to flush the WAV — the
    /// `stopBecauseOfSleep` path stashes the metadata so the wake-up
    /// alert can show duration + "stopped by sleep".
    ///
    /// A recording that is still being STARTED is not `isRecording` (there
    /// is no session to stop yet), so it has its own branch: the start is
    /// abandoned and never becomes a recording, instead of coming up after
    /// the wake and running unattended (#321). Nothing to flush, so no await.
    @objc private func handleWillSleep(_ notification: Notification) {
        Task { @MainActor [weak self] in await self?.pauseForSleep() }
    }

    /// The body of `handleWillSleep`. Internal so tests can drive the guard
    /// without posting a real sleep notification.
    func pauseForSleep() async {
        let dictationTeardown = beginDictationCancel(
            "Sleep guard: cancelling dictation before system sleeps")
        if let actions {
            if actions.isStartingRecording {
                print("Sleep guard: abandoning the recording that is still starting")
                actions.abandonStartingRecording(reason: .systemSleep)
            } else if actions.isRecording {
                print("Sleep guard: stopping recording before system sleeps")
                await actions.stopBecauseOfSleep()
            }
        }
        await dictationTeardown?.value
    }

    /// The dictation half of the sleep and lock guards, done FIRST and
    /// without waiting: stopping a meeting recording can take seconds, and a
    /// dictation cancelled only after that could open its microphone or
    /// paste into the lock screen meanwhile (#437). Everything the cancel
    /// does to the dictation happens before this returns. The task it hands
    /// back is the microphone teardown, already running (off the main actor,
    /// alongside the meeting stop), for the guard to await last.
    ///
    /// A dictation still starting reads `.idle`, so this asks `isInFlight`,
    /// not the state. `.transcribing` counts too: the pass cannot be
    /// stopped, but its paste must be (see `DictationController.cancelInFlight`).
    private func beginDictationCancel(_ message: String) -> Task<Void, Never>? {
        guard let dictation, dictation.isInFlight else { return nil }
        print(message)
        return dictation.beginCancelInFlight()
    }

    /// System woke. Nudge the controller so its `sleepInterruption`
    /// publish-flag re-triggers any SwiftUI subscribers that were
    /// suspended over the sleep window.
    @objc private func handleDidWake(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.actions?.notifyDidWake()
        }
    }

    @objc private func handleScreenLock(_ notification: Notification) {
        Task { @MainActor [weak self] in await self?.pauseForScreenLock(reason: "screen locked") }
    }

    /// Stop whatever the user was doing because they're no longer at the
    /// machine. Active recording finalizes and goes to transcription as if
    /// the user had hit Stop. Active dictation is dropped (a synthesized
    /// ⌘V into a locked screen is at best useless, at worst leaks the
    /// transcript onto the lock-screen password field).
    ///
    /// This only runs for *deliberate* locks: while recording, `SleepGuard`
    /// holds a display-sleep assertion that prevents the idle auto-lock from
    /// firing, so reaching here means the user explicitly locked the screen.
    ///
    /// A recording still being started is abandoned rather than stopped —
    /// same reasoning as in `handleWillSleep` (#321). So is a dictation
    /// (#437).
    ///
    /// Internal so tests can drive the guard without a real screen lock.
    func pauseForScreenLock(reason: String) async {
        // The dictation first: see `beginDictationCancel`. A final pass
        // still running when the screen locks would otherwise paste into the
        // lock screen once it finishes.
        let dictationTeardown = beginDictationCancel(
            "Screen-lock guard: cancelling active dictation (\(reason))")
        // `if let`, not a `guard let actions` at the top: that used to skip
        // the dictation, so a lock with no quick-actions controller wired
        // never cancelled one (#437).
        if let actions {
            if actions.isStartingRecording {
                print("Screen-lock guard: abandoning the recording that is still starting (\(reason))")
                actions.abandonStartingRecording(reason: .screenLock)
            } else if actions.isRecording {
                print("Screen-lock guard: stopping active recording (\(reason))")
                await actions.stopRecording()
            }
        }
        await dictationTeardown?.value
    }

    private func gracefulShutdown() async {
        // Before the first await: from here on a dictation hotkey does
        // nothing. A dictation started in one of the suspensions below would
        // come after the dictation cancel, and nothing would stop it.
        dictation?.beginShutdown()
        // Stop any active recording / dictation cleanly so AVAudioEngine and
        // SCStream release the user's mic / screen-recording grant.
        await session?.cancelAll()
        // The cancel stops the dictation's live transcriber before its first
        // await, so no new live pass starts on the engine that
        // `transcription.shutdown()` frees below; it then waits for the mic's
        // teardown, for at most `DictationController.recorderTeardownDeadline`.
        // A sleep or screen-lock cancel still waiting for the microphone has
        // already set the state to `.idle`, and then this returns at once. A
        // dictation still starting when the quit began is not waited for:
        // `beginShutdown()` above tripped its bring-up, so the mic does not
        // come on. If it came up anyway, the start begins stopping it, and
        // the exit is the backstop when that teardown has not returned by
        // then. A stop still tearing the recorder down saves its clip
        // without a final pass when it resumes. If it has not resumed yet,
        // this waits for it: the same teardown deadline, then the save, a
        // synchronous main-actor write that would hold this up anyway (see
        // `DictationController.beginCancelInFlight`), so the exit does
        // not lose that clip (#437).
        await dictation?.cancelInFlight()
        // Tear down the URLSession <-> ModelManager retain cycle and cancel
        // in-flight downloads.
        modelManager?.shutdown()
        // Free whisper.cpp context (and via it, the ggml-metal devices) BEFORE
        // libc++ static destructors run. See class doc for the why.
        await transcription?.shutdown()
        // Yield so pending dispatch blocks queued by ggml-metal
        // (rsets-init, etc.) have a chance to drain before libc++
        // static destructors run. 50ms was enough for the
        // chunk-based path; with VAD's higher transcribe frequency
        // we observed SIGABRT in ggml_metal_rsets_free at exit on
        // macOS 26 — bumping to 500ms gives the init blocks more
        // breathing room. Cost: quit takes ~half a second longer.
        try? await Task.sleep(nanoseconds: 500_000_000)
        HotkeyManager.shared.shutdown()
    }
}

/// The live audio of a recording that started while the PREVIOUS recording's
/// Stop was still draining the live pipeline (issue #356). `wireLiveAIPipeline`
/// points `RecordingSession.onLiveSamples` here until the drain releases the
/// live singletons, then replays it into the freshly started transcriber.
///
/// Kept as runs split at pauses: the session drops audio while paused, so
/// without the split the replay would glue the two sides of a pause into one
/// utterance — `pauseBoundary()` between runs is what `pauseRecording` does
/// for a wired recording.
///
/// Unbounded on purpose: it holds 16 kHz mono floats (~3.8 MB a minute) for
/// the length of a drain, which is seconds; capping it would mean dropping
/// audio from the middle of the recording's live clock, and every later
/// utterance's timestamp is counted from that clock.
///
/// Fixed-window (non-VAD) mode transcribes only the trailing window on each
/// tick, so a hold longer than that window shows only its tail in the live
/// pane. That mode is never authoritative — `stopRecording` sends it to the
/// batch pass, which transcribes the whole WAV — so only the preview of a
/// pathologically long drain (> 30 s) is affected.
@MainActor
private final class LiveSampleHold {
    private var runs: [[Float]] = [[]]

    var sampleCount: Int { runs.reduce(0) { $0 + $1.count } }

    func append(_ chunk: ArraySlice<Float>) {
        runs[runs.count - 1].append(contentsOf: chunk)
    }

    /// The capture was paused: what arrives next is after a gap.
    func markPause() {
        if !(runs.last?.isEmpty ?? true) { runs.append([]) }
    }

    func replay(into transcriber: LiveTranscriber) {
        // `markPause` only opens a new run after a non-empty one, so every
        // non-empty run but the last is followed by a pause — including a
        // pause the capture is still in when it is wired.
        for (index, run) in runs.enumerated() where !run.isEmpty {
            transcriber.ingest(run[...])
            if index < runs.count - 1 { transcriber.pauseBoundary() }
        }
        runs = [[]]
    }
}
