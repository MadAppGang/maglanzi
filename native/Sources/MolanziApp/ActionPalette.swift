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
        case .keyboard, .library, .momentaryLayer, .editLastDictation: return false
        }
    }
}

/// Categories, keycaps and the editor live in the lower half. Creating an action and assigning it are separate steps.
/// Every key section sits in one scroll area, so modifiers toggled in one section combine with a key from another.
struct ActionPalette: View {
    @ObservedObject var model: AppModel
    var minimumHeight: CGFloat = 280
    @State private var mode: Mode = .keys
    /// The key section at the top of the scroll area; setting it scrolls there.
    @State private var visibleSection: String?
    @State private var search = ""
    @State private var combination = KeyCombination()
    @State private var sidebarHeight: CGFloat = 0
    @State private var gridWidth: CGFloat = 0
    @State private var editor: EditTarget?
    private struct EditTarget: Identifiable {
        let id = UUID()
        var item: NamedHostAction?
        var kind: LibraryActionKind
        var initialAction: HostAction?
    }
    /// Key sections share one scrolling view; the other entries each switch to a view of their own.
    private enum Mode: Equatable {
        case keys, shortcut, layer, library(LibraryActionKind), correction
    }
    private struct SidebarEntry: Identifiable {
        let title: String
        let symbol: String
        let mode: Mode
        var id: String { title }
    }
    private struct KeySection: Identifiable {
        let name: String
        let keys: [KeyOption]
        var id: String { name }
    }
    private static let keySpacing: CGFloat = 6
    private static let keyMinWidth: CGFloat = 70
    private static let keyMaxWidth: CGFloat = 100

    private var otherEntries: [SidebarEntry] {
        [SidebarEntry(title: "Shortcut", symbol: "command", mode: .shortcut),
         SidebarEntry(title: "Layer", symbol: "square.stack", mode: .layer)]
            + LibraryActionKind.all.map { SidebarEntry(title: $0.title, symbol: $0.symbol, mode: .library($0)) }
            + [SidebarEntry(title: "Edit dictation", symbol: "text.cursor", mode: .correction)]
    }
    private var rowHeight: CGFloat {
        let count = KeyCatalog.pickerSections.count + otherEntries.count
        return min(28, max(22, (minimumHeight - 58) / CGFloat(count)))
    }
    /// The key area scrolls inside a fixed height: the palette's minimum, or the sidebar's height when that is taller.
    private var paneHeight: CGFloat { max(minimumHeight, sidebarHeight) }
    private var keySections: [KeySection] {
        // The protocol catalog keeps key names from old configs; the picker only shows keys the current driver can send.
        let supported = KeyCatalog.options.filter { $0.code != 0 && model.isSupported($0.code) && matchesSearch($0) }
        return KeyCatalog.pickerSections
            .map { name in KeySection(name: name, keys: supported.filter { $0.category == name }) }
            .filter { !$0.keys.isEmpty }
    }
    private func matchesSearch(_ key: KeyOption) -> Bool {
        search.isEmpty
            || model.l(key.label).localizedCaseInsensitiveContains(search)
            || key.label.localizedCaseInsensitiveContains(search)
            || String(format: "0x%02X", key.code).localizedCaseInsensitiveContains(search)
    }
    /// The section shown highlighted in the sidebar: the one in view, or the first one before any scrolling.
    private var highlightedSection: String? {
        guard mode == .keys, editor == nil else { return nil }
        let names = keySections.map(\.name)
        if let visibleSection, names.contains(visibleSection) { return visibleSection }
        return names.first
    }

    private func sectionSymbol(_ name: String) -> String {
        switch name {
        case "Common": return "star"
        case "Navigation": return "arrow.up.and.down.and.arrow.left.and.right"
        case "Modifiers": return "shift"
        case "Letters": return "a.square"
        case "Numbers": return "number.square"
        case "Symbols": return "chevron.left.forwardslash.chevron.right"
        case "Function Keys": return "f.square"
        case "Keypad": return "square.grid.3x3"
        default: return "keyboard"
        }
    }

    var body: some View {
        let keysShown = editor == nil && mode == .keys
        HStack(alignment: .top, spacing: 0) {
            sidebar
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
                } else {
                    switch mode {
                    case .keys: keyboard
                    case .shortcut: ShortcutAssignmentEditor(model: model)
                    case .layer: layers
                    case .library(let kind): library(kind)
                    case .correction: correction
                    }
                }
            }
            .padding(14)
            .frame(height: keysShown ? paneHeight : nil)
            .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .topLeading)
        }
        .background(Palette.surface.opacity(0.23), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.07), lineWidth: 1))
        .buttonStyle(MolanziButtonStyle())
        .onChange(of: model.selected) { seedCombination() }
        .onChange(of: model.gesture) { seedCombination() }
        .onChange(of: model.activeStage) { seedCombination() }
        .onChange(of: model.selectedLayer) { seedCombination() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(KeyCatalog.pickerSections, id: \.self) { name in
                sidebarButton(name, symbol: sectionSymbol(name), selected: highlightedSection == name) { showSection(name) }
            }
            Divider().padding(.vertical, 4)
            ForEach(otherEntries) { entry in
                sidebarButton(entry.title, symbol: entry.symbol, selected: editor == nil && mode == entry.mode) {
                    mode = entry.mode
                    search = ""
                }
            }
        }
        .frame(width: 148).padding(10)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sidebarHeight = $0 }
    }

    private func sidebarButton(_ name: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(model.l(name))
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 10).frame(height: rowHeight)
            .foregroundStyle(selected ? Palette.accent : Palette.text)
            .background(selected ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(editor != nil)
            .accessibilityLabel(model.lf("Key Category: %@", model.l(name)))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Opens the key list if another view is showing, then scrolls the section's heading to the top.
    private func showSection(_ name: String) {
        search = ""
        guard mode == .keys else {
            visibleSection = name
            mode = .keys
            return
        }
        guard visibleSection != name else {
            // The binding only scrolls on a change, so a section already at the top scrolls back to its heading in two steps.
            visibleSection = nil
            DispatchQueue.main.async { withAnimation(.easeInOut(duration: 0.25)) { visibleSection = name } }
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) { visibleSection = name }
    }

    /// Starts from the modifiers of the current shortcut, so its key shows as selected and a new key keeps them.
    private func seedCombination() {
        combination = KeyCombination(seeding: model.selectedStageAction)
    }

    private var keyboard: some View {
        let sections = keySections
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: Self.keySpacing) {
                HStack(spacing: Self.keySpacing) { specialKeys }
                    .frame(width: Self.keyMinWidth * 2 + Self.keySpacing)
                Spacer(minLength: 8)
                TextField(model.l("Search keys"), text: $search)
                    .textFieldStyle(MolanziTextFieldStyle()).frame(width: 180)
            }
            combinationBar
            if sections.isEmpty {
                Text(model.l("No keys match the search.")).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.l(section.name)).font(.headline)
                                keyGrid(section.keys)
                            }
                            .id(section.name)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                    .scrollTargetLayout()
                }
                .scrollPosition(id: $visibleSection, anchor: .top)
            }
        }
        .onAppear(perform: seedCombination)
    }

    /// The modifiers waiting for a key, plus assigning them alone or clearing them.
    private var combinationBar: some View {
        HStack(spacing: 8) {
            Text(combinationText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(combination.isEmpty ? Color.secondary : Palette.accent)
                .padding(.horizontal, 10).frame(minHeight: 28)
                .background(Palette.background, in: RoundedRectangle(cornerRadius: 6))
                .help(model.l("Click modifier keys to turn them on, then click any other key to assign the combination."))
                .accessibilityLabel(model.lf("Modifiers: %@", combinationText))
            Spacer(minLength: 8)
            Button(model.l("Assign modifiers only")) { model.assignToStage(.keyboard(combination.modifierEntries)) }
                .disabled(combination.isEmpty || !model.canEdit)
            Button(model.l("Clear")) { combination.clear() }
                .buttonStyle(MolanziButtonStyle(.subtle))
                .disabled(combination.isEmpty)
        }
    }

    private var combinationText: String {
        guard !combination.isEmpty else { return model.l("No modifiers") }
        let symbols: [UInt8: String] = [
            0xE0: "⌃", 0xE1: "⇧", 0xE2: "⌥", 0xE3: "⌘",
            0xE4: "Right ⌃", 0xE5: "Right ⇧", 0xE6: "Right ⌥", 0xE7: "Right ⌘", 1: "Fn"
        ]
        return combination.modifierEntries.compactMap { symbols[$0.code] }.joined(separator: " ") + " + …"
    }

    /// An eager grid sized like an adaptive one, so every section has its final height and jumps land exactly.
    private func keyGrid(_ keys: [KeyOption]) -> some View {
        let spacing = Self.keySpacing
        let columns = max(1, Int((gridWidth + spacing) / (Self.keyMinWidth + spacing)))
        let width = max(1, min(Self.keyMaxWidth, (gridWidth - spacing * CGFloat(columns - 1)) / CGFloat(columns)))
        let rows = stride(from: 0, to: keys.count, by: columns).map { Array(keys[$0..<min($0 + columns, keys.count)]) }
        return VStack(alignment: .leading, spacing: spacing) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(rows[row]) { key in keycap(key).frame(width: width) }
                }
            }
        }
    }

    /// A modifier toggles in the combination; any other key completes the combination and assigns it.
    private func keycap(_ key: KeyOption) -> some View {
        let isModifier = KeyCombination.isModifier(key.code)
        let entries = combination.entries(completing: key.code)
        let selected = isModifier ? combination.contains(key.code) : model.selectedStageAction == .keyboard(entries)
        return Button {
            if isModifier { combination.toggle(key.code) } else { model.assignToStage(.keyboard(entries)) }
        } label: {
            Text(model.keyLabel(key.code)).lineLimit(2).multilineTextAlignment(.center)
        }
        .buttonStyle(KeycapButtonStyle(selected: selected))
        .disabled(!model.canEdit)
        .help(isModifier ? model.l("Turn this modifier on or off for the next key") : model.l("Assign to selected action"))
        .accessibilityLabel(isModifier ? model.lf("Modifier %@", model.keyLabel(key.code))
                                       : model.lf("Assign %@", model.actionLabel(entries: entries)))
        .accessibilityAddTraits(selected ? .isSelected : [])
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

    private var correction: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit last dictation").font(.headline)
            Text("Opens the last dictation in a small window at the text cursor. Return saves the correction, which is remembered "
                + "as when a transcript is edited in History, and replaces the pasted text if it is still right before the cursor. "
                + "Otherwise the corrected text is copied. Shift+Return adds a line, Esc closes without changes.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90, maximum: 180), spacing: 8)], spacing: 8) {
                specialKeys
                Button { model.assignToStage(.editLastDictation) } label: {
                    Label(model.l("Edit last dictation"), systemImage: "text.cursor")
                }
                .buttonStyle(KeycapButtonStyle(selected: model.selectedStageAction == .editLastDictation))
                .disabled(!model.stageAccepts(.editLastDictation))
                .accessibilityLabel(model.l("Assign Edit last dictation"))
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
                        libraryKeycap(item, kind: kind, canAdd: model.canEdit && items.count < NamedHostAction.slotCount)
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

    private func libraryKeycap(_ item: NamedHostAction, kind: LibraryActionKind, canAdd: Bool) -> some View {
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
                if kind == .dictation {
                    Button { model.duplicateLibraryAction(item.id) } label: { Image(systemName: "plus.square.on.square") }
                        .buttonStyle(MolanziButtonStyle(.subtle))
                        .disabled(!canAdd)
                        .accessibilityLabel(model.lf("Duplicate %@", model.libraryItemLabel(item)))
                        .help(model.l("Duplicate"))
                }
                Button { editor = EditTarget(item: item, kind: kind) } label: { Image(systemName: "pencil") }
                    .buttonStyle(MolanziButtonStyle(.subtle))
                    .accessibilityLabel(model.lf("Edit %@", model.libraryItemLabel(item)))
                    .help(model.lf("%d assignments", model.usageCount(item.id)))
            }
        }
        .contextMenu {
            Button(model.l("Edit")) { editor = EditTarget(item: item, kind: kind) }
            if kind == .dictation {
                Button(model.l("Duplicate")) { model.duplicateLibraryAction(item.id) }.disabled(!canAdd)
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
