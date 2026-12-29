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
            if let warning = center.recorder.progress.warning, center.recorder.meeting != nil {
                Label(warning, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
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
        .onDisappear { player.close() }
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
    /// Not observed: only the views that show the playback are redrawn by it.
    let player: MeetingAudioPlayer
    let meeting: Meeting
    @State private var expanded = false
    @State private var editingTitle = false
    @State private var title = ""
    @FocusState private var titleFocused: Bool
    @State private var noting = false
    @State private var note = ""
    @State private var renaming: Int?
    @State private var speakerName = ""
    /// The name the naming popover filled in itself; anything else is a search the user typed.
    @State private var offeredName = ""
    /// An address picked from the invitation that waits for its person's name.
    @State private var speakerEmail: String?
    /// The popover looks for a person rather than showing the one the speaker was identified as.
    @State private var choosing = false
    @State private var editingPerson = false
    /// The chosen person gets every line of the speaker rather than the clicked one.
    @State private var wholeSpeaker = false
    @State private var speakerEmails = ""
    @State private var fragment = 0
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
            let invited = store.invitees(meeting.event).map(\.name)
            if !invited.isEmpty {
                Text("With " + invited.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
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
                let speakers = model.meetingChoices.filter { MeetingStore.canIdentifySpeakers($0.preset) }
                if !speakers.isEmpty {
                    Section("Tells people apart") { againChoices(speakers) }
                }
                ForEach(Array(model.meetingChoiceGroups.enumerated()), id: \.offset) { _, group in
                    let choices = group.choices.filter { !MeetingStore.canIdentifySpeakers($0.preset) }
                    if !choices.isEmpty {
                        Section(group.title + " · everyone else is Them") { againChoices(choices) }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }

    private func againChoices(_ choices: [(name: String, preset: DictationPreset)]) -> some View {
        ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
            Button(choice.name) { center.transcribeAgain(meeting.id, preset: choice.preset) }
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
                if player.isCurrent(meeting.id) { player.close() }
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
        MeetingLine(player: player, meeting: meeting, store: store, segment: segment, index: index, hasAudio: hasAudio) {
            speakerLabel(segment, index: index)
            Text(segment.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func speakerLabel(_ segment: MeetingSegment, index: Int) -> some View {
        let key = segment.speakerKey
        let suggestion = store.suggestion(key, in: meeting)
        return Button {
            let name = meeting.speakerNames[key] ?? ""
            offerName(name)
            speakerEmails = store.identified(key, in: meeting)?.emails.joined(separator: ", ") ?? ""
            choosing = name.isEmpty || speakerEmail != nil
            editingPerson = false
            wholeSpeaker = MeetingStore.coversOnePerson(segment, in: meeting)
            fragment = 0
            renaming = index
        } label: {
            Group {
                if let suggestion { Text(suggestion.name + "?").italic() } else { Text(store.displayName(segment, in: meeting)) }
            }
            .font(.caption.weight(.semibold)).foregroundStyle(Palette.speaker(key).opacity(suggestion == nil ? 1 : 0.7))
            .lineLimit(1).truncationMode(.tail)
        }
        .buttonStyle(.plain).frame(width: 90, alignment: .leading)
        .help(suggestion.map { "This sounds like " + $0.name + ". Click to confirm." }
              ?? ((meeting.speakerNames[key] ?? "").isEmpty ? "Who is this?" : "Show this person"))
        .popover(isPresented: Binding(get: { renaming == index }, set: { if !$0 { renaming = nil } }), arrowEdge: .bottom) {
            Group {
                if choosing { choosePopover(segment, index: index, key: key) } else { personPopover(segment, key: key) }
            }
            .onDisappear { player.stopFragment() }
        }
    }

    /// Fills in the name field; an address is asked to be given a name instead.
    private func offerName(_ name: String) {
        speakerEmail = EmailAddress.normalized(name)
        offeredName = speakerEmail.map(EmailAddress.suggestedName) ?? name
        speakerName = offeredName
    }

    /// The person this speaker was identified as.
    private func personPopover(_ segment: MeetingSegment, key: String) -> some View {
        let person = store.identified(key, in: meeting)
        let name = meeting.speakerNames[key] ?? ""
        return VStack(alignment: .leading, spacing: 12) {
            if editingPerson { personFields(key) } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.title3.weight(.semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    ForEach(person?.emails ?? [], id: \.self) { email in
                        Label(email, systemImage: "envelope").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if let person {
                        let count = store.meetingCount(person.id)
                        Label(count == 1 ? "1 meeting" : "\(count) meetings", systemImage: "calendar").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let person, meeting.voices[key]?.confirmed == false {
                    HStack(spacing: 8) {
                        Label("Recognized by voice", systemImage: "waveform").font(.callout).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("That's right") {
                            store.setSpeakerName(meeting.id, key: key, name: person.name)
                            renaming = nil
                        }
                        .buttonStyle(MolanziButtonStyle())
                    }
                }
                if hasAudio { listen(segment) }
                HStack(spacing: 8) {
                    Button("Edit") {
                        offerName(name)
                        editingPerson = true
                    }
                    .buttonStyle(MolanziButtonStyle())
                    Button("Change") {
                        offerName("")
                        choosing = true
                    }
                    .buttonStyle(MolanziButtonStyle()).help("This is somebody else")
                    Spacer()
                    Button("Clear") {
                        store.setSpeakerName(meeting.id, key: key, name: "")
                        renaming = nil
                    }
                    .buttonStyle(MolanziButtonStyle(.subtle)).help("Remove this person from the speaker")
                }
            }
        }
        .padding(14).frame(width: 330).background(Palette.surface)
    }

    @ViewBuilder private func personFields(_ key: String) -> some View {
        let save = {
            store.updateSpeaker(meeting.id, key: key, name: speakerName, emails: EmailAddress.list(speakerEmails))
            renaming = nil
        }
        TextField("Name", text: $speakerName, prompt: Text("Name")).textFieldStyle(MolanziTextFieldStyle()).onSubmit(save)
        TextField("Emails", text: $speakerEmails, prompt: Text("Emails, separated by commas")).textFieldStyle(MolanziTextFieldStyle())
            .onSubmit(save)
        HStack {
            Spacer()
            Button("Cancel") { editingPerson = false }.buttonStyle(MolanziButtonStyle())
            Button("Save", action: save).buttonStyle(MolanziButtonStyle(.primary))
                .disabled(speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func choosePopover(_ segment: MeetingSegment, index: Int, key: String) -> some View {
        let query = speakerName == offeredName ? "" : speakerName
        let allInvited = store.invitees(meeting.event)
        let invited = speakerEmail == nil ? MeetingCenter.matching(query, allInvited) : []
        let known = MeetingCenter.matching(query, MeetingCenter.otherPeople(store.people, invited: speakerEmail == nil ? allInvited : []))
        let only = !query.isEmpty && invited.count + known.count == 1 ? (invited + known).first : nil
        return VStack(alignment: .leading, spacing: 10) {
            if hasAudio { listen(segment) }
            if let person = store.suggestion(key, in: meeting) {
                Text("Is this " + person.name + "?").font(.headline)
                HStack {
                    Button("Yes") {
                        store.setSpeakerName(meeting.id, key: key, name: person.name)
                        renaming = nil
                    }.buttonStyle(MolanziButtonStyle(.primary))
                    Button("No") { store.rejectSuggestion(meeting.id, key: key) }.buttonStyle(MolanziButtonStyle())
                }
                Divider()
            }
            Text(speakerEmail == nil ? "Who is this?" : "Whose address is this?").font(.headline)
            if let speakerEmail {
                HStack(spacing: 6) {
                    Label(speakerEmail, systemImage: "envelope").font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { offerName("") } label: { Image(systemName: "xmark") }
                        .buttonStyle(MolanziButtonStyle(.subtle)).accessibilityLabel("Do not use this address")
                }
            }
            TextField("Name", text: $speakerName, prompt: Text("Type a name or search")).textFieldStyle(MolanziTextFieldStyle())
                .onSubmit { if let only { pick(only, line: index) } else { saveSpeaker(index) } }
            if let only {
                Text("Return picks " + only.name + ". Save uses the text as typed.").font(.caption).foregroundStyle(.secondary)
            }
            if !invited.isEmpty || !known.isEmpty {
                // Without an invitation above it, the list needs no title.
                let knownTitle = speakerEmail != nil ? "Or add it to" : invited.isEmpty ? nil : "Other people"
                let rows = invited.count + known.count + (invited.isEmpty ? 0 : 1) + (known.isEmpty || knownTitle == nil ? 0 : 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        picks("From the invitation", invited, line: index)
                        picks(knownTitle, known, line: index)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(230, CGFloat(rows) * 32))
            } else if !query.isEmpty {
                Text("Nobody found. Save adds a new person.").font(.caption).foregroundStyle(.secondary)
            }
            let count = meeting.segments.lazy.filter { $0.speakerKey == key }.count
            if segment.speaker == .them, count > 1 {
                Toggle("All \(count) lines of " + store.displayName(segment, in: meeting), isOn: $wholeSpeaker)
                    .toggleStyle(.checkbox).font(.callout).help("Off: only the line you clicked")
            }
            HStack {
                Spacer()
                Button("Cancel") { renaming = nil }.buttonStyle(MolanziButtonStyle())
                Button("Save") { saveSpeaker(index) }.buttonStyle(MolanziButtonStyle(.primary))
                    .disabled(speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14).frame(width: 330).background(Palette.surface)
    }

    private func listen(_ segment: MeetingSegment) -> some View {
        MeetingListen(player: player, meeting: meeting, store: store, fragments: MeetingCenter.fragments(segment, in: meeting), fragment: $fragment)
    }

    @ViewBuilder private func picks(_ title: String?, _ people: [MeetingStore.Invitee], line: Int) -> some View {
        if !people.isEmpty {
            if let title { Text(title).font(.caption).foregroundStyle(.secondary).padding(.top, 4) }
            ForEach(Array(people.enumerated()), id: \.offset) { _, person in
                Button { pick(person, line: line) } label: {
                    HStack(spacing: 6) {
                        Text(person.name).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        if !person.isNameless, !person.emails.isEmpty {
                            Text(person.emails.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(MolanziButtonStyle(.subtle)).help(([person.name] + person.emails).joined(separator: "\n"))
            }
        }
    }

    /// Somebody known only by an address needs a name first.
    private func pick(_ person: MeetingStore.Invitee, line: Int) {
        if person.isNameless { offerName(person.name); return }
        speakerName = person.name
        saveSpeaker(line)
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

    private func saveSpeaker(_ line: Int) {
        guard meeting.segments.indices.contains(line) else { return }
        let segment = meeting.segments[line], emails = speakerEmail.map { [$0] } ?? []
        if wholeSpeaker || segment.speaker == .me {
            store.setSpeakerName(meeting.id, key: segment.speakerKey, name: speakerName, emails: emails)
        } else {
            store.setLineSpeaker(meeting.id, segment: segment, name: speakerName, emails: emails)
        }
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

/// One line of the transcript with its play buttons, marked while it is heard.
private struct MeetingLine<Content: View>: View {
    @ObservedObject var player: MeetingAudioPlayer
    let meeting: Meeting
    let store: MeetingStore
    let segment: MeetingSegment
    let index: Int
    let hasAudio: Bool
    @ViewBuilder let content: Content

    var body: some View {
        let plays = player.plays(segment, of: meeting.id), loads = player.loads(segment, of: meeting.id)
        let heard = player.isCurrent(meeting.id) && player.lines.contains(index)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if hasAudio {
                Button(MeetingCenter.clock(segment.start)) { player.play(meeting, store: store, at: segment.start) }
                    .buttonStyle(.plain).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading).help("Play the meeting from here")
                Button {
                    if plays || loads { player.stopFragment() } else { player.play(segment, of: meeting, store: store) }
                } label: {
                    Image(systemName: plays ? "stop.fill" : "play.fill").font(.system(size: 9))
                        .foregroundStyle(plays ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary)).opacity(loads ? 0 : 1)
                        .overlay { if loads { ProgressView().controlSize(.mini) } }
                        .frame(width: 18, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(plays ? "Stop" : "Play only this").accessibilityLabel(plays ? "Stop" : "Play only this")
            }
            content
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(heard ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 5))
    }
}

/// Plays what one speaker said, one fragment at a time and without the other side.
private struct MeetingListen: View {
    @ObservedObject var player: MeetingAudioPlayer
    let meeting: Meeting
    let store: MeetingStore
    let fragments: [MeetingSegment]
    @Binding var fragment: Int

    var body: some View {
        let index = min(fragment, fragments.count - 1)
        let plays = player.isCurrent(meeting.id) && player.playsFragment
        HStack(spacing: 8) {
            Button {
                if plays { player.stopFragment() } else { player.play(fragments[index], of: meeting, store: store) }
            } label: { Label(plays ? "Stop" : "Listen", systemImage: plays ? "stop.fill" : "play.fill") }
                .buttonStyle(MolanziButtonStyle())
            Text(MeetingCenter.clock(fragments[index].start) + " · \(index + 1) of \(fragments.count)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if plays, player.loading { ProgressView().controlSize(.mini) }
            Spacer()
            if fragments.count > 1 {
                Button("Next") {
                    fragment = (index + 1) % fragments.count
                    player.play(fragments[fragment], of: meeting, store: store)
                }
                .buttonStyle(MolanziButtonStyle(.subtle)).help("Hear another fragment of this speaker")
            }
        }
    }
}

/// Play and pause with the meeting's waveform.
private struct MeetingPlayerBar: View {
    @ObservedObject var player: MeetingAudioPlayer
    let meeting: Meeting
    let store: MeetingStore

    var body: some View {
        let current = player.isCurrent(meeting.id)
        let playing = current && player.playing, loading = current && player.loading
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button { player.toggle(meeting, store: store) } label: {
                    Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 24)).foregroundStyle(Palette.accent).opacity(loading ? 0 : 1)
                        .overlay { if loading { ProgressView().controlSize(.small) } }
                }
                .buttonStyle(.plain).accessibilityLabel(playing ? "Pause recording" : "Play recording")
                if current {
                    MeetingPlayhead(player: player, clock: player.clock, meeting: meeting, store: store)
                } else {
                    MeetingWaveform(player: player, meeting: meeting, store: store, total: MeetingCenter.audioLength(meeting), position: 0)
                }
            }
            if current, let error = player.error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .padding(8).background(Palette.raised.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The waveform of the meeting being played; the only view redrawn as the time runs.
private struct MeetingPlayhead: View {
    @ObservedObject var player: MeetingAudioPlayer
    @ObservedObject var clock: MeetingAudioClock
    let meeting: Meeting
    let store: MeetingStore

    var body: some View {
        MeetingWaveform(player: player, meeting: meeting, store: store,
                        total: player.duration > 0 ? player.duration : MeetingCenter.audioLength(meeting), position: clock.position)
    }
}

/// The two channels as thin lanes, and the time. Click or drag the lanes to seek.
private struct MeetingWaveform: View {
    let player: MeetingAudioPlayer
    let meeting: Meeting
    let store: MeetingStore
    let total: TimeInterval
    let position: TimeInterval

    var body: some View {
        waveform
        Text(MeetingCenter.clock(position) + " / " + MeetingCenter.clock(total))
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
    }

    private var waveform: some View {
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
            MeetingPeopleSettings(center: center, store: center.store)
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

/// Whether voices are told apart after a call, and everyone whose voice is remembered.
private struct MeetingPeopleSettings: View {
    @ObservedObject var center: MeetingCenter
    @ObservedObject var store: MeetingStore
    @State private var editing: UUID?
    @State private var name = ""
    @State private var emails = ""
    @State private var forgetting: Person?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("People").font(.headline)
                Spacer()
                Toggle("Identify speakers after each meeting", isOn: $center.identifiesSpeakers)
                    .labelsHidden().toggleStyle(.switch).tint(Palette.accent)
            }
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.people.isEmpty {
                Text("Nobody yet. Click a speaker in a transcript and say who it is.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(store.people) { person in row(person) }
        }
        .confirmationDialog("Forget " + (forgetting?.name ?? "") + "?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { person in
            Button("Forget", role: .destructive) { store.forgetPerson(person.id) }
        } message: { _ in Text("Their voice and email addresses are deleted, and names filled in by voice are removed from past meetings. Names you chose stay.") }
    }

    private var explanation: String {
        let what = "Tells the voices of each finished meeting apart and recognizes people you have identified before. Voices are compared on this Mac."
        guard center.identifiesSpeakers else { return what }
        guard MeetingStore.canIdentifySpeakers(center.preset) else {
            return what + " This needs an ElevenLabs or Deepgram model under Transcribe with."
        }
        return what + " The recording is sent to " + DictationEditor.providerName(center.preset.speechProvider)
            + " once more after the call, which costs as much as transcribing it again."
    }

    @ViewBuilder private func row(_ person: Person) -> some View {
        if editing == person.id {
            HStack(spacing: 8) {
                icon(person)
                TextField("Name", text: $name).textFieldStyle(MolanziTextFieldStyle()).frame(maxWidth: 200)
                    .onSubmit { save(person) }.onExitCommand { editing = nil }
                TextField("Emails", text: $emails, prompt: Text("Emails, separated by commas")).textFieldStyle(MolanziTextFieldStyle())
                    .onSubmit { save(person) }.onExitCommand { editing = nil }
                Button("Save") { save(person) }.buttonStyle(MolanziButtonStyle(.primary))
                Button("Cancel") { editing = nil }.buttonStyle(MolanziButtonStyle(.subtle))
            }
        } else {
            let count = store.meetingCount(person.id)
            HStack(spacing: 8) {
                icon(person)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(person.name).lineLimit(1)
                        Text((count == 1 ? "1 meeting" : "\(count) meetings") + (person.samples.isEmpty ? " · no voice yet" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !person.emails.isEmpty {
                        Text(person.emails.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 8)
                Button("Edit") { name = person.name; emails = person.emails.joined(separator: ", "); editing = person.id }
                    .buttonStyle(MolanziButtonStyle(.subtle))
                Button("Forget…") { forgetting = person }.buttonStyle(MolanziButtonStyle(.subtle))
            }
        }
    }

    private func icon(_ person: Person) -> some View {
        Image(systemName: person.samples.isEmpty ? "person" : "person.wave.2").foregroundStyle(Palette.accent).frame(width: 22)
    }

    private func save(_ person: Person) {
        store.updatePerson(person.id, name: name, emails: EmailAddress.list(emails))
        editing = nil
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
