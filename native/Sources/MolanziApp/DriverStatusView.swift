import SwiftUI
import Charts
import MolanziCore

/// The menu bar overview uses the workspace colors. Stats describe device activity only and don't guess which app is running.
struct DriverStatusView: View {
    @ObservedObject var model: AppModel
    let settings: () -> Void
    let quit: () -> Void

    private struct Day: Identifiable {
        let date: Date
        let keys: Int
        let turns: Int
        let seconds: Double
        var id: Date { date }
    }
    private func week(at now: Date) -> [Day] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return (-6...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let values = model.device.usageDays.filter { calendar.isDate($0.date, inSameDayAs: date) }
            return Day(date: date, keys: values.reduce(0) { $0 + $1.keyPresses },
                       turns: values.reduce(0) { $0 + $1.knobTurns }, seconds: values.reduce(0) { $0 + $1.activeSeconds })
        }
    }
    private func duration(_ seconds: Double) -> String {
        if seconds < 60 { return model.lf("%d sec", Int(seconds)) }
        return model.lf("%d minutes", Int(seconds / 60))
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let days = week(at: context.date)
            let today = days.last!
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(nsImage: VibeKeyIcon.image).resizable().scaledToFit()
                        .frame(width: 24, height: 24).foregroundStyle(Palette.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Molanzi").font(.headline)
                        Text(model.l("Background device service")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.demo { Text(model.l("Demo Mode")).font(.caption).foregroundStyle(Palette.accent) }
                    else { Label(model.batteryText, systemImage: model.batterySymbol).font(.caption).help(model.batteryHelp) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Label(model.status, systemImage: model.online ? "checkmark.circle.fill" : "circle.dotted")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.online ? Palette.accent : Palette.text)
                    HStack {
                        Text(model.l(model.device.heartbeatPausedForInactivity ? "Keepalive stopped due to inactivity" : model.device.heartbeatEnabled ? "Heartbeat Active" : "Heartbeat Paused"))
                        Spacer()
                        if model.device.heartbeatPausedForInactivity || model.device.controlHandoffFailed {
                            Button(model.l("Resume keepalive")) { model.resumeHeartbeat() }
                        } else {
                            Button(model.l(model.device.connected ? "Disconnect Device" : "Connect Device")) {
                                if model.device.connected { model.disconnect() } else { model.connect() }
                            }.disabled(model.device.busy)
                        }
                    }.font(.caption)
                    if model.needsPermissionSetup {
                        Button(action: settings) { Label(model.l("Input permissions required"), systemImage: "exclamationmark.shield") }
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if let error = model.device.error {
                        Text(model.displayError(error)).font(.caption).foregroundStyle(.orange)
                            .lineLimit(3).help(model.displayError(error))
                    }
                }
                .padding(12).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
                RecentTranscripts(history: model.history)
                Text(model.l("Today")).font(.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    metric("Key presses", value: today.keys.formatted(), symbol: "keyboard")
                    metric("Knob turns", value: today.turns.formatted(), symbol: "dial.low")
                    metric("Active time", value: duration(today.seconds), symbol: "clock")
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(model.l("Last 7 days")).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(duration(days.reduce(0) { $0 + $1.seconds })).font(.caption).foregroundStyle(.secondary)
                    }
                    Chart(days) { day in
                        BarMark(x: .value(model.l("Date"), day.date, unit: .day),
                                y: .value(model.l("Minutes"), day.seconds / 60))
                            .foregroundStyle(Calendar.current.isDateInToday(day.date) ? Palette.accent : Palette.accent.opacity(0.4))
                            .cornerRadius(3)
                            .accessibilityLabel(day.date.formatted(.dateTime.month().day().locale(model.localizer.locale)))
                            .accessibilityValue(duration(day.seconds))
                    }
                    .chartYScale(domain: 0...max(1, (days.map(\.seconds).max() ?? 0) / 60 * 1.2))
                    .chartXAxis {
                        AxisMarks(values: days.map(\.date)) { value in
                            AxisValueLabel {
                                if let date = value.as(Date.self) {
                                    Text(date.formatted(.dateTime.weekday(.abbreviated).locale(model.localizer.locale)))
                                }
                            }
                        }
                    }
                    .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
                    .frame(height: 104)
                    if days.allSatisfy({ $0.keys + $0.turns == 0 }) {
                        Text(model.l("Use your device to start your activity history.")).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(model.l("Active time counts 30 seconds after each action, without overlap. Chart shows minutes."))
                        .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if model.device.usageError != nil {
                    Label(model.l("Statistics could not be saved. Check local storage."), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).help(model.device.usageError ?? "")
                }
                Text(model.l("Activity totals stay on this Mac. Typed content is never recorded."))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Button(action: quit) {
                        Image(systemName: "power").foregroundStyle(.red)
                    }
                    .buttonStyle(MolanziButtonStyle())
                    .help(model.l("Quit Molanzi"))
                    .accessibilityLabel(model.l("Quit Molanzi"))
                    Spacer()
                    PauseButton(model: model)
                    Button(action: settings) {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(MolanziButtonStyle())
                    .help(model.l("Settings"))
                    .accessibilityLabel(model.l("Settings"))
                }
            }
            .padding(20).frame(width: 380)
            .foregroundStyle(Palette.text).background(Palette.background)
        }
        .environment(\.locale, model.localizer.locale)
        .preferredColorScheme(.dark)
    }
    private func metric(_ title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.l(title), systemImage: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 19, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Stops the device's controls from acting on this Mac, and starts them again.
struct PauseButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button { model.setPaused(!model.device.paused) } label: {
            Label(model.device.paused ? "Resume" : "Pause", systemImage: model.device.paused ? "play.fill" : "pause.fill")
                .foregroundStyle(model.device.paused ? Palette.accent : Palette.text)
        }
        .buttonStyle(MolanziButtonStyle())
        .help(model.device.paused ? "The controls do nothing until you resume." : "Pause the device: its controls do nothing until you resume.")
    }
}
