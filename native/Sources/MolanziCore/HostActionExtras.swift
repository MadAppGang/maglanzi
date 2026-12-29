import Foundation

/// A user-written command; an imported script stays unapproved until the user confirms it, and is refused at run time.
public struct ScriptAction: Codable, Equatable, Sendable {
    public enum Language: String, Codable, CaseIterable, Identifiable, Sendable {
        case shell, appleScript
        public var id: Self { self }
    }
    public static let maximumSourceLength = 8_000
    public var language: Language
    public var source: String
    public var timeout: TimeInterval
    public var approved: Bool

    public init(language: Language = .shell, source: String, timeout: TimeInterval = 30, approved: Bool = true) {
        self.language = language
        self.source = source
        self.timeout = timeout
        self.approved = approved
    }

    public func validate() throws {
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              source.count <= Self.maximumSourceLength, !source.contains("\0") else { throw HostActionError.invalidScript }
        guard timeout.isFinite, (1...300).contains(timeout) else { throw HostActionError.invalidTimeout }
    }
}

/// An Apple shortcut; prefers the system identifier so it is still found after a rename.
public struct ShortcutTarget: Codable, Equatable, Sendable {
    public var identifier: String
    public var name: String
    public var approved: Bool

    public init(identifier: String = "", name: String, approved: Bool = true) {
        self.identifier = identifier
        self.name = name
        self.approved = approved
    }

    public var reference: String { identifier.isEmpty ? name : identifier }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 200,
              identifier.isEmpty || UUID(uuidString: identifier) != nil,
              // The name is passed as a command argument and must not be read as an option.
              !identifier.isEmpty || !name.hasPrefix("-"),
              !name.contains("\0") else { throw HostActionError.invalidShortcut }
    }
}

/// A group of actions; only one level is allowed, to avoid recursion.
public struct ActionCombo: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        case sequence, parallel
        public var id: Self { self }
    }
    public var mode: Mode
    public var items: [HostAction]

    public init(mode: Mode = .sequence, items: [HostAction]) {
        self.mode = mode
        self.items = items
    }

    public func validate() throws {
        guard (1...16).contains(items.count) else { throw HostActionError.invalidComboCount }
        for item in items {
            switch item {
            case .combo, .dictation, .editLastDictation, .momentaryLayer: throw HostActionError.invalidComboItem
            case .library: break
            case .keyboard, .application, .macro, .script, .shortcut: try item.validate()
            }
        }
    }
}

/// Extra actions before a gesture starts and after it ends; the main action runs only after the before action succeeds.
public struct GestureHooks: Codable, Equatable, Sendable {
    public var pre: HostAction?
    public var post: HostAction?
    /// Repeat count for key actions; nil means a single short press.
    public var preTapCount: Int?
    public var postTapCount: Int?

    public init(pre: HostAction? = nil, post: HostAction? = nil, preTapCount: Int? = nil, postTapCount: Int? = nil) {
        self.pre = pre
        self.post = post
        self.preTapCount = preTapCount
        self.postTapCount = postTapCount
    }

    public var isEmpty: Bool { pre == nil && post == nil }
}

public enum VoiceProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case local, openAI, groq, google, deepgram, elevenLabs, mistral, anthropic, openRouter, custom
    public var id: Self { self }
    public var supportsSpeech: Bool { ![.anthropic, .openRouter, .custom].contains(self) }
    /// Runs on this Mac without an account.
    public var usesKey: Bool { self != .local }
    public var supportsText: Bool { ![.deepgram, .elevenLabs].contains(self) }
    /// Offers chat models that read images; on-device and custom servers are not known to.
    public var supportsImages: Bool { [.openAI, .groq, .google, .mistral, .anthropic, .openRouter].contains(self) }
}

/// What a preset's text model learns about the window the user dictates into.
public enum ScreenContext: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Nothing is captured.
    case off
    /// The window's text, recognized on this Mac.
    case text
    /// The window's text, and a short description of the window by an image model.
    case textAndImage
    public var id: Self { self }
}

/// A model, with its provider, that describes a screenshot.
public struct VisionModel: Codable, Equatable, Sendable {
    public var provider: VoiceProvider
    public var model: String

    public init(provider: VoiceProvider, model: String) {
        self.provider = provider
        self.model = model
    }
}

/// What has to change before a dictation preset can be saved.
public enum DictationProblem: Equatable, Sendable {
    case speechProvider, speechModel, textProvider, textModel, instructionsTooLong(Int), address
    case tooManyTerms(Int), termTooLong(String), noOutput, unsupportedCharacter, visionModel

    public var message: String {
        switch self {
        case .speechProvider: return "Choose a speech provider."
        case .speechModel: return "Choose a speech model."
        case .textProvider: return "Choose a text cleanup provider."
        case .textModel: return "Choose a text cleanup model, or set the text cleanup provider to no cleanup."
        case .instructionsTooLong(let count):
            return "Cleanup instructions are too long: \(count) of \(DictationPreset.maximumInstructions) characters."
        case .address: return "Enter the custom server address. It must start with https://, or http:// for this Mac only."
        case .tooManyTerms(let count): return "The dictionary has \(count) terms. The maximum is \(DictationPreset.maximumTerms)."
        case .termTooLong(let term): return "A dictionary term is longer than \(DictationPreset.maximumTermLength) characters: \(term.prefix(40))…"
        case .noOutput: return "Turn on paste, copy, or both."
        case .unsupportedCharacter: return "A dictation field contains an unsupported control character."
        case .visionModel: return "Choose an image model for screen context, or set screen context to text only."
        }
    }
}

/// A mistake the user corrected.
public struct DictationCorrection: Codable, Equatable, Sendable {
    public var wrong: String
    public var right: String
    public init(wrong: String, right: String) {
        self.wrong = wrong
        self.right = right
    }
}

/// The languages a preset can be limited to: those the speech providers recognize well.
public enum SpokenLanguages {
    public static let codes = ["en", "uk", "ru", "pl", "de", "fr", "es", "it", "pt", "nl", "cs", "sk", "ro", "bg", "hr", "sr",
                               "sl", "hu", "el", "tr", "sv", "da", "no", "fi", "et", "lv", "lt", "be", "ka", "hy", "he", "ar",
                               "fa", "hi", "ur", "bn", "ta", "th", "vi", "id", "ms", "tl", "zh", "ja", "ko", "ca"]

    /// The languages the user speaks, for every dictation, re-transcription and meeting.
    public static let key = "spokenLanguages"

    public static func saved(_ defaults: UserDefaults = .standard) -> [String] {
        (defaults.stringArray(forKey: key) ?? []).filter(codes.contains)
    }

    public static func save(_ languages: [String], _ defaults: UserDefaults = .standard) {
        defaults.set(languages, forKey: key)
    }

    public static func apply(_ preset: DictationPreset, _ defaults: UserDefaults = .standard) -> DictationPreset {
        var preset = preset
        preset.languages = saved(defaults)
        return preset
    }

    public static func name(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    /// "English", "English or Ukrainian", "English, Polish or Ukrainian".
    public static func list(_ codes: [String]) -> String {
        let names = codes.map(name)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " or " + names.last!
    }
}

/// An audio input device remembered by its Core Audio UID, which stays the same across reconnects.
/// The name is the one last seen, shown while the device is unplugged.
public struct SavedMicrophone: Codable, Equatable, Hashable, Sendable {
    public var uid: String
    public var name: String

    public init(uid: String, name: String) {
        self.uid = uid
        self.name = name
    }
}

/// All dictation settings. API keys live in the Keychain and never in the profile.
public struct DictationPreset: Codable, Equatable, Sendable {
    public static let maximumInstructions = 32_000
    public static let maximumTerms = 100
    public static let maximumTermLength = 100

    /// How hard a text model thinks; nil leaves the provider's default.
    public enum Effort: String, Codable, CaseIterable, Identifiable, Sendable {
        case none, minimal, low, medium, high, xhigh, max
        public var id: Self { self }
    }
    public var speechProvider: VoiceProvider
    public var speechModel: String
    public var textProvider: VoiceProvider?
    public var textModel: String
    public var instructions: String
    /// Used only by the custom text provider; its keys are stored per host.
    public var baseURL: String
    public var pastes: Bool
    public var copies: Bool
    public var effort: Effort?
    public var dictionary: [String]
    /// Provider formatting: Google smart mode, Deepgram smart format, ElevenLabs without event tags.
    public var smartFormatting: Bool
    /// Live models only: the text model works while the user still speaks.
    public var correctsEarly: Bool
    /// ISO 639-1 code of the language the text model translates the result into; nil keeps the spoken language.
    public var translateTo: String?
    /// The microphone to record from; nil follows the system default input.
    public var microphone: SavedMicrophone?
    /// Used only with text cleanup.
    public var screenContext: ScreenContext
    /// Describes the screenshot; used only with `ScreenContext.textAndImage`.
    public var visionModel: VisionModel?
    /// ISO 639-1 codes of the languages spoken, from Settings; empty lets the provider detect any language.
    /// Set when a dictation starts; not part of the saved preset.
    public var languages: [String] = []
    /// Set when a dictation starts; not part of the saved preset.
    public var corrections: [DictationCorrection] = []
    /// Text recognized in the window the user dictates into. Set during a dictation; not part of the saved preset.
    public var screenText = ""
    /// An image model's description of that window. Set during a dictation; not part of the saved preset.
    public var screenDescription = ""

    public init(speechProvider: VoiceProvider = .openAI, speechModel: String = "gpt-transcribe",
                textProvider: VoiceProvider? = nil, textModel: String = "", instructions: String = "",
                baseURL: String = "", pastes: Bool = true, copies: Bool = true, effort: Effort? = nil,
                dictionary: [String] = [], smartFormatting: Bool = true, correctsEarly: Bool = true, languages: [String] = [],
                translateTo: String? = nil, microphone: SavedMicrophone? = nil, screenContext: ScreenContext = .off,
                visionModel: VisionModel? = nil) {
        self.speechProvider = speechProvider
        self.speechModel = speechModel
        self.textProvider = textProvider
        self.textModel = textModel
        self.instructions = instructions
        self.baseURL = baseURL
        self.pastes = pastes
        self.copies = copies
        self.effort = effort
        self.dictionary = dictionary
        self.smartFormatting = smartFormatting
        self.correctsEarly = correctsEarly
        self.languages = languages
        self.translateTo = translateTo
        self.microphone = microphone
        self.screenContext = screenContext
        self.visionModel = visionModel
    }

    private enum CodingKeys: String, CodingKey {
        case speechProvider, speechModel, textProvider, textModel, instructions, baseURL
        case pastes, copies, effort, dictionary, smartFormatting, correctsEarly, translateTo, microphone, output
        case screenContext, visionModel
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        speechProvider = try values.decode(VoiceProvider.self, forKey: .speechProvider)
        speechModel = try values.decode(String.self, forKey: .speechModel)
        textProvider = try values.decodeIfPresent(VoiceProvider.self, forKey: .textProvider)
        textModel = try values.decode(String.self, forKey: .textModel)
        instructions = try values.decode(String.self, forKey: .instructions)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        // Presets with a single output value always left the text in the clipboard.
        let output = try values.decodeIfPresent(String.self, forKey: .output)
        pastes = try values.decodeIfPresent(Bool.self, forKey: .pastes) ?? (output != "clipboard")
        copies = try values.decodeIfPresent(Bool.self, forKey: .copies) ?? true
        effort = try values.decodeIfPresent(Effort.self, forKey: .effort)
        dictionary = try values.decodeIfPresent([String].self, forKey: .dictionary) ?? []
        smartFormatting = try values.decodeIfPresent(Bool.self, forKey: .smartFormatting) ?? true
        correctsEarly = try values.decodeIfPresent(Bool.self, forKey: .correctsEarly) ?? true
        translateTo = try values.decodeIfPresent(String.self, forKey: .translateTo)
        microphone = try values.decodeIfPresent(SavedMicrophone.self, forKey: .microphone)
        screenContext = try values.decodeIfPresent(ScreenContext.self, forKey: .screenContext) ?? .off
        visionModel = try values.decodeIfPresent(VisionModel.self, forKey: .visionModel)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(speechProvider, forKey: .speechProvider)
        try values.encode(speechModel, forKey: .speechModel)
        try values.encodeIfPresent(textProvider, forKey: .textProvider)
        try values.encode(textModel, forKey: .textModel)
        try values.encode(instructions, forKey: .instructions)
        try values.encode(baseURL, forKey: .baseURL)
        try values.encode(pastes, forKey: .pastes)
        try values.encode(copies, forKey: .copies)
        try values.encodeIfPresent(effort, forKey: .effort)
        try values.encode(dictionary, forKey: .dictionary)
        try values.encode(smartFormatting, forKey: .smartFormatting)
        try values.encode(correctsEarly, forKey: .correctsEarly)
        try values.encodeIfPresent(translateTo, forKey: .translateTo)
        try values.encodeIfPresent(microphone, forKey: .microphone)
        if screenContext != .off { try values.encode(screenContext, forKey: .screenContext) }
        try values.encodeIfPresent(visionModel, forKey: .visionModel)
    }

    /// The window is read only when there is a text model to use what it shows.
    public var usesScreenContext: Bool { textProvider != nil && screenContext != .off }
    /// An image model describes the window as well.
    public var describesScreen: Bool { usesScreenContext && screenContext == .textAndImage }

    /// One term per line or comma-separated; blanks and repeats are dropped.
    public static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: CharacterSet(charactersIn: ",\n\r"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Every problem, in the order the fields appear in the editor.
    public var problems: [DictationProblem] {
        func valid(_ model: String) -> Bool {
            !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.count <= 200
        }
        var result: [DictationProblem] = []
        if !speechProvider.supportsSpeech { result.append(.speechProvider) }
        if !valid(speechModel) { result.append(.speechModel) }
        if dictionary.count > Self.maximumTerms { result.append(.tooManyTerms(dictionary.count)) }
        if let long = dictionary.first(where: { $0.count > Self.maximumTermLength }) { result.append(.termTooLong(long)) }
        if let textProvider {
            if !textProvider.supportsText { result.append(.textProvider) }
            if textProvider == .custom, !Self.validAddress(baseURL) { result.append(.address) }
            if !valid(textModel) { result.append(.textModel) }
        }
        if describesScreen, visionModel.map({ !$0.provider.supportsImages || !valid($0.model) }) ?? true { result.append(.visionModel) }
        if instructions.count > Self.maximumInstructions { result.append(.instructionsTooLong(instructions.count)) }
        if !pastes && !copies { result.append(.noOutput) }
        if ([speechModel, textModel, instructions, baseURL] + dictionary + [microphone?.uid, microphone?.name, visionModel?.model].compactMap { $0 }).contains(where: { $0.utf8.contains(0) }) {
            result.append(.unsupportedCharacter)
        }
        return result
    }

    public static func validAddress(_ address: String) -> Bool {
        guard address.count <= 2_000, let url = URL(string: address), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host))
    }

    public func validate() throws {
        if let problem = problems.first { throw HostActionError.invalidDictation(problem) }
    }
}

extension HostAction {
    /// Contains actions that run user code on this Mac.
    public var isExecutable: Bool {
        switch self {
        case .script, .shortcut: return true
        case .combo(let combo): return combo.items.contains(where: \.isExecutable)
        default: return false
        }
    }

    public func settingApproval(_ approved: Bool) -> HostAction {
        switch self {
        case .script(var script): script.approved = approved; return .script(script)
        case .shortcut(var target): target.approved = approved; return .shortcut(target)
        case .combo(var combo):
            combo.items = combo.items.map { $0.settingApproval(approved) }
            return .combo(combo)
        default: return self
        }
    }

    var isDictation: Bool {
        if case .dictation = self { return true }
        return false
    }

    /// Types into whichever application is in front.
    var typesKeys: Bool {
        switch self {
        case .keyboard, .editLastDictation: return true
        case .macro(let steps): return steps.contains { if case .keyboard = $0 { return true } else { return false } }
        case .combo(let combo): return combo.items.contains(where: \.typesKeys)
        case .application, .library, .momentaryLayer, .script, .shortcut, .dictation: return false
        }
    }

    var needsSession: Bool {
        switch self {
        case .script, .shortcut, .combo, .dictation, .editLastDictation: return true
        case .keyboard, .application, .macro, .library, .momentaryLayer: return false
        }
    }
}
