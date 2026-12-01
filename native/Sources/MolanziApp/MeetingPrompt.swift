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
        if !panel.isVisible { place() }
        panel.orderFrontRegardless()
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
        .frame(width: 380, height: 96, alignment: .leading)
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
            HStack(spacing: 8) {
                Button("Transcribe") { center.record(app: app) }.buttonStyle(MolanziButtonStyle(.primary))
                Button("Not now") { center.detector.dismiss() }.buttonStyle(MolanziButtonStyle())
                if app.canBeIgnored {
                    Button("Never for " + app.name) { center.detector.ignore(app) }.buttonStyle(MolanziButtonStyle(.subtle))
                }
            }.font(.caption)
        }
    }

    private func recording(_ meeting: Meeting) -> some View {
        HStack(spacing: 12) {
            Circle().fill(.red).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 5) {
                Text(meeting.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                HStack(spacing: 10) {
                    Text(Duration.seconds(center.recorder.progress.elapsed).formatted(.time(pattern: .minuteSecond)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    MeetingLevel(name: "Me", level: center.recorder.progress.levels[.me] ?? 0)
                    MeetingLevel(name: "Them", level: center.recorder.progress.levels[.them] ?? 0)
                }
                if let last = meeting.segments.last {
                    Text(MeetingCenter.speaker(last.speaker) + ": " + last.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button(center.recorder.isFinishing ? "Finishing…" : "Stop") { center.finish() }
                .buttonStyle(MolanziButtonStyle()).disabled(center.recorder.isFinishing)
        }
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
