import AppKit
import MolanziCore
import SwiftUI
import UniformTypeIdentifiers

/// Chooses which profile the editor shows, and which apps switch to it.
struct ProfileBar: View {
    @ObservedObject var model: AppModel
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmsDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Profile").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Menu {
                    choice(nil)
                    if !model.device.appProfiles.isEmpty { Divider() }
                    ForEach(model.device.appProfiles) { choice($0.id) }
                } label: {
                    Text(model.profileName(model.editingProfile)).font(.system(size: 13, weight: .semibold))
                }
                .menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 10).frame(height: 30)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 6))
                .disabled(!model.canChangeProfiles)
                .help(model.canChangeProfiles ? "Choose the profile to edit." : "Save or discard the changes before choosing another profile.")
                if model.device.activeAppProfile == model.editingProfile {
                    Label("In use now", systemImage: "circle.fill").labelStyle(DotLabel()).font(.caption).foregroundStyle(.green)
                }
                Button("Duplicate") { model.duplicateProfile() }
                    .disabled(!model.canChangeProfiles || model.device.appProfiles.count >= AppProfiles.maximumCount)
                    .help("Make a new profile from this one, then choose the apps that use it.")
                if let id = model.editingProfile {
                    Button("Rename") { newName = model.profileName(id); renaming = true }
                        .popover(isPresented: $renaming) { renameField(id) }
                    Button { confirmsDelete = true } label: { Image(systemName: "trash") }
                        .help("Delete this profile").accessibilityLabel("Delete profile")
                        .confirmationDialog("Delete the profile \(model.profileName(id))?", isPresented: $confirmsDelete) {
                            Button("Delete", role: .destructive) { model.deleteProfile(id) }
                        } message: { Text("Its apps go back to the default actions.") }
                }
                Spacer()
            }
            if let id = model.editingProfile, let profile = model.device.appProfiles.first(where: { $0.id == id }) {
                apps(profile)
            } else {
                Text("Used for every app without its own profile. Duplicate it to give apps their own actions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.device.appProfilesError {
                Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
            }
        }
        .buttonStyle(MolanziButtonStyle())
    }

    private func choice(_ id: UUID?) -> some View {
        Button {
            model.editProfile(id)
        } label: {
            let apps = id.flatMap { id in model.device.appProfiles.first { $0.id == id } }?.apps.map(\.name) ?? []
            let name = model.profileName(id) + (apps.isEmpty ? "" : " · " + apps.joined(separator: ", "))
            if model.editingProfile == id { Label(name, systemImage: "checkmark") } else { Text(name) }
        }
    }

    private func renameField(_ id: UUID) -> some View {
        HStack {
            TextField("Name", text: $newName).textFieldStyle(MolanziTextFieldStyle()).frame(width: 220)
                .onSubmit { rename(id) }
            Button("Rename") { rename(id) }.buttonStyle(MolanziButtonStyle(.primary))
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(12)
    }

    private func rename(_ id: UUID) {
        model.renameProfile(id, to: newName)
        renaming = false
    }

    private func apps(_ profile: AppProfile) -> some View {
        HStack(spacing: 6) {
            Text(profile.apps.isEmpty ? "No apps yet. Add the apps that switch to this profile:" : "Used in")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(profile.apps, id: \.bundleIdentifier) { app in
                HStack(spacing: 5) {
                    Image(nsImage: Self.icon(app.bundleIdentifier)).resizable().frame(width: 16, height: 16)
                    Text(app.name).font(.caption)
                    Button { model.removeApp(app.bundleIdentifier, from: profile.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Remove " + app.name)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Palette.raised, in: Capsule())
            }
            Menu("Add app") {
                Section("Open now") {
                    ForEach(Self.runningApps(excluding: profile), id: \.bundleIdentifier) { app in
                        Button(app.name) { model.addApp(app, to: profile.id) }
                    }
                }
                Button("Choose…") { choose(for: profile.id) }
            }
            .menuStyle(.borderlessButton).fixedSize().font(.caption)
            Spacer()
        }
    }

    private func choose(for id: UUID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier else { continue }
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            model.addApp(ProfileApp(bundleIdentifier: identifier, name: name), to: id)
        }
    }

    static func runningApps(excluding profile: AppProfile) -> [ProfileApp] {
        let taken = Set(profile.apps.map(\.bundleIdentifier))
        let own = Bundle.main.bundleIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> ProfileApp? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, id != own, !taken.contains(id) else { return nil }
            return ProfileApp(bundleIdentifier: id, name: app.localizedName ?? id)
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func icon(_ bundleIdentifier: String) -> NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

/// A small coloured dot before the text.
private struct DotLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.system(size: 6)); configuration.title }
    }
}
