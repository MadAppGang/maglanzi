import Foundation
import MolanziCore
import MolanziVoice

// One JSON request per line on standard input: {"id", "provider", "model", "audio"} with the path of
// a WAV file. One JSON answer per line on standard output, tagged with the same id, in any order.
// Keys come from the file tools/test-keys.py writes; none is printed.
struct Request: Decodable { var id: String; var provider: String; var model: String; var audio: String }
struct Answer: Encodable { var id: String; var text = ""; var error: String?; var first: Double?; var total = 0.0; var seconds = 0.0 }
final class Clock: @unchecked Sendable { var first: Date? }

func keys() -> [String: String] {
    let path = ProcessInfo.processInfo.environment["MOLANZI_TEST_KEYS"] ?? "~/.config/molanzi/test-keys.env"
    guard let text = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else { return [:] }
    var found: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, !parts[1].isEmpty { found[parts[0]] = parts[1] }
    }
    return found
}

let known = keys()
let output = NSLock()
func reply(_ answer: Answer) {
    output.withLock { FileHandle.standardOutput.write(try! JSONEncoder().encode(answer) + Data("\n".utf8)) }
}

let group = DispatchGroup()
while let line = readLine() {
    guard let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8)) else { continue }
    group.enter()
    Task {
        defer { group.leave() }
        var answer = Answer(id: request.id)
        do {
            guard let provider = VoiceProvider(rawValue: request.provider) else { throw CocoaError(.featureUnsupported) }
            let audio = try Data(contentsOf: URL(fileURLWithPath: request.audio))
            answer.seconds = RecordedAudio.seconds(audio)
            let preset = DictationPreset(speechProvider: provider, speechModel: request.model)
            let clock = Clock(), start = Date()
            answer.text = try await RecordingTranscriber.transcribe(audio, preset: preset, key: { known[$0.rawValue] }) { _ in
                if clock.first == nil { clock.first = Date() }
            }
            answer.total = Date().timeIntervalSince(start)
            answer.first = clock.first?.timeIntervalSince(start)
        } catch { answer.error = String(((error as? LocalizedError)?.errorDescription ?? String(describing: error)).prefix(300)) }
        reply(answer)
    }
}
group.wait()
// A model still loaded on the GPU must not be torn down by exit handlers; every answer is written.
_exit(0)
