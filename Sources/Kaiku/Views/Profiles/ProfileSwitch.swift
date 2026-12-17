import PartitiUI
import SwiftUI
import KaikuCore

/// The main window's sidebar: the upstream one for files, the profile's call list otherwise.
struct ProfileSidebarSwitch<Files: View>: View {
    @ObservedObject private var model = ProfilesModel.shared
    @ViewBuilder let files: () -> Files

    var body: some View {
        Group {
            if model.shown != nil {
                ProfileSidebar()
            } else {
                files()
            }
        }
        .sheet(item: $model.sheet) { sheet in
            ProfileSheet(sheet: sheet)
        }
        .confirmationDialog("Remove \"\(model.removing?.name ?? "")\"?",
                            isPresented: Binding(get: { model.removing != nil }, set: { if !$0 { model.removing = nil } }),
                            presenting: model.removing) { profile in
            Button("Remove Profile", role: .destructive) { model.remove(profile) }
        } message: { profile in
            Text(Self.removalMessage(profile))
        }
        .alert(model.notice?.title ?? "",
               isPresented: Binding(get: { model.notice != nil && model.sheet == nil }, set: { if !$0 { model.notice = nil } }),
               presenting: model.notice) { _ in
            Button("OK") {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private static func removalMessage(_ profile: Profile) -> String {
        switch profile.storage {
        case .local(let path):
            return "Only the profile is removed. Its calls and audio stay in \((path as NSString).abbreviatingWithTildeInPath), and you can add the folder again later."
        }
    }
}

/// The main window's detail column: the upstream one for files, a read-only one for a profile.
struct ProfileDetailSwitch<Files: View>: View {
    @ObservedObject private var model = ProfilesModel.shared
    @ViewBuilder let files: () -> Files

    var body: some View {
        if model.shown != nil {
            ProfileDetailColumn()
        } else {
            files()
        }
    }
}

/// Sits at the top of both sidebars.
struct ProfilePicker: View {
    @ObservedObject private var model = ProfilesModel.shared

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                item("Files", selected: model.shown == nil) { model.show(nil) }
                if !model.profiles.isEmpty {
                    Divider()
                    ForEach(model.profiles) { profile in
                        item(profile.name, selected: model.shown?.id == profile.id) { model.show(profile) }
                    }
                }
                Divider()
                Button("New Profile…") { model.sheet = .create }
                if let profile = model.shown {
                    Button("Import Calls…") { model.chooseCallsToImport(into: profile) }
                        .disabled(model.importing.contains(profile.id))
                    Button("Rename Profile…") { model.sheet = .rename(profile) }
                    Button("Remove Profile…") { model.removing = profile }
                        .disabled(model.importing.contains(profile.id))
                }
            } label: {
                Label(model.shown?.name ?? "Files", systemImage: model.shown == nil ? "folder" : "cylinder.split.1x2")
                    .lineLimit(1)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .help("Choose which library to show")
            .accessibilityLabel("Library: \(model.shown?.name ?? "Files")")
            if let id = model.shown?.id, model.importing.contains(id) {
                ProgressView().controlSize(.small)
                Text("Importing…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { selected }, set: { _ in action() }))
    }
}

private struct ProfileSheet: View {
    let sheet: ProfilesModel.Sheet
    @ObservedObject private var model = ProfilesModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var chosenFolder: URL?
    @State private var error: ProfilesModel.Notice?

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var folder: URL { chosenFolder ?? ProfilesModel.defaultFolder(for: trimmed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isCreate ? "New Profile" : "Rename Profile").font(.headline)
            TextField("Name, e.g. Work", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(confirm)
            if isCreate {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Library folder").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Text((folder.path as NSString).abbreviatingWithTildeInPath)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                }
            }
            if let error {
                Text(error.message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isCreate ? "Create" : "Rename", action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            if case .rename(let profile) = sheet { name = profile.name }
        }
    }

    private var isCreate: Bool {
        if case .create = sheet { return true }
        return false
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose an empty folder for the new library, or a folder that already holds one."
        if panel.runModal() == .OK { chosenFolder = panel.url }
    }

    private func confirm() {
        guard !trimmed.isEmpty else { return }
        let done: Bool
        switch sheet {
        case .create: done = model.create(name: trimmed, folder: folder)
        case .rename(let profile): done = model.rename(profile, to: trimmed)
        }
        if done {
            dismiss()
        } else {
            // Shown inside the sheet: the window's alert can't appear on top of it.
            error = model.notice
            model.notice = nil
        }
    }
}
