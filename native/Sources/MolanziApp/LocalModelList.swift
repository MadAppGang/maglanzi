import AppKit
import MolanziCore
import MolanziVoice
import SwiftUI

/// Chooses a model that runs on this Mac, with its download.
struct LocalModelList: View {
    @ObservedObject var store: LocalModelStore
    let kind: LocalModel.Kind
    @Binding var selection: String

    var body: some View {
        LocalModelSection {
            if kind == .speech {
                AppleSpeechRow(selected: selection == LocalModels.apple) { selection = LocalModels.apple }
                Divider()
            }
            ForEach(LocalModels.models(kind)) { model in
                LocalModelRow(store: store, model: model, usedBy: [], selected: selection == model.id) { selection = model.id }
                if model.id != LocalModels.models(kind).last?.id { Divider() }
            }
        }
        if kind == .text, !store.external.isEmpty {
            Text("Already on this Mac, from other apps").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
            LocalModelSection {
                ForEach(store.external) { model in
                    LocalModelRow(store: store, model: model, usedBy: [], selected: selection == model.id) { selection = model.id }
                    if model.id != store.external.last?.id { Divider() }
                }
            }
        }
        if kind == .speech {
            Text("Fastest first. Every model shows words while you speak. The live ones are the fastest at it; the others transcribe again as you go on.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Text("Runs on this Mac's GPU, and \(kind == .speech ? "audio" : "text") never leaves it. The first dictation after a start is slower while the model loads.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Every model that can run on this Mac.
struct ModelsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: LocalModelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Models on this Mac").font(.title3.weight(.semibold))
                    Text("Used on this Mac's GPU without an account or a key. Downloaded from Hugging Face and checked before use.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text(store.usedBytes == 0 ? "Nothing downloaded" : ByteCountFormatter.string(fromByteCount: store.usedBytes, countStyle: .file) + " used")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Button("Show in Finder") { if let folder = store.folder() { NSWorkspace.shared.open(folder) } }
                    .buttonStyle(MolanziButtonStyle())
            }
            section("Speech to text", "Turn your voice into text.", .speech)
            section("Text cleanup", "Fix and rewrite the transcript. Fastest first; larger models follow long instructions better and need more memory.", .text)
            VStack(alignment: .leading, spacing: 8) {
                Text("Already on this Mac").font(.headline)
                Text("Text models that LM Studio, Ollama, the Hugging Face cache or your folders hold. They are used where they are, with the chat format stored in each file, and never deleted from here. Only GGUF files are listed: this engine does not run MLX models.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !store.external.isEmpty {
                    LocalModelSection {
                        ForEach(store.external) { item in
                            LocalModelRow(store: store, model: item, usedBy: model.dictations(using: item))
                            if item.id != store.external.last?.id { Divider() }
                        }
                    }
                }
                ModelFolders(store: store)
            }
            Text("To use a model, open a dictation, choose the provider On this Mac, and select it there. Keep Molanzi open while a model downloads.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 900)
        .onAppear { store.refresh() }
    }

    private func section(_ title: String, _ detail: String, _ kind: LocalModel.Kind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
            LocalModelSection {
                if kind == .speech {
                    AppleSpeechRow()
                    Divider()
                }
                ForEach(LocalModels.models(kind)) { item in
                    LocalModelRow(store: store, model: item, usedBy: model.dictations(using: item))
                    if item.id != LocalModels.models(kind).last?.id { Divider() }
                }
            }
        }
    }
}

/// The places searched for models, and the folders the user added.
private struct ModelFolders: View {
    @ObservedObject var store: LocalModelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Also searched: LM Studio's download folder, Ollama's model location and the Hugging Face cache.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Search again") { store.refresh() }.buttonStyle(MolanziButtonStyle(.subtle))
                Button("Add folder…") { choose() }.buttonStyle(MolanziButtonStyle())
            }
            ForEach(store.folders, id: \.self) { folder in
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(folder).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { store.removeFolder(folder) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Stop searching " + folder)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Search This Folder"
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(store.addFolder)
    }
}

private struct LocalModelSection<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 12)
            .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ModelChoice: View {
    let name: String
    let selected: Bool
    let enabled: Bool
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(selected ? Palette.accent : .secondary)
        }
        .buttonStyle(.plain).disabled(!enabled)
        .accessibilityLabel("Use " + name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AppleSpeechRow: View {
    var selected = false
    var choose: (() -> Void)?
    var body: some View {
        HStack(spacing: 10) {
            if let choose { ModelChoice(name: "Apple Speech", selected: selected, enabled: AppleSpeech.isAvailable, choose: choose) }
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Speech").font(.callout.weight(.medium))
                Text(AppleSpeech.isAvailable ? "Built into macOS · your Mac's first supported language" : "Needs macOS 26 or later")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.vertical, 9)
    }
}

private struct LocalModelRow: View {
    @ObservedObject var store: LocalModelStore
    let model: LocalModel
    let usedBy: [String]
    var selected = false
    var choose: (() -> Void)?
    @State private var confirmsDelete = false

    var body: some View {
        let state = store.state(model.id)
        HStack(spacing: 10) {
            if let choose { ModelChoice(name: model.name, selected: selected, enabled: true, choose: choose) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.name).font(.callout.weight(.medium))
                    if model.recommended {
                        Text("Recommended").font(.caption2.weight(.semibold)).foregroundStyle(Palette.accent)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Palette.accent.opacity(0.15), in: Capsule())
                    }
                }
                HStack(spacing: 4) {
                    Text([model.languages, model.note, model.size].filter { !$0.isEmpty }.joined(separator: " · "))
                    if !model.isExternal { Link(destination: model.page) { Text(model.license).underline() }.buttonStyle(.plain) }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if !usedBy.isEmpty { Text("Used by " + usedBy.joined(separator: ", ")).font(.caption).foregroundStyle(Palette.accent) }
                if !model.fitsMemory { Text("Too large for this Mac's memory").font(.caption).foregroundStyle(.orange) }
                if case .failed(let reason) = state {
                    Text(reason).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            switch state {
            case .absent: Button("Download") { store.download(model) }
            case .failed: Button("Try again") { store.download(model) }
            case .downloading(let value):
                VStack(alignment: .trailing, spacing: 2) {
                    ProgressView(value: value).frame(width: 130)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(value * Double(model.bytes)), countStyle: .file) + " of " + model.size)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Cancel") { store.cancel(model) }
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking…").font(.caption).foregroundStyle(.secondary)
            case .ready:
                Label("Ready", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                if model.isExternal {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.file)]) } label: { Image(systemName: "folder") }
                        .help(model.file).accessibilityLabel("Show \(model.name) in Finder")
                } else {
                    Button("Delete") { confirmsDelete = true }
                }
            }
        }
        .padding(.vertical, 9)
        .confirmationDialog("Delete \(model.name) (\(model.size))?", isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive) { store.delete(model) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(usedBy.isEmpty ? "You can download it again." : "\(usedBy.joined(separator: ", ")) will not work until you download it again.")
        }
    }
}
