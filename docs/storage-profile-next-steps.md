# Storage profiles: next steps

Working notes as of 2026-12-16, branch `feat/storage-profiles`. Decisions live in [storage-profile-decisions.md](storage-profile-decisions.md), terms in [GLOSSARY.md](../GLOSSARY.md).

## Done

- Profile registry, SQLite library (schema v1), read interface, non-destructive import of legacy recording folders. `Sources/KaikuCore/Storage/`, tests in `Tests/KaikuCoreTests/StorageProfileTests.swift`.
- Read-only macOS UI: profile picker, create/rename/remove, import, call list with search, call detail with audio, transcript, summary. `Sources/Kaiku/Views/Profiles/`.
- Nothing writes to a profile except the import. Recording and processing still use the recordings folder.

## Next, in order

Each step should leave the app usable and **Files** working as before.

1. **Write interface.** Add `MeetingWriting` next to `MeetingReading`: create a meeting, update its metadata and status, save a document, attach audio, delete.
   - Audio file move and database row must be recoverable together.
   - Fix the known gap on the way: a crash between moving `audio/<id>/` into place and the insert leaves an orphan folder.
   - Done when: covered by tests, including a failure between the file and database steps, and a v1 library still opens.

2. **Record into a profile.** Capture to temporary audio as today, then store into the originating profile.
   - Create the meeting row before recording starts. Store the originating profile id with the job; never read the active profile again for that job.
   - Add the `uploading` and upload-failed states. Retry only the tracks not yet confirmed stored.
   - Decide here what "active profile" means in the UI. Today the shown profile (window state) and the registry's `activeID` are separate, and nothing uses `activeID`.
   - Start from `AppState.startRecording` and `stopRecording`.
   - Done when: switching profiles mid-recording still lands the call in the profile it started in.

3. **Transcribe and summarize into a profile.** The pipeline takes a `RecordingFolder` today. Find the narrowest seam that lets it read audio from, and save results to, a `MeetingWriting` without rewriting upstream code.
   - Delete temporary audio only after audio and results are saved.
   - Done when: record, stop, and the transcript and summary appear in the profile with no folder created under Files.

4. **Restart recovery and cancellation.** Resume incomplete uploads and processing on launch (see `AppState.recoverOnLaunch`). Cancelling keeps the meeting and its temporary audio. Block profile removal while it has unfinished jobs (today only a running import blocks it).
   - Done when: killing the app during each of recording, uploading and transcribing loses nothing.

5. **Edit calls in a profile.** Rename, tags, speaker names, delete, re-transcribe, regenerate summary. At this point the separate read-only detail view should probably merge with upstream's `RecordingDetail`, fed by the storage interface.

6. **Search and chat per profile.** Move transcript search to SQLite FTS5 (the list currently loads every transcript into memory to search it). Per-profile smart search index. Scope chat to the shown profile.

7. **Everything else that reads the folder.** `kaiku-mcp`, Spotlight, exports, webhook, auto-cleanup and retention, `kaiku://` URLs. `grep` for `CallLibrary` and `AppSettings.baseFolder` to find them.

8. **iOS.**

9. **Retire Files.** The ADR says the file-backed engine is not kept as a compatibility mode. Only after 1–7, with a first-launch import into a default profile.

## Small UI items

- The shown profile resets to Files on every launch.
- Re-running an import skips calls already imported, so later changes to them in Files never reach the profile. Either offer "update" or say so in the result alert.
- Adding an existing library back works through New Profile with the same folder. It deserves its own "Open Library…" item.
- Saved chats and partial results of a failed transcription are not imported.

## Open questions

Not decided. Each one changes a step above.

- **Cloud transcription.** The ADR describes on-device transcription, but the app also has cloud providers. How do they fit a local profile? (step 3)
- **Short recordings.** The app can trash recordings that are too short. How does that fit "retain temporary audio until storage succeeds"? (steps 2, 4)
- **Live transcription.** Where do live transcript and live summary go while the call is still running? (steps 2, 3)
- **Copy or move** temporary audio into the library. Copy is safer and needs double the space for a while. (step 1)
- **MCP contract.** The MCP tools hand agents a path to `transcript.md`. With SQLite there is no such file. (step 7)
- **Chats.** Do saved chats belong to a profile or to the app? (step 6)
- **Upstream merges.** Steps 3, 5 and 9 touch code upstream changes often. Replacing the file engine outright will make pulling upstream much harder. Worth deciding how far to go before step 3.

## Working on this

- Keep changes in new files where possible. So far the only upstream file touched is `LibraryView.swift`.
- This Mac has Command Line Tools only, no Xcode:
  - `swift build --target KaikuCore` works as is.
  - `swift test` does not run (no XCTest). Tests were run through a temporary shim runner; they have not been run with real XCTest.
  - The app target only compiles after expanding the `@Entry` macros in the `partiti-ui` checkout by hand. Do it in a copy of the tree and don't commit it. `scripts/build-app.sh` needs Xcode.
- A test build needs its own bundle id, Keychain service, recordings folder, models folder and `profiles.json` path, or it shares data with the installed Kaiku.
- The iOS target has not been built with any of this code.
