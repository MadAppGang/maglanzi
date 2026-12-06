import Foundation

public struct ApplicationTarget: Codable, Equatable, Sendable {
    public var bundleIdentifier: String
    public var path: String
    public var name: String

    public init(bundleIdentifier: String, path: String, name: String) {
        self.bundleIdentifier = bundleIdentifier
        self.path = path
        self.name = name
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 200,
              bundleIdentifier.count <= 255, path.count <= 4096,
              !bundleIdentifier.isEmpty || (!path.isEmpty && path.hasPrefix("/") && path.hasSuffix(".app")),
              path.isEmpty || (path.hasPrefix("/") && path.hasSuffix(".app")),
              ![bundleIdentifier, path, name].contains(where: { $0.contains("\0") }) else {
            throw HostActionError.invalidApplication
        }
    }
}

public enum MacroStep: Codable, Equatable, Sendable {
    case keyboard([KeyEntry])
    case application(ApplicationTarget)
    case delay(TimeInterval)
}

public enum HostAction: Codable, Equatable, Sendable {
    case keyboard([KeyEntry])
    case application(ApplicationTarget)
    case macro([MacroStep])
    case library(UUID)
    case momentaryLayer(Int)
    case script(ScriptAction)
    case shortcut(ShortcutTarget)
    case combo(ActionCombo)
    case dictation(DictationPreset)
    /// Opens the most recent dictation for correction; saving replaces the pasted text where that is safe.
    case editLastDictation

    public func validate() throws {
        switch self {
        // The whole configuration validates references; a UUID has no further format to check.
        case .library, .editLastDictation: break
        case .momentaryLayer(let layer):
            guard (1...3).contains(layer) else { throw HostKeymapError.invalidLayer }
        case .keyboard(let entries): try MacKeyEmitter.validate(entries: entries)
        case .application(let target): try target.validate()
        case .script(let script): try script.validate()
        case .shortcut(let target): try target.validate()
        case .combo(let combo): try combo.validate()
        case .dictation(let preset): try preset.validate()
        case .macro(let steps):
            guard (1...32).contains(steps.count) else { throw HostActionError.invalidStepCount }
            for step in steps {
                switch step {
                case .keyboard(let entries): try MacKeyEmitter.validate(entries: entries)
                case .application(let target): try target.validate()
                case .delay(let duration):
                    guard duration.isFinite, (0.05...10).contains(duration) else { throw HostActionError.invalidDelay }
                }
            }
        }
    }
}

public enum HostActionError: LocalizedError, Equatable {
    case invalidApplication, invalidStepCount, invalidDelay, applicationUnavailable, activationFailed, foregroundChanged
    case invalidLibraryName, invalidLibrarySlot, invalidLibraryAction, duplicateLibraryEntry, missingLibraryAction
    case invalidScript, invalidTimeout, invalidShortcut, invalidComboCount, invalidComboItem, invalidDictation(DictationProblem), invalidHook
    case notApproved, commandFailed(Int32), commandLaunchFailed, actionTimedOut, preHookFailed(String)
    case dictationUnavailable, dictationFailed(String), dictationEmpty, keyboardUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidLibraryName: return "Action names must contain 1–80 characters."
        case .invalidLibrarySlot: return "Each action type supports 16 slots (0–15)."
        case .invalidLibraryAction: return "The library cannot store single keys, layer switches, or nested references."
        case .duplicateLibraryEntry: return "The library contains duplicate identifiers or slots of the same kind."
        case .missingLibraryAction: return "The referenced action was not found. Select another action."
        case .invalidScript: return "Scripts must not be empty or exceed 8000 characters."
        case .invalidTimeout: return "The script timeout must be 1–300 seconds."
        case .invalidShortcut: return "Choose a valid shortcut."
        case .invalidComboCount: return "A combination must contain 1–16 actions."
        case .invalidComboItem: return "A combination cannot contain another combination, a dictation action, or a layer switch."
        case .invalidDictation(let problem): return problem.message
        case .invalidHook: return "Before and after actions do not support layer switches or dictation actions, and cannot be used on a layer-switch gesture."
        case .notApproved: return "This script or shortcut came from an imported profile and is not approved. Open it and save to approve it."
        case .commandFailed(let status): return "The command failed with exit code: " + String(status)
        case .commandLaunchFailed: return "Could not start the command."
        case .actionTimedOut: return "The action timed out and was stopped."
        case .preHookFailed(let reason): return "The before action failed, so the main action was cancelled: " + reason
        case .dictationUnavailable: return "Dictation is unavailable."
        case .dictationFailed(let reason): return "Dictation failed: " + reason
        case .dictationEmpty: return "No speech was recognized."
        case .keyboardUnavailable: return "The device is not ready. No keys were sent."
        case .invalidApplication: return "Choose a valid application."
        case .invalidStepCount: return "A macro must contain 1–32 steps."
        case .invalidDelay: return "Macro delays must be 0.05–10 seconds."
        case .applicationUnavailable: return "The configured application could not be found. Choose it again."
        case .activationFailed: return "The app did not become active. The current macro was stopped."
        case .foregroundChanged: return "The active app changed. The current macro was stopped to avoid sending keys to another window."
        }
    }
}

/// A reusable action in the configuration; controls bind by UUID, so editing the name or content keeps the binding.
public struct NamedHostAction: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var slot: Int
    public var action: HostAction

    public init(id: UUID = UUID(), name: String, slot: Int, action: HostAction) {
        self.id = id
        self.name = name
        self.slot = slot
        self.action = action
    }

    public var isMacro: Bool {
        if case .macro = action { return true }
        return false
    }

    /// Each action kind is numbered separately.
    public var kind: String {
        switch action {
        case .macro: return "macro"
        case .application: return "application"
        case .script: return "script"
        case .shortcut: return "shortcut"
        case .combo: return "combo"
        case .dictation: return "dictation"
        case .keyboard, .library, .momentaryLayer, .editLastDictation: return "unsupported"
        }
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= Self.maximumNameLength, !name.contains("\0") else { throw HostActionError.invalidLibraryName }
        guard (0..<Self.slotCount).contains(slot) else { throw HostActionError.invalidLibrarySlot }
        switch action {
        case .application, .macro, .script, .shortcut, .combo, .dictation: try action.validate()
        case .keyboard, .library, .momentaryLayer, .editLastDictation: throw HostActionError.invalidLibraryAction
        }
    }
}
