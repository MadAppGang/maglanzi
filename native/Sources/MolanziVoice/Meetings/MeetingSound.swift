import AVFoundation
import Foundation

/// Finds the parts of a recording where something is heard.
public enum MeetingSound {
    /// Speech in a call is well above this level, the noise of a silent line below it; about -50 dB.
    static let speechLevel: Float = 0.003
    /// About -60 dB: anything a listener may want to hear.
    static let audibleLevel: Float = 0.001
    private static let frame = 320
    /// Frames kept around a sound, so that words are not clipped.
    private static let around = 5

    /// The parts of `range` with speech, in samples of 16 kHz mono 16-bit audio.
    static func ranges(_ pcm: Data, in range: Range<Int>) -> [Range<Int>] {
        pcm.withUnsafeBytes { raw in
            loud(count: range.count, above: speechLevel) { index in
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: (range.lowerBound + index) * 2, as: Int16.self))) / 32_768
            }
        }.map { $0.lowerBound + range.lowerBound..<$0.upperBound + range.lowerBound }
    }

    private static func loud(count: Int, above level: Float, _ sample: (Int) -> Float) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for start in stride(from: 0, to: count, by: frame) {
            let end = min(count, start + frame)
            var sum: Float = 0
            for index in start..<end { sum += sample(index) * sample(index) }
            guard (sum / Float(end - start)).squareRoot() >= level else { continue }
            let wide = max(0, start - around * frame)..<min(count, end + around * frame)
            if let last = result.last, last.upperBound >= wide.lowerBound {
                result[result.count - 1] = last.lowerBound..<wide.upperBound
            } else {
                result.append(wide)
            }
        }
        return result
    }

    /// The stretch without the silence before its first sound and after its last one, in seconds of the file; unchanged
    /// when nothing is heard in it or the file cannot be read.
    public static func trimmed(_ url: URL, _ stretch: ClosedRange<TimeInterval>) -> ClosedRange<TimeInterval> {
        guard let file = try? AVAudioFile(forReading: url) else { return stretch }
        let rate = file.processingFormat.sampleRate
        let first = max(0, AVAudioFramePosition(stretch.lowerBound * rate)), last = min(file.length, AVAudioFramePosition(stretch.upperBound * rate))
        guard last > first, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(last - first)) else {
            return stretch
        }
        file.framePosition = first
        guard (try? file.read(into: buffer, frameCount: AVAudioFrameCount(last - first))) != nil, let samples = buffer.floatChannelData?[0] else {
            return stretch
        }
        let sounds = loud(count: Int(buffer.frameLength), above: audibleLevel) { samples[$0] }
        guard let start = sounds.first?.lowerBound, let end = sounds.last?.upperBound else { return stretch }
        return Double(first + Int64(start)) / rate...Double(first + Int64(end)) / rate
    }
}
