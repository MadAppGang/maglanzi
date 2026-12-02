import Foundation
import MolanziCore

/// Recognition of a finished recording, with the options the SDK does not send.
enum ElevenLabsBatch {
    static func request(_ audio: Data, preset: DictationPreset, key: String, endpoint: String? = nil,
                        boundary: String = "molanzi-" + UUID().uuidString, extraFields: [(String, String)] = [],
                        fileName: String = "audio.wav", contentType: String = "audio/wav") throws -> URLRequest {
        guard let url = URL(string: (endpoint ?? "https://api.elevenlabs.io") + "/v1/speech-to-text") else { throw VoiceError.unsupportedProvider }
        var fields = [("model_id", preset.speechModel), ("tag_audio_events", String(!preset.smartFormatting))]
        // The first model generation has neither option.
        if preset.speechModel != "scribe_v1" {
            fields.append(("no_verbatim", String(preset.smartFormatting)))
            fields += ElevenLabsTerms.usable(preset.dictionary).map { ("keyterms", $0) }
        }
        if preset.languages.count == 1 { fields.append(("language_code", preset.languages[0])) }
        fields += extraFields
        var body = Data()
        for (name, value) in fields {
            let clean = value.components(separatedBy: .newlines).joined(separator: " ")
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(clean)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url, timeoutInterval: 110)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func transcribe(_ audio: Data, preset: DictationPreset, key: String, endpoint: String? = nil) async throws -> String {
        let request = try request(audio, preset: preset, key: key, endpoint: endpoint)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw VoiceError.provider("HTTP \(status): " + (ProviderMessage.parse(data) ?? "The request failed.")) }
        struct Response: Decodable { var text: String }
        return try JSONDecoder().decode(Response.self, from: data).text
    }
}

/// Redirects are not followed, so a key never reaches another host.
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
