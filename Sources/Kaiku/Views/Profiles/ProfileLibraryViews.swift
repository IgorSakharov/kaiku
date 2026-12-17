import PartitiUI
import SwiftUI
import KaikuCore

/// The calls of the shown profile.
struct ProfileSidebar: View {
    @ObservedObject private var model = ProfilesModel.shared
    @ObservedObject private var health = SettingsHealth.shared
    @State private var search = ""

    private var filtered: [Meeting] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.meetings }
        return model.meetings.filter { m in
            m.meta.title.localizedCaseInsensitiveContains(q)
                || (m.meta.tags ?? []).contains { $0.localizedCaseInsensitiveContains(q) }
                || (m.meta.source?.localizedCaseInsensitiveContains(q) ?? false)
                || (model.transcripts[m.id]?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private var groups: [(title: String, meetings: [Meeting])] {
        let cal = Calendar.current
        let now = Date()
        func group(_ d: Date) -> Int {
            if cal.isDateInToday(d) { return 0 }
            if cal.isDateInYesterday(d) { return 1 }
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 99
            if days < 7 { return 2 }
            if days < 30 { return 3 }
            return 4
        }
        let names = ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "Earlier"]
        let dict = Dictionary(grouping: filtered) { group($0.meta.date) }
        return dict.keys.sorted().map { (names[$0], dict[$0]!) }
    }

    var body: some View {
        List(selection: $model.selection) {
            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.meetings) { meeting in
                        ProfileMeetingRow(meta: meeting.meta).tag(meeting.id)
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ProfilePicker().background(.bar)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                Text("Read-only for now. New recordings are saved to Files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                MainSidebarButton(title: "Settings", symbol: "gearshape", dot: health.dotColor) {
                    WindowManager.shared.showSettings()
                }
                .help("Settings (⌘,)")
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(.bar)
        }
        .searchable(text: $search, placement: .sidebar, prompt: "Search calls, tags, sources and transcripts")
        .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        .overlay {
            if model.meetings.isEmpty {
                if model.loading {
                    ProgressView().controlSize(.small)
                } else if model.loadError == nil {
                    Text("No calls").foregroundStyle(.tertiary)
                }
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
    }
}

private struct ProfileMeetingRow: View {
    let meta: RecordingMeta

    var body: some View {
        HStack(spacing: 10) {
            StatusIcon(status: meta.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(meta.title).font(.body.weight(.medium)).lineLimit(1)
                if let tags = meta.tags, !tags.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(tags.prefix(3), id: \.self) { TagCapsule(tag: $0, compact: true) }
                        if tags.count > 3 { Text("+\(tags.count - 3)").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                HStack(spacing: 4) {
                    Text(meta.date, format: .dateTime.hour().minute())
                    if !Calendar.current.isDateInToday(meta.date) {
                        Text("·")
                        Text(meta.date, format: .dateTime.day().month(.abbreviated))
                    }
                    Spacer()
                    Text(TranscriptFormatter.timestamp(meta.durationSeconds)).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

/// The selected call of the shown profile, or an empty state.
struct ProfileDetailColumn: View {
    @ObservedObject private var model = ProfilesModel.shared

    var body: some View {
        if let error = model.loadError {
            ContentUnavailableView {
                Label("This Library Can't Be Opened", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { model.reload() }
            }
        } else if let library = model.library, let meeting = model.meetings.first(where: { $0.id == model.selection }) {
            ProfileMeetingDetail(meeting: meeting, library: library)
                .id(meeting.id)
        } else if let profile = model.shown, model.meetings.isEmpty, !model.loading {
            ContentUnavailableView {
                Label("No Calls in \(profile.name)", systemImage: "tray")
            } description: {
                Text("Import a Kaiku recordings folder to read its calls here. The originals are not changed.")
            } actions: {
                Button("Import Calls…") { model.chooseCallsToImport(into: profile) }
                    .buttonStyle(PrimaryButtonStyle(height: PUI.Control.regular, fullWidth: false))
                    .disabled(model.importing.contains(profile.id))
            }
        } else {
            ContentUnavailableView("Select a Recording", systemImage: "text.bubble",
                                   description: Text("Pick a call to read its transcript and listen back."))
        }
    }
}

/// Owns the player without observing it, so the detail isn't redrawn on every time update.
@MainActor
private final class ProfilePlayerHolder: ObservableObject {
    let player = AudioPlayerModel()
}

private struct ProfileMeetingDetail: View {
    let meeting: Meeting
    let library: any MeetingReading

    private enum Tab { case transcript, summary }

    @AppStorage(Keys.readingFullWidth) private var fullWidth = false
    @AppStorage(Keys.readingTextSize) private var textSize = ReadingSize.standard
    @StateObject private var holder = ProfilePlayerHolder()
    @State private var content: MeetingContent?
    @State private var error: String?
    @State private var lines: [PlaybackLine] = []
    @State private var hasAudio = false
    @State private var tab: Tab = .transcript

    private var meta: RecordingMeta { meeting.meta }
    private var bookmarks: [Bookmark] { (meta.bookmarks ?? []).sorted { $0.time < $1.time } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else if let content {
                    if hasAudio {
                        PlayerCard(player: holder.player, bookmarks: bookmarks)
                    } else if meta.audioDeleted == true {
                        Label("Audio deleted. The transcript is kept.", systemImage: "speaker.slash")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if content.summary != nil || content.liveSummary != nil || !content.actionItems.isEmpty {
                        Picker("Show", selection: $tab) {
                            Text("Transcript").tag(Tab.transcript)
                            Text("Summary").tag(Tab.summary)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 260)
                    }
                    if tab == .summary {
                        summary(content)
                    } else if lines.isEmpty {
                        Text("This call has no transcript.").foregroundStyle(.secondary)
                    } else {
                        TranscriptLinesView(lines: lines, player: holder.player, search: "", canSeek: hasAudio, textSize: textSize)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: fullWidth ? .infinity : 1040, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .task { await load() }
        .onDisappear { holder.player.pause() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(meta.title).font(.system(size: 24, weight: .bold)).textSelection(.enabled)
            HStack(spacing: 14) {
                Label(meta.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                Label(TranscriptFormatter.timestamp(meta.durationSeconds), systemImage: "clock")
                if let source = meta.source {
                    Label(source, systemImage: "dot.radiowaves.left.and.right")
                }
                if let model = meta.model {
                    Label(model, systemImage: "waveform")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if let tags = meta.tags, !tags.isEmpty {
                HStack(spacing: 4) {
                    ForEach(tags, id: \.self) { TagCapsule(tag: $0) }
                }
            }
        }
    }

    private func summary(_ content: MeetingContent) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if let text = content.summary {
                MarkdownText(markdown: text, size: textSize)
            }
            if let text = content.liveSummary {
                VStack(alignment: .leading, spacing: 6) {
                    Text("During the call").font(.headline)
                    MarkdownText(markdown: text, size: textSize)
                }
            }
            if !content.actionItems.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Action items").font(.headline)
                    ForEach(content.actionItems) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(.secondary)
                            Text([item.text, item.owner, item.due].compactMap { $0 }.joined(separator: " · "))
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: TranscriptStyle.column, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func load() async {
        let library = self.library
        let id = meeting.id
        let result = await Task.detached(priority: .userInitiated) {
            Result { try library.content(of: id) }
        }.value
        switch result {
        case .success(let loaded?):
            content = loaded
            lines = Self.lines(meta: meta, content: loaded)
            if loaded.transcript == nil, loaded.summary != nil { tab = .summary }
            let order: [AudioTrack] = [.mixed, .mic, .system]
            let playable = order.lazy
                .compactMap { track in loaded.audio.first { $0.track == track && FileManager.default.fileExists(atPath: $0.url.path) } }
                .first
            if let playable {
                holder.player.load(playable.url)
                hasAudio = true
            }
        case .success(nil):
            error = "This call is no longer in the library."
        case .failure(let failure):
            error = failure.localizedDescription
        }
    }

    /// The turns of the transcript, with word times from the segments while both agree.
    private static func lines(meta: RecordingMeta, content: MeetingContent) -> [PlaybackLine] {
        let blocks = content.transcript.map(TranscriptFormatter.parseBlocks) ?? []
        if let raw = content.segments {
            let timed = PlaybackTranscript.lines(from: TranscriptWriter.displaySegments(meta: meta, rawSegments: raw, merge: false))
            if timed.count == blocks.count { return timed }
        }
        return PlaybackTranscript.lines(from: blocks)
    }
}
