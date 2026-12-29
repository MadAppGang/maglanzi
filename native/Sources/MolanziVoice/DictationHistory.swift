import Foundation
import MolanziCore

public struct DictationRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var date: Date
    public var raw: String
    public var text: String
    public var speechModel: String
    /// nil when the text was not cleaned up.
    public var textModel: String?
    public var warning: String?
    /// Why there is no text.
    public var failure: String?
    /// The text before the user edited it or transcribed it again.
    public var original: String?
    /// The transcript whose recording this one was made from again.
    public var versionOf: UUID?
    /// The user's own words about this transcript.
    public var note: String?
    /// Where the text was pasted; nil when it was only copied.
    public var pasted: DictationPaste?
    /// The microphone the recording came from.
    public var microphone: String?

    public init(date: Date = Date(), result: DictationResult) {
        id = result.id
        self.date = date
        raw = result.raw
        text = result.text
        speechModel = result.preset.speechModel
        textModel = result.preset.textProvider == nil ? nil : result.preset.textModel
        warning = result.warning
        failure = result.failure
        microphone = result.microphone
    }
}

/// Transcripts and recordings on this Mac only, readable by this user only.
@MainActor
public final class DictationHistory: ObservableObject {
    public static let limit = 500
    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Molanzi/dictation-history.json")
    }

    /// Newest first.
    @Published public private(set) var records: [DictationRecord] = []
    @Published public private(set) var error: String?
    @Published public var enabled: Bool { didSet { defaults.set(!enabled, forKey: Self.disabledKey) } }
    @Published public var keepsAudio: Bool { didSet { defaults.set(!keepsAudio, forKey: Self.audioDisabledKey) } }
    public static let maximumAudioBytes = 1_000_000_000
    private static let audioDisabledKey = "dictationAudioDisabled"
    private static let disabledKey = "dictationHistoryDisabled"
    private let url: URL?
    private let defaults: UserDefaults
    private var loaded = false
    /// Steps of histories that are not stored.
    private var memory: [UUID: [DictationStep]] = [:]
    private var audioMemory: [UUID: Data] = [:]

    /// Without an address the history lasts until the app quits.
    public init(url: URL?, defaults: UserDefaults = .standard) {
        self.url = url
        self.defaults = defaults
        enabled = !defaults.bool(forKey: Self.disabledKey)
        keepsAudio = !defaults.bool(forKey: Self.audioDisabledKey)
    }

    public func load() {
        guard !loaded else { return }
        loaded = true
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            records = try JSONDecoder().decode([DictationRecord].self, from: Data(contentsOf: url))
        } catch {
            // Keep the unreadable file aside so that the next save does not erase it.
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            do {
                try FileManager.default.moveItem(at: url, to: backup)
                self.error = "The history file could not be read. It was kept as " + backup.lastPathComponent + "."
            } catch {
                loaded = false
                self.error = "The history file could not be read: " + error.localizedDescription
            }
        }
    }

    public func add(_ result: DictationResult, date: Date = Date()) {
        guard enabled else { return }
        load()
        // One dictation reports one result.
        guard !records.contains(where: { $0.id == result.id }) else { return }
        guard loaded else { return }
        records.insert(DictationRecord(date: date, result: result), at: 0)
        for old in records.dropFirst(Self.limit) { removeSteps(old.id); removeAudio(old.id) }
        records = Array(records.prefix(Self.limit))
        save()
        saveSteps(result.steps, result.id)
        if keepsAudio, let audio = result.audio { saveAudio(audio, result.id) }
    }

    /// A kept recording was transcribed again. An earlier text survives a failed attempt.
    public func replace(_ result: DictationResult) {
        guard let index = records.firstIndex(where: { $0.id == result.id }) else { return }
        let old = records[index]
        if let failure = result.failure, old.failure == nil {
            records[index].warning = "Transcribing again failed, so the text was kept. " + failure
        } else {
            var new = DictationRecord(date: old.date, result: result)
            new.original = old.failure == nil && old.text != new.text ? old.text : old.original
            new.pasted = old.pasted
            new.microphone = old.microphone
            records[index] = new
        }
        saveSteps(result.steps, result.id)
        save()
    }

    /// A kept recording was transcribed again as a new transcript, placed above the one it came from.
    public func addVersion(_ result: DictationResult, of source: UUID, audio: Data?, date: Date = Date()) {
        load()
        guard loaded, !records.contains(where: { $0.id == result.id }) else { return }
        var record = DictationRecord(date: date, result: result)
        record.versionOf = source
        record.microphone = records.first { $0.id == source }?.microphone
        records.insert(record, at: records.firstIndex(where: { $0.id == source }) ?? 0)
        for old in records.dropFirst(Self.limit) { removeSteps(old.id); removeAudio(old.id) }
        records = Array(records.prefix(Self.limit))
        save()
        saveSteps(result.steps, result.id)
        if keepsAudio, let audio { saveAudio(audio, result.id) }
    }

    // MARK: Recordings

    private var audioFolder: URL? { url?.deletingLastPathComponent().appendingPathComponent("dictation-audio") }

    public func audioURL(_ id: UUID) -> URL? {
        guard let file = audioFolder?.appendingPathComponent(id.uuidString + ".wav"), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    public func hasAudio(_ id: UUID) -> Bool { audioMemory[id] != nil || audioURL(id) != nil }
    public func audio(_ id: UUID) -> Data? { audioMemory[id] ?? audioURL(id).flatMap { try? Data(contentsOf: $0) } }

    public func clearAudio() {
        audioMemory = [:]
        if let audioFolder { try? FileManager.default.removeItem(at: audioFolder) }
        objectWillChange.send()
    }

    private func saveAudio(_ audio: Data, _ id: UUID) {
        guard let audioFolder else { audioMemory[id] = audio; return }
        do {
            try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = audioFolder.appendingPathComponent(id.uuidString + ".wav")
            // Readable by this user only before any audio is written.
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            try audio.write(to: file)
            trimAudio()
        } catch { self.error = "The recording could not be saved: " + error.localizedDescription }
    }

    /// The oldest recordings make room for new ones.
    func trimAudio(to limit: Int = DictationHistory.maximumAudioBytes) {
        guard let audioFolder else { return }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: audioFolder, includingPropertiesForKeys: Array(keys))) ?? []
        var kept = 0
        let values = files.compactMap { file in (try? file.resourceValues(forKeys: keys)).map { (file, $0.fileSize ?? 0, $0.contentModificationDate ?? .distantPast) } }
        for (file, size, _) in values.sorted(by: { $0.2 > $1.2 }) {
            kept += size
            if kept > limit { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func removeAudio(_ id: UUID) {
        audioMemory[id] = nil
        if let file = audioURL(id) { try? FileManager.default.removeItem(at: file) }
    }

    /// Everything that happened during one dictation, read only when it is shown.
    public func steps(_ id: UUID) -> [DictationStep] {
        guard let file = stepsURL(id) else { return memory[id] ?? [] }
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([DictationStep].self, from: $0) } ?? []
    }

    public func add(_ step: DictationStep, to id: UUID) {
        guard records.contains(where: { $0.id == id }) else { return }
        saveSteps(steps(id) + [step], id)
        objectWillChange.send()
    }

    private func stepsURL(_ id: UUID) -> URL? {
        url?.deletingLastPathComponent().appendingPathComponent("dictation-steps").appendingPathComponent(id.uuidString + ".json")
    }

    private func saveSteps(_ steps: [DictationStep], _ id: UUID) {
        guard !steps.isEmpty else { return }
        guard let file = stepsURL(id) else { memory[id] = steps; return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(steps).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { self.error = "The history could not be saved: " + error.localizedDescription }
    }

    private func removeSteps(_ id: UUID) {
        memory[id] = nil
        if let file = stepsURL(id) { try? FileManager.default.removeItem(at: file) }
    }

    /// Returns the text before this edit, or nil when nothing changed.
    public func edit(_ id: UUID, text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].failure == nil,
              !text.isEmpty, records[index].text != text else { return nil }
        let previous = records[index].text
        records[index].original = records[index].original ?? previous
        records[index].text = text
        save()
        return previous
    }

    /// Saves a corrected transcript and learns from the correction, as editing it in the History tab does.
    /// Returns what was learned, or nil when nothing changed.
    public func correct(_ id: UUID, text: String, fixes: DictationFixes) -> DictationFixes.Lesson? {
        guard let previous = edit(id, text: text) else { return nil }
        return fixes.learn(from: previous, to: text)
    }

    /// Records where the text of a transcript was pasted, or pasted again after a correction.
    public func setPasted(_ id: UUID, _ paste: DictationPaste) {
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].pasted != paste else { return }
        records[index].pasted = paste
        save()
    }

    /// The newest transcript that has text, the one a correction of the last dictation opens.
    public var lastFinished: DictationRecord? { records.first { $0.failure == nil && !$0.text.isEmpty } }

    /// An empty note removes it.
    public func setNote(_ id: UUID, note: String) {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = records.firstIndex(where: { $0.id == id }), (records[index].note ?? "") != note else { return }
        records[index].note = note.isEmpty ? nil : note
        save()
    }

    public func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
        removeSteps(id)
        removeAudio(id)
        save()
    }

    public func clear() {
        for record in records { removeSteps(record.id) }
        clearAudio()
        records = []
        save()
    }

    public func matching(_ query: String) -> [DictationRecord] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return records }
        return records.filter { $0.text.localizedCaseInsensitiveContains(query) || $0.raw.localizedCaseInsensitiveContains(query)
            || $0.note?.localizedCaseInsensitiveContains(query) == true }
    }

    private func save() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(records).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            error = nil
        } catch { self.error = "The history could not be saved: " + error.localizedDescription }
    }
}
