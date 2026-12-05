import Foundation
import IOKit

/// What Mila tells the user when the microphone has been sending exact digital
/// silence for a while (`DigitalSilenceWatch`, #451): the likely cause, and
/// what to do about it.
///
/// Worked out once, when the microphone goes silent, and carried by
/// `RecordingMeters.silentMicrophone` to every place that shows it — the
/// floating warning panel, the banner on the recording screen, the recording
/// chip — so they all say the same thing.
struct SilentMicrophoneWarning: Equatable {
    enum Cause: Equatable {
        /// The built-in microphone of a MacBook whose lid is closed. macOS
        /// cuts that microphone off in hardware while the lid is shut, which
        /// is by far the most common way to record nothing at all.
        case lidClosed
        /// The built-in microphone, with the lid open (or no lid at all).
        case builtInMicrophone
        /// Any other microphone, by its name.
        case device(name: String)
        /// Mila couldn't tell which device it is recording from (the bring-up
        /// fell back to AVAudioEngine's default input).
        case unknownDevice
    }

    let cause: Cause
    /// True for a meeting recording, where the app's audio is still captured
    /// even though the microphone is silent — worth saying, because it means
    /// the recording is not a total loss.
    let stillRecordsAppAudio: Bool

    /// - Parameters:
    ///   - device: the microphone the session is recording from, or nil when
    ///     Mila fell back to the system default without knowing which it is.
    ///   - lidClosed: the MacBook's lid state from `LidState.isClosed()`;
    ///     nil on a Mac without a lid.
    ///   - source: the recording's source.
    static func diagnose(device: AudioDeviceManager.Device?,
                         lidClosed: Bool?,
                         source: RecordingSource) -> SilentMicrophoneWarning {
        let cause: Cause
        // An unknown device is most likely the default input, which on a
        // MacBook is usually the built-in microphone — so a closed lid is
        // still the best explanation for it.
        if lidClosed == true, device?.isBuiltIn ?? true {
            cause = .lidClosed
        } else if let device {
            cause = device.isBuiltIn ? .builtInMicrophone : .device(name: device.name)
        } else {
            cause = .unknownDevice
        }
        return SilentMicrophoneWarning(cause: cause,
                                       stillRecordsAppAudio: source == .meeting)
    }

    var title: String {
        switch cause {
        case .lidClosed: return "Your MacBook's microphone is off"
        default: return "No sound from your microphone"
        }
    }

    var message: String {
        let body: String
        switch cause {
        case .lidClosed:
            body = "The lid is closed, which switches off the built-in microphone, so Mila "
                + "isn't recording your voice. Open the lid to fix it."
        case .builtInMicrophone:
            body = "Mila is getting complete silence from the built-in microphone, so your voice "
                + "isn't being recorded. Check the input volume in System Settings → Sound."
        case .device(let name):
            body = "Mila is getting complete silence from “\(name)”, so your voice isn't being "
                + "recorded. Check that it isn't muted or switched off."
        case .unknownDevice:
            body = "Mila is getting complete silence from the microphone, so your voice isn't "
                + "being recorded. Check that it isn't muted or switched off."
        }
        guard stillRecordsAppAudio else { return body }
        return body + " The other side of the call is still being recorded."
    }

    /// A label for the diagnostic log. Never the device's name: names like
    /// "Dana's AirPods" carry a person's name.
    var logLabel: String {
        switch cause {
        case .lidClosed: return "lid-closed"
        case .builtInMicrophone: return "built-in"
        case .device: return "external-device"
        case .unknownDevice: return "unknown-device"
        }
    }
}

/// The MacBook lid, as the power-management root domain reports it.
enum LidState {
    /// True when a MacBook's lid is closed, false when it is open, nil on a
    /// Mac without a lid (or if IOKit doesn't answer). A registry read, not a
    /// device call, so it is cheap enough for the main actor; it is made once
    /// per silent stretch, not per buffer.
    static func isClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service,
                                                          "AppleClamshellState" as CFString,
                                                          kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return value as? Bool
    }
}
