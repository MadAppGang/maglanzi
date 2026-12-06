import AppKit
import MolanziCore
import MolanziVoice
import SwiftUI
import UniformTypeIdentifiers

/// Recording calls, their transcripts, and where meetings come from.
struct MeetingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var center: MeetingCenter
    @StateObject private var player = MeetingAudioPlayer()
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
                ForEach(center.store.meetings) { meeting in
                    MeetingRow(model: model, center: center, player: player, meeting: meeting)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { player.stop() }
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
                Text("Records your microphone as Me and the Mac's sound as Them.").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { showsSettings.toggle() } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                .buttonStyle(MolanziButtonStyle(showsSettings ? .secondary : .subtle))
        }
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Meeting row

/// One meeting: its summary, recording, transcript and note.
private struct MeetingRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var center: MeetingCenter
    @ObservedObject var player: MeetingAudioPlayer
    let meeting: Meeting
    @State private var expanded = false
    @State private var editingTitle = false
    @State private var title = ""
    @FocusState private var titleFocused: Bool
    @State private var noting = false
    @State private var note = ""
    @State private var renaming: Int?
    @State private var speakerName = ""
    @State private var copied = false

    private static let preview = 4
    private var store: MeetingStore { center.store }
    private var work: MeetingWork? { store.work[meeting.id] }
    private var finished: Bool { meeting.end != nil }
    private var hasAudio: Bool { finished && !meeting.audio.isEmpty }
    private var canSummarize: Bool { finished && !meeting.segments.isEmpty && work == nil }
    private var summaryChoices: [(name: String, preset: DictationPreset)] {
        MeetingCenter.summaryChoices(model.device.hostKeymap?.actionLibrary ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let event = meeting.event, !event.attendees.isEmpty {
                Text("With " + event.attendees.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let work { progress(work) }
            if let failure = center.failures[meeting.id] {
                HStack(alignment: .firstTextBaseline) {
                    Label(model.displayError(failure), systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { center.dismissFailure(meeting.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(MolanziButtonStyle(.subtle)).accessibilityLabel("Dismiss error")
                }
            }
            if let warning = meeting.warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let summary = meeting.summary { summaryCard(summary) }
            if hasAudio { MeetingPlayerBar(player: player, meeting: meeting, store: store) }
            transcript
            noteView
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .onDisappear { if player.isCurrent(meeting.id) { player.stop() } }
    }

    // MARK: Header

    /// Always one line: the title shrinks first, then secondary buttons move into the "…" menu.
    private var header: some View {
        HStack(spacing: 10) {
            titleView.frame(minWidth: 120, alignment: .leading)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    if meeting.summary == nil, canSummarize { summarizeMenu("Summarize") }
                    againMenu
                    if !noting { Button(meeting.note == nil ? "Add note" : "Edit note") { startNote() } }
                    Button(copied ? "Copied" : "Copy") { copy() }
                    moreMenu(compact: false)
                }
                HStack(spacing: 2) {
                    againMenu
                    moreMenu(compact: true)
                }
                moreMenu(compact: true)
            }
            .layoutPriority(1)
        }
        .foregroundStyle(.secondary).buttonStyle(MolanziButtonStyle(.subtle))
    }

    private var subtitle: String {
        [MeetingCenter.when(meeting), meeting.app?.name].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var titleView: some View {
        if editingTitle {
            TextField("Title", text: $title).textFieldStyle(MolanziTextFieldStyle()).focused($titleFocused)
                .onSubmit { saveTitle() }
                .onExitCommand { editingTitle = false }
                .onChange(of: titleFocused) { _, focused in if !focused, editingTitle { saveTitle() } }
                .frame(maxWidth: 360)
        } else {
            Text(meeting.title).font(.headline).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.tail)
                .help("Double-click to rename")
                .onTapGesture(count: 2) { startRename() }
        }
    }

    @ViewBuilder private var againMenu: some View {
        if hasAudio, work == nil {
            Menu("Transcribe again") {
                ForEach(Array(model.meetingChoiceGroups.enumerated()), id: \.offset) { _, group in
                    Section(group.title) {
                        ForEach(Array(group.choices.enumerated()), id: \.offset) { _, choice in
                            Button(choice.name) { center.transcribeAgain(meeting.id, preset: choice.preset) }
                        }
                    }
                }
                let speakers = model.meetingChoices.filter { MeetingStore.canIdentifySpeakers($0.preset) }
                if !speakers.isEmpty {
                    Section("Transcribe and identify speakers") {
                        ForEach(Array(speakers.enumerated()), id: \.offset) { _, choice in
                            Button(choice.name) { center.transcribeAgain(meeting.id, preset: choice.preset, identifySpeakers: true) }
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }

    /// Summarizes with the model chosen in settings on click; the menu picks another.
    @ViewBuilder private func summarizeMenu(_ title: String) -> some View {
        let choices = summaryChoices
        if choices.isEmpty {
            Button(title) {}.disabled(true).help("Summaries need a dictation action with a text model.")
        } else if let preset = center.summaryPreset {
            Menu {
                summaryItems(choices)
            } label: { Text(title) } primaryAction: { center.summarize(meeting.id, preset: preset) }
                .menuStyle(.borderlessButton).fixedSize()
        } else {
            Menu(title) { summaryItems(choices) }.menuStyle(.borderlessButton).fixedSize()
        }
    }

    private func summaryItems(_ choices: [(name: String, preset: DictationPreset)]) -> some View {
        ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
            Button(choice.name) { center.summarize(meeting.id, preset: choice.preset) }
        }
    }

    private func moreMenu(compact: Bool) -> some View {
        Menu {
            if compact {
                if canSummarize {
                    let choices = summaryChoices
                    if choices.isEmpty {
                        Button("Summarize") {}.disabled(true)
                    } else {
                        Section(meeting.summary == nil ? "Summarize with" : "Summarize again with") { summaryItems(choices) }
                    }
                }
                Button(meeting.note == nil ? "Add note" : "Edit note") { startNote() }
                Button("Copy") { copy() }
            }
            Button("Rename") { startRename() }
            if let track = meeting.audio.first, hasAudio {
                Button("Show recording in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(track)]) }
            }
            Divider()
            Button("Delete meeting", role: .destructive) {
                if player.isCurrent(meeting.id) { player.stop() }
                store.remove(meeting.id)
            }
            .disabled(center.recorder.meeting?.id == meeting.id)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("More")
    }

    private func progress(_ work: MeetingWork) -> some View {
        HStack(spacing: 10) {
            Group {
                if let fraction = MeetingCenter.fraction(work) { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            }
            .tint(Palette.accent).frame(maxWidth: 240)
            Text(MeetingCenter.label(work)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { center.cancelWork(meeting.id) }.buttonStyle(MolanziButtonStyle(.subtle)).foregroundStyle(.secondary)
        }
    }

    // MARK: Summary

    private func summaryCard(_ summary: MeetingSummary) -> some View {
        let eventTitle = meeting.event?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Palette.accent)
                Text(eventTitle.isEmpty ? summary.title : eventTitle).font(.callout.weight(.semibold)).foregroundStyle(Palette.text).lineLimit(2)
                Spacer()
                if canSummarize { summarizeMenu("Summarize again").font(.caption).foregroundStyle(.secondary).buttonStyle(MolanziButtonStyle(.subtle)) }
            }
            if !summary.overview.isEmpty {
                Text(summary.overview).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            bullets("Topics", summary.topics)
            bullets("Results", summary.outcomes)
            bullets("Action items", summary.actionItems)
            Text("Summarized with " + summary.model + " · " + summary.created.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func bullets(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(Palette.accent)
                        Text(item).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                }
            }
        }
    }

    // MARK: Transcript

    @ViewBuilder private var transcript: some View {
        let segments = expanded ? meeting.segments : Array(meeting.segments.prefix(Self.preview))
        if segments.isEmpty {
            Text(finished ? "Nothing was said." : "Listening…").font(.callout).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in line(segment, index: index) }
        }
        if meeting.segments.count > Self.preview {
            Button(expanded ? "Show less" : "Whole transcript · \(meeting.segments.count - Self.preview) more") { expanded.toggle() }
                .buttonStyle(MolanziButtonStyle(.subtle)).foregroundStyle(.secondary).font(.caption)
        }
    }

    private func line(_ segment: MeetingSegment, index: Int) -> some View {
        let current = player.isCurrent(meeting.id) && player.playing && segment.start <= player.position && player.position < segment.end
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if hasAudio {
                Button(MeetingCenter.clock(segment.start)) { player.play(meeting, store: store, at: segment.start) }
                    .buttonStyle(.plain).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading).help("Play from here")
            }
            speakerLabel(segment, index: index)
            Text(segment.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(current ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private func speakerLabel(_ segment: MeetingSegment, index: Int) -> some View {
        let key = segment.speakerKey
        return Button {
            speakerName = meeting.speakerNames[key] ?? ""
            renaming = index
        } label: {
            Text(store.displayName(segment, in: meeting)).font(.caption.weight(.semibold)).foregroundStyle(Palette.speaker(key))
                .lineLimit(1).truncationMode(.tail)
        }
        .buttonStyle(.plain).frame(width: 90, alignment: .leading).help("Rename this speaker")
        .popover(isPresented: Binding(get: { renaming == index }, set: { if !$0 { renaming = nil } }), arrowEdge: .bottom) {
            renamePopover(key: key)
        }
    }

    private func renamePopover(key: String) -> some View {
        let picks = (meeting.event?.attendees ?? []).filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Name this speaker").font(.headline)
            TextField("Name", text: $speakerName).textFieldStyle(MolanziTextFieldStyle()).onSubmit { saveSpeaker(key) }
            if !picks.isEmpty {
                Text("From the invitation").font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(Array(picks.prefix(12).enumerated()), id: \.offset) { _, name in
                        Button(name) { speakerName = name; saveSpeaker(key) }.buttonStyle(MolanziButtonStyle(.subtle)).lineLimit(1)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { renaming = nil }.buttonStyle(MolanziButtonStyle())
                Button("Save") { saveSpeaker(key) }.buttonStyle(MolanziButtonStyle(.primary))
            }
        }
        .padding(14).frame(width: 300).background(Palette.surface)
    }

    // MARK: Note

    @ViewBuilder private var noteView: some View {
        if noting {
            TextField("Note", text: $note, prompt: Text("Write a note about this meeting"), axis: .vertical)
                .textFieldStyle(MolanziTextFieldStyle()).lineLimit(1...6)
            HStack {
                Spacer()
                Button("Cancel") { noting = false }.buttonStyle(MolanziButtonStyle())
                Button("Save note") { store.setNote(meeting.id, note: note); noting = false }.buttonStyle(MolanziButtonStyle(.primary))
            }
        } else if let text = meeting.note {
            Label { Text(text).textSelection(.enabled) } icon: { Image(systemName: "note.text").foregroundStyle(Palette.accent) }
                .font(.callout).padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    // MARK: Actions

    private func startRename() {
        title = meeting.title
        editingTitle = true
        titleFocused = true
    }

    private func saveTitle() {
        editingTitle = false
        store.rename(meeting.id, title: title)
    }

    private func startNote() {
        note = meeting.note ?? ""
        noting = true
    }

    private func saveSpeaker(_ key: String) {
        store.setSpeakerName(meeting.id, key: key, name: speakerName.trimmingCharacters(in: .whitespacesAndNewlines))
        renaming = nil
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(center.text(meeting), forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Player

/// Play and pause, the two channels as thin waveform lanes, and the time. Click or drag the lanes to seek.
private struct MeetingPlayerBar: View {
    @ObservedObject var player: MeetingAudioPlayer
    let meeting: Meeting
    let store: MeetingStore

    var body: some View {
        let current = player.isCurrent(meeting.id)
        let total = current && player.duration > 0 ? player.duration : MeetingCenter.audioLength(meeting)
        let position = current ? player.position : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button { player.toggle(meeting, store: store) } label: {
                    Image(systemName: current && player.playing ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 24)).foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain).accessibilityLabel(current && player.playing ? "Pause recording" : "Play recording")
                waveform(total: total, position: position)
                Text(MeetingCenter.clock(position) + " / " + MeetingCenter.clock(total))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
            if current, let error = player.error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .padding(8).background(Palette.raised.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func waveform(total: TimeInterval, position: TimeInterval) -> some View {
        let tracks = meeting.audio.sorted { $0.speaker == .me && $1.speaker != .me }
        return GeometryReader { area in
            Canvas { context, size in
                guard total > 0, !tracks.isEmpty else { return }
                let bins = max(1, Int(size.width / 3))
                let step = size.width / CGFloat(bins)
                let gap: CGFloat = 3
                let laneHeight = (size.height - gap * CGFloat(tracks.count - 1)) / CGFloat(tracks.count)
                let played = position / total
                for (laneIndex, track) in tracks.enumerated() {
                    let top = CGFloat(laneIndex) * (laneHeight + gap)
                    for (index, peak) in MeetingCenter.lane(track, bins: bins, total: total).enumerated() {
                        let height = max(1.5, laneHeight * CGFloat(min(1, peak.squareRoot())))
                        let bar = CGRect(x: CGFloat(index) * step, y: top + (laneHeight - height) / 2, width: max(1, step * 0.65), height: height)
                        let done = (Double(index) + 0.5) / Double(bins) < played
                        context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(done ? Palette.accent : Palette.text.opacity(0.35)))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                player.seek(meeting, store: store, to: Double(drag.location.x / max(1, area.size.width)) * total)
            })
        }
        .frame(height: 30).accessibilityHidden(true)
    }
}

extension Palette {
    /// Me in the accent; everyone else in the accent turned around the color wheel, so their tones sit with the theme.
    static func speaker(_ key: String) -> Color {
        guard let index = MeetingCenter.toneIndex(key) else { return accent }
        let base = NSColor(accent).usingColorSpace(.sRGB) ?? .white
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let turns: [CGFloat] = [0.5, 0.25, 0.75, 0.125]
        return Color(hue: Double((hue + turns[index % turns.count]).truncatingRemainder(dividingBy: 1)),
                     saturation: Double(max(saturation, 0.3)), brightness: Double(brightness))
    }
}

// MARK: - Settings

/// When to offer, how to transcribe and summarize, and which calendars name the meetings.
private struct MeetingSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var center: MeetingCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MeetingAppsSettings(center: center, detector: center.detector)
            Divider().overlay(Color.white.opacity(0.06))
            models
            Divider().overlay(Color.white.opacity(0.06))
            MeetingCalendarSettings(calendars: center.calendars)
            if !center.detector.ignoredApps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Never offered for").foregroundStyle(.secondary)
                    ForEach(center.detector.ignoredApps) { app in
                        HStack {
                            MeetingAppLabel(app: app)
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
        .onAppear { model.loadCloudSpeechModels() }
    }

    private var models: some View {
        let summaries = MeetingCenter.summaryChoices(model.device.hostKeymap?.actionLibrary ?? [])
        return VStack(alignment: .leading, spacing: 10) {
            Text("Transcription").font(.headline)
            HStack(spacing: 8) {
                Text("Transcribe with").foregroundStyle(.secondary)
                Menu(model.meetingChoices.first { $0.preset == center.preset }?.name ?? center.preset.speechModel) {
                    ForEach(Array(model.meetingChoiceGroups.enumerated()), id: \.offset) { _, group in
                        Section(group.title) {
                            ForEach(Array(group.choices.enumerated()), id: \.offset) { _, choice in
                                Button(choice.name) { center.preset = choice.preset }
                            }
                        }
                    }
                }.menuStyle(.borderlessButton).fixedSize()
                Text(center.preset.speechProvider == .local ? "Local models keep the call on this Mac."
                     : "Audio is sent to " + DictationEditor.providerName(center.preset.speechProvider) + ".")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text("Summarize with").foregroundStyle(.secondary)
                if summaries.isEmpty {
                    Text("Summaries need a dictation action with a text model.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Menu(summaries.first { $0.preset == center.summaryPreset }?.name ?? center.summaryPreset?.textModel ?? "Don't summarize") {
                        Button("Don't summarize") { center.summaryPreset = nil }
                        Divider()
                        ForEach(Array(summaries.enumerated()), id: \.offset) { _, choice in
                            Button(choice.name) { center.summaryPreset = choice.preset }
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                    if center.summaryPreset != nil {
                        Text("Every finished meeting is summarized.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// The master switch for offers and the apps whose microphone use brings one up.
private struct MeetingAppsSettings: View {
    @ObservedObject var center: MeetingCenter
    @ObservedObject var detector: MeetingDetector

    var body: some View {
        let rows = MeetingCenter.appRows(listened: detector.listenedApps, suggested: MeetingDetector.suggestedApps) {
            MeetingAppLabel.location($0) != nil
        }
        let recent = detector.recentApps.filter { !listens($0) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Offer to transcribe calls").font(.headline)
                Spacer()
                Toggle("Offer to transcribe calls", isOn: $center.offers).labelsHidden().toggleStyle(.switch).tint(Palette.accent)
            }
            Text("An offer appears when one of these apps starts using the microphone.").font(.caption).foregroundStyle(.secondary)
            Group {
                appGrid(rows)
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Recently used the microphone").font(.callout.weight(.semibold))
                        Text("Tick an app to offer transcription when it uses the microphone.").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                    appGrid(recent)
                }
                Button("Add app…") { addApp() }.buttonStyle(MolanziButtonStyle())
            }
            .disabled(!center.offers)
        }
    }

    private func listens(_ app: MeetingApp) -> Bool { detector.listenedApps.contains { $0.id == app.id } }

    /// Apps as checkboxes in columns; a ticked one is listened to.
    private func appGrid(_ apps: [MeetingApp]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(apps) { app in
                Toggle(isOn: Binding(get: { listens(app) }, set: { detector.setListening(app, $0) })) {
                    MeetingAppLabel(app: app)
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Listen"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let bundle = Bundle(url: url)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            detector.setListening(MeetingApp(id: bundle?.bundleIdentifier ?? url.path, name: name), true)
        }
    }
}

/// An app's icon and name.
private struct MeetingAppLabel: View {
    let app: MeetingApp

    var body: some View {
        HStack(spacing: 6) {
            if let url = Self.location(app) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 16, height: 16)
            } else {
                Image(systemName: app.isBrowser ? "globe" : "app").foregroundStyle(.secondary).frame(width: 16, height: 16)
            }
            Text(app.name).lineLimit(1)
        }
    }

    /// Where the app is installed, or nil when it is not.
    static func location(_ app: MeetingApp) -> URL? {
        if app.id.hasPrefix("/") { return FileManager.default.fileExists(atPath: app.id) ? URL(fileURLWithPath: app.id) : nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id)
    }
}

/// Whether calendars name the meetings, and which ones, grouped by account.
private struct MeetingCalendarSettings: View {
    @ObservedObject var calendars: MeetingCalendars

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Calendars").font(.headline)
                Spacer()
                Toggle("Use calendars", isOn: $calendars.enabled).labelsHidden().toggleStyle(.switch).tint(Palette.accent)
            }
            Text("Meetings take their title and attendees from the event happening now.").font(.caption).foregroundStyle(.secondary)
            if calendars.enabled { content }
            if let error = calendars.error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private var content: some View {
        let all = Set(calendars.accounts.flatMap(\.calendars).map(\.id))
        let mac = calendars.accounts.filter { !isGoogle($0) }
        let google = calendars.accounts.filter(isGoogle)
        VStack(alignment: .leading, spacing: 8) {
            sourceHeader("Mac calendars", systemImage: "laptopcomputer") {
                if calendars.useMac, calendars.access == .granted {
                    smallButton("Remove") { calendars.useMac = false }
                }
            }
            if !calendars.useMac || calendars.access == .notDetermined {
                HStack(spacing: 8) {
                    Button("Use my Mac calendars") { Task { await calendars.requestAccess() } }.buttonStyle(MolanziButtonStyle())
                    Text("Calendars from System Settings > Internet Accounts.").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.leading, 22)
            } else if calendars.access == .denied {
                HStack(spacing: 8) {
                    Text("Molanzi may not read your Mac calendars.").font(.caption).foregroundStyle(.orange)
                    Button("Open Privacy settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
                    }.buttonStyle(MolanziButtonStyle())
                }
                .padding(.leading, 22)
            } else if mac.isEmpty {
                Text("No calendars on this Mac yet.").font(.caption).foregroundStyle(.secondary).padding(.leading, 22)
            } else {
                ForEach(mac) { account in accountGroup(account, all: all, indent: 22) }
            }
        }
        Divider().padding(.vertical, 2)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(google) { account in
                sourceHeader(account.name, systemImage: "globe") { googleControls(account.name) }
                accountGroup(account, all: all, indent: 22, titled: false)
            }
            HStack(spacing: 8) {
                Button(calendars.signingIn ? "Waiting for Google…" : "Connect Google account…") {
                    Task { await calendars.signInToGoogle() }
                }
                .buttonStyle(MolanziButtonStyle())
                .disabled(calendars.signingIn || calendars.google == nil)
                Button("Refresh") { Task { await calendars.refresh() } }.buttonStyle(MolanziButtonStyle(.subtle))
                Text("Google opens in your browser. Molanzi only reads events.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await calendars.refresh() }
    }

    private func sourceHeader<Trailing: View>(_ title: String, systemImage: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: systemImage).font(.callout.weight(.semibold))
            trailing()
        }
    }

    /// One account's calendars as checkboxes; Mac accounts get their own name as a subheading.
    private func accountGroup(_ account: CalendarAccount, all: Set<String>, indent: CGFloat, titled: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if titled {
                Text(account.name.isEmpty ? "On this Mac" : account.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(account.calendars) { calendar in
                    Toggle(calendar.title, isOn: Binding(
                        get: { calendars.chosen?.contains(calendar.id) ?? true },
                        set: { calendars.chosen = MeetingCenter.choosing(calendar.id, on: $0, chosen: calendars.chosen, all: all) }))
                        .toggleStyle(.checkbox)
                }
            }
        }
        .padding(.leading, indent)
    }

    /// A text-sized button that keeps a header row as tall as its title.
    private func smallButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(Palette.accent)
    }

    private func isGoogle(_ account: CalendarAccount) -> Bool { account.id.hasPrefix(GoogleCalendarSource.idPrefix) }

    @ViewBuilder private func googleControls(_ email: String) -> some View {
        Text("Google").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        if calendars.googleExpired.contains(email) {
            Text("Signed out").font(.caption).foregroundStyle(.orange)
            smallButton("Sign in again") { Task { await calendars.signInToGoogle(email) } }.disabled(calendars.signingIn)
        }
        smallButton("Remove") { Task { await calendars.removeGoogle(email) } }
    }
}
