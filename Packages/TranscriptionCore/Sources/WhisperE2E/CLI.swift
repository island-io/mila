import Foundation
import TranscriptionCore

@main
enum CLI {
    static func main() async {
        let args = CommandLine.arguments
        guard let modelPath = flag("--model", in: args),
              let fixturesPath = flag("--fixtures", in: args) else {
            print("Usage: whisper-e2e --model <path> --fixtures <dir> [--max-wer <0.3>] [--vad-model <path>]")
            exit(1)
        }
        let maxWER = Double(flag("--max-wer", in: args) ?? "0.3") ?? 0.3

        let fixturesURL = URL(fileURLWithPath: fixturesPath)
        let modelURL = URL(fileURLWithPath: modelPath)

        guard FileManager.default.fileExists(atPath: modelPath) else {
            print("ERROR: model not found at \(modelPath)")
            exit(1)
        }

        let engine = WhisperEngine()
        do {
            try await engine.loadIfNeeded(modelURL: modelURL, displayName: "e2e-test")
        } catch {
            print("ERROR: failed to load model: \(error)")
            exit(1)
        }

        let fixtures: [Fixture]
        do {
            fixtures = try discoverFixtures(in: fixturesURL)
        } catch {
            print("ERROR: failed to discover fixtures: \(error)")
            exit(1)
        }

        guard !fixtures.isEmpty else {
            print("ERROR: no fixtures found in \(fixturesPath)")
            exit(1)
        }

        var passed = 0
        var failed = 0

        for fixture in fixtures {
            do {
                let samples = try WAVReader.loadSamples(url: fixture.wavURL)
                // Use the full-context path (audio_ctx = 0), matching how
                // production batch transcription runs (TranscriptionService.process
                // passes `audioCtx: 0`). Without this, `transcribe`'s default
                // `audioCtx: nil` falls through to `computeAudioCtx` → 750 (the
                // live-VAD speed truncation), which is NOT the path these batch
                // fixtures are meant to validate and degrades harder clips
                // (e.g. en_numbers_and_dates: WER 0.36 at 750 vs the threshold 0.3).
                let segments = try await engine.transcribe(
                    samples: samples,
                    language: fixture.language,
                    audioCtx: 0,
                    progress: nil,
                    isCancelled: nil
                )
                let transcript = segments.map(\.text).joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                let wer = WERCalculator.calculate(
                    reference: fixture.expectedText,
                    hypothesis: transcript
                )

                let threshold = fixture.maxWER ?? maxWER
                let pass = wer <= threshold
                let symbol = pass ? "✓" : "✗"
                print("[\(fixture.language)] \(fixture.name): WER \(String(format: "%.2f", wer)) \(symbol)")
                if !pass {
                    print("  expected: \"\(fixture.expectedText)\"")
                    print("  got:      \"\(transcript)\"")
                    print("  threshold: \(threshold)")
                }
                if pass { passed += 1 } else { failed += 1 }
            } catch {
                print("[\(fixture.language)] \(fixture.name): ERROR \(error)")
                failed += 1
            }
        }

        if let vadPath = flag("--vad-model", in: args) {
            let ok = await checkChunked(engine: engine, vadPath: vadPath,
                                        fixtures: fixtures, maxWER: maxWER)
            if ok { passed += 1 } else { failed += 1 }
        }

        print("\n\(passed + failed) fixtures: \(passed) passed, \(failed) failed")
        await engine.shutdown()
        exit(failed > 0 ? 1 : 0)
    }

    /// The chunked batch path on a long recording (#465): the English fixtures
    /// with 10-20 s of low-level noise between them, cut by the real detector.
    private static func checkChunked(engine: WhisperEngine, vadPath: String,
                                     fixtures: [Fixture], maxWER: Double) async -> Bool {
        let name = "[en] chunked_long_recording"
        do {
            let speech = fixtures.filter { $0.language == "en" }
            var noise = RoomNoise()
            var samples = noise.samples(seconds: 10)
            var utterances: [(name: String, start: Double, end: Double)] = []
            for (i, fixture) in speech.enumerated() {
                let start = Double(samples.count) / 16_000
                samples += try WAVReader.loadSamples(url: fixture.wavURL)
                utterances.append((fixture.name, start, Double(samples.count) / 16_000))
                samples += noise.samples(seconds: [10, 15, 20][i % 3])
            }
            let duration = Double(samples.count) / 16_000

            let detector = try SileroVAD(modelPath: vadPath)
            guard let chunks = await SpeechChunking.chunks(for: samples, detector: detector) else {
                print("\(name): no chunks ✗")
                return false
            }
            let segments = try await engine.transcribe(samples: samples, chunks: chunks, language: "en",
                                                       progress: nil, isCancelled: nil)

            let transcript = segments.map(\.text).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let wer = WERCalculator.calculate(
                reference: speech.map(\.expectedText).joined(separator: " "),
                hypothesis: transcript)
            var problems: [String] = []
            if wer > maxWER { problems.append("WER over \(maxWER)") }
            let repeats = Dictionary(grouping: segments.map(\.text).filter { $0.split(separator: " ").count >= 3 },
                                     by: { $0 }).values.map(\.count).max() ?? 0
            if repeats >= 3 { problems.append("a segment repeated \(repeats) times") }
            // The WER limit alone would let one short utterance go missing.
            for utterance in utterances
            where !segments.contains(where: { $0.start < utterance.end && $0.end > utterance.start }) {
                problems.append("nothing transcribed for \(utterance.name)")
            }
            var previousStart = 0.0
            for segment in segments {
                if segment.start < previousStart || segment.end < segment.start || segment.end > duration {
                    problems.append("segment times out of order at \(segment.start)")
                    break
                }
                previousStart = segment.start
            }

            let audioSent = chunks.reduce(0) { $0 + $1.end - $1.start }
            print("\(name): WER \(String(format: "%.2f", wer)), \(chunks.count) chunks, "
                  + "\(Int(audioSent))s of \(Int(duration))s transcribed \(problems.isEmpty ? "✓" : "✗")")
            if !problems.isEmpty {
                print("  \(problems.joined(separator: "; "))")
                print("  got: \"\(transcript)\"")
            }
            return problems.isEmpty
        } catch {
            print("\(name): ERROR \(error)")
            return false
        }
    }

    private static func flag(_ name: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}

struct Fixture {
    let name: String
    let wavURL: URL
    let language: String
    let expectedText: String
    let maxWER: Double?
}

func discoverFixtures(in dir: URL) throws -> [Fixture] {
    let fm = FileManager.default
    let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    let wavFiles = files.filter { $0.pathExtension == "wav" }

    return try wavFiles.compactMap { wavURL in
        let name = wavURL.deletingPathExtension().lastPathComponent
        let expectedURL = dir.appendingPathComponent("\(name).expected.txt")
        guard fm.fileExists(atPath: expectedURL.path) else {
            print("WARN: no expected.txt for \(name).wav, skipping")
            return nil
        }

        let lines = try String(contentsOf: expectedURL, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else {
            print("WARN: \(name).expected.txt needs at least 2 lines (language + text), skipping")
            return nil
        }

        let language = lines[0].trimmingCharacters(in: .whitespaces)
        let expectedText = lines.dropFirst().joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)

        var maxWER: Double?
        let werOverrideURL = dir.appendingPathComponent("\(name).max-wer")
        if let overrideStr = try? String(contentsOf: werOverrideURL, encoding: .utf8) {
            maxWER = Double(overrideStr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return Fixture(
            name: name,
            wavURL: wavURL,
            language: language,
            expectedText: expectedText,
            maxWER: maxWER
        )
    }.sorted(by: { $0.name < $1.name })
}

/// Deterministic white noise at about -59 dBFS.
private struct RoomNoise {
    private var state: UInt64 = 0x9E3779B97F4A7C15

    mutating func samples(seconds: Int) -> [Float] {
        (0..<(seconds * 16_000)).map { _ in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Float(Double(state % 20_001) / 10_000 - 1) * 0.002
        }
    }
}
