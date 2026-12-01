import AppKit
import MolanziVoice
import SwiftUI

/// The newest transcripts; a click copies one.
struct RecentTranscripts: View {
    static let limit = 20
    @ObservedObject var history: DictationHistory
    @State private var copied: UUID?
    @State private var hovered: UUID?
    var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func shown(_ records: [DictationRecord]) -> [DictationRecord] { Array(records.filter { $0.failure == nil }.prefix(limit)) }

    var body: some View {
        let records = Self.shown(history.records)
        VStack(alignment: .leading, spacing: 8) {
            if !records.isEmpty {
                Text("Transcripts").font(.subheadline.weight(.semibold))
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(records) { record in
                            row(record)
                            if record.id != records.last?.id { Divider().opacity(0.5).padding(.leading, 12) }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(records.count) * 49, 220))
                .background(Palette.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .onAppear { history.load() }
    }

    private func row(_ record: DictationRecord) -> some View {
        Button {
            copy(record.text)
            copied = record.id
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Text(record.text).font(.system(size: 12)).foregroundStyle(Palette.text).lineLimit(2).truncationMode(.tail)
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if copied == record.id { Image(systemName: "checkmark").foregroundStyle(Palette.accent) }
                    else if hovered == record.id { Image(systemName: "doc.on.doc").foregroundStyle(Palette.accent) }
                    else { Text(record.date.formatted(.dateTime.hour().minute())).foregroundStyle(.secondary).monospacedDigit() }
                }
                .font(.system(size: 10)).lineLimit(1).frame(width: 52, height: 15, alignment: .trailing)
            }
            .padding(.horizontal, 12).frame(height: 48)
            .background(hovered == record.id ? Palette.raised : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? record.id : hovered == record.id ? nil : hovered }
        .help(String(record.text.prefix(600)))
        .accessibilityLabel("Copy transcript: " + record.text)
    }
}
