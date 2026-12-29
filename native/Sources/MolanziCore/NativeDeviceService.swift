import Foundation

/// The window only submits tasks; the device and Fn bridge always run on a separate thread and its CFRunLoop.
/// Keyboard triggers arrive from their own tap thread through an inbox and run on the same worker.
public final class NativeDeviceService: @unchecked Sendable {
    private enum Job {
        case connect, disconnect, refresh, apply([KeyChange], [KeyBinding])
        case readLighting, applyLighting(DeviceLighting, DeviceLighting, UUID, Bool)
        case permissions, checkPermissions
        case heartbeatIdleTimeout(TimeInterval?), resumeHeartbeat
        case applyHostKeymap(HostKeymap, UUID)
        case applyAppProfiles([AppProfile], UUID), frontmost(String?), pause(Bool)
        case suspendForSleep(Date), resumeAfterWake(UInt64)
        case keyboardRecording(Bool)
        case stop(Date, @Sendable () -> Void)
    }
    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var started = false
    private var stopping = false
    private var finished = false
    private var stopCallbacks: [@Sendable () -> Void] = []
    // These two fields are guarded by condition, so a notification immediately blocks input callbacks inside a busy query.
    private var inputSuspended = false
    private var sleepGeneration: UInt64 = 0
    private let demo: Bool
    private let onChange: @Sendable (DeviceSnapshot) -> Void
    private let transportFactory: () -> DeviceTransport
    private let bridgeFactory: () -> VendorKeyBridge
    private let keyboardTapFactory: (KeyboardInbox) -> KeyboardTriggerTapping?
    private let keyboardInbox = KeyboardInbox()
    private var keyboardTap: KeyboardTriggerTapping?
    /// The app is recording a new trigger, so the tap stays out of the way.
    private var keyboardRecording = false
    private let loadHostKeymap: () throws -> HostKeymap?
    private let saveHostKeymap: (HostKeymap) throws -> Void
    private let profileStore: AppProfileStore?
    private var synchronizedKeymap: HostKeymap?
    private var synchronizedProfiles: [AppProfile] = []
    /// The profile file could not be read, so it is never overwritten.
    private var profilesUnreadable = false
    private let batteryClock: () -> TimeInterval
    private let idleClock: () -> TimeInterval
    private var heartbeatIdleTimer = HeartbeatIdleTimer()
    private var softwareOnline: Bool?
    private var softwareOnlineError: String?
    private var heartbeatResumeRequested = false
    private var heartbeatResumeNotBefore: TimeInterval?
    private let wakeMonitorFactory: () -> DeviceWakeMonitoring?
    private var wakeMonitor: DeviceWakeMonitoring?
    private var wakeMonitorOpened = false
    private var wakeHeld = false
    private var wakeMonitorError: String?
    private var nextWakeMonitorRetry: TimeInterval = 0
    private enum ConfigurationState { case notLoaded, missing, ready, invalidFile }
    private var configurationState = ConfigurationState.notLoaded
    private var hostConfigurationError: String?
    // The following members are read and written only by the worker thread.
    private var state = DeviceSnapshot()
    private var lastPublished: DeviceSnapshot?
    private var transport: DeviceTransport?
    private var bridge: VendorKeyBridge?
    private var backgroundActivity: NSObjectProtocol?
    private var wantsConnection = true
    private var nextConnect: TimeInterval = 0
    private var nextCheck: TimeInterval = 0
    private var lastConfirmedOnline: Bool?
    private var nextBatteryCheck: TimeInterval = 0
    private let usageStore: UsageStatisticsStore?
    private var usage = UsageStatistics()
    private var usageLoaded = false
    private var usageLoadFailed = false
    private var savedUsageDays: [UsageDay] = []
    private var nextUsagePublish: TimeInterval = 0
    private var nextUsageSave: TimeInterval = 0

    public convenience init(demo: Bool = false, heartbeatIdleTimeout: TimeInterval? = nil,
                            environment: ActionEnvironment = ActionEnvironment(),
                            onChange: @escaping @Sendable (DeviceSnapshot) -> Void) {
        self.init(demo: demo, transportFactory: {
            if demo { return DemoHIDTransport() }
            return MacHIDTransport()
        }, bridgeFactory: { VendorKeyBridge(environment: environment) },
                  keyboardTapFactory: { demo ? nil : KeyboardTriggerTap(inbox: $0) },
                  heartbeatIdleTimeout: heartbeatIdleTimeout, wakeMonitorFactory: { demo ? nil : MacDeviceWakeMonitor() }, usageStore: demo ? nil : UsageStatisticsStore(),
                  profileStore: demo ? nil : AppProfileStore(), onChange: onChange)
    }

    init(demo: Bool, transportFactory: @escaping () -> DeviceTransport,
         loadHostKeymap: @escaping () throws -> HostKeymap? = { try HostKeymapStore().load() },
         saveHostKeymap: @escaping (HostKeymap) throws -> Void = { try HostKeymapStore().save($0) },
         bridgeFactory: @escaping () -> VendorKeyBridge = { VendorKeyBridge() },
         keyboardTapFactory: @escaping (KeyboardInbox) -> KeyboardTriggerTapping? = { _ in nil },
         batteryClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         heartbeatIdleTimeout: TimeInterval? = nil,
         idleClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         wakeMonitorFactory: @escaping () -> DeviceWakeMonitoring? = { nil },
         usageStore: UsageStatisticsStore? = nil,
         profileStore: AppProfileStore? = nil,
         onChange: @escaping @Sendable (DeviceSnapshot) -> Void) {
        self.wakeMonitorFactory = wakeMonitorFactory
        self.usageStore = demo ? nil : usageStore
        self.demo = demo
        self.transportFactory = transportFactory
        self.loadHostKeymap = loadHostKeymap
        self.saveHostKeymap = saveHostKeymap
        self.profileStore = profileStore
        self.bridgeFactory = bridgeFactory
        self.keyboardTapFactory = keyboardTapFactory
        self.batteryClock = batteryClock
        self.idleClock = idleClock
        heartbeatIdleTimer.configure(timeout: heartbeatIdleTimeout, at: idleClock())
        self.onChange = onChange
    }

    public func start() {
        condition.lock()
        guard !started, !finished else { condition.unlock(); return }
        started = true
        condition.unlock()
        let thread = Thread { [self] in run() }
        thread.name = "molanzi.native-hid"
        thread.start()
    }

    public func stop(completion: @escaping @Sendable () -> Void) {
        condition.lock()
        if finished || !started {
            finished = true
            condition.unlock()
            completion()
            return
        }
        if stopping {
            stopCallbacks.append(completion)
        } else {
            stopping = true
            inputSuspended = true
            jobs.append(.stop(Date(), completion))
        }
        condition.signal()
        condition.unlock()
    }

    public func suspendForSystemSleep() {
        condition.lock()
        defer { condition.unlock() }
        guard !stopping, !finished else { return }
        inputSuspended = true
        sleepGeneration &+= 1
        jobs.append(.suspendForSleep(Date()))
        condition.signal()
    }

    public func resumeAfterSystemWake() {
        condition.lock()
        defer { condition.unlock() }
        guard !stopping, !finished else { return }
        // Do not unblock here; let the worker process the earlier sleep and cancel old gestures first.
        jobs.append(.resumeAfterWake(sleepGeneration))
        condition.signal()
    }

    public func setHeartbeatIdleTimeout(_ timeout: TimeInterval?) { enqueue(.heartbeatIdleTimeout(timeout)) }
    public func resumeHeartbeat() { enqueue(.resumeHeartbeat) }
    public func connect() { enqueue(.connect) }
    public func disconnect() { enqueue(.disconnect) }
    public func refresh() { enqueue(.refresh) }
    public func readLighting() { enqueue(.readLighting) }
    public func applyLighting(_ configuration: DeviceLighting, expected: DeviceLighting, requestID: UUID, setKnobBrightness: Bool = false) {
        enqueue(.applyLighting(configuration, expected, requestID, setKnobBrightness))
    }
    public func apply(changes: [KeyChange], expected: [KeyBinding]) { enqueue(.apply(changes, expected)) }
    /// Plain edits only save and activate local actions; they never write the device's programmable key table.
    public func applyHostKeymap(_ configuration: HostKeymap, requestID: UUID = UUID()) {
        enqueue(.applyHostKeymap(configuration, requestID))
    }
    /// Saves every app profile at once; the result arrives as the host save result.
    public func applyAppProfiles(_ profiles: [AppProfile], requestID: UUID = UUID()) {
        enqueue(.applyAppProfiles(profiles, requestID))
    }
    /// While paused, the device's controls do nothing on this Mac; it stays connected.
    public func setPaused(_ paused: Bool) { enqueue(.pause(paused)) }
    /// The app in front chooses the profile.
    public func setFrontmostApplication(_ bundleIdentifier: String?) { enqueue(.frontmost(bundleIdentifier)) }
    /// While the app records a keyboard trigger, the existing triggers are not watched, so the recorder sees every key.
    public func setKeyboardRecording(_ recording: Bool) { enqueue(.keyboardRecording(recording)) }
    public func requestFnPermissions() { enqueue(.permissions) }
    public func checkFnPermissions() { enqueue(.checkPermissions) }

    private func enqueue(_ job: Job) {
        condition.lock()
        if !stopping && !finished { jobs.append(job); condition.signal() }
        condition.unlock()
    }

    private func run() {
        transport = transportFactory()
        wakeMonitor = wakeMonitorFactory()
        wakeMonitor?.onActivity = { [weak self] held in self?.receiveWakeActivity(held: held) }
        if !demo {
            bridge = bridgeFactory()
            keyboardTap = keyboardTapFactory(keyboardInbox)
            keyboardInbox.onPush { [weak self] in self?.wake() }
        }
        transport?.onKeyEvent = { [weak self] event in self?.receiveInput(event) }
        transport?.onPump = { [weak self] in self?.pumpInput() }
        state.demo = demo
        loadUsageOnce()
        loadConfigurationOnce()
        publish()
        while true {
            condition.lock()
            let batch = jobs
            jobs.removeAll()
            condition.unlock()
            for job in batch {
                if case .stop(let date, let completion) = job {
                    disconnectDevice(at: date)
                    keyboardTap?.stop()
                    keyboardTap = nil
                    receiveKeyboardSignals()
                    bridge?.close()
                    state.fn = bridge?.status ?? state.fn
                    publish()
                    condition.lock()
                    finished = true
                    let callbacks = stopCallbacks
                    stopCallbacks.removeAll()
                    condition.unlock()
                    completion()
                    callbacks.forEach { $0() }
                    return
                }
                perform(job)
            }
            tick()
            condition.lock()
            if jobs.isEmpty { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05)) }
            condition.unlock()
        }
    }

    private func perform(_ job: Job) {
        state.busy = true
        publish()
        defer { state.busy = false; synchronizeFn(); publish() }
        do {
            switch job {
            case .connect:
                wantsConnection = true
                if !isInputSuspended { try connectDevice() }
            case .heartbeatIdleTimeout(let timeout):
                heartbeatIdleTimer.configure(timeout: timeout, at: idleClock())
                requestHeartbeatResume()
            case .resumeHeartbeat:
                requestHeartbeatResume()
            case .disconnect:
                wantsConnection = false
                disconnectDevice()
            case .refresh:
                try refreshKeys()
            case .readLighting:
                readLightingState()
            case .applyLighting(let desired, let expected, let requestID, let setKnobBrightness):
                applyLightingState(desired, expected: expected, requestID: requestID, setKnobBrightness: setKnobBrightness)
            case .apply(let changes, let expected):
                try applyKeys(changes, expected: expected)
            case .applyHostKeymap(let configuration, let requestID):
                do {
                    try applyHostConfiguration(configuration)
                    state.hostSaveResult = HostSaveResult(requestID: requestID)
                } catch {
                    state.hostSaveResult = HostSaveResult(requestID: requestID, error: error.localizedDescription)
                    throw error
                }
            case .applyAppProfiles(let profiles, let requestID):
                do {
                    try AppProfiles.validate(profiles)
                    guard !profilesUnreadable else {
                        throw DeviceProtocolError.message("The app profile file could not be read, so it was not overwritten. Move it away and restart Molanzi.")
                    }
                    try profileStore?.save(profiles)
                    state.appProfiles = profiles
                    synchronizeFn()
                    state.hostSaveResult = HostSaveResult(requestID: requestID)
                } catch {
                    state.hostSaveResult = HostSaveResult(requestID: requestID, error: error.localizedDescription)
                    throw error
                }
            case .pause(let paused):
                state.paused = paused
                synchronizeFn()
            case .keyboardRecording(let recording):
                keyboardRecording = recording
                synchronizeFn()
            case .frontmost(let bundleIdentifier):
                state.frontmostApplication = bundleIdentifier
                synchronizeFn()
            case .suspendForSleep(let date):
                disconnectDevice(at: date)
            case .resumeAfterWake(let generation):
                // Even if wake is handled before the sleep task, pre-sleep pending/held state must not come back.
                disconnectDevice()
                condition.lock()
                if generation == sleepGeneration { inputSuspended = false }
                condition.unlock()
                nextConnect = 0
            case .permissions:
                if !demo {
                    suspendInputIfNeeded()
                    bridge?.requestPermissions()
                }
            case .checkPermissions:
                if !demo {
                    suspendInputIfNeeded()
                    bridge?.refreshPermissions()
                }
            case .stop: break
            }
        } catch {
            state.error = error.localizedDescription
        }
    }

    private func tick() {
        receiveKeyboardSignals()
        guard !isInputSuspended else { synchronizeFn(); publish(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if wantsConnection && !state.connected && now >= nextConnect {
            nextConnect = now + 2
            do { try connectDevice() }
            catch { state.error = error.localizedDescription }
        }
        do { try transport?.pump(for: demo ? 0 : 0.01) }
        catch {
            let message = error.localizedDescription
            disconnectDevice()
            state.error = message
            nextConnect = now + 2
        }
        // Handle monitor failures first; a lost release report must not count as released.
        synchronizeWakeMonitor()
        // Automatic recovery runs only in the outer loop; it must not re-enter queries or close the callback buffer from a HID callback.
        finishHeartbeatResumeIfReleased()
        // Stopping keepalive must stop background queries too, leaving the firmware a truly request-free idle window.
        // Still pump receive callbacks to handle USB removal and physical releases; explicit refresh is not limited by this.
        checkHeartbeatIdleTimeout()
        if state.connected && !state.heartbeatPausedForInactivity && now >= nextCheck {
            nextCheck = now + 2
            do { try checkOnline() }
            catch {
                // A query timeout keeps the read-only vendor channel; pause the heartbeat so input is not taken over while it cannot be forwarded.
                state.online = nil
                state.error = error.localizedDescription
            }
        }
        refreshBatteryIfDue()
        state.lastHeartbeat = transport?.lastHeartbeat
        synchronizeFn()
        if let events = transport?.takeKeyEvents() {
            for event in events { receiveInput(event) }
            state.fn = bridge?.status ?? state.fn
        }
        receiveKeyboardSignals()
        synchronizeWakeMonitor()
        synchronizeSoftwareOnline()
        publish()
    }

    private func connectDevice() throws {
        guard let transport = transport else { return }
        if !state.connected {
            try transport.open()
            state.connected = true
            softwareOnline = nil
            softwareOnlineError = nil
            resetHeartbeatIdleTimer()
            nextBatteryCheck = 0
            if !demo && backgroundActivity == nil {
                // Keep App Nap from delaying heartbeats and input handling after the window hides, while still letting the Mac sleep normally.
                backgroundActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep,
                    reason: "Maintaining the Vibe Key connection, heartbeat and input translation")
            }
        }
        try transport.pump(for: 0)
        state.error = nil
        try checkOnline()
        nextCheck = ProcessInfo.processInfo.systemUptime + 2
    }

    private func checkOnline() throws {
        let wasOnline = state.online
        let wasConfirmedOnline = lastConfirmedOnline
        // Callbacks during a query keep using the last confirmed state, so holds are not cancelled every two seconds.
        do { state.online = try transport?.queryOnline() }
        catch { state.online = nil; throw error }
        lastConfirmedOnline = state.online
        if state.online == true && wasConfirmedOnline == false { resetHeartbeatIdleTimer() }
        if state.online == false {
            suspendUsage()
            // Going offline clears physical holds that may have lost their up, but keeps the idle pause reason.
            heartbeatIdleTimer.reset(at: idleClock())
            clearBattery()
            state.lighting = nil
            state.lightingKnobBrightnessConfirmation = nil
            state.lightingError = nil
            state.lightingFailureFields = []
            state.lightingResult = nil
            state.error = "The receiver is connected, but Vibe Key is offline. Press and hold its power key to turn it on."
        } else if state.online == true && (wasOnline != true || state.keys.isEmpty) {
            if wasOnline != true { nextBatteryCheck = 0 }
            try refreshKeys()
        }
    }

    private func lightingTransport() throws -> DeviceTransport {
        guard state.connected, state.online == true, !isInputSuspended, let transport else {
            throw DeviceProtocolError.message("Connect and wake the device first.")
        }
        return transport
    }

    private func readLightingState() {
        state.lightingFailureFields = []
        state.lightingResult = nil
        do {
            let value = try lightingTransport().readLighting()
            guard !isInputSuspended else { throw DeviceProtocolError.message("Connect and wake the device first.") }
            state.lighting = value
            state.lightingKnobBrightnessConfirmation = transport?.acknowledgedKnobBrightness
            state.lightingError = nil
        } catch {
            state.lighting = nil
            state.lightingError = error.localizedDescription
        }
    }

    private func applyLightingState(_ desired: DeviceLighting, expected: DeviceLighting, requestID: UUID, setKnobBrightness: Bool) {
        var attemptedWrite = false
        state.lightingFailureFields = []
        state.lightingError = nil
        do {
            _ = try DeviceProtocol.lightingWrites(desired, expected: expected, setKnobBrightness: setKnobBrightness)
            let transport = try lightingTransport()
            let current = try transport.readLighting()
            state.lighting = current
            // wire[27] is verified on hardware to return a stale value, so it cannot signal a conflict.
            guard current.differingFields(from: expected, ignoringKnobBrightness: true).isEmpty,
                  transport.acknowledgedKnobBrightness == nil || transport.acknowledgedKnobBrightness == expected.lights[3].alwaysOnBrightness else { throw DeviceProtocolError.message("Device lighting has changed. Reload it before applying your edits.") }
            guard !isInputSuspended else { throw DeviceProtocolError.message("Connect and wake the device first.") }
            attemptedWrite = true
            try transport.writeLighting(desired, expected: expected, setKnobBrightness: setKnobBrightness)
            state.lightingKnobBrightnessConfirmation = transport.acknowledgedKnobBrightness
            let actual = try transport.readLighting()
            guard !isInputSuspended else { throw DeviceProtocolError.message("Connect and wake the device first.") }
            state.lighting = actual
            var failures = desired.differingFields(from: actual, ignoringKnobBrightness: true)
            let knobChanged = setKnobBrightness || desired.lights[3].alwaysOnBrightness != expected.lights[3].alwaysOnBrightness
            if knobChanged && transport.acknowledgedKnobBrightness != desired.lights[3].alwaysOnBrightness {
                failures.append("Knob always-on brightness")
            }
            guard failures.isEmpty else {
                state.lightingFailureFields = failures
                state.lightingResult = HostSaveResult(requestID: requestID, error: "Some lighting settings were not applied.")
                return
            }
            state.lightingError = nil
            state.lightingResult = HostSaveResult(requestID: requestID)
        } catch {
            // Multiple device writes have no transaction; after a failure read back where possible, without automatically rolling back over the device state.
            if attemptedWrite {
                state.lighting = try? lightingTransport().readLighting()
                state.lightingKnobBrightnessConfirmation = transport?.acknowledgedKnobBrightness
            }
            let message = error.localizedDescription
            state.lightingError = message
            state.lightingResult = HostSaveResult(requestID: requestID, error: message)
        }
    }

    private func refreshBatteryIfDue() {
        checkHeartbeatIdleTimeout()
        guard state.connected, state.online == true, !isInputSuspended,
              !state.heartbeatPausedForInactivity, let transport else { return }
        let now = batteryClock()
        guard now >= nextBatteryCheck else { return }
        // Battery is low-frequency telemetry, so a failure waits for the next cycle; the query reuses the transport's input and heartbeat pumping.
        nextBatteryCheck = now + 20
        do {
            let battery = try transport.readBattery()
            guard !isInputSuspended else { return }
            state.battery = battery
            state.batteryUpdatedAt = Date()
            state.batteryError = nil
        } catch {
            clearBattery()
            state.batteryError = error.localizedDescription
        }
    }

    private func clearBattery() {
        state.battery = nil
        state.batteryUpdatedAt = nil
        state.batteryError = nil
    }

    private func refreshKeys() throws {
        guard state.connected, let transport = transport else {
            throw DeviceProtocolError.message("Connect the device first.")
        }
        do {
            let keys = try (0..<6).map { try transport.readKey(index: $0) }
            state.keys = keys
            state.online = true
            state.lastRead = Date()
            state.error = nil
        } catch {
            state.online = nil
            throw error
        }
    }

    private func applyKeys(_ changes: [KeyChange], expected: [KeyBinding]) throws {
        guard (1...6).contains(changes.count), changes.count == expected.count,
              Set(changes.map(\.index)).count == changes.count,
              Set(expected.map(\.index)) == Set(changes.map(\.index)),
              Set(expected.map(\.index)).count == expected.count,
              expected.allSatisfy({ $0.entries.count <= 24 }) else {
            throw DeviceProtocolError.message("The change list or original configuration is invalid. Refresh and try again.")
        }
        for change in changes {
            _ = try DeviceProtocol.writeRequest(index: change.index, entries: [[2, change.code]])
        }
        guard state.connected, state.online == true, let transport = transport else {
            throw DeviceProtocolError.message("Connect and turn on the device first.")
        }
        try refreshKeys()
        for original in expected {
            guard state.keys[original.index].entries == original.entries else {
                throw DeviceProtocolError.message("Another app changed the device configuration. Refresh and review your draft again.")
            }
        }
        do {
            for change in changes {
                let desired = [KeyEntry(code: change.code)]
                if state.keys[change.index].entries == desired { continue }
                try transport.writeKey(index: change.index, code: change.code)
                let readback = try transport.readKey(index: change.index)
                state.keys[change.index] = readback
                guard readback.entries == desired else {
                    throw DeviceProtocolError.message("The device readback does not match the requested key code.")
                }
            }
            try refreshKeys()
        } catch {
            let originalError = error.localizedDescription
            // Device writes have no transaction; show whatever took effect, and never automatically write back old values.
            try? refreshKeys()
            throw DeviceProtocolError.message("Writing did not complete. Some changes may already have taken effect. " + originalError)
        }
    }

    private func disconnectDevice(at date: Date = Date()) {
        suspendUsage(at: date)
        closeWakeMonitor()
        transport?.heartbeatEnabled = false
        if let bridge { armKeyboard(bridge) }
        bridge?.synchronize(configuration: bridgeConfiguration, connected: false, online: nil)
        // Keyboard triggers do not need the Vibe Key and keep working.
        bridge?.closeDevice()
        state.fn = bridge?.status ?? FnStatus()
        var handoffError: String?
        if state.connected && softwareOnline != false {
            do { try transport?.setSoftwareOnline(false) }
            catch { handoffError = "Could not leave host control: " + error.localizedDescription }
        }
        softwareOnline = nil
        softwareOnlineError = nil
        transport?.close()
        if let activity = backgroundActivity {
            ProcessInfo.processInfo.endActivity(activity)
            backgroundActivity = nil
        }
        state.connected = false
        state.online = nil
        lastConfirmedOnline = nil
        state.keys = []
        state.lighting = nil
        state.lightingKnobBrightnessConfirmation = nil
        state.lightingError = nil
        state.lightingFailureFields = []
        state.lightingResult = nil
        clearBattery()
        nextBatteryCheck = 0
        state.lastRead = nil
        state.lastHeartbeat = nil
        state.heartbeatEnabled = false
        resetHeartbeatIdleTimer()
        state.error = handoffError
    }

    private func synchronizeFn() {
        // The runtime uses only successfully saved local actions; device readback always stays separate from the local configuration.
        checkHeartbeatIdleTimeout()
        let enabled = state.connected && !isInputSuspended && softwareOnlineError == nil && !state.heartbeatPausedForInactivity && state.hostKeymap != nil
        guard let bridge = bridge else {
            state.fn = FnStatus(enabled: enabled)
            updateHeartbeat()
            return
        }
        let profile = state.hostKeymap == nil ? nil : AppProfiles.profile(for: state.frontmostApplication, in: state.appProfiles)
        state.activeAppProfile = profile?.id
        // Unchanged saved actions mean the app in front changed.
        let unchanged = synchronizedKeymap == state.hostKeymap && synchronizedProfiles == state.appProfiles
        synchronizedKeymap = state.hostKeymap
        synchronizedProfiles = state.appProfiles
        bridge.synchronize(configuration: profile?.keymap ?? state.hostKeymap, connected: state.connected && !isInputSuspended,
                           online: state.heartbeatPausedForInactivity || softwareOnlineError != nil ? nil : state.online,
                           waitForIdle: unchanged)
        bridge.paused = state.paused
        armKeyboard(bridge)
        bridge.pump()
        state.fn = bridge.status
        updateHeartbeat()
    }

    /// The configuration the bridge runs now. Device state changes keep it, so a profile's keyboard triggers are not cut off.
    private var bridgeConfiguration: HostKeymap? { bridge?.activeConfiguration ?? state.hostKeymap }

    /// Watches the triggers of the actions in effect; none while sleeping, stopping, paused or recording a new trigger.
    private func armKeyboard(_ bridge: VendorKeyBridge) {
        guard let keyboardTap else {
            bridge.keyboardAvailable = false
            bridge.keyboardTapError = nil
            return
        }
        let triggers = isInputSuspended || keyboardRecording ? [] : bridge.armedTriggers
        keyboardTap.arm(triggers)
        bridge.keyboardAvailable = !triggers.isEmpty && keyboardTap.isRunning
        bridge.keyboardTapError = triggers.isEmpty ? nil : keyboardTap.error
    }

    /// Trigger signals reach the bridge even while its keyboard gate is closed, so a release is never lost.
    private func receiveKeyboardSignals() {
        let signals = keyboardInbox.drain()
        guard !signals.isEmpty, let bridge else { return }
        signals.forEach(bridge.receiveKeyboard)
        state.fn = bridge.status
    }

    private func wake() {
        condition.lock()
        condition.signal()
        condition.unlock()
    }

    private func requestHeartbeatResume() {
        softwareOnlineError = nil
        heartbeatResumeNotBefore = nil
        heartbeatResumeRequested = true
        finishHeartbeatResumeIfReleased()
    }

    private func finishHeartbeatResumeIfReleased() {
        guard heartbeatResumeRequested, !isInputSuspended, !heartbeatIdleTimer.hasHeldControls, !wakeHeld,
              heartbeatResumeNotBefore.map({ idleClock() >= $0 }) ?? true else { return }
        heartbeatResumeNotBefore = nil
        nextCheck = 0
        heartbeatIdleTimer.restart(at: idleClock())
        heartbeatResumeRequested = false
        state.heartbeatPausedForInactivity = false
    }

    private func resetHeartbeatIdleTimer() {
        heartbeatResumeNotBefore = nil
        heartbeatResumeRequested = false
        heartbeatIdleTimer.reset(at: idleClock())
        state.heartbeatPausedForInactivity = false
    }

    private func checkHeartbeatIdleTimeout() {
        guard state.connected, state.online == true, !isInputSuspended,
              !state.heartbeatPausedForInactivity, heartbeatIdleTimer.expired(at: idleClock()) else { return }
        state.heartbeatPausedForInactivity = true
        // Stop the heartbeat and host actions first; keep physical hold isolation so downs during the pause are not replayed on resume.
        transport?.heartbeatEnabled = false
        bridge?.synchronize(configuration: bridgeConfiguration, connected: true, online: nil)
        state.fn = bridge?.status ?? FnStatus()
    }

    private func updateHeartbeat() {
        checkHeartbeatIdleTimeout()
        let ready = demo ? state.hostKeymap != nil && state.online == true : bridge?.status.active == true
        let enabled = state.connected && !isInputSuspended && softwareOnlineError == nil && !state.heartbeatPausedForInactivity && ready
        transport?.heartbeatEnabled = enabled
        state.heartbeatEnabled = enabled
        state.lastHeartbeat = enabled ? transport?.lastHeartbeat : nil
    }

    /// Called only from the outer worker: HID callbacks change only intent and never re-enter device writes.
    private func synchronizeSoftwareOnline() {
        guard state.connected, softwareOnlineError == nil, let transport else { return }
        let desired = state.heartbeatEnabled
        guard softwareOnline != desired else { return }
        do {
            try transport.setSoftwareOnline(desired)
            softwareOnline = desired
        } catch {
            softwareOnline = nil
            softwareOnlineError = "Could not hand over host control. Click Resume Keepalive to retry: " + error.localizedDescription
            transport.heartbeatEnabled = false
            state.heartbeatEnabled = false
            state.lastHeartbeat = nil
            bridge?.synchronize(configuration: bridgeConfiguration, connected: true, online: nil)
            state.fn = bridge?.status ?? FnStatus()
        }
    }

    private var isInputSuspended: Bool {
        condition.lock()
        defer { condition.unlock() }
        return inputSuspended
    }

    private func suspendInputIfNeeded() {
        if isInputSuspended {
            if let bridge { armKeyboard(bridge) }
            bridge?.synchronize(configuration: bridgeConfiguration, connected: false, online: nil)
            updateHeartbeat()
        }
    }

    private func receiveInput(_ event: VendorKeyEvent) {
        guard !isInputSuspended else {
            bridge?.synchronize(configuration: bridgeConfiguration, connected: false, online: nil)
            updateHeartbeat()
            return
        }
        // The wake gesture may already have gone out as standard HID; only record the resume request and switch back to host forwarding once everything is released.
        if state.connected && state.heartbeatPausedForInactivity && (0..<6).contains(event.index) {
            if event.pressed || heartbeatResumeRequested { requestAutomaticHeartbeatResume() }
        }
        // Consume releases even while queries fail temporarily, so a leftover held state cannot block idle forever after coming back online.
        if state.connected && (state.online == true || state.heartbeatPausedForInactivity || !event.pressed) {
            usage.receive(event, at: Date())
            heartbeatIdleTimer.receive(event, at: idleClock())
        }
        bridge?.receive(event)
        if heartbeatResumeRequested && heartbeatResumeNotBefore == nil && !heartbeatIdleTimer.hasHeldControls {
            finishHeartbeatResumeIfReleased()
            synchronizeFn()
        }
        updateHeartbeat()
    }

    private func requestAutomaticHeartbeatResume() {
        // The same down/up pair can arrive slightly out of step on the two input interfaces; leave a short drain window to avoid double sends.
        guard !heartbeatResumeRequested || heartbeatResumeNotBefore != nil else { return }
        heartbeatResumeRequested = true
        heartbeatResumeNotBefore = idleClock() + 0.1
    }

    private func receiveWakeActivity(held: Bool) {
        guard state.connected, state.heartbeatPausedForInactivity, !isInputSuspended else { return }
        wakeHeld = held
        requestAutomaticHeartbeatResume()
    }

    private func closeWakeMonitor() {
        wakeMonitor?.close()
        wakeMonitorOpened = false
        wakeHeld = false
        wakeMonitorError = nil
        nextWakeMonitorRetry = 0
    }

    private func synchronizeWakeMonitor() {
        guard state.connected, state.heartbeatPausedForInactivity, !isInputSuspended else {
            if wakeMonitorOpened { closeWakeMonitor() }
            return
        }
        guard let wakeMonitor else { return }
        if let error = wakeMonitor.error {
            heartbeatResumeRequested = false
            heartbeatResumeNotBefore = nil
            closeWakeMonitor()
            wakeMonitorError = error
            nextWakeMonitorRetry = idleClock() + 2
        }
        guard !wakeMonitorOpened, idleClock() >= nextWakeMonitorRetry else { return }
        nextWakeMonitorRetry = idleClock() + 2
        do {
            try wakeMonitor.open()
            wakeMonitorOpened = true
            wakeMonitorError = nil
        } catch {
            wakeMonitorError = error.localizedDescription
        }
    }

    private func pumpInput() {
        checkHeartbeatIdleTimeout()
        receiveKeyboardSignals()
        if isInputSuspended {
            if let bridge { armKeyboard(bridge) }
            bridge?.synchronize(configuration: bridgeConfiguration, connected: false, online: nil)
        } else {
            bridge?.pump()
        }
        // Recheck on every pump while waiting for a query; after permission loss or sleep, the next heartbeat must not go out.
        updateHeartbeat()
    }

    private func loadConfigurationOnce() {
        guard configurationState == .notLoaded else { return }
        if demo {
            state.hostKeymap = .defaultKeymap
            configurationState = .ready
            return
        }
        do { state.appProfiles = try profileStore?.load() ?? [] } catch {
            profilesUnreadable = true
            state.appProfilesError = "The app profiles could not be read and are not used: " + error.localizedDescription
        }
        do {
            if let saved = try loadHostKeymap() {
                try saved.validate()
                state.hostKeymap = saved
                configurationState = .ready
            } else {
                configurationState = .missing
                state.hostConfigurationMissing = true
            }
        } catch {
            configurationState = .invalidFile
            hostConfigurationError = "Could not read the local action configuration. The original file was preserved and actions were stopped: " + error.localizedDescription
        }
    }

    private func applyHostConfiguration(_ configuration: HostKeymap) throws {
        do {
            guard configurationState != .notLoaded, configurationState != .invalidFile else {
                throw DeviceProtocolError.message("Fix the reported local configuration error and restart. The original file will not be overwritten.")
            }
            try configuration.validate()
            // Update the snapshot and switch the runtime only after a successful save; on failure keep the complete old configuration.
            if !demo { try saveHostKeymap(configuration) }
            state.hostKeymap = configuration
            state.hostConfigurationMissing = false
            configurationState = .ready
            hostConfigurationError = nil
            state.error = nil
            synchronizeFn()
        } catch {
            hostConfigurationError = "The local action configuration was not changed: " + error.localizedDescription
            throw error
        }
    }

    private func loadUsageOnce() {
        guard !usageLoaded else { return }
        usageLoaded = true
        if demo {
            let today = Calendar.current.startOfDay(for: Date())
            let minutes = [4.0, 12, 8, 0, 18, 7, 11]
            let days = minutes.enumerated().map { offset, minutes in
                UsageDay(date: Calendar.current.date(byAdding: .day, value: offset - 6, to: today)!,
                         keyPresses: Int(minutes * 9), knobTurns: Int(minutes * 4), activeSeconds: minutes * 60)
            }
            usage = UsageStatistics(days: days)
            savedUsageDays = days
            return
        }
        do {
            let days = try usageStore?.load() ?? []
            usage = UsageStatistics(days: days)
            savedUsageDays = days
        } catch {
            usageLoadFailed = true
            state.usageError = "Could not read usage statistics. The original file was kept: " + error.localizedDescription
        }
    }

    private func saveUsage() {
        guard !usageLoadFailed, let usageStore, usage.days != savedUsageDays else { return }
        do {
            try usageStore.save(usage.days)
            savedUsageDays = usage.days
            state.usageError = nil
        } catch {
            state.usageError = "Could not save usage statistics: " + error.localizedDescription
        }
    }

    private func suspendUsage(at date: Date = Date()) {
        usage.suspend(at: date)
        state.usageDays = usage.days
        saveUsage()
    }

    private func publish() {
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextUsagePublish {
            nextUsagePublish = now + 1
            if !isInputSuspended { usage.advance(to: Date()) }
            state.usageDays = usage.days
        }
        // The input hot path changes only memory; write to disk at most once a minute, and on disconnect, sleep or stop.
        if now >= nextUsageSave {
            nextUsageSave = now + 60
            saveUsage()
        }
        var snapshot = state
        // A successful device query must not clear a corrupt file or save failure; the user must always see this error.
        if let wakeMonitorError, state.heartbeatPausedForInactivity {
            snapshot.error = "Automatic wake monitoring is unavailable; click Resume Keepalive: " + wakeMonitorError
        }
        snapshot.controlHandoffFailed = softwareOnlineError != nil
        if let softwareOnlineError { snapshot.error = softwareOnlineError }
        if let hostConfigurationError { snapshot.error = hostConfigurationError }
        guard snapshot != lastPublished else { return }
        lastPublished = snapshot
        onChange(snapshot)
    }
}
