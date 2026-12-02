import AppKit
import SwiftUI
import MolanziCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var profileName = ""
    @State private var showsGestureHelp = false
    var body: some View {
        Group {
            if !model.demo && model.needsPermissionSetup {
                permissionWelcome
            } else {
                workspace
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background).foregroundStyle(Palette.text)
        .tint(Palette.accent).preferredColorScheme(.dark)
        .environment(\.locale, model.localizer.locale)
        .frame(minWidth: 860, minHeight: 690)
        .buttonStyle(MolanziButtonStyle())
    }
    private var appSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(model.l("Settings")).font(.title2.bold())
                Spacer()
            }
            LoginItemSettingsView(model: model)
            DictationDisplaySettings()
            SpokenLanguageSettings()
            LayerDisplaySettings()
            deviceSettings
            profiles
            about
        }
    }
    private var about: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("Molanzi \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") is based on Olanzi, the original Vibe Key driver.")
            Link("Original Olanzi on GitHub", destination: AboutMolanzi.original)
            Spacer()
        }
        .font(.callout).padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
    private var permissionWelcome: some View {
        VStack(spacing: 30) {
            VStack(spacing: 20) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 72, height: 72)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityHidden(true)
                VStack(spacing: 10) {
                    Text(model.l("Welcome to Molanzi")).font(.system(size: 30, weight: .semibold))
                    Text(model.l("Enable two system permissions to set up your Vibe Key."))
                        .font(.body).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 0) {
                permissionRow(title: model.l("Input Monitoring"), symbol: "keyboard",
                              detail: model.l("Receive key presses and knob movements from Vibe Key"),
                              granted: model.permissionStatus.inputPermission == true)
                Divider().padding(.horizontal, 22)
                permissionRow(title: model.l("Accessibility"), symbol: "cursorarrow.rays",
                              detail: model.l("Enable your custom keys in macOS"),
                              granted: model.permissionStatus.accessibilityPermission == true)
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12))
            VStack(spacing: 16) {
                Button { model.requestPermissions() } label: {
                    HStack(spacing: 10) {
                        if model.isCheckingPermissions { ProgressView().controlSize(.small) }
                        Text(model.isCheckingPermissions ? model.l("Checking permissions…") : model.permissionButtonTitle)
                            .font(.body.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 7)
                }
                .buttonStyle(MolanziButtonStyle(.primary)).controlSize(.large)
                .foregroundStyle(Palette.background)
                .disabled(model.isCheckingPermissions)
                if let error = model.permissionSetupError {
                    Text(error).font(.callout).foregroundStyle(Palette.accent)
                        .multilineTextAlignment(.center)
                }
                Text(model.l("Enable Molanzi in System Settings to continue."))
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineSpacing(4)
                HStack(spacing: 6) {
                    Text(model.l("Molanzi not listed?")).foregroundStyle(.secondary)
                    Button(model.l("Show App Location")) { model.revealApplication() }
                        .buttonStyle(.plain).foregroundStyle(Palette.accent)
                }.font(.callout)
            }
        }
        .frame(width: 540)
        .padding(.vertical, 48)
    }
    private func permissionRow(title: String, symbol: String, detail: String, granted: Bool) -> some View {
        HStack(spacing: 15) {
            Image(systemName: symbol).font(.system(size: 21))
                .foregroundStyle(Palette.accent).frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            HStack(spacing: 6) {
                Image(systemName: !model.isCheckingPermissions && granted ? "checkmark.circle.fill" : "circle")
                Text(model.l(model.isCheckingPermissions ? "Checking" : granted ? "Ready" : "Not enabled"))
            }
            .font(.callout)
            .foregroundStyle(!model.isCheckingPermissions && granted ? Palette.accent : Color.secondary)
        }
        .padding(22)
        .accessibilityElement(children: .combine)
    }
    private var workspace: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.06))
            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 24) {
                        if model.page == 0 {
                            keymap(availableHeight: viewport.size.height - 28,
                                   availableWidth: viewport.size.width - 48)
                        } else if model.page == 2 { LightingSettingsView(model: model) }
                        else if model.page == 4 { ModelsView(model: model, store: model.localModels) }
                        else if model.page == 3 { HistoryView(model: model, history: model.history, fixes: model.fixes) }
                        else if model.page == 5 { MeetingsView(model: model, center: model.meetings) }
                        else { appSettings }
                    }
                    .padding(.horizontal, 24).padding(.vertical, model.page == 0 ? 14 : 20)
                    .frame(maxWidth: .infinity)
                }
            }
            footer
        }
        .overlay(alignment: .top) {
            if let notice = model.notice {
                HStack(spacing: 9) {
                    Image(systemName: model.noticeSymbol)
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.accent)
                    Text(notice).font(.system(size: 13, weight: .medium))
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Button { withAnimation(.easeOut(duration: 0.18)) { model.notice = nil } } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary).frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }.buttonStyle(.plain).accessibilityLabel(model.l("Dismiss message"))
                }
                .padding(.leading, 17).padding(.trailing, 12).padding(.vertical, 12)
                // A Capsule's radius is always half its height, so the ends are true semicircles.
                .background(Palette.raised, in: Capsule(style: .circular))
                .overlay(Capsule(style: .circular).stroke(.white.opacity(0.12), lineWidth: 1))
                .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 5)
                .frame(maxWidth: 560).padding(.horizontal, 24).padding(.top, 76)
                .transition(.opacity.combined(with: .offset(y: -6)))
                .accessibilityElement(children: .contain)
            }
        }
        .task(id: model.noticeID) {
            guard let id = model.noticeID, let message = model.notice else { return }
            // Restart the timer even when the same text reappears; an old task must not dismiss a newer toast.
            do { try await Task.sleep(for: .seconds(message.count > 45 ? 7 : 3.5)) }
            catch { return }
            guard model.noticeID == id else { return }
            withAnimation(.easeOut(duration: 0.18)) { model.notice = nil }
        }
    }
    private func tabs(named: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(Array([(3, "text.quote", "History"), (5, "person.2.wave.2", "Meetings"), (0, "keyboard", "Keys"), (2, "lightbulb", "Lighting"), (4, "cpu", "Models"), (1, "gearshape", "Settings")].enumerated()), id: \.offset) { _, item in
                Button { model.page = item.0 } label: {
                    Group {
                        if named { Label(model.l(item.2), systemImage: item.1) } else { Image(systemName: item.1) }
                    }
                    .font(.system(size: 14, weight: .medium)).lineLimit(1).fixedSize()
                    .foregroundStyle(model.page == item.0 ? Palette.accent : Color.gray)
                    .padding(.horizontal, 8).frame(height: 42)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help(model.l(item.2)).accessibilityLabel(model.l(item.2))
            }
        }
    }
    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "slider.horizontal.3").font(.title2).foregroundStyle(Palette.accent)
                Text("MOLANZI").font(.system(size: 17, weight: .bold, design: .rounded)).tracking(3).lineLimit(1).fixedSize()
            }
            Spacer()
            // Names when they fit on one line, otherwise icons alone.
            ViewThatFits(in: .horizontal) {
                tabs(named: true)
                tabs(named: false)
            }
            Spacer()
            PauseButton(model: model)
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 7) {
                    Circle().fill(model.device.paused || model.device.heartbeatPausedForInactivity ? Color.orange : model.online ? Color.green.opacity(0.8) : Color.gray).frame(width: 6, height: 6)
                    Text(model.device.paused ? "Paused" : model.device.heartbeatPausedForInactivity ? model.l("Keepalive paused") : model.online ? model.l("Connected") : model.status).font(.system(size: 13)).help(model.status)
                }
                Label(model.batteryText, systemImage: model.batterySymbol)
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(model.batteryLow ? Color.orange : Color.secondary)
                    .help(model.batteryHelp)
                    .accessibilityLabel(model.lf("Battery: %@", model.batteryText))
            }.frame(minWidth: 150, alignment: .trailing)
        }.padding(.horizontal, 28).padding(.vertical, 13)
    }
    private func keymap(availableHeight: CGFloat, availableWidth: CGFloat) -> some View {
        // Scale the device area to the window's free space and let the key area fill the remaining height.
        let scale = min(1.18, max(1, (availableHeight - 562) / 600 + 1), availableWidth / 702)
        let hardwareHeight = 218 * scale
        return VStack(alignment: .leading, spacing: 10) {
            ProfileBar(model: model)
            layerEditor
            hardware.scaleEffect(scale).frame(height: hardwareHeight)
            Divider()
            gestureEditor
            stageSelector
            ActionPalette(model: model, minimumHeight: max(280, availableHeight - hardwareHeight - 167))
        }
    }
    private var layerEditor: some View {
        HStack(spacing: 12) {
            Text("Layer").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                ForEach(model.layerIDs, id: \.self) { id in
                    Button { model.selectedLayer = id } label: {
                        Text(String(id))
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .frame(width: 36, height: 30)
                            .foregroundStyle(model.selectedLayer == id ? Palette.accent : Palette.text)
                            .background(model.selectedLayer == id ? Palette.raised : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .overlay(alignment: .bottom) {
                                if (model.device.fn.activeLayers.last ?? 0) == id {
                                    Capsule().fill(Color.green).frame(width: 18, height: 3).padding(.bottom, 2)
                                        .accessibilityLabel("Active on the device")
                                }
                            }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .disabled(!model.canEdit)
                        .accessibilityLabel("Layer \(id)")
                        .accessibilityAddTraits(model.selectedLayer == id ? .isSelected : [])
                }
            }.padding(4).background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                .help("Choose the layer to edit. After saving, click a layer key for one action, or hold it.")
            Spacer()
        }.buttonStyle(MolanziButtonStyle())
    }
    private var hardware: some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .trailing, spacing: 10) {
                rotationControl(5, title: "Turn Left", symbol: "arrow.counterclockwise")
                    .frame(height: 40)
                VStack(alignment: .leading, spacing: 10) {
                    Label(model.l("Knob Press"), systemImage: "hand.tap")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(model.selected == 3 ? Palette.accent : Palette.text)
                    gestureAssignment(3)
                        .anchorPreference(key: KnobAnchorKey.self, value: .bounds) { [13: $0] }
                }
                .frame(width: 272)
            }.frame(width: 300, alignment: .leading)
            deviceBody.scaleEffect(0.5).frame(width: 58, height: 210)
                .transformAnchorPreference(key: KnobAnchorKey.self, value: .bounds) { anchors, anchor in anchors[30] = anchor }
            VStack(alignment: .leading, spacing: 0) {
                rotationControl(4, title: "Turn Right", symbol: "arrow.clockwise")
                    .padding(.leading, 28).frame(height: 40)
                Spacer().frame(height: 2)
                VStack(spacing: 4) {
                    ForEach(0..<3) { index in
                        HStack(spacing: 0) {
                            Color.clear.frame(width: 28)
                            gestureAssignment(index)
                                .anchorPreference(key: KnobAnchorKey.self, value: .bounds) { [20 + index: $0] }
                        }.frame(height: 56)
                    }
                }
            }.frame(width: 300, alignment: .leading)
        }.frame(maxWidth: .infinity)
        .overlayPreferenceValue(KnobAnchorKey.self) { anchors in
            GeometryReader { geometry in
                if let knobAnchor = anchors[3], let deviceAnchor = anchors[30] {
                    let knob = geometry[knobAnchor]
                    let device = geometry[deviceAnchor]
                    ForEach([5, 4, 13, 20, 21, 22], id: \.self) { id in
                        if let sourceAnchor = anchors[id] {
                            let source = geometry[sourceAnchor]
                            let right = id == 4 || id >= 20
                            let control = id >= 20 ? id - 20 : id == 13 ? 3 : id
                            // Take the straight line toward the knob center, then trim the visible segment using a uniform inset.
                            let sourceX = right ? source.minX : source.maxX
                            let startX = sourceX + (right ? -10 : 10)
                            let endX = right ? device.maxX + 22 : device.minX - 22
                            let slope = id >= 20 ? 0 : (knob.midY - source.midY) / (knob.midX - sourceX)
                            let start = CGPoint(x: startX, y: source.midY + (startX - sourceX) * slope)
                            let end = CGPoint(x: endX, y: source.midY + (endX - sourceX) * slope)
                            Path { path in
                                path.move(to: start)
                                path.addLine(to: end)
                            }
                            .stroke(model.selected == control ? Palette.accent : Palette.text.opacity(0.35),
                                    style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                        }
                    }
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
    private func gestureAssignment(_ index: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(AssignmentGesture.allCases) { gesture in
                let selected = model.selected == index && model.gesture == gesture
                let unset = model.action(index, gesture: gesture) == nil
                let title = unset ? model.l("Not set") : assignmentTitle(index, gesture: gesture)
                Button {
                    model.selected = index
                    model.gesture = gesture
                } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 4) {
                            Text(model.gestureTitle(gesture)).font(.system(size: 12, weight: .medium))
                            if model.hooks(index: index, gesture: gesture) != nil {
                                Image(systemName: "arrow.left.and.right").font(.system(size: 9, weight: .semibold))
                                    .accessibilityLabel(model.l("Has before or after actions"))
                            }
                        }.foregroundStyle(selected ? Palette.accent : Color.secondary)
                        Group {
                            if model.isInherited(index, gesture: gesture) {
                                Image(systemName: "arrowtriangle.down")
                                    .font(.system(size: 12, weight: .medium))
                            } else if model.isEmptyAction(index, gesture: gesture) {
                                Image(systemName: "xmark.square").font(.system(size: 14, weight: .medium))
                            } else { Text(title) }
                        }
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Palette.accent : unset ? Color.secondary : Palette.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 4).padding(.horizontal, 3)
                    .background(selected ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!model.canEdit || (gesture == .doublePress && model.isLayerSwitch(index)))
                .help(gestureAssignmentHelp(index, gesture: gesture, title: model.label(index, gesture: gesture)))
                .accessibilityLabel(model.controlName(index) + " · " + model.gestureTitle(gesture))
                .accessibilityValue((model.isInherited(index, gesture: gesture) ? model.l("Inherited") : model.label(index, gesture: gesture)) + (selected ? model.l(", selected") : ""))
            }
        }
        .padding(4).frame(height: 54)
        .background(Palette.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(model.selected == index ? Palette.accent.opacity(0.5) : .clear, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if model.isDirty(index) {
                Circle().fill(Palette.accent).frame(width: 5, height: 5).padding(4)
            }
        }
    }
    private func assignmentTitle(_ index: Int, gesture: AssignmentGesture = .press) -> String {
        if case .library(let id) = model.assignedAction(index, gesture: gesture),
           let item = model.libraryItems.first(where: { $0.id == id }), item.kind != "application" {
            return LibraryActionKind.prefix(for: item) + "\(item.slot)"
        }
        return model.label(index, gesture: gesture)
    }
    private func gestureAssignmentHelp(_ index: Int, gesture: AssignmentGesture, title: String) -> String {
        if model.isInherited(index, gesture: gesture) { return model.l("Inherit the action from lower active layers.") }
        var help = model.lf("%@ · %@: %@", model.controlName(index), model.gestureTitle(gesture), title)
        if model.entries(index, gesture: gesture) != nil {
            help += " · " + model.actionBehaviorLabel(index: index, gesture: gesture)
        }
        return help
    }
    private func rotationControl(_ index: Int, title: String, symbol: String) -> some View {
        Button { model.selected = index } label: {
            HStack(spacing: 8) {
                if index == 4 { rotationIcon(symbol, selected: model.selected == index) }
                VStack(alignment: index == 5 ? .trailing : .leading, spacing: 3) {
                    Text(model.l(title)).font(.system(size: 13, weight: .medium))
                    if model.isInherited(index) {
                        Image(systemName: "arrowtriangle.down").font(.system(size: 11, weight: .medium))
                    } else if model.isEmptyAction(index) {
                        Image(systemName: "xmark.square").font(.system(size: 14, weight: .medium))
                    } else { Text(assignmentTitle(index)).font(.system(size: 12)).lineLimit(1) }
                }
                if index == 5 { rotationIcon(symbol, selected: model.selected == index) }
            }
            .foregroundStyle(model.selected == index ? Palette.accent : Palette.text)
            .padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!model.canEdit)
            .help(model.isInherited(index) ? model.l("Inherit the action from lower active layers.") : model.controlName(index) + " · " + model.label(index))
            .accessibilityLabel(model.l("Knob" + title)).accessibilityValue(assignmentAccessibility(index))
            .anchorPreference(key: KnobAnchorKey.self, value: .bounds) { [index: $0] }
    }
    private func rotationIcon(_ symbol: String, selected: Bool) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .medium))
            .foregroundStyle(selected ? Palette.background : Palette.accent)
            .frame(width: 32, height: 32)
            .background(selected ? Palette.accent : Palette.surface, in: Circle())
    }
    private var gestureEditor: some View {
        HStack(spacing: 12) {
            Text(model.controlName(model.selected)).font(.system(size: 16, weight: .semibold))
            Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(.secondary)
            Text(model.selected < 4 ? model.gestureTitle(model.gesture) : model.l("Rotation"))
                .font(.system(size: 16)).foregroundStyle(Palette.accent)
            Spacer()
            if !model.stageBehaviors.isEmpty { actionOptions }
            if let hint = model.toggleHint { Text(hint).font(.callout).foregroundStyle(.secondary) }
            Button { model.clearStage() } label: {
                Label(model.l("Clear"), systemImage: "trash")
            }
            .buttonStyle(MolanziButtonStyle(.secondary))
            .disabled(!model.canClearStage)
            .help(model.l(model.activeStage == .main ? "Clear this gesture's action and its before and after actions." : "Clear the action in this slot."))
            .accessibilityLabel(model.l("Clear current action"))
            Button { showsGestureHelp.toggle() } label: {
                Image(systemName: "questionmark.circle").font(.system(size: 18))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel(model.l("Gesture help"))
            .popover(isPresented: $showsGestureHelp, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(model.l("How keys respond")).font(.headline)
                    if model.isLayerSwitch(model.selected) {
                        Text("A click switches the layer for the next action, then returns. A second click takes it back. Holding the key keeps the layer until release.")
                    } else {
                        Text(model.l("With only a single press assigned in Hold mode, the action starts immediately and ends when you release the key."))
                        Text(model.l("Single, double, and long press determine when an action triggers. Each keyboard action has independent hold, single-tap, or repeat output settings."))
                    }
                    if case .momentaryLayer = model.action(model.selected, gesture: .longPress) {
                        Text(model.l("A long-press layer activates at its threshold and restores on release, without firing the primary action afterward."))
                    }
                    Text(model.l("The rounded square with an X means no action; empty double and long presses are ignored during gesture recognition. The downward triangle inherits the current gesture from lower active layers."))
                    Text(model.l("Unconfigured controls inherit lower active layers. Higher layer numbers take priority."))
                    if let hint = model.fnBehaviorHint { Text(hint).foregroundStyle(Palette.accent) }
                }.font(.body).padding(24).frame(width: 360)
            }
        }
    }
    /// Before, action and after slots; the selected slot is assigned from the shared palette below.
    private var stageSelector: some View {
        HStack(spacing: 8) {
            ForEach(ActionStage.allCases) { stage in
                if stage != .before {
                    Image(systemName: "arrow.right").font(.system(size: 12)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                stageCard(stage)
            }
        }
    }
    private func stageCard(_ stage: ActionStage) -> some View {
        let selected = model.activeStage == stage
        let empty = model.stageIsEmpty(stage)
        let enabled = model.canEdit && (stage == .main || model.canUseHooks)
        let title: String
        if empty { title = model.l(stage == .main ? "No action" : "Not set") }
        else { title = model.actionLabel(model.stageAction(stage)) }
        return Button { model.stage = stage } label: {
            HStack(spacing: 10) {
                Text(model.l(stage.rawValue)).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Palette.accent : Color.secondary)
                Spacer(minLength: 4)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(empty ? Color.secondary : selected ? Palette.accent : Palette.text)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 38)
            .background(selected ? Palette.raised : Palette.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Palette.accent.opacity(0.6) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
        .help(enabled ? stageCardHelp(stage) : model.l("Set the main action first. Layer switches do not support before or after actions."))
        .accessibilityLabel(model.l(stage.rawValue)).accessibilityValue(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func stageCardHelp(_ stage: ActionStage) -> String {
        switch stage {
        case .before: return model.l("The before action must succeed within 5 seconds or the main action is cancelled. Releasing early also cancels it.")
        case .main: return model.l("The main action that runs when you press.")
        case .after: return "Runs after the action has finished, also when the device disconnects or the Mac sleeps."
        }
    }
    private var actionOptions: some View {
        HStack(spacing: 10) {
            actionModeSelector
            if model.stageBehavior == .burst {
                HStack(spacing: 4) {
                    Button { model.setStageTapCount(model.stageTapCount - 1) } label: {
                        Image(systemName: "minus")
                            .frame(width: 32, height: 32)
                            // Transparent padding in the plain style isn't hit-testable by default; the whole cell should be clickable.
                            .contentShape(Rectangle())
                    }
                    .disabled(model.stageTapCount <= 2)
                    .accessibilityLabel(model.l("Decrease count"))
                    Text(model.lf("%d times", model.stageTapCount))
                        .font(.system(size: 14, weight: .medium)).monospacedDigit()
                        .fixedSize().frame(minWidth: 42)
                        .accessibilityLabel(model.l("Tap count"))
                        .accessibilityValue(model.lf("%d times", model.stageTapCount))
                    Button { model.setStageTapCount(model.stageTapCount + 1) } label: {
                        Image(systemName: "plus")
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .disabled(model.stageTapCount >= 20)
                    .accessibilityLabel(model.l("Increase count"))
                }
                .buttonStyle(.plain).padding(.horizontal, 5)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 6))
                .help(model.l("Tap count: 2–20."))
            }
        }.disabled(!model.canEdit)
    }
    private func actionModeTitle(_ behavior: LongPressBehavior) -> String {
        switch behavior {
        case .hold: return model.l("Hold")
        case .tap: return model.l(model.stageEntries == nil ? "Run once" : "Tap Once")
        case .burst: return model.l("Repeat")
        case .repeatWhileHeld: return model.l("Auto-repeat")
        }
    }
    private var actionModeSelector: some View {
        HStack(spacing: 2) {
            ForEach(model.stageBehaviors, id: \.self) { behavior in
                Button { model.setStageBehavior(behavior) } label: {
                    Text(actionModeTitle(behavior))
                        .font(.system(size: 14, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(model.stageBehavior == behavior ? Palette.background : Palette.text)
                        .background(model.stageBehavior == behavior ? Palette.accent : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.stageBehavior == behavior ? .isSelected : [])
            }
        }
        .padding(3).frame(width: CGFloat(model.stageBehaviors.count) * 94, height: 32)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.l("Key Output"))
        .help(model.stageHelp)
    }
    private func assignmentAccessibility(_ index: Int) -> String {
        if index >= 4 { return model.isInherited(index) ? model.l("Inherited") : model.label(index) }
        return AssignmentGesture.allCases.map { gesture in
            model.lf("%@: %@", model.gestureTitle(gesture), model.isInherited(index, gesture: gesture) ? model.l("Inherited") : model.isEmptyAction(index, gesture: gesture) ? model.l("No action") : model.label(index, gesture: gesture))
        }.joined(separator: model.l(", "))
    }
    private var deviceBody: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 13).fill(LinearGradient(colors: [Color(white: 0.83), Color(white: 0.6), Color(white: 0.74)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(.black.opacity(0.8), lineWidth: 2))
                .shadow(color: .black.opacity(0.5), radius: 14, x: 5, y: 10)
            VStack(spacing: 0) {
                Text("Ulanzi").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.8)).padding(.top, 12)
                HStack(spacing: 5) {
                    ForEach(0..<6) { index in
                        Capsule().fill(Color(white: 0.22)).frame(width: 5, height: index == 0 || index == 5 ? 18 : 24)
                            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 1))
                    }
                }.frame(height: 34)
                Button { model.selected = 3 } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [Color(white: 0.88), Color(white: 0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(Circle().stroke(model.selected == 3 ? Palette.accent : Color.black.opacity(0.6), lineWidth: model.selected == 3 ? 3 : 1))
                            .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 3)
                        ForEach([30.0, 150.0, 270.0], id: \.self) { angle in
                            Rectangle().fill(Color(white: 0.3)).frame(width: 1.5, height: 7).offset(y: -39).rotationEffect(.degrees(angle))
                        }
                        Image(systemName: "dial.medium")
                            .font(.system(size: 28, weight: .light)).foregroundStyle(Color(white: 0.3))
                    }.frame(width: 96, height: 96)
                }.buttonStyle(.plain).accessibilityLabel(model.l("Knob Press"))
                    .anchorPreference(key: KnobAnchorKey.self, value: .bounds) { [3: $0] }
                    .accessibilityValue(assignmentAccessibility(3))
                    .help(model.controlName(3) + " · " + model.label(3))
                VStack(spacing: 12) {
                    ForEach(0..<3) { index in
                        Button { model.selected = index } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.84))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.selected == index ? Palette.accent : Color.black.opacity(0.25), lineWidth: model.selected == index ? 3 : 1))
                                Circle().fill(LinearGradient(colors: [Color(white: 0.91), Color(white: 0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .padding(7).shadow(color: .black.opacity(0.2), radius: 2, y: 2)
                                Image(systemName: ["mic", "checkmark.circle", "xmark.circle"][index]).font(.system(size: 22, weight: .medium)).foregroundStyle(Color(white: 0.25))
                            }.frame(width: 70, height: 69)
                        }.buttonStyle(.plain).accessibilityLabel(model.controlName(index))
                            .accessibilityValue(assignmentAccessibility(index))
                    }
                }.padding(.top, 14)
            }
        }.frame(width: 108, height: 416)
    }
    private var deviceSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Vibe Key").font(.headline)
                Spacer()
                Button(model.l("Refresh Status")) { model.refresh() }
                    .disabled(!model.device.connected || model.device.busy)
                Button(model.l(model.device.connected ? "Disconnect" : "Connect Device")) {
                    if model.device.connected { model.disconnect() } else { model.connect() }
                }.disabled(model.device.busy)
            }
            HStack(spacing: 20) {
                Label(model.status, systemImage: "keyboard")
                Label(model.batteryText, systemImage: model.batterySymbol)
                    .help(model.batteryHelp)
                Spacer()
                Label(model.l(model.device.heartbeatPausedForInactivity ? "Keepalive stopped due to inactivity" : model.device.heartbeatEnabled ? "Running in Background" : "Background Service Paused"),
                      systemImage: "waveform.path.ecg")
                    .help(model.l("Keeps running when the window closes. Quitting the app stops it."))
            }.font(.body).foregroundStyle(.secondary)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(model.l("Keepalive"), systemImage: "waveform.path.ecg").font(.headline)
                    Spacer()
                    Picker(model.l("Stop keepalive after idle"), selection: Binding(
                        get: { model.heartbeatIdleMinutes },
                        set: { model.setHeartbeatIdleMinutes($0) })) {
                        ForEach(AppModel.heartbeatIdleMinutesOptions, id: \.self) { minutes in
                            Text(minutes == 0 ? model.l("Never") : model.lf("%d minutes", minutes)).tag(minutes)
                        }
                    }.frame(width: 290)
                    .accessibilityLabel(model.l("Stop keepalive after idle"))
                    .help(model.l("Idle time is based on Vibe Key button and knob activity. Held buttons prevent timeout."))
                }
                Text(model.l("Pausing keepalive pauses layers, gestures, and macros. Use and release a Vibe Key control to resume automatically; the wake gesture is not replayed."))
                    .font(.callout).foregroundStyle(.secondary)
                if model.device.heartbeatPausedForInactivity || model.device.controlHandoffFailed {
                    HStack {
                        Label(model.l(model.device.heartbeatPausedForInactivity ? "Keepalive stopped due to inactivity" : "Heartbeat Paused"), systemImage: "pause.circle").foregroundStyle(Palette.accent)
                        Spacer()
                        Button(model.l("Resume keepalive")) { model.resumeHeartbeat() }
                            .disabled(model.device.busy)
                            .help(model.l("Release any held buttons to resume."))
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Label(model.l("Connection Help"), systemImage: "questionmark.circle")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.l("Connect the USB receiver to connect automatically. If Vibe Key is powered off, press and hold its power key to turn it on."))
                    Text(model.l("If another tool is using the device, quit Ulanzi Studio or the capture tool first."))
                    if !model.demo {
                        HStack(spacing: 12) {
                            Button(model.permissionButtonTitle) { model.requestPermissions() }
                                .disabled(model.device.busy)
                            Button(model.l("Show App Location")) { model.revealApplication() }
                        }
                    }
                }.font(.body).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.body)
        }.padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
    private var profiles: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.l("Key Profiles")).font(.headline)
            HStack {
                TextField(model.l("Profile name"), text: $profileName).textFieldStyle(MolanziTextFieldStyle()).frame(maxWidth: 320)
                Button(model.l("Save Current Profile")) { model.saveProfile(name: profileName); profileName = "" }
                    .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.canEdit)
                Spacer()
                Button { model.importProfile() } label: { Label(model.l("Import…"), systemImage: "square.and.arrow.down") }
                Button { model.exportProfile() } label: { Label(model.l("Export…"), systemImage: "square.and.arrow.up") }.disabled(!model.canEdit)
            }
            ForEach(model.profiles) { profile in
                HStack {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(profile.name).font(.headline)
                        Text(model.profileSummary(profile)).font(.body).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.l("Load")) { model.loadProfile(profile) }
                    Button { model.removeProfile(profile.id) } label: { Image(systemName: "trash") }.help(model.l("Delete Profile"))
                }.padding(12).background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
            }
            if model.profiles.isEmpty { Text(model.l("No saved profiles yet.")).foregroundStyle(.secondary).padding(.vertical, 6) }
            HStack {
                Button(model.l("Load Default Keys")) { model.loadDefaults() }
                Button(model.l("Import Device Keys")) { model.importDeviceBindings() }
                    .disabled(!model.online || model.device.busy || model.device.keys.count != 6)
            }
        }.padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
    private var footer: some View {
        VStack(spacing: 0) {
            if let error = model.device.error {
                HStack { Image(systemName: "exclamationmark.circle"); Text(model.displayError(error)).font(.body); Spacer() }
                    .foregroundStyle(.orange).padding(.horizontal, 28).padding(.vertical, 10)
            }
            if let error = model.device.fn.error {
                HStack { Image(systemName: "exclamationmark.circle"); Text(DictationProgressView.brief(model.displayError(error))).font(.body); Spacer() }
                    .foregroundStyle(.orange).padding(.horizontal, 28).padding(.vertical, 10)
            }
            Divider()
            if model.page < 2 {
            HStack(spacing: 15) {
                if model.page == 1 {
                    Button { NSApp.terminate(nil) } label: {
                        Image(systemName: "power").foregroundStyle(.red)
                    }
                    .buttonStyle(MolanziButtonStyle())
                    .help(model.l("Quit Molanzi"))
                    .accessibilityLabel(model.l("Quit Molanzi"))
                }
                if model.applying {
                    ProgressView().controlSize(.small)
                    Text(model.l("Saving…")).font(.body)
                } else if model.hasDraft {
                    Text(model.l("Unsaved changes")).font(.body).foregroundStyle(Palette.accent)
                }
                Spacer()
                Button(model.l("Discard Changes")) { model.discard() }.disabled(model.draft == nil || model.applying)
                Button(model.l("Save to This Mac")) { model.apply() }.buttonStyle(MolanziButtonStyle(.primary))
                    .foregroundStyle(Palette.background).disabled(!model.hasDraft || !model.canEdit || model.device.busy || model.applying)
            }.controlSize(.large).padding(.horizontal, 28).padding(.vertical, 14)
            }
        }
    }
}

/// Connects to the knob using the actual control bounds so the guide line stays on target when the layout scales.
private struct KnobAnchorKey: PreferenceKey {
    static var defaultValue: [Int: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
