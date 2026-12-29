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

    /// kAudioDevicePropertyDeviceUID of the input we should monitor, or nil to
    /// follow the system default. Changing this on a running monitor is a
    /// no-op — callers must `stop()` and `start()` for the new device to take
    /// effect.
    var preferredUID: String?

    private var engine: AVAudioEngine?

    /// Bumped by every `start()` and `stop()`. The off-main bring-up can
    /// take seconds on a wireless mic, and `engine`/`isRunning` are only
    /// assigned AFTER it completes — so a `stop()` (view closed) or a
    /// second `start()` (device changed) landing inside that window used
    /// to be lost: the late-completing engine was adopted anyway and ran
    /// forever, holding the mic open with no view left to stop it. Each
    /// bring-up records the generation it started under and abandons its
    /// engine if anything bumped it since.
    private var generation = 0

    func start() async {
        guard !isRunning, engine == nil else { return }
        // Supersede any in-flight bring-up: if two starts race, the later
        // one wins and the earlier tears its engine down on arrival.
        generation += 1
        let myGeneration = generation
        let preferredUID = self.preferredUID
        let onLevel: @Sendable (Float) -> Void = { [weak self] lvl in
            Task { @MainActor [weak self] in
                // Generation gate: a superseded engine keeps tapping until
                // its teardown lands — its queued updates must not repaint
                // the meter after stop() zeroed it.
                guard let self, self.generation == myGeneration else { return }
                self.meter.level = lvl
            }
        }
        // On a thread of its own, not the cooperative pool: every call here
        // can block on the CoreAudio HAL queue, for good on a wedged Bluetooth
        // device, and a pool thread parked there is one fewer for the rest of
        // the app (#436, see `BlockingWork`).
        let built: AVAudioEngine? = await BlockingWork.run(
            named: Self.bringUpThreadName, qualityOfService: .utility
        ) { () -> AVAudioEngine? in
            let engine = AVAudioEngine()
            let input = engine.inputNode
            if let device = AudioDeviceManager.preferredInputDevice(preferredUID: preferredUID) {
                try? AudioDeviceManager.setInputDevice(device, on: engine)
            }
            let format = input.inputFormat(forBus: 0)
            guard format.sampleRate > 0 else { return nil }
            // Same exposure as the recorder (#385): a Bluetooth device that
            // re-negotiates between the read above and the tap makes
            // `installTap` raise, which would abort the app from the Home
            // screen meter. The meter only reads levels, so the block is
            // format-agnostic.
            do {
                _ = try InputTap.installFollowingFormatChange(
                    initial: format,
                    currentFormat: { input.inputFormat(forBus: 0) },
                    install: { tapFormat in
                        try InputTap.install(on: input, bufferSize: 1024, format: tapFormat) { buffer, _ in
                            onLevel(AudioMeter.level(from: buffer))
                        }
                    })
            } catch {
                return nil
            }
            engine.prepare()
            do {
                try engine.start()
                return engine
            } catch {
                input.removeTap(onBus: 0)
                return nil
            }
        }
        guard let built else {
            if generation == myGeneration { self.meter.level = 0 }
            return
        }
        guard generation == myGeneration, engine == nil else {
            // A stop() or newer start() took over while we were coming up
            // — nobody owns this engine, so tear it down instead of
            // adopting it.
            await Self.teardown(built)
            return
        }
        self.engine = built
        self.isRunning = true
    }

    func stop() async {
        generation += 1
        let toTeardown = engine
        engine = nil
        isRunning = false
        meter.level = 0
        guard let toTeardown else { return }
        await Self.teardown(toTeardown)
    }

    /// Same reasoning as the bring-up: `removeTap` and `stop()` can block on
    /// the HAL queue, so they get a thread of their own.
    private static func teardown(_ engine: AVAudioEngine) async {
        await BlockingWork.run(named: teardownThreadName, qualityOfService: .utility) {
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
