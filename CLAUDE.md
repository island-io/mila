# Mila

A macOS (Swift/SwiftUI) local transcription app built on whisper.cpp, with optional speaker diarization via pyannote.audio.

## Architecture

- **Build system:** XcodeGen (`project.yml` is the source of truth, not the .xcodeproj)
- **Minimum deployment target:** macOS 14.0, Swift 5.10
- **Key dependencies:** TranscriptionCore (local Swift package wrapping whisper.cpp), Sparkle (auto-updates)
- **Project layout:**
  - `Mila/Models/` — data models and settings (`Recording`, `DiarizationSettings`, etc.)
  - `Mila/Transcription/` — transcription engine, speaker diarizer, exporter
  - `Mila/Views/` — SwiftUI views (ContentView, SettingsView, SidebarView, etc.)
  - `Mila/Resources/` — Info.plist, entitlements, bundled diarization models
  - `Mila/Resources/DiarizationModels/` — bundled pyannote speaker diarization model weights (~31 MB)
  - `MilaTests/` — unit tests
  - `Packages/TranscriptionCore/` — cross-platform Swift package: WhisperEngine (whisper.cpp bindings), WAVReader, WER calculator, and E2E transcription test fixtures
  - `Packages/MilaKit/` — zero-dependency Swift package shared by the app and the `mila-mcp` helper: TranscriptFormatter, the read-only `StoredRecording` mirror of recordings.json, `MilaStoreReader`, the live-transcript snapshot schema, and the MCP tool handlers
  - `Packages/ObjCExceptionCatcher/` — the app's only Objective-C: a `@try/@catch` shim for framework calls that raise an `NSException` on a recoverable runtime condition — `AVAudioEngine.installTap` on a stale format (#385), via `ObjCException.installTap(on:…)` from `Mila/Audio/InputTap.swift`. An `NSException` unwinding into Swift aborts the process. A raise also skips the releases of every Swift frame it unwinds through, so a call that takes an object argument gets its own ObjC wrapper that makes the call inside `@try`; the generic `try ObjCException.catching { … }` is only for closures that own nothing at the raise (#427)
  - `MilaMCP/` — the `mila-mcp` executable (MCP stdio server over Mila's transcriptions), embedded at `Mila.app/Contents/MacOS/mila-mcp`; see `docs/mcp.md`
  - `scripts/` — release/build scripts (make-dmg.sh, etc.)
  - `site/` — the public one-pager, published into the `gh-pages` branch next to the Sparkle `appcast.xml` by `.github/workflows/pages.yml`. Never switch the Pages source to "GitHub Actions": pushes to `gh-pages` would stop being served and the update feed would freeze. See `docs/website.md`

## Conventions

### Environment Objects
New app-wide settings (like `DiarizationSettings`) must be:
1. Instantiated in `MilaApp.init()` as a `@StateObject`
2. Injected via `.environmentObject()` on both the main window and the Settings scene
3. Accepted in tests via a custom `UserDefaults` suite (not `.standard`) to avoid polluting state

**An App-level `@StateObject` must not carry a high-frequency `@Published`.** A `@StateObject` subscribes its owner to `objectWillChange`, and the owner here is `MilaApp` — so every publish re-evaluates the App `body` and re-diffs every scene (window root view, sidebar outline view, `.commands` → main menu), ~10–20 ms each, whatever the body reads. `RecordingSession`'s per-audio-buffer `micLevel`/`systemLevel` and 5 Hz `elapsed` did exactly that and pinned the main thread at 60–75% for whole recordings (#280). Anything that changes at audio or timer cadence goes on its own small `ObservableObject` (`RecordingMeters`, `InputLevelMeter`) that is injected separately and observed only by the leaf view that displays it; the parent keeps read-only passthroughs for one-shot readers. `RecordingSessionMetersTests` counts `objectWillChange` on both objects to pin the split — a round-trip test cannot, because the values read the same whichever object publishes them.

### Python Subprocess Integration
When calling Python ML pipelines from Swift via `Process`:
- Use inline Python scripts via `-c` argument (not bundled .py files) for the main pipeline -- this avoids path-resolution issues with app bundles
- Always separate stdout (JSON data) from stderr (diagnostic logs) -- pyannote and torch emit warnings to stderr that corrupt JSON parsing
- **Drain both pipes concurrently BEFORE waiting for the exit** -- macOS pipe buffers are ~64 KB; if the subprocess fills a pipe before the parent reads, both sides deadlock.
- **Run children through `SubprocessRunner.run`** (`Mila/Actions/SubprocessRunner.swift`), not a `Task.detached` that calls `waitUntilExit()` / `readDataToEndOfFile()`: those park threads of the Swift cooperative pool for the child's whole life (#399). The runner drains both pipes and waits on dedicated threads in bounded slices, and turns a timeout or a Task cancel into SIGTERM then SIGKILL of the child's process group. With `timeout: nil` it waits until the exit or a cancel, so pass a timeout unless the caller can be cancelled. See `.claude/rules/python-subprocess.md`.
- Diarization models are bundled in the app (no HuggingFace token needed). The inline script receives the bundle models path as a CLI argument and loads the pipeline from a local config.yaml with `Pipeline.from_pretrained()`
- **Bundled model directory names must preserve the original HuggingFace model ID structure.** pyannote dispatches embedding backends via substring matching on the path (e.g., `"pyannote"` -> torch, `"wespeaker"` -> ONNX). See `.claude/rules/python-subprocess.md` for details.

### Python / PyTorch Compatibility Patches
The pyannote.audio + speechbrain stack requires two runtime monkey-patches (applied in the inline script):
1. **torch.load `weights_only` patch:** PyTorch >= 2.6 changed the default to `True`, breaking pyannote's checkpoint loading. Patch `torch.load` to force `weights_only=False`.
2. **speechbrain LazyModule patch:** pytorch_lightning stack inspection triggers speechbrain's lazy imports for optional packages (k2_fsa, nlp, huggingface.wordemb). Patch `LazyModule.ensure_module` to return a dummy module instead of raising `ImportError`.

These patches live in `SpeakerDiarizer.swift`'s inline diarize script. If upgrading pyannote.audio or speechbrain, check if these patches are still needed.

### Settings Persistence with UserDefaults
- Use namespaced keys: `"diarization.enabled"`, `"diarization.pythonPath"`, etc.
- For verification/setup state that should survive app restarts, persist a `verified` flag alongside the verified parameter values (path). On launch, restore only if current values match the persisted ones.
- Computed `status` properties must check `verificationStatus` before `lastVerifyResult` -- the persisted verified state should take precedence over nil in-memory verify results on launch.

### Keys and tokens (`KeychainHelper`)
- Go through `KeychainHelper`, never `SecItem` directly. A build with no Apple team ID (`make dmg`, `install-debug.sh`) keeps them through `/usr/bin/security` (`LocalBuildKeychain`), or macOS asks for the keychain password after every new build. The secret goes in on stdin only, never as an argument, and tests never start the real `security`.

### MDM-managed settings (`ManagedSettings`)
- A configuration profile can force the `.milaconfig` keys (nested dictionaries) for the `io.island.whisper.IslandWhisper` domain (docs/mdm.md, #360). `ManagedSettings.loadFromSystem()` reads them once in `MilaApp.init()` — only **forced** values, via `CFPreferencesAppValueIsForced` — and the one snapshot is passed as `managed:` to each settings object that owns a `.milaconfig` field and to `MilaConfigImporter`. A forced flat key (the dotted path, or Mila's own storage key — `ManagedField.storageKey`) counts as managed too, because cfprefsd serves it to every reader anyway. Tests inject a `ManagedPreferencesSource` fake or build a `ManagedSettings` by hand — never read the real domain.
- `ManagedField` is the single list of manageable fields; the parser, the importer's precedence and the tests all iterate it. Each managed property is a computed property over private `@Published` storage whose setter opens with `guard !isManaged(.field)`, so a locked write is refused before anything is stored, published or persisted, and the user's own stored value survives underneath. Never revert in `didSet` (it publishes the rejected value first). A managed `apiKey` never touches the Keychain.
- Ask "is it managed?" only through the owning object's `isManaged(_:)`. Precedence is managed > `.milaconfig` > user: `MilaConfigImporter` derives both its skip list and the filtered config from `ManagedField`. A new `MilaConfig` field needs a `ManagedField` case (`test_everyMilaconfigField_isManageable`), an enforcing setter (`test_everyManagedField_refusesWritesAndPersistsNothing`, an exhaustive switch), and a disabled control with `ManagedSettingNote(field:)` in Settings.

### MCP server (mila-mcp) and MilaKit

- The app persists two cross-process contracts for the embedded MCP helper: `store-location.json` (written by `RecordingStore` on init + relocate — where recordings.json currently lives) and `live/current.json` (the live-transcript sidecar written during recording by `LiveTranscriptSidecarWriter`). Both live at the DEFAULT app-support root and deliberately do not travel with a relocated recordings folder.
- **Any change to what `Recording.encode(to:)` writes into recordings.json must be mirrored in MilaKit's `StoredRecording`** — `StoredRecordingDriftTests` in MilaTests is the tripwire. That includes the NESTED element types (`TranscriptSegment`, `ActionItem`): they encode as objects, so a top-level key-set check sees `segments`/`actionItems` present on both sides however far the elements have drifted, which is how `ActionItem.source` stayed unmirrored. The test compares nested key sets too, each with its own allowlist. Keep `StoredRecording` decoding lenient (`decodeIfPresent` + defaults) so an older helper survives a newer app's schema.
- MilaKit must stay dependency-free (in particular: no TranscriptionCore) — it links into `mila-mcp`, which must not drag in the whisper xcframework. Tool logic lives in `MilaMCPToolHandlers` (pure JSON), not in the executable.
- **The helper is off by default and must stay that way.** A third contract, `mcp-access.json`, carries the user's consent; `MCPAccessGate` fails closed on a missing, unreadable, or malformed file, and `handle(tool:)` re-reads it on *every* call so revoking access bites a server that is already running. `MCPAccessSettings` owns the UserDefaults key (`mcp.enabled`) and mirrors it to that file on change and on every launch. Do not add a cache in front of the gate, and do not let a new tool path skip `handle(tool:)`.
- **Both directions of the gate must fail closed, and they are not symmetric.** Failing to publish `enabled` is safe (the gate keeps denying); failing to publish `disabled` is not, because the previous `enabled: true` file survives a failed atomic write and keeps granting. `MCPAccessGate.set(false, …)` therefore escalates to deleting the file and throws only when access is *still* granted, and `MCPAccessSettings` forces the toggle back ON in that case — never show an off switch that didn't turn anything off.
- **Writing files is a second consent.** `save_transcript` also needs `fileExportEnabled` in `mcp-access.json` (`MCPAccessGate.isFileExportEnabled`, Settings toggle `mcp.fileExportEnabled`, shown only under `enabled` and cleared when it is turned off). A file without the key — every pre-existing grant — means reads only. Same invariants as the read gate: checked in `handle(tool:)` on every call, no cache, and revoking it fails closed the same way (a failed `set(_, fileExport: false)` escalates to deleting the file; `MCPAccessSettings` reads the gate back and forces whichever toggle is still granting back ON).
- **Consent is necessary but not sufficient.** What gets mirrored is `enabled && storeLocationIsDiscoverable`. `RecordingStore` verifies every `store-location.json` write by reading back what an external reader would resolve (`MilaStoreReader.resolvesActiveStore`) — because `relocateRecordings` switches the live paths *before* writing the pointer and leaves the old store on disk, so a failed write leaves the helper reading a store the app has stopped writing to. Relocation is deliberately NOT rolled back (the preference is persisted upstream, so a rollback wouldn't converge); access is paused instead and returns on its own once the pointer verifies.
- Anything the MCP surface exposes must agree with `listRecordings`' trashed filter — `recording(id:)` excludes trashed rows too, so a retained UUID is not a way back into a deleted transcript. Keep that invariant in `MilaStoreReader`, not in the handler.
- `stopRecording` publishes the live sidecar's `completed` + `final_recording_id` handoff only *after* the final `store.update` and only if that update reported success (`update(_:)` returns whether the `.txt` sidecar and recordings.json both landed). Both the ordering and the success check exist because `MilaStoreReader.transcriptText` reads the sidecar first, so a premature or unverified handoff points a client at a stale transcript.
- The gate is a **consent** control, not a privilege boundary — `mila-mcp` runs as the user and could read the store regardless. Describe it that way in UI and docs; claiming it contains a hostile process would be false.
- `MilaDataSource` is the seam that keeps the architecture reversible: `FileBackedDataSource` is the only implementation, and swapping in a socket-backed one (Mila serving a local API) should not require touching the handler bodies. Reading files directly is a deliberate choice — it keeps transcripts readable while Mila is closed. See `docs/mcp.md` for the full reasoning.
- **`MilaStoreReader` stays stateless and `Sendable`; `searchTranscripts` gets cheap by doing less, not by remembering.** Three things make the cost survivable and all are easy to undo by accident. `TranscriptFormatter.plainText` takes `fallback:` as an `@autoclosure`, so `namedTranscript` reads a recording's `.txt` sidecar only when NO segment carries a speaker label — hoisting that expression into a `let` puts one wasted file read back on every recording a search touches. `sort: .createdAt` traverses in output order and stops at the `limit`-th hit; `sort: .relevance` cannot (ranking by match count has to score everything) and **must keep scoring every candidate** — capping the candidate set loses the best hit in a large store silently, which is a worse answer rather than a cheaper one. And relevance scores WITHOUT rendering: `rawScore` counts the query against the raw segment strings the decode already produced, so the formatted transcript is built only for the hits that come back (#241). `MilaStoreReaderTests` pins all three by counting sidecar reads and renders through internal `SidecarReader` / `TranscriptRenderer` seams — discarded work is invisible in the results, so nothing else can see it. See #201, #241.
- **`rawScore`'s shortcut is a proof, not a heuristic, and the proof is about whitespace.** `plainText` joins pieces with `": "`, `" "` and `"\n"` — every separator contains whitespace — so a run of the query with no whitespace in it can never straddle two pieces, and can be looked for in the raw pieces instead. Hence: a whitespace-free query gets an exact count summed over segments; any other query gets its longest whitespace-free run used only to rule the recording OUT. Two cases deliberately fall back to rendering — a recording with no speaker labels (its transcript is the sidecar, so answering means reading the file anyway) and a query a speaker label carries (labels are counted once per TURN, which the flat segment list does not describe). Widening the shortcut past that reasoning changes search results, so `test_scoring_from_raw_segments_agrees_with_the_rendered_count` compares the two counts directly over a store built to hit every case.

### Sharing recordings between users (`.milashare`)

- A `.milashare` is a zip (`ZipArchiver`, via `ditto`) with **three fixed entry names**: `manifest.json`, `audio.wav|m4a`, `transcript.txt`. `RecordingShareImporter` reads only those names and verifies the audio's size and SHA-256 against the manifest; the library filename is minted on the receiving side. Do not add a code path that reads an entry by a name taken from the archive.
- **The archive's central directory is checked BEFORE `ditto -x` runs, and that check must stay in front of it.** `ditto` inflates every entry it finds with no way to say which or how much, so `ZipArchiver.listEntries` (a native parser — no text output to misparse, type bits available) feeds `RecordingShareImporter.validateEntries`, which requires exactly the fixed names, each a regular file, the text entries under `maxManifestBytes` / `maxTranscriptBytes` and the declared total under `maxUncompressedBytes`; a zip bomb or a stray 40 GB entry is refused having cost one read of the directory. A declared size can lie, so the caps are re-checked against the extracted files before they are read (`requireSize`) and the audio's real size against the manifest; the listing can lie too (`ditto` follows the LOCAL headers), so `requireExtractedEntries` requires the staging directory to hold exactly the declared names once it has run. What this does NOT bound is an entry whose header lies small while its deflate stream inflates large — stopping that needs an inflater with a byte budget, which `ditto` is not.
- **`ShareManifest.RecordingPayload` is a deliberately separate DTO, not `Recording`'s Codable.** The share format is a second cross-version contract (sender build ≠ receiver build), independent of the `recordings.json` contract. `ShareManifestTests.test_every_recording_key_is_shared_or_deliberately_excluded` is its drift tripwire: a new `Recording` field must either be carried or allowlisted there with a reason. Do not "simplify" the payload back to `Recording`.
- `Recording.sharedBy` / `sharedAt` ARE persisted in `recordings.json` (attribution; `encodeIfPresent`, so non-shared recordings encode byte-identically) and are therefore mirrored in MilaKit's `StoredRecording` and exposed as `shared_by` by `list_recordings`. They do not change `source` — a shared Zoom meeting is still a meeting.
- Imports go through `RecordingStore.upsertImported`, never `add`: it replaces by id or inserts at the recording's own `createdAt`, and is the one entry point that guarantees a UUID appears at most once (every lookup is `firstIndex(where: id ==)`, so a duplicate would shadow). Audio is copied to `<dest>.partial` and renamed in the same main-actor turn as the store write so a crash can't leave a `.wav` for `recoverOrphanRecordings` to resurrect. **`recordings.json` is the commit point for the whole import.** The voice-profile plan is applied BEFORE the row (the row's labels come out of its `nameMapping`), so `confirm()` applies it inside `SpeakerProfileStore.staged { }` — memory only, `speaker-profiles.json` untouched — and `commit`s it after `.saved` / `.savedWithoutTranscript` or `discard`s it on `.notSaved`. A failed or crashed import must leave no fold, no new profile and no import token on disk, or the retry reads as "already imported" (#319, #329); a crash between the row and the profile commit loses only the merge, which a re-import redoes. Do not move the profile write back ahead of the row. Separately, a `speaker-profiles.json` that `load()` could not parse is moved aside to `speaker-profiles.damaged-<timestamp>.json` by the first `save()`, never written over; those copies count toward `hasStoredProfilesOnDisk` and `deleteAllProfiles` removes them.
- Voice profiles travel only when the sender ticks the opt-in (`SharedSpeakersExportSelection.includeProfiles`, default off, never persisted). On import, `SpeakerProfileImportResolver` matches each shared voice against every local profile by cosine similarity; the suggestion only seeds `Row.target`, and **every row's menu must keep offering every local profile, "add as new" and "skip"** — only the hard blockers (voice recognition off / not ready, unknown model, wrong width, invalid profile) remove it. `VoiceProfile` carries an `embeddingModel` stamp (legacy rows resolve to `SpeakerEmbeddingModel.current`, valid only while a single model has ever shipped) and `importedShares` tokens that make re-importing a bundle a no-op; the tokens live on the profile so deleting it forgets them.

### Menus

- A view gets the microphones from `InputDeviceList.shared`, never from `AudioDeviceManager.inputDevices()`: Core Audio can take 30 seconds a question, and on the main thread that freezes the whole app.
- A menu with Mila's own look uses `.milaMenu(style)`, never `.menuStyle(.button)` directly: before macOS 27 VoiceOver's press doesn't open such a menu. `MeetingPromptLanguageMenuTests` opens one that way on CI.
- Every recording row in a list is a `RecordingRow`: ⋯ and then delete under the pointer, and the same as VoiceOver actions. The ⋯ opens `RecordingMenu`, a `PopoverMenu` drawn by Mila. Rows have no right-click menu, and with several rows checked only the bar below the list acts.
- `MilaAppDelegate.applyChrome` runs on every window of the app, and the menu bar item is one of them. Whatever it sets must skip windows without a title bar (`isChromeExempt`).

### Deleting

- Recordings go to the trash through `ToastCenter.moveToTrash` and folders are deleted through `ToastCenter.deleteFolder`, so every delete in the window has an Undo.
- The trash ends the recording's job (`RecordingStore.trashed` → `TranscriptionService.stopForTrash`): a first transcription waits and goes on after a restore, a re-process is undone.

### The main window's width

- The window goes down to 620 points without the sidebar and 840 with it (`MainWindowSize`). Look at a new page or card at both.
- It is a `Window`, not a `WindowGroup`: a group opens another window for every file opened from Finder, with the same dialog in each. Closing it only hides it, so what shows a dialog there calls `restoreMainWindow()`.
- macOS never shrinks a toolbar item: what doesn't fit goes behind ">>", Stop included. A toolbar item that is new or gets wider must be counted in `ToolbarRoom`, where names get shorter and buttons lose their text first.

### Languages

- `RecordingLanguage` is every language in whisper's own table, not two cases. A menu shows `RecordingLanguageSettings.choices` and ends with `MoreLanguagesButton`; never list `RecordingLanguage.all` outside `AddLanguageSheet`. Hebrew has its own model, everything else uses the general one, and the Hebrew model never stands in for a language other than English.
- For layout ask `isPredominantlyRTL` / `RecordingLanguage.isRTL`. `isPredominantlyHebrew` is only for words Mila adds in Hebrew: Arabic is right to left too.

### Re-process

- One AI call writes the summary and returns the name and the folder (`RecordingOrganizer.summaryRules`, `Answer.take`). The rules are left out of `SummaryInputs`' comparison on purpose: a folder made or a name typed during the call must not cost a second summary. `Answer.take` has to remove every trace of them from the summary; a new shape a model comes up with is a new line in `NameWithSummaryTests`. The organizer's own call is only for when that gave no name.
- `TranscriptionService.reprocess` is the one way to run a recording again from the UI: transcript, then summary, then name. The wish is kept as `PendingOrganizing.isRedo`, so it survives a relaunch and also runs while the AI doesn't work by itself; a run that is stopped or fails puts back what was still to do before it (`restoreRetranscriptionPriorState`). Asking for it ends what `RecordingOrganizer` is doing about the old transcript (`reprocessingStarted`), and a run that ends without a new one gives that its turn back (`rerunEndedWithoutTranscript`).
- It never replaces a name the user typed: `Recording.isNamedByUser`, set by `RecordingStore.rename`. A name Mila gives must pass `byUser: false`. Replacing any other name shows a message with Undo, because rows from before the flag can't say who named them.

### Quitting while recording

- Quit doesn't save a running recording as Stop does: it closes the audio, and the next start recovers it. What only the running app knows (name, folder, language, source, app, meeting, notes for the summary, whether the AI may have it) is in `RecordingNote`, a small file beside the audio, written at the start and when one of these changes. A new thing the user can set for a running recording goes in there too, or a quit loses it.
- The note is removed only once the row is in `recordings.json`. Recovery reads it as untrusted: a bad one gives a plain "Recovered recording".

### Folders and the calendar event

- `FolderSorter` sorts old recordings when the user asks, `RecordingOrganizer` files new ones. Whatever moves recordings for the AI must tell `FiledHistory` (`add` or `moved`), or each move reads as a correction by the user and is taught to the AI.
- The sorter saves its job (`folder-sort.json`: what is left, where everything was) BEFORE it moves anything, and moves only rows still in the folder they had at the start. Undo needs both.
- "All recordings" is everything and never opens. What is in no folder is under "No folder", the last row, there only while something is in it or it is open (a `List` whose selected row goes away loses its page). A place for a recording comes from `SidebarSelection.place(of:)`.
- A sort looks twice: what fit in no folder gets folders picked just for it, once. New fields of its saved job are optional, or a sort that is going on is lost with the update.
- `Recording.meetingInvite` is what the calendar says about the meeting. Anyone can send an invitation, so prompts get it only through `MeetingInvite.facts()`. It is not in `StoredRecording` or a `.milashare` (allowlisted in both tests): it names people who may not have been there.

### Speaker name suggestions (#348)

- `SpeakerNameSuggester` proposes names for unnamed speakers — "Your name" (`SpeakerIdentitySettings`, Settings → Speakers) for the single voice on a `.microphone`/`.voiceMemo` recording, and names an LLM finds stated in the transcript. **It only ever writes `Recording.speakerNameSuggestions`, never `speakerNames`.** Accepting goes through `RecordingStore.acceptSpeakerNameSuggestion` → `setSpeakerName`, the normal rename path, so a voice profile learns a name only after the user accepts it. Do not add a path that applies a suggestion automatically: a wrong name folded into a profile auto-names that voice in every future recording.
- Every LLM mapping needs evidence about THAT speaker: `parseSuggestions` keeps an entry only if its quote (two or more words) states the name as a whole word and is either a self-introduction in the speaker's own turn (`isSelfIntroduction`) or the name addressed as a vocative in the turn right before theirs (`addressesByName`) — never the previous speaker introducing themselves. Ambiguous answers and names another speaker already has are dropped. Widening that is a behaviour change, not a cleanup.
- `retireSpeaker` drops the retired id's suggestion and `splitSegmentSpeaker` treats suggestion keys as used ids, so a stale suggestion can never land on an unrelated voice. A transcript edit (`applyTranscriptEdit`) drops suggestions whose speaker has no lines left or whose quote was on a removed line (`speakerNameSuggestionsSurvivingEdit`).
- Meetings get no "me" suggestion on purpose: `RecordingSession` mixes mic and app audio into one mono track, so nothing downstream can tell which diarized speaker is the local user.
- `speakerNameSuggestions` is keyed by raw speaker id, so every pass that re-keys ids clears it alongside `speakerNames`. It is deliberately NOT mirrored in MilaKit's `StoredRecording` nor carried in a `.milashare` (allowlisted in both tripwire tests): those surfaces expose confirmed names only.

### Speaker names and voice profiles (#433)

- A label is not a person: `SpeakerLabels.isGeneric` ("Speaker A", "דובר א׳", `SPEAKER_03`) is refused by `SpeakerDirectory` and `SpeakerProfileStore`, and old ones are removed when either loads. A new place that remembers names across recordings must ask it too.
- While recording, `SPEAKER_NN` ids go by who talks first; a saved voice gets one when it is first heard. Show `LiveTranscriber.shownNames`. Never write a recognized name into `speakerNames`: Stop hands those over as typed by the user, and the voice would be learned twice.
- Naming a speaker saves `speaker-profiles.json` first and `recordings.json` in the background after it (`RecordingStore.persistSpeakerChange`), so a crash can keep the voice and lose the name. Each contribution is therefore saved together with a note, `VoiceProfile.unsavedNames`, in the same atomic write; `SpeakerProfileStore.confirmNames` drops the note once the library is on disk (`RecordingStore.whenSaved`), and a note still there after a relaunch makes the next naming in that recording replace the contribution instead of adding to it. A new path that folds a named speaker's voice in must pass `for:` to `updateProfile`, and call `confirmNames` if it runs after the name was handed to the writer.
- `confirmNames` skips notes left by an earlier session: the naming that replaces one may still be extracting the voice, and forgetting the note first counts it twice.
- The hooks between the two stores are in `VoiceProfileNaming.connect`, not in `MilaApp.init`, so `SpeakerNamingCrashSafetyTests` runs the real wiring. It crashes at each step by copying the folder and opening new stores on the copy. The notes are never part of a `.milashare`.

### Setup, and people who upgrade

- `SetupGuide` shows once to new users and once to people who used Mila before (`isUpgrade`, with their own texts and the question about folders). A new question for people who upgrade goes in there, or in the one card on Home (`HomeSetupCard`) when it has to wait. Never in a window or alert of its own.
- "Seen" is `setup.finished`. Don't read `setup.done`: test versions set it for people who never saw the setup. A test run shows nothing by itself and saves nothing.
- Connecting an AI is for new recordings: whenever none was ready and now one is, `LLMSettings` sets `automaticSince`, and nothing older is sent by itself. Everything that sends without being asked checks `LLMSettings.isFromBefore(_:)`, not `createdAt`: a Voice Memo that comes in today can be years old (`Recording.arrivedAt`), and what the user asked for goes out whatever its age. Change "Another model" through `LLMSettings.endpoint`, not field by field, or an incomplete one that becomes ready skips that. A check whose page was left must end (`AIConnector.reset`).
- Buttons in setup that start something (`Turn it on`, `Sort N recordings`) have no Return key and ignore the second click of a double click.

### Calendar, Slack and Gmail through the user's AI program (`Mila/Assistant/`)

- Mila holds no Google or Slack sign-in. `ToolConnections` stores only which server to use and who the user is there; the user's own `claude` does the calls.
- **Every `LLMRunner.run` gets no tools unless the caller passes `access:`** (`ToolAccess.none` is the default). Names, summaries, folders and drawings read the transcript, which is untrusted, so never give them tools. Only a user's own quick action uses `.full`.
- **A tool call goes through `ToolGate`.** It allows only the listed tools of the listed servers. For a send, Mila writes the whole input itself (recipient and text), the gate puts it in place of whatever the AI wrote, and lets one call through, ever. Recipients come from settings or the calendar event, never from the transcript or an answer. `permissions.ask ["mcp__*"]` keeps it closed when hooks are switched off; keep it in both the gate and the server list.
- A line the user deletes takes the slides with it: `applyTranscriptEdit` drops the saved ones, and `VisualsController.linesRemoved` the ones on screen and an answer still on its way, which would otherwise be saved over them.
- `AfterMeetingRunner` decides what happened from the gate's files, not from what the AI says. A call that started but was not confirmed becomes `maybe` and is never repeated unless the user asks. `sending` is saved with `persistNow` before anything leaves the Mac. Deleting the recording closes the gate and ends the program if no call has started; `RecordingStore.restored` (undo) sends it after all.
- `Recording.afterMeeting` is written only by `RecordingStore.setAfterMeeting`; `update` keeps the live value, so a stale copy can't undo a send. Replacing a recording from a `.milashare` keeps what was done and drops what was waiting; a split leaves it all on the first part. It is not in `StoredRecording` or a `.milashare` (allowlisted in both tests).
- A call Mila makes itself runs inside `llm.withModel(llm.modelChoice(for:liveAI:))`, never with `model(for:)` alone: an older program, a smaller plan or a company setup can refuse Mila's default model, or quietly use a dearer one. A model the user or their organization chose is a single name there, so it is never replaced.
- Connecting an AI edits nothing that is in use until the new one answered (`AIConnector.connect`, `ModelEndpoint` as the draft). Changing `LLMSettings.tool` clears the program path, extra options and model, which belong to the old program.
- A Claude older than `ToolGate.oldestClaude` can't do this. Mila's own copy (`ClaudeManagedInstall`) is updated without asking, inside `ClaudeProgram.servers()`; the user's own only when they press "Update Claude". Every run that uses servers needs `ToolGate.environment`, or a slow one is reported as "pending" with no tools and a long answer is replaced by an error. Read a tool's answer from the gate's receipt first: what Claude prints about it differs between versions.
- "Something else" may use only tools the user ticked, and `CustomTools` never offers ones that write to people.

### Tests

- `TranscriptionService` now requires a `diarizationSettings:` parameter. In tests, always pass `DiarizationSettings(defaults: .init(suiteName: "TestClassName.diarization")!)` to isolate from user defaults.
- Run tests with `make test` or via Xcode. Package tests: `make package-test` (TranscriptionCore + MilaKit).
- **Most `RecordingStore` mutations write `recordings.json` in the background** (`persist()` → `RecordingLibraryWriter`, coalesced, off the main actor; #406). A test that reads the file, or points `MilaStoreReader` / `MilaMCPToolHandlers` at it, right after a mutation must call `store.waitForPendingWrites()` first; a second `RecordingStore` over the same folder needs nothing (`load()` waits). `persistNow()` is the synchronous path, kept where a caller acts on the result (`update`, `upsertImported`, compression, transcript edits, `load()`'s rewrite of a migrated or damaged file), for deletions, which must be gone from mila-mcp's view when the call returns, and for what must survive a crash: `add` (orphan recovery rebuilds a lost row from its audio without its metadata), folder rename/delete, deferring a transcription, and an audio trim. Naming, merging and reattaching speakers are background writes too, made crash-safe on the voice-profile side (see "Speaker names and voice profiles"). The full list is on `persistNow()`. Moving a caller between the two changes a contract, not just timing.
- `AppSceneChurnTests` (CI-only, `MILA_APP_CHURN_E2E=1`) pumps 12 s of fixture audio through the HOST app's real `RecordingSession` and asserts a publish budget per App-level `@StateObject`, via `AppSceneChurnProbe` (DEBUG-only: counts `MilaApp.body` evaluations and registers every App-level object by name). It exists because the #280 class of regression — one object publishing per audio buffer, the App scene re-diffing each time — is invisible in logs and only shows up in Activity Monitor. Keep it count-based: publish counts are deterministic on a loaded runner, a CPU threshold is not (the CPU fraction is asserted only as a wide backstop). Adding a new App-level `@StateObject` needs no change here — `MilaApp.init` registers them by pattern.

## Release Process
- **Release notes are REQUIRED, first.** Every release must add
  `RELEASE_NOTES/v<MARKETING_VERSION>.md` (Markdown, user-facing). This file
  becomes the Sparkle appcast `<description>` — i.e. the in-app "What's New"
  popup users see on update. Without it that popup is blank ("a new version is
  available" with no changelog). The signing pipeline runs
  `scripts/check-release-notes.sh <version>` **before building** and FAILS the
  release if the file is missing/empty/boilerplate, so this can't be skipped.
  Do NOT rely on the `project.yml` changelog comment or the GitHub Release body —
  neither feeds the appcast. See `RELEASE_NOTES/README.md`.
- Version is bumped only in `project.yml` (`MARKETING_VERSION` +
  `CURRENT_PROJECT_VERSION`). `Info.plist` inherits both via
  `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` — never hardcode
  literals there.
- Tags are `v`-prefixed: `v1.2.8`. `CURRENT_PROJECT_VERSION` (the build
  number) must increase monotonically — Sparkle keys updates on it.
- A local DMG for testing: `make dmg VERSION=<x.y.z>` (the explicit
  `VERSION=` is required — see the build skill). It signs with the persistent
  "Mila Local Dev" cert when that cert exists in the login keychain (created
  by `scripts/install-debug.sh`; keeps TCC mic/recording grants across
  installs) and falls back to ad-hoc otherwise. To force an ad-hoc build —
  e.g. to test the Gatekeeper right-click → Open first-launch prompt — run
  `CODESIGN_IDENTITY=- make dmg VERSION=<x.y.z>`.
- Notarized, signed release builds and Sparkle appcast publishing are produced
  by a separate, private signing pipeline maintained by the original authors;
  that toolchain is not part of this repository. Forks that want notarized
  builds should sign with their own Apple Developer ID and publish their own
  appcast (see `SUFeedURL` / `SUPublicEDKey` in `project.yml`).

### Beta releases (Sparkle beta channel)
- Publishing a beta takes nothing extra: set `MARKETING_VERSION` to a
  pre-release version (e.g. `1.9.2-beta.1`), add
  `RELEASE_NOTES/v1.9.2-beta.1.md`, and tag `v1.9.2-beta.1`. There is **no**
  Jenkins parameter and **no** manual appcast edit.
- Beta-ness is derived from the `MARKETING_VERSION` string by the signing
  pipeline: a bare `X.Y.Z` becomes a normal GitHub Release with no
  `<sparkle:channel>` (offered to everyone); any `-suffix` becomes a GitHub
  Release with `prerelease=true` and an appcast item tagged
  `<sparkle:channel>beta</sparkle:channel>`, offered only to users who ticked
  Settings → Updates → "Enable beta version".
- `beta` is the **only** channel the app's Sparkle delegate recognises
  (`allowedChannels(for:)` in `Mila/App/MilaApp.swift` returns `["beta"]` or
  `[]`), so `-alpha` / `-rc` versions are tagged `beta` too — there is no
  separate alpha or rc channel.
- An appcast item that should be a beta but is missing the channel tag is
  offered to every user (this happened with 1.9.2-beta.1 on 2026-07-30).
