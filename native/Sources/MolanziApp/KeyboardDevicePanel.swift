import Carbon.HIToolbox
import SwiftUI
import MolanziCore

/// The Mac keyboard as an input device: one row per trigger, each with the same gestures as a Vibe Key control.
struct KeyboardDevicePanel: View {
    @ObservedObject var model: AppModel
    @State private var adding = false
    @State private var recordingAgain: Int?
    @State private var renaming: Int?
    @State private var nameDraft = ""
    @State private var secureInput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = model.device.fn.keyboardError {
                WarningBanner(text: model.displayError(error))
            }
            if secureInput {
                WarningBanner(text: model.l("Secure input is on, so keyboard triggers can't see keys."), symbol: "lock")
            }
            header
            if model.keyboardTriggers.isEmpty {
                emptyState
            } else {
                VStack(spacing: 6) {
                    ForEach(model.keyboardTriggers) { trigger in row(trigger) }
                }
            }
            Text(model.l("Mapped combinations are blocked from other apps. A modifier on its own always passes through."))
                .font(.callout).foregroundStyle(.secondary)
        }
        .task {
            // Secure Input has no notification; a password field can turn it on at any time.
            while !Task.isCancelled {
                let enabled = IsSecureEventInputEnabled()
                if secureInput != enabled { secureInput = enabled }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .alert(model.l("Rename trigger"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(model.l("Name"), text: $nameDraft)
            Button(model.l("Rename")) {
                if let index = renaming { model.renameKeyboardTrigger(index, to: nameDraft) }
                renaming = nil
            }
            Button(model.l("Cancel"), role: .cancel) { renaming = nil }
        } message: {
            Text(model.l("Leave the name empty to show the key combination."))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(model.l("Keyboard triggers")).font(.headline)
            Text(model.l(model.keyboardTriggersActive ? "Active" : "Off until a trigger with an action is saved"))
                .font(.callout).foregroundStyle(model.keyboardTriggersActive ? Palette.accent : Color.secondary)
            Spacer()
            Button { adding = true } label: { Label(model.l("Add trigger"), systemImage: "plus") }
                .disabled(!model.canEdit || model.keyboardTriggers.count >= KeyboardTrigger.maximumCount)
                .help(model.l("Record a key combination or choose a modifier on its own."))
                .popover(isPresented: $adding, arrowEdge: .bottom) {
                    TriggerRecorderView(model: model, title: model.l("Add trigger")) { model.addKeyboardTrigger($0) }
                }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "keyboard").font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(model.l("No keyboard triggers yet")).font(.system(size: 15, weight: .semibold))
            Text(model.l("Add a key combination or a modifier on its own, then give it actions like a Vibe Key control."))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 22)
        .background(Palette.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
    }

    private func row(_ trigger: KeyboardTrigger) -> some View {
        HStack(spacing: 12) {
            Button { model.selected = trigger.index } label: {
                KeyChordChip(label: trigger.chord.label, selected: model.selected == trigger.index)
            }
            .buttonStyle(.plain)
            .frame(width: 120, alignment: .leading)
            .help(trigger.chord.isModifierOnly ? model.l("A modifier on its own") : model.l("Key combination"))
            .accessibilityLabel(trigger.chord.label)
            Text(trigger.name ?? model.l("No name"))
                .font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(trigger.name == nil ? Color.secondary : Palette.text)
                .frame(width: 150, alignment: .leading)
            GestureAssignmentStrip(model: model, index: trigger.index)
            Menu {
                Button(model.l("Rename…")) { nameDraft = trigger.name ?? ""; renaming = trigger.index }
                Button(model.l("Record again…")) { recordingAgain = trigger.index }
                Divider()
                Button(model.l("Remove"), role: .destructive) { model.removeKeyboardTrigger(trigger.index) }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 16))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(!model.canEdit)
            .accessibilityLabel(model.lf("Options for %@", trigger.title))
        }
        .popover(isPresented: Binding(get: { recordingAgain == trigger.index },
                                      set: { if !$0 { recordingAgain = nil } }), arrowEdge: .bottom) {
            TriggerRecorderView(model: model, title: model.lf("Record %@ again", trigger.title)) {
                model.rerecordKeyboardTrigger(trigger.index, chord: $0)
            }
        }
    }
}
