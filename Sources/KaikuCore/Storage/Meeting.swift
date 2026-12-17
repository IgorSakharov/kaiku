import Foundation

/// A profile-owned record of a recording, without its heavier content.
public struct Meeting: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The short id chats and agents cite the meeting by, e.g. "c3fa9b2".
    public let ref: String
    public let meta: RecordingMeta

    public static func == (a: Meeting, b: Meeting) -> Bool { a.id == b.id }
}

public enum AudioTrack: String, Sendable, CaseIterable {
    case mic, system, mixed
}

/// An audio file of a meeting, kept outside the database.
public struct MeetingAudio: Equatable, Sendable {
    public let track: AudioTrack
    public let url: URL
    /// The name the file had before it got a generated one, e.g. "mic.m4a".
    public let originalName: String
}

/// Everything stored about a meeting besides its metadata.
public struct MeetingContent: Sendable {
    public let transcript: String?
    public let segments: [Segment]?
    public let summary: String?
    public let liveSummary: String?
    public let actionItems: [ActionItem]
    public let audio: [MeetingAudio]
}

/// Read access to the meetings of one profile. A remote provider will implement this too.
public protocol MeetingReading: Sendable {
    /// Every meeting, the latest first.
    func meetings() throws -> [Meeting]
    func meeting(id: UUID) throws -> Meeting?
    /// Short ids are not guaranteed unique, so this can return several meetings.
    func meetings(ref: String) throws -> [Meeting]
    /// Nil when there is no meeting with this id.
    func content(of id: UUID) throws -> MeetingContent?
}
