# Storage and profile design decisions

Status: agreed direction; implementation details remain open.

## Scope

- Replace file-backed meeting-data storage in the new major version. Provide a storage layer for full read and write functionality, with local SQLite as the first implementation. Plan for a future remote provider; do not retain the existing file-backed engine as a compatibility mode.
- Store meeting metadata, transcripts, summaries, segments, and action items in SQLite for local profiles. Keep audio in managed files outside the database.
- Provide an explicit, non-destructive import from legacy recording folders into a local profile. Preserve the originals and report failures.

## Profiles

- Profiles are independent libraries. Switching profiles changes the displayed library and where new operations start. There is no automatic synchronization or merging.
- A future profile-to-profile import may explicitly copy data; it is not sync.
- A meeting and its recording, upload, and processing jobs remain bound to their originating profile, even when the active profile changes. Switching remains available while work is in progress.
- Block profile removal while jobs are active or unfinished, unless those jobs have finished or been explicitly cancelled. Cancellation must not silently delete library data or temporary audio.
- Removing a profile removes its configuration only, not its local library or remote server data. Library deletion is a separate explicit action.

## Recording and processing

- Create a meeting record in its profile before recording. If a remote profile is unavailable, block recording rather than queueing it offline or falling back to another profile.
- Capture audio on the device first. After recording ends, submit full local paths for all available tracks—microphone, system, and mixed—to the originating profile. Transfer is represented by an `uploading` status.
- A local profile stores audio in its configured managed folder under generated filenames and records the original filenames in SQLite. A future remote provider uploads audio to its server, which manages its own storage and database.
- Retain temporary audio until storage succeeds and on-device transcription results are saved. Preserve it on failure for retry. Local file operations and database writes must be recoverable together; moving files must not violate temporary-audio retention.
- Start on-device transcription only after audio storage succeeds; save processing results to the originating profile. The agreed main sequence is `recording → uploading → transcribing → done`; failure, pause, and recovery states still need design.
- If any audio track fails to store, keep the meeting in an upload-failed state. Retry tracks not yet confirmed stored, safely avoiding duplicates; retain all temporary tracks until processing succeeds.
- Cancelling unfinished work stops retries and processing but preserves the meeting and temporary audio until explicitly discarded.
- After restart, resume incomplete uploads and processing when the originating profile is available. Otherwise surface a recoverable error and allow retry.
- Fetch or stream remote audio on demand for playback and export; temporary downloads are acceptable, but no permanent offline copy is required.

## Open design work

Define the storage interface and schema, failure and cancellation semantics, safe local file transfer, restart recovery, remote authentication and contract, and the treatment of search, MCP, exports, and summary processing. These details are not yet decisions.

## First implementation

This describes what the code does today. It is a starting point for the open work above, not an agreed decision. Code is in `Sources/KaikuCore/Storage/`.

- **Profiles** are listed, with the active one, in `Application Support/Kaiku/profiles.json`, outside any library so that `kaiku-mcp` can read it.
- **A local library** is a folder with `library.sqlite` (WAL) and `audio/<meeting id>/<generated name>`.
- **Read interface** is the `MeetingReading` protocol: list meetings, look up by id or short id, read a meeting's content. There is no public write interface yet; only the legacy import writes.
- **Schema v1** (`PRAGMA user_version`):
  - `meetings`: UUID, short id (`ref`), legacy folder name, `meta` as the full `RecordingMeta` JSON, plus copies of date, title, status and source for queries.
  - `documents`: one row per meeting and kind: transcript, segments, summary, live summary, action items.
  - `audio_files`: track, path relative to the library, original filename.
- **Short ids** are kept from the legacy folder name, so existing chat citations stay valid.
- **Legacy import** only reads the source folders and can be re-run. A meeting already imported (same folder name and date) is skipped and not updated, even if it was since renamed, re-transcribed or summarized in the file library. Calls still recording or transcribing, and calls with unreadable files, are reported per folder and not imported.
- **Not imported:** saved chats (`Chats/`), smart search indexes (`.embeddings.json`, can be rebuilt), and partial results of a failed transcription (`.*.partial.json`, `.*.chunks.json`; without them a retry uploads and pays again).
- **macOS UI** (`Sources/Kaiku/Views/Profiles/`), read-only:

- A picker at the top of the sidebar chooses what the main window shows: **Files** (the recordings folder, unchanged) or a profile. It also creates, renames and removes profiles and imports calls into the shown one.
- A profile shows its own call list (search over title, tags, source and transcript) and a call detail with audio, transcript, summary and action items.
- What the window shows is UI state and resets to Files on launch. It is separate from the registry's active profile, which nothing in the app acts on yet. Opening a call or chat from elsewhere in the app switches back to Files.
- Upstream code is touched in `LibraryView.swift` only: two views wrapped, one line for the picker, two views made non-private.

**Not wired yet:** recording and processing into a profile, editing calls in a profile, chat, smart search, MCP, Spotlight, exports, iOS.
- **Known gaps:** a crash after the audio folder is moved into place but before the database insert leaves an orphan `audio/<id>/` folder. The default `profiles.json` path is under `Application Support/Kaiku`, so a dev build must override it or it will share profiles with the installed app.
