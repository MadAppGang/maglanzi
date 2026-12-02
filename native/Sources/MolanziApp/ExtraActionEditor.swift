import MolanziCore
import SwiftUI

/// Library editor for scripts, Shortcuts, combos and dictation.
struct ExtraActionEditor: View {
    @ObservedObject var model: AppModel
    let item: NamedHostAction?
    let kind: LibraryActionKind
    let onClose: () -> Void
    @State private var name: String
    @State private var error: String?
    @State private var script = ScriptAction(source: "")
    @State private var timeoutText = "30"
    @State private var shortcut: ShortcutTarget?
    @State private var shortcuts: [ShortcutTarget] = []
    @State private var loadedShortcuts = false
    @State private var combo = ActionCombo(items: [])
    @State private var preset = DictationPreset()

    init(model: AppModel, item: NamedHostAction?, kind: LibraryActionKind,
         initialAction: HostAction? = nil, onClose: @escaping () -> Void) {
        self.model = model
        self.item = item
        self.kind = kind
        self.onClose = onClose
        _name = State(initialValue: item?.name ?? "")
        switch item?.action ?? initialAction {
        case .script(let value):
            _script = State(initialValue: value)
            _timeoutText = State(initialValue: String(Int(value.timeout)))
        case .shortcut(let value): _shortcut = State(initialValue: value)
        case .combo(let value): _combo = State(initialValue: value)
        case .dictation(let value): _preset = State(initialValue: value)
        default: break
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button { onClose() } label: { Image(systemName: "arrow.left") }
                    .buttonStyle(MolanziButtonStyle(.subtle)).accessibilityLabel(model.l("Back to Library"))
                Text(model.l(kind.title)).font(.headline)
                Spacer()
                if let item {
                    Button { if model.removeLibraryAction(item.id) { onClose() } } label: { Image(systemName: "trash") }
                        .disabled(!model.canRemoveLibraryAction(item.id))
                        .accessibilityLabel(model.l("Delete Library Action"))
                        .help(model.l("Remove all assignments before deleting an action."))
                }
            }
            TextField(model.l("Action Name"), text: $name).textFieldStyle(MolanziTextFieldStyle())
            switch kind {
            case .script: scriptEditor
            case .shortcut: shortcutEditor
            case .combo: comboEditor
            case .dictation: DictationEditor(model: model, preset: $preset)
            case .application, .macro: EmptyView()
            }
            if kind == .dictation {
                ForEach(missing, id: \.self) { text in
                    Label(text, systemImage: "exclamationmark.circle").foregroundStyle(.orange).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error, kind != .dictation || missing.isEmpty {
                Text(model.displayError(error)).foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button(model.l("Cancel")) { onClose() }
                Button(model.l("Save Action")) { save() }
                    .buttonStyle(MolanziButtonStyle(.primary))
                    .help(model.l("Save to the library, then click its keycap to assign. Save locally to activate."))
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || action == nil || (kind == .dictation && !missing.isEmpty))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(MolanziButtonStyle())
        .task { if kind == .shortcut { await loadShortcuts() } }
    }

    private var scriptEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $script.language) {
                Text("Shell (zsh)").tag(ScriptAction.Language.shell)
                Text("AppleScript").tag(ScriptAction.Language.appleScript)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 260, alignment: .leading)
            TextEditor(text: $script.source)
                .font(.system(size: 13, design: .monospaced)).autocorrectionDisabled()
                .accessibilityLabel(model.l("Script"))
                .padding(8).frame(height: 180)
                .scrollContentBackground(.hidden)
                .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text(model.l("Timeout (seconds)"))
                TextField("30", text: $timeoutText).textFieldStyle(MolanziTextFieldStyle()).frame(width: 80)
            }
            if !script.approved { Text(model.l("Not approved. Saving approves it to run.")).foregroundStyle(.orange).font(.callout) }
        }
    }

    private var shortcutEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker(model.l("Run Shortcut"), selection: Binding(
                    get: { shortcut?.reference ?? "" },
                    set: { reference in
                        shortcut = shortcuts.first { $0.reference == reference }
                        if name.isEmpty, let shortcut { name = shortcut.name }
                    })) {
                    Text(model.l("Choose a shortcut")).tag("")
                    // Still show a saved item that's missing from the list so opening the editor doesn't drop it.
                    if let shortcut, !shortcuts.contains(where: { $0.reference == shortcut.reference }) {
                        Text(shortcut.name).tag(shortcut.reference)
                    }
                    ForEach(shortcuts, id: \.reference) { Text($0.name).tag($0.reference) }
                }.frame(maxWidth: 360)
                Button(model.l("Refresh list")) { Task { await loadShortcuts() } }
            }
            if loadedShortcuts && shortcuts.isEmpty {
                Text(model.l("No shortcuts found. Create one in the Shortcuts app first.")).foregroundStyle(.secondary)
            }
            if shortcut?.approved == false { Text(model.l("Not approved. Saving approves it to run.")).foregroundStyle(.orange).font(.callout) }
            Spacer(minLength: 80)
        }
    }

    private var comboEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $combo.mode) {
                Text(model.l("One by one")).tag(ActionCombo.Mode.sequence)
                Text(model.l("All at once")).tag(ActionCombo.Mode.parallel)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 260, alignment: .leading)
                .help(model.l("One by one stops at the first failed action."))
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(combo.items.enumerated()), id: \.offset) { offset, action in
                        HStack {
                            Text("\(offset + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 22)
                            Text(model.actionLabel(action)).lineLimit(1)
                            Spacer()
                            Button { combo.items.swapAt(offset, offset - 1) } label: { Image(systemName: "arrow.up") }
                                .disabled(offset == 0).accessibilityLabel(model.l("Move Up"))
                            Button { combo.items.swapAt(offset, offset + 1) } label: { Image(systemName: "arrow.down") }
                                .disabled(offset == combo.items.count - 1).accessibilityLabel(model.l("Move Down"))
                            Button { combo.items.remove(at: offset) } label: { Image(systemName: "trash") }
                                .accessibilityLabel(model.l("Delete Step"))
                        }
                        .padding(10).background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.frame(height: 190)
            Menu(model.l("Add action")) {
                ForEach(model.comboItems) { entry in
                    Button(model.libraryItemLabel(entry)) { combo.items.append(.library(entry.id)) }
                }
            }.frame(width: 200, alignment: .leading).disabled(combo.items.count >= 16 || model.comboItems.isEmpty)
            if model.comboItems.isEmpty {
                Text(model.l("First create a script, shortcut, macro, app, or combination in the library.")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func loadShortcuts() async {
        shortcuts = await ShortcutCatalog.load()
        loadedShortcuts = true
    }

    /// Everything that blocks saving a dictation, each named on its own line.
    private var missing: [String] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = preset.problems.map(\.message)
        if name.isEmpty { result.insert("Enter a name at the top.", at: 0) }
        return result
    }

    /// Saving in the editor means the user has reviewed and approved it.
    private var action: HostAction? {
        switch kind {
        case .script:
            guard !script.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            var value = script
            value.timeout = Double(timeoutText) ?? -1
            value.approved = true
            return .script(value)
        case .shortcut:
            guard var value = shortcut else { return nil }
            value.approved = true
            return .shortcut(value)
        case .combo: return combo.items.isEmpty ? nil : .combo(combo)
        case .dictation: return .dictation(preset)
        case .application, .macro: return nil
        }
    }

    private func save() {
        guard let action else { return }
        if model.saveLibraryAction(id: item?.id, name: name, action: action) != nil { onClose() }
        else { error = model.notice }
    }
}
