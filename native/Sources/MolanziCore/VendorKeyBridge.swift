import CoreGraphics
import Foundation
import OSLog

/// Vendor physical controls and keyboard triggers are recognized as gestures first, then run the local configuration;
/// the runtime never reads UI drafts.
///
/// Both input sources share one router, so layers, held modifier keys and the dictation rules are shared too.
/// Each source has its own gate: `active` for the Vibe Key and `keyboardActive` for keyboard triggers.
/// A closing gate cancels only the work of its own controls.
final class VendorKeyBridge {
    private var base = FnStatus()
    var status: FnStatus {
        var value = base
        value.activeLayers = base.active || base.keyboardActive ? router.activeLayers : []
        return value
    }
    private var configuration: HostKeymap?
    private var router = GestureRouter()
    private let actions: HostActionRunner
    private let sessions: ActionSessionEngine
    private var held: [Int: [KeyEntry]] = [:]
    private var pendingReleases = Set<Int>()
    /// Keys whose press stopped a dictation; their release does nothing either.
    private var stoppers = Set<Int>()
    private var connected = false
    private var online: Bool?
    private var nextCheck: TimeInterval = 0
    private var fault: String?
    private let permissions: () -> (input: Bool?, accessibility: Bool)
    private let request: () -> Void
    private let prepare: () throws -> Void
    private let emit: ([KeyEntry], Bool, CGEventFlags, CGEventFlags) throws -> Void
    private let now: () -> TimeInterval
    /// The keyboard tap is running for the armed triggers; set by the service that owns the tap.
    var keyboardAvailable = false
    /// A failure of the keyboard tap itself, reported with the trigger status.
    var keyboardTapError: String?
    /// Keyboard triggers physically held right now; their modifier keys are left out of the output.
    private var keyboardDown = Set<Int>()
    private let log = Logger(subsystem: "com.madappgang.molanzi", category: "device-input")

    convenience init(environment: ActionEnvironment = ActionEnvironment()) {
        let access = NativeFnBackend()
        let emitter = MacKeyEmitter()
        self.init(permissions: { access.permissions() }, request: { access.requestPermissions() },
                  prepare: { try emitter.prepareFnMonitoring() },
                  environment: environment,
                  emitSuppressing: {
                      try emitter.emit(entries: $0, pressed: $1, heldModifiers: $2, suppressedPhysical: $3)
                  })
    }

    convenience init(permissions: @escaping () -> (input: Bool?, accessibility: Bool),
                     request: @escaping () -> Void = {},
                     prepare: @escaping () throws -> Void = {},
                     now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     launcher: ApplicationLauncher = .native,
                     environment: ActionEnvironment = ActionEnvironment(),
                     emit: @escaping ([KeyEntry], Bool, CGEventFlags) throws -> Void) {
        self.init(permissions: permissions, request: request, prepare: prepare, now: now, launcher: launcher,
                  environment: environment, emitSuppressing: { entries, pressed, held, _ in try emit(entries, pressed, held) })
    }

    /// `emitSuppressing` also receives the physical modifier flags of held keyboard triggers, which the output must leave out.
    init(permissions: @escaping () -> (input: Bool?, accessibility: Bool),
         request: @escaping () -> Void = {},
         prepare: @escaping () throws -> Void = {},
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         launcher: ApplicationLauncher = .native,
         environment: ActionEnvironment = ActionEnvironment(),
         emitSuppressing emit: @escaping ([KeyEntry], Bool, CGEventFlags, CGEventFlags) throws -> Void) {
        self.actions = HostActionRunner(launcher: launcher)
        self.sessions = ActionSessionEngine(launcher: launcher, environment: environment)
        self.permissions = permissions
        self.request = request
        self.prepare = prepare
        self.now = now
        self.emit = emit
    }

    /// Controls and keyboard triggers are ignored; whatever runs stops, and the device stays connected and online.
    var paused = false {
        didSet {
            guard paused, !oldValue else { return }
            actions.cancel()
            cancelSessions()
            _ = router.cancel(quarantine: true)
            releaseAll()
        }
    }
    /// Another app's actions wait until nothing is held or running, so that switching apps never cuts an action off.
    private var waiting: HostKeymap?
    private var isIdle: Bool { held.isEmpty && pendingReleases.isEmpty && sessions.isIdle && actions.isIdle && router.isIdle }
    /// The actions in effect; a newer set may be waiting.
    var activeConfiguration: HostKeymap? { configuration }

    /// The keyboard triggers the tap should watch: those of the actions in effect, and none while paused.
    var armedTriggers: [KeyboardTrigger] {
        guard !paused, base.enabled, let configuration else { return [] }
        return configuration.assignedKeyboardTriggers
    }

    /// A saved change applies at once; another app's actions (`waitForIdle`) wait for an idle moment.
    func synchronize(configuration: HostKeymap?, connected: Bool, online: Bool?, waitForIdle: Bool = false) {
        if self.configuration == configuration {
            waiting = nil
        } else if waitForIdle, let configuration, self.configuration != nil, !isIdle {
            waiting = configuration
        } else { switchConfiguration(configuration) }
        self.connected = connected
        self.online = online
        base.enabled = configuration != nil
        pump()
    }

    private func switchConfiguration(_ configuration: HostKeymap?) {
        waiting = nil
        actions.cancel()
        cancelSessions()
        _ = router.configure(configuration)
        releaseAll()
        self.configuration = configuration
    }

    /// Kept only for old tools and protocol regressions; the new service passes only the saved local configuration.
    func synchronize(bindings: [KeyBinding], connected: Bool, online: Bool?) {
        let configuration = bindings.isEmpty ? nil : HostKeymap(controls: bindings.map {
            ControlActionMap(index: $0.index, press: $0.entries)
        })
        synchronize(configuration: configuration, connected: connected, online: online)
    }

    func refreshPermissions() { nextCheck = 0; pump() }
    func requestPermissions() { request(); refreshPermissions() }

    func pump() {
        if now() >= nextCheck {
            nextCheck = now() + 2
            let access = permissions()
            base.inputPermission = access.input
            base.accessibilityPermission = access.accessibility
        }
        retryReleases()
        if let waiting, isIdle { switchConfiguration(waiting) }
        let ready = base.enabled && connected && online == true
        let granted = base.missingPermissions.isEmpty
        let armed = !armedTriggers.isEmpty
        base.active = ready && granted && pendingReleases.isEmpty
        base.keyboardActive = armed && keyboardAvailable && granted && pendingReleases.isEmpty
        var preparationError: String?
        if base.active || base.keyboardActive {
            do { try prepare() }
            catch {
                base.active = false
                base.keyboardActive = false
                preparationError = error.localizedDescription
            }
        }
        if !base.active && !base.keyboardActive {
            actions.cancel()
            cancelSessions()
            _ = router.cancel(quarantine: connected)
            releaseAll()
            // After the device goes offline, cleanup actions still run, but no more keys are sent.
            pumpSessions(keyboard: false)
        } else {
            if !base.active { cancel(where: ControlSlot.isDevice, quarantine: connected) }
            // The tap reports every press afresh, so a trigger still held when its gate reopens simply waits for its release.
            if !base.keyboardActive { cancel(where: ControlSlot.isKeyboardTrigger, quarantine: false) }
            process(router.advance(to: now()))
            pumpActions()
        }
        if !armed {
            base.keyboardError = nil
        } else if !granted {
            base.keyboardError = "Keyboard triggers need " + base.missingPermissions.map(\.title).joined(separator: " and ") + " permission."
        } else {
            base.keyboardError = keyboardTapError ?? (base.keyboardActive ? nil : preparationError)
        }
        // The permission prompt is independent of device and configuration state; the user must see how to grant access even when setup fails.
        if !granted {
            base.error = "Missing permission: key translation needs " + base.missingPermissions.map(\.title).joined(separator: " and ") + " permission. The heartbeat is paused."
        } else {
            base.error = preparationError ?? fault
        }
        updatePressed()
    }

    func receive(_ event: VendorKeyEvent) {
        pump()
        guard ControlSlot.isDevice(event.index) else { return }
        guard base.active, !paused else { router.observeWhileSuspended(event); return }
        log.debug("AU05 vendor key: control=\(event.index), pressed=\(event.pressed)")
        route(event)
    }

    /// A keyboard trigger went down or up, or another key joined a lone modifier. Only the control index is known here, never key content.
    func receiveKeyboard(_ signal: KeyboardTriggerSignal) {
        pump()
        let event: VendorKeyEvent
        switch signal {
        case .abort(let index):
            guard ControlSlot.isKeyboardTrigger(index) else { return }
            router.abort(index: index)
            return
        case .press(let index): event = VendorKeyEvent(index: index, pressed: true)
        case .release(let index): event = VendorKeyEvent(index: index, pressed: false)
        }
        guard ControlSlot.isKeyboardTrigger(event.index) else { return }
        if event.pressed { keyboardDown.insert(event.index) }
        // The trigger's modifier keys stay left out of the output its release sends.
        defer { if !event.pressed { keyboardDown.remove(event.index) } }
        guard base.keyboardActive, !paused else { router.observeWhileSuspended(event); return }
        route(event)
    }

    private func route(_ event: VendorKeyEvent) {
        // Pressable controls stop a running dictation instead of doing their own action.
        // A lone modifier does not: it may be the start of a shortcut such as ⌘C.
        if stopsDictation(event.index),
           event.pressed ? sessions.stopDictation(pressing: event.index) && stoppers.insert(event.index).inserted
                         : stoppers.remove(event.index) != nil {
            pumpActions()
            updatePressed()
            return
        }
        router.toggled = sessions.toggled
        process(router.receive(event, at: now()))
        pumpActions()
        base.error = fault
        updatePressed()
    }

    private func stopsDictation(_ index: Int) -> Bool {
        ControlSlot.isPressable(index) && configuration?.isLoneModifierTrigger(index) != true
    }

    /// Cancels the work of one input source and releases its keys; the other source keeps running.
    private func cancel(where belongs: @escaping (Int) -> Bool, quarantine: Bool) {
        let macroCancelled = actions.cancel(where: belongs)
        sessions.cancel(where: belongs, sessionContext(keyboard: false))
        _ = router.cancel(where: belongs, quarantine: quarantine)
        stoppers = stoppers.filter { !belongs($0) }
        var owners = held.keys.filter(belongs)
        if macroCancelled { owners.append(HostActionRunner.keyboardOwner) }
        for index in owners.sorted().reversed() {
            do { try release(index: index) }
            catch { fault = error.localizedDescription }
        }
    }

    private func process(_ transitions: [GestureTransition]) {
        var failed = false
        var completed = false
        for transition in transitions {
            do {
                switch transition {
                case .sessionBegin(let index, let id, let plan):
                    sessions.begin(index: index, id: id, plan: plan)
                    completed = true
                case .sessionEnd(let index, let id):
                    sessions.end(index: index, id: id)
                case .execute(let index, let action):
                    try actions.enqueue(index: index, action: action)
                    completed = true
                case .begin(let index, let entries):
                    try press(index: index, entries: entries)
                    completed = true
                case .end(let index):
                    if held[index] != nil {
                        try release(index: index)
                        completed = true
                    }
                }
            } catch {
                failed = true
                fault = error.localizedDescription
                // Any edge failure cancels that control's pending repeats; the missing up still goes through the existing release retry.
                // This must not release shared keys another control still holds.
                switch transition {
                case .begin(let index, _), .end(let index), .execute(let index, _),
                     .sessionBegin(let index, _, _), .sessionEnd(let index, _): router.cancel(index: index)
                }
            }
        }
        if completed && !failed && pendingReleases.isEmpty { fault = nil }
    }

    private func pumpActions() {
        guard pendingReleases.isEmpty else {
            actions.cancel()
            cancelSessions()
            // A release failure on another control also cancels the macro; release macro ownership too, so no pressed key is left behind.
            do { try release(index: HostActionRunner.keyboardOwner) }
            catch { fault = error.localizedDescription }
            return
        }
        do {
            try actions.pump(at: now(), press: { try self.press(index: HostActionRunner.keyboardOwner, entries: $0) },
                             release: { try self.release(index: HostActionRunner.keyboardOwner) })
        } catch { fault = error.localizedDescription }
        pumpSessions(keyboard: true)
    }

    private func sessionContext(keyboard: Bool) -> ActionContext {
        ActionContext(now: now(), press: { [self] owner, entries in
            guard keyboard else { throw HostActionError.keyboardUnavailable }
            try press(index: owner, entries: entries)
        }, release: { [self] owner in try release(index: owner) })
    }

    private func pumpSessions(keyboard: Bool) {
        if let error = sessions.pump(sessionContext(keyboard: keyboard)) { fault = error.localizedDescription }
    }

    private func cancelSessions() { sessions.cancelAll(sessionContext(keyboard: false)) }

    private func press(index: Int, entries: [KeyEntry]) throws {
        guard held[index] == nil else { return }
        try MacKeyEmitter.validate(entries: entries)
        var unique: [KeyEntry] = []
        for entry in entries where !unique.contains(where: { Self.sameKey($0, entry) }) { unique.append(entry) }
        let others = held.values.flatMap { $0 }
        let fresh = unique.filter { entry in !others.contains { Self.sameKey($0, entry) } }
        // Even if the publisher fails after a partial commit, keep ownership and send the up, so no pressed key is lost.
        held[index] = unique
        do {
            try emit(fresh, true, MacKeyEmitter.modifierFlags(for: others), suppressedPhysical)
            base.events += 1
        } catch {
            try? release(index: index)
            throw error
        }
    }

    private func release(index: Int) throws {
        guard let entries = held[index] else { return }
        let others = held.filter { $0.key != index }.values.flatMap { $0 }
        do {
            try emit(entries.filter { entry in !others.contains { Self.sameKey($0, entry) } }, false,
                     MacKeyEmitter.modifierFlags(for: others), suppressedPhysical)
        } catch {
            pendingReleases.insert(index)
            throw error
        }
        pendingReleases.remove(index)
        held.removeValue(forKey: index)
        base.events += 1
    }

    /// Physical modifier keys that belong to held keyboard triggers.
    private var suppressedPhysical: CGEventFlags {
        guard !keyboardDown.isEmpty, let configuration else { return [] }
        return keyboardDown.reduce(into: CGEventFlags()) { flags, index in
            if let chord = configuration.keyboardTrigger(index: index)?.chord { flags.formUnion(chord.heldFlags) }
        }
    }

    private func retryReleases() {
        let retrying = !pendingReleases.isEmpty
        for index in pendingReleases.sorted() {
            do { try release(index: index) }
            catch { fault = error.localizedDescription }
        }
        if retrying && pendingReleases.isEmpty { fault = nil }
    }

    private func releaseAll() {
        for index in held.keys.sorted().reversed() {
            do { try release(index: index) }
            catch { fault = error.localizedDescription }
        }
    }

    private func updatePressed() {
        base.pressed = held.values.flatMap { $0 }.contains { $0.type == 2 && $0.code == 1 }
    }

    private static func sameKey(_ lhs: KeyEntry, _ rhs: KeyEntry) -> Bool {
        if lhs == rhs { return true }
        guard lhs.type == 2, rhs.type == 2,
              let key = MacKeyEmitter.virtualKey(for: lhs.code) else { return false }
        return key == MacKeyEmitter.virtualKey(for: rhs.code)
    }

    /// The Vibe Key went away: its work stops and its keys are released, while keyboard triggers keep working.
    func closeDevice() {
        connected = false
        online = nil
        guard base.keyboardActive else { close(); return }
        base.active = false
        cancel(where: ControlSlot.isDevice, quarantine: false)
        for _ in 0..<2 where held.keys.contains(where: ControlSlot.isDevice) {
            for index in held.keys.filter(ControlSlot.isDevice).sorted().reversed() {
                do { try release(index: index) }
                catch { fault = error.localizedDescription }
            }
        }
        updatePressed()
        base.error = fault
    }

    /// Everything stops, for both input sources; used when the service stops.
    func close() {
        base.active = false
        base.keyboardActive = false
        keyboardDown.removeAll()
        actions.cancel()
        cancelSessions()
        _ = router.cancel(quarantine: false)
        // Start cleanup commands before exiting; child processes finish on their own and do not block exit.
        pumpSessions(keyboard: false)
        for _ in 0..<3 where !held.isEmpty { releaseAll() }
        updatePressed()
        base.error = fault
        if !held.isEmpty { log.error("Actions still unreleased at exit: \(self.fault ?? "unknown error", privacy: .public)") }
    }
}
