import Foundation
import AVFoundation
import Combine

/// Lightweight always-on VU meter for the Home screen.
///
/// Opens its own `AVAudioEngine` against the user's preferred input device,
/// installs a level-only tap, and publishes a 0…1 RMS-derived value on
/// `@MainActor`. Unlike `MicrophoneRecorder` this does **not** write samples
/// anywhere — it exists purely so the user can see "yes, this microphone is
/// hearing me" before / between recordings.
///
/// Lifecycle:
///   - `start()` brings up the engine off-main (CoreAudio can stall on
///     wireless mics; we don't want the Home screen to freeze).
///   - `stop()` tears everything down.
///   - When the pinned input UID changes the caller should call
///     `restart()`; switching the device on a running engine is fragile.
@MainActor
final class InputLevelMonitor: ObservableObject {
    /// The level itself lives on its own `ObservableObject` — see
    /// `RecordingMeters` for the reasoning. This monitor is a `@StateObject`
    /// on `MilaApp`, and the tap publishes ~47 times a second while the
    /// Settings → Recording meter is open; as a `@Published` property here each
    /// tick re-evaluated the App `body` and re-diffed every scene. The
    /// `LevelMeterView` observes `meter`; the passthrough is for one-shot
    /// reads and does not subscribe.
    let meter = InputLevelMeter()
    var level: Float { meter.level }
    @Published private(set) var isRunning = false
    /// Why there is no level. Nil while it runs, comes up or is off.
    @Published private(set) var problem: Problem?

    enum Problem: Error {
        /// macOS doesn't let Mila use the microphone.
        case notAllowed
        case noMicrophone
        /// It is there and didn't start, or is taking very long to.
        case failed
    }

    /// Opens the microphone, calls back with each level, and returns how to
    /// close it. Runs on a thread of its own, and can block for good.
    typealias BringUp = @Sendable (_ preferredUID: String?, _ onLevel: @escaping @Sendable (Float) -> Void) throws -> @Sendable () -> Void

    private let bringUp: BringUp
    private let isAllowed: () -> Bool
    private let patience: Duration

    /// The parameters are for tests, which must not open a real microphone.
    /// `patience` is longer than Bluetooth headphones need (up to 12 s).
    init(bringUp: @escaping BringUp = InputLevelMonitor.openMicrophone,
         isAllowed: @escaping () -> Bool = {
             ![.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
         },
         patience: Duration = .seconds(15)) {
        self.bringUp = bringUp
        self.isAllowed = isAllowed
        self.patience = patience
    }

    /// kAudioDevicePropertyDeviceUID of the input we should monitor, or nil to
    /// follow the system default. Changing this on a running monitor is a
    /// no-op — callers must `stop()` and `start()` for the new device to take
    /// effect.
    var preferredUID: String?

    private var close: (@Sendable () -> Void)?
    private var isStarting = false

    /// Bumped by every `start()` and `stop()`. The off-main bring-up can
    /// take seconds on a wireless mic, and `close`/`isRunning` are only
    /// assigned AFTER it completes — so a `stop()` (view closed) or a
    /// second `start()` (device changed) landing inside that window used
    /// to be lost: the late-completing engine was adopted anyway and ran
    /// forever, holding the mic open with no view left to stop it. Each
    /// bring-up records the generation it started under and abandons its
    /// engine if anything bumped it since.
    private var generation = 0

    /// Does nothing while it runs or comes up, so it can also be called to
    /// try again after a problem.
    func start() async {
        guard isAllowed() else {
            await stop()
            problem = .notAllowed
            return
        }
        guard !isRunning, !isStarting else { return }
        generation += 1
        let myGeneration = generation
        isStarting = true
        problem = nil
        let onLevel: @Sendable (Float) -> Void = { [weak self] lvl in
            Task { @MainActor [weak self] in
                // Generation gate: a superseded engine keeps tapping until
                // its teardown is done — its queued updates must not repaint
                // the meter after stop() zeroed it.
                guard let self, self.generation == myGeneration else { return }
                self.meter.level = lvl
            }
        }
        // A stuck device never answers. Say so, and keep waiting: it can
        // still come up.
        let impatience = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self, self.generation == myGeneration else { return }
            self.problem = .failed
        }
        defer { impatience.cancel() }
        // On a thread of its own, not the cooperative pool: every call here
        // can block on the CoreAudio HAL queue, for good on a wedged Bluetooth
        // device, and a pool thread parked there is one fewer for the rest of
        // the app (#436, see `BlockingWork`).
        let opened: Result<@Sendable () -> Void, Error> = await BlockingWork.run(
            named: Self.bringUpThreadName, qualityOfService: .utility
        ) { [bringUp, preferredUID] in Result { try bringUp(preferredUID, onLevel) } }
        guard generation == myGeneration else {
            // A stop() or newer start() took over while we were coming up
            // — nobody owns this engine, so tear it down instead of
            // adopting it.
            if case .success(let close) = opened { await Self.teardown(close) }
            return
        }
        isStarting = false
        switch opened {
        case .success(let close):
            self.close = close
            isRunning = true
            problem = nil
        case .failure(let error):
            meter.level = 0
            problem = error as? Problem ?? .failed
        }
    }

    /// A microphone was connected or disconnected. Only after a problem: a
    /// page that was closed has none, so this never opens the microphone
    /// behind it. Not `start()`, which goes on waiting for a stuck one that
    /// may be the one that was just disconnected.
    func microphonesChanged() async {
        guard problem != nil else { return }
        await restart()
    }

    func stop() async {
        generation += 1
        let toTeardown = close
        close = nil
        isStarting = false
        isRunning = false
        problem = nil
        meter.level = 0
        guard let toTeardown else { return }
        await Self.teardown(toTeardown)
    }

    /// Same reasoning as the bring-up: `removeTap` and `stop()` can block on
    /// the HAL queue, so they get a thread of their own.
    private static func teardown(_ close: @escaping @Sendable () -> Void) async {
        await BlockingWork.run(named: teardownThreadName, qualityOfService: .utility) { close() }
    }

    nonisolated static let openMicrophone: BringUp = { preferredUID, onLevel in
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device = AudioDeviceManager.preferredInputDevice(preferredUID: preferredUID) {
            try? AudioDeviceManager.setInputDevice(device, on: engine)
        }
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            throw AudioDeviceManager.inputDevices().isEmpty ? Problem.noMicrophone : .failed
        }
        // Same exposure as the recorder (#385): a Bluetooth device that
        // re-negotiates between the read above and the tap makes
        // `installTap` raise, which would abort the app from the Home
        // screen meter. The meter only reads levels, so the block is
        // format-agnostic.
        _ = try InputTap.installFollowingFormatChange(
            initial: format,
            currentFormat: { input.inputFormat(forBus: 0) },
            install: { tapFormat in
                try InputTap.install(on: input, bufferSize: 1024, format: tapFormat) { buffer, _ in
                    onLevel(AudioMeter.level(from: buffer))
                }
            })
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        return {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    nonisolated static let bringUpThreadName = "io.island.mila.level-meter.bring-up"
    nonisolated static let teardownThreadName = "io.island.mila.level-meter.teardown"

    /// Tear down and bring up against whatever `preferredUID` is currently
    /// set to. Used when the user changes the input device on the home
    /// screen — we can't safely swap the device on a live engine.
    func restart() async {
        await stop()
        await start()
    }
}

/// The 0…1 input level published by `InputLevelMonitor`, on its own object so
/// only the meter view re-renders per tap buffer. Written by the monitor
/// alone (`fileprivate(set)`).
@MainActor
final class InputLevelMeter: ObservableObject {
    @Published fileprivate(set) var level: Float = 0
}
