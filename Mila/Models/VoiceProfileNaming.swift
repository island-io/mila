import Foundation
import os

private let voiceLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "VoiceProfile")

/// Connects the names in a `RecordingStore` to the stored voice profiles:
/// naming a speaker teaches the profile their voice, un-naming or renaming
/// takes it back, merging moves it.
///
/// Called once, by `MilaApp.init`. A function of its own rather than closures
/// written there because the order in which the two files are written decides
/// what a crash can leave behind (#433), and closures in an `App` initializer
/// cannot be reached from a test.
@MainActor
enum VoiceProfileNaming {

    static func connect(_ store: RecordingStore,
                        to profiles: SpeakerProfileStore,
                        snapshots: ObservedVoiceSnapshots,
                        settings: VoiceRecognitionSettings,
                        offlineEmbedder: OfflineVoiceEmbedder) {
        /// Weak: the store owns the closures below.
        let speaker = { [weak store] (rawID: String, recordingID: UUID) in
            store?.recordings.first { $0.id == recordingID }
                .map { SpeakerProfileStore.NamedSpeaker(rawID, in: $0) }
        }

        // Save a voice profile when a speaker is named — if the live
        // diarizer observed that speaker *in that recording*, persist it.
        // The store refuses writes while the feature is off; the guard here
        // means an opted-out user's voice isn't so much as looked up.
        //
        // Resolved through the per-recording snapshot keyed on
        // `recordingID`, never against the live pool. `SPEAKER_00` restarts
        // from zero on every `reset()`, so a live-pool lookup silently
        // returned the *current* recording's speaker for a name applied to an
        // older one — writing a stranger's voice into the named profile. A
        // recording with no snapshot resolves to nil and persists nothing,
        // which is the honest answer: its pool is gone.
        //
        // The snapshot holds what was observed in that recording, not the
        // pool's matching centroid — for a seeded speaker the latter carries
        // weight already stored on disk, and folding it back counts it twice.
        // This is the only place voice profiles are written, so a recognised
        // speaker merges exactly once per recording.
        store.onSpeakerNamed = { recordingID, rawID, name in
            guard settings.isConfigured else { return }
            if let observed = snapshots.observation(forSpeaker: rawID, in: recordingID) {
                // Snapshot exists (live or batch) — save immediately.
                profiles.updateProfile(name: name,
                                       embedding: observed.observedCentroid,
                                       sampleCount: observed.observedCount,
                                       for: speaker(rawID, recordingID))
            } else {
                // No observation for this speaker (an old recording, an
                // import, or a batch pass whose extraction hasn't finished).
                // Extract one on demand from their longest segment.
                offlineEmbedder.learnNamedSpeaker(recordingID: recordingID,
                                                  rawID: rawID, name: name)
            }
        }

        // Reverse a profile merge when a speaker is un-named or renamed.
        // Looks up the snapshot for what was merged when the speaker was
        // originally named; if available, subtracts that observation from
        // the old profile. If the snapshot has been evicted, the name is
        // still cleared but the profile is left untouched (safe default).
        store.onSpeakerUnnamed = { recordingID, rawID, previousName in
            guard settings.isConfigured else { return }
            if let observed = snapshots.observation(forSpeaker: rawID, in: recordingID) {
                profiles.subtractObservation(name: previousName,
                                             embedding: observed.observedCentroid,
                                             sampleCount: observed.observedCount,
                                             for: speaker(rawID, recordingID))
            } else {
                // No observation held: the snapshot was evicted (the LRU holds
                // 20 recordings), or this speaker's was never taken. Leaving
                // the profile alone is the safe direction, but it is not a
                // clean outcome — whatever this speaker contributed when they
                // were named STAYS under `previousName`, and the asymmetry is
                // real: `onSpeakerNamed` can still *add*, through
                // `OfflineVoiceEmbedder.learnNamedSpeaker`, which extracts a
                // fresh observation on demand, while nothing can subtract one
                // that is no longer held. So corrections here degrade to
                // under-correcting, never to removing the wrong thing.
                voiceLog.log("un-name: no snapshot for \(rawID, privacy: .public) — profile keeps this recording's contribution")
            }
        }

        // A raw `SPEAKER_NN` whose audio became another speaker's hands its
        // observation over with it. Two things depend on this: the id comes
        // back (`splitSegmentSpeaker` mints the lowest free number) and would
        // otherwise resolve to the previous speaker's voice, and the store
        // has just moved the source's profile contribution to the target, so
        // the target's snapshot has to account for it or a later un-name
        // cannot reverse the whole thing.
        store.onSpeakerIDAbsorbed = { recordingID, sourceRawID, targetRawID in
            snapshots.absorb(speaker: sourceRawID, into: targetRawID, in: recordingID)
        }

        // The hooks above saved the profiles before the library was even
        // handed to its writer. Once it is written, the profiles can stop
        // guarding against the names being lost.
        store.onSpeakerChangeHandedOff = { [weak store] recordingID in
            guard let store else { return }
            profiles.confirmNames(in: recordingID, onceSavedBy: store)
        }
        profiles.forgetUnsavedNamesOfDeletedRecordings(in: store)
    }
}
