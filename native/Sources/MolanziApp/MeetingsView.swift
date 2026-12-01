import AppKit
import MolanziCore
import MolanziVoice
import SwiftUI

/// Recording calls, their transcripts, and where meetings come from.
struct MeetingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var center: MeetingCenter
    @State private var expanded: Set<UUID> = []
    @State private var noting: UUID?
    @State private var note = ""
    @State private var showsSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let error = center.error ?? center.store.error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if showsSettings { MeetingSettings(model: model, center: center) }
            if center.store.meetings.isEmpty {
                Text("No meetings yet. Start one here, or accept the offer that appears when a call starts.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 50)
            }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(center.store.meetings) { row($0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let meeting = center.recorder.meeting {
                Circle().fill(.red).frame(width: 9, height: 9)
                Text(meeting.title).font(.headline).lineLimit(1)
                Text(Duration.seconds(center.recorder.progress.elapsed).formatted(.time(pattern: .minuteSecond)))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                MeetingLevel(name: "Me", level: center.recorder.progress.levels[.me] ?? 0)
                MeetingLevel(name: "Them", level: center.recorder.progress.levels[.them] ?? 0)
                Button(center.recorder.isFinishing ? "Finishing…" : "Stop") { center.finish() }
                    .buttonStyle(MolanziButtonStyle(.primary)).disabled(center.recorder.isFinishing)
            } else {
                Button { center.record() } label: { Label("Transcribe a meeting", systemImage: "record.circle") }
                    .buttonStyle(MolanziButtonStyle(.primary))
                Text("Records your microphone as Me and the Mac's sound as Them.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showsSettings.toggle() } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                .buttonStyle(MolanziButtonStyle(showsSettings ? .secondary : .subtle))
        }
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private func row(_ meeting: Meeting) -> some View {
        let open = expanded.contains(meeting.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(meeting.title).font(.headline).lineLimit(1)
                Text(Self.when(meeting)).font(.caption).foregroundStyle(.secondary)
                if let app = meeting.app { Text(app.name).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(open ? "Less" : "Whole transcript") { if expanded.remove(meeting.id) == nil { expanded.insert(meeting.id) } }
                    .disabled(meeting.segments.count <= 4)
                if center.retranscribing.contains(meeting.id) {
                    ProgressView().controlSize(.small)
                } else if meeting.end != nil, !meeting.audio.isEmpty {
                    Menu("Transcribe again") {
                        ForEach(Array(model.meetingChoices.enumerated()), id: \.offset) { _, choice in
                            Button(choice.name) { center.transcribeAgain(meeting.id, preset: choice.preset) }
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                }
                Button(noting == meeting.id ? "Writing note…" : meeting.note == nil ? "Add note" : "Edit note") {
                    noting = meeting.id; note = meeting.note ?? ""
                }.disabled(noting == meeting.id)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(MeetingCenter.text(meeting), forType: .string)
                }
                Button { center.store.remove(meeting.id) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete meeting").disabled(center.recorder.meeting?.id == meeting.id)
            }
            .foregroundStyle(.secondary).buttonStyle(MolanziButtonStyle(.subtle))
            if let event = meeting.event, !event.attendees.isEmpty {
                Text("With " + event.attendees.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let warning = meeting.warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            let segments = open ? meeting.segments : Array(meeting.segments.prefix(4))
            if segments.isEmpty {
                Text(meeting.end == nil ? "Listening…" : "Nothing was said.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(MeetingCenter.speaker(segment.speaker)).font(.caption.weight(.semibold))
                        .foregroundStyle(segment.speaker == .me ? Palette.accent : .secondary).frame(width: 40, alignment: .leading)
                    Text(segment.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !open, meeting.segments.count > 4 {
                Text("\(meeting.segments.count - 4) more").font(.caption).foregroundStyle(.secondary)
            }
            if noting == meeting.id {
                TextField("Note", text: $note, prompt: Text("Write a note about this meeting"), axis: .vertical)
                    .textFieldStyle(MolanziTextFieldStyle()).lineLimit(1...6)
                HStack {
                    Spacer()
                    Button("Cancel") { noting = nil }.buttonStyle(MolanziButtonStyle())
                    Button("Save note") { center.store.setNote(meeting.id, note: note); noting = nil }.buttonStyle(MolanziButtonStyle(.primary))
                }
            } else if let text = meeting.note {
                Label { Text(text).textSelection(.enabled) } icon: { Image(systemName: "note.text").foregroundStyle(Palette.accent) }
                    .font(.callout).padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    static func when(_ meeting: Meeting) -> String {
        let start = meeting.start.formatted(date: .abbreviated, time: .shortened)
        guard let end = meeting.end else { return start }
        let minutes = max(1, Int(end.timeIntervalSince(meeting.start) / 60))
        return start + " · \(minutes) min"
    }
}

/// When to offer, how to transcribe, and which calendars name the meetings.
private struct MeetingSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var center: MeetingCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Offer to transcribe when another app starts using the microphone", isOn: $center.offers).toggleStyle(.checkbox)
            HStack(spacing: 8) {
                Text("Transcribe with").foregroundStyle(.secondary)
                Menu(model.meetingChoices.first { $0.preset == center.preset }?.name ?? center.preset.speechModel) {
                    ForEach(Array(model.meetingChoices.enumerated()), id: \.offset) { _, choice in
                        Button(choice.name) { center.preset = choice.preset }
                    }
                }.menuStyle(.borderlessButton).fixedSize()
                Text("A local model keeps the call on this Mac.").font(.caption).foregroundStyle(.secondary)
            }
            calendars
            if !center.detector.ignoredApps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Never offered for").foregroundStyle(.secondary)
                    ForEach(center.detector.ignoredApps) { app in
                        HStack {
                            Text(app.name)
                            Button("Offer again") { center.detector.unignore(app.id) }.buttonStyle(MolanziButtonStyle(.subtle))
                        }
                    }
                }
            }
            Text("System audio needs macOS 14.2 or later; macOS asks for permission at the first meeting. Without it, only your microphone is transcribed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var calendars: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Calendars").font(.headline)
            switch center.calendars.access {
            case .notDetermined:
                HStack {
                    Text("Meetings take their title and attendees from the event happening now. Every account on this Mac counts, including several Google accounts added in System Settings → Internet Accounts.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Use my calendars") { Task { await center.calendars.requestAccess() } }.buttonStyle(MolanziButtonStyle())
                }
            case .denied:
                HStack {
                    Text("Molanzi may not read your calendars.").font(.caption).foregroundStyle(.orange)
                    Button("Open Privacy settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
                    }.buttonStyle(MolanziButtonStyle())
                }
            case .granted:
                if center.calendars.accounts.isEmpty {
                    Text("No calendars on this Mac. Add a Google account in System Settings → Internet Accounts.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(center.calendars.accounts) { account in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.name).font(.callout.weight(.semibold))
                        ForEach(account.calendars) { calendar in
                            Toggle(calendar.title, isOn: Binding(
                                get: { center.calendars.chosen?.contains(calendar.id) ?? true },
                                set: { on in
                                    var chosen = center.calendars.chosen ?? Set(center.calendars.accounts.flatMap(\.calendars).map(\.id))
                                    if on { chosen.insert(calendar.id) } else { chosen.remove(calendar.id) }
                                    center.calendars.chosen = chosen
                                })).toggleStyle(.checkbox)
                        }
                    }
                }
                Button("Refresh calendars") { Task { await center.calendars.refresh() } }.buttonStyle(MolanziButtonStyle(.subtle))
            }
            if let error = center.calendars.error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
    }
}
