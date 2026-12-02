import Foundation
import LocalText

// One JSON request per line on standard input, one JSON answer per line on standard output.
struct Request: Decodable { var path: String; var format: String; var system: String; var user: String }
struct Answer: Encodable { var text = ""; var error: String?; var input = 0; var output = 0; var first = 0.0; var total = 0.0 }

final class Clock: @unchecked Sendable { var first: Date? }

while let line = readLine() {
    var answer = Answer()
    do {
        let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
        guard let format = ChatFormat(rawValue: request.format) else { throw CocoaError(.featureUnsupported) }
        let clock = Clock(), start = Date()
        let result = try await TextEngine.shared.generate(path: request.path, format: format, system: request.system, user: request.user) { _ in
            if clock.first == nil { clock.first = Date() }
        }
        answer.total = Date().timeIntervalSince(start)
        answer.first = clock.first?.timeIntervalSince(start) ?? answer.total
        answer.text = result.text
        answer.input = result.inputTokens
        answer.output = result.outputTokens
    } catch { answer.error = error.localizedDescription }
    FileHandle.standardOutput.write(try JSONEncoder().encode(answer) + Data("\n".utf8))
}
TextEngine.shared.shutDown()
