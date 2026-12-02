import Foundation
import MolanziCore

enum LiveEvent: Equatable { case none, ready, interim, text, complete }

/// One provider's streaming messages. Pure state: no sockets and no clocks.
protocol LiveDialect: Sendable {
    func request(key: String, endpoint: String?) throws -> URLRequest
    /// Sent as soon as the connection opens.
    var opening: [String] { get }
    /// Sent once the provider is ready, before any audio.
    var beforeAudio: [String] { get }
    func audio(_ pcm: Data) -> String
    /// Sent after the last audio.
    var closing: [String] { get }
    var text: String { get }
    /// Words that may still change; shown, never delivered.
    var interim: String { get }
    mutating func receive(_ message: Data) throws -> LiveEvent
}

enum LiveDialects {
    static func make(_ preset: DictationPreset) -> LiveDialect? {
        guard VoiceModelCatalog.isLive(preset.speechModel) else { return nil }
        switch preset.speechProvider {
        case .google: return GeminiLive(preset)
        case .elevenLabs: return ElevenLabsLive(preset)
        default: return nil
        }
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct GeminiLive: LiveDialect {
    private let model: String
    private let smart: Bool
    private let terms: [String]
    private let languages: [String]
    private(set) var text = ""
    private(set) var interim = ""

    init(_ preset: DictationPreset) {
        model = preset.speechModel
        smart = preset.smartFormatting
        terms = preset.dictionary
        languages = preset.languages
    }

    func request(key: String, endpoint: String?) throws -> URLRequest {
        let base = (endpoint ?? "wss://generativelanguage.googleapis.com")
            + "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        guard var parts = URLComponents(string: base) else { throw VoiceError.unsupportedProvider }
        parts.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = parts.url else { throw VoiceError.unsupportedProvider }
        return URLRequest(url: url, timeoutInterval: 15)
    }

    var opening: [String] {
        var transcription: [String: Any] = ["mode": smart ? "SMART" : "VERBATIM"]
        if !terms.isEmpty { transcription["customVocabulary"] = terms }
        if !languages.isEmpty { transcription["languageCodes"] = languages }
        return [LiveDialects.json(["setup": [
            "model": "models/" + model,
            "generationConfig": ["responseModalities": ["TEXT"]],
            "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
            "inputAudioTranscription": transcription
        ] as [String: Any]])]
    }
    var beforeAudio: [String] { [LiveDialects.json(["realtimeInput": ["activityStart": [String: Any]()]])] }
    func audio(_ pcm: Data) -> String {
        LiveDialects.json(["realtimeInput": ["audio": ["data": pcm.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
    }
    var closing: [String] { [LiveDialects.json(["realtimeInput": ["activityEnd": [String: Any]()]])] }

    mutating func receive(_ message: Data) throws -> LiveEvent {
        guard let event = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { return .none }
        if event["error"] != nil { throw VoiceError.provider(ProviderMessage.parse(message) ?? "Live transcription failed.") }
        if event["setupComplete"] != nil { return .ready }
        guard let content = event["serverContent"] as? [String: Any] else { return .none }
        var result = LiveEvent.none
        if let partial = content["interimInputTranscription"] as? [String: Any], let value = partial["text"] as? String {
            interim = value
            result = .interim
        }
        if let transcript = content["inputTranscription"] as? [String: Any] {
            let value = transcript["text"] as? String ?? ""
            // Smart mode repeats the whole edited text, and an edit may clear it; verbatim sends the next segment.
            text = smart ? value : text + value
            interim = ""
            result = .text
        }
        if content["turnComplete"] as? Bool == true || content["generationComplete"] as? Bool == true { result = .complete }
        return result
    }
}

struct ElevenLabsLive: LiveDialect {
    private let model: String
    private let smart: Bool
    private let terms: [String]
    private var segments: [String] = []
    private(set) var interim = ""
    private let language: String?
    private static let afterCommit: Set<String> = ["commit_throttled", "insufficient_audio_activity"]

    init(_ preset: DictationPreset) {
        model = preset.speechModel
        smart = preset.smartFormatting
        language = preset.languages.count == 1 ? preset.languages[0] : nil
        var length = 0
        terms = Array(ElevenLabsTerms.usable(preset.dictionary).prefix(50).prefix { length += $0.count; return length <= 1_000 })
    }

    var text: String { segments.joined(separator: " ") }

    func request(key: String, endpoint: String?) throws -> URLRequest {
        guard var parts = URLComponents(string: (endpoint ?? "wss://api.elevenlabs.io") + "/v1/speech-to-text/realtime") else {
            throw VoiceError.unsupportedProvider
        }
        parts.queryItems = [URLQueryItem(name: "model_id", value: model), URLQueryItem(name: "audio_format", value: "pcm_16000"),
                            URLQueryItem(name: "commit_strategy", value: "manual"),
                            URLQueryItem(name: "no_verbatim", value: String(smart))]
            + terms.map { URLQueryItem(name: "keyterms", value: $0) }
            + (language.map { [URLQueryItem(name: "language_code", value: $0)] } ?? [])
        // A plus sign in a query means a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw VoiceError.unsupportedProvider }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        return request
    }

    var opening: [String] { [] }
    var beforeAudio: [String] { [] }
    func audio(_ pcm: Data) -> String { chunk(pcm, commit: false) }
    var closing: [String] { [chunk(Data(), commit: true)] }

    private func chunk(_ pcm: Data, commit: Bool) -> String {
        LiveDialects.json(["message_type": "input_audio_chunk", "audio_base_64": pcm.base64EncodedString(),
                           "commit": commit, "sample_rate": 16_000])
    }

    mutating func receive(_ message: Data) throws -> LiveEvent {
        guard let event = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let type = event["message_type"] as? String else { return .none }
        switch type {
        case "session_started": return .ready
        case "partial_transcript":
            interim = event["text"] as? String ?? ""
            return .interim
        case "committed_transcript":
            interim = ""
            let value = (event["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { segments.append(value) }
            return .complete
        default:
            guard let reason = event["error"] as? String else { return .none }
            // Nothing was left to commit; the text so far is complete.
            if Self.afterCommit.contains(type), !segments.isEmpty { return .complete }
            throw VoiceError.provider(reason.isEmpty ? type : String(reason.prefix(300)))
        }
    }
}

/// The provider rejects a request with a term outside these limits.
enum ElevenLabsTerms {
    static func usable(_ terms: [String]) -> [String] {
        terms.filter { term in
            term.count <= 50 && term.split(whereSeparator: \.isWhitespace).count <= 5 && !term.contains { "<>{}[]\\".contains($0) }
        }
    }
}
