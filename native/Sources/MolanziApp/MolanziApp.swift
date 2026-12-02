import AppKit
import SwiftUI
import MolanziCore
import MolanziVoice

@main
struct MolanziApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private let popover = NSPopover()
    private var overlay: DictationOverlay?
    private var cancelKey: DictationCancelKey?
    private var meetingPrompt: MeetingPrompt?
    private var layerOverlay: LayerOverlay?
    private let layerSounds = LayerSounds()
    private var stopping = false
    private var menuBuilt = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let demo = CommandLine.arguments.contains("--demo")
        if !demo { LegacyData.migrate() }
        model = AppModel(demo: demo)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = VibeKeyIcon.image
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.delegate = self
        // Correct the position before and after showing so the animation doesn't pass over the menu bar or notch.
        popover.animates = false
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(popoverWindowGeometryChanged(_:)),
                                                   name: name, object: nil)
        }
        popover.contentViewController = NSHostingController(rootView: DriverStatusView(
            model: model, settings: { [weak self] in self?.showHome() },
            quit: { [weak self] in self?.quitApp() }))
        model.didChange = { [weak self] in self?.updateMenu() }
        updateMenu()
        overlay = DictationOverlay(monitor: model.monitor)
        cancelKey = DictationCancelKey(monitor: model.monitor)
        if !model.demo {
            model.meetings.start(monitor: model.monitor)
            meetingPrompt = MeetingPrompt(center: model.meetings)
        }
        layerOverlay = LayerOverlay(monitor: model.layers)
        model.layers.onEnter = { [weak self] layer in
            guard let self, !UserDefaults.standard.bool(forKey: LayerDisplay.silentKey),
                  self.model.monitor.progress?.phase != .recording else { return }
            self.layerSounds.play(layer)
        }
        model.start()
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.addObserver(self, selector: #selector(systemWillSleep(_:)),
                                           name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(systemDidWake(_:)),
                                           name: NSWorkspace.didWakeNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(applicationActivated(_:)),
                                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        model.frontmostApplicationChanged(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = launchEvent?.eventID == kAEOpenApplication &&
            launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !CommandLine.arguments.contains("--background") && !launchedAtLogin { showWindow() }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        model?.refreshPermissions()
        updateMenu()
    }
    private func updateMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu()
        let about = NSMenuItem(title: "About Molanzi", action: #selector(showAbout), keyEquivalent: "")
        about.target = self; appMenu.addItem(about); appMenu.addItem(.separator())
        let overview = NSMenuItem(title: model.l("Device Overview"), action: #selector(togglePopover), keyEquivalent: "d")
        overview.keyEquivalentModifierMask = [.command, .shift]
        overview.target = self; appMenu.addItem(overview)
        let settings = NSMenuItem(title: model.l("Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self; appMenu.addItem(settings); appMenu.addItem(.separator())
        let quit = NSMenuItem(title: model.l("Quit Molanzi"), action: #selector(quitApp), keyEquivalent: "q"); quit.target = self
        appMenu.addItem(quit); appItem.submenu = appMenu; mainMenu.addItem(appItem)
        let editItem = NSMenuItem(title: model.l("Edit"), action: nil, keyEquivalent: ""); let editMenu = NSMenu(title: model.l("Edit"))
        for (title, action, key) in [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: model.l(title), action: action, keyEquivalent: key)
        }
        editItem.submenu = editMenu; mainMenu.addItem(editItem); NSApp.mainMenu = mainMenu
        let windowItem = NSMenuItem(title: model.l("Window"), action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: model.l("Window"))
        windowMenu.addItem(withTitle: model.l("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: model.l("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu; mainMenu.addItem(windowItem); NSApp.windowsMenu = windowMenu
    }
    private func updateMenu() {
        guard let model else { return }
        if !menuBuilt {
            menuBuilt = true
            updateMainMenu()
        }
        window?.title = model.demo ? model.l("Molanzi · Demo") : "Molanzi"
        statusItem.button?.appearsDisabled = model.device.paused
        statusItem.button?.toolTip = model.device.paused ? "Molanzi · Paused" : model.l("Molanzi · Background Device Service")
        statusItem.button?.setAccessibilityLabel(model.l("Molanzi Background Device Service"))
    }
    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            model.refreshPermissions()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            constrainPopoverToScreen()
            popover.contentViewController?.view.window?.makeKey()
        }
    }
    func popoverDidShow(_ notification: Notification) {
        constrainPopoverToScreen()
    }
    @objc private func popoverWindowGeometryChanged(_ notification: Notification) {
        guard let changed = notification.object as? NSWindow,
              changed === popover.contentViewController?.view.window else { return }
        constrainPopoverToScreen()
    }
    private func constrainPopoverToScreen() {
        guard popover.isShown, let popupWindow = popover.contentViewController?.view.window,
              let button = statusItem.button, let buttonWindow = button.window else { return }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) })
                ?? buttonWindow.screen else { return }
        let corrected = MenuBarPopoverPlacement.constrainedFrame(
            popupWindow.frame, anchor: anchor, screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame, safeTop: screen.safeAreaInsets.top)
        // setFrame posts the move notification synchronously; skip it when the position is unchanged to avoid recursion.
        if popupWindow.frame != corrected { popupWindow.setFrame(corrected, display: true) }
    }
    private func showHome() {
        model.page = 3
        showWindow()
    }
    @objc private func applicationActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        model.frontmostApplicationChanged(app?.bundleIdentifier)
    }
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: AboutMolanzi.credits])
    }
    @objc private func showSettings() {
        model.page = 1
        showWindow()
    }
    @objc private func showWindow() {
        popover.performClose(nil)
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 830),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            created.title = model.demo ? model.l("Molanzi · Demo") : "Molanzi"
            created.titlebarAppearsTransparent = true
            created.backgroundColor = NSColor(calibratedWhite: 0.115, alpha: 1)
            created.contentView = NSHostingView(rootView: ContentView(model: model))
            created.minSize = NSSize(width: 900, height: 740)
            created.isReleasedWhenClosed = false
            created.delegate = self
            created.center()
            window = created
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !stopping else { return true }
        // The red close button and Cmd-W only hide the window, keeping drafts, the menu bar item and the device thread.
        // Hide the Dock icon; showWindow restores it when the window reopens.
        sender.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    @objc private func quitApp() { NSApp.terminate(nil) }
    @objc private func systemWillSleep(_ notification: Notification) { model.suspendForSystemSleep() }
    @objc private func systemDidWake(_ notification: Notification) { model.resumeAfterSystemWake() }
    func applicationWillTerminate(_ notification: Notification) { LocalSpeech.shutDown() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !stopping else { return .terminateLater }
        stopping = true
        model.stop { DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater
    }
}

/// Molanzi is built on Molanzi, and says so.
enum AboutMolanzi {
    static let original = URL(string: "https://github.com/MrCroxx/olanzi")!
    static let credits: NSAttributedString = {
        let text = NSMutableAttributedString(string: "Based on Olanzi, the original Vibe Key driver.\n",
                                             attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: original.absoluteString,
                                       attributes: [.font: NSFont.systemFont(ofSize: 11), .link: original]))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        text.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: text.length))
        return text
    }()
}
