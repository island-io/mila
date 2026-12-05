import XCTest
import AVFoundation
import Combine
@testable import Mila

/// A microphone that sends exact digital silence — a MacBook recorded with its
/// lid closed — is noticed while recording, explained, and named as the cause
/// when the transcription fails (#451).
final class DigitalSilenceWatchTests: XCTestCase {

    private let rate = 16_000.0
    /// Half a second per buffer: exact in binary, so the threshold arithmetic
    /// below is exact too.
    private var halfSecondOfZeros: [Float] { [Float](repeating: 0, count: 8_000) }

    func test_trips_only_once_the_silent_run_reaches_the_threshold() {
        var watch = DigitalSilenceWatch(thresholdSeconds: 5)
        for _ in 0..<9 {
            XCTAssertFalse(watch.observe(halfSecondOfZeros, sampleRate: rate))
        }
        XCTAssertEqual(watch.silentRunSeconds, 4.5)
        XCTAssertTrue(watch.observe(halfSecondOfZeros, sampleRate: rate), "5 s of exact zeros")
        XCTAssertTrue(watch.observe(halfSecondOfZeros, sampleRate: rate), "and stays tripped")
    }

    /// The point of exact zeros over a level threshold: a quiet room never
    /// trips it, however quiet and however long.
    func test_a_quiet_but_live_microphone_never_trips() {
        var watch = DigitalSilenceWatch(thresholdSeconds: 5)
        var noiseFloor = [Float](repeating: 0, count: 8_000)
        noiseFloor[4_000] = 1e-7
        for _ in 0..<120 {
            XCTAssertFalse(watch.observe(noiseFloor, sampleRate: rate))
        }
        XCTAssertEqual(watch.totalSilentSeconds, 0)
    }

    func test_a_single_real_sample_ends_the_run_and_clears_the_verdict() {
        var watch = DigitalSilenceWatch(thresholdSeconds: 5)
        for _ in 0..<12 { watch.observe(halfSecondOfZeros, sampleRate: rate) }
        XCTAssertTrue(watch.isSilent)

        var back = halfSecondOfZeros
        back[7_999] = 0.01
        XCTAssertFalse(watch.observe(back, sampleRate: rate), "the lid was opened")
        XCTAssertEqual(watch.silentRunSeconds, 0)
        XCTAssertEqual(watch.totalSilentSeconds, 6, "the total keeps what was lost")

        for _ in 0..<9 { watch.observe(halfSecondOfZeros, sampleRate: rate) }
        XCTAssertFalse(watch.isSilent, "a new run starts from zero")
    }

    func test_empty_buffers_and_a_zero_rate_change_nothing() {
        var watch = DigitalSilenceWatch(thresholdSeconds: 1)
        watch.observe(halfSecondOfZeros, sampleRate: rate)
        XCTAssertFalse(watch.observe([], sampleRate: rate))
        XCTAssertFalse(watch.observe(halfSecondOfZeros, sampleRate: 0))
        XCTAssertEqual(watch.silentRunSeconds, 0.5)
    }

    func test_reset_forgets_the_run_and_optionally_the_total() {
        var watch = DigitalSilenceWatch(thresholdSeconds: 1)
        for _ in 0..<3 { watch.observe(halfSecondOfZeros, sampleRate: rate) }
        XCTAssertTrue(watch.isSilent)

        watch.reset(keepingTotal: true)
        XCTAssertFalse(watch.isSilent)
        XCTAssertEqual(watch.silentRunSeconds, 0)
        XCTAssertEqual(watch.totalSilentSeconds, 1.5)

        watch.reset()
        XCTAssertEqual(watch.totalSilentSeconds, 0)
    }
}

final class SilentMicrophoneWarningTests: XCTestCase {

    private func device(builtIn: Bool, name: String = "MacBook Pro Microphone") -> AudioDeviceManager.Device {
        AudioDeviceManager.Device(id: 1, uid: "uid", name: name, manufacturer: "Apple Inc.",
                                  isBuiltIn: builtIn, isVirtual: false)
    }

    func test_the_built_in_microphone_with_the_lid_closed_names_the_lid() {
        let warning = SilentMicrophoneWarning.diagnose(device: device(builtIn: true),
                                                       lidClosed: true, source: .microphone)
        XCTAssertEqual(warning.cause, .lidClosed)
        XCTAssertTrue(warning.title.contains("MacBook"), warning.title)
        XCTAssertTrue(warning.message.contains("lid is closed"), warning.message)
        XCTAssertTrue(warning.message.contains("Open the lid"), warning.message)
    }

    /// With the lid open the lid is not the cause, and saying so would send
    /// the user looking in the wrong place.
    func test_the_built_in_microphone_with_the_lid_open_does_not_blame_the_lid() {
        for lid in [false, nil] as [Bool?] {
            let warning = SilentMicrophoneWarning.diagnose(device: device(builtIn: true),
                                                           lidClosed: lid, source: .microphone)
            XCTAssertEqual(warning.cause, .builtInMicrophone)
            XCTAssertFalse(warning.message.contains("lid"), warning.message)
        }
    }

    /// An external microphone keeps working with the lid shut, so a silent
    /// one is that device's problem.
    func test_an_external_microphone_is_named_even_with_the_lid_closed() {
        let warning = SilentMicrophoneWarning.diagnose(device: device(builtIn: false, name: "Desk Mic"),
                                                       lidClosed: true, source: .microphone)
        XCTAssertEqual(warning.cause, .device(name: "Desk Mic"))
        XCTAssertTrue(warning.message.contains("“Desk Mic”"), warning.message)
        XCTAssertFalse(warning.message.contains("lid"), warning.message)
    }

    /// Mila didn't bind a known device: that is the system default, usually
    /// the built-in microphone on a MacBook, so a closed lid still explains it.
    func test_an_unknown_device_blames_the_lid_only_when_it_is_closed() {
        XCTAssertEqual(SilentMicrophoneWarning.diagnose(device: nil, lidClosed: true,
                                                        source: .microphone).cause, .lidClosed)
        XCTAssertEqual(SilentMicrophoneWarning.diagnose(device: nil, lidClosed: false,
                                                        source: .microphone).cause, .unknownDevice)
        XCTAssertEqual(SilentMicrophoneWarning.diagnose(device: nil, lidClosed: nil,
                                                        source: .microphone).cause, .unknownDevice)
    }

    func test_a_meeting_says_the_other_side_is_still_recorded() {
        let meeting = SilentMicrophoneWarning.diagnose(device: device(builtIn: true),
                                                       lidClosed: true, source: .meeting)
        XCTAssertTrue(meeting.message.hasSuffix("The other side of the call is still being recorded."),
                      meeting.message)
        let memo = SilentMicrophoneWarning.diagnose(device: device(builtIn: true),
                                                    lidClosed: true, source: .microphone)
        XCTAssertFalse(memo.message.contains("other side"), memo.message)
    }

    /// Device names carry people's names ("Dana's AirPods"); the log line
    /// must not.
    func test_the_log_label_never_carries_the_device_name() {
        let warning = SilentMicrophoneWarning.diagnose(device: device(builtIn: false, name: "Dana's AirPods"),
                                                       lidClosed: false, source: .meeting)
        XCTAssertFalse(warning.logLabel.contains("Dana"), warning.logLabel)
    }
}

final class SilentAudioFailureReasonTests: XCTestCase {

    func test_exact_silence_gets_its_own_reason() {
        for source in [RecordingSource.microphone, .meeting] {
            XCTAssertEqual(TranscriptionService.unusableAudioFailureReason(durationSeconds: 1_680, peak: 0,
                                                                           source: source),
                           Recording.silentAudioFailureReason)
        }
        // AAC residue on a silent recording that was compressed to .m4a.
        XCTAssertEqual(TranscriptionService.unusableAudioFailureReason(durationSeconds: 1_680, peak: 1e-7,
                                                                       source: .microphone),
                       Recording.silentAudioFailureReason)
        XCTAssertTrue(Recording.silentAudioFailureReason.contains("lid"))
    }

    /// Quiet is not silent: a real microphone's noise floor keeps the general
    /// reason, and so does a clip too short to judge.
    func test_quiet_or_too_short_audio_keeps_the_general_reason() {
        XCTAssertEqual(TranscriptionService.unusableAudioFailureReason(durationSeconds: 30, peak: 0.001,
                                                                       source: .microphone),
                       Recording.unusableAudioFailureReason)
        XCTAssertEqual(TranscriptionService.unusableAudioFailureReason(durationSeconds: 0.1, peak: 0,
                                                                       source: .microphone),
                       Recording.unusableAudioFailureReason)
    }

    /// No microphone was recorded, so the microphone and the lid are not the
    /// explanation.
    func test_silence_without_a_microphone_keeps_the_general_reason() {
        for source in [RecordingSource.systemAudio, .voiceMemo] {
            XCTAssertEqual(TranscriptionService.unusableAudioFailureReason(durationSeconds: 60, peak: 0,
                                                                           source: source),
                           Recording.unusableAudioFailureReason)
        }
    }

    /// Silent audio stays silent on every retry.
    func test_silent_audio_offers_no_retry() {
        XCTAssertFalse(Recording.failureCanBeRetried(Recording.silentAudioFailureReason))
    }

    /// A borderless panel sized from a zero measurement would open invisible.
    func test_the_panel_never_takes_a_degenerate_size() {
        typealias C = SilentMicrophonePanelCoordinator
        XCTAssertEqual(C.panelSize(fitting: .zero), C.fallbackPanelSize)
        XCTAssertEqual(C.panelSize(fitting: NSSize(width: 360, height: 0)), C.fallbackPanelSize)
        XCTAssertEqual(C.panelSize(fitting: NSSize(width: 360, height: 152)),
                       NSSize(width: 360, height: 152))
    }

    func test_the_panel_rises_once_per_recording() {
        typealias C = SilentMicrophonePanelCoordinator
        XCTAssertTrue(C.shouldShowPanel(warningIsUp: true, panelIsShowing: false,
                                        shownForEpoch: nil, currentEpoch: 1))
        XCTAssertFalse(C.shouldShowPanel(warningIsUp: true, panelIsShowing: false,
                                         shownForEpoch: 1, currentEpoch: 1),
                       "already shown for this recording")
        XCTAssertTrue(C.shouldShowPanel(warningIsUp: true, panelIsShowing: false,
                                        shownForEpoch: 1, currentEpoch: 2),
                      "a new recording")
        XCTAssertFalse(C.shouldShowPanel(warningIsUp: true, panelIsShowing: true,
                                         shownForEpoch: nil, currentEpoch: 1))
        XCTAssertFalse(C.shouldShowPanel(warningIsUp: false, panelIsShowing: false,
                                         shownForEpoch: nil, currentEpoch: 1))
    }
}

/// The detector driven through the REAL mic path of a fake session.
@MainActor
final class RecordingSessionSilentMicrophoneTests: XCTestCase {

    private func buffer(seconds: Double, value: Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) { channel[i] = value }
        return buffer
    }

    private func startedSession() async -> RecordingSession {
        let session = RecordingSession()
        session.lidClosedProvider = { true }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("silent-mic-\(UUID().uuidString).wav")
        await session.startFakeForTesting(outputURL: url)
        return session
    }

    func test_a_dead_microphone_raises_the_warning_and_a_live_one_clears_it() async throws {
        let session = await startedSession()
        var published: [SilentMicrophoneWarning?] = []
        let sub = session.meters.$silentMicrophone.dropFirst().sink { published.append($0) }
        var sessionEmissions = 0
        let sessionSub = session.objectWillChange.sink { _ in sessionEmissions += 1 }
        defer { sub.cancel(); sessionSub.cancel() }

        let zeros = try buffer(seconds: 0.5, value: 0)
        for _ in 0..<9 { await session.consumeMic(zeros) }
        XCTAssertNil(session.meters.silentMicrophone, "4.5 s is still within the grace period")

        for _ in 0..<11 { await session.consumeMic(zeros) }
        XCTAssertEqual(session.meters.silentMicrophone?.cause, .lidClosed,
                       "no known device and the lid closed")

        await session.consumeMic(try buffer(seconds: 0.5, value: 0.02))
        XCTAssertNil(session.meters.silentMicrophone, "the lid was opened")

        XCTAssertEqual(published.count, 2,
                       "one publish per flip, never one per buffer: \(published)")
        XCTAssertEqual(sessionEmissions, 0,
                       "the session is an App-level @StateObject and must not publish from audio")
        _ = await session.stop()
    }

    func test_pausing_and_stopping_take_the_warning_down() async throws {
        let session = await startedSession()
        let zeros = try buffer(seconds: 0.5, value: 0)
        for _ in 0..<10 { await session.consumeMic(zeros) }
        XCTAssertNotNil(session.meters.silentMicrophone)

        await session.pause()
        XCTAssertNil(session.meters.silentMicrophone, "nothing listens to the mic while paused")
        session.resume()
        for _ in 0..<9 { await session.consumeMic(zeros) }
        XCTAssertNil(session.meters.silentMicrophone, "the run restarts after a pause")
        await session.consumeMic(zeros)
        XCTAssertNotNil(session.meters.silentMicrophone)

        _ = await session.stop()
        XCTAssertNil(session.meters.silentMicrophone)
    }
}
