import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class LoginItemSettings: ObservableObject {
    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var error: String?
    private let readStatus: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () throws -> Void

    init(readStatus: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
         register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
         unregister: @escaping () throws -> Void = { try SMAppService.mainApp.unregister() }) {
        self.readStatus = readStatus
        self.register = register
        self.unregister = unregister
        refresh()
    }

    // Awaiting approval still counts as registered; the user can turn it off to unregister.
    var isRegistered: Bool { status == .enabled || status == .requiresApproval }
    func refresh() { status = readStatus() }
    func setEnabled(_ enabled: Bool) {
        error = nil
        do {
            if enabled { try register() } else { try unregister() }
        } catch {
            self.error = error.localizedDescription
        }
        // Whether it succeeds or fails, trust the system's actual status.
        refresh()
    }
}

struct LoginItemSettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var settings = LoginItemSettings()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.l("Launch at Login")).font(.headline)
                Spacer()
                Toggle(model.l("Launch at Login"), isOn: Binding(
                    get: { settings.isRegistered }, set: { settings.setEnabled($0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(model.demo)
            }
            Text(model.l("Run in the menu bar after logging in to your Mac, without opening the main window."))
                .font(.callout).foregroundStyle(.secondary)
            if settings.status == .requiresApproval {
                HStack {
                    Text(model.l("Allow the login item in System Settings."))
                    Spacer()
                    Button(model.l("Open Login Items Settings…")) { SMAppService.openSystemSettingsLoginItems() }
                }.font(.callout)
            }
            if let error = settings.error {
                Text(model.lf("Could not update the login item: %@", error))
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .onAppear { settings.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settings.refresh()
        }
    }
}
