import AppKit
import Foundation

/// Where a dictation pasted its text, so that a later correction can replace it.
public struct DictationPaste: Codable, Equatable, Sendable {
    public var processID: Int32
    public var bundleIdentifier: String?
    public var applicationName: String?
    /// The accessibility role of the element that had the keyboard focus, such as AXTextArea.
    public var elementRole: String?
    /// The text exactly as it was pasted.
    public var text: String

    public init(processID: Int32, bundleIdentifier: String? = nil, applicationName: String? = nil,
                elementRole: String? = nil, text: String) {
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.elementRole = elementRole
        self.text = text
    }

    /// Names the application by its process; nothing more is known once it has quit.
    public static func into(_ process: pid_t, text: String) -> DictationPaste {
        let application = NSRunningApplication(processIdentifier: process)
        return DictationPaste(processID: process, bundleIdentifier: application?.bundleIdentifier,
                              applicationName: application?.localizedName, text: text)
    }
}

/// What saving a corrected dictation does to the text that was pasted earlier.
public enum DictationReplacement: Equatable, Sendable {
    /// Select the pasted text through Accessibility, then paste over it. Both values count UTF-16 units.
    case selectRange(location: Int, length: Int)
    /// Select the pasted text with Shift+Left, once per character, then paste over it.
    case selectWithKeys(Int)
    /// Leave the document alone and put the corrected text on the clipboard.
    case copy

    /// Above this many characters, selecting with keys takes too long to be worth it.
    public static let maximumKeySelection = 1_000

    /// What can be seen of the place the user returned to.
    public struct Focus: Equatable, Sendable {
        public var process: Int32?
        /// Tells a new application apart from one that quit and left its process number behind.
        public var bundleIdentifier: String?
        /// nil when the focused element cannot be compared with the one the text was pasted into.
        public var sameElement: Bool?
        /// The focused element's text; nil when Accessibility cannot read it.
        public var value: String?
        /// The selection in UTF-16 units; empty at the caret. nil when Accessibility cannot read it.
        public var selection: Range<Int>?
        /// The selection can be set through Accessibility.
        public var canSelect: Bool

        public init(process: Int32?, bundleIdentifier: String? = nil, sameElement: Bool? = nil, value: String? = nil,
                    selection: Range<Int>? = nil, canSelect: Bool = false) {
            self.process = process
            self.bundleIdentifier = bundleIdentifier
            self.sameElement = sameElement
            self.value = value
            self.selection = selection
            self.canSelect = canSelect
        }
    }

    /// Replaces only in the application and element pasted into. When Accessibility can read the text, the pasted text
    /// must still end at the caret with nothing selected; when it cannot, the text is selected back with keys.
    public static func decide(_ paste: DictationPaste?, _ focus: Focus) -> DictationReplacement {
        guard let paste, !paste.text.isEmpty, focus.process == paste.processID, focus.sameElement != false,
              paste.bundleIdentifier == nil || focus.bundleIdentifier == nil || paste.bundleIdentifier == focus.bundleIdentifier else { return .copy }
        if let value = focus.value, let selection = focus.selection {
            let length = paste.text.utf16.count
            guard selection.isEmpty, text(before: selection.lowerBound, length: length, in: value) == paste.text else { return .copy }
            if focus.canSelect { return .selectRange(location: selection.lowerBound - length, length: length) }
        }
        return paste.text.count <= maximumKeySelection ? .selectWithKeys(paste.text.count) : .copy
    }

    /// The `length` UTF-16 units that end at `location`, or nil when they do not fit or split a character.
    public static func text(before location: Int, length: Int, in value: String) -> String? {
        let units = value.utf16
        guard length >= 0, location >= length, location <= units.count else { return nil }
        let start = units.index(units.startIndex, offsetBy: location - length)
        return String(units[start..<units.index(start, offsetBy: length)])
    }
}

/// The correction popup's answer to the action that opened it. The app answers on the main thread; the device thread polls.
public final class DictationEditRequest: @unchecked Sendable {
    public enum Answer: Equatable, Sendable {
        /// Nothing to type: the text was unchanged, the edit was cancelled, or the text went to the clipboard.
        case done
        /// Press Shift+Left this many times (none when the text is already selected), then paste the text.
        case replace(String, selectingBack: Int)
    }
    enum State: Equatable { case waiting, answered(Answer), cancelled }
    private let lock = NSLock()
    private var value = State.waiting
    private var cancellation: (@Sendable () -> Void)?

    public init() {}

    var state: State { lock.lock(); defer { lock.unlock() }; return value }
    public var isCancelled: Bool { state == .cancelled }

    /// False when the action already ended, so nothing will be typed.
    @discardableResult
    public func answer(_ answer: Answer) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard value == .waiting else { return false }
        value = .answered(answer)
        cancellation = nil
        return true
    }

    /// Runs once if the action ends before an answer, for example when the configuration changes.
    public func whenCancelled(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        let cancelled = value == .cancelled
        if value == .waiting { cancellation = body }
        lock.unlock()
        if cancelled { body() }
    }

    func cancel() {
        lock.lock()
        guard value == .waiting else { lock.unlock(); return }
        value = .cancelled
        let body = cancellation
        cancellation = nil
        lock.unlock()
        body?()
    }
}

/// Opens the correction of the last dictation and waits for it; a replacement selects the old text back and pastes over it.
final class DictationEditTask: ActionTask {
    private static let selectBack = [KeyEntry(code: 0xE1), KeyEntry(code: 0x50)]
    /// Shift+Left presses per step, so that a long selection does not hold up the device thread.
    static let pressesPerStep = 8
    /// The popup stays open at most this long.
    static let limit: TimeInterval = 600
    private let owner: Int
    private let environment: ActionEnvironment
    private var request: DictationEditRequest?
    private var deadline: TimeInterval = 0
    private var remaining: Int?
    private var pasting: PasteTask?

    init(owner: Int, environment: ActionEnvironment) {
        self.owner = owner
        self.environment = environment
    }

    func pump(_ context: ActionContext) -> ActionTaskState {
        if let pasting { return pasting.pump(context) }
        guard let request else {
            guard let open = environment.editLastDictation else { return .failed(HostActionError.dictationUnavailable) }
            let request = DictationEditRequest()
            self.request = request
            deadline = context.now + Self.limit
            open(request)
            return .running
        }
        switch request.state {
        case .cancelled, .answered(.done): return .succeeded
        case .waiting:
            guard context.now < deadline else { request.cancel(); return .failed(HostActionError.actionTimedOut) }
            return .running
        case .answered(.replace(let text, let back)):
            let left = remaining ?? back
            let presses = min(left, Self.pressesPerStep)
            do {
                for _ in 0..<presses {
                    try context.press(owner, Self.selectBack)
                    try context.release(owner)
                }
            } catch { return .failed(error) }
            remaining = left - presses
            // The paste starts on the next step, after the application has the whole selection.
            guard remaining == 0, presses == 0 else { return .running }
            let task = PasteTask(text: text, restoresClipboard: true, owner: owner, environment: environment)
            pasting = task
            return task.pump(context)
        }
    }

    func cancel(_ context: ActionContext) {
        request?.cancel()
        pasting?.cancel(context)
        try? context.release(owner)
    }
}
