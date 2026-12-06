import AppKit
import Combine
import MolanziCore
import MolanziVoice

enum AssignmentGesture: String, CaseIterable, Identifiable {
    case press = "Single"
    case doublePress = "Double"
    case longPress = "Long press"
    var id: Self { self }
}

/// The three slots of a gesture. The before and after slots share the action palette with the main action.
enum ActionStage: String, CaseIterable, Identifiable {
    case before = "Before"
    case main = "Action"
    case after = "After"
    var id: Self { self }
}

/// The input source shown in the keys editor.
enum InputDevice: String, CaseIterable, Identifiable {
    case vibeKey = "Vibe Key"
    case keyboard = "Keyboard"
    var id: Self { self }

    static func owning(_ index: Int) -> InputDevice { ControlSlot.isKeyboardTrigger(index) ? .keyboard : .vibeKey }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var device = DeviceSnapshot()
    @Published var selected = 0 {
        didSet {
            if ControlSlot.isKnobTurn(selected) { gesture = .press }
            stage = .main
            let owner = InputDevice.owning(selected)
            lastSelection[owner] = selected
            if inputDevice != owner { inputDevice = owner }
        }
    }
    /// Switching device brings back the control last selected on it.
    @Published var inputDevice = InputDevice.vibeKey {
        didSet {
            guard inputDevice != oldValue, InputDevice.owning(selected) != inputDevice else { return }
            switch inputDevice {
            case .vibeKey: selected = lastSelection[.vibeKey] ?? 0
            case .keyboard:
                let triggers = keymap?.keyboardTriggers.map(\.index) ?? []
                if let remembered = lastSelection[.keyboard], triggers.contains(remembered) { selected = remembered }
                else if let first = triggers.min() { selected = first }
            }
        }
    }
    private var lastSelection: [InputDevice: Int] = [:]
    @Published var gesture: AssignmentGesture = .press {
        didSet { stage = .main }
    }
    @Published var stage = ActionStage.main
    @Published var selectedLayer = 0 {
        didSet { gesture = .press }
    }
    @Published private(set) var draft: HostKeymap?
    /// History opens first.
    @Published var page = 3 {
        didSet {
            guard page == 2, oldValue != 2 else { return }
            lightingReadPending = lightingDraft == nil
            readLightingIfNeeded()
        }
    }
    private var lightingReadPending = false
    @Published private var lightingFeedbackDismissed = false
    @Published private(set) var lightingDraft: DeviceLighting?
    @Published private(set) var lightingKnobBrightnessEdited = false
    @Published private(set) var lightingReading = false
    @Published private(set) var lightingSubmittedID: UUID?
    private var lightingExpected: DeviceLighting?
    private var lightingReadBecameBusy = false
    var lighting: DeviceLighting? { lightingDraft ?? device.effectiveLighting }
    var lightingKnobBrightnessKnown: Bool { lightingKnobBrightnessEdited || device.lightingKnobBrightnessConfirmation != nil }
    var lightingBusy: Bool { device.busy || lightingReading || lightingSubmittedID != nil }
    var canEditLighting: Bool { online && !lightingBusy && lighting != nil }
    var canApplyLighting: Bool { canEditLighting && lightingDraft != nil }
    func readLighting() {
        guard online, !lightingBusy else { return }
        guard lightingDraft == nil else { return }
        lightingReadPending = false
        lightingFeedbackDismissed = true
        lightingReading = true
        lightingReadBecameBusy = false
        service.readLighting()
    }
    private func readLightingIfNeeded() {
        guard page == 2, lightingReadPending, lightingDraft == nil else { return }
        readLighting()
    }
    var lightingFailureText: String? {
        guard !lightingFeedbackDismissed, !device.lightingFailureFields.isEmpty else { return nil }
        return lf("Not applied: %@", device.lightingFailureFields.map { l($0) }.joined(separator: l(", ")))
    }
    var lightingErrorText: String? { lightingFeedbackDismissed ? nil : device.lightingError.map(displayError) }
    func editLighting(_ edit: (inout DeviceLighting) -> Void) {
        guard canEditLighting, var value = lighting else { return }
        let expected = lightingExpected ?? device.effectiveLighting
        edit(&value)
        lightingFeedbackDismissed = true
        lightingDraft = value == expected && !lightingKnobBrightnessEdited ? nil : value
        lightingExpected = lightingDraft == nil ? nil : expected
        notice = nil
    }
    func editKnobBrightness(_ brightness: UInt8) {
        guard canEditLighting, brightness <= 20, lighting?.lights.indices.contains(3) == true else { return }
        lightingKnobBrightnessEdited = true
        editLighting { $0.lights[3].alwaysOnBrightness = brightness }
    }
    func applyLighting() {
        guard canApplyLighting, let value = lightingDraft, let expected = lightingExpected else { return }
        let id = UUID()
        lightingFeedbackDismissed = true
        lightingSubmittedID = id
        service.applyLighting(value, expected: expected, requestID: id, setKnobBrightness: lightingKnobBrightnessEdited)
    }

    static let heartbeatIdleMinutesOptions = [0, 1, 5, 10, 15, 30, 60]
    @Published private(set) var heartbeatIdleMinutes: Int
    func setHeartbeatIdleMinutes(_ minutes: Int) {
        guard Self.heartbeatIdleMinutesOptions.contains(minutes), minutes != heartbeatIdleMinutes else { return }
        heartbeatIdleMinutes = minutes
        if !demo { defaults.set(minutes, forKey: "nativeHeartbeatIdleMinutes") }
        service.setHeartbeatIdleTimeout(minutes == 0 ? nil : TimeInterval(minutes * 60))
        didChange?()
    }
    func resumeHeartbeat() { service.resumeHeartbeat() }
    // Keep the message source so it re-renders instead of clearing drafts or diagnostics.
    private struct Message {
        let id = UUID()
        let source: String
        var arguments: [String] = []
        func render(_ localizer: AppLocalizer) -> String {
            if arguments.isEmpty { return localizer.diagnostic(source) }
            return localizer.format(source, arguments: arguments.map { localizer.diagnostic($0) })
        }
    }
    @Published private var noticeMessage: Message?
    @Published private var permissionMessage: Message?
    var notice: String? {
        get { noticeMessage?.render(localizer) }
        set { noticeMessage = newValue.map { Message(source: $0) } }
    }
    var noticeID: UUID? { noticeMessage?.id }
    var noticeSymbol: String {
        switch noticeMessage?.source {
        case "Keys saved to this Mac.", "The submitted configuration was saved. Later edits remain in your draft.",
             "Profile saved on this Mac.", "Demo profile saved. It will be cleared when you quit.", "System permissions are ready.":
            return "checkmark.circle.fill"
        default: return "info.circle"
        }
    }
    var permissionSetupError: String? { permissionMessage?.render(localizer) }
    @Published private(set) var polledPermissions: FnStatus?
    @Published var profiles: [HostProfile] = []
    private var submitted: HostKeymap?
    private var submittedProfile: UUID?
    private var profilesRequestID: UUID?
    /// The app profile shown in the editor; nil is the default actions.
    @Published private(set) var editingProfile: UUID?
    private(set) var submittedID: UUID?
    private let defaults: UserDefaults
    private let readPermissions: () -> FnStatus
    private let permissionPollInterval: TimeInterval
    private var permissionTimer: Timer?
    let demo: Bool
    enum OnAirState: Equatable { case off, loading, ready([String]), nothingLocal, failed(String) }
    /// Keeps the local models of the dictation actions loaded.
    @Published private(set) var onAir: Bool
    @Published private(set) var onAirState = OnAirState.off
    private var onAirPresets: [DictationPreset]?
    private var onAirTask: Task<Void, Never>?
    /// Kept recordings being transcribed again.
    @Published private(set) var transcribing: Set<UUID> = []
    let history: DictationHistory
    let fixes: DictationFixes
    /// Corrects the last dictation from any app.
    private(set) lazy var correction = DictationCorrectionPanel(history: history, fixes: fixes)
    let voice: VoiceServices
    let monitor = DictationMonitor()
    let layers = LayerMonitor()
    let localModels: LocalModelStore
    let meetings: MeetingCenter
    var didChange: (() -> Void)?
    private lazy var service = NativeDeviceService(demo: demo, heartbeatIdleTimeout: heartbeatIdleMinutes == 0 ? nil : TimeInterval(heartbeatIdleMinutes * 60),
                                                   environment: ActionEnvironment(startDictation: startDictation,
                                                                                  editLastDictation: editLastDictation)) { [weak self] snapshot in
        DispatchQueue.main.async { self?.receive(snapshot) }
    }

    /// Called on the device thread; the history changes on the main thread.
    private var startDictation: (DictationPreset) -> DictationJob {
        let history = history
        let monitor = monitor
        let fixes = fixes
        // The main queue keeps a result ahead of its delivery step.
        let observer = DictationObserver(
            onProgress: { monitor.receive($0) },
            onResult: { result in DispatchQueue.main.async { MainActor.assumeIsolated { history.add(result) } } },
            onStep: { id, step in DispatchQueue.main.async { MainActor.assumeIsolated { history.add(step, to: id) } } })
        let correction = correction
        return { preset in
            let job = VoiceDictation.start(fixes.apply(preset), observer: observer)
            monitor.track(job)
            return PasteRecordingJob(job) { id, paste, element in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        history.setPasted(id, paste)
                        correction.remember(id, element: element)
                    }
                }
            }
        }
    }

    /// Called on the device thread; the panel opens on the main thread.
    private var editLastDictation: (DictationEditRequest) -> Void {
        let correction = correction
        return { request in DispatchQueue.main.async { MainActor.assumeIsolated { correction.open(request) } } }
    }

    init(demo: Bool, defaults: UserDefaults = .standard,
         permissionPollInterval: TimeInterval = 1,
         readPermissions: @escaping () -> FnStatus = { InputPermission.currentStatus() }) {
        self.demo = demo
        self.defaults = defaults
        history = DictationHistory(url: demo ? nil : DictationHistory.defaultURL, defaults: defaults)
        fixes = DictationFixes(url: demo ? nil : DictationFixes.defaultURL)
        voice = demo ? .demo() : .native
        localModels = LocalModelStore(directory: demo ? nil : LocalModels.directory)
        meetings = MeetingCenter(store: MeetingStore(url: demo ? FileManager.default.temporaryDirectory
            .appendingPathComponent("molanzi-demo-\(UUID().uuidString)/meetings.json") : MeetingStore.defaultURL), defaults: defaults)
        let idleMinutes = demo ? 0 : defaults.integer(forKey: "nativeHeartbeatIdleMinutes")
        self.heartbeatIdleMinutes = Self.heartbeatIdleMinutesOptions.contains(idleMinutes) ? idleMinutes : 0
        self.permissionPollInterval = permissionPollInterval
        self.readPermissions = readPermissions
        onAir = !demo && defaults.bool(forKey: "localModelsOnAir")
        loadCloudSpeechModels()
        guard !demo else { return }
        // The new format is stored separately. Migration keeps the original list so older versions can still read their config.
        let stored = defaults.data(forKey: "nativeHostProfiles") ?? defaults.data(forKey: "nativeProfiles")
        if let stored {
            do {
                guard let items = try JSONSerialization.jsonObject(with: stored) as? [Any] else {
                    throw NSError(domain: "Molanzi", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "The profile list must be a JSON array."])
                }
                // Migrate each entry on its own so one unsupported legacy key code can't block the rest from loading.
                profiles = items.compactMap { item in
                    guard let data = try? JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed]) else { return nil }
                    return try? JSONDecoder().decode(HostProfile.self, from: data)
                }
                if profiles.count != items.count {
                    preserveProfileSource(stored)
                    notice = "Some profiles contain unsupported key codes or formats and were not loaded. The original list was backed up."
                }
                if defaults.data(forKey: "nativeHostProfiles") == nil { persistProfiles() }
            } catch {
                preserveProfileSource(stored)
                setNotice("Could not read the local profile list. The original data was backed up: %@", error.localizedDescription)
            }
        }
    }
    deinit { permissionTimer?.invalidate() }
    var localizer: AppLocalizer { AppLocalizer() }
    func l(_ source: String) -> String { localizer.text(source) }
    func lf(_ source: String, _ arguments: CVarArg...) -> String { localizer.format(source, arguments: arguments) }
    func displayError(_ raw: String) -> String { localizer.diagnostic(raw) }
    func gestureTitle(_ gesture: AssignmentGesture) -> String { l(gesture.rawValue) }
    func controlName(_ index: Int) -> String {
        if ControlSlot.isKeyboardTrigger(index) {
            return keymap?.keyboardTrigger(index: index)?.title ?? l("Unknown Control")
        }
        return l(KeyCatalog.controlNames.indices.contains(index) ? KeyCatalog.controlNames[index] : "Unknown Control")
    }
    func categoryTitle(_ category: String) -> String { l(category) }
    func keyLabel(_ code: UInt8?) -> String { l(KeyCatalog.label(code)) }
    private func setNotice(_ source: String, _ arguments: String...) {
        noticeMessage = Message(source: source, arguments: arguments)
    }
    var online: Bool { device.connected && device.online == true }
    // The independent poll is the welcome page's source of truth for permissions; a stale device snapshot must not overwrite a newer grant.
    var permissionStatus: FnStatus { polledPermissions ?? device.fn }
    var needsPermissionSetup: Bool { !demo && !permissionStatus.missingPermissions.isEmpty }
    var isCheckingPermissions: Bool { !demo && permissionStatus.accessibilityPermission == nil }
    var keymap: HostKeymap? { draft ?? savedKeymap ?? (editingDefault && device.hostConfigurationMissing ? .defaultKeymap : nil) }
    /// The saved actions of the profile being edited.
    var savedKeymap: HostKeymap? { Self.saved(editingProfile, in: device) }
    private var editingDefault: Bool { editingProfile == nil }
    private static func saved(_ profile: UUID?, in snapshot: DeviceSnapshot) -> HostKeymap? {
        guard let profile else { return snapshot.hostKeymap }
        return snapshot.appProfiles.first { $0.id == profile }?.keymap
    }
    var canEdit: Bool { keymap != nil }
    var hasDraft: Bool { draft != nil || (editingDefault && device.hostConfigurationMissing) }
    var applying: Bool { submitted != nil }
    /// Changed controls of both devices; an added, removed, renamed or re-recorded trigger counts once.
    var dirtyCount: Int {
        let triggers = Set((draft?.keyboardTriggers ?? []).map(\.index) + (savedKeymap?.keyboardTriggers ?? []).map(\.index))
        let changed = triggers.filter { index in
            isDirty(index) || draft.map { $0.keyboardTrigger(index: index) != savedKeymap?.keyboardTrigger(index: index) } == true
        }
        return ControlSlot.device.filter { isDirty($0) }.count + changed.count
    }
    var timingsChanged: Bool {
        guard let draft, let saved = savedKeymap else { return false }
        return draft.doublePressWindow != saved.doublePressWindow || draft.longPressThreshold != saved.longPressThreshold
    }
    var status: String {
        if demo { return l("Demo Mode") }
        if !device.connected { return l("Waiting for Receiver") }
        if device.heartbeatPausedForInactivity { return l("Keepalive stopped due to inactivity") }
        return l(device.online == true ? "Vibe Key Connected" : device.online == false ? "Device Offline / Asleep" : "Checking Device Status")
    }
    var batteryText: String {
        guard online, let battery = device.battery else { return l("Battery —") }
        let value = battery.percentage.map { "\($0)%" }
            ?? String(format: "%.2f V", Double(battery.millivolts) / 1000)
        return battery.isCharging == true ? lf("%@ · Charging", value) : value
    }
    var batterySymbol: String {
        if online, device.battery?.isCharging == true { return "battery.100percent.bolt" }
        guard online, let percentage = device.battery?.percentage else { return "battery.0percent" }
        switch percentage {
        case 0...10: return "battery.0percent"
        case 11...35: return "battery.25percent"
        case 36...60: return "battery.50percent"
        case 61...85: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
    var batteryLow: Bool { online && (device.battery?.percentage.map { $0 <= 20 } ?? false) }
    var batteryHelp: String {
        guard online else { return l("Battery readings resume when the device is online") }
        if let error = device.batteryError { return lf("Could not read the battery. Retrying automatically: %@", displayError(error)) }
        guard let battery = device.battery else { return l("Reading battery") }
        var detail = lf("Battery voltage %.3f V · Refreshes every 20 seconds", Double(battery.millivolts) / 1000)
        if let updated = device.batteryUpdatedAt {
            detail += lf(" · Updated at %@", updated.formatted(.dateTime.hour().minute().second().locale(localizer.locale)))
        }
        return detail
    }
    func start() { startPermissionMonitoring(); service.start() }
    func stop(completion: @escaping @Sendable () -> Void) {
        stopPermissionMonitoring()
        meetings.stop()
        service.stop(completion: completion)
    }
    func startPermissionMonitoring() {
        guard !demo, permissionTimer == nil else { return }
        pollPermissions()
        let timer = Timer(timeInterval: permissionPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.permissionTimer != nil else { return }
                self.pollPermissions()
            }
        }
        timer.tolerance = min(0.1, permissionPollInterval / 10)
        permissionTimer = timer
        // Common mode keeps checks running during menu or window interaction, without relying on device queries or window reactivation.
        RunLoop.main.add(timer, forMode: .common)
    }
    func stopPermissionMonitoring() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }
    private func pollPermissions(forceRuntimeRefresh: Bool = false) {
        guard !demo else { return }
        let latest = readPermissions()
        let changed = polledPermissions != latest
        if changed {
            polledPermissions = latest
            readLightingIfNeeded()
            if !needsPermissionSetup { permissionMessage = nil }
        }
        // Don't pile per-second checks onto the device queue; force a recheck only on a change or when the user returns to the app.
        if changed || forceRuntimeRefresh { service.checkFnPermissions() }
    }
    func connect() { service.connect() }
    func disconnect() { service.disconnect() }
    func suspendForSystemSleep() { service.suspendForSystemSleep() }
    func resumeAfterSystemWake() { service.resumeAfterSystemWake() }
    func refresh() { service.refresh() }
    func refreshPermissions() { pollPermissions(forceRuntimeRefresh: true) }
    func revealApplication() { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
    var permissionButtonTitle: String {
        guard let permission = permissionStatus.missingPermissions.first else { return l("Check Permissions") }
        return lf("Open %@ Settings", l(permission.title))
    }
    func requestPermissions() {
        guard !demo else { return }
        permissionMessage = nil
        guard let permission = permissionStatus.missingPermissions.first else {
            notice = "System permissions are ready."; return
        }
        // Permission requests don't wait for the device thread, so they also work while the device is offline.
        permission.requestAccess()
        refreshPermissions()
        if !NSWorkspace.shared.open(permission.settingsURL) {
            permissionMessage = Message(source: "Could not open System Settings. Go to Privacy & Security → %@ and allow Molanzi.", arguments: [permission.title])
        }
    }
    var layerIDs: [Int] { [0, 1, 2, 3] }
    /// Every stored control of both devices, base layer first.
    var allControls: [ControlActionMap] {
        guard let keymap else { return [] }
        return keymap.controls + keymap.keyboardControls + keymap.layers.flatMap(\.allControls)
    }
    func control(_ index: Int) -> ControlActionMap? {
        keymap?.resolvedControl(index: index, activeLayers: selectedLayer == 0 ? [] : [selectedLayer])
    }
    private func controlGesture(_ gesture: AssignmentGesture) -> ControlGesture {
        switch gesture {
        case .press: return .press
        case .doublePress: return .doublePress
        case .longPress: return .longPress
        }
    }
    func isInherited(_ index: Int, gesture: AssignmentGesture = .press) -> Bool {
        guard selectedLayer != 0 else { return false }
        guard let stored = keymap?.control(index: index, layer: selectedLayer) else { return true }
        return stored.inheritedGestures.contains(controlGesture(ControlSlot.isKnobTurn(index) ? .press : gesture))
    }
    func isEmptyAction(_ index: Int, gesture: AssignmentGesture = .press) -> Bool {
        guard let action = action(index, gesture: gesture) else { return true }
        if case .keyboard(let entries) = action { return entries.allSatisfy { $0.code == 0 } }
        return false
    }
    func inheritAction() {
        guard selectedLayer != 0, var map = keymap,
              var value = map.control(index: selected, layer: selectedLayer) else { return }
        let target = controlGesture(ControlSlot.isKnobTurn(selected) ? .press : gesture)
        value.inheritedGestures.insert(target)
        switch target {
        case .press:
            value.press = []; value.pressAction = nil; value.pressHooks = nil
            value.pressBehavior = .hold; value.pressTapCount = 2
        case .doublePress:
            value.doublePress = nil; value.doublePressAction = nil; value.doublePressHooks = nil
            value.doublePressBehavior = .tap; value.doublePressTapCount = 2
        case .longPress:
            value.longPress = nil; value.longPressAction = nil; value.longPressHooks = nil
            value.longPressBehavior = .hold; value.longPressTapCount = 2
        }
        if ControlSlot.isKnobTurn(selected) || value.inheritedGestures == Set(ControlGesture.allCases) {
            map.removeControl(index: selected, layer: selectedLayer)
        } else { map.setControl(value, layer: selectedLayer) }
        do { try map.validate() }
        catch { notice = error.localizedDescription; return }
        updateDraft(map)
    }
    func clearAction() {
        // Without a main action, before and after actions can't remain on their own.
        if hooks() != nil { editControl(selected) { Self.setHooks(nil, gesture: ControlSlot.isKnobTurn(selected) ? .press : gesture, control: &$0) } }
        if ControlSlot.isKnobTurn(selected) || gesture == .press { assign([KeyEntry(code: 0)]) }
        else { disableGesture() }
    }
    /// Clears the current gesture's action and its before and after actions in one step.
    func clearActionAndHooks() {
        guard canEdit else { return }
        let target = ControlSlot.isKnobTurn(selected) ? AssignmentGesture.press : gesture
        editControl(selected, gesture: target) { control in
            Self.setHooks(nil, gesture: target, control: &control)
            switch target {
            case .press:
                control.press = [KeyEntry(code: 0)]; control.pressAction = nil
                if control.pressBehavior == .repeatWhileHeld { control.pressBehavior = .hold }
            case .doublePress:
                control.doublePress = nil; control.doublePressAction = nil
                if control.doublePressBehavior == .repeatWhileHeld { control.doublePressBehavior = .tap }
            case .longPress:
                control.longPress = nil; control.longPressAction = nil
                if control.longPressBehavior == .repeatWhileHeld { control.longPressBehavior = .hold }
            }
        }
    }
    var canClearAction: Bool {
        guard canEdit else { return false }
        return hooks() != nil || isInherited(selected, gesture: gesture) || !isEmptyAction(selected, gesture: gesture)
    }
    private static func setHooks(_ hooks: GestureHooks?, gesture: AssignmentGesture, control: inout ControlActionMap) {
        let value = hooks?.isEmpty == false ? hooks : nil
        switch gesture {
        case .press: control.pressHooks = value
        case .doublePress: control.doublePressHooks = value
        case .longPress: control.longPressHooks = value
        }
    }
    func hooks(index: Int? = nil, gesture: AssignmentGesture? = nil) -> GestureHooks? {
        let index = index ?? selected
        guard let control = control(index) else { return nil }
        switch ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture) {
        case .press: return control.pressHooks
        case .doublePress: return control.doublePressHooks
        case .longPress: return control.longPressHooks
        }
    }
    var canUseHooks: Bool {
        let target = ControlSlot.isKnobTurn(selected) ? AssignmentGesture.press : gesture
        guard canEdit, !isEmptyAction(selected, gesture: target), let action = action(selected, gesture: target) else { return false }
        if case .momentaryLayer = action { return false }
        return true
    }
    @discardableResult
    func setHook(_ action: HostAction?, post: Bool) -> Bool {
        guard canUseHooks else { return false }
        let target = ControlSlot.isKnobTurn(selected) ? AssignmentGesture.press : gesture
        var value = hooks() ?? GestureHooks()
        if post { value.post = action; value.postTapCount = nil } else { value.pre = action; value.preTapCount = nil }
        return editControl(selected, gesture: target) { Self.setHooks(value, gesture: target, control: &$0) }
    }
    /// Falls back to the main action when it doesn't support before and after actions.
    var activeStage: ActionStage { canUseHooks ? stage : .main }
    func stageAction(_ stage: ActionStage) -> HostAction? {
        switch stage {
        case .before: return hooks()?.pre
        case .main: return assignedAction(selected, gesture: ControlSlot.isKnobTurn(selected) ? .press : gesture)
        case .after: return hooks()?.post
        }
    }
    func stageIsEmpty(_ stage: ActionStage) -> Bool {
        stage == .main ? isEmptyAction(selected, gesture: ControlSlot.isKnobTurn(selected) ? .press : gesture) : stageAction(stage) == nil
    }
    /// The selected palette item. An inherited main action isn't shown as selected.
    var selectedStageAction: HostAction? {
        if activeStage == .main, isInherited(selected, gesture: gesture) { return nil }
        return stageAction(activeStage)
    }
    var stageEntries: [KeyEntry]? {
        if case .keyboard(let entries) = stageAction(activeStage) { return entries }
        return nil
    }
    func stageAccepts(_ action: HostAction) -> Bool {
        guard canEdit else { return false }
        switch keymap?.resolve(action) ?? action {
        case .momentaryLayer: return activeStage == .main && ControlSlot.isPressable(selected)
        case .dictation, .editLastDictation: return activeStage == .main
        default: return true
        }
    }
    @discardableResult
    func assignToStage(_ action: HostAction) -> Bool {
        switch activeStage {
        case .main: return assignAction(action)
        case .before: return setHook(action, post: false)
        case .after: return setHook(action, post: true)
        }
    }
    /// Clearing the main action also clears before and after; clearing before or after clears only that slot.
    func clearStage() {
        switch activeStage {
        case .main: clearActionAndHooks()
        case .before: setHook(nil, post: false)
        case .after: setHook(nil, post: true)
        }
    }
    var canClearStage: Bool { activeStage == .main ? canClearAction : stageAction(activeStage) != nil }
    var stageBehaviors: [LongPressBehavior] {
        if activeStage == .main { return availableActionBehaviors }
        return stageEntries == nil ? [] : [.tap, .burst]
    }
    private var hookTapCount: Int? { activeStage == .before ? hooks()?.preTapCount : hooks()?.postTapCount }
    var stageBehavior: LongPressBehavior {
        activeStage == .main ? actionBehavior() : hookTapCount == nil ? .tap : .burst
    }
    var stageTapCount: Int { activeStage == .main ? actionTapCount() : hookTapCount ?? 2 }
    @discardableResult
    func setStageBehavior(_ behavior: LongPressBehavior) -> Bool {
        if activeStage == .main { return setActionBehavior(behavior) }
        guard stageBehaviors.contains(behavior) else { return false }
        return setHookTapCount(behavior == .burst ? hookTapCount ?? 2 : nil)
    }
    @discardableResult
    func setStageTapCount(_ count: Int) -> Bool {
        if activeStage == .main { return setActionTapCount(count) }
        guard hookTapCount != nil, (2...20).contains(count) else { return false }
        return setHookTapCount(count)
    }
    private func setHookTapCount(_ count: Int?) -> Bool {
        guard stageEntries != nil, var value = hooks() else { return false }
        let target = ControlSlot.isKnobTurn(selected) ? AssignmentGesture.press : gesture
        if activeStage == .before { value.preTapCount = count } else { value.postTapCount = count }
        return editControl(selected, gesture: target) { Self.setHooks(value, gesture: target, control: &$0) }
    }
    var stageHelp: String {
        switch activeStage {
        case .before: return l("The before action must succeed within 5 seconds or the main action is cancelled. Releasing early also cancels it.")
        case .main: return actionBehaviorHelp
        case .after: return "Runs after the action has finished, also when the device disconnects or the Mac sleeps."
        }
    }
    /// Library actions that can be used as combo members.
    var comboItems: [NamedHostAction] { libraryItems.filter { $0.kind != "dictation" && $0.kind != "combo" } }
    func isLayerSwitch(_ index: Int) -> Bool {
        if case .momentaryLayer = control(index)?.effectivePress { return true }
        return false
    }
    func inheritControl() {
        guard selectedLayer != 0, var map = keymap, map.layers.contains(where: { $0.id == selectedLayer }) else { return }
        map.removeControl(index: selected, layer: selectedLayer)
        updateDraft(map)
    }
    /// When editing a non-base layer, only the current gesture's inherited value is materialized; other gestures keep inheriting.
    @discardableResult
    private func editControl(_ index: Int, gesture: AssignmentGesture? = nil, _ edit: (inout ControlActionMap) -> Void) -> Bool {
        guard canEdit, layerIDs.contains(selectedLayer), var map = keymap, let resolved = control(index) else { return false }
        let stored = map.control(index: index, layer: selectedLayer)
        var control = stored ?? resolved
        if selectedLayer != 0 && stored == nil {
            control = ControlActionMap(index: index, press: [], inheritedGestures: Set(ControlGesture.allCases))
        }
        let target = ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture)
        // When editing the output mode of an inherited action, copy only the current gesture so other inherited entries don't get stale library references saved as overrides.
        if control.inheritedGestures.remove(controlGesture(target)) != nil {
            switch target {
            case .press:
                control.press = resolved.press; control.pressAction = resolved.pressAction
                control.pressBehavior = resolved.pressBehavior; control.pressTapCount = resolved.pressTapCount; control.pressHooks = resolved.pressHooks
            case .doublePress:
                control.doublePress = resolved.doublePress; control.doublePressAction = resolved.doublePressAction
                control.doublePressBehavior = resolved.doublePressBehavior; control.doublePressTapCount = resolved.doublePressTapCount; control.doublePressHooks = resolved.doublePressHooks
            case .longPress:
                control.longPress = resolved.longPress; control.longPressAction = resolved.longPressAction
                control.longPressBehavior = resolved.longPressBehavior; control.longPressTapCount = resolved.longPressTapCount; control.longPressHooks = resolved.longPressHooks
            }
        }
        edit(&control)
        // All four layers are always available; a layer's overrides are saved only once it is actually edited.
        guard selectedLayer != 0 || stored != nil else { return false }
        map.setControl(control, layer: selectedLayer)
        do { try map.validate() }
        catch { notice = error.localizedDescription; return false }
        updateDraft(map)
        return true
    }
    func isDirty(_ index: Int) -> Bool {
        if editingDefault && device.hostConfigurationMissing { return true }
        guard let draft else { return false }
        let current = draft.control(index: index, layer: selectedLayer)
        guard current == savedKeymap?.control(index: index, layer: selectedLayer) else { return true }
        guard let current else { return false }
        return zip(ControlGesture.allCases, [current.effectivePress, current.effectiveDoublePress, current.effectiveLongPress]).contains { gesture, action in
            guard !current.inheritedGestures.contains(gesture), case .library(let id) = action else { return false }
            return draft.actionLibrary.first(where: { $0.id == id }) != savedKeymap?.actionLibrary.first(where: { $0.id == id })
        }
    }
    func action(_ index: Int, gesture: AssignmentGesture = .press) -> HostAction? {
        keymap?.resolve(assignedAction(index, gesture: gesture))
    }
    func assignedAction(_ index: Int, gesture: AssignmentGesture = .press) -> HostAction? {
        guard let control = control(index) else { return nil }
        switch gesture {
        case .press: return control.effectivePress
        case .doublePress: return control.effectiveDoublePress
        case .longPress: return control.effectiveLongPress
        }
    }
    func entries(_ index: Int, gesture: AssignmentGesture = .press) -> [KeyEntry]? {
        guard case .keyboard(let entries) = action(index, gesture: gesture) else { return nil }
        return entries
    }
    func actionLabel(_ action: HostAction?) -> String {
        guard let action else { return l("Off") }
        switch action {
        case .momentaryLayer(let id): return "MO(\(id))"
        case .keyboard(let entries): return actionLabel(entries: entries)
        case .application(let target): return lf("Switch to %@", target.name)
        case .macro(let steps): return lf("Macro · %d steps", steps.count)
        case .script(let script): return l(script.language == .shell ? "Shell script" : "AppleScript")
        case .shortcut(let target): return lf("Shortcut · %@", target.name)
        case .combo(let combo): return lf(combo.mode == .sequence ? "Run %d actions one by one" : "Run %d actions at once", combo.items.count)
        case .dictation: return l("Dictation")
        case .editLastDictation: return l("Edit last dictation")
        case .library(let id):
            guard let item = libraryItems.first(where: { $0.id == id }) else { return l("The referenced action was not found. Select another action.") }
            return libraryItemLabel(item)
        }
    }
    func code(_ index: Int, gesture: AssignmentGesture = .press) -> UInt8? {
        guard let values = entries(index, gesture: gesture), values.count == 1, values[0].type == 2 else { return nil }
        return values[0].code
    }
    func label(_ index: Int, gesture: AssignmentGesture = .press) -> String {
        guard canEdit else { return l("Local configuration not ready") }
        return actionLabel(assignedAction(index, gesture: gesture))
    }
    static func actionLabel(_ entries: [KeyEntry]?) -> String {
        guard let entries else { return "Off" }
        let active = entries.filter { $0.code != 0 }
        guard !active.isEmpty else { return "No action" }
        return active.map { KeyCatalog.label($0.code) }.joined(separator: " + ")
    }
    func actionLabel(entries: [KeyEntry]?) -> String {
        guard let entries else { return l("Off") }
        let active = entries.filter { $0.code != 0 }
        guard !active.isEmpty else { return l("No action") }
        guard active.count > 1 else { return keyLabel(active[0].code) }
        // Left modifiers use the familiar shortcut symbols; right modifiers keep their names so the left/right distinction isn't silently lost.
        let modifiers: [(UInt8, String)] = [(0xE0, "⌃"), (0xE1, "⇧"), (0xE2, "⌥"), (0xE3, "⌘")]
        let symbols = modifiers.filter { code, _ in active.contains { $0.type == 2 && $0.code == code } }
            .map(\.1).joined()
        let remaining = active.filter { entry in
            !modifiers.contains { $0.0 == entry.code && entry.type == 2 }
        }.map { keyLabel($0.code) }.joined(separator: " + ")
        return [symbols, remaining].filter { !$0.isEmpty }.joined(separator: " ")
    }
    func extendedLabel(_ index: Int) -> String? {
        guard ControlSlot.isPressable(index), let control = control(index) else { return nil }
        var labels: [String] = []
        if let action = control.effectiveDoublePress { labels.append(lf("Double: %@", actionLabel(action))) }
        if let action = control.effectiveLongPress { labels.append(lf("Long press: %@", actionLabel(action))) }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }
    var fnBehaviorHint: String? {
        guard ControlSlot.isPressable(selected),
              entries(selected, gesture: gesture)?.contains(where: { $0.type == 2 && $0.code == 1 }) == true else { return nil }
        switch actionBehavior() {
        case .tap: return l("Tap Fn once after recognizing the gesture. Continuing to hold does not retrigger it.")
        case .burst: return lf("Tap Fn %d times after recognizing the gesture. The group finishes after physical release.", actionTapCount())
        case .repeatWhileHeld: return repeatHelp
        case .hold: break
        }
        if gesture == .longPress {
            switch longPressBehavior() {
            case .hold: return l("Fn starts holding at the long-press threshold and releases with the physical key.")
            case .tap: return l("Tap Fn once at the long-press threshold. Continuing to hold does not repeat it.")
            case .burst: return lf("Tap Fn %d times after the long-press threshold. Releasing the control still completes the sequence; continuing to hold does not repeat it.", longPressTapCount())
            case .repeatWhileHeld: return repeatHelp
            }
        }
        if gesture == .press, let control = control(selected), control.effectiveDoublePress == nil, control.effectiveLongPress == nil {
            return l("Fn stays held while you hold the physical key and releases with it. You do not need a long-press gesture to hold Fn for an input method.")
        }
        return l("This gesture sends a brief Fn press. To hold Fn, disable double and long press for this control, or assign Fn to a long-press action set to Hold.")
    }
    func isSupported(_ code: UInt8) -> Bool {
        (try? MacKeyEmitter.validate(entries: [KeyEntry(code: code)])) != nil
    }
    private func updateDraft(_ map: HostKeymap) {
        // Editing back to the original value discards the draft; a background snapshot must not clear new edits in its place.
        draft = submitted == nil && map == savedKeymap ? nil : map
        if !layerIDs.contains(selectedLayer) { selectedLayer = 0 }
        notice = nil
    }
    func assign(_ code: UInt8, index: Int? = nil) {
        assign([KeyEntry(code: code)], index: index)
    }
    @discardableResult
    func assign(_ entries: [KeyEntry], index: Int? = nil, gesture: AssignmentGesture? = nil) -> Bool {
        guard !entries.isEmpty else { notice = "A shortcut must contain at least one key."; return false }
        return assignAction(.keyboard(entries), index: index, gesture: gesture)
    }
    @discardableResult
    func assignAction(_ action: HostAction, index: Int? = nil, gesture: AssignmentGesture? = nil) -> Bool {
        let index = index ?? selected
        guard canEdit else { return false }
        do { try action.validate() }
        catch { notice = error.localizedDescription; return false }
        let targetGesture = ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture)
        if case .momentaryLayer = action, ControlSlot.isKnobTurn(index) {
            notice = "Layer switches can be assigned to keys and the knob press, not to knob turns."
            return false
        }
        let entries: [KeyEntry]
        let override: HostAction?
        if case .keyboard(let keys) = action { entries = keys; override = nil }
        else { entries = []; override = action }
        return editControl(index, gesture: targetGesture) { control in
            switch targetGesture {
            case .press:
                control.press = entries
                control.pressAction = override
                if case .momentaryLayer = action {
                    control.pressHooks = nil
                    if control.pressBehavior == .repeatWhileHeld { control.pressBehavior = .hold }
                }
            case .doublePress:
                control.doublePress = override == nil ? entries : nil
                control.doublePressAction = override
                if case .momentaryLayer = action {
                    control.doublePressHooks = nil
                    if control.doublePressBehavior == .repeatWhileHeld { control.doublePressBehavior = .tap }
                }
            case .longPress:
                control.longPress = override == nil ? entries : nil
                control.longPressAction = override
                if case .momentaryLayer = action {
                    control.longPressHooks = nil
                    if control.longPressBehavior == .repeatWhileHeld { control.longPressBehavior = .hold }
                }
            }
        }
    }

    var libraryItems: [NamedHostAction] {
        (keymap?.actionLibrary ?? []).sorted {
            let order = ["macro", "application", "script", "shortcut", "combo", "dictation"]
            let left = order.firstIndex(of: $0.kind) ?? order.count
            let right = order.firstIndex(of: $1.kind) ?? order.count
            return left == right ? $0.slot < $1.slot : left < right
        }
    }
    func libraryItemLabel(_ item: NamedHostAction) -> String {
        LibraryActionKind.prefix(for: item) + "\(item.slot) · \(item.name)"
    }
    func usageCount(_ id: UUID) -> Int {
        let reference = HostAction.library(id)
        let groups = libraryItems.reduce(0) { count, item in
            guard case .combo(let combo) = item.action else { return count }
            return count + combo.items.filter { $0 == reference }.count
        }
        let hooks = allControls.reduce(0) { count, control in
            count + zip(ControlGesture.allCases, [control.pressHooks, control.doublePressHooks, control.longPressHooks])
                .filter { !control.inheritedGestures.contains($0.0) }
                .flatMap { [$0.1?.pre, $0.1?.post] }.filter { $0 == reference }.count
        }
        return groups + hooks + allControls.reduce(0) { count, control in
            count + zip(ControlGesture.allCases, [control.effectivePress, control.effectiveDoublePress, control.effectiveLongPress]).filter { gesture, action in
                guard !control.inheritedGestures.contains(gesture) else { return false }
                if case .library(let reference) = action { return reference == id }
                return false
            }.count
        }
    }
    func canRemoveLibraryAction(_ id: UUID) -> Bool {
        libraryItems.contains(where: { $0.id == id }) && usageCount(id) == 0
    }
    @discardableResult
    func saveLibraryAction(id: UUID?, name: String, action: HostAction) -> UUID? {
        guard canEdit, var map = keymap else { return nil }
        let previous = id.flatMap { id in map.actionLibrary.first { $0.id == id } }
        guard id == nil || previous != nil else { notice = "The referenced action was not found. Select another action."; return nil }
        let kind = NamedHostAction(name: name, slot: 0, action: action).kind
        guard kind != "unsupported" else { notice = "The library cannot store single keys, layer switches, or nested references."; return nil }
        let slot: Int
        if let previous, previous.kind == kind { slot = previous.slot }
        else {
            guard let available = map.actionLibrary.freeSlot(kind: kind, ignoring: id) else {
                notice = Self.fullLibraryNotice; return nil
            }
            slot = available
        }
        let item = NamedHostAction(id: id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                   slot: slot, action: action)
        if let position = map.actionLibrary.firstIndex(where: { $0.id == item.id }) { map.actionLibrary[position] = item }
        else { map.actionLibrary.append(item) }
        do { try map.validate() }
        catch { notice = error.localizedDescription; return nil }
        updateDraft(map)
        return item.id
    }
    static let fullLibraryNotice = "Each action type supports 16 slots (0–15)."
    /// Saves a copy next to the original; assignments keep pointing at the original.
    @discardableResult
    func duplicateLibraryAction(_ id: UUID) -> UUID? {
        guard canEdit, var map = keymap else { return nil }
        guard map.actionLibrary.contains(where: { $0.id == id }) else {
            notice = "The referenced action was not found. Select another action."; return nil
        }
        guard let result = map.actionLibrary.duplicating(id) else { notice = Self.fullLibraryNotice; return nil }
        map.actionLibrary = result.library
        do { try map.validate() }
        catch { notice = error.localizedDescription; return nil }
        updateDraft(map)
        return result.copy.id
    }
    @discardableResult
    func removeLibraryAction(_ id: UUID) -> Bool {
        guard canEdit, var map = keymap, map.actionLibrary.contains(where: { $0.id == id }) else { return false }
        guard usageCount(id) == 0 else {
            notice = "This action is still assigned. Remove its assignments before deleting it."; return false
        }
        map.actionLibrary.removeAll { $0.id == id }
        do { try map.validate() }
        catch { notice = error.localizedDescription; return false }
        updateDraft(map)
        return true
    }
    @discardableResult
    func assignLibraryAction(_ id: UUID) -> Bool {
        assignAction(.library(id))
    }
    func actionBehavior(index: Int? = nil, gesture: AssignmentGesture? = nil) -> LongPressBehavior {
        let index = index ?? selected
        guard let control = control(index) else { return .tap }
        let gesture = ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture)
        switch gesture {
        case .press: return ControlSlot.isKnobTurn(index) && control.pressBehavior == .hold ? .tap : control.pressBehavior
        case .doublePress: return control.doublePressBehavior
        case .longPress: return control.longPressBehavior
        }
    }
    func actionTapCount(index: Int? = nil, gesture: AssignmentGesture? = nil) -> Int {
        let index = index ?? selected
        guard let control = control(index) else { return 2 }
        switch ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture) {
        case .press: return control.pressTapCount
        case .doublePress: return control.doublePressTapCount
        case .longPress: return control.longPressTapCount
        }
    }
    var availableActionBehaviors: [LongPressBehavior] {
        let follows = ControlSlot.isPressable(selected) && gesture != .doublePress
        if entries(selected, gesture: ControlSlot.isKnobTurn(selected) ? .press : gesture) != nil {
            return follows ? [.hold, .tap, .burst, .repeatWhileHeld] : ControlSlot.isPressable(selected) ? [.tap, .burst, .repeatWhileHeld] : [.tap, .burst]
        }
        return canRepeatAction(selected, gesture: gesture) ? [.tap, .repeatWhileHeld] : []
    }
    /// Non-key actions only offer "run once" and "repeat while held"; dictation and layer switching have built-in hold behavior.
    func canRepeatAction(_ index: Int, gesture: AssignmentGesture) -> Bool {
        switch action(index, gesture: gesture) {
        case .application, .macro, .script, .shortcut, .combo: return ControlSlot.isPressable(index)
        case .keyboard, .library, .momentaryLayer, .dictation, .editLastDictation, nil: return false
        }
    }
    func actionBehaviorLabel(index: Int? = nil, gesture: AssignmentGesture? = nil) -> String {
        switch actionBehavior(index: index, gesture: gesture) {
        case .hold: return l("Hold")
        case .tap: return l("Tap Once")
        case .burst: return lf("Tap %d times", actionTapCount(index: index, gesture: gesture))
        case .repeatWhileHeld: return l("Auto-repeat")
        }
    }
    private var repeatHelp: String {
        gesture == .longPress ? "Repeats while held and stops on release."
            : "Repeats until the same gesture is made again."
    }
    /// How a gesture with no output modes starts and stops.
    /// Ways to transcribe a kept recording again.
    var transcriptionChoices: [(name: String, preset: DictationPreset)] {
        (draft?.actionLibrary ?? []).compactMap { entry in
            guard case .dictation(let preset) = entry.action else { return nil }
            return (entry.name, preset)
        }
    }
    /// Speech models for meetings: the dictation actions' models and the local ones, never with cleanup.
    /// Every way to transcribe a meeting: the user's own presets, models on this Mac, and each cloud provider with a saved key.
    var meetingChoiceGroups: [(title: String, choices: [(name: String, preset: DictationPreset)])] {
        var presets: [(name: String, preset: DictationPreset)] = (device.hostKeymap?.actionLibrary ?? []).compactMap { entry in
            guard case .dictation(var preset) = entry.action else { return nil }
            preset.textProvider = nil
            return (entry.name + " · " + preset.speechModel, preset)
        }
        var local = localTranscriptionChoices
        if !local.contains(where: { $0.preset == MeetingCenter.defaultPreset }) {
            local.insert((LocalModels.find(MeetingCenter.defaultPreset.speechModel)?.name ?? "Local", MeetingCenter.defaultPreset), at: 0)
        }
        presets.removeAll { preset in local.contains { $0.preset == preset.preset } }
        var groups: [(title: String, choices: [(name: String, preset: DictationPreset)])] = []
        if !presets.isEmpty { groups.append(("Your presets", presets)) }
        groups.append(("On this Mac", local))
        for provider in Self.meetingProviders where !(cloudSpeechModels[provider] ?? []).isEmpty {
            let choices = cloudSpeechModels[provider]!.map { id in
                (id, DictationPreset(speechProvider: provider, speechModel: id, textProvider: nil))
            }
            groups.append((DictationEditor.providerName(provider), choices))
        }
        return groups
    }
    var meetingChoices: [(name: String, preset: DictationPreset)] {
        meetingChoiceGroups.flatMap { group in
            group.choices.map { choice in
                group.title == "Your presets" || group.title == "On this Mac" ? choice : (group.title + " · " + choice.name, choice.preset)
            }
        }
    }
    static let meetingProviders: [VoiceProvider] = [.openAI, .elevenLabs, .google, .deepgram, .groq, .mistral]
    /// Batch speech models of each provider with a saved key; live models need a microphone stream, so meetings skip them.
    @Published private(set) var cloudSpeechModels: [VoiceProvider: [String]] = [:]
    func loadCloudSpeechModels() {
        guard !demo else { return }
        let voice = voice
        for provider in Self.meetingProviders where voice.hasKey(provider, "") {
            Task {
                let all = (try? await voice.models(provider, .speech, "")) ?? [VoiceModelCatalog.suggestedSpeechModel(provider)]
                let batch = all.filter { !VoiceModelCatalog.isLive($0) && (provider != .google || VoiceModelCatalog.isDedicated($0)) }
                cloudSpeechModels[provider] = batch.isEmpty ? [VoiceModelCatalog.suggestedSpeechModel(provider)] : batch
            }
        }
    }
    var localTranscriptionChoices: [(name: String, preset: DictationPreset)] {
        var result = LocalModels.speech.filter { localModels.state($0.id) == .ready }.map { ($0.name, $0.id) }
        if AppleSpeech.isAvailable { result.insert(("Apple Speech", LocalModels.apple), at: 0) }
        return result.map { ($0.0, DictationPreset(speechProvider: .local, speechModel: $0.1, textProvider: nil)) }
    }

    func transcribeAgain(_ id: UUID, preset: DictationPreset) {
        guard !transcribing.contains(id), let audio = history.audio(id) else { return }
        transcribing.insert(id)
        let history = history
        voice.transcribeAgain(audio, id, fixes.apply(preset), DictationObserver(onResult: { [weak self] result in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                history.replace(result)
                self?.transcribing.remove(result.id)
            } }
        }))
    }
    /// Transcribes a kept recording again as a new transcript, keeping the old one.
    func transcribeVersion(_ id: UUID, preset: DictationPreset) {
        guard !transcribing.contains(id), let audio = history.audio(id) else { return }
        transcribing.insert(id)
        let history = history
        voice.transcribeAgain(audio, UUID(), fixes.apply(preset), DictationObserver(onResult: { [weak self] result in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                history.addVersion(result, of: id, audio: audio)
                self?.transcribing.remove(id)
            } }
        }))
    }
    /// The dictations that need a local model.
    func dictations(using local: LocalModel) -> [String] {
        (draft?.actionLibrary ?? []).compactMap { entry in
            guard case .dictation(let preset) = entry.action,
                  (preset.speechProvider == .local && preset.speechModel == local.id)
                    || (preset.textProvider == .local && preset.textModel == local.id) else { return nil }
            return entry.name
        }
    }
    var toggleHint: String? {
        let current = keymap?.resolve(action(selected, gesture: ControlSlot.isKnobTurn(selected) ? .press : gesture))
        if activeStage == .main, case .momentaryLayer? = current {
            switch gesture {
            case .press: return "Click: the next action uses this layer. Hold: while held"
            case .doublePress: return "Double-click: the next action uses this layer"
            case .longPress: return "While held"
            }
        }
        guard activeStage == .main, case .dictation? = current else { return nil }
        if ControlSlot.isKnobTurn(selected) { return "Turn to start, turn again to stop" }
        switch gesture {
        case .press: return "Click to start, click again to stop"
        case .doublePress: return "Double-click to start, double-click again to stop"
        case .longPress: return "Hold to talk, release to stop"
        }
    }
    var actionBehaviorHelp: String {
        switch actionBehavior() {
        case .hold:
            if gesture == .longPress && ControlSlot.isPressable(selected) { return l("Hold the action after the long-press threshold, then release it when the control is released.") }
            return l("With only a primary action, hold until physical release. With double or long press configured, tap once after recognizing a single press.")
        case .tap: return l("Tap once after recognizing the gesture. Output count is independent of single, double, or long press.")
        case .burst: return lf("Tap %d times after recognizing the gesture. The group finishes after release; the count applies only to this action.", actionTapCount())
        case .repeatWhileHeld: return repeatHelp
        }
    }
    @discardableResult
    func setActionBehavior(_ behavior: LongPressBehavior, index: Int? = nil, gesture: AssignmentGesture? = nil) -> Bool {
        let index = index ?? selected
        let gesture = ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture)
        let follows = ControlSlot.isPressable(index) && gesture != .doublePress
        if entries(index, gesture: gesture) != nil {
            guard follows || (behavior != .hold && (behavior != .repeatWhileHeld || ControlSlot.isPressable(index))) else { return false }
        } else {
            guard canRepeatAction(index, gesture: gesture), behavior == .tap || behavior == .repeatWhileHeld else { return false }
        }
        return editControl(index, gesture: gesture) { control in
            switch gesture {
            case .press: control.pressBehavior = behavior
            case .doublePress: control.doublePressBehavior = behavior
            case .longPress: control.longPressBehavior = behavior
            }
        }
    }
    @discardableResult
    func setActionTapCount(_ count: Int, index: Int? = nil, gesture: AssignmentGesture? = nil) -> Bool {
        let index = index ?? selected
        let gesture = ControlSlot.isKnobTurn(index) ? AssignmentGesture.press : (gesture ?? self.gesture)
        guard entries(index, gesture: gesture) != nil else { return false }
        return editControl(index, gesture: gesture) { control in
            switch gesture {
            case .press: control.pressTapCount = count
            case .doublePress: control.doublePressTapCount = count
            case .longPress: control.longPressTapCount = count
            }
        }
    }
    func longPressBehavior(index: Int? = nil) -> LongPressBehavior {
        control(index ?? selected)?.longPressBehavior ?? .hold
    }
    func longPressTapCount(index: Int? = nil) -> Int {
        control(index ?? selected)?.longPressTapCount ?? 2
    }
    func longPressBehaviorLabel(index: Int? = nil) -> String {
        switch longPressBehavior(index: index) {
        case .hold: return l("Hold")
        case .tap: return l("Tap Once")
        case .burst: return lf("Tap %d times", longPressTapCount(index: index))
        case .repeatWhileHeld: return l("Auto-repeat")
        }
    }
    var longPressBehaviorHelp: String {
        switch longPressBehavior() {
        case .hold: return l("Hold the action after the long-press threshold, then release it when the control is released.")
        case .tap: return l("Tap once at the long-press threshold. Continuing to hold does not repeat it.")
        case .burst: return lf("Tap %d times after the long-press threshold. Releasing the control still completes the sequence; continuing to hold does not repeat it.", longPressTapCount())
        case .repeatWhileHeld: return repeatHelp
        }
    }
    @discardableResult
    func setLongPressTapCount(_ count: Int, index: Int? = nil) -> Bool {
        let index = index ?? selected
        guard ControlSlot.isPressable(index) else { return false }
        return editControl(index, gesture: .longPress) { $0.longPressTapCount = count }
    }
    @discardableResult
    func setLongPressBehavior(_ behavior: LongPressBehavior, index: Int? = nil) -> Bool {
        let index = index ?? selected
        guard ControlSlot.isPressable(index) else { return false }
        return editControl(index, gesture: .longPress) { $0.longPressBehavior = behavior }
    }
    func disableGesture() {
        guard ControlSlot.isPressable(selected), gesture != .press else { return }
        editControl(selected) { control in
            if gesture == .doublePress {
                control.doublePress = nil; control.doublePressAction = nil
            } else {
                control.longPress = nil; control.longPressAction = nil
            }
        }
    }
    // MARK: Keyboard triggers

    var keyboardTriggers: [KeyboardTrigger] { (keymap?.keyboardTriggers ?? []).sorted { $0.index < $1.index } }
    /// The gesture editor and palette have a control to edit: always on the Vibe Key, only a selected trigger on the keyboard.
    var hasSelectedControl: Bool {
        inputDevice == .vibeKey || (ControlSlot.isKeyboardTrigger(selected) && keymap?.keyboardTrigger(index: selected) != nil)
    }
    var isLoneModifierSelected: Bool { keymap?.isLoneModifierTrigger(selected) == true }
    var keyboardTriggersActive: Bool { device.fn.keyboardActive }

    /// Adds a trigger with no actions yet at the lowest free index and selects it.
    @discardableResult
    func addKeyboardTrigger(_ chord: KeyChord) -> Bool {
        guard canEdit, var map = keymap else { return false }
        guard chord.isValid else { notice = TriggerRecordingError.notAllowed.localizedDescription; return false }
        if let existing = map.keyboardTriggers.first(where: { $0.chord.collides(with: chord) }) {
            setNotice("%@ already uses this key combination.", existing.title)
            return false
        }
        guard let index = map.nextKeyboardTriggerIndex else {
            notice = HostKeymapError.tooManyKeyboardTriggers.localizedDescription; return false
        }
        map.addKeyboardTrigger(KeyboardTrigger(index: index, chord: chord))
        guard commitTriggerEdit(map) else { return false }
        selected = index
        return true
    }

    /// An empty name falls back to the chord label.
    @discardableResult
    func renameKeyboardTrigger(_ index: Int, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return editKeyboardTrigger(index) { $0.name = name.isEmpty ? nil : name }
    }

    /// Gives a trigger a new key combination and keeps its actions.
    @discardableResult
    func rerecordKeyboardTrigger(_ index: Int, chord: KeyChord) -> Bool {
        guard chord.isValid else { notice = TriggerRecordingError.notAllowed.localizedDescription; return false }
        if let existing = keymap?.keyboardTriggers.first(where: { $0.index != index && $0.chord.collides(with: chord) }) {
            setNotice("%@ already uses this key combination.", existing.title)
            return false
        }
        return editKeyboardTrigger(index) { $0.chord = chord }
    }

    /// Removes a trigger with its actions on every layer, then selects a neighbouring trigger.
    @discardableResult
    func removeKeyboardTrigger(_ index: Int) -> Bool {
        guard canEdit, var map = keymap, map.keyboardTrigger(index: index) != nil else { return false }
        map.removeKeyboardTrigger(index: index)
        guard commitTriggerEdit(map) else { return false }
        if selected == index {
            let remaining = keyboardTriggers.map(\.index)
            if let next = remaining.first(where: { $0 > index }) ?? remaining.last { selected = next }
        }
        return true
    }

    /// Recording turns the keyboard tap off, so the chord being recorded reaches this window instead of a trigger.
    func setKeyboardRecording(_ recording: Bool) { service.setKeyboardRecording(recording) }

    private func editKeyboardTrigger(_ index: Int, _ edit: (inout KeyboardTrigger) -> Void) -> Bool {
        guard canEdit, var map = keymap,
              let position = map.keyboardTriggers.firstIndex(where: { $0.index == index }) else { return false }
        edit(&map.keyboardTriggers[position])
        return commitTriggerEdit(map)
    }

    private func commitTriggerEdit(_ map: HostKeymap) -> Bool {
        do { try map.validate() }
        catch { notice = error.localizedDescription; return false }
        updateDraft(map)
        return true
    }

    // MARK: App profiles

    /// Profiles change only without unsaved edits, so an edit never moves to another profile.
    var canChangeProfiles: Bool { !hasDraft && !applying && canEdit }

    func editProfile(_ id: UUID?) {
        guard canChangeProfiles || id == editingProfile else { return }
        editingProfile = id
        selectedLayer = 0
    }

    /// A new profile starts as a copy of the one being edited and is opened in the editor.
    func duplicateProfile() {
        guard canChangeProfiles, let keymap = savedKeymap ?? (editingDefault ? .defaultKeymap : nil) else { return }
        let source = editingProfile.flatMap { id in device.appProfiles.first { $0.id == id }?.name } ?? "Default"
        let copy = AppProfile(name: source + " copy", keymap: keymap)
        saveProfiles(device.appProfiles + [copy])
        editingProfile = copy.id
        selectedLayer = 0
    }

    func renameProfile(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        saveProfiles(device.appProfiles.map { var p = $0; if p.id == id { p.name = name }; return p })
    }

    func deleteProfile(_ id: UUID) {
        guard canChangeProfiles || editingProfile != id else { return }
        if editingProfile == id { editingProfile = nil; draft = nil }
        saveProfiles(device.appProfiles.filter { $0.id != id })
    }

    /// An app moves to this profile from any other profile.
    func addApp(_ app: ProfileApp, to id: UUID) {
        saveProfiles(device.appProfiles.map { profile in
            var profile = profile
            profile.apps.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
            if profile.id == id { profile.apps.append(app) }
            return profile
        })
    }

    func removeApp(_ bundleIdentifier: String, from id: UUID) {
        saveProfiles(device.appProfiles.map { var p = $0; if p.id == id { p.apps.removeAll { $0.bundleIdentifier == bundleIdentifier } }; return p })
    }

    func profileName(_ id: UUID?) -> String {
        id.flatMap { id in device.appProfiles.first { $0.id == id }?.name } ?? "Default"
    }

    private func saveProfiles(_ profiles: [AppProfile]) {
        do { try AppProfiles.validate(profiles) } catch { notice = error.localizedDescription; return }
        let id = UUID()
        profilesRequestID = id
        service.applyAppProfiles(profiles, requestID: id)
    }

    /// Pausing stops whatever the controls started and ignores them until resumed.
    func setPaused(_ paused: Bool) { service.setPaused(paused) }

    /// The app in front picks the profile on the device.
    func frontmostApplicationChanged(_ bundleIdentifier: String?) { service.setFrontmostApplication(bundleIdentifier) }

    func setOnAir(_ on: Bool) {
        guard !demo, on != onAir else { return }
        onAir = on
        defaults.set(on, forKey: "localModelsOnAir")
        onAirPresets = nil
        if on { holdLocalModels() } else {
            onAirTask?.cancel()
            LocalModelsOnAir.release()
            onAirState = .off
        }
    }

    /// Loads again only when the saved actions name other models.
    private func holdLocalModels() {
        guard let keymap = device.hostKeymap else { return }
        let presets = (keymap.dictationPresets + device.appProfiles.flatMap(\.keymap.dictationPresets)).filter { $0.speechProvider == .local || $0.textProvider == .local }
        guard presets != onAirPresets else { return }
        onAirPresets = presets
        onAirTask?.cancel()
        guard !presets.isEmpty else { LocalModelsOnAir.release(); onAirState = .nothingLocal; return }
        onAirState = .loading
        onAirTask = Task { [weak self] in
            do {
                let names = try await LocalModelsOnAir.hold(presets)
                guard !Task.isCancelled else { return }
                self?.onAirState = names.isEmpty ? .nothingLocal : .ready(names)
            } catch {
                guard !Task.isCancelled else { return }
                self?.onAirState = .failed(error.localizedDescription)
            }
        }
    }

    func discard() { draft = nil; selectedLayer = 0; notice = nil }
    func apply() {
        guard canEdit, hasDraft, !device.busy, !applying, let configuration = keymap else { return }
        do { try configuration.validate() } catch { notice = error.localizedDescription; return }
        submitted = configuration
        let requestID = UUID()
        submittedID = requestID
        submittedProfile = editingProfile
        if let profile = editingProfile {
            service.applyAppProfiles(device.appProfiles.map { $0.id == profile ? AppProfile(id: $0.id, name: $0.name, apps: $0.apps, keymap: configuration) : $0 },
                                     requestID: requestID)
        } else { service.applyHostKeymap(configuration, requestID: requestID) }
    }
    func receive(_ snapshot: DeviceSnapshot) {
        let wasOnline = online
        device = snapshot
        layers.update(LayerStatus.make(snapshot.fn.activeLayers, keymap: snapshot.activeKeymap) { actionLabel($0) })
        if let id = profilesRequestID, let result = snapshot.hostSaveResult, result.requestID == id {
            profilesRequestID = nil
            if let error = result.error { notice = error }
        }
        // A new profile exists once its save is done; a failed save or a removed profile goes back to the default.
        if let profile = editingProfile, profilesRequestID == nil, submitted == nil, !snapshot.appProfiles.contains(where: { $0.id == profile }) {
            editingProfile = nil
            draft = nil
        }
        if onAir { holdLocalModels() }
        if page == 2 && !wasOnline && online && lightingDraft == nil { lightingReadPending = true }
        if lightingReading {
            if snapshot.busy { lightingReadBecameBusy = true }
            if lightingReadBecameBusy && !snapshot.busy {
                lightingReading = false
                lightingFeedbackDismissed = false
            }
        }
        if let id = lightingSubmittedID, let result = snapshot.lightingResult, result.requestID == id {
            if result.error == nil && snapshot.effectiveLighting == lightingDraft {
                lightingDraft = nil
                lightingExpected = nil
                lightingKnobBrightnessEdited = false
            } else {
                if let actual = snapshot.effectiveLighting { lightingExpected = actual }
            }
            lightingFeedbackDismissed = false
            lightingSubmittedID = nil
        }
        if !online {
            lightingKnobBrightnessEdited = false
            lightingDraft = nil
            lightingExpected = nil
            lightingReading = false
            lightingReadBecameBusy = false
        }
        readLightingIfNeeded()
        if !needsPermissionSetup { permissionMessage = nil }
        if let saving = submitted, let result = snapshot.hostSaveResult,
           result.requestID == submittedID {
            submitted = nil
            submittedID = nil
            if result.error == nil && Self.saved(submittedProfile, in: snapshot) == saving {
                // Editing can continue while saving; only clear the draft that was committed successfully.
                if draft == saving { draft = nil }
                notice = draft == nil ? "Keys saved to this Mac." : "The submitted configuration was saved. Later edits remain in your draft."
            } else { setNotice("Saving did not complete. Your draft was preserved. %@", result.error ?? "Please try again.") }
        }
        if !layerIDs.contains(selectedLayer) { selectedLayer = 0 }
        didChange?()
    }
    func saveProfile(name: String) {
        guard canEdit, let keymap else { notice = "The local configuration is not ready."; return }
        let profile = HostProfile(name: name.trimmingCharacters(in: .whitespacesAndNewlines), keymap: keymap)
        do { try profile.validate(); profiles.append(profile); persistProfiles(); notice = demo ? "Demo profile saved. It will be cleared when you quit." : "Profile saved on this Mac." }
        catch { notice = error.localizedDescription }
    }
    func loadProfile(_ profile: HostProfile) {
        do {
            try profile.validate()
            updateDraft(profile.keymap)
            notice = "Profile loaded into the draft. Save it to this Mac to activate it. Device keys will not be changed."
        } catch { notice = error.localizedDescription }
    }
    func loadDefaults() {
        loadProfile(HostProfile(name: "Default Keys", keymap: .defaultKeymap))
    }
    func importDeviceBindings() {
        guard online, !device.busy, device.keys.count == 6 else {
            notice = "Connect the device and read all its keys before importing."; return
        }
        // The device keymap is only an optional source; a failed import must not overwrite the current local config or draft.
        for binding in device.keys {
            do { try MacKeyEmitter.validate(entries: binding.entries) }
            catch {
                let name = KeyCatalog.controlNames.indices.contains(binding.index)
                    ? KeyCatalog.controlNames[binding.index] : "Unknown Control"
                setNotice("Could not import the device action for %@: %@ The local configuration and draft remain unchanged.", name, error.localizedDescription)
                return
            }
        }
        do {
            let map = try HostKeymap.fromDeviceBindings(device.keys)
            loadProfile(HostProfile(name: "Device Keys", keymap: map))
        } catch { setNotice("Could not import device keys: %@", error.localizedDescription) }
    }
    func profileSummary(_ profile: HostProfile) -> String {
        profile.keymap.controls.sorted { $0.index < $1.index }.map { control in
            let textAction = control.effectivePress
            let primaryLabel: String
            if case .library(let id) = textAction, let item = profile.keymap.actionLibrary.first(where: { $0.id == id }) {
                primaryLabel = libraryItemLabel(item)
            } else { primaryLabel = actionLabel(textAction) }
            var text = primaryLabel
            if control.effectiveDoublePress != nil { text += " / " + gestureTitle(.doublePress) }
            if control.effectiveLongPress != nil { text += " / " + gestureTitle(.longPress) }
            return text
        }.joined(separator: " · ")
    }
    func removeProfile(_ id: UUID) { profiles.removeAll { $0.id == id }; persistProfiles() }
    private func preserveProfileSource(_ data: Data) {
        // Keep the full original bytes separately so later saves or config deletions don't overwrite the recovery copy of failed entries.
        let key = "nativeHostProfilesRecoveryBackups"
        var backups = defaults.array(forKey: key) as? [Data] ?? []
        if !backups.contains(data) { backups.append(data); defaults.set(backups, forKey: key) }
    }
    private func persistProfiles() {
        if !demo, let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: "nativeHostProfiles") }
    }
    func exportProfile() {
        guard canEdit, let keymap else { notice = "Initialize the local configuration first."; return }
        let profile = HostProfile(name: "Vibe Key", keymap: keymap)
        do { try profile.validate() } catch { notice = error.localizedDescription; return }
        let timestamp = DateFormatter()
        timestamp.locale = Locale(identifier: "en_US_POSIX")
        timestamp.calendar = Calendar(identifier: .gregorian)
        timestamp.timeZone = .current
        timestamp.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "vibe-key-\(timestamp.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.title = l("Export Profile"); panel.prompt = l("Export"); panel.nameFieldLabel = l("File name:")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(profile).write(to: url, options: .atomic)
        } catch { notice = error.localizedDescription }
    }
    func importProfile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        panel.title = l("Import Profile"); panel.prompt = l("Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= HostKeymap.maximumJSONBytes else {
                notice = "Profile files must not exceed 256 KiB."; return
            }
            let information = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard information.isRegularFile == true else { notice = "Select a regular JSON profile file."; return }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: HostKeymap.maximumJSONBytes + 1) ?? Data()
            guard data.count <= HostKeymap.maximumJSONBytes else { notice = "Profile files must not exceed 256 KiB."; return }
            var profile = try HostProfile.decode(data: data)
            try profile.validate()
            // Don't trust approval flags from the file; show each item and let the user decide.
            let executable = profile.keymap.executableActions
            profile.keymap = profile.keymap.settingApproval(false)
            if !executable.isEmpty {
                switch confirmExecutables(executable) {
                case .alertFirstButtonReturn: break
                case .alertSecondButtonReturn: profile.keymap = profile.keymap.settingApproval(true)
                default: return
                }
            }
            loadProfile(profile)
        } catch { setNotice("Import failed: %@", error.localizedDescription) }
    }
    static func executableSummary(_ action: HostAction) -> [String] {
        switch action {
        case .script(let script): return [(script.language == .shell ? "Shell:\n" : "AppleScript:\n") + script.source]
        case .shortcut(let target): return ["Shortcut: " + target.name]
        case .combo(let combo): return combo.items.flatMap(executableSummary)
        default: return []
        }
    }
    /// The default button is "import but disable"; approval must be chosen explicitly.
    private func confirmExecutables(_ actions: [HostAction]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l("This profile contains scripts or shortcuts")
        alert.informativeText = l("They run on this Mac as you. Check the contents first. Disabled items can be approved later by editing and saving them.")
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.string = actions.flatMap(Self.executableSummary).joined(separator: "\n\n")
        let scroll = NSScrollView(frame: text.frame)
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        alert.accessoryView = scroll
        alert.addButton(withTitle: l("Import disabled"))
        alert.addButton(withTitle: l("Approve and import"))
        alert.addButton(withTitle: l("Cancel"))
        return alert.runModal()
    }
}
