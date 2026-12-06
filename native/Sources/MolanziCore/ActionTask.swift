import AppKit
import Foundation

struct CommandRequest: Equatable {
    var executable: String
    var arguments: [String]
}

/// Child process state is written by a system thread; the device thread only queries it.
final class CommandHandle: @unchecked Sendable {
    enum State: Equatable { case running, finished(Int32), failed }
    private let lock = NSLock()
    private var value = State.running
    private var terminator: (() -> Void)?
    var state: State { lock.lock(); defer { lock.unlock() }; return value }
    func complete(_ state: State) {
        lock.lock(); defer { lock.unlock() }
        if value == .running { value = state }
        terminator = nil
    }
    func onTerminate(_ body: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        if value == .running { terminator = body }
    }
    func terminate() {
        lock.lock()
        let body = terminator
        terminator = nil
        lock.unlock()
        body?()
    }
}

struct CommandLauncher {
    var launch: (CommandRequest) -> CommandHandle

    static let native = CommandLauncher { request in
        let handle = CommandHandle()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: request.executable)
        process.arguments = request.arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { handle.complete(.finished($0.terminationStatus)) }
        do { try process.run() } catch { handle.complete(.failed); return handle }
        handle.onTerminate {
            guard process.isRunning else { return }
            process.terminate()
            // A command that ignores SIGTERM cannot hold on forever; kill it after one second.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        return handle
    }
}

public enum DictationState: Equatable, Sendable { case recording, processing, finished(String), failed(String) }

/// Recording and network work happen on other threads; the device thread only sends commands and checks state.
public protocol DictationJob: AnyObject, Sendable {
    var state: DictationState { get }
    /// The text was delivered, but one step failed.
    var warning: String? { get }
    func finish()
    func cancel()
    /// Called once the text reached the clipboard or the application.
    func delivered(_ note: String)
    /// Called when the paste keys were sent, with where the text went.
    func pasted(_ paste: DictationPaste)
}

public extension DictationJob {
    var warning: String? { nil }
    func delivered(_ note: String) {}
    func pasted(_ paste: DictationPaste) {}
}

public struct ActionEnvironment {
    public var startDictation: ((DictationPreset) -> DictationJob)?
    /// Opens the correction of the last dictation; called on the device thread, answered through the request.
    public var editLastDictation: ((DictationEditRequest) -> Void)?
    public var copyText: (String) -> Void
    /// Remembers the clipboard; the returned closure puts it back unless something newer was copied.
    public var stashClipboard: () -> (() -> Void)
    public var frontmostProcess: () -> pid_t?
    var commands: CommandLauncher

    public init(startDictation: ((DictationPreset) -> DictationJob)? = nil,
                editLastDictation: ((DictationEditRequest) -> Void)? = nil) {
        self.startDictation = startDictation
        self.editLastDictation = editLastDictation
        copyText = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        stashClipboard = {
            let items = (NSPasteboard.general.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
            return { [before = NSPasteboard.general.changeCount] in
                // Clearing and writing the dictated text is the only change since the stash.
                guard NSPasteboard.general.changeCount == before + 1 else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects(items.map { values in
                    let item = NSPasteboardItem()
                    for (type, data) in values { item.setData(data, forType: type) }
                    return item
                })
            }
        }
        frontmostProcess = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        commands = .native
    }
}

struct ActionContext {
    var now: TimeInterval
    var press: (Int, [KeyEntry]) throws -> Void
    var release: (Int) throws -> Void
}

enum ActionTaskState { case running, succeeded, failed(Error) }

/// The device thread advances tasks in steps; no task may block.
protocol ActionTask: AnyObject {
    func pump(_ context: ActionContext) -> ActionTaskState
    func cancel(_ context: ActionContext)
    /// The physical key was released; only tasks that follow the hold need to respond.
    func inputReleased(_ context: ActionContext)
}

extension ActionTask { func inputReleased(_ context: ActionContext) {} }

final class ActionTaskFactory {
    let launcher: ApplicationLauncher
    let environment: ActionEnvironment
    private var nextOwner = -100
    init(launcher: ApplicationLauncher, environment: ActionEnvironment) {
        self.launcher = launcher
        self.environment = environment
    }
    /// Each task owns its keys, separate from the physical control and from other tasks.
    func owner() -> Int { nextOwner -= 1; return nextOwner }

    func make(_ action: HostAction) -> ActionTask {
        switch action {
        case .keyboard(let entries): return TapTask(owner: owner(), entries: entries)
        case .application(let target): return ApplicationTask(target: target, launcher: launcher)
        case .macro(let steps): return MacroTask(steps: steps, factory: self)
        case .script(let script):
            guard script.approved else { return FailedTask(HostActionError.notApproved) }
            let request = script.language == .shell
                ? CommandRequest(executable: "/bin/zsh", arguments: ["-lc", script.source])
                : CommandRequest(executable: "/usr/bin/osascript", arguments: ["-e", script.source])
            return CommandTask(request: request, timeout: script.timeout, launcher: environment.commands)
        case .shortcut(let target):
            guard target.approved else { return FailedTask(HostActionError.notApproved) }
            return CommandTask(request: CommandRequest(executable: "/usr/bin/shortcuts", arguments: ["run", target.reference]),
                               timeout: 300, launcher: environment.commands)
        case .combo(let combo):
            let tasks = combo.items.map(make)
            return combo.mode == .parallel ? ParallelTask(tasks) : SequenceTask(tasks)
        case .dictation(let preset): return DictationTask(preset: preset, owner: owner(), environment: environment)
        case .editLastDictation: return DictationEditTask(owner: owner(), environment: environment)
        case .library: return FailedTask(HostActionError.missingLibraryAction)
        case .momentaryLayer: return FailedTask(HostKeymapError.invalidLayerAction)
        }
    }
}

final class FailedTask: ActionTask {
    private let error: Error
    init(_ error: Error) { self.error = error }
    func pump(_ context: ActionContext) -> ActionTaskState { .failed(error) }
    func cancel(_ context: ActionContext) {}
}

final class TapTask: ActionTask {
    private let owner: Int
    private let entries: [KeyEntry]
    private var deadline: TimeInterval?
    init(owner: Int, entries: [KeyEntry]) { self.owner = owner; self.entries = entries }
    func pump(_ context: ActionContext) -> ActionTaskState {
        do {
            guard let deadline else {
                try context.press(owner, entries)
                self.deadline = context.now + 0.04
                return .running
            }
            guard context.now >= deadline else { return .running }
            try context.release(owner)
            return .succeeded
        } catch { return .failed(error) }
    }
    func cancel(_ context: ActionContext) { try? context.release(owner) }
}

final class HoldTask: ActionTask {
    private let owner: Int
    private let entries: [KeyEntry]
    private var pressed = false
    private var released = false
    init(owner: Int, entries: [KeyEntry]) { self.owner = owner; self.entries = entries }
    func pump(_ context: ActionContext) -> ActionTaskState {
        do {
            if !pressed { pressed = true; try context.press(owner, entries) }
            guard released else { return .running }
            try context.release(owner)
            return .succeeded
        } catch { return .failed(error) }
    }
    func inputReleased(_ context: ActionContext) { released = true }
    func cancel(_ context: ActionContext) { try? context.release(owner) }
}

final class ApplicationTask: ActionTask {
    private let target: ApplicationTarget
    private let launcher: ApplicationLauncher
    private var activation: ApplicationActivation?
    private var deadline: TimeInterval = 0
    init(target: ApplicationTarget, launcher: ApplicationLauncher) { self.target = target; self.launcher = launcher }
    func pump(_ context: ActionContext) -> ActionTaskState {
        guard let activation else {
            activation = launcher.launch(target)
            deadline = context.now + 5
            return .running
        }
        switch activation.state {
        case .failed, .cancelled: return .failed(HostActionError.activationFailed)
        case .launched where launcher.isFrontmost(target): return .succeeded
        case .launched, .pending:
            guard context.now < deadline else { activation.cancel(); return .failed(HostActionError.activationFailed) }
            return .running
        }
    }
    func cancel(_ context: ActionContext) { activation?.cancel() }
}

final class MacroTask: ActionTask {
    private var steps: [MacroStep]
    private let factory: ActionTaskFactory
    private var current: ActionTask?
    private var deadline: TimeInterval?
    private var pendingForeground: ApplicationTarget?
    private var expectedForeground: ApplicationTarget?
    init(steps: [MacroStep], factory: ActionTaskFactory) { self.steps = steps; self.factory = factory }
    func pump(_ context: ActionContext) -> ActionTaskState {
        // Keep checking while waiting; after a focus change the remaining keys must not go to another window.
        if let expectedForeground, !factory.launcher.isFrontmost(expectedForeground) {
            cancel(context)
            return .failed(HostActionError.foregroundChanged)
        }
        if let deadline {
            guard context.now >= deadline else { return .running }
            self.deadline = nil
        }
        if let current {
            switch current.pump(context) {
            case .running: return .running
            case .failed(let error): return .failed(error)
            case .succeeded:
                self.current = nil
                if let pendingForeground { expectedForeground = pendingForeground; self.pendingForeground = nil }
            }
        }
        guard !steps.isEmpty else { return .succeeded }
        switch steps.removeFirst() {
        case .delay(let duration):
            deadline = context.now + duration
            return .running
        case .application(let target):
            expectedForeground = nil
            pendingForeground = target
            current = factory.make(.application(target))
        case .keyboard(let entries): current = factory.make(.keyboard(entries))
        }
        if case .failed(let error)? = current?.pump(context) { return .failed(error) }
        return .running
    }
    func cancel(_ context: ActionContext) { current?.cancel(context); current = nil; steps = [] }
}

final class CommandTask: ActionTask {
    private let request: CommandRequest
    private let timeout: TimeInterval
    private let launcher: CommandLauncher
    private var handle: CommandHandle?
    private var deadline: TimeInterval = 0
    init(request: CommandRequest, timeout: TimeInterval, launcher: CommandLauncher) {
        self.request = request
        self.timeout = timeout
        self.launcher = launcher
    }
    func pump(_ context: ActionContext) -> ActionTaskState {
        guard let handle else {
            handle = launcher.launch(request)
            deadline = context.now + timeout
            return .running
        }
        switch handle.state {
        case .finished(0): return .succeeded
        case .finished(let status): return .failed(HostActionError.commandFailed(status))
        case .failed: return .failed(HostActionError.commandLaunchFailed)
        case .running:
            guard context.now < deadline else { handle.terminate(); return .failed(HostActionError.actionTimedOut) }
            return .running
        }
    }
    func cancel(_ context: ActionContext) { handle?.terminate() }
}

final class SequenceTask: ActionTask {
    private var tasks: [ActionTask]
    init(_ tasks: [ActionTask]) { self.tasks = tasks }
    func pump(_ context: ActionContext) -> ActionTaskState {
        while let first = tasks.first {
            switch first.pump(context) {
            case .running: return .running
            case .failed(let error): return .failed(error)
            case .succeeded: tasks.removeFirst()
            }
        }
        return .succeeded
    }
    func cancel(_ context: ActionContext) { tasks.first?.cancel(context); tasks = [] }
}

final class ParallelTask: ActionTask {
    private var tasks: [ActionTask]
    private var failure: Error?
    init(_ tasks: [ActionTask]) { self.tasks = tasks }
    func pump(_ context: ActionContext) -> ActionTaskState {
        // One failure does not stop the others; report the first error once all have finished.
        tasks = tasks.filter { task in
            switch task.pump(context) {
            case .running: return true
            case .succeeded: return false
            case .failed(let error):
                if failure == nil { failure = error }
                return false
            }
        }
        guard tasks.isEmpty else { return .running }
        if let failure { return .failed(failure) }
        return .succeeded
    }
    func cancel(_ context: ActionContext) { tasks.forEach { $0.cancel(context) }; tasks = [] }
}

/// Presses a fixed number of times, or repeats until the physical release; always finishes the current press.
final class RepeatTask: ActionTask {
    private let make: () -> ActionTask
    private var remaining: Int?
    private var current: ActionTask?
    private var nextStart: TimeInterval = -.infinity
    private var released = false
    init(count: Int?, make: @escaping () -> ActionTask) { remaining = count; self.make = make }
    func pump(_ context: ActionContext) -> ActionTaskState {
        if current == nil {
            if remaining == nil && released { return .succeeded }
            guard context.now >= nextStart else { return .running }
            current = make()
        }
        guard let current else { return .running }
        switch current.pump(context) {
        case .running: return .running
        case .failed(let error): return .failed(error)
        case .succeeded:
            self.current = nil
            nextStart = context.now + 0.08
            if let left = remaining {
                remaining = left - 1
                return left <= 1 ? .succeeded : .running
            }
            return released ? .succeeded : .running
        }
    }
    func inputReleased(_ context: ActionContext) { released = true }
    func cancel(_ context: ActionContext) { current?.cancel(context) }
}

final class DictationTask: ActionTask {
    private let preset: DictationPreset
    private let owner: Int
    private let environment: ActionEnvironment
    private var job: DictationJob?
    private var process: pid_t?
    private var stopped = false
    private var deadline: TimeInterval = 0
    private var pasting: PasteTask?
    private var pastedText = ""
    private var note = ""
    private var captureEnded = false
    /// The text was pasted, or copied when pasting is off.
    private(set) var reachedTarget = false
    init(preset: DictationPreset, owner: Int, environment: ActionEnvironment) {
        self.preset = preset
        self.owner = owner
        self.environment = environment
    }
    func pump(_ context: ActionContext) -> ActionTaskState {
        if let pasting {
            let state = pasting.pump(context)
            if pasting.pressed && !reachedTarget {
                reachedTarget = true
                if let process { job?.pasted(DictationPaste.into(process, text: pastedText)) }
            }
            guard case .succeeded = state else { return state }
            return delivered()
        }
        guard let job else {
            guard let start = environment.startDictation else { return .failed(HostActionError.dictationUnavailable) }
            process = environment.frontmostProcess()
            job = start(preset)
            deadline = context.now + 300
            return .running
        }
        switch job.state {
        case .failed(let reason):
            captureEnded = true
            return .failed(HostActionError.dictationFailed(reason))
        case .recording:
            if captureEnded {
                guard context.now < deadline else { job.cancel(); return .failed(HostActionError.actionTimedOut) }
            } else if stopped || context.now >= deadline { finish(job, context) }
            return .running
        case .processing:
            captureEnded = true
            guard context.now < deadline else { job.cancel(); return .failed(HostActionError.actionTimedOut) }
            return .running
        case .finished(let raw):
            captureEnded = true
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .failed(HostActionError.dictationEmpty) }
            // Another application came to the front meanwhile: keep the text in the clipboard
            // instead of typing it into the wrong window, even when copying is off.
            let canPaste = preset.pastes && process != nil && environment.frontmostProcess() == process
            guard canPaste else {
                environment.copyText(text)
                if !preset.pastes { reachedTarget = true }
                note = preset.pastes ? "Copied to the clipboard because another app came to the front" : "Copied to the clipboard"
                return delivered()
            }
            note = preset.copies ? "Pasted and copied to the clipboard" : "Pasted"
            pastedText = text
            pasting = PasteTask(text: text, restoresClipboard: !preset.copies, owner: owner, environment: environment)
            return pump(context)
        }
    }
    private func delivered() -> ActionTaskState {
        job?.delivered(note)
        if let warning = job?.warning { return .failed(HostActionError.dictationFailed(warning)) }
        return .succeeded
    }
    private func finish(_ job: DictationJob, _ context: ActionContext) {
        guard !captureEnded else { return }
        captureEnded = true
        deadline = context.now + 120
        job.finish()
    }
    func inputReleased(_ context: ActionContext) {
        stopped = true
        if let job, job.state == .recording { finish(job, context) }
    }
    func cancel(_ context: ActionContext) { job?.cancel(); pasting?.cancel(context) }
}

/// Puts text on the clipboard and presses Command-V. When asked, the earlier clipboard comes back once the app has read it,
/// unless something newer was copied meanwhile.
final class PasteTask: ActionTask {
    private static let keys = [KeyEntry(code: 0xE3), KeyEntry(code: 0x19)]
    private let text: String
    private let restoresClipboard: Bool
    private let environment: ActionEnvironment
    private let tap: TapTask
    private var started = false
    private var restore: (() -> Void)?
    private var restoreAt: TimeInterval?
    /// The paste keys were sent.
    private(set) var pressed = false
    init(text: String, restoresClipboard: Bool, owner: Int, environment: ActionEnvironment) {
        self.text = text
        self.restoresClipboard = restoresClipboard
        self.environment = environment
        tap = TapTask(owner: owner, entries: Self.keys)
    }
    func pump(_ context: ActionContext) -> ActionTaskState {
        if !started {
            started = true
            if restoresClipboard { restore = environment.stashClipboard() }
            environment.copyText(text)
        }
        if restoreAt == nil {
            let state = tap.pump(context)
            guard case .succeeded = state else { return state }
            // The application reads the clipboard after the key event, not during it.
            restoreAt = context.now + (restore == nil ? 0.15 : 0.6)
            pressed = true
        }
        guard let restoreAt, context.now < restoreAt else { restoreClipboard(); return .succeeded }
        return .running
    }
    private func restoreClipboard() { restore?(); restore = nil }
    func cancel(_ context: ActionContext) { tap.cancel(context); restoreClipboard() }
}
