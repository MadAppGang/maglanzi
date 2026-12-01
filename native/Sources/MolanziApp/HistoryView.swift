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
    @State private var copied: UUID?
    @State private var editing: UUID?
    @State private var edit = ""
    @State private var learned: (id: UUID, text: String)?
    @State private var noting: UUID?
    @State private var note = ""

    var body: some View {
        let records = history.matching(query)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                TextField("Search transcripts and notes", text: $query).textFieldStyle(MolanziTextFieldStyle()).frame(maxWidth: 340)
                Spacer()
                Toggle("Save new transcripts", isOn: $history.enabled).toggleStyle(.checkbox)
                Toggle("Keep audio", isOn: $history.keepsAudio).toggleStyle(.checkbox)
                Button("Clear all") { confirmsClear = true }.buttonStyle(MolanziButtonStyle()).disabled(history.records.isEmpty)
            }
            OnAirBar(model: model)
            Text("The last \(DictationHistory.limit) transcripts with their recordings and everything sent to and received from the models, stored only on this Mac. The oldest audio is removed above 1 GB. API keys are not kept.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = history.error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if let error = fixes.error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if !fixes.corrections.isEmpty || !fixes.terms.isEmpty { LearnedFixes(fixes: fixes) }
            if records.isEmpty {
                Text(history.records.isEmpty ? "No transcripts yet. Dictations from the device appear here." : "No transcript matches the search.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 60)
            }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(records) { row($0) }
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

    private func row(_ record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(record.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                Text([record.speechModel, record.textModel].compactMap { $0 }.joined(separator: " → "))
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(expanded.contains(record.id) ? "Hide details" : "Details") {
                    if expanded.remove(record.id) == nil { expanded.insert(record.id) }
                }
                if record.failure != nil, history.hasAudio(record.id) {
                    againMenu(record, title: "Transcribe again") { model.transcribeAgain(record.id, preset: $0) }
                }
                if noting != record.id {
                    Button(record.note == nil ? "Add note" : "Edit note") { noting = record.id; note = record.note ?? "" }
                }
                if record.failure == nil, editing != record.id {
                    Button("Edit") { editing = record.id; edit = record.text; learned = nil }
                }
                if record.failure == nil { Button(copied == record.id ? "Copied" : "Copy") { copy(record) } }
                Button { history.remove(record.id) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete transcript")
            }
            .foregroundStyle(.secondary).buttonStyle(MolanziButtonStyle(.subtle))
            if history.hasAudio(record.id), expanded.contains(record.id) || record.failure != nil {
                AudioClip(id: record.id, history: history)
            }
            if record.failure == nil, history.hasAudio(record.id), expanded.contains(record.id) {
                HStack(spacing: 8) {
                    againMenu(record, title: "New version with…") { model.transcribeVersion(record.id, preset: $0) }
                        .font(.caption)
                    Text("Transcribes this recording again as a new transcript; this one is kept.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let source = record.versionOf, let date = history.records.first(where: { $0.id == source })?.date {
                Text("New version of the transcript from " + date.formatted(date: .omitted, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let failure = record.failure {
                Text(model.displayError(failure)).foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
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
                Text(record.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let original = record.original {
                    Text("Before: " + original).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(expanded.contains(record.id) ? nil : 3).textSelection(.enabled)
                }
                if let learned, learned.id == record.id {
                    Label(learned.text, systemImage: "lightbulb").font(.caption).foregroundStyle(Palette.accent)
                }
            }
            noteView(record)
            if expanded.contains(record.id) {
                let steps = history.steps(record.id)
                if steps.isEmpty {
                    Text(record.raw).font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else { DictationStages(steps: steps) }
            }
            if let warning = record.warning {
                Text(model.displayError(warning)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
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
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7))
            .onTapGesture(count: 2) { noting = record.id; note = text }
        }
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
            Menu(title) {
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
            .menuStyle(.borderlessButton).fixedSize()
        }
    }

    private func save(_ record: DictationRecord) {
        editing = nil
        guard let previous = history.edit(record.id, text: edit) else { return }
        learned = (record.id, Self.summary(fixes.learn(from: previous, to: edit)))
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
    }
}

/// Keeps the local models of the dictation actions loaded, so that dictation starts without waiting.
private struct OnAirBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Button { model.setOnAir(!model.onAir) } label: {
                HStack(spacing: 7) {
                    Circle().fill(model.onAir ? Color.red : Color.gray.opacity(0.5)).frame(width: 8, height: 8)
                    Text("ON AIR").font(.system(size: 12, weight: .bold)).tracking(1.5)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .foregroundStyle(model.onAir ? Color.red : Color.secondary)
                .background(model.onAir ? Color.red.opacity(0.14) : Palette.raised, in: Capsule())
                .overlay(Capsule().stroke(model.onAir ? Color.red.opacity(0.6) : .white.opacity(0.08), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Keeps the local models your dictation actions use loaded, so dictation starts at once. Uses memory while on.")
            .accessibilityLabel("On air")
            .accessibilityValue(model.onAir ? "On" : "Off")
            status.font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
    }

    @ViewBuilder private var status: some View {
        switch model.onAirState {
        case .off: Text("Local models load when a dictation starts and are freed after 15 idle minutes.")
        case .loading: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Loading the local models…") }
        case .ready(let names): Text("Ready: " + names.joined(separator: " and ") + ". They stay loaded until you turn this off.")
        case .nothingLocal: Text("No dictation action uses a local model.")
        case .failed(let message): Text("Could not load: " + message).foregroundStyle(.orange)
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
        .padding(14).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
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
