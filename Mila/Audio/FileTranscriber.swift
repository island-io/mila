import Foundation
import AVFoundation
import os
import TranscriptionCore

private let log = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "FileTranscriber")

/// Imports an arbitrary audio / video file (m4a, mp3, mp4, wav, mov, …),
/// re-encodes it to whisper-format mono 16 kHz Float32 WAV inside the
/// recordings directory, and returns a Recording stub ready for transcription.
@MainActor
enum FileTranscriber {

    /// Why a file couldn't be imported. The system's own errors here are only
    /// a number.
    enum ImportError: LocalizedError, Equatable {
        case missing, notAllowed, empty, unknownKind, noSound, damaged, diskFull, notSaved

        var errorDescription: String? {
            switch self {
            case .missing: "The file isn't there anymore."
            case .notAllowed: "Mila isn't allowed to open this file."
            case .empty: "The file is empty."
            case .unknownKind: "Mila can't read this kind of file. Convert it to MP3 or MP4 and try again."
            case .noSound: "There is no sound in this file."
            case .damaged: "The file seems to be damaged."
            case .diskFull: "There isn't enough space on the disk."
            case .notSaved: "Mila couldn't save the audio in its recordings folder."
            }
        }
    }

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

        let duration: Double
        do {
            duration = try await reencode(source: sourceURL, destination: destURL)
        } catch {
            // What was written so far would come back as a "Recovered
            // recording" on the next launch.
            try? FileManager.default.removeItem(at: destURL)
            throw error
        }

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
            let inFile: AVAudioFile
            do {
                inFile = try AVAudioFile(forReading: source)
            } catch {
                logCause(error, while: "opening")
                throw await whyUnreadable(source)
            }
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
            let outFile: AVAudioFile
            do {
                outFile = try AVAudioFile(forWriting: destination,
                                          settings: settings,
                                          commonFormat: .pcmFormatFloat32,
                                          interleaved: false)
            } catch {
                throw whyNotSaved(error, destination)
            }

            let chunk: AVAudioFrameCount = 32_768
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat,
                                                     frameCapacity: chunk) else {
                throw ImportError.unknownKind
            }

            // One converter for the whole file: resampling is stateful, and
            // a fresh converter per 32k-frame chunk left a discontinuity at
            // every chunk edge of the re-encoded WAV (see
            // StreamingWhisperConverter).
            let converter = StreamingWhisperConverter(inputFormat: inFile.processingFormat)

            var totalFramesIn: AVAudioFramePosition = 0
            while inFile.framePosition < inFile.length {
                let toRead = min(chunk, AVAudioFrameCount(inFile.length - inFile.framePosition))
                let converted: AVAudioPCMBuffer
                do {
                    try inFile.read(into: inputBuffer, frameCount: toRead)
                    // A read can return fewer frames than asked for (see
                    // `AudioConvert.readFrames`), so count what arrived. One that
                    // returns none would repeat forever.
                    guard inputBuffer.frameLength > 0 else { break }
                    converted = try converter?.convert(inputBuffer)
                        ?? AudioConvert.toWhisperFormat(inputBuffer)
                } catch {
                    logCause(error, while: "reading")
                    throw ImportError.damaged
                }
                do {
                    try outFile.write(from: converted)
                } catch {
                    throw whyNotSaved(error, destination)
                }
                totalFramesIn += AVAudioFramePosition(inputBuffer.frameLength)
            }
            guard totalFramesIn > 0 else {
                // An ogg file can hold a format macOS opens and finds nothing in.
                throw source.pathExtension.lowercased() == "ogg" ? ImportError.unknownKind : .noSound
            }
            return Double(totalFramesIn) / inFile.processingFormat.sampleRate
        }.value
    }

    private nonisolated static func whyUnreadable(_ source: URL) async -> ImportError {
        let files = FileManager.default
        guard files.fileExists(atPath: source.path) else { return .missing }
        guard files.isReadableFile(atPath: source.path) else { return .notAllowed }
        if (try? files.attributesOfItem(atPath: source.path))?[.size] as? Int == 0 { return .empty }
        guard allowedExtensions.contains(source.pathExtension.lowercased()) else { return .unknownKind }
        // A video without a sound track.
        if let tracks = try? await AVURLAsset(url: source).load(.tracks), !tracks.isEmpty,
           !tracks.contains(where: { $0.mediaType == .audio }) { return .noSound }
        return .damaged
    }

    private nonisolated static func whyNotSaved(_ error: Error, _ destination: URL) -> ImportError {
        logCause(error, while: "writing")
        let free = try? destination.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        // Less than a minute of audio fits.
        if let free, free < 4_000_000 { return .diskFull }
        return .notSaved
    }

    /// Only the number: the text can quote the file's name.
    private nonisolated static func logCause(_ error: Error, while step: String) {
        let ns = error as NSError
        log.error("import failed while \(step, privacy: .public) [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]")
    }

    /// File extensions accepted by the Open Files panel.
    /// macOS can't read mkv and webm.
    nonisolated static let allowedExtensions: [String] = [
        "wav", "aif", "aiff", "caf",
        "m4a", "mp3", "aac",
        "mp4", "mov", "m4v", "qta",
        "ogg", "flac"
    ]
}
