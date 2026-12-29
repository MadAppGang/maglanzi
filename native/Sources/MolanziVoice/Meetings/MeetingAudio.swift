import AVFoundation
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

    /// Writes the sizes into the header of a file whose writer never closed it. Returns the audio bytes it holds.
    static func repair(_ url: URL) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        let bytes = max(0, size - headerSize)
        func little(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: little(UInt32(36 + bytes)))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: little(UInt32(bytes)))
        return bytes
    }

    /// The PCM of a file this writer made.
    static func pcm(_ url: URL) throws -> Data {
        Data(try Data(contentsOf: url).dropFirst(headerSize))
    }
}

/// Cuts a whole channel into longer pieces for transcribing it again: each ends at the quietest moment between
/// `minimumSeconds` and `maximumSeconds`, so a cut rarely splits a word. Silent pieces are dropped.
enum MeetingQuietCutter {
    /// The length of the stretches compared when looking for the quietest moment.
    static let frameSeconds = 0.1

    static func chunks(_ pcm: Data, speaker: MeetingSpeaker, origin: TimeInterval, threshold: Float,
                       minimumSeconds: TimeInterval = 15, maximumSeconds: TimeInterval = 30, shortestSeconds: TimeInterval = 0.5) -> [MeetingChunk] {
        let frameBytes = Int(frameSeconds * MeetingAudioFormat.bytesPerSecond)
        let levels = frameLevels(pcm, frameBytes: frameBytes)
        let minimumFrames = Int(minimumSeconds / frameSeconds)
        let maximumFrames = Int(maximumSeconds / frameSeconds)
        var chunks: [MeetingChunk] = []
        var first = 0
        while first < levels.count {
            var last = levels.count
            if levels.count - first > maximumFrames {
                // The cut lies in the middle of the quietest frame of the window.
                let window = (first + minimumFrames)..<(first + maximumFrames)
                let quietest = window.min { levels[$0] < levels[$1] } ?? window.upperBound
                last = quietest
            }
            let startByte = first * frameBytes
            let endByte = last == levels.count ? pcm.count : last * frameBytes
            let piece = Data(pcm[pcm.startIndex + startByte..<pcm.startIndex + endByte])
            first = last
            guard MeetingAudioFormat.seconds(piece) >= shortestSeconds, isSpeech(levels[(startByte / frameBytes)..<min(levels.count, last)], threshold) else { continue }
            let start = origin + Double(startByte) / MeetingAudioFormat.bytesPerSecond
            chunks.append(MeetingChunk(speaker: speaker, start: start, end: start + MeetingAudioFormat.seconds(piece), pcm: piece))
        }
        return chunks
    }

    /// The loudness of each stretch, the last one possibly shorter.
    static func frameLevels(_ pcm: Data, frameBytes: Int) -> [Float] {
        stride(from: 0, to: pcm.count, by: frameBytes).map { offset in
            MeetingAudioFormat.rms(Data(pcm[pcm.startIndex + offset..<pcm.startIndex + min(pcm.count, offset + frameBytes)]))
        }
    }

    /// Speech when its loudest second is louder than the live chunker's threshold for a whole piece.
    static func isSpeech(_ levels: ArraySlice<Float>, _ threshold: Float) -> Bool {
        let window = Int(1 / frameSeconds)
        let squares = levels.map { $0 * $0 }
        guard squares.count > window else {
            return squares.isEmpty ? false : (squares.reduce(0, +) / Float(squares.count)).squareRoot() >= threshold
        }
        var sum = squares.prefix(window).reduce(0, +)
        var loudest = sum
        for index in window..<squares.count {
            sum += squares[index] - squares[index - window]
            loudest = max(loudest, sum)
        }
        return (loudest / Float(window)).squareRoot() >= threshold
    }
}

/// Reads and writes the kept recordings: WAV while recording, compact AAC afterwards.
enum MeetingAudioFile {
    static let compactExtension = "m4a"
    static let compactBitRate = 24_000
    static let peakCount = 400

    /// 16 kHz mono 16-bit PCM of a recording in either format.
    static func pcm(_ url: URL) throws -> Data {
        if url.pathExtension.lowercased() == "wav" {
            let data = try Data(contentsOf: url)
            if let samples = try? waveData(data) { return samples }
        }
        return try decode(url)
    }

    /// The samples of a 16 kHz mono 16-bit WAV file, after any chunks in front of them.
    static func waveData(_ file: Data) throws -> Data {
        let bytes = [UInt8](file.prefix(4_096))
        guard bytes.count >= 12, Array(bytes[0..<4]) == Array("RIFF".utf8) else { throw VoiceError.recordingFailed }
        var offset = 12
        var isPlain = false
        while offset + 8 <= bytes.count {
            let size = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
            let id = Array(bytes[offset..<offset + 4])
            if id == Array("fmt ".utf8), offset + 24 <= bytes.count {
                let format = Int(bytes[offset + 8]) | Int(bytes[offset + 9]) << 8
                let channels = Int(bytes[offset + 10]) | Int(bytes[offset + 11]) << 8
                let rate = (0..<4).reduce(0) { $0 | Int(bytes[offset + 12 + $1]) << (8 * $1) }
                let bits = Int(bytes[offset + 22]) | Int(bytes[offset + 23]) << 8
                isPlain = format == 1 && channels == 1 && rate == 16_000 && bits == 16
            }
            if id == Array("data".utf8) {
                guard isPlain else { throw VoiceError.recordingFailed }
                // A recording that ended without closing its writer has no size in the header.
                let end = size == 0 ? file.count : min(file.count, offset + 8 + size)
                return Data(file[file.startIndex + offset + 8..<file.startIndex + end])
            }
            offset += 8 + size + size % 2
        }
        throw VoiceError.recordingFailed
    }

    /// Any file AVFoundation reads, converted to 16 kHz mono 16-bit PCM.
    static func decode(_ url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MeetingAudioFormat.sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else { throw VoiceError.recordingFailed }
        let chunkFrames: AVAudioFrameCount = 65_536
        var result = Data()
        result.reserveCapacity(Int(Double(file.length) * MeetingAudioFormat.sampleRate / source.sampleRate) * 2 + 1_024)
        var finished = false
        var failure: Error?
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunkFrames) else { throw VoiceError.recordingFailed }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, state in
                // Reading at the end throws instead of returning nothing.
                if finished || file.framePosition >= file.length { finished = true; state.pointee = .endOfStream; return nil }
                guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else { state.pointee = .endOfStream; return nil }
                do { try file.read(into: input, frameCount: min(count, AVAudioFrameCount(file.length - file.framePosition))) } catch { failure = error }
                if input.frameLength == 0 {
                    finished = true
                    state.pointee = .endOfStream
                    return nil
                }
                state.pointee = .haveData
                return input
            }
            if let failure { throw failure }
            if status == .error { throw error ?? VoiceError.recordingFailed }
            if let samples = output.int16ChannelData, output.frameLength > 0 {
                result.append(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
            }
            if status == .endOfStream { break }
            if status == .inputRanDry, finished { break }
        }
        return result
    }

    /// Writes 16 kHz mono PCM as AAC in an MPEG-4 file, readable by this user only.
    static func encode(_ pcm: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: MeetingAudioFormat.sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: compactBitRate]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let frames = 65_536
            var offset = 0
            while offset < pcm.count {
                let size = min(frames * 2, pcm.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(size / 2)),
                      let channel = buffer.int16ChannelData?[0] else { throw VoiceError.recordingFailed }
                pcm.withUnsafeBytes { raw in
                    UnsafeMutableRawPointer(channel).copyMemory(from: raw.baseAddress! + offset, byteCount: size)
                }
                buffer.frameLength = AVAudioFrameCount(size / 2)
                try file.write(from: buffer)
                offset += size
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The loudest sample of each of `count` equal stretches, from 0 to 255.
    static func peaks(_ pcm: Data, count: Int = peakCount) -> [UInt8] {
        let samples = pcm.count / 2
        guard samples > 0, count > 0 else { return [] }
        let buckets = min(count, samples)
        return pcm.withUnsafeBytes { raw in
            (0..<buckets).map { bucket in
                let first = bucket * samples / buckets
                let last = max(first + 1, (bucket + 1) * samples / buckets)
                var top: Int32 = 0
                for index in first..<last {
                    top = max(top, abs(Int32(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))))
                }
                return UInt8(min(255, top * 255 / 32_767))
            }
        }
    }
}

/// One recording converted to compact audio and checked.
struct MeetingAudioCompaction: Equatable, Sendable {
    var peaks: [UInt8]
    var duration: TimeInterval

    /// Writes `target` from `source` and reads it back; a file that does not hold the whole recording is removed.
    static func convert(_ source: URL, to target: URL) throws -> MeetingAudioCompaction {
        let pcm = try MeetingAudioFile.pcm(source)
        let duration = MeetingAudioFormat.seconds(pcm)
        do {
            try MeetingAudioFile.encode(pcm, to: target)
            let decoded = MeetingAudioFormat.seconds(try MeetingAudioFile.decode(target))
            // The encoder adds a little padding at either end.
            guard abs(decoded - duration) <= max(0.25, duration * 0.01) else { throw MeetingError.compactionFailed }
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        return MeetingAudioCompaction(peaks: MeetingAudioFile.peaks(pcm), duration: duration)
    }
}
