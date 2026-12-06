import Foundation

/// The full execution plan for one gesture; the configuration is fixed when it fires, so later edits do not affect this run.
struct ActionPlan: Equatable {
    var action: HostAction
    var hooks: GestureHooks?
    var behavior: LongPressBehavior
    var count: Int
    /// Follows the physical key; double taps, single-tap decisions and knob turns are already released when they fire.
    var followsRelease: Bool
}

/// Manages the before, main and after action lifecycle; each control runs at most one session at a time.
final class ActionSessionEngine {
    static let preHookLimit: TimeInterval = 5
    static let postHookLimit: TimeInterval = 30
    static let maximumDraining = 16

    private enum Phase {
        case pre(ActionTask)
        case starting
        case active(ActionTask)
        case waitingRelease
        case post(ActionTask)
    }
    private final class Session {
        let index: Int
        let id: Int
        let plan: ActionPlan
        var phase: Phase
        /// Deadline for the before or after action; set on the first step.
        var deadline: TimeInterval?
        var released = false
        var releaseDelivered = false
        var postStarted = false
        init(index: Int, id: Int, plan: ActionPlan, phase: Phase) {
            self.index = index
            self.id = id
            self.plan = plan
            self.phase = phase
        }
        var isDictation: Bool { plan.action.isDictation }
        /// The next trigger of the same gesture ends it.
        var toggles: Bool { !plan.followsRelease && (isDictation || plan.behavior == .repeatWhileHeld) }
        /// Dictated text did not reach its target.
        var textMissing: Bool {
            guard isDictation else { return false }
            guard case .active(let task) = phase else { return missedText }
            return (task as? DictationTask)?.reachedTarget != true
        }
        var missedText = true
    }
    private struct Draining {
        let task: ActionTask
        var deadline: TimeInterval?
        /// False for clean-up left by an input source that went away: it still runs, but sends no keys.
        var keyboard = true
    }
    private let factory: ActionTaskFactory
    private var sessions: [Session] = []
    private var draining: [Draining] = []
    private var failure: Error?

    init(launcher: ApplicationLauncher = .native, environment: ActionEnvironment = ActionEnvironment()) {
        factory = ActionTaskFactory(launcher: launcher, environment: environment)
    }

    /// Controls whose next trigger ends what is running.
    var toggled: Set<Int> {
        Set(sessions.filter { $0.toggles && !$0.released }.map(\.index))
    }

    var isIdle: Bool { sessions.isEmpty && draining.isEmpty }

    func begin(index: Int, id: Int, plan: ActionPlan) {
        if let existing = sessions.first(where: { $0.index == index }) {
            // A second trigger ends dictation and auto-repeat; it does not restart anything else.
            if existing.toggles { existing.released = true }
            return
        }
        let phase: Phase = plan.hooks?.pre.map { .pre(hookTask($0, count: plan.hooks?.preTapCount)) } ?? .starting
        sessions.append(Session(index: index, id: id, plan: plan, phase: phase))
    }

    /// Any other control ends a dictation that a click started, as the dictation key would. True when one was running.
    func stopDictation(pressing index: Int) -> Bool {
        let running = sessions.filter { $0.isDictation && $0.toggles && !$0.released && $0.index != index }
        running.forEach { $0.released = true }
        return !running.isEmpty
    }

    func end(index: Int, id: Int) { sessions.first { $0.index == index && $0.id == id && $0.plan.followsRelease }?.released = true }

    /// Disconnect, sleep, configuration change or lost permission: stop the main action; a gesture already under way still runs its after action.
    func cancelAll(_ context: ActionContext) {
        sessions.forEach { stop($0, context, keyboard: true) }
        sessions.removeAll()
    }

    /// Stops only the sessions of one input source; their after actions still run but send no keys, while the other source carries on.
    func cancel(where belongs: (Int) -> Bool, _ context: ActionContext) {
        let stopping = sessions.filter { belongs($0.index) }
        guard !stopping.isEmpty else { return }
        stopping.forEach { stop($0, context, keyboard: false) }
        sessions.removeAll { belongs($0.index) }
    }

    private func stop(_ session: Session, _ context: ActionContext, keyboard: Bool) {
        switch session.phase {
        case .pre(let task): task.cancel(context)
        // A successful before action with no main action started still needs cleanup; without a before action nothing has taken effect yet.
        case .starting: if session.plan.hooks?.pre != nil { drainPost(session, keyboard: keyboard) }
        case .active(let task):
            task.cancel(context)
            drainPost(session, keyboard: keyboard)
        case .waitingRelease: drainPost(session, keyboard: keyboard)
        case .post(let task): drain(Draining(task: task, deadline: session.deadline, keyboard: keyboard))
        }
    }

    /// Returns the first error from this step, for display.
    func pump(_ context: ActionContext) -> Error? {
        failure = nil
        sessions = sessions.filter { step($0, context) }
        let keyless = ActionContext(now: context.now, press: { _, _ in throw HostActionError.keyboardUnavailable },
                                    release: context.release)
        draining = draining.compactMap { entry in
            let deadline = entry.deadline ?? context.now + Self.postHookLimit
            let context = entry.keyboard ? context : keyless
            switch entry.task.pump(context) {
            case .succeeded: return nil
            case .failed(let error):
                entry.task.cancel(context)
                report(error)
                return nil
            case .running:
                guard context.now < deadline else {
                    entry.task.cancel(context)
                    report(HostActionError.actionTimedOut)
                    return nil
                }
                return Draining(task: entry.task, deadline: deadline, keyboard: entry.keyboard)
            }
        }
        return failure
    }

    private func report(_ error: Error) { if failure == nil { failure = error } }
    private func drain(_ entry: Draining) { if draining.count < Self.maximumDraining { draining.append(entry) } }
    /// Keys meant to follow dictated text are not typed without it. With a before action they undo it, so they always run.
    private func post(_ session: Session) -> HostAction? {
        guard let hooks = session.plan.hooks, let post = hooks.post else { return nil }
        return session.textMissing && hooks.pre == nil && post.typesKeys ? nil : post
    }
    private func drainPost(_ session: Session, keyboard: Bool) {
        guard !session.postStarted, let post = post(session) else { return }
        session.postStarted = true
        drain(Draining(task: hookTask(post, count: session.plan.hooks?.postTapCount), deadline: nil, keyboard: keyboard))
    }

    /// Returns false when the session has ended.
    private func step(_ session: Session, _ context: ActionContext) -> Bool {
        while true {
            switch session.phase {
            case .pre(let task):
                let deadline = session.deadline ?? context.now + Self.preHookLimit
                session.deadline = deadline
                switch task.pump(context) {
                case .running:
                    guard context.now >= deadline else { return true }
                    task.cancel(context)
                    report(HostActionError.preHookFailed(HostActionError.actionTimedOut.localizedDescription))
                    return false
                case .failed(let error):
                    task.cancel(context)
                    report(HostActionError.preHookFailed(error.localizedDescription))
                    return false
                case .succeeded:
                    session.deadline = nil
                    // Released during the before action: cancel the main action, but the before action took effect, so still clean up.
                    if session.released && session.plan.followsRelease {
                        guard startPost(session, context) else { return false }
                    } else { session.phase = .starting }
                }
            case .starting: session.phase = .active(makeAction(session.plan))
            case .active(let task):
                if session.released && !session.releaseDelivered {
                    session.releaseDelivered = true
                    task.inputReleased(context)
                }
                let state = task.pump(context)
                if let dictation = task as? DictationTask { session.missedText = !dictation.reachedTarget }
                switch state {
                case .running: return true
                case .failed(let error):
                    task.cancel(context)
                    report(error)
                    session.phase = .waitingRelease
                case .succeeded: session.phase = .waitingRelease
                }
            case .waitingRelease:
                if session.plan.followsRelease && !session.released { return true }
                guard startPost(session, context) else { return false }
            case .post(let task):
                switch task.pump(context) {
                case .succeeded: return false
                case .failed(let error):
                    task.cancel(context)
                    report(error)
                    return false
                case .running:
                    guard context.now >= (session.deadline ?? .infinity) else { return true }
                    task.cancel(context)
                    report(HostActionError.actionTimedOut)
                    return false
                }
            }
        }
    }

    private func startPost(_ session: Session, _ context: ActionContext) -> Bool {
        guard !session.postStarted, let post = post(session) else { return false }
        session.postStarted = true
        session.deadline = context.now + Self.postHookLimit
        session.phase = .post(hookTask(post, count: session.plan.hooks?.postTapCount))
        return true
    }

    private func hookTask(_ action: HostAction, count: Int?) -> ActionTask {
        guard let count, case .keyboard = action else { return factory.make(action) }
        return RepeatTask(count: count) { [factory] in factory.make(action) }
    }

    private func makeAction(_ plan: ActionPlan) -> ActionTask {
        if plan.behavior == .repeatWhileHeld {
            if plan.action.isDictation || plan.action == .editLastDictation { return factory.make(plan.action) }
            return RepeatTask(count: nil) { [factory] in factory.make(plan.action) }
        }
        guard case .keyboard(let entries) = plan.action else { return factory.make(plan.action) }
        switch plan.behavior {
        case .hold where plan.followsRelease: return HoldTask(owner: factory.owner(), entries: entries)
        case .burst: return RepeatTask(count: plan.count) { [factory] in factory.make(plan.action) }
        case .hold, .tap, .repeatWhileHeld: return factory.make(plan.action)
        }
    }
}
