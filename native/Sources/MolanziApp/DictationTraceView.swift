import Charts
import MolanziVoice
import SwiftUI

/// One bar of the trace.
struct TraceSpan: Identifiable, Equatable {
    enum Lane: Int, CaseIterable { case audio, screen, speech, text, delivery }
    var lane: Lane
    var start: Double
    /// When output began; before it the stage only waits.
    var output: Double?
    var end: Double
    var failed = false
    /// When earlier requests began whose results were not used.
    var dropped: [Double] = []
    var id: Lane { lane }
    var duration: Double { max(0, end - start) }

    static func make(_ steps: [DictationStep]) -> [TraceSpan] {
        func first(_ kind: DictationStep.Kind) -> Double? { steps.first { $0.kind == kind }?.at }
        guard let begin = first(.recording), let last = steps.map(\.at).max() else { return [] }
        let failures = steps.filter { $0.kind == .failed }.map(\.at)
        func span(_ lane: Lane, _ start: Double, _ output: Double?, _ end: Double?) -> TraceSpan {
            let stop = end ?? failures.first { $0 >= start } ?? last
            return TraceSpan(lane: lane, start: start, output: output.map { min(max($0, start), stop) }, end: max(start, stop), failed: end == nil)
        }
        var spans = [span(.audio, begin, begin, first(.released))]
        // Read from the start of recording; failed when nothing could be read.
        let screen = steps.filter { DictationStep.Kind.screenKinds.contains($0.kind) }
        if let end = screen.map(\.at).max() {
            spans.append(TraceSpan(lane: .screen, start: begin, output: begin, end: max(begin, end), failed: first(.screen) == nil))
        }
        if first(.connected) != nil || first(.hearing) != nil {
            spans.append(span(.speech, begin, first(.hearing), first(.transcript)))
        } else if let sent = first(.sentAudio) {
            spans.append(span(.speech, sent, first(.hearing), first(.transcript)))
        }
        if let sent = first(.sentText) {
            var text = span(.text, sent, first(.correcting), first(.corrected))
            text.dropped = steps.filter { $0.kind == .draft && $0.at < sent - 0.02 }.map(\.at)
            spans.append(text)
        }
        if let delivered = first(.delivered),
           let ready = [first(.corrected) ?? failures.last, first(.transcript)].compactMap({ $0 }).max() {
            spans.append(span(.delivery, min(ready, delivered), min(ready, delivered), delivered))
        }
        return spans
    }
}

extension TraceSpan.Lane {
    var title: String {
        switch self {
        case .audio: return "You speak"
        case .screen: return "Screen"
        case .speech: return "Speech model"
        case .text: return "Text model"
        case .delivery: return "Paste and copy"
        }
    }
    var color: Color {
        switch self {
        case .audio: return Color(red: 0.224, green: 0.529, blue: 0.898)
        case .screen: return Color(red: 0.827, green: 0.329, blue: 0.62)
        case .speech: return Color(red: 0.098, green: 0.62, blue: 0.439)
        case .text: return Color(red: 0.788, green: 0.522, blue: 0)
        case .delivery: return Color(red: 0.565, green: 0.522, blue: 0.914)
        }
    }
    var icon: String {
        switch self {
        case .audio: return "mic.fill"
        case .screen: return "macwindow"
        case .speech: return "waveform"
        case .text: return "text.badge.checkmark"
        case .delivery: return "doc.on.clipboard"
        }
    }
    var kinds: Set<DictationStep.Kind> {
        switch self {
        case .audio: return [.recording, .microphone, .released]
        case .screen: return DictationStep.Kind.screenKinds
        case .speech: return [.connected, .sentAudio, .transcript, .fallback, .hearing]
        case .text: return [.sentInstructions, .sentText, .corrected, .usage, .correcting, .draft]
        case .delivery: return [.delivered]
        }
    }
}

/// Where the time went: one row per stage on a shared time axis.
struct TraceWaterfall: View {
    let steps: [DictationStep]
    @Binding var selection: TraceSpan.Lane?
    @State private var hovered: TraceSpan.Lane?
    private let label: CGFloat = 130
    private let value: CGFloat = 62

    var body: some View {
        let spans = TraceSpan.make(steps)
        let total = max(spans.map(\.end).max() ?? 0, 0.1)
        let released = steps.first { $0.kind == .released }?.at
        VStack(alignment: .leading, spacing: 4) {
            ForEach(spans) { span in
                Button { selection = selection == span.lane ? nil : span.lane } label: { row(span, total, released) }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? span.lane : hovered == span.lane ? nil : hovered }
                    .help(summary(span))
                    .accessibilityLabel(span.lane.title + ", " + summary(span))
            }
            axis(total, released)
            HStack(spacing: 14) {
                legend(0.35, "Waiting")
                legend(1, "Working")
                Text("Select a row to see what was sent and received.")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.leading, label + 10)
        }
    }

    private func legend(_ opacity: Double, _ name: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(opacity)).frame(width: 16, height: 8)
            Text(name)
        }
    }

    private func summary(_ span: TraceSpan) -> String {
        var parts = [String(format: "from %.2f s to %.2f s", span.start, span.end)]
        if let output = span.output, output > span.start + 0.005 {
            parts.append(String(format: "first words after %.2f s", output - span.start))
        }
        if !span.dropped.isEmpty { parts.append("\(span.dropped.count) earlier corrections replaced") }
        if span.failed { parts.append("not completed") }
        return parts.joined(separator: ", ")
    }

    private func row(_ span: TraceSpan, _ total: Double, _ released: Double?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: span.failed ? "exclamationmark.circle.fill" : span.lane.icon)
                    .foregroundStyle(span.failed ? Color.orange : span.lane.color).frame(width: 18)
                Text(span.lane.title).font(.callout)
                Spacer(minLength: 0)
            }.frame(width: label)
            GeometryReader { area in
                let scale = area.size.width / total
                let output = span.output ?? span.end
                // Waiting and working are separated by a small gap.
                let waiting = (output - span.start) * scale
                let working = (span.end - output) * scale
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.04)).frame(height: 18)
                    if let released {
                        Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: area.size.height).offset(x: released * scale)
                    }
                    ForEach(span.dropped, id: \.self) { at in
                        RoundedRectangle(cornerRadius: 1).fill(span.lane.color.opacity(0.35)).frame(width: 3, height: 18).offset(x: at * scale)
                    }
                    if waiting > 0.5 {
                        RoundedRectangle(cornerRadius: 4).fill(span.lane.color.opacity(0.35))
                            .frame(width: max(2, waiting - (working > 4 ? 2 : 0)), height: 18).offset(x: span.start * scale)
                    }
                    if working > 0.5 || waiting <= 0.5 {
                        RoundedRectangle(cornerRadius: 4).fill(span.lane.color)
                            .frame(width: max(3, working), height: 18)
                            .offset(x: min(output * scale, area.size.width - max(3, working)))
                    }
                }
                .frame(maxHeight: .infinity)
            }.frame(height: 26)
            Text(String(format: "%.2f s", span.duration)).font(.callout.monospacedDigit()).frame(width: value, alignment: .trailing)
        }
        .padding(.vertical, 1)
        .background(.white.opacity(selection == span.lane ? 0.1 : hovered == span.lane ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func axis(_ total: Double, _ released: Double?) -> some View {
        GeometryReader { area in
            let scale = area.size.width / total
            Text("0 s").position(x: 10, y: 8)
            Text(String(format: "%.1f s", total)).position(x: area.size.width - 14, y: 8)
            if let released, released * scale > 70, released * scale < area.size.width - 80 {
                Text(String(format: "stopped %.1f s", released)).position(x: released * scale, y: 8)
            }
        }
        .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
        .frame(height: 16).padding(.leading, label + 10).padding(.trailing, value + 10)
    }
}

/// How fast words arrived from each model.
struct TraceGrowth: View {
    struct Point: Identifiable, Equatable {
        var id: Int
        var series: String
        var at: Double
        var count: Int
    }
    static let heard = "Heard", corrected = "Corrected"
    let steps: [DictationStep]
    @State private var time: Double?

    /// Empty when neither model streamed.
    static func points(_ steps: [DictationStep]) -> [Point] {
        var result: [Point] = []
        func add(_ name: String, _ partial: DictationStep.Kind, _ full: DictationStep.Kind, from: Double?) {
            let found = steps.filter { $0.kind == partial || $0.kind == full }
            guard found.contains(where: { $0.kind == partial }), let from else { return }
            result.append(Point(id: result.count, series: name, at: from, count: 0))
            for step in found { result.append(Point(id: result.count, series: name, at: step.at, count: step.text.count)) }
        }
        add(heard, .hearing, .transcript, from: steps.first { $0.kind == .recording }?.at)
        add(corrected, .correcting, .corrected, from: steps.first { $0.kind == .sentText }?.at)
        return result
    }

    var body: some View {
        let points = Self.points(steps)
        if !points.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Characters received over time").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Chart {
                    ForEach(points) { point in
                        LineMark(x: .value("Seconds", point.at), y: .value("Characters", point.count))
                            .foregroundStyle(by: .value("Text", point.series))
                            .interpolationMethod(.stepEnd)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                    if let time {
                        RuleMark(x: .value("Seconds", time)).foregroundStyle(.white.opacity(0.4))
                            .annotation(position: .top, overflowResolution: .init(x: .fit, y: .fit)) { tooltip(points, time) }
                    }
                }
                .chartForegroundStyleScale([Self.heard: TraceSpan.Lane.speech.color, Self.corrected: TraceSpan.Lane.text.color])
                .chartXScale(domain: 0...max(steps.map(\.at).max() ?? 0, 0.1))
                .chartXSelection(value: $time)
                .chartXAxis { AxisMarks { value in
                    AxisGridLine().foregroundStyle(.white.opacity(0.06))
                    AxisValueLabel { if let seconds = value.as(Double.self) { Text(String(format: "%.1f s", seconds)) } }
                } }
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.06))
                    AxisValueLabel()
                } }
                .chartLegend(position: .top, alignment: .leading)
                .frame(height: 150)
            }
            .padding(10).background(Palette.raised.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func tooltip(_ points: [Point], _ time: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "%.2f s", time)).fontWeight(.semibold)
            ForEach([Self.heard, Self.corrected], id: \.self) { name in
                if let point = points.last(where: { $0.series == name && $0.at <= time }) { Text("\(name): \(point.count)") }
            }
        }
        .font(.caption.monospacedDigit()).padding(6)
        .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 6))
    }
}
