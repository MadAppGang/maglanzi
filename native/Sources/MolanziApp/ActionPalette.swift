import AppKit
import SwiftUI
import MolanziCore

enum LibraryActionKind {
    case application, macro, script, shortcut, combo, dictation
    static let all: [LibraryActionKind] = [.application, .macro, .script, .shortcut, .combo, .dictation]
    var title: String {
        switch self {
        case .application: return "APP"
        case .macro: return "Macro"
        case .script: return "Scripts"
        case .shortcut: return "Run Shortcut"
        case .combo: return "Combinations"
        case .dictation: return "Dictation"
        }
    }
    var symbol: String {
        switch self {
        case .application: return "app"
        case .macro: return "list.bullet.rectangle"
        case .script: return "terminal"
        case .shortcut: return "square.2.layers.3d"
        case .combo: return "rectangle.stack"
        case .dictation: return "mic"
        }
    }
    var createTitle: String {
        switch self {
        case .application: return "Add App"
        case .macro: return "New Macro"
        case .script: return "New script"
        case .shortcut: return "Add shortcut"
        case .combo: return "New combination"
        case .dictation: return "New dictation"
        }
    }
    var emptyTitle: String {
        switch self {
        case .application: return "No apps yet"
        case .macro: return "No macros yet"
        case .script: return "No scripts yet"
        case .shortcut: return "No shortcuts yet"
        case .combo: return "No combinations yet"
        case .dictation: return "No dictation yet"
        }
    }
    var prefix: String {
        switch self {
        case .application: return "A"
        case .macro: return "M"
        case .script: return "S"
        case .shortcut: return "K"
        case .combo: return "C"
        case .dictation: return "V"
        }
    }
    static func prefix(for item: NamedHostAction) -> String { all.first { $0.includes(item.action) }?.prefix ?? "?" }
    func includes(_ action: HostAction) -> Bool {
        switch action {
        case .application: return self == .application
        case .macro: return self == .macro
        case .script: return self == .script
        case .shortcut: return self == .shortcut
        case .combo: return self == .combo
        case .dictation: return self == .dictation
        case .keyboard, .library, .momentaryLayer: return false
        }
    }
}

/// Categories, keycaps and the editor live in the lower half. Creating an action and assigning it are separate steps.
struct ActionPalette: View {
    @ObservedObject var model: AppModel
    var minimumHeight: CGFloat = 280
    @State private var category = "Common"
    @State private var search = ""
    @State private var editor: EditTarget?
    private struct EditTarget: Identifiable {
        let id = UUID()
        var item: NamedHostAction?
        var kind: LibraryActionKind
        var initialAction: HostAction?
    }
    private var libraryKind: LibraryActionKind? {
        LibraryActionKind.all.first { $0.title == category }
    }
    private var categories: [String] { ["Common", "Characters", "Function Keys", "Keypad", "Shortcut", "Layer"] + LibraryActionKind.all.map(\.title) }
    private var keyGroups: [String] {
        switch category {
        case "Common": return ["Common", "Navigation", "Modifiers"]
        case "Characters": return ["Letters", "Numbers", "Symbols"]
        default: return [category]
        }
    }
    private var visibleKeys: [KeyOption] {
        // The protocol catalog keeps key names from old configs; the picker only shows keys the current driver can send.
        let supported = KeyCatalog.options.filter { $0.code != 0 && model.isSupported($0.code) }
        if search.isEmpty {
            return keyGroups.flatMap { group in supported.filter { $0.category == group } }
        }
        return supported.filter {
            model.l($0.label).localizedCaseInsensitiveContains(search)
                || $0.label.localizedCaseInsensitiveContains(search)
                || String(format: "0x%02X", $0.code).localizedCaseInsensitiveContains(search)
        }
    }

    private func categorySymbol(_ name: String) -> String {
        switch name {
        case "Common": return "star"
        case "Shortcut": return "command"
        case "Layer": return "square.stack"
        case "Characters": return "a.square"
        case "Function Keys": return "f.square"
        case "Keypad": return "square.grid.3x3"
        default: return LibraryActionKind.all.first { $0.title == name }?.symbol ?? "keyboard"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(categories, id: \.self) { name in
                    if name == "Shortcut" { Divider().padding(.vertical, 4) }
                    Button { category = name; search = "" } label: {
                        HStack(spacing: 8) {
                            Image(systemName: categorySymbol(name))
                                .frame(width: 16, height: 16)
                                .accessibilityHidden(true)
                            Text(model.l(name))
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 13, weight: category == name ? .semibold : .regular))
                        .padding(.horizontal, 10).frame(height: min(28, max(22, (minimumHeight - 58) / CGFloat(categories.count))))
                        .foregroundStyle(category == name ? Palette.accent : Palette.text)
                        .background(category == name ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(editor != nil)
                        .accessibilityLabel(model.lf("Key Category: %@", model.l(name)))
                        .accessibilityAddTraits(category == name ? .isSelected : [])
                }
            }.frame(width: 148).padding(10)
            Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
            VStack(alignment: .leading, spacing: 12) {
                if let editor, editor.kind != .application, editor.kind != .macro {
                    ExtraActionEditor(model: model, item: editor.item, kind: editor.kind,
                                      initialAction: editor.initialAction, onClose: { self.editor = nil })
                        .id(editor.id)
                } else if let editor {
                    ActionEditor(model: model, item: editor.item, kind: editor.kind,
                                 initialAction: editor.initialAction, onClose: { self.editor = nil })
                        .id(editor.id)
                } else if let kind = libraryKind {
                    library(kind)
                } else if category == "Layer" {
                    layers
                } else if category == "Shortcut" {
                    ShortcutAssignmentEditor(model: model)
                } else {
                    keyboard
                }
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .topLeading)
        }
        .background(Palette.surface.opacity(0.23), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.07), lineWidth: 1))
        .buttonStyle(MolanziButtonStyle())
    }

    @ViewBuilder
    private var specialKeys: some View {
        Button { model.inheritAction() } label: {
            Image(systemName: "arrowtriangle.down").font(.system(size: 16, weight: .medium))
        }
        .buttonStyle(KeycapButtonStyle(selected: model.activeStage == .main && model.isInherited(model.selected, gesture: model.gesture)))
        .disabled(!model.canEdit || model.selectedLayer == 0 || model.activeStage != .main)
        .help(model.l("Inherit this gesture and its output settings from lower active layers."))
        .accessibilityLabel(model.l("Inherit Current Action"))
        Button { if model.activeStage == .main { model.clearAction() } else { model.clearStage() } } label: {
            Image(systemName: "xmark.square").font(.system(size: 19, weight: .medium))
        }
        .buttonStyle(KeycapButtonStyle(selected: !(model.activeStage == .main && model.isInherited(model.selected, gesture: model.gesture)) && model.stageIsEmpty(model.activeStage)))
        .disabled(!model.canEdit)
        .help(model.l("Do nothing for this action. Empty double- and long-press actions do not participate in gesture recognition."))
        .accessibilityLabel(model.l("No action"))
    }

    private var layers: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Switch layer").font(.headline)
                .help("MO(n) on a single or double press applies to the next action. On a long press, or while the key is held, it lasts until release.")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90, maximum: 120), spacing: 8)], spacing: 8) {
                specialKeys
                ForEach(model.layerIDs.filter { $0 != 0 }, id: \.self) { id in
                    Button { model.assignToStage(.momentaryLayer(id)) } label: {
                        Text("MO(\(id))").font(.system(.body, design: .monospaced))
                    }
                    .buttonStyle(KeycapButtonStyle(selected: model.selectedStageAction == .momentaryLayer(id)))
                    .disabled(!model.stageAccepts(.momentaryLayer(id)))
                    .accessibilityLabel(model.lf("Hold to Activate Layer %d", id))
                    .help("Single, double, and long press can each switch to their own layer.")
                }
            }
        }
    }

    private var keyboard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.l(category)).font(.headline)
                Spacer()
                TextField(model.l("Search keys"), text: $search)
                    .textFieldStyle(MolanziTextFieldStyle()).frame(width: 180)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 70, maximum: 100), spacing: 6)], spacing: 6) {
                specialKeys
                ForEach(visibleKeys) { key in
                    Button { model.assignToStage(.keyboard([KeyEntry(code: key.code)])) } label: {
                        Text(model.keyLabel(key.code)).lineLimit(2).multilineTextAlignment(.center)
                    }
                    .buttonStyle(KeycapButtonStyle(selected: model.selectedStageAction == .keyboard([KeyEntry(code: key.code)])))
                    .disabled(!model.canEdit)
                    .help(model.l("Assign to selected action"))
                    .accessibilityLabel(model.lf("Assign %@", model.keyLabel(key.code)))
                }
            }
        }
    }

    private func library(_ kind: LibraryActionKind) -> some View {
        let items = model.libraryItems.filter { kind.includes($0.action) }.sorted { $0.slot < $1.slot }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.l(kind.title)).font(.headline)
                Spacer(minLength: 8)
                Button { editor = EditTarget(kind: kind) } label: {
                    Label(model.l(kind.createTitle), systemImage: "plus")
                }.disabled(!model.canEdit || items.count >= 16)
            }
            if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: kind.symbol).font(.system(size: 27)).foregroundStyle(Palette.accent.opacity(0.7))
                    Text(model.l(kind.emptyTitle))
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 172), spacing: 12)], spacing: 12) {
                    ForEach(items) { item in
                        libraryKeycap(item, kind: kind)
                    }
                }
            }
            if let current = model.stageAction(model.activeStage).flatMap({ model.keymap?.resolve($0) }), kind.includes(current),
               !items.contains(where: { $0.action == current }) {
                Divider()
                HStack {
                    Text(model.l("The current action is not in the library yet.")) .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(model.l("Create from Current Action")) { editor = EditTarget(kind: kind, initialAction: current) }
                        .disabled(!model.canEdit || items.count >= 16)
                }
            }
        }
    }

    private func libraryKeycap(_ item: NamedHostAction, kind: LibraryActionKind) -> some View {
        let selected = model.selectedStageAction == .library(item.id)
        let shortName = kind.prefix + String(item.slot)
        return VStack(spacing: 6) {
            Button { _ = model.assignToStage(.library(item.id)) } label: {
                VStack(spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: kind.symbol).font(.system(size: 12))
                        Text(shortName).font(.system(size: 15, weight: .semibold, design: .monospaced))
                    }
                    Text(item.name).font(.system(size: 12)).lineLimit(2)
                }.padding(.vertical, 10)
            }.buttonStyle(KeycapButtonStyle(selected: selected)).disabled(!model.stageAccepts(.library(item.id)))
                .accessibilityLabel(model.lf("Assign %@", model.libraryItemLabel(item)))
                .help(model.actionLabel(item.action))
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Button { editor = EditTarget(item: item, kind: kind) } label: { Image(systemName: "pencil") }
                    .buttonStyle(MolanziButtonStyle(.subtle))
                    .accessibilityLabel(model.lf("Edit %@", model.libraryItemLabel(item)))
                    .help(model.lf("%d assignments", model.usageCount(item.id)))
            }
        }
    }
}

private struct ShortcutAssignmentEditor: View {
    @ObservedObject var model: AppModel
    @StateObject private var recorder = ShortcutRecorder()
    @State private var keys: [KeyEntry] = []
    @State private var target: (Int, AssignmentGesture, ActionStage)?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.l("Shortcut")).font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                if recorder.isRecording {
                    HStack(spacing: 7) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text(model.l("Recording")).font(.callout)
                    }
                    Text(model.l("Hold the keys you want to combine, then release all keys to finish."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                let preview = recorder.isRecording ? (recorder.candidate ?? []) : keys
                if !preview.isEmpty {
                    Text(model.actionLabel(entries: preview))
                        .font(.system(size: 22, weight: .medium)).foregroundStyle(Palette.accent)
                        .lineLimit(3)
                } else if !recorder.isRecording {
                    Text(model.l("Not recorded")).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                .padding(12).background(Palette.background, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button {
                    keys = []
                    target = (model.selected, model.gesture, model.activeStage)
                    recorder.start(window: NSApp.keyWindow)
                } label: { Label(model.l("Record Shortcut"), systemImage: "record.circle") }
                    .disabled(recorder.isRecording || !model.canEdit)
                    .help(model.l("macOS may intercept system shortcuts."))
                if recorder.isRecording {
                    Button(model.l("Cancel Recording")) { reset() }
                }
                Spacer()
                Button(model.l("Assign Shortcut")) {
                    // If the target changes while recording, don't write into another slot.
                    if let target, target == (model.selected, model.gesture, model.activeStage),
                       model.assignToStage(.keyboard(keys)) { reset() }
                }.buttonStyle(MolanziButtonStyle(.primary))
                    .disabled(recorder.isRecording || keys.isEmpty || recorder.error != nil || !model.canEdit)
            }
            if let error = recorder.error { Text(model.displayError(error)).foregroundStyle(.orange).font(.callout) }
        }
        .background(ShortcutRecordingFocus(recorder: recorder).frame(width: 0, height: 0))
        .onChange(of: recorder.result) { _, result in
            if let result { keys = result.entries }
        }
        .onChange(of: model.selected) { _, _ in reset() }
        .onChange(of: model.gesture) { _, _ in reset() }
        .onChange(of: model.activeStage) { _, _ in reset() }
        .onChange(of: model.selectedLayer) { _, _ in reset() }
        .onDisappear { recorder.reset() }
    }
    private func reset() { recorder.reset(); keys = []; target = nil }
}
