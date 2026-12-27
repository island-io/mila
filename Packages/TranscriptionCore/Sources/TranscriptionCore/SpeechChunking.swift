import Foundation

/// A stretch of a recording, in seconds from its start.
public struct SpeechSpan: Sendable, Equatable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

/// Finds the speech in a recording. `SileroVAD` in the app; a stub in tests.
public protocol SpeechDetecting: Sendable {
    /// Where the speech is in `samples` (mono 16 kHz), or nil if detection failed.
    func speechSegments(_ samples: [Float]) async -> [SpeechSpan]?
}

/// Cuts a long recording into the pieces worth transcribing, so whisper is not
/// run over long silences, where it loops and invents text (#465).
///
/// The speech detector does not hear quiet speech, so it is given a
/// loudness-normalised copy (`detectionCopy`). The engine is always given the
/// original audio: the copy decides only where to cut.
public enum SpeechChunking {
    /// whisper's encoder window is 30 s; a chunk stays below it.
    static let maximumChunkSeconds = 28.0
    static let maximumJoinedGapSeconds = 3.0
    static let paddingSeconds = 0.25
    static let minimumChunkSeconds = 0.1

    /// Turns detected speech into chunks: in order, never overlapping, at most
    /// `maximumChunkSeconds` long and inside `0...duration`.
    public static func plan(segments: [SpeechSpan], duration: Double) -> [SpeechSpan] {
        // A stretch too long for one chunk is split hard, leaving room for padding.
        let longestPiece = maximumChunkSeconds - 2 * paddingSeconds
        var pieces: [SpeechSpan] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            var start = segment.start
            while segment.end - start > longestPiece {
                pieces.append(SpeechSpan(start: start, end: start + longestPiece))
                start += longestPiece
            }
            pieces.append(SpeechSpan(start: start, end: segment.end))
        }

        var joined: [SpeechSpan] = []
        for piece in pieces {
            if let last = joined.last,
               piece.start - last.end <= maximumJoinedGapSeconds,
               piece.end - last.start + 2 * paddingSeconds <= maximumChunkSeconds {
                joined[joined.count - 1].end = max(last.end, piece.end)
            } else {
                joined.append(piece)
            }
        }

        var chunks = joined.map {
            SpeechSpan(start: max(0, $0.start - paddingSeconds),
                       end: min(duration, $0.end + paddingSeconds))
        }
        for i in chunks.indices.dropFirst() where chunks[i].start < chunks[i - 1].end {
            let middle = (chunks[i].start + chunks[i - 1].end) / 2
            chunks[i - 1].end = middle
            chunks[i].start = middle
        }
        return chunks.filter { $0.end - $0.start >= minimumChunkSeconds }
    }

    /// The chunks to transcribe, or nil to transcribe the whole recording as
    /// before: the detector failed or found nothing.
    public static func chunks(for samples: [Float],
                              detector: any SpeechDetecting) async -> [SpeechSpan]? {
        let duration = Double(samples.count) / Double(WhisperAudioFormat.sampleRate)
        // The copy lives only for the detector call, so it is gone before
        // transcription starts.
        guard let speech = await detector.speechSegments(detectionCopy(samples)) else { return nil }
        let chunks = plan(segments: speech, duration: duration)
        return chunks.isEmpty ? nil : chunks
    }

    /// Moves segments timed from the start of `chunk` to their place in the
    /// recording, kept inside the chunk: whisper can report an end past the
    /// audio it was given, which would overlap the next chunk's segments.
    static func place(_ segments: [TranscriptSegment], in chunk: SpeechSpan) -> [TranscriptSegment] {
        segments.compactMap { segment in
            guard chunk.start + segment.start < chunk.end else { return nil }
            var placed = segment
            placed.start = max(chunk.start, chunk.start + segment.start)
            placed.end = min(chunk.end, max(placed.start, chunk.start + segment.end))
            return placed
        }
    }

    // MARK: - Detection copy

    /// 0.5 s at 16 kHz.
    private static let levelFrame = 8_000
    private static let targetLevel = -23.0
    /// Frames closer than this to the noise floor are left alone.
    private static let marginAboveFloor = 12.0
    /// Frames at or below this level (digital silence, codec dust) are not
    /// audio the room made, so they say nothing about the noise floor, and are
    /// never raised.
    private static let audibleLevel = -75.0

    /// A copy of `samples` (mono 16 kHz) in which quiet speech is raised to a
    /// level the speech detector hears. Only for detection, never for
    /// transcription.
    public static func detectionCopy(_ samples: [Float]) -> [Float] {
        let frameCount = (samples.count + levelFrame - 1) / levelFrame
        guard frameCount > 0 else { return samples }

        let levels: [Double] = samples.withUnsafeBufferPointer { buffer in
            (0..<frameCount).map { frame in
                let start = frame * levelFrame
                let end = min(buffer.count, start + levelFrame)
                var energy: Float = 0
                for i in start..<end { energy += buffer[i] * buffer[i] }
                return 10 * log10(max(Double(energy) / Double(end - start), 1e-12))
            }
        }
        // The noise floor is the 10th percentile of the levels of the audible
        // frames. A recording that is half digital silence would otherwise put
        // the floor at the bottom of the scale and make its room noise look
        // like something to raise.
        let audible = levels.filter { $0 > audibleLevel }.sorted()
        guard !audible.isEmpty else { return samples }
        let floor = audible[Int(Double(audible.count - 1) * 0.1)]
        // A frame more than `marginAboveFloor` above the floor is raised to the
        // target. That makes the largest raise just under 40 dB, so no cap is
        // needed.
        let gains = levels.map { level in
            level > floor + marginAboveFloor ? max(0, targetLevel - level) : 0
        }
        // Each frame takes the largest raise of itself and its neighbours, so
        // a short remark between quiet frames keeps its whole boost (an average
        // with the unraised frames around it would leave a fraction) and the
        // level still does not jump at a frame edge.
        let smoothed = gains.indices.map { frame in
            gains[max(0, frame - 1)...min(frameCount - 1, frame + 1)].max() ?? 0
        }

        var copy = samples
        copy.withUnsafeMutableBufferPointer { buffer in
            for i in buffer.indices {
                // Interpolated between frame centres.
                let position = Double(i - levelFrame / 2) / Double(levelFrame)
                let before = max(0, min(frameCount - 1, Int(position.rounded(.down))))
                let after = min(frameCount - 1, before + 1)
                let weight = max(0, min(1, position - Double(before)))
                let gain = smoothed[before] * (1 - weight) + smoothed[after] * weight
                if gain == 0 { continue }
                buffer[i] = max(-1, min(1, buffer[i] * powf(10, Float(gain) / 20)))
            }
        }
        return copy
    }
}

/// The bookkeeping the two chunk loops share: which samples each chunk is, and
/// how one chunk's progress counts towards the whole recording's.
struct ChunkedPass {
    struct Piece {
        let chunk: SpeechSpan
        let samples: Range<Int>
        /// Samples in the pieces before this one.
        let done: Int
    }

    let pieces: [Piece]
    private let total: Int

    init(sampleCount: Int, chunks: [SpeechSpan]) {
        let rate = Double(WhisperAudioFormat.sampleRate)
        var pieces: [Piece] = []
        var done = 0
        for chunk in chunks {
            let start = max(0, Int(chunk.start * rate))
            let end = min(sampleCount, Int(chunk.end * rate))
            guard end > start else { continue }
            pieces.append(Piece(chunk: chunk, samples: start..<end, done: done))
            done += end - start
        }
        self.pieces = pieces
        self.total = done
    }

    /// A progress callback for the engine call on `piece`.
    func progress(for piece: Piece,
                  into outer: (@Sendable (Float) -> Void)?) -> (@Sendable (Float) -> Void)? {
        guard let outer else { return nil }
        let done = Float(piece.done), count = Float(piece.samples.count), total = Float(total)
        return { outer((done + $0 * count) / total) }
    }
}
