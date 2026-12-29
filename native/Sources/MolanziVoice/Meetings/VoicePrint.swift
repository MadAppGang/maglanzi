import CoreML
import Foundation

/// What one voice sounds like, as a direction in the model's space: the closer two of them point, the more alike the voices.
public struct VoicePrint: Codable, Equatable, Sendable {
    /// The model that made it and how the speech was picked for it; only voiceprints made the same way can be compared.
    public var model: String
    /// How much speech it was made from.
    public var seconds: TimeInterval
    /// Little-endian 32-bit floats of length 1 together.
    private var data: Data

    public init(model: String, seconds: TimeInterval, values: [Float]) {
        self.model = model
        self.seconds = seconds
        data = Self.normalized(values).withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public var values: [Float] {
        data.withUnsafeBytes { raw in (0..<raw.count / 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
    }

    static func normalized(_ values: [Float]) -> [Float] {
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? values.map { $0 / length } : values
    }

    /// From -1 to 1; nil when the two cannot be compared.
    static func similarity(_ a: [Float], _ b: [Float]) -> Float? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }
}

/// Turns the speech of voices into voiceprints.
protocol VoicePrinting: Sendable {
    var model: String { get }
    /// One result per voice; each voice is a few windows of `VoiceSpeech.windowSamples` samples.
    func voiceprints(_ voices: [[[Float]]]) async throws -> [[Float]]
}

/// ReDimNet2+ on this Mac.
struct CoreMLVoicePrinter: VoicePrinting {
    let model = "redimnet2-plus/sound-only"
    /// A compiled Core ML model.
    let url: URL

    /// The model inside the app; nil outside of it.
    static var bundled: CoreMLVoicePrinter? {
        Bundle.main.url(forResource: "VoiceModel", withExtension: "mlmodelc").map(CoreMLVoicePrinter.init)
    }

    func voiceprints(_ voices: [[[Float]]]) async throws -> [[Float]] {
        try await Task.detached(priority: .utility) {
            let configuration = MLModelConfiguration()
            // The Neural Engine runs this model without an error but returns unrelated voiceprints.
            configuration.computeUnits = .cpuOnly
            let model = try MLModel(contentsOf: url, configuration: configuration)
            return try voices.map { windows in
                var sum: [Float] = []
                for window in windows {
                    try Task.checkCancellation()
                    let print = VoicePrint.normalized(try Self.run(model, window))
                    sum = sum.isEmpty ? print : zip(sum, print).map(+)
                }
                return VoicePrint.normalized(sum)
            }
        }.value
    }

    private static func run(_ model: MLModel, _ window: [Float]) throws -> [Float] {
        let input = try MLMultiArray(shape: [1, NSNumber(value: window.count)], dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in _ = buffer.update(from: window) }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["waveform": input]))
        guard let result = output.featureValue(for: "voiceprint")?.multiArrayValue else { throw MeetingError.voicesUnreadable }
        return (0..<result.count).map { result[$0].floatValue }
    }
}

/// Picks the speech a voiceprint is made from.
enum VoiceSpeech {
    /// The model takes exactly 5 s at 16 kHz.
    static let windowSamples = 80_000
    static let longestSeconds: TimeInterval = 30
    /// Less speech than this says too little about a voice.
    static let shortestSeconds: TimeInterval = 2
    static let shortestSpan: TimeInterval = 1
    /// Cut from both ends of a stretch, where another voice may still be heard.
    static let margin: TimeInterval = 0.15

    /// The stretches with the most sound, joined without their silent parts and cut into windows; nil when there is too little
    /// speech. A provider's times can cover long silences, and the voiceprint of silence looks like the one of any other
    /// silence, so two quiet people would pass for the same one. `pcm` is 16 kHz mono 16-bit.
    static func windows(_ pcm: Data, spans: [ClosedRange<TimeInterval>]) -> (windows: [[Float]], seconds: TimeInterval)? {
        let total = pcm.count / 2
        var samples: [Float] = []
        let limit = Int(longestSeconds * MeetingAudioFormat.sampleRate)
        let sounds = spans.compactMap { span -> [Range<Int>]? in
            let first = max(0, Int((span.lowerBound + margin) * MeetingAudioFormat.sampleRate))
            let last = min(total, Int((span.upperBound - margin) * MeetingAudioFormat.sampleRate))
            guard last > first else { return nil }
            let sounds = MeetingSound.ranges(pcm, in: first..<last)
            return sounds.reduce(0) { $0 + $1.count } >= Int(shortestSpan * MeetingAudioFormat.sampleRate) ? sounds : nil
        }.sorted { $0.reduce(0) { $0 + $1.count } > $1.reduce(0) { $0 + $1.count } }
        pcm.withUnsafeBytes { raw in
            for range in sounds.joined() where samples.count < limit {
                for index in range.prefix(limit - samples.count) {
                    samples.append(Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768)
                }
            }
        }
        let seconds = Double(samples.count) / MeetingAudioFormat.sampleRate
        guard seconds >= shortestSeconds else { return nil }
        var windows: [[Float]] = []
        for start in stride(from: 0, to: samples.count, by: windowSamples) {
            let window = Array(samples[start..<min(samples.count, start + windowSamples)])
            // A short rest adds little to the full windows before it; on its own it is repeated to fill one.
            if window.count < windowSamples / 2, !windows.isEmpty { break }
            windows.append((0..<windowSamples).map { window[$0 % window.count] })
        }
        return (windows, seconds)
    }
}
