# Implementation plan: speech-aware chunking for batch transcription, then the optional Parakeet engine

**Status:** Track A phases A0–A4 done; version one ships off by default (see section 9). Track B not started.
**Issue:** #465. **Branch:** `feat/speech-chunking-batch` (from `origin/main`).
**Date:** 2026-12-16
**Based on:** three local analysis notes that are not in the repo: the VAD chunking analysis (measurements and prototype; its main results are summarised in #465 and in section 2), the FluidAudio/Parakeet Ultra expert panel (engine decision, Option D), and the Parakeet and additional ASR engines analysis.
**Code state read:** `origin/main` at `3117002` (2.0.0-beta.2)

## 1. Goal and order of work

The goal is better transcription quality on calls, with less RAM and CPU. The evidence points to two pieces of work, in this order:

| Track | What | Why this order |
|---|---|---|
| **A. Chunking** | Detect speech, cut the audio into chunks of at most 28 s, and transcribe only those chunks with the existing Whisper engines. Then put the times back. | The prototype passed all five gates. It removes loops and invented text in silence for every language and model. |
| **B. Engine** | An opt-in Parakeet Ultra engine through FluidAudio, for English and for batch transcription only. | Gated on real meeting recordings. Russian stays on Whisper unless real Russian calls show otherwise. Track A helps Track B by letting it skip silence. FluidAudio already handles long files itself: it took the 10-minute file whole in the benchmark. |

**Non-goals:**
- live transcription and dictation;
- the remote (OpenAI-style) engine;
- Intel Macs;
- replacing the Python speaker detection;
- `.milaconfig` / MDM control of the new setting (see 3.5).

## 2. What the prototype established, and what it did not

**Established:**
- **The cause of the built-in VAD's word loss:** the detector does not see quiet speech. Running it on a loudness-normalised copy and cutting the original audio kept 1248 of 1264 words (5.9% error). The plain switch kept about 29%.
- **Dense speech** stayed within 0.5 points of today: English +0.3, Russian −0.2.
- **Loops** were gone.
- **Speaker attribution** on the gap-heavy file rose from 62% to 99.7%.
- **Mixed Hebrew/English file with Hebrew forced:** Hebrew words recovered rose from 42.8% to 64.5%, and English from 13.3% to 35.9%.
- **CPU time over the test set:** 213 s against 286 s today.

**Not established:**
- **10.8% of words deleted** on the gap-heavy file, mostly the first words of a turn.
- **Real calls** were not tested.
- **The ivrit.ai Hebrew model** was not tested.
- **Repeatability:** each setting ran once.
- **Memory** on long files.
- **Noise detected as speech:** the test gaps held only quiet room noise.
- **Integration:** progress, cancel, the shared engine, diarization running in parallel.

**Does not apply to the app:** the prototype's results with language set to "auto". Mila retired "auto": `Mila/Models/RecordingLanguageSettings.swift:17` reads a stored "auto" as Hebrew, and `WhisperEngine.languageParams` passes "auto" only for an empty language string. Every batch run has a fixed language, so detection per chunk is not a concern for the app.

## 3. Track A: design

### 3.1 Pipeline

```mermaid
flowchart TD
  A[Decoded 16 kHz mono samples] --> B{Chunking on for this language and detector loaded?}
  B -- no --> W[Today's path: engine.transcribe, one call, audioCtx 0]
  B -- yes --> C[Loudness-normalised copy, detector only]
  C --> D[Batch-owned SileroVAD: speech segments]
  D --> E{Any speech found?}
  E -- no --> W
  E -- yes --> F[Plan chunks, prototype rules]
  F --> G[Free the normalised copy]
  G --> H[engine.loadIfNeeded batch model]
  H --> I[engine.transcribe chunks: ONE engine call, loop runs inside the engine]
  I --> J[Per chunk: slice original, auto-gain, whisper_full, offset, clamp to chunk, progress, cancel check]
  J --> K[Segments in order, times strictly inside their chunk]
  W --> L[Existing speaker assignment and save]
  K --> L
```

### 3.2 The shared engine: why the chunk loop runs inside it

- Live transcription, dictation and batch share one engine and one loaded model (`TranscriptionService.swift:147`).
- The code already records a race at `TranscriptionService.swift:661-667`: if another caller's load lands between a batch job's `loadIfNeeded` and its `transcribe`, the model is swapped and "a batch job could be transcribed by the dictation's model".
- Today that gap opens once per file. If chunking called `engine.transcribe` once per chunk, the gap would open between every chunk, hundreds of times for an hour-long file. A dictation or a live recording in another language would then silently move the rest of the file to the wrong model.
- **Decision:** add one engine call that transcribes a list of chunks. `WhisperEngine` runs the whole loop synchronously inside the actor, which already runs on its own thread (`WhisperThreadExecutor`) and must not `await` inside. Batch then keeps today's exclusive use of the engine for the whole file: no new swap gaps, and no change to how live and dictation wait behind batch.
- **Protocol detail:**
  - The new method must be declared in the `TranscribingEngine` protocol body, not only in an extension. Otherwise calls through `any TranscribingEngine` use the extension's version and never reach `WhisperEngine`'s; the `unload()` comment in `WhisperEngine.swift` describes the same trap.
  - The extension gives a default that loops over `transcribe`, for test stubs and the remote engine.
  - A test proves `WhisperEngine`'s own method is the one called through the existential.
- The race between `loadIfNeeded` and the first transcribe call is not changed by this work. It is not made worse, and it is out of scope here.

### 3.3 Components

| Piece | Where | Purpose and rules |
|---|---|---|
| `SileroVAD.speechSegments(...)` | `TranscriptionCore/SileroVAD.swift` | Returns `[(start, end)]` in seconds. whisper.cpp reports segment times in centiseconds, so the conversion happens once, here, with a unit test. Detector parameters as in the prototype: threshold 0.5, min speech 250 ms, min silence 200 ms, max speech 28 s (27 s as built, see section 9), pad 100 ms. Returns nil on failure, and the caller then uses today's path. |
| `SpeechChunking.detectionCopy(_:)` | `TranscriptionCore`, new file | Loudness-normalised copy, used only for detection. Prototype rules: frames of 0.5 s; energy floored at 1e-12; noise floor = 10th percentile of frame level; frames more than 12 dB above the floor and above −80 dBFS are raised towards −23 dBFS, gain at most +35 dB; gains smoothed over ±2 frames, interpolated per sample, output clipped to ±1. Uses `vDSP` under `#if canImport(Accelerate)`, with a plain loop otherwise, because the package tests run on Linux in `e2e-transcription.yml` (ubuntu-24.04). |
| `SpeechChunking.plan(segments:duration:)` | same file | Pure function, prototype rules: a detected segment longer than 27.5 s is split hard at 27.5 s; neighbours are joined when the gap is at most 3 s and the result plus padding stays within 28 s; 0.25 s padding each side, clamped to the file; overlaps split at the midpoint, so chunks never overlap; chunks shorter than 0.1 s are dropped. Cutting long regions at their quietest point is **not** in version one. It is an experiment in A2. |
| `TranscribingEngine.transcribe(samples:chunks:language:progress:isCancelled:)` | protocol plus `WhisperEngine` | See 3.2. For each chunk: slice the original samples, apply the engine's existing auto-gain to the slice, run whisper with `audioCtx: 0`, add the chunk's start time, **clamp each segment to its chunk's start and end (a segment starting after the end is dropped)**, report progress weighted by chunk duration, check for cancel between chunks. |
| `BatchSpeechDetector` (owner) | app, owned by `TranscriptionService` | Its **own** `SileroVAD` instance, loaded once from the bundled `ggml-silero-v5.1.2.bin` (about 0.9 MB). It does not share the live path's instance, a local in `MilaApp.swift:1837`: one actor serialises its calls, so an hour-long detection pass would stall the live speech gate. The model path is injected so tests can pass the repo copy. |
| Call site | `TranscriptionService`, local branch near line 1956 | Detection, planning and the chunk call when the setting is on for this language and the detector loaded. Otherwise today's single call, unchanged. The remote branch is untouched. |

### 3.4 Decisions

| Decision | Choice | Reason |
|---|---|---|
| Detector input | Normalised copy; the engine always gets the original audio | The control run proved the cause, and Whisper keeps hearing what it hears today. |
| Engine use | One engine call per file (3.2) | Keeps today's exclusivity; no new model-swap gaps. |
| Segment times | Offset, then clamped to the chunk | The prototype only offset. A segment end past the chunk's real length would overlap the next chunk and break ordering, speaker assignment and seeking. |
| Planner rules | Exactly the prototype's | So A2 can check the production code against the measured results. Changes are A2 experiments. |
| Per-chunk auto-gain | Keep the engine's auto-gain, now applied per chunk | The prototype ran this way. It differs from today (one gain for the whole file), so it goes in the release notes and in a test. |
| Continuous-speech fallback | None in version one | The normalised detector handled dense speech within 0.5 points, and a long whole-file run is where the loop appeared. Revisit with real data. |
| Chunk overlap | None; midpoint split; 0.25 s padding | Longer lead-in (0.7 s / 0.3 s) did not help and hurt dense speech. With no overlap there is no duplicate-word merge. |
| Memory | The chunked path keeps the original buffer | Today `consume samples` avoids a second copy (#403). Peak is now the original plus the transient detection copy (about 230 MB each per hour of audio), then the original plus one chunk. Measured in A2; if over budget, run detection in slabs. |
| Diarization | Unchanged; runs in parallel on the original file | Segment times stay on the original timeline. Covered by a test. |
| Hebrew | Chunking turns on by default for a language only after that language is validated | Hebrew uses a different model (ivrit.ai large-v3), which nothing has tested. See A4 and A5. |

### 3.5 Setting

- **User-facing name:** "Skip silence in long recordings" (working title; UI to be reviewed), in Settings → Models, below the model choices.
- **Wiring:** an app-level settings object, because the Settings UI binds to it. It follows `CLAUDE.md`:
  - created as a `@StateObject` in `MilaApp.init`;
  - injected with `.environmentObject()` into both the main window and the Settings scene;
  - no high-frequency `@Published`;
  - a custom `UserDefaults` suite in tests.
  - It is passed to `TranscriptionService.init` as an optional parameter with a default, as `remoteSettings` is, so existing test call sites compile unchanged.
  - The alternative is a flag on an existing settings object; decide in A3 code review.
- **Key:** `transcription.speechChunking`, written **only when the user toggles it**. When the key is absent, a code-side default applies: off in version one. If that default later changes to on, it applies to every user who never touched the switch, and users who turned it off stay off. That is the intended rollout (A5). Limiting it to new installs would need "off" stored at first launch in version one; this plan does not do that.
- **Per-language default:** the code-side default can be on for validated languages only (for example English and Russian) while it stays off for Hebrew. A user's explicit choice overrides it for all languages.
- **Not added to `.milaconfig` / `ManagedField` in version one.** If admins ask, that needs a `ManagedField` case, an enforcing setter and a disabled control with `ManagedSettingNote`.

## 4. Track A: phases, tasks and gates

**Process** (`.claude/rules/pull-requests.md`):
- Issue #465 is created.
- Work happens on `feat/speech-chunking-batch`.
- The PR carries `Closes #465`.
- Bugbot findings are checked against the code before acting.

### Phase A0: setup (about 0.5 day)

1. Done: issue #465 and the branch.
2. Commit this plan to the branch, so the evidence travels with the work. The three analysis notes stay local.
3. **Repeatability check** in the scratch harness: run the chunked prototype three times on `long_en`, `ami_sparse` and `ru_turns`, and record the spread. Whisper was not repeatable on the long file, so the gates need an error bar.
4. **Noise test set** for A2. Mix non-speech clips into the gaps of `ami_sparse`: typing, music without vocals, music with vocals, fan, door, a TV in another room. Use clips from public sources with a licence that allows this; record the source and licence of each. Keep the timeline of what was inserted where.

### Phase A1: core in the package (about 2.5 days)

Write the tests first (`superpowers:test-driven-development`).

1. **`SpeechChunking.plan`**, table-driven tests:
   - empty input; one segment; a gap of exactly 3 s;
   - an overlap split at the midpoint;
   - a 70 s segment split at 27.5 s steps;
   - chunk ends clamped to the file;
   - a chunk under 0.1 s dropped;
   - a property test over random segments: chunks are ordered, never overlap, and are at most 28 s long.
2. **`SileroVAD.speechSegments`:**
   - the centisecond conversion;
   - speech fixtures give segments, and the silence and noise fixtures from `SileroVADTests` give none;
   - a failure returns nil.
3. **`detectionCopy`**, on synthetic signals:
   - a loud tone, then the same tone 55 dB quieter: the copy brings both near −23 dBFS;
   - digital silence stays silent and yields no NaN;
   - the gain never exceeds +35 dB;
   - the output length equals the input length;
   - the result is identical with and without Accelerate (run on macOS, and the plain loop on Linux CI).
4. **Root-cause regression test**, with real fixtures: loud speech followed by the same speech 40 dB quieter. Assert only that the detector **on the copy** finds both parts. Do not assert that it misses the quiet part on the original audio: that behaviour is the unexplained Silero effect, and the test would break if a model update changed it.
5. **`WhisperEngine.transcribe(samples:chunks:...)`**, tested through `any TranscribingEngine` so the dispatch trap is covered (3.2):
   - offsets added;
   - segments clamped to their chunk, and a segment starting past the chunk end dropped;
   - times only increase;
   - progress only rises and ends at 1.0;
   - a cancel between chunks throws `CancellationError` and stops the loop;
   - `audioCtx` is 0 for every chunk;
   - auto-gain is applied per chunk.
   - Clamping and offsetting are a pure helper, tested without a model; the loop itself uses the tiny model where available.
6. **Default protocol implementation** (the loop over `transcribe`), with a stub engine: the same contract as item 5.
7. **E2E with a real model:** add a chunked mode to the `whisper-e2e` runner (`Packages/TranscriptionCore/Sources/WhisperE2E`), run in `e2e-transcription.yml` with `ggml-tiny.bin`. Fixture: existing speech fixtures with 10–20 s of low-level noise between them. Check:
   - no segment repeated three times or more;
   - the expected words are present (the runner's existing `--max-wer` style threshold);
   - segment times only increase and stay inside the file.
8. Implement until everything passes. `make package-test` locally; Linux CI runs the package tests too.

**Gate A1:** package tests and the E2E run pass on macOS and Linux.

### Phase A2: measurement before integration (about 1.5 days)

1. **Reproduce the prototype:** run the production code on the same seven files. Results must fall within the A0 spread.
2. **Noise:** run on the A0 noise set and count the words Whisper produces inside inserted non-speech, today against chunked. With chunking, the words come from known chunks, so this measurement is reliable here (it was dropped in the analysis only because the built-in VAD moved timestamps).
   - **Gate:** no more such words than today.
   - If it fails, try in this order: a smaller gain cap for the detection copy; a higher detector threshold on boosted frames only; requiring some speech probability on the original audio as well. Re-check dense speech after each.
3. **Memory:** peak resident size on a synthetic one-hour file, today against chunked. Budget: today's peak plus the detection copy. If it is over, implement slab detection (5-minute slabs with 5 s overlap) before going on.
4. **Detector cost:** time and CPU for the copy plus detection on one hour. Budget: under 5% of the transcription time.
5. **Experiments on the 10.8% deletions on `ami_sparse`:**
   - 0.3–0.5 s of low-level noise before each chunk;
   - joining gaps up to 6 s;
   - a lower detector threshold;
   - cutting long regions at their quietest point instead of a hard split.
   Keep a change only if it helps the gap-heavy file without costing dense speech.

**Gate A2:** the prototype is reproduced within the spread; the noise gate passes; memory and detector cost are within budget.

### Phase A3: app integration (about 2 days)

1. The settings object and UI row (3.5), with the accessibility identifier convention the other rows use.
2. `BatchSpeechDetector`, owned by the service, loaded once. If it fails, one log line and today's path.
3. The call site: detection, then `loadIfNeeded`, then the single chunk call (3.2). Cancel is checked during detection too. `ProgressCoalescer` stays as is.
4. **Logging:** counts only, as public numbers: chunks, share of audio sent, detector time. Nothing derived from the audio or the title.
5. **App tests with `StubWhisperEngine`:**
   - setting off: exactly one `transcribe` call with today's arguments, and no chunk call;
   - setting on: one chunk call with the planned chunks;
   - per-language default: Hebrew stays on the old path while it is not validated;
   - a cancel mid-run leaves no `.completed` row;
   - a re-transcription uses the same path;
   - diarization labels land on segments in the original timeline;
   - a dictation or live call issued during a chunked batch job waits until the job's chunk call returns (the swap race in 3.2).

**Gate A3:** `make test` passes (apart from the known tests that need a logged-in Claude or Cursor CLI). With the setting off, the engine calls are identical to today's.

### Phase A4: validation on real recordings (about 1–2 days)

The earlier phases use public test clips only. This step uses real meeting recordings, and it decides the default per language.

1. **A set of 8–12 recordings:**
   - English and Russian calls;
   - at least two with long pauses;
   - at least two where one side is much quieter;
   - at least one with background noise (typing or music);
   - one mixed Hebrew/English recording if available.
   Processed locally; nothing leaves the machine.
2. **Hebrew:** install the ivrit.ai model and run at least two Hebrew recordings. If that is not possible, Hebrew keeps chunking off by default (3.5).
3. **Comparison:** there is no reference text, so compare with today's output after removing loops. List every stretch of today's words missing from the chunked output, with its time range, and listen to each one. Also report the level of each side per recording; the "one side is quiet" idea is still unverified.
4. **Pass conditions, per recording:**
   - no stretch of 5 or more consecutive words missing, unless listening shows today's run invented it;
   - no segment repeated three times or more;
   - no words in stretches of 10 s or more that listening confirms are non-speech, unless today's output has them too;
   - total chunked word count at least 97% of today's loop-free count.

**Gate A4:** every recording in a language passes, so that language can default to on. A failure keeps that language off by default and goes back to A2.

### Phase A5: release (about 1 day)

1. **Beta** with the setting off by default for every language. `RELEASE_NOTES/v<version>.md` (user-facing) says:
   - what the switch does and where it is;
   - that quiet speech is now detected;
   - that loudness is now adjusted per chunk.
2. **Second beta,** after one beta cycle without regressions: the code-side default turns on for the languages that passed A4. It applies to everyone who never touched the switch (3.5). This is a maintainer decision.
3. **Optional, separate issue:** a loop filter for the whole-file path, which collapses the third identical consecutive segment of at least three words.

## 5. Track B: Parakeet Ultra engine (only after Phase A4)

This follows the panel's Option D. Nothing here starts before the B0 comparison on real English and Russian recordings shows that Ultra is clearly better on most English calls.

| Phase | Work | Gate |
|---|---|---|
| B0 evidence | Run Ultra and turbo on real recordings, Whisper with Track A on, scored the same way. Decide Russian separately: Ultra was worse than turbo on Russian read speech, 6.51 against 5.26. Decide whether FluidAudio's speaker detection joins the comparison. | Ultra clearly better on most English calls; otherwise stop. |
| B1 spike, on a branch | `ParakeetEngine` conforming to `TranscribingEngine`, batch only, implementing the chunk call from 3.2 so it can skip silence. FluidAudio pinned exactly, ASR-only traits. Mila downloads the models with SHA-256 checks and an atomic install; FluidAudio runs offline. Speaker assignment per word instead of per segment. CC-BY-4.0 attribution notice. | Tests pass; memory and CPU within budget; a packet-capture audit shows no network calls beyond model downloads. |
| B2 beta | Engine choice per language in the language list, offering only engines that support that language, so Parakeet is never offered for Hebrew. Labelled Experimental, with "Re-transcribe with…". **Depends on PR #392 (user-editable languages) being merged**, because the per-language model choice lives in that list. The model list iterates `WhisperModel.all` today, so engine and model need separating first (`WhisperEngine` is named in 12+ files). | No new crash class; positive feedback. |
| B3 decide | Promote or remove. Live and dictation only after latency is measured. | — |

## 6. Risks

| # | Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|---|
| R1 | Real calls behave differently from the synthetic set (levels, noise, crosstalk). | Medium | High | A4 decides the default per language; the setting is reversible. |
| R2 | Words lost at chunk edges or turn starts (10.8% on the gap-heavy file). | Medium | Medium | A2 experiments; A4 listening check. |
| R3 | The detection copy boosts loud non-speech, Whisper gets noise chunks and invents text (the #26 class). | Medium | High | A0 noise set, A2 noise gate with ordered mitigations, A4 noise recording. |
| R4 | Model swap between chunks (shared engine). | High if built naively | High: wrong model, silently | One engine call per file (3.2); A3 test. |
| R5 | Segment times past the chunk end break order and speaker labels. | Medium | High | Clamp to the chunk; A1 tests; A3 diarization test. |
| R6 | Memory peak rises on long files (original kept, plus detection copy). | Medium | Medium | Measure in A2; slab detection if over budget. |
| R7 | Per-chunk auto-gain changes output on recordings that are fine today. | Low | Medium | Release notes; the dense-speech gate; A4. |
| R8 | Hebrew (ivrit.ai) behaves differently. | Unknown | High for Hebrew users | Hebrew default stays off until validated. |
| R9 | Detector fails or its model is missing. | Low | Low | Falls back to today's path; one log line. |
| R10 | Whisper's own variation hides small effects. | High | Low | Repeat runs in A0; compare against the spread. |
| R11 | Track B: Russian quality drop, hidden network calls, API churn. | See the panel's risk register | — | Per the panel: Russian stays on Whisper by default, network audit, exact pin. |

## 7. Effort and sequencing

| Phase | Estimate | Depends on |
|---|---|---|
| A0 setup, repeatability, noise set | 0.5–1 day | — |
| A1 core, including the in-engine chunk call and E2E | 2.5 days | A0 |
| A2 measurement, including the noise gate | 1.5 days | A1 |
| A3 integration | 2 days | A2 |
| A4 validation | 1–2 days, real recordings | A3 |
| A5 release | 1 day | A4 |
| B0–B3 | Not estimated until B0 returns | A4; B2 also needs PR #392 merged |

The code work through A3 is about 6.5–7 days, up from 5 in the first draft (the in-engine call, the noise set and gate, and the E2E case). These are estimates, not measurements.

## 8. Open items

- [x] GitHub issue and branch: #465, `feat/speech-chunking-batch`.
- [x] This plan is committed with the work; the three analysis notes stay local.
- [x] Name and place of the setting: "Skip silence in long recordings" in Settings → Models, a new settings object (`SpeechChunkingSettings`).
- [x] A4 recordings: 12 real recordings from a Mila library, processed locally; recordings and transcripts are not shared. The ivrit.ai model was not installed, so Hebrew was run with the turbo model only and is not informative.
- [x] Default on: no language. Gate A4 failed (see section 9); version one ships off by default.
- [ ] Whether the whole-file loop filter is worth doing.
- [ ] Track B: the Russian engine, whether to evaluate FluidAudio's speaker detection, the network audit, and which quality problems on real calls Track B is meant to fix.

## 9. Results of A0–A4 (2026-12-16 to 2026-12-17)

Branch `feat/speech-chunking-batch`, one commit.

**Built.** Planner, detection copy, `SpeechDetecting` protocol and `chunks(for:detector:)` (added beyond the plan, so tests can use a stub detector), in-engine chunk loop, `SpeechChunkingSettings` (app-level, off by default), the Settings switch, the service wiring, `whisper-e2e` chunk check.

**Deviations from the plan.**
- No Accelerate; the detection copy is plain Swift.
- The detection copy changed after A4: the noise floor is the 10th percentile of audible frames (above −75 dBFS), a frame more than 12 dB above it is raised to −23 dBFS, and a frame takes the largest raise of itself and its neighbours. No gain cap is needed (the largest raise is under 40 dB).
- The detector's maximum speech length is 27 s, not 28 s. With 28 s a detected stretch could exceed the planner's 27.5 s hard split and be cut mid-word; at 27 s the detector splits long speech at its quietest point first (found by the third code review).
- The A4 word-count rule (97% of today's count) is too blunt: filler words ("uh", "um") and immediate repeats differ between runs. Use counts with those collapsed.

**A1.** Package tests pass with the tiny model. `whisper-e2e` chunked check: WER 0.08.

**A2.** Production code reproduces the prototype exactly on all 7 files. Noise gate passes: on the sparse file, chunked put 1 non-word in non-speech where today's path put 1,033 words. A noisy file costs about 0.8–1.5 WER points; run order alone moves WER by about 1 point. Memory on a one-hour file: chunked peak 2,745 MB against 3,152 MB today; detector alone 680 MB. Speed: never slower; about 2x faster where silence or loops dominate; no gain on dense audio (292 s against 297 s). Detector cost is 2.3–7.9% of today's time, above the 5% target on 4 of 9 runs; not profiled.

**A3.** Full app suite: 2054 tests, 1 failure (`LLMRunnerTests.test_cursor_cli_returns_a_title_for_a_sample_transcript`, needs a Cursor CLI login), 11 skipped.

**A4: gate FAILED.** Quiet speech after loud speech is not detected by Silero. Today's substantive words that fall outside every chunk (first run, variant D rerun): the Russian-speech file 18.5% (15.8%), a 58-minute file 10.1% (9.5%), a 21-minute mic file 9.9%, a 44-minute Russian file 5.1% (5.0%), a dense meeting 3.7%, a 190-minute file 2.8% (1.9%). The missed sentences sit around −55 to −70 dBFS against about −30 dBFS for normal speech in the same files; Whisper reads them because it rescales each window. Six boost variants moved the lost share only between 4.7% and 5.1%, so the boost is not what limits detection. Benefits seen: over the 12 recordings, 1,429 s chunked against 2,875 s today; files with long silences were 2–7.5x faster (a 190-minute file took 88 s against 534 s), dense files about the same; peak memory 4.34 GB against 4.55 GB on the 190-minute file; a "Thank you" hallucination over 34 minutes of silence was removed; a closing conversation after 22 minutes of silence, which today's path missed, was transcribed. Hebrew with the turbo model: both paths produce nonsense, not informative. That file was also the one recording where chunking was slower (603 s against 318 s on a clean rerun): the extra time is spread evenly over all chunks, not caused by a few, and today's path already needed temperature-fallback retries in 19 of 25 windows on it, so more retries per chunk is the likely cause. Not confirmed (the counting run was stopped for low memory), and not relevant while Hebrew uses the ivrit.ai model.

**Decision (2026-12-17).** Option 1: ship off by default, experimental, with the Settings text stating the quiet-speech limit. No language defaults to on. Not tried: rescaling quiet stretches the way Whisper does, or lowering the Silero threshold; either would need a new A4 run.

**Code review.** Two `/code-review medium` runs found no bugs; a third (`high`, with fixes) found the 27 s detector limit above. Comment added on the engine being held for a whole pass (same as one `whisper_full` call today). Not changed: detector loaded on the main actor (about 1 MB model), detection not cancellable and no progress during it (about 12–15 s per hour of audio, measured in A4), the detection copy doubling the audio buffer during detection (both fixable by detecting in windows), a recording where no speech is found going to Whisper whole (by design, pinned by a test), segment clamping in `place`, the toggle applying to Hebrew (the footnote says it is unchecked). Not fixed: a failed detector load is not retried until restart.

**Not verified.** Linux build; the Settings switch in the running app; detector profiling.

## Revision log

- **2026-12-16, first draft.**
- **2026-12-17, A0–A4 results and the ship-off decision added (section 9).**
- **2026-12-17, committed with the work:** status and links updated, the 27 s detector limit, A4 timing and the Hebrew slowdown added.
- **2026-12-16, review fixes:**
  - the chunk loop moved into one engine call (model-swap race);
  - "auto" language findings dropped (retired in the app);
  - segment times clamped to the chunk;
  - noise test set and gate added;
  - Hebrew made a per-language gate;
  - planner rules pinned to the prototype;
  - the default-flip mechanics stated;
  - the batch path owns its detector;
  - the root-cause test asserts only the positive case;
  - a real-model E2E case added;
  - the claim that Parakeet needs chunking corrected;
  - Track B's dependency on PR #392 stated;
  - process text corrected (four notes, no PR until asked, issue #465);
  - the settings object made app-level;
  - A4 pass conditions made concrete;
  - estimates raised.
