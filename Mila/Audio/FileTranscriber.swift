import Foundation
import AVFoundation
import TranscriptionCore

/// Imports an arbitrary audio / video file (m4a, mp3, mp4, wav, mov, …),
/// re-encodes it to whisper-format mono 16 kHz Float32 WAV inside the
/// recordings directory, and returns a Recording stub ready for transcription.
@MainActor
enum FileTranscriber {

    static func importFile(at sourceURL: URL,
                           into store: RecordingStore,
                           language: RecordingLanguage = .hebrew,
                           source: RecordingSource = .systemAudio,
                           title titleOverride: String? = nil,
                           createdAt: Date? = nil,
                           voiceMemoUniqueID: String? = nil,
                           voiceMemoFolderUUID: String? = nil,
                           folder: String? = nil) async throws -> Recording {
        let didStart = sourceURL.startAccessingSecurityScopedResource()
        defer { if didStart { sourceURL.stopAccessingSecurityScopedResource() } }

        let title = titleOverride ?? sourceURL.deletingPathExtension().lastPathComponent
        // `freshAudioURL` appends the suggested name as a path component, so a
        // title containing "/" (or ":", which Finder maps to "/") would create
        // nested/invalid paths. Sanitize the stem used for the audio file;
        // the recording keeps the original `title` for display.
        let safeStem = title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let destURL = store.freshAudioURL(suggestedName: safeStem)

        let duration = try await reencode(source: sourceURL, destination: destURL)

        // Ensure the destination folder exists in the sidebar list before the
        // recording references it — `createFolder` is idempotent, so a shared
        // folder like "Voice Memos" is only created once. Without this the
        // folder wouldn't appear in the sidebar until the next launch (it's
        // otherwise only seeded from persisted recordings at load).
        if let folder { store.createFolder(folder) }

        let recording = Recording(
            title: title,
            createdAt: createdAt ?? Date(),
            duration: duration,
            source: source,
            audioFileName: destURL.lastPathComponent,
            language: language.rawValue,
            folder: folder,
            voiceMemoUniqueID: voiceMemoUniqueID,
            voiceMemoFolderUUID: voiceMemoFolderUUID
        )
        store.add(recording)
        return recording
    }

    /// Read the source file using AVAudioFile and write a Whisper-format WAV.
    /// AVAudioFile transparently uses ExtAudioFile under the hood, so it can
    /// open any format the system can decode (m4a, mp3, AAC inside mp4, etc).
    private static func reencode(source: URL, destination: URL) async throws -> Double {
        try await Task.detached(priority: .userInitiated) {
            let inFile = try AVAudioFile(forReading: source)
            let format = WhisperAudioFormat.pcmFloat32

            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let outFile = try AVAudioFile(forWriting: destination,
                                          settings: settings,
                                          commonFormat: .pcmFormatFloat32,
                                          interleaved: false)

            let chunk: AVAudioFrameCount = 32_768
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat,
                                                     frameCapacity: chunk) else {
                throw NSError(domain: "FileTranscriber", code: 1)
            }

            // One converter for the whole file: resampling is stateful, and
            // a fresh converter per 32k-frame chunk left a discontinuity at
            // every chunk edge of the re-encoded WAV (see
            // StreamingWhisperConverter).
            let converter = StreamingWhisperConverter(inputFormat: inFile.processingFormat)

            var totalFramesIn: AVAudioFramePosition = 0
            while inFile.framePosition < inFile.length {
                let toRead = min(chunk, AVAudioFrameCount(inFile.length - inFile.framePosition))
                try inFile.read(into: inputBuffer, frameCount: toRead)
                // A read can return fewer frames than asked for (see
                // `AudioConvert.readFrames`), so count what arrived. One that
                // returns none would repeat forever.
                let got = inputBuffer.frameLength
                guard got > 0 else { break }
                let converted = try converter?.convert(inputBuffer)
                    ?? AudioConvert.toWhisperFormat(inputBuffer)
                try outFile.write(from: converted)
                totalFramesIn += AVAudioFramePosition(got)
            }
            return Double(totalFramesIn) / inFile.processingFormat.sampleRate
        }.value
    }

    /// File extensions accepted by the Open Files panel.
    static let allowedExtensions: [String] = [
        "wav", "aif", "aiff", "caf",
        "m4a", "mp3", "aac",
        "mp4", "mov", "m4v", "mkv", "qta",
        "webm", "ogg", "flac"
    ]
}
