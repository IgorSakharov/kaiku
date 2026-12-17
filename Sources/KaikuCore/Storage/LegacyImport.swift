import Foundation

/// Copies recording folders of the file-based library into a local profile.
/// The source folders are only read. Running it again skips what is already imported.
public enum LegacyImport {
    public struct Failure: Equatable, Sendable {
        public let folderName: String
        public let message: String
    }

    public struct Report: Sendable {
        public var imported = 0
        public var alreadyImported = 0
        public var failures: [Failure] = []
    }

    public static func run(from base: URL, into library: LocalLibrary) throws -> Report {
        // Unlike RecordingFolder.scan, an unreadable source folder is an error, not an empty one.
        let items = try FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var report = Report()
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let folder = RecordingFolder(url: url)
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  FileManager.default.fileExists(atPath: folder.metaURL.path) else { continue }
            do {
                if try importFolder(folder, into: library) {
                    report.imported += 1
                } else {
                    report.alreadyImported += 1
                }
            } catch {
                report.failures.append(Failure(folderName: url.lastPathComponent, message: error.localizedDescription))
            }
        }
        return report
    }

    /// False when this folder was imported before.
    private static func importFolder(_ folder: RecordingFolder, into library: LocalLibrary) throws -> Bool {
        guard let meta = folder.loadMeta() else { throw ProfileError(message: "meta.json could not be read.") }
        let name = folder.url.lastPathComponent
        if try library.contains(legacyName: name, date: meta.date) { return false }
        switch meta.status {
        case .recording, .paused, .transcribing:
            throw ProfileError(message: "The call is still \(meta.status.rawValue). Import it again when it has finished.")
        case .done, .error, .recovered:
            break
        }

        // Read and check every document before copying any audio.
        var documents: [LocalLibrary.DocumentKind: String] = [:]
        documents[.transcript] = try text(at: folder.transcriptURL)
        documents[.summary] = try text(at: folder.summaryURL)
        documents[.liveSummary] = try text(at: folder.liveSummaryURL)
        documents[.segments] = try json(at: folder.segmentsURL, as: [Segment].self)
        documents[.actionItems] = try json(at: folder.actionItemsURL, as: [ActionItem].self)

        let id = UUID()
        let fm = FileManager.default
        let audioRoot = library.directory.appendingPathComponent(LocalLibrary.audioDirectoryName, isDirectory: true)
        // Copied into a hidden folder first, so a half-copied meeting never sits under its final name.
        let staging = audioRoot.appendingPathComponent(".incoming-\(id.uuidString)", isDirectory: true)
        let destination = audioRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            var audio: [LocalLibrary.StoredAudio] = []
            for source in folder.allAudioURLs {
                let fileName = "\(UUID().uuidString).\(source.pathExtension)"
                try fm.copyItem(at: source, to: staging.appendingPathComponent(fileName))
                audio.append(.init(track: track(of: source),
                                   path: "\(LocalLibrary.audioDirectoryName)/\(id.uuidString)/\(fileName)",
                                   originalName: source.lastPathComponent))
            }
            try fm.moveItem(at: staging, to: destination)
            try library.insert(id: id, ref: CallLibrary.id(for: folder), legacyName: name, meta: meta,
                               documents: documents, audio: audio)
        } catch {
            // Both paths hold only copies made above.
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: destination)
            throw error
        }
        return true
    }

    private static func track(of url: URL) -> AudioTrack {
        switch url.lastPathComponent {
        case RecordingFolder.micName, RecordingFolder.micRawName: return .mic
        case RecordingFolder.systemName, RecordingFolder.systemRawName: return .system
        default: return .mixed
        }
    }

    private static func text(at url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func json<T: Decodable>(at url: URL, as type: T.Type) throws -> String? {
        guard let body = try text(at: url) else { return nil }
        do {
            _ = try JSONDecoder().decode(T.self, from: Data(body.utf8))
        } catch {
            throw ProfileError(message: "\(url.lastPathComponent) could not be read.")
        }
        return body
    }
}
