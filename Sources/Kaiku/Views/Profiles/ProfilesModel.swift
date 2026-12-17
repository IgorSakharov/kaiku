import AppKit
import Combine
import KaikuCore

/// Which library the main window shows: the recordings folder ("Files") or a profile read from its database.
@MainActor
final class ProfilesModel: ObservableObject {
    static let shared = ProfilesModel()

    enum Sheet: Identifiable {
        case create
        case rename(Profile)

        var id: String {
            switch self {
            case .create: return "create"
            case .rename(let p): return p.id.uuidString
            }
        }
    }

    struct Notice {
        let title: String
        let message: String
    }

    @Published private(set) var profiles: [Profile] = []
    /// Nil shows the recordings folder, as before profiles existed.
    @Published private(set) var shown: Profile?
    @Published private(set) var library: (any MeetingReading)?
    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var transcripts: [UUID: String] = [:]
    @Published private(set) var loading = false
    @Published private(set) var loadError: String?
    /// Profiles with an import running. An import stays bound to the profile it started in.
    @Published private(set) var importing: Set<UUID> = []
    @Published var selection: UUID?
    @Published var sheet: Sheet?
    @Published var removing: Profile?
    @Published var notice: Notice?

    private let registry = ProfileRegistry()
    /// Discards the result of a load that was overtaken by a switch or a newer load.
    private var generation = 0
    private var observers: Set<AnyCancellable> = []

    private init() {
        refreshProfiles()
        // Opening a call or a chat from anywhere else in the app is about the recordings folder.
        // Watched here and not in a view: it also happens while Settings is shown or the window is closed.
        AppState.shared.$librarySelection.dropFirst()
            .sink { [weak self] in if $0 != nil { self?.show(nil) } }
            .store(in: &observers)
        AppState.shared.$chatRequested.dropFirst()
            .sink { [weak self] in if $0 { self?.show(nil) } }
            .store(in: &observers)
    }

    func show(_ profile: Profile?) {
        guard profile?.id != shown?.id else { return }
        shown = profile
        selection = nil
        library = nil
        meetings = []
        transcripts = [:]
        reload()
    }

    func reload() {
        generation += 1
        loadError = nil
        guard let profile = shown else {
            loading = false
            return
        }
        loading = true
        let current = generation
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let library = try profile.openMeetings()
                    let meetings = try library.meetings()
                    var transcripts: [UUID: String] = [:]
                    for meeting in meetings {
                        // One unreadable meeting only drops out of the text search; its detail shows the error.
                        transcripts[meeting.id] = (try? library.content(of: meeting.id))?.transcript
                    }
                    return (library, meetings, transcripts)
                }
            }.value
            guard current == generation else { return }
            loading = false
            switch result {
            case .success(let loaded):
                (library, meetings, transcripts) = loaded
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
    }

    // MARK: Managing profiles

    static var defaultParentFolder: URL {
        AppSettings.baseFolder.deletingLastPathComponent().appendingPathComponent("Kaiku Profiles", isDirectory: true)
    }

    static func defaultFolder(for name: String) -> URL {
        // Not Naming.slug: it keeps ASCII only, so every Cyrillic name would get the same folder.
        var folder = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        folder = String(folder.drop { $0 == "." }.prefix(60))
        return defaultParentFolder.appendingPathComponent(folder.isEmpty ? "New Profile" : folder, isDirectory: true)
    }

    /// False when the profile could not be created; the reason is in `notice`.
    func create(name: String, folder: URL) -> Bool {
        let path = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let recordings = AppSettings.baseFolder.standardizedFileURL.resolvingSymlinksInPath().path
        if path == recordings || path.hasPrefix(recordings + "/") {
            notice = Notice(title: "Choose another folder",
                            message: "A profile can't keep its library inside the recordings folder.")
            return false
        }
        do {
            let profile = try registry.createLocal(name: name, directory: folder)
            refreshProfiles()
            show(profile)
            return true
        } catch {
            notice = Notice(title: "Could not create the profile", message: error.localizedDescription)
            return false
        }
    }

    func rename(_ profile: Profile, to name: String) -> Bool {
        do {
            try registry.rename(profile.id, to: name)
            refreshProfiles()
            if shown?.id == profile.id { shown = profiles.first { $0.id == profile.id } }
            return true
        } catch {
            notice = Notice(title: "Could not rename the profile", message: error.localizedDescription)
            return false
        }
    }

    func remove(_ profile: Profile) {
        guard !importing.contains(profile.id) else {
            notice = Notice(title: "Import in progress", message: "Wait for the import to finish before removing \"\(profile.name)\".")
            return
        }
        do {
            try registry.remove(profile.id)
            if shown?.id == profile.id { show(nil) }
            refreshProfiles()
        } catch {
            notice = Notice(title: "Could not remove the profile", message: error.localizedDescription)
        }
    }

    private func refreshProfiles() {
        do {
            profiles = try registry.profiles()
        } catch {
            notice = Notice(title: "Profiles could not be read", message: "\(registry.fileURL.path)\n\(error.localizedDescription)")
        }
    }

    // MARK: Import

    func chooseCallsToImport(into profile: Profile) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = AppSettings.baseFolder
        panel.prompt = "Import"
        panel.message = "Choose a Kaiku recordings folder to copy into \"\(profile.name)\". The originals are not changed."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        importCalls(from: folder, into: profile)
    }

    private func importCalls(from folder: URL, into profile: Profile) {
        guard case .local(let path) = profile.storage, !importing.contains(profile.id) else { return }
        importing.insert(profile.id)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try LegacyImport.run(from: folder, into: LocalLibrary.open(at: URL(fileURLWithPath: path, isDirectory: true)))
                }
            }.value
            importing.remove(profile.id)
            switch result {
            case .success(let report):
                notice = Self.notice(for: report)
            case .failure(let error):
                notice = Notice(title: "Import failed", message: error.localizedDescription)
            }
            if shown?.id == profile.id { reload() }
        }
    }

    private static func notice(for report: LegacyImport.Report) -> Notice {
        func calls(_ n: Int) -> String { n == 1 ? "1 call" : "\(n) calls" }
        if report.imported == 0, report.alreadyImported == 0, report.failures.isEmpty {
            return Notice(title: "No calls found", message: "That folder has no Kaiku recordings in it.")
        }
        var lines: [String] = []
        if report.alreadyImported > 0 { lines.append("\(calls(report.alreadyImported)) already in this profile.") }
        if !report.failures.isEmpty {
            lines.append("\(calls(report.failures.count)) not imported:")
            lines += report.failures.prefix(10).map { "\($0.folderName): \($0.message)" }
            if report.failures.count > 10 { lines.append("and \(report.failures.count - 10) more.") }
        }
        return Notice(title: "Imported \(calls(report.imported))", message: lines.joined(separator: "\n"))
    }
}
