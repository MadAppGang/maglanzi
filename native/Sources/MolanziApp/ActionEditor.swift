import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MolanziCore

/// Inline editor for the action library. Confirming only updates the library draft; assigning and applying happen separately.
struct ActionEditor: View {
    @ObservedObject var model: AppModel
    let item: NamedHostAction?
    let kind: LibraryActionKind
    let onClose: () -> Void
    @State private var name: String
    @State private var application: ApplicationTarget?
    @State private var steps: [StepDraft]
    @State private var error: String?
    @State private var codeSource = ""
    @State private var validationMessage: String?
    @State private var codeMode = false
    @State private var showsCodeHelp = false
    @State private var recordingID: UUID?
    @StateObject private var recorder = ShortcutRecorder()
    @StateObject private var macroRecorder = MacroRecorder()
    @State private var recordingSessionShown = false
    @State private var recordDelays = true
    private var busyRecording: Bool { recorder.isRecording || macroRecorder.isRecording }

    private struct StepDraft: Identifiable {
        let id = UUID()
        var action: MacroStep
        var delayText: String
        init(action: MacroStep) {
            self.action = action
            if case .delay(let seconds) = action { delayText = String(seconds) }
            else { delayText = "" }
        }
    }

    init(model: AppModel, item: NamedHostAction?, kind: LibraryActionKind,
         initialAction: HostAction? = nil, onClose: @escaping () -> Void) {
        self.model = model
        self.item = item
        self.kind = kind
        self.onClose = onClose
        _name = State(initialValue: item?.name ?? "")
        let action = item?.action ?? initialAction
        if case .application(let target) = action {
            _application = State(initialValue: target)
            _steps = State(initialValue: [])
        } else if case .macro(let values) = action {
            _steps = State(initialValue: values.map { StepDraft(action: $0) })
        } else { _steps = State(initialValue: []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button { onClose() } label: { Image(systemName: "arrow.left") }
                    .buttonStyle(MolanziButtonStyle(.subtle)).disabled(busyRecording)
                    .accessibilityLabel(model.l("Back to Library"))
                Text(model.l(kind == .macro ? (item == nil ? "New Macro" : "Edit Macro") : (item == nil ? "Add App" : "Edit App")))
                    .font(.headline)
                Spacer()
                if let item {
                    Button {
                        if model.removeLibraryAction(item.id) { onClose() }
                    } label: { Image(systemName: "trash") }
                        .disabled(!model.canRemoveLibraryAction(item.id) || busyRecording)
                        .accessibilityLabel(model.l("Delete Library Action"))
                        .help(model.l("Remove all assignments before deleting an action."))
                }
            }
            TextField(model.l("Action Name"), text: $name)
                .textFieldStyle(MolanziTextFieldStyle()).disabled(busyRecording)
            if kind == .application {
                applicationRow(application) { application = $0; if name.isEmpty { name = $0.name } }
                    .help(model.l("Launch or switch to the selected app and wait for it to become active."))
                Spacer(minLength: 100)
            } else {
                HStack(spacing: 6) {
                    Button(model.l("Visual")) { switchEditor(toCode: false) }
                        .buttonStyle(MolanziButtonStyle(codeMode ? .subtle : .secondary))
                    Button("Code") { switchEditor(toCode: true) }
                        .buttonStyle(MolanziButtonStyle(codeMode ? .secondary : .subtle))
                    Spacer()
                    Button { showsCodeHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                        .buttonStyle(MolanziButtonStyle(.subtle)).accessibilityLabel(model.l("Syntax Help"))
                        .popover(isPresented: $showsCodeHelp) { codeHelp }
                }.disabled(busyRecording || recordingSessionShown)
                if recordingSessionShown { recordingPanel }
                else if codeMode { codeEditor }
                else { macroEditor }
            }
            if let error { Text(model.displayError(error)).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                Spacer(minLength: 8)
                Button(model.l("Cancel")) { recorder.reset(); macroRecorder.reset(); onClose() }
                    .disabled(busyRecording)
                Button(model.l("Save Action")) { save() }
                    .buttonStyle(MolanziButtonStyle(.primary))
                    .help(model.l("Save to the library, then click its keycap to assign. Save locally to activate."))
                    .disabled(busyRecording || recordingSessionShown || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (kind == .application ? application == nil : codeMode ? codeSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : steps.isEmpty))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(MolanziButtonStyle())
        .background(ShortcutRecordingFocus(recorder: recorder).frame(width: 0, height: 0))
        .onChange(of: recorder.result) { _, result in
            if let result, let id = recordingID, let position = steps.firstIndex(where: { $0.id == id }) {
                steps[position].action = .keyboard(result.entries)
                recordingID = nil
            }
        }
        .onChange(of: recorder.error) { _, message in
            if let message { error = message; recordingID = nil }
        }
        .onChange(of: codeSource) { _, _ in validationMessage = nil }
        .onDisappear { recorder.reset(); macroRecorder.reset() }
    }

    private var recordingPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(macroRecorder.isRecording ? Color.red : Palette.accent).frame(width: 8, height: 8)
                Text(model.l(macroRecorder.isRecording ? "Recording Macro…" : "Recording Stopped")).font(.headline)
                Spacer()
                Text(model.lf("%d / 32 steps", macroRecorder.steps.count)).monospacedDigit().foregroundStyle(.secondary)
            }
            if macroRecorder.isRecording {
                Text(model.l("Press keys or shortcuts in sequence, then click Stop."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(macroRecorder.steps.enumerated()), id: \.offset) { index, step in
                        HStack {
                            Text(String(index + 1)).foregroundStyle(.secondary).frame(width: 24)
                            if case .keyboard(let keys) = step { Text(model.actionLabel(entries: keys)) }
                            else if case .delay(let seconds) = step { Text(model.lf("Wait %.2f seconds", seconds)) }
                            Spacer()
                        }.font(.system(size: 14, design: .monospaced))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 180).padding(12).background(Palette.background, in: RoundedRectangle(cornerRadius: 8))
            if let error = macroRecorder.error { Text(model.displayError(error)).font(.caption).foregroundStyle(.orange) }
            HStack {
                if macroRecorder.isRecording {
                    Button(model.l("Stop Recording")) { macroRecorder.stop() }.buttonStyle(MolanziButtonStyle(.primary))
                } else {
                    Button(model.l("Discard Recording")) { macroRecorder.reset(); recordingSessionShown = false }
                    Spacer()
                    Button(model.l("Append Recording")) {
                        guard steps.count + macroRecorder.steps.count <= 32 else { error = "A macro must contain 1–32 steps."; return }
                        steps += macroRecorder.steps.map { StepDraft(action: $0) }
                        macroRecorder.reset(); recordingSessionShown = false; error = nil
                    }.buttonStyle(MolanziButtonStyle(.primary)).disabled(macroRecorder.steps.isEmpty)
                }
            }
        }
    }

    private var codeEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextEditor(text: $codeSource)
                .font(.system(size: 13, design: .monospaced))
                .autocorrectionDisabled()
                .accessibilityLabel(model.l("Macro Code"))
                .padding(8).frame(height: 210).background(Palette.background, in: RoundedRectangle(cornerRadius: 8))
            if let validationMessage { Text(validationMessage).font(.caption).foregroundStyle(.green) }
            HStack {
                Button(model.l("Validate Code")) {
                    do {
                        let parsed = try QMKMacroCodec.decode(codeSource)
                        try HostAction.macro(parsed).validate()
                        error = nil
                        validationMessage = model.lf("Valid code: %d steps.", parsed.count)
                    } catch { self.error = error.localizedDescription }
                }
                Button(model.l("Fill Codex Focus Macro")) { fillCodex() }
                Spacer()
            }
        }
    }

    private var codeHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.l("QMK Macro Code")).font(.headline)
            Text(model.l("QMK macro syntax subset; app switching uses the MOLANZI_APP extension."))
            Text("MOLANZI_APP(\"com.openai.codex\");\nwait_ms(800);\ntap_code16(LCTL(LALT(LGUI(KC_I))));")
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text(model.l("Use QMK keycodes and millisecond delays. Only supported macro statements are parsed; arbitrary C code is not executed."))
            Text(model.l("Code is validated when switching to Visual or using the action. Errors do not overwrite existing steps."))
            Link(model.l("Official QMK Macro Documentation"), destination: URL(string: "https://docs.qmk.fm/feature_macros")!)
        }.padding(20).frame(width: 420)
    }

    private func switchEditor(toCode: Bool) {
        guard toCode != codeMode else { return }
        do {
            if toCode { codeSource = try QMKMacroCodec.encode(try validatedSteps()) }
            else {
                let parsed = try QMKMacroCodec.decode(codeSource)
                try HostAction.macro(parsed).validate()
                steps = parsed.map { StepDraft(action: $0) }
            }
            codeMode = toCode
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private var macroEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    error = nil
                    macroRecorder.start(window: NSApp.keyWindow, recordDelays: recordDelays)
                    recordingSessionShown = true
                } label: { Label(model.l("Record Macro"), systemImage: "record.circle") }
                    .disabled(recorder.isRecording)
                Toggle(model.l("Record Delays"), isOn: $recordDelays).toggleStyle(.checkbox).font(.caption)
                    .disabled(recorder.isRecording)
                Spacer()
                Menu {
                    Button(model.l("Fill Codex Focus Macro")) { fillCodex() }
                } label: { Label(model.l("Templates"), systemImage: "sparkles") }
                    .menuStyle(.borderlessButton).padding(.horizontal, 10).frame(height: 34)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 6)).fixedSize().disabled(recorder.isRecording)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { offset, step in
                        stepRow(offset, step: step)
                    }
                    if steps.isEmpty {
                        Text(model.l("No steps yet"))
                            .foregroundStyle(.secondary).padding(36)
                    }
                }
            }.frame(height: 230)
            HStack(spacing: 8) {
                Button(model.l("Add App")) {
                    if let target = chooseApplication() { steps.append(StepDraft(action: .application(target))) }
                }
                Button(model.l("Add Shortcut")) { steps.append(StepDraft(action: .keyboard([KeyEntry(code: 0x28)]))) }
                Button(model.l("Add Delay")) { steps.append(StepDraft(action: .delay(0.8))) }
                Spacer()
                Text(model.lf("%d / 32 steps", steps.count)).foregroundStyle(.secondary)
            }.disabled(steps.count >= 32 || recorder.isRecording)
        }
    }

    private func stepRow(_ offset: Int, step: StepDraft) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(offset + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 22)
                switch step.action {
                case .application(let target):
                    applicationRow(target) { steps[offset].action = .application($0) }
                case .delay:
                    Label(model.l("Delay"), systemImage: "clock")
                    TextField(model.l("Seconds"), text: Binding(get: { steps[offset].delayText }, set: { steps[offset].delayText = $0 }))
                        .textFieldStyle(MolanziTextFieldStyle()).frame(width: 80)
                    Text(model.l("seconds (0.05–10)")).foregroundStyle(.secondary)
                    Spacer()
                case .keyboard(let keys):
                    Label(model.actionLabel(entries: keys), systemImage: "keyboard").lineLimit(2)
                    Spacer()
                    Button(model.l(recordingID == step.id ? "Press a shortcut…" : "Record Shortcut")) {
                        error = nil
                        recordingID = step.id
                        recorder.start(window: NSApp.keyWindow)
                        if !recorder.isRecording { error = recorder.error; recordingID = nil }
                    }.disabled(recorder.isRecording)
                }
                Button { steps.swapAt(offset, offset - 1) } label: { Image(systemName: "arrow.up") }
                    .disabled(offset == 0 || recorder.isRecording).help(model.l("Move Up"))
                    .accessibilityLabel(model.l("Move Up"))
                Button { steps.swapAt(offset, offset + 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(offset == steps.count - 1 || recorder.isRecording).help(model.l("Move Down"))
                    .accessibilityLabel(model.l("Move Down"))
                Button { steps.remove(at: offset) } label: { Image(systemName: "trash") }
                    .disabled(recorder.isRecording).help(model.l("Delete Step"))
                    .accessibilityLabel(model.l("Delete Step"))
            }
            if case .keyboard(let keys) = step.action {
                HStack {
                    ForEach([(UInt8(0xE0), "⌃"), (0xE1, "⇧"), (0xE2, "⌥"), (0xE3, "⌘")], id: \.0) { code, title in
                        Toggle(title, isOn: Binding(get: { keys.contains { $0.code == code } }, set: { enabled in
                            var updated = keys.filter { $0.code != code }
                            if enabled { updated.insert(KeyEntry(code: code), at: 0) }
                            steps[offset].action = .keyboard(updated)
                        })).toggleStyle(MolanziToggleStyle())
                    }
                    Menu(model.l("Choose Key")) {
                        ForEach(KeyCatalog.categories, id: \.self) { category in
                            Menu(model.categoryTitle(category)) {
                                ForEach(KeyCatalog.options.filter { $0.category == category && model.isSupported($0.code) }) { key in
                                    Button(model.keyLabel(key.code)) {
                                        let modifiers = keys.filter { (0xE0...0xE7).contains($0.code) }
                                        steps[offset].action = .keyboard(modifiers + [KeyEntry(code: key.code)])
                                    }
                                }
                            }
                        }
                    }.menuStyle(.borderlessButton).padding(.horizontal, 10).frame(width: 150, height: 34)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                }.disabled(recorder.isRecording)
            }
        }
        .padding(12).background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private func applicationRow(_ target: ApplicationTarget?, set: @escaping (ApplicationTarget) -> Void) -> some View {
        HStack {
            Image(systemName: "app")
            Text(target?.name ?? model.l("No app selected"))
                .help(target?.path ?? "")
            Spacer()
            Button(model.l("Choose App…")) { if let target = chooseApplication() { set(target) } }
                .disabled(recorder.isRecording)
        }
    }

    private func chooseApplication() -> ApplicationTarget? {
        let panel = NSOpenPanel()
        panel.title = model.l("Choose App")
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier else {
            error = "Choose a valid macOS app."; return nil
        }
        return ApplicationTarget(bundleIdentifier: identifier, path: url.path,
                                 name: url.deletingPathExtension().lastPathComponent)
    }

    private func fillCodex() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            error = "Codex was not found. Use Add App to choose it."; return
        }
        steps = [StepDraft(action: .application(ApplicationTarget(bundleIdentifier: "com.openai.codex", path: url.path, name: "Codex"))),
                 StepDraft(action: .delay(0.8)),
                 StepDraft(action: .keyboard([0xE0, 0xE2, 0xE3, 0x0C].map { KeyEntry(code: $0) }))]
        error = nil
        if name.isEmpty { name = model.l("Focus Codex") }
        if codeMode {
            do { codeSource = try QMKMacroCodec.encode(try validatedSteps()) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func validatedSteps() throws -> [MacroStep] {
        try steps.map { step in
            if case .delay = step.action {
                guard let value = Double(step.delayText.replacingOccurrences(of: ",", with: ".")),
                      value.isFinite, (0.05...10).contains(value) else { throw HostActionError.invalidDelay }
                return .delay(value)
            }
            return step.action
        }
    }

    private func save() {
        let action: HostAction
        if kind == .application {
            guard let application else { return }
            action = .application(application)
        } else if codeMode {
            do { action = .macro(try QMKMacroCodec.decode(codeSource)) }
            catch { self.error = error.localizedDescription; return }
        } else {
            do { action = .macro(try validatedSteps()) }
            catch { self.error = error.localizedDescription; return }
        }
        if model.saveLibraryAction(id: item?.id, name: name, action: action) != nil { onClose() }
        else { error = model.notice }
    }
}
