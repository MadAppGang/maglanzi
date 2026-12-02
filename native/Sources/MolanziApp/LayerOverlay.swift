import AppKit
import Combine
import MolanziCore
import SwiftUI

enum LayerDisplay {
    static let hiddenKey = "layerOverlayHidden"
    static let silentKey = "layerSoundsOff"
}

/// The layer in use and what each control does in it.
struct LayerStatus: Equatable {
    struct Row: Equatable, Identifiable {
        var id: Int
        var name: String
        var label: String
        var extra: [String]
        /// Set by this layer, not inherited from a lower one.
        var own: Bool
    }
    var layer: Int
    var rows: [Row]

    /// nil on the base layer.
    static func make(_ active: [Int], keymap: HostKeymap?, label: (HostAction?) -> String) -> LayerStatus? {
        guard let layer = active.last, let keymap else { return nil }
        let names = ["Key 1", "Key 2", "Key 3", "Knob press", "Knob right", "Knob left"]
        let rows: [Row] = [0, 1, 2, 3, 5, 4].compactMap { index in
            guard let control = keymap.resolvedControl(index: index, activeLayers: active) else { return nil }
            var extra: [String] = []
            if let action = control.effectiveDoublePress { extra.append("Double: " + label(action)) }
            if let action = control.effectiveLongPress { extra.append("Hold: " + label(action)) }
            let own = active.contains { keymap.control(index: index, layer: $0) != nil }
            return Row(id: index, name: names[index], label: label(control.effectivePress), extra: extra, own: own)
        }
        return LayerStatus(layer: layer, rows: rows)
    }
}

@MainActor
final class LayerMonitor: ObservableObject {
    @Published private(set) var status: LayerStatus?
    /// Called once each time another layer becomes active.
    var onEnter: ((Int) -> Void)?

    func update(_ value: LayerStatus?) {
        guard value != status else { return }
        let previous = status?.layer
        status = value
        if let layer = value?.layer, layer != previous { onEnter?(layer) }
    }
}

/// One tap for layer 1, two for layer 2, three for layer 3.
@MainActor
final class LayerSounds {
    static let interval = 0.13
    private var playing: Task<Void, Never>?
    private let tap: () -> Void

    init(tap: (() -> Void)? = nil) {
        let sound = NSSound(named: "Tink")
        self.tap = tap ?? {
            // A copy per tap: one sound object cannot overlap itself.
            let copy = sound?.copy() as? NSSound
            copy?.play()
        }
    }

    func play(_ count: Int) {
        playing?.cancel()
        playing = Task { [tap] in
            for index in 0..<max(0, count) {
                if index > 0 { try? await Task.sleep(nanoseconds: UInt64(Self.interval * 1_000_000_000)) }
                guard !Task.isCancelled else { return }
                tap()
            }
        }
    }
}

/// Shown at the top of the screen while a layer is held; never takes the keyboard or the mouse.
@MainActor
final class LayerOverlay {
    private let panel: NSPanel
    private let defaults: UserDefaults
    private let view = LayerOverlayModel()
    private var subscription: AnyCancellable?
    private var hide: Task<Void, Never>?

    init(monitor: LayerMonitor, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 150),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: LayerOverlayView(model: view))
        subscription = monitor.$status.sink { [weak self] status in
            MainActor.assumeIsolated { self?.show(status) }
        }
    }

    private func show(_ status: LayerStatus?) {
        hide?.cancel()
        guard !defaults.bool(forKey: LayerDisplay.hiddenKey) else { panel.orderOut(nil); return }
        guard let status else {
            // A quick tap must stay long enough to be seen.
            hide = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                self?.panel.orderOut(nil)
            }
            return
        }
        view.status = status
        if !panel.isVisible {
            let mouse = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
                let area = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - panel.frame.height - 16))
            }
        }
        panel.orderFrontRegardless()
    }
}

@MainActor
final class LayerOverlayModel: ObservableObject { @Published var status: LayerStatus? }

struct LayerOverlayView: View {
    @ObservedObject var model: LayerOverlayModel

    var body: some View {
        VStack(spacing: 0) {
            if let status = model.status {
                HStack(spacing: 16) {
                    VStack(spacing: 6) {
                        Text(String(status.layer)).font(.system(size: 44, weight: .bold, design: .rounded)).foregroundStyle(Palette.accent)
                        HStack(spacing: 5) {
                            ForEach(1...3, id: \.self) { index in
                                Circle().fill(index <= status.layer ? Palette.accent : .white.opacity(0.18)).frame(width: 7, height: 7)
                            }
                        }
                        Text("Layer").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(width: 70)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .topLeading), count: 3),
                              alignment: .leading, spacing: 8) {
                        ForEach(status.rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name).font(.system(size: 10)).foregroundStyle(.secondary)
                                Text(row.label).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                    .foregroundStyle(row.own ? Color.white : Color.white.opacity(0.45))
                                if !row.extra.isEmpty {
                                    Text(row.extra.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color(white: 0.1).opacity(0.94), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.14), lineWidth: 1))
                .environment(\.colorScheme, .dark)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
        }
        .frame(width: 640, height: 150)
    }
}

struct LayerDisplaySettings: View {
    @AppStorage(LayerDisplay.hiddenKey) private var hidden = false
    @AppStorage(LayerDisplay.silentKey) private var silent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { !hidden }, set: { hidden = !$0 })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Show the active layer")
                    Text("While a layer is held, its number and key actions appear at the top of the screen.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(get: { !silent }, set: { silent = !$0 })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Layer sounds")
                    Text("One tap for layer 1, two for layer 2, three for layer 3. Silent while dictation is recording.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
}
