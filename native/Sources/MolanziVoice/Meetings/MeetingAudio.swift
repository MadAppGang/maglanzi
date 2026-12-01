import Foundation

/// Who speaks in a part of a meeting: the microphone is the user, the Mac's sound is everyone else.
public enum MeetingSpeaker: String, Codable, CaseIterable, Sendable {
    case me, them
}

/// Delivers 16 kHz mono 16-bit PCM. Callbacks arrive on any thread.
protocol MeetingAudioSource: AnyObject {
    var onAudio: ((Data) -> Void)? { get set }
    /// A failure after a successful start; the source delivers nothing more.
    var onFailure: ((Error) -> Void)? { get set }
    func start() throws
    func stop()
}

enum MeetingAudioFormat {
    static let sampleRate = 16_000.0
    static let bytesPerSecond = 32_000.0

    static func seconds(_ pcm: Data) -> TimeInterval { Double(pcm.count) / bytesPerSecond }

    /// The root mean square of 16-bit samples, from 0 to 1.
    static func rms(_ pcm: Data) -> Float {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        let sum = pcm.withUnsafeBytes { raw in
            (0..<count).reduce(Float(0)) { total, index in
                let sample = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
                return total + sample * sample
            }
        }
        return (sum / Float(count)).squareRoot()
    }
}

/// A piece of one channel, ready to transcribe.
struct MeetingChunk: Equatable, Sendable {
    var speaker: MeetingSpeaker
    /// Seconds from the start of the meeting.
    var start: TimeInterval
    var end: TimeInterval
    var pcm: Data
}

/// Cuts one channel into consecutive pieces of equal length and drops the silent ones.
struct MeetingChunker: Sendable {
    let speaker: MeetingSpeaker
    /// Pieces quieter than this are silence.
    let threshold: Float
    let chunkSeconds: TimeInterval
    /// A last piece shorter than this is not worth a request.
    let minimumSeconds: TimeInterval
    /// Where the channel's first sample lies in the meeting.
    private(set) var origin: TimeInterval?
    private var consumed = 0
    private var pending = Data()

    init(speaker: MeetingSpeaker, threshold: Float, chunkSeconds: TimeInterval = 5, minimumSeconds: TimeInterval = 0.5, origin: TimeInterval? = nil) {
        self.speaker = speaker
        self.threshold = threshold
        self.chunkSeconds = chunkSeconds
        self.minimumSeconds = minimumSeconds
        self.origin = origin
    }

    static func threshold(_ speaker: MeetingSpeaker) -> Float { speaker == .me ? 0.006 : 0.004 }

    /// `elapsed` is when this audio arrived, in seconds from the start of the meeting.
    mutating func append(_ pcm: Data, at elapsed: TimeInterval) -> [MeetingChunk] {
        if origin == nil { origin = max(0, elapsed - MeetingAudioFormat.seconds(pcm)) }
        pending.append(pcm)
        let size = Int(chunkSeconds * MeetingAudioFormat.bytesPerSecond)
        var chunks: [MeetingChunk] = []
        while pending.count >= size {
            if let chunk = take(size) { chunks.append(chunk) }
        }
        return chunks
    }

    /// The rest of the channel when it ends.
    mutating func finish() -> MeetingChunk? {
        guard MeetingAudioFormat.seconds(pending) >= minimumSeconds else { pending = Data(); return nil }
        return take(pending.count)
    }

    private mutating func take(_ size: Int) -> MeetingChunk? {
        let pcm = Data(pending.prefix(size))
        pending = Data(pending.dropFirst(size))
        let start = (origin ?? 0) + Double(consumed) / MeetingAudioFormat.bytesPerSecond
        consumed += pcm.count
        guard MeetingAudioFormat.rms(pcm) >= threshold else { return nil }
        return MeetingChunk(speaker: speaker, start: start, end: start + MeetingAudioFormat.seconds(pcm), pcm: pcm)
    }
}

/// Writes 16 kHz mono 16-bit PCM to a WAV file as it arrives, readable by this user only.
final class WaveFileWriter {
    static let headerSize = 44
    let url: URL
    private let handle: FileHandle
    private var bytes = 0

    init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: url.path, contents: Wave.file(Data()), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func append(_ pcm: Data) throws {
        try handle.write(contentsOf: pcm)
        bytes += pcm.count
    }

    /// Writes the final sizes into the header.
    func close() throws {
        defer { try? handle.close() }
        func little(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: little(UInt32(36 + bytes)))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: little(UInt32(bytes)))
    }

    /// The PCM of a file this writer made.
    static func pcm(_ url: URL) throws -> Data {
        Data(try Data(contentsOf: url).dropFirst(headerSize))
    }
}
