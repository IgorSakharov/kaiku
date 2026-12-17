import Foundation

/// An isolated meeting library and its storage configuration.
public struct Profile: Codable, Identifiable, Hashable, Sendable {
    public enum Storage: Codable, Hashable, Sendable {
        /// A folder on this Mac holding the SQLite database and the managed audio files.
        case local(path: String)
    }

    public let id: UUID
    public var name: String
    public var storage: Storage

    public init(id: UUID = UUID(), name: String, storage: Storage) {
        self.id = id
        self.name = name
        self.storage = storage
    }

    /// Opens the profile's library for reading. Never creates one: a missing library is an error.
    public func openMeetings() throws -> any MeetingReading {
        switch storage {
        case .local(let path):
            return try LocalLibrary.open(at: URL(fileURLWithPath: path, isDirectory: true))
        }
    }
}

public struct ProfileError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// The configured profiles and which one is active, kept in a JSON file
/// so kaiku-mcp can read it while the app is closed.
public struct ProfileRegistry: Sendable {
    private struct State: Codable {
        var profiles: [Profile] = []
        var activeID: UUID?
    }

    public let fileURL: URL

    public init(fileURL: URL = ProfileRegistry.defaultFileURL) {
        self.fileURL = fileURL
    }

    public static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kaiku/profiles.json")
    }

    public func profiles() throws -> [Profile] {
        try load().profiles
    }

    /// The profile selected for displaying a library and starting new operations.
    public func activeProfile() throws -> Profile? {
        let state = try load()
        return state.profiles.first { $0.id == state.activeID }
    }

    /// Adds a profile with a local library in `directory`, creating the database if there is none.
    /// The first profile becomes the active one.
    @discardableResult
    public func createLocal(name: String, directory: URL) throws -> Profile {
        let name = try validated(name)
        var state = try load()
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        if let other = state.profiles.first(where: { $0.storage == .local(path: path) }) {
            throw ProfileError(message: "This folder is already the library of \"\(other.name)\".")
        }
        _ = try LocalLibrary.create(at: URL(fileURLWithPath: path, isDirectory: true))
        let profile = Profile(name: name, storage: .local(path: path))
        state.profiles.append(profile)
        if state.activeID == nil { state.activeID = profile.id }
        try save(state)
        return profile
    }

    public func activate(_ id: UUID) throws {
        var state = try load()
        guard state.profiles.contains(where: { $0.id == id }) else { throw Self.notFound }
        state.activeID = id
        try save(state)
    }

    public func rename(_ id: UUID, to newName: String) throws {
        let name = try validated(newName)
        var state = try load()
        guard let i = state.profiles.firstIndex(where: { $0.id == id }) else { throw Self.notFound }
        state.profiles[i].name = name
        try save(state)
    }

    /// Removes the configuration only. The library on disk is not touched.
    public func remove(_ id: UUID) throws {
        var state = try load()
        guard state.profiles.contains(where: { $0.id == id }) else { throw Self.notFound }
        state.profiles.removeAll { $0.id == id }
        if state.activeID == id { state.activeID = state.profiles.first?.id }
        try save(state)
    }

    private static let notFound = ProfileError(message: "There is no profile with this id.")

    private func validated(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProfileError(message: "A profile needs a name.") }
        return trimmed
    }

    private func load() throws -> State {
        // Only a missing file means "no profiles yet"; an unreadable one must not be overwritten.
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return State() }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL))
    }

    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: fileURL, options: .atomic)
    }
}
