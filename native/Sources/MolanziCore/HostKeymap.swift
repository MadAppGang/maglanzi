import Foundation

public enum HostKeymapError: LocalizedError, Equatable {
    case unsupportedVersion
    case invalidControls
    case invalidLayer
    case invalidLayerAction
    case invalidTiming
    case invalidLongPressTapCount
    case invalidPressTapCount
    case invalidDoublePressBehavior
    case invalidInheritedGestures
    case unsupportedGesture
    case invalidName
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion: return "This profile version is not supported."
        case .invalidControls: return "A profile must contain exactly six controls, each appearing once."
        case .invalidLayer: return "Layer IDs must be unique and within 1–3. Each layer must have unique control indices within 0–5."
        case .invalidLayerAction: return "Layer switches need a key or the knob press, with a target layer from 1 to 3."
        case .invalidTiming: return "The double-press interval must be 0.15–0.5 seconds. The long-press threshold must be 0.3–2 seconds and greater than the double-press interval."
        case .invalidInheritedGestures: return "The base layer cannot inherit actions from another layer."
        case .invalidPressTapCount: return "Single- and double-press repeat counts must be 2–20."
        case .invalidDoublePressBehavior: return "A double-press action cannot hold a key; choose a single tap or repeat."
        case .invalidLongPressTapCount: return "Long-press tap count must be between 2 and 20."
        case .unsupportedGesture: return "Knob rotation does not support double-press or long-press actions."
        case .invalidName: return "A profile name is required and must not exceed 80 characters."
        case .tooLarge: return "Profile files must not exceed 256 KiB."
        }
    }
}

public enum LongPressBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case hold, tap, burst
    case repeatWhileHeld = "repeat"
    public var id: Self { self }
}

public enum ControlGesture: String, Codable, CaseIterable, Sendable {
    case press, doublePress, longPress
}

public struct ControlActionMap: Codable, Equatable, Sendable {
    public var index: Int
    public var press: [KeyEntry]
    public var doublePress: [KeyEntry]?
    public var longPress: [KeyEntry]?
    public var pressAction: HostAction?
    public var doublePressAction: HostAction?
    public var longPressAction: HostAction?
    public var effectivePress: HostAction { pressAction ?? .keyboard(press) }
    public var effectiveDoublePress: HostAction? { doublePressAction ?? doublePress.map(HostAction.keyboard) }
    public var effectiveLongPress: HostAction? { longPressAction ?? longPress.map(HostAction.keyboard) }
    public var pressBehavior: LongPressBehavior
    public var pressTapCount: Int
    public var doublePressBehavior: LongPressBehavior
    public var doublePressTapCount: Int
    public var longPressBehavior: LongPressBehavior
    public var longPressTapCount: Int
    public var inheritedGestures: Set<ControlGesture>
    public var pressHooks: GestureHooks?
    public var doublePressHooks: GestureHooks?
    public var longPressHooks: GestureHooks?

    public init(index: Int, press: [KeyEntry], doublePress: [KeyEntry]? = nil,
                longPress: [KeyEntry]? = nil, longPressBehavior: LongPressBehavior = .hold, longPressTapCount: Int = 2,
                pressAction: HostAction? = nil, doublePressAction: HostAction? = nil, longPressAction: HostAction? = nil,
                pressBehavior: LongPressBehavior = .hold, pressTapCount: Int = 2,
                doublePressBehavior: LongPressBehavior = .tap, doublePressTapCount: Int = 2,
                inheritedGestures: Set<ControlGesture> = [],
                pressHooks: GestureHooks? = nil, doublePressHooks: GestureHooks? = nil, longPressHooks: GestureHooks? = nil) {
        self.index = index
        self.press = press
        self.doublePress = doublePress
        self.longPress = longPress
        self.pressAction = pressAction
        self.doublePressAction = doublePressAction
        self.longPressAction = longPressAction
        self.pressBehavior = pressBehavior
        self.pressTapCount = pressTapCount
        self.doublePressBehavior = doublePressBehavior
        self.doublePressTapCount = doublePressTapCount
        self.longPressBehavior = longPressBehavior
        self.longPressTapCount = longPressTapCount
        self.inheritedGestures = inheritedGestures
        self.pressHooks = pressHooks
        self.doublePressHooks = doublePressHooks
        self.longPressHooks = longPressHooks
    }

    private enum CodingKeys: String, CodingKey {
        case index, press, doublePress, longPress, longPressBehavior, longPressTapCount
        case pressAction, doublePressAction, longPressAction
        case pressBehavior, pressTapCount, doublePressBehavior, doublePressTapCount, inheritedGestures
        case pressHooks, doublePressHooks, longPressHooks
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        index = try values.decode(Int.self, forKey: .index)
        press = try values.decode([KeyEntry].self, forKey: .press)
        doublePress = try values.decodeIfPresent([KeyEntry].self, forKey: .doublePress)
        longPress = try values.decodeIfPresent([KeyEntry].self, forKey: .longPress)
        pressAction = try values.decodeIfPresent(HostAction.self, forKey: .pressAction)
        doublePressAction = try values.decodeIfPresent(HostAction.self, forKey: .doublePressAction)
        longPressAction = try values.decodeIfPresent(HostAction.self, forKey: .longPressAction)
        pressBehavior = try values.decodeIfPresent(LongPressBehavior.self, forKey: .pressBehavior) ?? .hold
        pressTapCount = try values.decodeIfPresent(Int.self, forKey: .pressTapCount) ?? 2
        doublePressBehavior = try values.decodeIfPresent(LongPressBehavior.self, forKey: .doublePressBehavior) ?? .tap
        doublePressTapCount = try values.decodeIfPresent(Int.self, forKey: .doublePressTapCount) ?? 2
        inheritedGestures = try values.decodeIfPresent(Set<ControlGesture>.self, forKey: .inheritedGestures) ?? []
        pressHooks = try values.decodeIfPresent(GestureHooks.self, forKey: .pressHooks)
        doublePressHooks = try values.decodeIfPresent(GestureHooks.self, forKey: .doublePressHooks)
        longPressHooks = try values.decodeIfPresent(GestureHooks.self, forKey: .longPressHooks)
        // Old configurations lack this field; their hold action always lasted until the physical release.
        longPressBehavior = try values.decodeIfPresent(LongPressBehavior.self, forKey: .longPressBehavior) ?? .hold
        longPressTapCount = try values.decodeIfPresent(Int.self, forKey: .longPressTapCount) ?? 2
    }
}

/// Sparse layer: unconfigured controls fall through to lower active layers, then the base layer.
public struct HostLayer: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var controls: [ControlActionMap]

    public init(id: Int, controls: [ControlActionMap] = []) {
        self.id = id
        self.controls = controls
    }
}

public struct HostKeymap: Codable, Equatable, Sendable {
    public static let maximumJSONBytes = 256 * 1024
    /// The first edit uses a separate local draft that does not depend on device readback; it activates only after the user saves.
    public static let defaultKeymap = HostKeymap(controls: DeviceProtocol.defaultCodes.enumerated().map {
        ControlActionMap(index: $0.offset, press: [KeyEntry(code: $0.element)])
    })
    public var version: Int = 1
    public var controls: [ControlActionMap] {
        didSet {
            normalizeVersion()
        }
    }
    public var actionLibrary: [NamedHostAction] {
        didSet { normalizeVersion() }
    }
    public var layers: [HostLayer] {
        didSet { normalizeVersion() }
    }
    private var allControls: [ControlActionMap] { controls + layers.flatMap(\.controls) }
    private var requiredVersion: Int {
        if allControls.contains(where: { control in
            [control.pressBehavior, control.doublePressBehavior, control.longPressBehavior].contains(.repeatWhileHeld)
                || control.switchesLayerOnce
                || [control.pressHooks, control.doublePressHooks, control.longPressHooks].contains { $0 != nil }
                || [control.pressAction, control.doublePressAction, control.longPressAction].contains { $0?.needsSession == true }
        }) || actionLibrary.contains(where: { $0.action.needsSession }) { return 6 }
        if allControls.contains(where: { $0.pressBehavior != .hold || $0.pressTapCount != 2
            || $0.doublePressBehavior != .tap || $0.doublePressTapCount != 2 || !$0.inheritedGestures.isEmpty }) { return 5 }
        if !layers.isEmpty || allControls.contains(where: { control in
            [control.pressAction, control.doublePressAction, control.longPressAction].contains { action in
                if case .momentaryLayer = action { return true }
                return false
            }
        }) { return 4 }
        if !actionLibrary.isEmpty || controls.contains(where: { control in
            [control.pressAction, control.doublePressAction, control.longPressAction].contains { action in
                if case .library = action { return true }
                return false
            }
        }) { return 3 }
        return hasExtendedActions ? 2 : 1
    }
    private mutating func normalizeVersion() {
        if (1...6).contains(version) { version = requiredVersion }
    }
    private var hasExtendedActions: Bool {
        controls.contains { $0.pressAction != nil || $0.doublePressAction != nil || $0.longPressAction != nil }
    }
    public var doublePressWindow: TimeInterval
    public var longPressThreshold: TimeInterval

    public init(controls: [ControlActionMap], doublePressWindow: TimeInterval = 0.25,
                longPressThreshold: TimeInterval = 0.5, actionLibrary: [NamedHostAction] = [], layers: [HostLayer] = []) {
        self.controls = controls
        self.actionLibrary = actionLibrary
        self.layers = layers
        self.doublePressWindow = doublePressWindow
        self.longPressThreshold = longPressThreshold
        normalizeVersion()
    }

    public static func fromDeviceBindings(_ bindings: [KeyBinding]) throws -> HostKeymap {
        let map = HostKeymap(controls: bindings.sorted { $0.index < $1.index }.map {
            ControlActionMap(index: $0.index, press: $0.entries)
        })
        try map.validate()
        return map
    }

    public func validate() throws {
        guard (1...6).contains(version), version >= requiredVersion else {
            throw HostKeymapError.unsupportedVersion
        }
        guard controls.count == 6, Set(controls.map(\.index)) == Set(0..<6) else {
            throw HostKeymapError.invalidControls
        }
        guard controls.allSatisfy({ $0.inheritedGestures.isEmpty }) else { throw HostKeymapError.invalidInheritedGestures }
        guard Set(layers.map(\.id)).count == layers.count,
              layers.allSatisfy({ layer in
                  (1...3).contains(layer.id) && Set(layer.controls.map(\.index)).count == layer.controls.count
                      && layer.controls.allSatisfy { (0..<6).contains($0.index) }
              }) else { throw HostKeymapError.invalidLayer }
        guard doublePressWindow.isFinite, longPressThreshold.isFinite,
              (0.15...0.5).contains(doublePressWindow), (0.3...2).contains(longPressThreshold),
              longPressThreshold > doublePressWindow else { throw HostKeymapError.invalidTiming }
        guard Set(actionLibrary.map(\.id)).count == actionLibrary.count else {
            throw HostActionError.duplicateLibraryEntry
        }
        var slots = Set<String>()
        for item in actionLibrary {
            try item.validate()
            guard slots.insert("\(item.kind)-\(item.slot)").inserted else {
                throw HostActionError.duplicateLibraryEntry
            }
        }
        // Unassigned groups must resolve fully too, rather than failing only when triggered.
        for item in actionLibrary where resolve(item.action) == nil { throw HostActionError.missingLibraryAction }
        for control in allControls {
            if case .momentaryLayer(let target) = control.effectivePress {
                guard control.index < 4, (1...3).contains(target) else {
                    throw HostKeymapError.invalidLayerAction
                }
            }
            if case .momentaryLayer(let target) = control.effectiveDoublePress {
                guard control.index < 4, (1...3).contains(target) else { throw HostKeymapError.invalidLayerAction }
            }
            if case .momentaryLayer(let target) = control.effectiveLongPress {
                guard control.index < 4, (1...3).contains(target) else {
                    throw HostKeymapError.invalidLayerAction
                }
            }
            guard (2...20).contains(control.pressTapCount), (2...20).contains(control.doublePressTapCount) else {
                throw HostKeymapError.invalidPressTapCount
            }
            guard control.doublePressBehavior != .hold,
                  control.index < 4 || control.pressBehavior != .repeatWhileHeld else { throw HostKeymapError.invalidDoublePressBehavior }
            guard (2...20).contains(control.longPressTapCount) else { throw HostKeymapError.invalidLongPressTapCount }
            guard control.index < 4 || (control.effectiveDoublePress == nil && control.effectiveLongPress == nil && control.longPressBehavior == .hold) else {
                throw HostKeymapError.unsupportedGesture
            }
            for action in [control.effectivePress, control.effectiveDoublePress, control.effectiveLongPress].compactMap({ $0 }) {
                guard let resolved = resolve(action) else { throw HostActionError.missingLibraryAction }
                try resolved.validate()
            }
            for (hooks, main) in [(control.pressHooks, control.effectivePress as HostAction?),
                                  (control.doublePressHooks, control.effectiveDoublePress),
                                  (control.longPressHooks, control.effectiveLongPress)] {
                guard let hooks, !hooks.isEmpty else { continue }
                if case .momentaryLayer? = main { throw HostActionError.invalidHook }
                for (hook, count) in [(hooks.pre, hooks.preTapCount), (hooks.post, hooks.postTapCount)] {
                    guard let hook else { continue }
                    if let count {
                        guard case .keyboard = hook, (2...20).contains(count) else { throw HostActionError.invalidHook }
                    }
                    guard let resolved = resolve(hook) else { throw HostActionError.missingLibraryAction }
                    switch resolved {
                    case .momentaryLayer, .dictation: throw HostActionError.invalidHook
                    default: try resolved.validate()
                    }
                }
            }
            try MacKeyEmitter.validate(entries: control.press)
            if let action = control.doublePress { try MacKeyEmitter.validate(entries: action) }
            if let action = control.longPress { try MacKeyEmitter.validate(entries: action) }
        }
    }

    /// Resolves library references and group members; groups are one level deep, so this never recurses.
    public func resolve(_ action: HostAction?) -> HostAction? {
        guard let action else { return nil }
        switch action {
        case .library(let id):
            guard let item = actionLibrary.first(where: { $0.id == id }) else { return nil }
            switch item.action {
            case .application, .macro, .script, .shortcut, .dictation: return item.action
            case .combo(let combo): return resolve(combo: combo)
            case .keyboard, .library, .momentaryLayer: return nil
            }
        case .combo(let combo): return resolve(combo: combo)
        default: return action
        }
    }

    private func resolve(combo: ActionCombo) -> HostAction? {
        var items: [HostAction] = []
        for item in combo.items {
            guard case .library(let id) = item else { items.append(item); continue }
            guard let member = actionLibrary.first(where: { $0.id == id })?.action else { return nil }
            switch member {
            case .application, .macro, .script, .shortcut: items.append(member)
            case .keyboard, .library, .momentaryLayer, .combo, .dictation: return nil
            }
        }
        return .combo(ActionCombo(mode: combo.mode, items: items))
    }

    private var allActions: [HostAction] {
        actionLibrary.map(\.action) + allControls.flatMap { control in
            [control.pressAction, control.doublePressAction, control.longPressAction,
             control.pressHooks?.pre, control.pressHooks?.post, control.doublePressHooks?.pre,
             control.doublePressHooks?.post, control.longPressHooks?.pre, control.longPressHooks?.post].compactMap { $0 }
        }
    }
    /// Dictation settings of the assigned actions first, then of the unassigned library entries.
    public var dictationPresets: [DictationPreset] {
        let assigned = allControls.flatMap { [$0.pressAction, $0.doublePressAction, $0.longPressAction] }.compactMap { resolve($0) }
        return (assigned + actionLibrary.map(\.action)).compactMap { action in
            if case .dictation(let preset) = action { return preset }
            return nil
        }
    }
    /// Scripts and shortcuts for the user to review one by one before import.
    public var executableActions: [HostAction] { allActions.filter(\.isExecutable) }

    /// Rewrites approval state in one place; imported files start unapproved whatever they claim.
    public func settingApproval(_ approved: Bool) -> HostKeymap {
        func hooks(_ value: GestureHooks?) -> GestureHooks? {
            value.map { GestureHooks(pre: $0.pre?.settingApproval(approved), post: $0.post?.settingApproval(approved),
                                     preTapCount: $0.preTapCount, postTapCount: $0.postTapCount) }
        }
        func control(_ value: ControlActionMap) -> ControlActionMap {
            var result = value
            result.pressAction = value.pressAction?.settingApproval(approved)
            result.doublePressAction = value.doublePressAction?.settingApproval(approved)
            result.longPressAction = value.longPressAction?.settingApproval(approved)
            result.pressHooks = hooks(value.pressHooks)
            result.doublePressHooks = hooks(value.doublePressHooks)
            result.longPressHooks = hooks(value.longPressHooks)
            return result
        }
        var map = self
        map.controls = controls.map(control)
        map.layers = layers.map { HostLayer(id: $0.id, controls: $0.controls.map(control)) }
        map.actionLibrary = actionLibrary.map { item in
            var copy = item
            copy.action = item.action.settingApproval(approved)
            return copy
        }
        return map
    }

    /// Looks up exactly this layer for editing; returns nil when missing so an inherited action is not written as an override.
    public func control(index: Int, layer: Int) -> ControlActionMap? {
        if layer == 0 { return controls.first { $0.index == index } }
        return layers.first { $0.id == layer }?.controls.first { $0.index == index }
    }

    /// Stacks layers from the base upward; an action is inherited together with that gesture's repeat setting.
    public func resolvedControl(index: Int, activeLayers: [Int]) -> ControlActionMap? {
        guard var result = control(index: index, layer: 0) else { return nil }
        for layer in Set(activeLayers).filter({ (1...3).contains($0) }).sorted() {
            guard let overlay = control(index: index, layer: layer) else { continue }
            if !overlay.inheritedGestures.contains(.press) {
                result.press = overlay.press
                result.pressAction = overlay.pressAction
                result.pressBehavior = overlay.pressBehavior
                result.pressTapCount = overlay.pressTapCount
                result.pressHooks = overlay.pressHooks
            }
            if !overlay.inheritedGestures.contains(.doublePress) {
                result.doublePress = overlay.doublePress
                result.doublePressAction = overlay.doublePressAction
                result.doublePressBehavior = overlay.doublePressBehavior
                result.doublePressTapCount = overlay.doublePressTapCount
                result.doublePressHooks = overlay.doublePressHooks
            }
            if !overlay.inheritedGestures.contains(.longPress) {
                result.longPress = overlay.longPress
                result.longPressAction = overlay.longPressAction
                result.longPressBehavior = overlay.longPressBehavior
                result.longPressTapCount = overlay.longPressTapCount
                result.longPressHooks = overlay.longPressHooks
            }
        }
        result.inheritedGestures = []
        return result
    }

    /// The import entry point limits the raw data size before Codable checks fields and actions.
    public static func decode(data: Data) throws -> HostKeymap {
        guard data.count <= maximumJSONBytes else { throw HostKeymapError.tooLarge }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case version, controls, doublePressWindow, longPressThreshold, actionLibrary, layers
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(controls, forKey: .controls)
        if !layers.isEmpty { try values.encode(layers, forKey: .layers) }
        if !actionLibrary.isEmpty { try values.encode(actionLibrary, forKey: .actionLibrary) }
        try values.encode(doublePressWindow, forKey: .doublePressWindow)
        try values.encode(longPressThreshold, forKey: .longPressThreshold)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        // Actions from a newer version may not decode; report the version mismatch first rather than a corrupt configuration.
        guard (1...6).contains(version) else { throw HostKeymapError.unsupportedVersion }
        controls = try values.decode([ControlActionMap].self, forKey: .controls)
        actionLibrary = try values.decodeIfPresent([NamedHostAction].self, forKey: .actionLibrary) ?? []
        layers = try values.decodeIfPresent([HostLayer].self, forKey: .layers) ?? []
        doublePressWindow = try values.decode(TimeInterval.self, forKey: .doublePressWindow)
        longPressThreshold = try values.decode(TimeInterval.self, forKey: .longPressThreshold)
        try validate()
        normalizeVersion()
    }
}

private extension ControlActionMap {
    /// A layer switch on a double press, or beside one.
    var switchesLayerOnce: Bool {
        if case .momentaryLayer? = doublePressAction { return true }
        if case .momentaryLayer = effectivePress { return effectiveDoublePress != nil }
        return false
    }
}
