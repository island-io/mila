import Foundation

/// Hears what the user says to Mila between "Say a change" and "Done talking".
@MainActor
protocol TalkCapture: AnyObject {
    func start() async throws
    /// Stops listening and returns the words. Empty when nothing was heard.
    /// Waits for a `start` that is still under way.
    func finish() async throws -> String
    /// Stops listening and forgets what was said. Ends a `start` that is still
    /// under way.
    func cancel()
    /// Every stretch of the recording that was said to Mila, a cancelled one
    /// too. Empty when it wasn't said into a recording.
    var talks: [TalkRange] { get }
}

/// A reason the user can read.
struct TalkProblem: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

extension TalkRange {
    /// Makes these stretches silent in `samples`, which start `offset` seconds
    /// into the recording. What was said to Mila is not part of the meeting,
    /// so no later transcription may bring it back.
    static func silence(_ ranges: [TalkRange], in samples: inout [Float], offset: Double = 0, sampleRate: Double = 16_000) {
        for range in ranges where range.isValid {
            let length = Double(samples.count)
            let from = Int(min(max((range.start - offset) * sampleRate, 0), length))
            let to = Int(min(max((range.end - offset) * sampleRate, 0), length))
            guard from < to else { continue }
            samples.withUnsafeMutableBufferPointer { $0[from..<to].update(repeating: 0) }
        }
    }
}
