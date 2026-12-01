import AppKit
import Combine
import MolanziVoice
import SwiftUI

enum DictationDisplay {
    static let hiddenKey = "dictationOverlayHidden"
    static let topKey = "dictationOverlayTop"
}

struct DictationDisplaySettings: View {
    @AppStorage(DictationDisplay.hiddenKey) private var hidden = false
    @AppStorage(DictationDisplay.topKey) private var top = false
    private var place: Binding<Int> {
        Binding(get: { hidden ? 0 : top ? 2 : 1 }, set: { hidden = $0 == 0; if $0 > 0 { top = $0 == 2 } })
    }
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Dictation panel")
                Text("Each stage with its time, the live words, and the correction, above every app.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Dictation panel", selection: place) {
                Text("Off").tag(0)
                Text("Bottom").tag(1)
                Text("Top").tag(2)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A panel above every application that never takes the keyboard or the mouse.
@MainActor
final class DictationOverlay {
    private let panel: NSPanel
    private let monitor: DictationMonitor
    private let defaults: UserDefaults
    private var subscription: AnyCancellable?
    private var hide: Task<Void, Never>?
    private var shown: UUID?

    init(monitor: DictationMonitor, defaults: UserDefaults = .standard) {
        self.monitor = monitor
        self.defaults = defaults
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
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
        panel.contentView = NSHostingView(rootView: DictationOverlayView(monitor: monitor))
        subscription = monitor.$progress.receive(on: DispatchQueue.main).sink { [weak self] progress in
            MainActor.assumeIsolated { self?.show(progress) }
        }
    }

    private func show(_ progress: DictationProgress?) {
        guard let progress, !defaults.bool(forKey: DictationDisplay.hiddenKey) else { panel.orderOut(nil); return }
        hide?.cancel()
        if let delay = Self.remains(progress.phase) {
            if delay == 0 { panel.orderOut(nil); return }
            hide = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.panel.orderOut(nil)
            }
        }
        if shown != progress.id || !panel.isVisible {
            shown = progress.id
            place()
        }
        panel.orderFrontRegardless()
    }

    /// Seconds the panel stays after the end; nil while the dictation runs.
    static func remains(_ phase: DictationProgress.Phase) -> Double? {
        switch phase {
        case .recording, .transcribing, .correcting: return nil
        case .finished: return 4
        case .failed: return 6
        case .cancelled: return 0
        }
    }

    private func place() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let layers: CGFloat = defaults.bool(forKey: LayerDisplay.hiddenKey) ? 0 : 150
        let y = defaults.bool(forKey: DictationDisplay.topKey) ? area.maxY - 16 - layers - panel.frame.height : area.minY + 40
        panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: y))
    }
}

struct DictationOverlayView: View {
    @ObservedObject var monitor: DictationMonitor
    @AppStorage(DictationDisplay.topKey) private var top = false

    var body: some View {
        VStack {
            if !top { Spacer(minLength: 0) }
            if let progress = monitor.progress {
                DictationProgressView(progress: progress)
                    .padding(16)
                    .background(Color(white: 0.1).opacity(0.94), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(progress.unheard ? .red.opacity(0.8) : .white.opacity(0.14), lineWidth: progress.unheard ? 2 : 1))
                    .environment(\.colorScheme, .dark)
            }
            if top { Spacer(minLength: 0) }
        }
        .frame(width: 640, height: 320)
    }
}

/// The words being heard and, below them, the correction being written.
struct DictationProgressView: View {
    let progress: DictationProgress
    var lines = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let changes {
                WordChange.text(changes).font(.system(size: 15)).lineLimit(lines + 2).foregroundStyle(.white)
            } else if hasWords || progress.phase == .recording {
                StreamingText(text: heard, settled: settledCount, color: .white, active: progress.phase == .recording || progress.phase == .transcribing)
                    .font(.system(size: 15)).lineLimit(lines).truncationMode(.head)
            }
            // The answer's place shows as soon as the text is sent, with the cursor waiting in it.
            if changes == nil, !progress.correction.isEmpty || progress.phase == .correcting {
                Divider()
                StreamingText(text: progress.correction, settled: .max, color: Palette.accent, active: progress.phase == .correcting)
                    .font(.system(size: 15, weight: .medium)).lineLimit(lines).truncationMode(.head)
            }
            if case .failed(let reason) = progress.phase {
                Text(Self.brief(reason)).font(.callout).foregroundStyle(.orange).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// Once finished, both texts become one with the changed words marked.
    private var changes: [WordChange]? {
        guard progress.phase == .finished, !progress.correction.isEmpty, progress.correction.count <= 600,
              progress.transcript.count <= 600 else { return nil }
        return WordChange.between(progress.transcript, progress.correction)
    }

    /// A few words; the history has the details.
    static func brief(_ reason: String) -> String {
        if reason.contains("No speech was recognized") { return "No speech heard" }
        if reason.contains("recording was too short") { return "Too short" }
        let end = reason.range(of: ". ")?.lowerBound ?? reason.endIndex
        return String(reason[..<end])
    }

    private var hasWords: Bool { !progress.transcript.isEmpty || !progress.interim.isEmpty }

    /// The settled words, then the words that may still change.
    private var heard: String {
        progress.transcript.isEmpty || progress.interim.isEmpty ? progress.transcript + progress.interim : progress.transcript + " " + progress.interim
    }

    private var settledCount: Int { progress.transcript.count }

    static func tail(_ text: String, limit: Int = 600) -> String { text.count <= limit ? text : "…" + String(text.suffix(limit)) }

    private var header: some View {
        HStack(spacing: 8) {
            switch progress.phase {
            case .recording: RecordingLight(blinks: progress.unheard)
            case .transcribing, .correcting: ProgressView().controlSize(.mini)
            case .finished: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed, .cancelled: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            if progress.phase == .recording {
                TimelineView(.periodic(from: progress.started, by: 1)) { context in
                    Text("\(Int(max(0, context.date.timeIntervalSince(progress.started)))) s")
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            DictationLanes(progress: progress)
            if progress.phase == .recording, !progress.levels.isEmpty {
                WaveformView(levels: progress.levels, unheard: progress.unheard).frame(width: 96, height: 18)
            }
        }
    }

    private var title: String {
        switch progress.phase {
        case .recording: return "Listening"
        case .transcribing: return "Transcribing"
        case .correcting: return "Correcting"
        case .finished: return "Done"
        case .failed: return "Dictation failed"
        case .cancelled: return "Cancelled"
        }
    }
}

/// Listening, transcribing and correcting as three timelines on one clock, drawn as tokens. Each token
/// is half a second, added one at a time: filled where the stage worked, faint where its result was
/// replaced, a dot where it was idle. The newest token of a stage that is still working or waiting loads.
struct DictationLanes: View {
    let progress: DictationProgress
    static let slots = 44
    static let pace = 0.5
    static let token = CGSize(width: 5, height: 6)
    static let gap: CGFloat = 2

    enum Token: Equatable { case idle, worked, dropped, loading }

    /// The newest tokens of one lane, at most `slots`, ending at `now`.
    static func tokens(_ stages: [DictationProgress.Stage], started: Date, now: Date, active: Bool) -> [Token] {
        let count = max(1, Int((now.timeIntervalSince(started) / pace).rounded(.up)))
        return (max(0, count - slots)..<count).map { index in
            let from = started.addingTimeInterval(Double(index) * pace), to = from.addingTimeInterval(pace)
            let running = stages.contains { $0.end == nil && !$0.dropped }
            if active, running, index == count - 1 { return .loading }
            let overlapping = stages.filter { $0.start < to && ($0.end ?? now) > from }
            if overlapping.isEmpty { return .idle }
            return overlapping.allSatisfy(\.dropped) ? .dropped : .worked
        }
    }

    /// Where the clock stops: now while working, otherwise the end of the last stage.
    static func end(_ progress: DictationProgress, now: Date) -> Date {
        progress.active ? now : progress.stages.compactMap(\.end).max() ?? now
    }

    var body: some View {
        TimelineView(.periodic(from: progress.started, by: Self.pace / 2)) { context in
            let now = Self.end(progress, now: context.date)
            let pulse = Int(context.date.timeIntervalSinceReferenceDate / Self.pace) % 2 == 0
            VStack(alignment: .leading, spacing: 3) {
                lane(.record, "mic.fill", "Listen", TraceSpan.Lane.audio.color, now, pulse)
                lane(.transcribe, "waveform", "Transcribe", TraceSpan.Lane.speech.color, now, pulse)
                if progress.textModel != nil { lane(.correct, "text.badge.checkmark", "Correct", TraceSpan.Lane.text.color, now, pulse) }
            }
        }
    }

    private func lane(_ kind: DictationProgress.Stage.Kind, _ icon: String, _ name: String, _ color: Color, _ now: Date, _ pulse: Bool) -> some View {
        let stages = progress.stages.filter { $0.kind == kind }
        let tokens = Self.tokens(stages, started: progress.started, now: now, active: progress.active)
        let step = Self.token.width + Self.gap
        return HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 7, weight: .semibold)).frame(width: 9)
                .foregroundStyle(stages.isEmpty ? Color.white.opacity(0.3) : color)
            Canvas { context, size in
                for (index, token) in tokens.enumerated() {
                    let x = CGFloat(index) * step
                    let cell = CGRect(x: x, y: 0, width: Self.token.width, height: size.height)
                    switch token {
                    case .idle:
                        context.fill(Path(ellipseIn: CGRect(x: x + 1.5, y: size.height / 2 - 1, width: 2, height: 2)), with: .color(.white.opacity(0.2)))
                    case .worked: context.fill(Path(roundedRect: cell, cornerRadius: 1.2), with: .color(color))
                    case .dropped: context.fill(Path(roundedRect: cell, cornerRadius: 1.2), with: .color(color.opacity(0.3)))
                    case .loading:
                        context.stroke(Path(roundedRect: cell.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.2), with: .color(color), lineWidth: 1)
                        if pulse { context.fill(Path(roundedRect: cell.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 0.8), with: .color(color.opacity(0.8))) }
                    }
                }
            }
            .frame(width: CGFloat(Self.slots) * step - Self.gap, height: Self.token.height)
        }
        .help(name).accessibilityElement()
        .accessibilityLabel(name + (stages.isEmpty ? ", not started" : tokens.last == .loading ? ", running" : ", done"))
    }
}

/// Types the text in letter by letter, catching up within half a second, with a cursor that blinks while
/// more is expected. A revised word is typed again from the first changed letter.
struct StreamingText: View {
    let text: String
    let settled: Int
    let color: Color
    let active: Bool
    @State private var typing = Typing()
    @Environment(\.accessibilityReduceMotion) private var still

    struct Typing: Equatable {
        var text = ""
        var from = 0
        var start = Date.distantPast
        var rate = 60.0

        func shown(_ now: Date) -> Int {
            min(text.count, from + Int(max(0, now.timeIntervalSince(start)) * rate))
        }

        /// Before the new text is taken on, only the part that is still right stays on screen.
        func visible(_ current: String, _ now: Date) -> Int {
            text == current ? shown(now) : min(shown(now), zip(text, current).prefix { $0 == $1 }.count)
        }

        /// Keeps what is already on screen and still right, and types the rest.
        func next(_ new: String, _ now: Date) -> Typing {
            let common = zip(text, new).prefix { $0 == $1 }.count
            let from = min(shown(now), common)
            return Typing(text: new, from: from, start: now, rate: max(60, Double(new.count - from) / 0.5))
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active && typing.shown(.now) >= text.count)) { context in
            let count = still ? text.count : typing.visible(text, context.date)
            let caughtUp = count >= text.count
            let on = !caughtUp || Int(context.date.timeIntervalSinceReferenceDate / 0.5) % 2 == 0
            Self.render(text, count: count, settled: settled, color: color) + Text(active ? (on ? "\u{258D}" : " ") : "").foregroundColor(color.opacity(0.8))
        }
        .onAppear { typing = typing.next(text, .now) }
        .onChange(of: text) { _, new in typing = typing.next(new, .now) }
        .accessibilityLabel(text)
    }

    static func render(_ text: String, count: Int, settled: Int, color: Color) -> Text {
        let shown = text.prefix(count)
        // Keep the newest words in view; only the older part is cut.
        let dropped = max(0, shown.count - 600)
        let visible = shown.dropFirst(dropped)
        let firm = max(0, min(settled, shown.count) - dropped)
        return Text((dropped > 0 ? "…" : "") + String(visible.prefix(firm))).foregroundColor(color)
            + Text(String(visible.dropFirst(firm))).foregroundColor(.gray)
    }
}

extension DictationProgress {
    var unheard: Bool { phase == .recording && hearing != .sound }
}

/// Green while the voice arrives; red and blinking when it does not.
private struct RecordingLight: View {
    let blinks: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        if blinks {
            TimelineView(.periodic(from: .now, by: 0.35)) { context in
                let on = still || Int(context.date.timeIntervalSinceReferenceDate / 0.35) % 2 == 0
                Circle().fill(.red.opacity(on ? 1 : 0.15)).frame(width: 14, height: 14)
            }
            .accessibilityLabel("No voice is arriving")
        } else { Circle().fill(.green).frame(width: 9, height: 9).accessibilityLabel("Recording") }
    }
}

/// The newest levels on the right.
struct WaveformView: View {
    let levels: [Float]
    let unheard: Bool

    static func height(_ level: Float) -> CGFloat { CGFloat(min(1, max(0.06, (level + 60) / 55))) }

    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.35)) { time in
            let lit = still || Int(time.date.timeIntervalSinceReferenceDate / 0.35) % 2 == 0
            bars(unheard ? .red.opacity(lit ? 1 : 0.2) : Palette.accent)
        }
        .accessibilityElement()
        .accessibilityLabel(unheard ? "No voice is arriving" : "Voice is arriving")
    }

    private func bars(_ color: Color) -> some View {
        Canvas { context, size in
            let step: CGFloat = 3
            for (age, level) in levels.reversed().enumerated() {
                let x = size.width - CGFloat(age + 1) * step
                guard x >= 0 else { break }
                let height = max(unheard ? size.height * 0.4 : 2, size.height * Self.height(level))
                let bar = CGRect(x: x, y: (size.height - height) / 2, width: 2, height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(color))
            }
        }
    }
}
