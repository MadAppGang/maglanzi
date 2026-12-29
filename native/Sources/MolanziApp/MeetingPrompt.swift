import AppKit
import Combine
import MolanziVoice
import SwiftUI

/// A card in the top right corner: the offer to transcribe a call, then the running recording with its stop button.
@MainActor
final class MeetingPrompt {
    private let panel: NSPanel
    private let center: MeetingCenter
    private var subscription: AnyCancellable?

    init(center: MeetingCenter) {
        self.center = center
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 96),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: MeetingPromptView(center: center))
        subscription = center.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.update() }
        }
    }

    private func update() {
        let visible = center.recorder.meeting != nil || (center.detector.offer != nil && center.offers)
        guard visible else { panel.orderOut(nil); return }
        fit()
        if !panel.isVisible { place() }
        panel.orderFrontRegardless()
    }

    /// Resizes the panel to its content, keeping the top right corner in place.
    private func fit() {
        guard let content = panel.contentView else { return }
        let size = content.fittingSize
        guard size.height > 0, size != panel.frame.size else { return }
        let top = panel.frame.maxY, right = panel.frame.maxX
        panel.setFrame(NSRect(x: right - size.width, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    private func place() {
        guard let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.maxY - panel.frame.height - 12))
    }
}

struct MeetingPromptView: View {
    @ObservedObject var center: MeetingCenter

    var body: some View {
        Group {
            if let meeting = center.recorder.meeting {
                recording(meeting)
            } else if let app = center.detector.offer {
                offer(app)
            }
        }
        .padding(14)
        .frame(width: 380, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(white: 0.11).opacity(0.97), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.1), lineWidth: 1))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    private func offer(_ app: MeetingApp) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill").foregroundStyle(Palette.accent).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transcribe this call?").font(.system(size: 13, weight: .semibold))
                    Text(app.name + " is using the microphone.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if center.isStarting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Starting the recording…").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 34)
            } else {
                HStack(spacing: 8) {
                    Button("Transcribe") { center.record(app: app) }.buttonStyle(MolanziButtonStyle(.primary))
                    Button("Not now") { center.detector.dismiss() }.buttonStyle(MolanziButtonStyle())
                    if app.canBeIgnored {
                        Button("Never for " + app.name) { center.detector.ignore(app) }.buttonStyle(MolanziButtonStyle(.subtle))
                    }
                }.font(.caption)
            }
        }
    }

    private func recording(_ meeting: Meeting) -> some View {
        let progress = center.recorder.progress
        let finishing = center.recorder.isFinishing
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                RecordingBadge(elapsed: progress.elapsed, finishing: finishing)
                Spacer(minLength: 8)
                Button("Next call") { center.nextCall() }
                    .buttonStyle(MolanziButtonStyle(.subtle)).font(.system(size: 12)).disabled(finishing)
                    .help("End this meeting here and record the rest as a new one")
                Button { center.finish() } label: {
                    Label(finishing ? "Finishing…" : "Stop", systemImage: finishing ? "hourglass" : "stop.fill")
                }
                .buttonStyle(StopButtonStyle()).disabled(finishing)
                .help("Stop recording and transcribe the rest of the call")
            }
            Text(meeting.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            HStack(spacing: 18) {
                MeetingMeter(name: "Me", symbol: "mic.fill", level: progress.levels[.me] ?? 0)
                MeetingMeter(name: "Them", symbol: "speaker.wave.2.fill", level: progress.levels[.them] ?? 0)
                Spacer()
            }
            if let warning = progress.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            transcript(meeting)
        }
    }

    /// The newest words of the call: streamed by a live model when it is keeping up, otherwise the last transcribed pieces.
    @ViewBuilder
    private func transcript(_ meeting: Meeting) -> some View {
        let lines = Self.recentLines(meeting, live: center.recorder.live)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    (Text(MeetingCenter.speaker(line.speaker)).fontWeight(.semibold).foregroundColor(.white.opacity(0.85))
                        + Text("  " + line.text).foregroundColor(.white.opacity(index == lines.count - 1 ? 0.75 : 0.5)))
                        .font(.system(size: 12)).lineLimit(index == lines.count - 1 ? 3 : 1).truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .animation(.easeOut(duration: 0.15), value: lines.map(\.text))
        }
    }

    struct Line: Equatable {
        var speaker: MeetingSpeaker
        var text: String
    }

    /// Live text counts while it arrived in the last few seconds; a live connection that dropped falls back to the pieces.
    static func recentLines(_ meeting: Meeting, live: [MeetingSpeaker: MeetingLiveText], now: Date = Date()) -> [Line] {
        let fresh = live.filter { now.timeIntervalSince($0.value.at) < 10 }
        if !fresh.isEmpty {
            return fresh.sorted { $0.value.at < $1.value.at }.map { Line(speaker: $0.key, text: spoken($0.value.text)) }
                .filter { !$0.text.isEmpty }
        }
        let said = meeting.segments.map { Line(speaker: $0.speaker, text: spoken($0.text)) }.filter { !$0.text.isEmpty }
        // Consecutive pieces of one speaker read as one line.
        var lines: [Line] = []
        for line in said.suffix(6) {
            if let last = lines.last, last.speaker == line.speaker { lines[lines.count - 1].text += " " + line.text } else { lines.append(line) }
        }
        return Array(lines.suffix(3))
    }

    /// The words of a line without annotations such as "[noise]" or "[music]".
    static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The pulsing recording dot with the elapsed time.
private struct RecordingBadge: View {
    let elapsed: TimeInterval
    let finishing: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(finishing ? .secondary : Color.red)
                .symbolEffect(.pulse, options: .repeating, isActive: !finishing)
            Text(finishing ? "FINISHING" : "REC").font(.system(size: 10, weight: .bold)).tracking(0.8)
                .foregroundStyle(finishing ? .secondary : Color.red)
            Text(Duration.seconds(elapsed).formatted(.time(pattern: elapsed >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                .font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background((finishing ? Color.white : Color.red).opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// A segmented level meter for one side of the call; its label brightens while that side speaks.
private struct MeetingMeter: View {
    let name: String
    let symbol: String
    let level: Float
    private let segments = 8

    var body: some View {
        // Square root spreads quiet speech over more segments.
        let lit = Int((Double(min(1, max(0, level))).squareRoot() * Double(segments)).rounded())
        let speaking = lit >= 2
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10)).frame(width: 14)
            Text(name).font(.system(size: 11, weight: .medium))
            HStack(spacing: 2) {
                ForEach(0..<segments, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(index < lit ? Palette.accent.opacity(0.55 + 0.45 * Double(index) / Double(segments)) : .white.opacity(0.12))
                        .frame(width: 4, height: 4 + CGFloat(index))
                }
            }
            .frame(height: 12, alignment: .bottom)
            .animation(.easeOut(duration: 0.12), value: lit)
        }
        .foregroundStyle(.white.opacity(speaking ? 0.9 : 0.5))
        .animation(.easeOut(duration: 0.2), value: speaking)
        .accessibilityElement().accessibilityLabel(name + (speaking ? " speaking" : " quiet"))
    }
}

/// A red button for ending the recording.
private struct StopButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 12).frame(minHeight: 28)
            .foregroundStyle(.white)
            .background(Color.red.opacity(enabled ? (hovering || configuration.isPressed ? 0.9 : 0.72) : 0.25), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

/// How loud one side of the call is right now.
struct MeetingLevel: View {
    let name: String
    let level: Float

    var body: some View {
        HStack(spacing: 4) {
            Text(name).font(.caption2).foregroundStyle(.secondary)
            GeometryReader { box in
                Capsule().fill(.white.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Capsule().fill(Palette.accent).frame(width: box.size.width * CGFloat(min(1, max(0, level))))
                    }
            }.frame(width: 44, height: 4)
        }
        .accessibilityElement().accessibilityLabel(name + " level")
    }
}
