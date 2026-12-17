import Foundation
import SQLite3

/// A local profile's library: `library.sqlite` for meeting data and `audio/` for the recordings.
public final class LocalLibrary: MeetingReading, @unchecked Sendable {
    public static let databaseName = "library.sqlite"
    public static let audioDirectoryName = "audio"
    static let schemaVersion = 1

    enum DocumentKind: String {
        case transcript, segments, summary
        case liveSummary = "live_summary"
        case actionItems = "action_items"
    }

    /// An audio file already placed in the library, about to be recorded in the database.
    struct StoredAudio {
        let track: AudioTrack
        /// Relative to the library folder.
        let path: String
        let originalName: String
    }

    public let directory: URL
    private let db: OpaquePointer
    private let lock = NSLock()

    /// Opens an existing library.
    public static func open(at directory: URL) throws -> LocalLibrary {
        let file = directory.appendingPathComponent(databaseName)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw ProfileError(message: "There is no Kaiku library in \(directory.path).")
        }
        return try LocalLibrary(directory: directory)
    }

    /// Opens the library in `directory`, creating the folder and the database if needed.
    public static func create(at directory: URL) throws -> LocalLibrary {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(audioDirectoryName),
                                                withIntermediateDirectories: true)
        return try LocalLibrary(directory: directory)
    }

    private init(directory: URL) throws {
        self.directory = directory
        var handle: OpaquePointer?
        let path = directory.appendingPathComponent(Self.databaseName).path
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw ProfileError(message: "The library at \(path) could not be opened (SQLite error \(code)).")
        }
        db = handle
        // The app and kaiku-mcp are separate processes reading the same file.
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys = ON")
        try migrate()
        try execute("PRAGMA journal_mode = WAL")
    }

    deinit {
        sqlite3_close(db)
    }

    private func migrate() throws {
        try transaction {
            let version = try query("PRAGMA user_version") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
            guard version <= Self.schemaVersion else {
                throw ProfileError(message: "This library was made by a newer Kaiku. Update the app to open it.")
            }
            guard version < 1 else { return }
            // `meta` is the whole RecordingMeta as JSON, so new fields need no migration.
            // The other columns of `meetings` are copies kept for sorting and filtering.
            try execute("""
                CREATE TABLE meetings (
                    id          TEXT PRIMARY KEY,
                    ref         TEXT NOT NULL,
                    legacy_name TEXT,
                    date        REAL NOT NULL,
                    title       TEXT NOT NULL,
                    status      TEXT NOT NULL,
                    source      TEXT,
                    meta        TEXT NOT NULL,
                    UNIQUE (legacy_name, date)
                );
                CREATE INDEX meetings_by_date ON meetings (date);
                CREATE INDEX meetings_by_ref ON meetings (ref);
                CREATE TABLE documents (
                    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    kind       TEXT NOT NULL,
                    body       TEXT NOT NULL,
                    PRIMARY KEY (meeting_id, kind)
                );
                CREATE TABLE audio_files (
                    meeting_id    TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    original_name TEXT NOT NULL,
                    track         TEXT NOT NULL,
                    path          TEXT NOT NULL,
                    PRIMARY KEY (meeting_id, original_name)
                );
                PRAGMA user_version = 1;
                """)
        }
    }

    // MARK: Reading

    public func meetings() throws -> [Meeting] {
        try locked {
            try query("SELECT id, ref, meta FROM meetings ORDER BY date DESC", row: Self.meeting)
        }
    }

    public func meeting(id: UUID) throws -> Meeting? {
        try locked {
            try query("SELECT id, ref, meta FROM meetings WHERE id = ?", [id.uuidString], row: Self.meeting).first
        }
    }

    public func meetings(ref: String) throws -> [Meeting] {
        try locked {
            try query("SELECT id, ref, meta FROM meetings WHERE ref = ? ORDER BY date DESC", [ref.lowercased()], row: Self.meeting)
        }
    }

    public func content(of id: UUID) throws -> MeetingContent? {
        try locked {
            // One snapshot for all three reads, even if another process writes in between.
            try transaction(immediate: false) {
                let key = id.uuidString
                guard try !query("SELECT 1 FROM meetings WHERE id = ?", [key], row: { _ in true }).isEmpty else { return nil }
                let rows = try query("SELECT kind, body FROM documents WHERE meeting_id = ?", [key]) {
                    (Self.text($0, 0), Self.text($0, 1))
                }
                let docs = Dictionary(uniqueKeysWithValues: rows)
                func decoded<T: Decodable>(_ kind: DocumentKind, as type: T.Type) throws -> T? {
                    try docs[kind.rawValue].map { try JSONDecoder().decode(T.self, from: Data($0.utf8)) }
                }
                let audio = try query("SELECT track, path, original_name FROM audio_files WHERE meeting_id = ? ORDER BY original_name", [key]) { row in
                    guard let track = AudioTrack(rawValue: Self.text(row, 0)) else {
                        throw ProfileError(message: "Unknown audio track \"\(Self.text(row, 0))\" in the library.")
                    }
                    return MeetingAudio(track: track, url: try self.url(forStoredPath: Self.text(row, 1)),
                                        originalName: Self.text(row, 2))
                }
                return MeetingContent(
                    transcript: docs[DocumentKind.transcript.rawValue],
                    segments: try decoded(.segments, as: [Segment].self),
                    summary: docs[DocumentKind.summary.rawValue],
                    liveSummary: docs[DocumentKind.liveSummary.rawValue],
                    actionItems: try decoded(.actionItems, as: [ActionItem].self) ?? [],
                    audio: audio)
            }
        }
    }

    /// Stored paths are relative and must stay inside the library folder.
    private func url(forStoredPath path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == Substring(Self.audioDirectoryName), !parts.contains(".."), !parts.contains("") else {
            throw ProfileError(message: "Invalid audio path in the library: \(path)")
        }
        return directory.appendingPathComponent(path)
    }

    private static func meeting(_ row: OpaquePointer) throws -> Meeting {
        guard let id = UUID(uuidString: text(row, 0)) else {
            throw ProfileError(message: "Invalid meeting id in the library: \(text(row, 0))")
        }
        return Meeting(id: id, ref: text(row, 1), meta: try decoder.decode(RecordingMeta.self, from: Data(text(row, 2).utf8)))
    }

    // MARK: Writing (import only, for now)

    func contains(legacyName: String, date: Date) throws -> Bool {
        try locked {
            try !query("SELECT 1 FROM meetings WHERE legacy_name = ? AND date = ?",
                       [legacyName, date.timeIntervalSince1970], row: { _ in true }).isEmpty
        }
    }

    func insert(id: UUID, ref: String, legacyName: String?, meta: RecordingMeta,
                documents: [DocumentKind: String], audio: [StoredAudio]) throws {
        let json = String(decoding: try Self.encoder.encode(meta), as: UTF8.self)
        try locked {
            try transaction {
                let key = id.uuidString
                _ = try query("INSERT INTO meetings (id, ref, legacy_name, date, title, status, source, meta) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                              [key, ref, legacyName, meta.date.timeIntervalSince1970, meta.title, meta.status.rawValue, meta.source, json],
                              row: { _ in () })
                for (kind, body) in documents {
                    _ = try query("INSERT INTO documents (meeting_id, kind, body) VALUES (?, ?, ?)",
                                  [key, kind.rawValue, body], row: { _ in () })
                }
                for file in audio {
                    _ = try query("INSERT INTO audio_files (meeting_id, original_name, track, path) VALUES (?, ?, ?, ?)",
                                  [key, file.originalName, file.track.rawValue, file.path], row: { _ in () })
                }
            }
        }
    }

    // MARK: SQLite

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func transaction<T>(immediate: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(immediate ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func query<T>(_ sql: String, _ values: [Any?] = [], row: (OpaquePointer) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastError() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case let string as String: code = sqlite3_bind_text(statement, index, string, Int32(string.utf8.count), transient)
            case let number as Double: code = sqlite3_bind_double(statement, index, number)
            default: code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else { throw lastError() }
        }
        var results: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: results.append(try row(statement))
            case SQLITE_DONE: return results
            default: throw lastError()
            }
        }
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(row, column) else { return "" }
        let count = Int(sqlite3_column_bytes(row, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    private func lastError() -> ProfileError {
        ProfileError(message: "Library database error: \(String(cString: sqlite3_errmsg(db)))")
    }
}
