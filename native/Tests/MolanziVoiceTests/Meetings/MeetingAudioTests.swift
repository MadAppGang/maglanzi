import XCTest
@testable import MolanziVoice

/// 16 kHz mono 16-bit PCM of a steady tone at `amplitude` (0 to 1).
func meetingTone(_ seconds: TimeInterval, amplitude: Float) -> Data {
    let count = Int(seconds * 16_000)
    var data = Data(capacity: count * 2)
    for index in 0..<count {
        let value = Int16(amplitude * 32_767 * sin(Float(index) * 2 * .pi * 440 / 16_000))
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    return data
}

final class MeetingAudioTests: XCTestCase {
    func testRmsOfSilenceAndTone() {
        XCTAssertEqual(MeetingAudioFormat.rms(Data(count: 3_200)), 0)
        XCTAssertEqual(MeetingAudioFormat.rms(meetingTone(1, amplitude: 0.5)), Float(0.5) / Float(2).squareRoot(), accuracy: 0.01)
    }

    func testCutsFiveSecondPiecesWithoutOverlap() {
        var chunker = MeetingChunker(speaker: .me, threshold: 0.006)
        var chunks: [MeetingChunk] = []
        for second in 1...12 { chunks += chunker.append(meetingTone(1, amplitude: 0.1), at: 3 + Double(second)) }
        XCTAssertEqual(chunks.map(\.start), [3, 8])
        XCTAssertEqual(chunks.map(\.end), [8, 13])
        XCTAssertEqual(chunks.map(\.pcm.count), [160_000, 160_000])
        let last = chunker.finish()
        XCTAssertEqual(last?.start, 13)
        XCTAssertEqual(last?.end, 15)
    }

    func testDropsSilentPiecesButKeepsTheClock() {
        var chunker = MeetingChunker(speaker: .them, threshold: MeetingChunker.threshold(.them))
        let quiet = chunker.append(meetingTone(5, amplitude: 0.003), at: 5)
        let loud = chunker.append(meetingTone(5, amplitude: 0.05), at: 10)
        XCTAssertEqual(quiet, [])
        XCTAssertEqual(loud.map(\.start), [5])
        XCTAssertEqual(loud.first?.speaker, .them)
    }

    func testTheMicrophoneNeedsMoreThanTheMacsSound() {
        let tone = meetingTone(5, amplitude: 0.007)
        var me = MeetingChunker(speaker: .me, threshold: MeetingChunker.threshold(.me))
        var them = MeetingChunker(speaker: .them, threshold: MeetingChunker.threshold(.them))
        XCTAssertEqual(me.append(tone, at: 5).count, 0)
        XCTAssertEqual(them.append(tone, at: 5).count, 1)
    }

    func testATinyRestIsNotTranscribed() {
        var chunker = MeetingChunker(speaker: .me, threshold: 0.006)
        _ = chunker.append(meetingTone(0.3, amplitude: 0.5), at: 0.3)
        XCTAssertNil(chunker.finish())
    }

    func testSegmentsStayInSpokenOrder() {
        var segments: [MeetingSegment] = []
        for (start, speaker) in [(10.0, MeetingSpeaker.them), (0, .me), (5, .them), (5, .me), (20, .me)] {
            MeetingSegment.insert(MeetingSegment(start: start, end: start + 5, speaker: speaker, text: "\(speaker)\(Int(start))"), into: &segments)
        }
        XCTAssertEqual(segments.map(\.text), ["me0", "them5", "me5", "them10", "me20"])
    }

    func testTheWaveFileHoldsEverySample() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)/me.wav")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = try WaveFileWriter(url: url)
        let first = meetingTone(1, amplitude: 0.2)
        let second = meetingTone(0.5, amplitude: 0.4)
        try writer.append(first)
        try writer.append(second)
        try writer.close()
        XCTAssertEqual(try WaveFileWriter.pcm(url), first + second)
        XCTAssertEqual(try Wave.samples(Data(contentsOf: url)).count, 24_000)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }
}
