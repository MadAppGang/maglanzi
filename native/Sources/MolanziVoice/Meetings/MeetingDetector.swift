import AppKit
import Foundation

/// Whether the app a meeting started in still takes part, as far as this Mac can tell.
public struct MeetingPresence: Equatable, Sendable {
    /// nil when it cannot be told apart from Molanzi's own recording.
    public var usesMicrophone: Bool?
    public var isRunning: Bool
    /// Another app that hosts calls and uses the microphone right now.
    public var otherCall: MeetingApp?

    public init(usesMicrophone: Bool?, isRunning: Bool, otherCall: MeetingApp? = nil) {
        self.usesMicrophone = usesMicrophone
        self.isRunning = isRunning
        self.otherCall = otherCall
    }
}

/// Notices another app starting to use the microphone and offers to record the meeting.
/// It never records by itself: the app shows `offer` and calls `accept`, `dismiss` or `ignore`.
@MainActor
public final class MeetingDetector: ObservableObject {
    /// The app the user is asked about right now.
    @Published public private(set) var offer: MeetingApp?
    /// Apps that use the microphone right now, without Molanzi.
    @Published public private(set) var microphoneApps: [MeetingApp] = []
    /// Apps the user never wants an offer for, by id.
    @Published public private(set) var ignoredApps: [MeetingApp] = []
    @Published public private(set) var isRunning = false
    /// The apps that get an offer when they start using the microphone.
    @Published public private(set) var listenedApps: [MeetingApp] = []
    /// Apps seen using the microphone that get no offer, newest first.
    @Published public private(set) var recentApps: [MeetingApp] = []
    /// Called when a new offer appears.
    public var onOffer: ((MeetingApp) -> Void)?

    private static let ignoredKey = "meetingIgnoredApps"
    private static let listenedKey = "meetingListenedApps"
    private static let seenKey = "meetingSeenApps"
    static let recentLimit = 10
    private static let seenLimit = 30

    /// Apps that host calls, offered by default.
    public static let suggestedApps: [MeetingApp] = [
        MeetingApp(id: "us.zoom.xos", name: "Zoom"),
        MeetingApp(id: "com.microsoft.teams2", name: "Microsoft Teams"),
        MeetingApp(id: "com.microsoft.teams", name: "Microsoft Teams (classic)"),
        MeetingApp(id: "Cisco-Systems.Spark", name: "Webex"),
        MeetingApp(id: "com.cisco.webexmeetingsapp", name: "Webex Meetings"),
        MeetingApp(id: "com.apple.FaceTime", name: "FaceTime"),
        MeetingApp(id: "com.tinyspeck.slackmacgap", name: "Slack"),
        MeetingApp(id: "com.hnc.Discord", name: "Discord"),
        MeetingApp(id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
        MeetingApp(id: "ru.keepcoder.Telegram", name: "Telegram"),
        MeetingApp(id: "com.google.Chrome", name: "Google Chrome"),
        MeetingApp(id: "com.apple.Safari", name: "Safari"),
        MeetingApp(id: "company.thebrowser.Browser", name: "Arc"),
        MeetingApp(id: "company.thebrowser.dia", name: "Dia"),
        MeetingApp(id: "com.microsoft.edgemac", name: "Microsoft Edge"),
        MeetingApp(id: "org.mozilla.firefox", name: "Firefox"),
        MeetingApp(id: "com.brave.Browser", name: "Brave")
    ]
    private var seenApps: [MeetingApp] = []
    private let defaults: UserDefaults
    private var machine: MeetingDetectionMachine
    private let monitor = MicrophoneActivityMonitor()
    private var timer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var perProcess = true
    private var deviceRunning = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = (defaults.dictionary(forKey: Self.ignoredKey) as? [String: String]) ?? [:]
        ignoredApps = stored.map { MeetingApp(id: $0.key, name: $0.value) }.sorted { $0.name < $1.name }
        // Apps the user ignored before the list existed stay off.
        let listened = Self.apps(defaults, Self.listenedKey) ?? Self.suggestedApps.filter { stored[$0.id] == nil || !$0.canBeIgnored }
        listenedApps = listened
        seenApps = Self.apps(defaults, Self.seenKey) ?? []
        machine = MeetingDetectionMachine(ignored: Set(stored.keys), listened: Set(listened.map(\.id)))
        updateRecent()
    }

    /// Turns offers for an app on or off.
    public func setListening(_ app: MeetingApp, _ on: Bool) {
        if on {
            guard !listenedApps.contains(where: { $0.id == app.id }) else { return }
            listenedApps.append(app)
            if ignoredApps.contains(where: { $0.id == app.id }) {
                send(.unignore(app.id))
                ignoredApps.removeAll { $0.id == app.id }
                saveIgnored()
            }
        } else {
            guard listenedApps.contains(where: { $0.id == app.id }) else { return }
            listenedApps.removeAll { $0.id == app.id }
            if !seenApps.contains(where: { $0.id == app.id }) { seenApps.append(app) }
        }
        saveListened()
        send(.listen(Set(listenedApps.map(\.id))))
        updateRecent()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        monitor.onChange = { [weak self] activity in MainActor.assumeIsolated { self?.received(activity) } }
        monitor.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.meetingAppsChanged() }
            })
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.send(.tick) } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        monitor.stop()
        monitor.onChange = nil
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers = []
        timer?.invalidate()
        timer = nil
        send(.microphoneApps([]))
    }

    /// Molanzi dictates or records a meeting; no offer appears meanwhile.
    public func setOwnRecording(_ active: Bool) { send(.ownRecording(active)) }

    /// The user starts recording, from the offer or on their own. No other offer for this call.
    public func accept() { send(.handled) }

    /// No offer for the next few minutes.
    public func dismiss() { send(.dismissed) }

    /// No offer for this app again: it leaves the listened apps. Browsers cannot be ignored.
    public func ignore(_ app: MeetingApp) {
        guard app.canBeIgnored else { return }
        send(.ignore(app))
        if !ignoredApps.contains(app) { ignoredApps = (ignoredApps + [app]).sorted { $0.name < $1.name } }
        saveIgnored()
        setListening(app, false)
    }

    public func unignore(_ id: String) {
        let app = ignoredApps.first { $0.id == id }
        send(.unignore(id))
        ignoredApps.removeAll { $0.id == id }
        saveIgnored()
        if let app { setListening(app, true) }
    }

    public func presence(of app: MeetingApp?) -> MeetingPresence {
        guard let app else { return MeetingPresence(usesMicrophone: nil, isRunning: true) }
        let running = NSWorkspace.shared.runningApplications.contains { Self.app(of: $0)?.id == app.id }
        return MeetingPresence(usesMicrophone: perProcess ? microphoneApps.contains { $0.id == app.id } : nil, isRunning: running,
                               otherCall: perProcess ? callApp(except: app.id) : nil)
    }

    /// The app that seems to host a call right now: one the user wants offers for, using the microphone.
    public func callApp(except id: String? = nil) -> MeetingApp? {
        microphoneApps.first { app in app.id != id && listenedApps.contains { $0.id == app.id } }
    }

    private func send(_ input: MeetingDetectionMachine.Input) {
        let outputs = machine.handle(input, at: Date())
        if offer != machine.offered { offer = machine.offered }
        if microphoneApps != machine.activeApps {
            microphoneApps = machine.activeApps
            noticed(microphoneApps)
        }
        for case .offer(let app) in outputs { onOffer?(app) }
    }

    private func received(_ activity: MicrophoneActivity) {
        switch activity {
        case .processes(let processes):
            perProcess = true
            send(.microphoneApps(processes.compactMap(Self.app(of:))))
        case .deviceRunning(let running):
            perProcess = false
            deviceRunning = running
            meetingAppsChanged()
        }
    }

    /// Without per-process information a busy microphone counts only while a known meeting app runs.
    private func meetingAppsChanged() {
        guard !perProcess else { return }
        let apps = NSWorkspace.shared.runningApplications.compactMap(Self.app(of:)).filter { app in
            MeetingApp.meetingApps.contains(app.id) && listenedApps.contains { $0.id == app.id }
        }
        send(.microphoneApps(deviceRunning ? apps : []))
    }

    /// Remembers apps that use the microphone, so the user can choose to get offers for them.
    func noticed(_ apps: [MeetingApp]) {
        guard !apps.isEmpty else { return }
        let fresh = apps.filter { app in !listenedApps.contains { $0.id == app.id } }
        guard !fresh.isEmpty else { return }
        seenApps.removeAll { app in fresh.contains { $0.id == app.id } }
        seenApps = Array((fresh + seenApps).prefix(Self.seenLimit))
        defaults.set(Self.encode(seenApps), forKey: Self.seenKey)
        updateRecent()
    }

    private func updateRecent() {
        let recent = Array(seenApps.filter { app in !listenedApps.contains { $0.id == app.id } }.prefix(Self.recentLimit))
        if recent != recentApps { recentApps = recent }
    }

    private func saveListened() {
        defaults.set(Self.encode(listenedApps), forKey: Self.listenedKey)
        defaults.set(Self.encode(seenApps), forKey: Self.seenKey)
    }

    private static func encode(_ apps: [MeetingApp]) -> [[String: String]] { apps.map { ["id": $0.id, "name": $0.name] } }

    private static func apps(_ defaults: UserDefaults, _ key: String) -> [MeetingApp]? {
        guard let stored = defaults.array(forKey: key) as? [[String: String]] else { return nil }
        return stored.compactMap { entry in entry["id"].map { MeetingApp(id: $0, name: entry["name"] ?? $0) } }
    }

    private func saveIgnored() {
        defaults.set(Dictionary(ignoredApps.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }), forKey: Self.ignoredKey)
    }

    // MARK: Resolving processes

    private static func app(of process: MicrophoneProcess) -> MeetingApp? {
        guard process.pid != getpid(), !MeetingApp.systemListeners.contains(process.bundleID ?? "") else { return nil }
        let running = NSRunningApplication(processIdentifier: process.pid)
        let path = running?.bundleURL?.path ?? running?.executableURL?.path ?? processPath(process.pid)
        let app = path.flatMap(app(atPath:))
            ?? (running?.bundleIdentifier ?? process.bundleID).map { MeetingApp(id: $0, name: running?.localizedName ?? $0) }
        guard let app, app.id != Bundle.main.bundleIdentifier, !MeetingApp.systemListeners.contains(app.id) else { return nil }
        return app
    }

    private static func app(of running: NSRunningApplication) -> MeetingApp? {
        (running.bundleURL?.path).flatMap(app(atPath:))
    }

    /// The outermost app around a path; a tool outside any app is named after its file.
    private static func app(atPath path: String) -> MeetingApp? {
        guard let appPath = MeetingApp.outermostAppPath(path) else {
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? nil : MeetingApp(id: path, name: name)
        }
        let bundle = Bundle(path: appPath)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        return MeetingApp(id: bundle?.bundleIdentifier ?? appPath, name: name)
    }

    private static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
