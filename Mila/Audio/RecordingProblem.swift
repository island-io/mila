import AVFoundation

// What can stop a recording's audio from being saved, and how it is noticed.

/// Where `RecordingSession` writes its audio. `AVAudioFile` in the app; a seam
/// so tests can make writes fail without filling a disk.
protocol RecordingAudioWriter: AnyObject {
    var processingFormat: AVAudioFormat { get }
    func write(from buffer: AVAudioPCMBuffer) throws
}

extension AVAudioFile: RecordingAudioWriter {}

/// Why audio stopped, or is about to stop, being saved. A full disk and a
/// pulled drive fail with the same error code, so the cause comes from
/// looking at the folder and its free space.
enum RecordingProblemCause: Equatable {
    case diskFull
    /// Stopped ahead of a full disk, so nothing was lost.
    case diskNearlyFull
    case driveUnavailable
    case unknown

    /// Touches the file system: call it off the main thread.
    static func diagnose(folder: URL, freeBytes: (URL) -> Int64?) -> RecordingProblemCause {
        guard FileManager.default.fileExists(atPath: folder.path) else { return .driveUnavailable }
        guard let free = freeBytes(folder), free < DiskSpace.minimumBytes else { return .unknown }
        return .diskFull
    }
}

/// The warning shown while recording. Flips rarely; see
/// `RecordingMeters.recordingWarning`.
enum RecordingWarning: Equatable {
    case writeFailing(RecordingProblemCause)
    case lowSpace

    var title: String {
        switch self {
        case .writeFailing: return "Audio is not being saved"
        case .lowSpace: return "The disk is almost full"
        }
    }

    var message: String {
        switch self {
        case .writeFailing(.diskFull), .writeFailing(.diskNearlyFull):
            return "There's no room left on the disk. Mila will stop the recording unless space is freed right now."
        case .writeFailing(.driveUnavailable):
            return "The drive holding your recordings isn't available. Mila will stop the recording unless it comes back right now."
        case .writeFailing(.unknown):
            return "Mila can't write to the recording file. It will stop the recording if this continues."
        case .lowSpace:
            return "Free some space soon. Mila will stop and save the recording when less than 200 MB is left."
        }
    }
}

/// A recording refused before it began.
struct NotEnoughSpaceToRecord: LocalizedError {
    var errorDescription: String? {
        "There isn't enough free disk space. Mila needs at least 200 MB to record."
    }
}

enum DiskSpace {
    /// Below this the user is warned: about four hours of audio.
    static let warningBytes: Int64 = 1_000_000_000
    /// Below this a recording stops, or doesn't start, while there is still
    /// room for the library file and the transcript.
    static let minimumBytes: Int64 = 200_000_000

    /// Free bytes on the volume holding `folder`, or nil when the volume
    /// can't say — some network drives report nothing, or a size of zero.
    /// Touches the file system: call it off the main thread.
    static func availableBytes(at folder: URL) -> Int64? {
        // A fresh URL, so no cached resource value is served.
        let values = try? URL(fileURLWithPath: folder.path, isDirectory: true).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
        ])
        guard let values, let total = values.volumeTotalCapacity, total > 0 else { return nil }
        // "Important usage" counts space macOS can purge, but reads 0 on
        // volumes that don't support it (HFS+, exFAT).
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        return values.volumeAvailableCapacity.map(Int64.init)
    }
}
