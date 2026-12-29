import Foundation

/// Output of the pure state machine; VendorKeyBridge handles keyboard event posting, permissions and shared modifier keys.
enum GestureTransition: Equatable {
    case begin(index: Int, entries: [KeyEntry])
    case end(index: Int)
    case execute(index: Int, action: HostAction)
    case sessionBegin(index: Int, id: Int, plan: ActionPlan)
    case sessionEnd(index: Int, id: Int)
}

/// The caller injects monotonic time; this never reads the system clock, touches the device or sends events.
struct GestureRouter {
    private enum Phase {
        case pressing(start: TimeInterval, second: Bool)
        case waiting(deadline: TimeInterval)
        case holding(Int)
        case session(Int)
        case layer(Int)
        case burst
        case completed
    }
    private struct KeyboardJob {
        let id: Int
        let entries: [KeyEntry]
        let count: Int
        let hold: Bool
        let longBurst: Bool
    }
    private struct Playback {
        let job: KeyboardJob
        var down: Bool
        var remaining: Int
        var deadline: TimeInterval
    }
    /// Each control has at most one running action and sixteen pending ones; a full queue drops new triggers.
    static let maximumQueuedActions = 16
    private var configuration: HostKeymap?
    // Each gesture snapshots its actions, so layer changes do not rewrite holds, pending double taps or the repeat queue.
    private var snapshots: [Int: ControlActionMap] = [:]
    private var layerOwners: [Int: Int] = [:]
    private var phases: [Int: Phase] = [:]
    private var playback: [Int: Playback] = [:]
    private var queues: [Int: [KeyboardJob]] = [:]
    private var nextJobID = 0
    private var physicalDown = Set<Int>()
    private var quarantined = Set<Int>()
    private var lastTime: TimeInterval = 0

    /// Controls with a dictation or an auto-repeat that the next trigger ends.
    var toggled: Set<Int> = []
    /// The meaning each control had at its latest press.
    private var latest: [Int: ControlActionMap] = [:]

    private struct LayerPress {
        let start: TimeInterval
        /// Another control used the layer while it was held.
        var used = false
    }
    /// Knob ticks come in a row; the layer stays for all of them.
    static let knobLayerSeconds: TimeInterval = 1
    /// A layer waiting for one action.
    private var latched: Int?
    private var latchEnds: TimeInterval?
    /// Layer keys held by a single press.
    private var layerPresses: [Int: LayerPress] = [:]
    /// The waiting layer that a control's latest press took.
    private var taken: [Int: Int] = [:]

    /// No control is held, waiting or playing keys, and no layer is in effect.
    var isIdle: Bool {
        physicalDown.isEmpty && phases.isEmpty && playback.isEmpty && queues.values.allSatisfy(\.isEmpty)
            && layerOwners.isEmpty && latched == nil
    }

    /// Layers in effect right now, lowest first.
    var activeLayers: [Int] { Set(layerOwners.values).union(latched.map { [$0] } ?? []).sorted() }

    mutating func configure(_ configuration: HostKeymap?) -> [GestureTransition] {
        guard self.configuration != configuration else { return [] }
        let releases = cancel()
        self.configuration = configuration
        return releases
    }

    /// Physical keys still held across a configuration switch or permission loss must be released before new actions are accepted.
    mutating func cancel(quarantine: Bool = true) -> [GestureTransition] {
        let releases = playback.keys.sorted().compactMap { index in
            playback[index]?.down == true ? GestureTransition.end(index: index) : nil
        }
        phases.removeAll()
        snapshots.removeAll()
        layerOwners.removeAll()
        layerPresses.removeAll()
        taken.removeAll()
        latest.removeAll()
        latched = nil
        latchEnds = nil
        playback.removeAll()
        queues.removeAll()
        if quarantine { quarantined.formUnion(physicalDown) }
        else { physicalDown.removeAll(); quarantined.removeAll() }
        return releases
    }

    /// Cancels the work of one input source only; the other source keeps its holds, gestures and the layers it owns.
    /// A layer waiting for its one action stays, because either source may take it.
    mutating func cancel(where belongs: (Int) -> Bool, quarantine: Bool) -> [GestureTransition] {
        let releases = playback.keys.filter(belongs).sorted().compactMap { index in
            playback[index]?.down == true ? GestureTransition.end(index: index) : nil
        }
        let indices = Set(phases.keys).union(snapshots.keys).union(layerOwners.keys).union(layerPresses.keys)
            .union(taken.keys).union(latest.keys).union(playback.keys).union(queues.keys).filter(belongs)
        for index in indices {
            finish(index)
            layerOwners.removeValue(forKey: index)
            layerPresses.removeValue(forKey: index)
            taken.removeValue(forKey: index)
            latest.removeValue(forKey: index)
            playback.removeValue(forKey: index)
            queues.removeValue(forKey: index)
        }
        let held = physicalDown.filter(belongs)
        if quarantine { quarantined.formUnion(held) }
        else {
            physicalDown.subtract(held)
            quarantined.subtract(quarantined.filter(belongs))
        }
        return releases
    }

    /// Another key joined a lone modifier, so it was a shortcut and not a gesture.
    /// An undecided press or a pending double tap is dropped, and the coming release is ignored; a hold already under way goes on.
    mutating func abort(index: Int) {
        switch phases[index] {
        case .pressing, .waiting: finish(index)
        default: return
        }
        if physicalDown.contains(index) { quarantined.insert(index) }
    }

    /// A posting failure cancels only this control's pending work; other controls keep ownership of their real holds.
    mutating func cancel(index: Int) {
        finish(index)
        layerOwners.removeValue(forKey: index)
        layerPresses.removeValue(forKey: index)
        playback.removeValue(forKey: index)
        queues.removeValue(forKey: index)
        if physicalDown.contains(index) { quarantined.insert(index) }
    }

    mutating func observeWhileSuspended(_ event: VendorKeyEvent) {
        guard ControlSlot.isPressable(event.index) else { return }
        if event.pressed { physicalDown.insert(event.index); quarantined.insert(event.index) }
        else { physicalDown.remove(event.index); quarantined.remove(event.index) }
    }

    mutating func advance(to now: TimeInterval) -> [GestureTransition] {
        let time = monotonic(now)
        guard let configuration else { return [] }
        if let end = latchEnds, time >= end { latched = nil; latchEnds = nil }
        var transitions: [GestureTransition] = []
        for index in phases.keys.sorted() {
            guard let control = snapshots[index] else { continue }
            switch phases[index] {
            case .waiting(let deadline) where time >= deadline:
                finish(index)
                transitions += trigger(index: index, action: control.effectivePress,
                                       behavior: control.pressBehavior, count: control.pressTapCount, hooks: control.pressHooks)
            case .pressing(let start, let second) where time >= start + configuration.longPressThreshold:
                guard let action = control.effectiveLongPress else {
                    // A lone modifier held on its own is a hold of its press action, as a key without other gestures.
                    if !second, configuration.isLoneModifierTrigger(index) {
                        transitions += startPress(index: index, control: control, at: start)
                        continue
                    }
                    // Held past the threshold, a layer key with a double press holds its layer.
                    if case .momentaryLayer(let target) = control.effectivePress {
                        layerOwners[index] = target
                        phases[index] = .layer(target)
                    }
                    continue
                }
                if case .momentaryLayer(let target) = action {
                    layerOwners[index] = target
                    phases[index] = .layer(target)
                } else if let plan = plan(action: action, behavior: control.longPressBehavior,
                                          count: control.longPressTapCount, hooks: control.longPressHooks, followsRelease: true) {
                    let session = beginSession(index: index, plan: plan)
                    phases[index] = .session(session.id)
                    transitions.append(session.transition)
                } else if case .keyboard(let entries) = action {
                    if control.longPressBehavior == .hold {
                        let result = enqueue(index: index, entries: entries, count: 1, hold: true)
                        phases[index] = result.id.map(Phase.holding) ?? .completed
                        transitions += result.transitions
                    } else {
                        phases[index] = control.longPressBehavior == .burst ? .burst : .completed
                        let result = enqueue(index: index, entries: entries,
                                             count: control.longPressBehavior == .burst ? control.longPressTapCount : 1,
                                             longBurst: control.longPressBehavior == .burst)
                        if result.id == nil { phases[index] = .completed }
                        transitions += result.transitions
                    }
                } else {
                    phases[index] = .completed
                    transitions.append(.execute(index: index, action: action))
                }
            default: break
            }
        }
        // Each step takes at most one repeat edge; the next deadline is relative to the actual run time, so missed pulses are not caught up.
        for index in playback.keys.sorted() {
            guard var current = playback[index], time >= current.deadline else { continue }
            if current.down {
                transitions.append(.end(index: index))
                if current.remaining == 0 {
                    complete(current.job, index: index)
                    scheduleNext(index: index, at: time + 0.08)
                } else {
                    current.down = false
                    current.deadline = time + 0.08
                    playback[index] = current
                }
            } else {
                transitions.append(.begin(index: index, entries: current.job.entries))
                if current.job.hold {
                    current.down = true
                    current.deadline = .infinity
                    playback[index] = current
                } else if current.job.count == 1 {
                    // A queued single tap is still a complete down/up pair.
                    transitions.append(.end(index: index))
                    complete(current.job, index: index)
                    scheduleNext(index: index, at: time + 0.08)
                } else {
                    current.down = true
                    current.remaining -= 1
                    current.deadline = time + 0.04
                    playback[index] = current
                }
            }
        }
        return transitions
    }

    mutating func receive(_ event: VendorKeyEvent, at now: TimeInterval) -> [GestureTransition] {
        // Handle due actions first: a down exactly at the double-tap deadline belongs to the next gesture, regardless of callback order.
        var transitions = advance(to: now)
        let time = lastTime
        guard let configuration, ControlSlot.isRoutable(event.index) else { return transitions }
        if ControlSlot.isKnobTurn(event.index) {
            if event.pressed, let control = pressedControl(index: event.index) {
                transitions += trigger(index: event.index, action: control.effectivePress,
                                       behavior: control.pressBehavior, count: control.pressTapCount, hooks: control.pressHooks)
            }
            return transitions
        }
        if event.pressed {
            guard physicalDown.insert(event.index).inserted else { return transitions }
            guard !quarantined.contains(event.index) else { return transitions }
            if case .burst = phases[event.index] {
                // A re-press cannot start a second hold-repeat; layer switches still follow the new physical hold.
                if case .momentaryLayer(let target) = snapshots[event.index]?.effectivePress {
                    layerOwners[event.index] = target
                }
                return transitions
            }
            let control: ControlActionMap
            if case .waiting = phases[event.index], let snapshot = snapshots[event.index] {
                control = snapshot
            } else {
                guard let selected = pressedControl(index: event.index) else { return transitions }
                control = selected
                snapshots[event.index] = selected
            }
            let deferred = configuration.isLoneModifierTrigger(event.index)
            if !deferred, case .momentaryLayer(let target) = control.effectivePress, control.effectiveDoublePress == nil {
                layerOwners[event.index] = target
                layerPresses[event.index] = LayerPress(start: time)
                phases[event.index] = control.effectiveLongPress == nil
                    ? .layer(target) : .pressing(start: time, second: false)
            } else if !deferred && control.effectiveDoublePress == nil && control.effectiveLongPress == nil {
                transitions += startPress(index: event.index, control: control, at: time)
            } else {
                // A lone modifier waits: until it is released or held long enough, it may still turn into a shortcut.
                let second: Bool
                if case .waiting = phases[event.index] { second = true } else { second = false }
                phases[event.index] = .pressing(start: time, second: second)
            }
        } else {
            let wasDown = physicalDown.remove(event.index) != nil
            layerOwners.removeValue(forKey: event.index)
            let layerPress = layerPresses.removeValue(forKey: event.index)
            if quarantined.remove(event.index) != nil { return transitions }
            guard wasDown, let control = snapshots[event.index] else { return transitions }
            switch phases[event.index] {
            case .layer(let target):
                finish(event.index)
                if let layerPress, !layerPress.used, time < layerPress.start + configuration.longPressThreshold {
                    latch(target, index: event.index)
                }
            case .completed:
                finish(event.index)
            case .session(let id):
                finish(event.index)
                transitions.append(.sessionEnd(index: event.index, id: id))
            case .holding(let id):
                finish(event.index)
                transitions += releaseHold(index: event.index, id: id)
            case .pressing(_, let second):
                if second, let action = control.effectiveDoublePress {
                    finish(event.index)
                    transitions += trigger(index: event.index, action: action,
                                           behavior: control.doublePressBehavior, count: control.doublePressTapCount, hooks: control.doublePressHooks)
                } else if control.effectiveDoublePress != nil {
                    phases[event.index] = .waiting(deadline: time + configuration.doublePressWindow)
                } else if layerPress?.used == true {
                    finish(event.index)
                } else {
                    finish(event.index)
                    transitions += trigger(index: event.index, action: control.effectivePress,
                                           behavior: control.pressBehavior, count: control.pressTapCount, hooks: control.pressHooks)
                }
            default: break
            }
        }
        return transitions
    }

    /// Starts the press action of a control that is held: a layer, a session, a held key or a single trigger.
    private mutating func startPress(index: Int, control: ControlActionMap, at start: TimeInterval) -> [GestureTransition] {
        if case .momentaryLayer(let target) = control.effectivePress {
            layerOwners[index] = target
            layerPresses[index] = LayerPress(start: start)
            phases[index] = .layer(target)
            return []
        }
        if let plan = plan(action: control.effectivePress, behavior: control.pressBehavior,
                           count: control.pressTapCount, hooks: control.pressHooks,
                           followsRelease: !control.effectivePress.isDictation && control.pressBehavior != .repeatWhileHeld) {
            let session = beginSession(index: index, plan: plan)
            phases[index] = .session(session.id)
            return [session.transition]
        }
        if case .keyboard(let entries) = control.effectivePress, control.pressBehavior == .hold {
            let result = enqueue(index: index, entries: entries, count: 1, hold: true)
            phases[index] = result.id.map(Phase.holding) ?? .completed
            return result.transitions
        }
        phases[index] = .completed
        return trigger(index: index, action: control.effectivePress,
                       behavior: control.pressBehavior, count: control.pressTapCount, hooks: control.pressHooks)
    }

    private mutating func trigger(index: Int, action: HostAction,
                                  behavior: LongPressBehavior, count: Int, hooks: GestureHooks?) -> [GestureTransition] {
        if case .momentaryLayer(let target) = action {
            latch(target, index: index)
            return []
        }
        if let plan = plan(action: action, behavior: behavior, count: count, hooks: hooks, followsRelease: false) {
            return [beginSession(index: index, plan: plan).transition]
        }
        guard case .keyboard(let entries) = action else { return [.execute(index: index, action: action)] }
        // Released single/double taps and turns cannot be held; an old hold setting still means one short press.
        return enqueue(index: index, entries: entries, count: behavior == .burst ? count : 1).transitions
    }

    /// The layer waits for one action; repeating the same switch takes it back.
    private mutating func latch(_ target: Int, index: Int) {
        latched = taken.removeValue(forKey: index) == target ? nil : target
        latchEnds = nil
    }

    /// Only gestures that need extra actions, continuous repeat or async work enter a session; plain keys keep the existing path.
    private func plan(action: HostAction, behavior: LongPressBehavior, count: Int,
                      hooks: GestureHooks?, followsRelease: Bool) -> ActionPlan? {
        let hooks = hooks?.isEmpty == false ? hooks : nil
        guard hooks != nil || action.needsSession || behavior == .repeatWhileHeld else { return nil }
        return ActionPlan(action: action, hooks: hooks, behavior: behavior, count: count, followsRelease: followsRelease)
    }

    private mutating func beginSession(index: Int, plan: ActionPlan) -> (id: Int, transition: GestureTransition) {
        nextJobID &+= 1
        return (nextJobID, .sessionBegin(index: index, id: nextJobID, plan: plan))
    }

    private mutating func enqueue(index: Int, entries: [KeyEntry], count: Int, hold: Bool = false,
                                  longBurst: Bool = false) -> (id: Int?, transitions: [GestureTransition]) {
        guard playback[index] == nil || (queues[index]?.count ?? 0) < Self.maximumQueuedActions else { return (nil, []) }
        nextJobID &+= 1
        let job = KeyboardJob(id: nextJobID, entries: entries, count: count, hold: hold, longBurst: longBurst)
        if playback[index] != nil {
            queues[index, default: []].append(job)
            return (job.id, [])
        }
        if !hold && count == 1 {
            return (job.id, [.begin(index: index, entries: entries), .end(index: index)])
        }
        playback[index] = Playback(job: job, down: true, remaining: count - 1,
                                   deadline: hold ? .infinity : lastTime + 0.04)
        return (job.id, [.begin(index: index, entries: entries)])
    }

    private mutating func releaseHold(index: Int, id: Int) -> [GestureTransition] {
        // A hold released while queued does not start, and must not release the same control held by another action.
        if let current = playback[index], current.job.id == id {
            scheduleNext(index: index, at: lastTime + 0.08)
            return current.down ? [.end(index: index)] : []
        }
        queues[index]?.removeAll { $0.id == id }
        return []
    }

    private mutating func complete(_ job: KeyboardJob, index: Int) {
        guard job.longBurst else { return }
        if physicalDown.contains(index) { phases[index] = .completed }
        else { finish(index) }
    }

    private mutating func scheduleNext(index: Int, at deadline: TimeInterval) {
        guard let job = queues[index]?.first else {
            playback.removeValue(forKey: index)
            queues.removeValue(forKey: index)
            return
        }
        queues[index]?.removeFirst()
        playback[index] = Playback(job: job, down: false, remaining: job.count, deadline: deadline)
    }

    private mutating func finish(_ index: Int) {
        phases.removeValue(forKey: index)
        snapshots.removeValue(forKey: index)
    }

    /// A layer change meanwhile must not turn the stopping press into another action.
    private mutating func pressedControl(index: Int) -> ControlActionMap? {
        if toggled.contains(index), let control = latest[index] { return control }
        latest[index] = selectedControl(index: index)
        for other in layerPresses.keys where other != index { layerPresses[other]?.used = true }
        let pressable = ControlSlot.isPressable(index)
        taken[index] = pressable ? latched : nil
        if pressable { latched = nil; latchEnds = nil }
        else if latched != nil { latchEnds = lastTime + Self.knobLayerSeconds }
        return latest[index]
    }

    private func selectedControl(index: Int) -> ControlActionMap? {
        guard let configuration else { return nil }
        guard var resolved = configuration.resolvedControl(index: index, activeLayers: activeLayers) else { return nil }
        resolved.pressAction = configuration.resolve(resolved.effectivePress) ?? resolved.effectivePress
        resolved.doublePressAction = configuration.resolve(resolved.effectiveDoublePress) ?? resolved.effectiveDoublePress
        resolved.longPressAction = configuration.resolve(resolved.effectiveLongPress) ?? resolved.effectiveLongPress
        resolved.pressHooks = resolveHooks(resolved.pressHooks, in: configuration)
        resolved.doublePressHooks = resolveHooks(resolved.doublePressHooks, in: configuration)
        resolved.longPressHooks = resolveHooks(resolved.longPressHooks, in: configuration)
        return resolved
    }

    private func resolveHooks(_ hooks: GestureHooks?, in configuration: HostKeymap) -> GestureHooks? {
        hooks.map { GestureHooks(pre: configuration.resolve($0.pre) ?? $0.pre, post: configuration.resolve($0.post) ?? $0.post,
                                 preTapCount: $0.preTapCount, postTapCount: $0.postTapCount) }
    }

    private mutating func monotonic(_ now: TimeInterval) -> TimeInterval {
        if now.isFinite { lastTime = max(lastTime, now) }
        return lastTime
    }
}
