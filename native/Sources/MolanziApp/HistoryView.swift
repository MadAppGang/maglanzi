import AppKit
import AVFoundation
import MolanziCore
import MolanziVoice
import SwiftUI

struct HistoryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var history: DictationHistory
    @ObservedObject var fixes: DictationFixes
    @State private var query = ""
    @State private var confirmsClear = false
    @State private var expanded: Set<UUID> = []
    @State private var unfolded: Set<UUID> = []
    @State private var copied: UUID?
    @State private var editing: UUID?
    @State private var edit = ""
    @State private var learned: (id: UUID, text: String)?
    @State private var noting: UUID?
    @State private var note = ""

    private static let storageHelp = "Keeps the last \(DictationHistory.limit) transcripts with their recordings and everything sent to and received from the models, on this Mac only. The oldest audio is removed above 1 GB. API keys are not kept."

    var body: some View {
        let records = history.matching(query)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                searchField
                OnAirBar(model: model)
                Spacer(minLength: 0)
                optionsMenu
            }
            summary(shown: records.count)
            if let error = history.error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if let error = fixes.error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if !fixes.corrections.isEmpty || !fixes.terms.isEmpty { LearnedFixes(fixes: fixes) }
            if records.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: history.records.isEmpty ? "waveform" : "magnifyingglass")
                        .font(.system(size: 28, weight: .light)).accessibilityHidden(true)
                    Text(history.records.isEmpty ? "No transcripts yet. Dictations from the device appear here." : "No transcript matches the search.")
                }
                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 60)
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(Self.days(records), id: \.id) { day in
                    Section {
                        ForEach(day.records) { record in
                            HoverReader { row(record, hovering: $0) }
                        }
                    } header: {
                        Text(Self.dayTitle(day.date))
                            .font(.system(size: 11, weight: .semibold)).tracking(0.6).textCase(.uppercase)
                            .foregroundStyle(.secondary).padding(.top, 10).padding(.leading, 2)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            history.load()
            model.localModels.refresh()
        }
        .confirmationDialog("Delete all saved transcripts?", isPresented: $confirmsClear) {
            Button("Delete all", role: .destructive) { history.clear() }
            Button("Delete only the audio", role: .destructive) { history.clearAudio() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Top bar

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search transcripts and notes", text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear the search").accessibilityLabel("Clear the search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Palette.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.12), lineWidth: 1))
        .frame(maxWidth: 300)
    }

    private var optionsMenu: some View {
        Menu {
            Toggle("Save new transcripts", isOn: $history.enabled)
            Toggle("Keep audio", isOn: $history.keepsAudio)
            Divider()
            Button("Clear all…", role: .destructive) { confirmsClear = true }.disabled(history.records.isEmpty)
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("History options").accessibilityLabel("History options")
    }

    /// How many transcripts are listed and where they are kept; the full storage rules are in the tooltip.
    private func summary(shown: Int) -> some View {
        let total = history.records.count
        let count = shown == total ? (total == 1 ? "1 transcript" : "\(total) transcripts") : "\(shown) of \(total) transcripts"
        return HStack(spacing: 6) {
            Text(count + " · Kept on this Mac only")
            Image(systemName: "info.circle").help(Self.storageHelp).accessibilityLabel(Self.storageHelp)
            if !history.enabled {
                Label("New transcripts are not saved", systemImage: "pause.circle").foregroundStyle(.orange).padding(.leading, 6)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: Days

    struct Day {
        let date: Date
        let records: [DictationRecord]
        var id: UUID { records[0].id }
    }

    /// Splits the list into runs of transcripts made on the same day, keeping its order.
    static func days(_ records: [DictationRecord], calendar: Calendar = .current) -> [Day] {
        var days: [Day] = []
        var run: [DictationRecord] = []
        for record in records {
            if let first = run.first, !calendar.isDate(first.date, inSameDayAs: record.date) {
                days.append(Day(date: first.date, records: run))
                run = []
            }
            run.append(record)
        }
        if let first = run.first { days.append(Day(date: first.date, records: run)) }
        return days
    }

    static func dayTitle(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let format = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        return date.formatted(calendar.isDate(date, equalTo: Date(), toGranularity: .year) ? format : format.year())
    }

    // MARK: Row

    private func row(_ record: DictationRecord, hovering: Bool) -> some View {
        let open = expanded.contains(record.id)
        return VStack(alignment: .leading, spacing: 8) {
            if let failure = record.failure {
                Label { Text(model.displayError(failure)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(.orange)
                if history.hasAudio(record.id) {
                    HStack(spacing: 8) {
                        againMenu(record, title: "Transcribe again") { model.transcribeAgain(record.id, preset: $0) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            } else if editing == record.id {
                TextEditor(text: $edit).font(.body).scrollContentBackground(.hidden).frame(minHeight: 70, maxHeight: 220).padding(6)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8)).accessibilityLabel("Transcript")
                HStack {
                    Text("Corrected words are remembered for later dictations.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { editing = nil }.buttonStyle(MolanziButtonStyle())
                    Button("Save") { save(record) }.buttonStyle(MolanziButtonStyle(.primary))
                        .disabled(edit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                CollapsibleText(text: record.text, open: unfolded.contains(record.id)) {
                    if unfolded.remove(record.id) == nil { unfolded.insert(record.id) }
                }
                if let original = record.original {
                    Text("Before: " + original).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(open ? nil : 3).textSelection(.enabled)
                }
                if let learned, learned.id == record.id {
                    Label(learned.text, systemImage: "lightbulb").font(.caption).foregroundStyle(Palette.accent)
                }
            }
            noteView(record)
            if let warning = record.warning {
                Label { Text(model.displayError(warning)).fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                metadata(record)
                Spacer(minLength: 8)
                actions(record, revealed: hovering || open)
            }
            if history.hasAudio(record.id), open || record.failure != nil {
                AudioClip(id: record.id, history: history)
            }
            if open { details(record) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
        .background(Palette.surface.opacity(hovering || open ? 0.85 : 0.5), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.05), lineWidth: 1))
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    /// When and with what the transcript was made, as one compact line.
    private func metadata(_ record: DictationRecord) -> some View {
        HStack(spacing: 6) {
            Text(record.date.formatted(date: .omitted, time: .shortened)).monospacedDigit().fixedSize()
                .help(record.date.formatted(date: .complete, time: .standard))
            chip(record.speechModel, symbol: "waveform", label: "Speech model")
            if let textModel = record.textModel { chip(textModel, symbol: "text.alignleft", label: "Text model") }
            if let microphone = record.microphone {
                HStack(spacing: 3) {
                    Image(systemName: "mic").accessibilityHidden(true)
                    Text(microphone).lineLimit(1).truncationMode(.tail)
                }
                .help("Microphone: " + microphone).accessibilityElement(children: .ignore).accessibilityLabel("Microphone " + microphone)
            }
            if let source = record.versionOf, let date = history.records.first(where: { $0.id == source })?.date {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch").accessibilityHidden(true)
                    Text(date.formatted(date: .omitted, time: .shortened)).fixedSize()
                }
                .help("New version of the transcript from " + date.formatted(date: .abbreviated, time: .shortened))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("New version of the transcript from " + date.formatted(date: .abbreviated, time: .shortened))
            }
            if model.transcribing.contains(record.id), record.failure == nil, !expanded.contains(record.id) {
                ProgressView().controlSize(.small)
                Text("Transcribing…").fixedSize()
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func chip(_ text: String, symbol: String, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Palette.raised.opacity(0.7), in: Capsule())
        .help(label + ": " + text).accessibilityElement(children: .ignore).accessibilityLabel(label + " " + text)
    }

    /// Copy and the menu are always there; the other buttons appear with the pointer. The menu holds every action.
    private func actions(_ record: DictationRecord, revealed: Bool) -> some View {
        let open = expanded.contains(record.id)
        let noteTitle = record.note == nil ? "Add note" : "Edit note"
        return HStack(spacing: 2) {
            HStack(spacing: 2) {
                iconButton(open ? "Hide details" : "Details", symbol: open ? "info.circle.fill" : "info.circle") { toggleDetails(record) }
                if noting != record.id {
                    iconButton(noteTitle, symbol: record.note == nil ? "note.text.badge.plus" : "note.text") { startNote(record) }
                }
                if record.failure == nil, editing != record.id {
                    iconButton("Edit", symbol: "pencil") { startEdit(record) }
                }
            }
            .opacity(revealed ? 1 : 0)
            if record.failure == nil {
                iconButton(copied == record.id ? "Copied" : "Copy", symbol: copied == record.id ? "checkmark" : "doc.on.doc") { copy(record) }
            }
            Menu {
                Button(open ? "Hide details" : "Details") { toggleDetails(record) }
                if noting != record.id { Button(noteTitle) { startNote(record) } }
                if record.failure == nil {
                    if editing != record.id { Button("Edit") { startEdit(record) } }
                    Button("Copy") { copy(record) }
                }
                if history.hasAudio(record.id) {
                    Divider()
                    if record.failure != nil {
                        Menu("Transcribe again") { againChoices { model.transcribeAgain(record.id, preset: $0) } }
                            .disabled(model.transcribing.contains(record.id))
                    } else {
                        Menu("New version with…") { againChoices { model.transcribeVersion(record.id, preset: $0) } }
                            .disabled(model.transcribing.contains(record.id))
                    }
                }
                Divider()
                Button("Delete", role: .destructive) { history.remove(record.id) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 26, height: 24)
            .help("More actions").accessibilityLabel("More actions")
        }
        .animation(.easeOut(duration: 0.12), value: revealed)
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(IconButtonStyle()).help(title).accessibilityLabel(title)
    }

    /// What the details add under the row: making a new version, and the trace of the dictation.
    @ViewBuilder private func details(_ record: DictationRecord) -> some View {
        if record.failure == nil, history.hasAudio(record.id) {
            HStack(spacing: 8) {
                againMenu(record, title: "New version with…") { model.transcribeVersion(record.id, preset: $0) }
                    .font(.caption)
                Text("Transcribes this recording again as a new transcript; this one is kept.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        let steps = history.steps(record.id)
        if steps.isEmpty {
            Text(record.raw).font(.callout).foregroundStyle(.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else { DictationStages(steps: steps) }
    }

    /// The user's note under the transcript, or the field to write it.
    @ViewBuilder private func noteView(_ record: DictationRecord) -> some View {
        if noting == record.id {
            TextField("Note", text: $note, prompt: Text("Write a note about this transcript"), axis: .vertical)
                .textFieldStyle(MolanziTextFieldStyle()).lineLimit(1...6)
                .onSubmit { saveNote(record) }
            HStack {
                Text("Notes are found by the search.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if record.note != nil {
                    Button("Remove note") { note = ""; saveNote(record) }.buttonStyle(MolanziButtonStyle(.subtle))
                }
                Button("Cancel") { noting = nil }.buttonStyle(MolanziButtonStyle())
                Button("Save note") { saveNote(record) }.buttonStyle(MolanziButtonStyle(.primary))
            }
        } else if let text = record.note {
            Label { Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: {
                Image(systemName: "note.text").foregroundStyle(Palette.accent)
            }
            .font(.callout).padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            .onTapGesture(count: 2) { noting = record.id; note = text }
        }
    }

    private func toggleDetails(_ record: DictationRecord) {
        if expanded.remove(record.id) == nil { expanded.insert(record.id) }
    }

    private func startNote(_ record: DictationRecord) {
        noting = record.id
        note = record.note ?? ""
    }

    private func startEdit(_ record: DictationRecord) {
        editing = record.id
        edit = record.text
        learned = nil
    }

    private func saveNote(_ record: DictationRecord) {
        history.setNote(record.id, note: note)
        noting = nil
    }

    @ViewBuilder private func againMenu(_ record: DictationRecord, title: String, run: @escaping (DictationPreset) -> Void) -> some View {
        if model.transcribing.contains(record.id) {
            ProgressView().controlSize(.small)
            Text("Transcribing…").font(.caption)
        } else {
            Menu(title) { againChoices(run: run) }
                .menuStyle(.borderlessButton).fixedSize()
        }
    }

    /// The presets a recording can be transcribed with again.
    @ViewBuilder private func againChoices(run: @escaping (DictationPreset) -> Void) -> some View {
        Section("With a dictation") {
            ForEach(Array(model.transcriptionChoices.enumerated()), id: \.offset) { _, choice in
                Button(choice.name) { run(choice.preset) }
            }
        }
        if !model.localTranscriptionChoices.isEmpty {
            Section("On this Mac, without cleanup") {
                ForEach(Array(model.localTranscriptionChoices.enumerated()), id: \.offset) { _, choice in
                    Button(choice.name) { run(choice.preset) }
                }
            }
        }
    }

    private func save(_ record: DictationRecord) {
        editing = nil
        guard let lesson = history.correct(record.id, text: edit, fixes: fixes) else { return }
        learned = (record.id, Self.summary(lesson))
    }

    static func summary(_ lesson: DictationFixes.Lesson) -> String {
        guard !lesson.isEmpty else { return "Saved. No corrected word was found to remember." }
        var parts = ["Remembered: " + lesson.corrections.map { $0.wrong + " → " + $0.right }.joined(separator: ", ")]
        if !lesson.terms.isEmpty { parts.append("Added to the dictionary: " + lesson.terms.joined(separator: ", ")) }
        return parts.joined(separator: ". ")
    }

    private func copy(_ record: DictationRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.text, forType: .string)
        copied = record.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copied == record.id { copied = nil }
        }
    }
}

/// Tells its content whether the pointer is over it, so that one row redraws and not the whole list.
private struct HoverReader<Content: View>: View {
    @ViewBuilder var content: (Bool) -> Content
    @State private var hovering = false

    var body: some View { content(hovering).onHover { hovering = $0 } }
}

/// A small symbol-only button that lights up under the pointer.
private struct IconButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .frame(width: 26, height: 24)
            .foregroundStyle(hovering ? Palette.text : Color.secondary)
            .background(hovering || configuration.isPressed ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { hovering = $0 }
    }
}

/// Text cut to a few lines, with a button for the rest when it does not fit.
private struct CollapsibleText: View {
    let text: String
    let open: Bool
    var lines = 4
    let toggle: () -> Void
    @State private var full: CGFloat = 0
    @State private var cut: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).lineLimit(open ? nil : lines).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    ZStack {
                        measured(nil, into: $full)
                        measured(lines, into: $cut)
                    }
                    .hidden()
                }
            if full > cut + 1 {
                Button(open ? "Show less" : "Show more", action: toggle)
                    .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(Palette.accent)
            }
        }
    }

    /// An invisible copy of the text at the row's width, reporting how tall it is with the given line limit.
    private func measured(_ limit: Int?, into height: Binding<CGFloat>) -> some View {
        Text(text).lineLimit(limit).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { area in
                Color.clear
                    .onAppear { height.wrappedValue = area.size.height }
                    .onChange(of: area.size.height) { _, new in height.wrappedValue = new }
            })
    }
}

/// Keeps the local models of the dictation actions loaded, so that dictation starts without waiting.
private struct OnAirBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Button { model.setOnAir(!model.onAir) } label: {
                HStack(spacing: 6) {
                    Circle().fill(model.onAir ? Color.red : Color.gray.opacity(0.5)).frame(width: 7, height: 7)
                    Text("ON AIR").font(.system(size: 11, weight: .bold)).tracking(1.2)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .foregroundStyle(model.onAir ? Color.red : Color.secondary)
                .background(model.onAir ? Color.red.opacity(0.14) : Palette.raised, in: Capsule())
                .overlay(Capsule().stroke(model.onAir ? Color.red.opacity(0.6) : .white.opacity(0.08), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Keeps the local models your dictation actions use loaded, so dictation starts at once. Uses memory while on. When off, local models load when a dictation starts and are freed after 15 idle minutes.")
            .accessibilityLabel("On air")
            .accessibilityValue(model.onAir ? "On" : "Off")
            status.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// Only what is happening now; the off state is explained by the tooltip.
    @ViewBuilder private var status: some View {
        switch model.onAirState {
        case .off: EmptyView()
        case .loading: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Loading the local models…") }
        case .ready(let names): Text("Ready: " + names.joined(separator: " and ")).help("They stay loaded until you turn this off.")
        case .nothingLocal: Text("No dictation action uses a local model.")
        case .failed(let message): Text("Could not load: " + message).foregroundStyle(.orange).help(message)
        }
    }
}

/// Everything learned from edits, with a way to forget it.
private struct LearnedFixes: View {
    @ObservedObject var fixes: DictationFixes

    var body: some View {
        DisclosureGroup("Learned from your edits · fixes: \(fixes.corrections.count) · words: \(fixes.terms.count)") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Every dictation preset uses the words as dictionary terms. The text model also receives the fixes.")
                    .font(.caption).foregroundStyle(.secondary)
                if !fixes.terms.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
                        ForEach(fixes.terms, id: \.self) { term in line(term) { fixes.remove(term: term) } }
                    }
                }
                ForEach(fixes.corrections, id: \.wrong) { fix in line(fix.wrong + " → " + fix.right) { fixes.remove(fix) } }
            }.padding(.top, 8)
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Palette.surface.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.05), lineWidth: 1))
    }

    private func line(_ text: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(text).lineLimit(1).truncationMode(.middle)
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("Forget " + text)
        }
        .padding(.horizontal, 10).padding(.vertical, 5).background(Palette.raised, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// The kept recording: its waveform, and playing it from any point.
private struct AudioClip: View {
    let id: UUID
    let history: DictationHistory
    @StateObject private var player = ClipPlayer()
    @State private var peaks: [Float] = []

    var body: some View {
        HStack(spacing: 12) {
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 26)).foregroundStyle(Palette.accent)
            }
            .buttonStyle(.plain).disabled(player.duration == 0)
            .accessibilityLabel(player.playing ? "Pause recording" : "Play recording")
            GeometryReader { area in
                Canvas { context, size in
                    guard !peaks.isEmpty else { return }
                    let step = size.width / CGFloat(peaks.count)
                    for (index, peak) in peaks.enumerated() {
                        let height = max(2, size.height * CGFloat(min(1, peak.squareRoot())))
                        let bar = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2, width: max(1, step * 0.65), height: height)
                        let played = player.duration > 0 && Double(index) / Double(peaks.count) < player.position / player.duration
                        context.fill(Path(roundedRect: bar, cornerRadius: 1.5), with: .color(played ? Palette.accent : .gray.opacity(0.6)))
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { player.seek($0.location.x / max(1, area.size.width)) })
            }
            .frame(height: 34).accessibilityHidden(true)
            Text(String(format: "%.1f / %.1f s", player.position, player.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if let file = history.audioURL(id) {
                Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder").accessibilityLabel("Show recording in Finder")
            }
        }
        .padding(10).background(Palette.raised.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .task(id: id) {
            guard let audio = history.audio(id) else { return }
            player.load(audio)
            peaks = await Task.detached { RecordedAudio.peaks(audio, count: 150) }.value
        }
        .onDisappear { player.stop() }
    }
}

@MainActor
private final class ClipPlayer: ObservableObject {
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ audio: Data) {
        stop()
        player = try? AVAudioPlayer(data: audio)
        duration = player?.duration ?? 0
        position = 0
    }

    func toggle() {
        guard let player else { return }
        if playing { player.pause(); ended(); return }
        playing = player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func seek(_ part: Double) {
        guard let player else { return }
        player.currentTime = min(max(0, part), 0.999) * duration
        position = player.currentTime
    }

    func stop() {
        player?.stop()
        ended()
    }

    private func tick() {
        guard let player else { return }
        position = player.currentTime
        if !player.isPlaying { position = 0; ended() }
    }

    private func ended() {
        playing = false
        timer?.invalidate()
        timer = nil
    }
}
