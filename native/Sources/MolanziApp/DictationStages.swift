import MolanziVoice
import SwiftUI

/// Word changes between the transcript and the correction.
enum WordChange: Equatable {
    case same(String), removed(String), added(String)

    static let limit = 1_500

    /// With `loose`, a word that changed only its case or punctuation counts as kept, in its new form.
    static func between(_ old: String, _ new: String, loose: Bool = false) -> [WordChange] {
        let before = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let after = new.split(whereSeparator: \.isWhitespace).map(String.init)
        guard before.count <= limit, after.count <= limit else { return [.removed(old), .added(new)] }
        let key: (String) -> String = { word in
            guard loose else { return word }
            let letters = word.lowercased().filter { $0.isLetter || $0.isNumber }
            return letters.isEmpty ? word : letters
        }
        var removed = Set<Int>(), added = Set<Int>()
        for change in after.map(key).difference(from: before.map(key)) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var result: [WordChange] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) { result.append(.removed(before[i])); i += 1 }
            else if j < after.count, added.contains(j) { result.append(.added(after[j])); j += 1 }
            else { result.append(.same(after[j])); i += 1; j += 1 }
        }
        return result
    }

    /// A correction still being written covers only the start of the transcript. Compares it with the
    /// stretch of the transcript that matches it best, and returns the rest of the transcript as pending.
    static func partial(_ old: String, _ new: String) -> (changes: [WordChange], pending: [String]) {
        let before = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let written = new.split(whereSeparator: \.isWhitespace).count
        guard before.count <= limit, written <= limit else { return (between(old, new, loose: true), []) }
        var best: (cost: Int, count: Int, changes: [WordChange]) = (.max, 0, [])
        // The correction can be longer than the transcript, so the range is clamped from both ends.
        let longest = min(before.count, written + 15)
        for count in min(max(0, written - 10), longest)...longest {
            let changes = between(before.prefix(count).joined(separator: " "), new, loose: true)
            // A replaced word costs one, as a dropped or an added word does.
            let removed = changes.filter { if case .removed = $0 { return true } else { return false } }.count
            let added = changes.filter { if case .added = $0 { return true } else { return false } }.count
            let cost = max(removed, added)
            // On a tie the longer stretch wins, so dropped filler words show as removed.
            if cost <= best.cost { best = (cost, count, changes) }
        }
        return (best.changes, Array(before.dropFirst(best.count)))
    }

    static func text(_ changes: [WordChange]) -> Text {
        changes.reduce(Text("")) { text, change in
            switch change {
            case .same(let word): return text + Text(word + " ")
            case .removed(let word): return text + Text(word).foregroundColor(.red).strikethrough() + Text(" ")
            case .added(let word): return text + Text(word).foregroundColor(.green) + Text(" ")
            }
        }
    }
}

/// Every stage of one dictation with its time and exactly what was sent and received.
struct DictationStages: View {
    let steps: [DictationStep]
    @State private var showsPartials = false
    @State private var selection: TraceSpan.Lane?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            delays
            if !changes.isEmpty {
                box("What the text model changed") { WordChange.text(changes).textSelection(.enabled) }
            }
            VStack(alignment: .leading, spacing: 12) {
                TraceWaterfall(steps: steps, selection: $selection)
                if let selection {
                    Divider()
                    ForEach(steps.filter { selection.kinds.contains($0.kind) && !$0.isPartial }) { step in stage(step) }
                }
            }
            .padding(10).background(Palette.raised.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            TraceGrowth(steps: steps)
            ForEach(steps.filter { $0.isWarning }) { step in stage(step) }
            DisclosureGroup("Full log") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(visible) { step in stage(step) }
                    if steps.contains(where: \.isPartial) {
                        Toggle("Show every partial text", isOn: $showsPartials).toggleStyle(.checkbox).font(.caption)
                    }
                }.padding(.top, 8)
            }.font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var visible: [DictationStep] { showsPartials ? steps : steps.filter { !$0.isPartial } }

    private var changes: [WordChange] {
        guard let raw = steps.last(where: { $0.kind == .transcript })?.text,
              let text = steps.last(where: { $0.kind == .corrected })?.text, raw != text else { return [] }
        return WordChange.between(raw, text)
    }

    private static let meaning = [
        "Transcript": "Transcript after release", "First correction": "First corrected word after release",
        "Total": "Total after release", "Screen": "Reading and describing the window you dictated into, from the start of recording"
    ]

    private var delays: some View {
        let value = DictationDelays(steps)
        let items: [(String, Double?)] = [
            ("Connect", value.connect), ("First words", value.firstWords), ("Transcript", value.transcriptAfterRelease),
            ("Screen", value.screen), ("First correction", value.firstCorrection), ("Correction", value.correction), ("Total", value.total)
        ]
        return HStack(spacing: 6) {
            ForEach(items.filter { $0.1 != nil }, id: \.0) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "%.2f s", item.1 ?? 0)).font(.system(size: 13, weight: .semibold).monospacedDigit())
                    Text(item.0).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                }
                .help(Self.meaning[item.0] ?? item.0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 6).background(Palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func stage(_ step: DictationStep) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(String(format: "%6.2f s", step.at)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(step.title).font(.caption.weight(.semibold))
                    .foregroundStyle(step.kind == .failed || step.kind == .screenSkipped ? Color.orange : Palette.accent)
                if !step.text.isEmpty {
                    LongText(text: step.text)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func box<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content().font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(Palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Long instructions stay folded until they are needed.
private struct LongText: View {
    let text: String
    @State private var open = false

    var body: some View {
        let long = text.count > 400
        VStack(alignment: .leading, spacing: 3) {
            Text(long && !open ? String(text.prefix(400)) + "…" : text).font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if long {
                Button(open ? "Show less" : "Show all \(text.count) characters") { open.toggle() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.accent)
            }
        }
    }
}

extension DictationStep {
    var isPartial: Bool { kind == .hearing || kind == .correcting || kind == .draft }
    /// Shown outside the log, since something did not go as set up.
    var isWarning: Bool { [.failed, .fallback, .microphone, .screenSkipped].contains(kind) }
    var title: String {
        switch kind {
        case .recording: return "Recording requested"
        case .connected: return "Live connection ready"
        case .hearing: return "Heard so far"
        case .released: return "Stopped speaking"
        case .sentAudio: return "Speech request"
        case .transcript: return "Transcript"
        case .fallback: return "Live transcription failed, used the finished recording"
        case .microphone: return "Chosen microphone not connected, used the system default"
        case .sentInstructions: return "Instructions sent to the text model"
        case .sentText: return "Text sent to the text model"
        case .correcting: return "Correction so far"
        case .draft: return "Early correction started"
        case .corrected: return "Corrected text"
        case .usage: return "Usage"
        case .failed: return "Failed"
        case .delivered: return "Delivered"
        case .screen: return "Text on screen"
        case .screenDescription: return "Screen description"
        case .screenSkipped: return "Screen context not used"
        }
    }
}
