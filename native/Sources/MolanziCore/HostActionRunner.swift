import AppKit
import Foundation

/// The main thread only updates launch results; the device thread queries them without waiting on a semaphore or blocking the heartbeat.
final class ApplicationActivation: @unchecked Sendable {
    enum State { case pending, launched, failed, cancelled }
    private let lock = NSLock()
    private var value = State.pending
    var state: State { lock.lock(); defer { lock.unlock() }; return value }
    func complete(_ success: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard case .pending = value else { return }
        value = success ? .launched : .failed
    }
    func cancel() { lock.lock(); value = .cancelled; lock.unlock() }
}

struct ApplicationLauncher {
    var launch: (ApplicationTarget) -> ApplicationActivation
    var isFrontmost: (ApplicationTarget) -> Bool

    static let native = ApplicationLauncher(launch: { target in
        let activation = ApplicationActivation()
        DispatchQueue.main.async {
            guard case .pending = activation.state else { return }
            let workspace = NSWorkspace.shared
            let specified = target.path.isEmpty ? nil : URL(fileURLWithPath: target.path)
            let url = specified.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? (target.bundleIdentifier.isEmpty ? nil : workspace.urlForApplication(withBundleIdentifier: target.bundleIdentifier))
            guard let url, let bundle = Bundle(url: url),
                  target.bundleIdentifier.isEmpty || bundle.bundleIdentifier == target.bundleIdentifier else {
                activation.complete(false)
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            workspace.openApplication(at: url, configuration: configuration) { application, error in
                activation.complete(application != nil && error == nil)
            }
        }
        return activation
    }, isFrontmost: { target in
        guard let application = NSWorkspace.shared.frontmostApplication else { return false }
        if !target.bundleIdentifier.isEmpty { return application.bundleIdentifier == target.bundleIdentifier }
        return application.bundleURL?.standardizedFileURL.path == URL(fileURLWithPath: target.path).standardizedFileURL.path
    })
}

/// All steps advance on the device thread; at most one action per control and eight overall.
final class HostActionRunner {
    static let keyboardOwner = -1
    private struct Work { let index: Int; var steps: [MacroStep] }
    private enum Wait {
        case delay(TimeInterval)
        case release(TimeInterval)
        case application(ApplicationTarget, ApplicationActivation, TimeInterval)
    }
    private var queue: [Work] = []
    private var current: Work?
    private var waiting: Wait?
    private var expectedForeground: ApplicationTarget?
    private let launcher: ApplicationLauncher

    init(launcher: ApplicationLauncher = .native) { self.launcher = launcher }

    @discardableResult
    func enqueue(index: Int, action: HostAction) throws -> Bool {
        try action.validate()
        guard current?.index != index, !queue.contains(where: { $0.index == index }),
              queue.count + (current == nil ? 0 : 1) < 8 else { return false }
        let steps: [MacroStep]
        switch action {
        case .keyboard(let entries): steps = [.keyboard(entries)]
        case .application(let target): steps = [.application(target)]
        case .macro(let sequence): steps = sequence
        case .library: throw HostActionError.missingLibraryAction
        case .momentaryLayer: throw HostKeymapError.invalidLayerAction
        case .script, .shortcut, .combo, .dictation, .editLastDictation: throw HostActionError.invalidLibraryAction
        }
        queue.append(Work(index: index, steps: steps))
        return true
    }

    var isIdle: Bool { waiting == nil && current == nil && queue.isEmpty }

    func cancel() {
        if case .application(_, let activation, _) = waiting { activation.cancel() }
        waiting = nil
        current = nil
        queue.removeAll()
        expectedForeground = nil
    }

    /// Drops the actions of one input source. True when the running one was among them, so its held keys must be released.
    @discardableResult
    func cancel(where belongs: (Int) -> Bool) -> Bool {
        queue.removeAll { belongs($0.index) }
        guard let current, belongs(current.index) else { return false }
        if case .application(_, let activation, _) = waiting { activation.cancel() }
        waiting = nil
        self.current = nil
        expectedForeground = nil
        return true
    }

    func pump(at now: TimeInterval, press: ([KeyEntry]) throws -> Void, release: () throws -> Void) throws {
        do {
            try advance(at: now, press: press, release: release)
        } catch {
            // After a key send fails or the user switches apps, queued actions must not keep running.
            cancel()
            try? release()
            throw error
        }
    }

    private func advance(at now: TimeInterval, press: ([KeyEntry]) throws -> Void, release: () throws -> Void) throws {
        // Keep checking while waiting; switching away and back must not revive a macro that lost its target.
        if let expectedForeground, !launcher.isFrontmost(expectedForeground) {
            throw HostActionError.foregroundChanged
        }
        if let waiting {
            switch waiting {
            case .delay(let deadline):
                guard now >= deadline else { return }
            case .release(let deadline):
                guard now >= deadline else { return }
                try release()
            case .application(let target, let activation, let deadline):
                switch activation.state {
                case .failed, .cancelled: throw HostActionError.activationFailed
                case .pending:
                    guard now < deadline else { throw HostActionError.activationFailed }
                    return
                case .launched:
                    guard launcher.isFrontmost(target) else {
                        guard now < deadline else { throw HostActionError.activationFailed }
                        return
                    }
                    expectedForeground = target
                }
            }
            self.waiting = nil
        }
        if let current, current.steps.isEmpty { self.current = nil; expectedForeground = nil }
        if current == nil {
            guard !queue.isEmpty else { return }
            current = queue.removeFirst()
        }
        guard let step = current?.steps.first else { return }
        current?.steps.removeFirst()
        switch step {
        case .delay(let duration): waiting = .delay(now + duration)
        case .application(let target):
            expectedForeground = nil
            waiting = .application(target, launcher.launch(target), now + 5)
        case .keyboard(let entries):
            if let expectedForeground, !launcher.isFrontmost(expectedForeground) {
                throw HostActionError.foregroundChanged
            }
            try press(entries)
            waiting = .release(now + 0.04)
        }
    }
}
