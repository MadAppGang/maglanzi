import Foundation
import MolanziCore

/// One recognized word with its time in the file and, when voices were told apart, the provider's name for its voice.
struct DiarizedWord: Equatable, Sendable {
    var text: String
    /// Seconds from the start of the file.
    var start: TimeInterval
    var end: TimeInterval
    var speaker: String?
    /// Spacing between words, kept so the text reads as the provider wrote it.
    var isSpacing = false
}

/// Transcribes a whole recording with the time of every word, telling voices apart when asked.
protocol MeetingDiarizing: Sendable {
    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord]
}

enum MeetingDiarizers {
    /// nil when the preset's provider cannot tell voices apart.
    static func make(_ preset: DictationPreset) -> MeetingDiarizing? {
        let preset = SpokenLanguages.apply(preset)
        switch preset.speechProvider {
        case .elevenLabs: return ElevenLabsDiarizer(preset: preset)
        case .deepgram: return DeepgramDiarizer(preset: preset)
        default: return nil
        }
    }

    static func contentType(_ file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "m4a", "mp4": return "audio/mp4"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }

    /// A whole meeting takes a while to process.
    static let timeout: TimeInterval = 900

    static func key(_ provider: VoiceProvider, _ preset: DictationPreset) throws -> String {
        guard let key = VoiceKeychain.key(for: provider, baseURL: preset.baseURL), !key.isEmpty else {
            throw VoiceError.missingKey(provider.rawValue)
        }
        return key
    }

    static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw VoiceError.provider("HTTP \(status): " + (ProviderMessage.parse(data) ?? "The request failed.")) }
        return data
    }
}

/// ElevenLabs Scribe, which returns every word with its voice when asked to diarize.
struct ElevenLabsDiarizer: MeetingDiarizing {
    let preset: DictationPreset
    var endpoint: String?

    func request(_ audio: Data, file: URL, identifySpeakers: Bool, key: String) throws -> URLRequest {
        var request = try ElevenLabsBatch.request(audio, preset: preset, key: key, endpoint: endpoint,
                                                  extraFields: [("diarize", String(identifySpeakers)), ("timestamps_granularity", "word")],
                                                  fileName: file.lastPathComponent, contentType: MeetingDiarizers.contentType(file))
        request.timeoutInterval = MeetingDiarizers.timeout
        return request
    }

    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord] {
        let audio = try Data(contentsOf: file)
        let data = try await MeetingDiarizers.send(try request(audio, file: file, identifySpeakers: identifySpeakers,
                                                               key: MeetingDiarizers.key(.elevenLabs, preset)))
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> [DiarizedWord] {
        struct Response: Decodable {
            struct Word: Decodable {
                var text: String
                var start: Double?
                var end: Double?
                var type: String?
                var speaker_id: String?
            }
            var words: [Word]?
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        var result: [DiarizedWord] = []
        for word in response.words ?? [] {
            switch word.type ?? "word" {
            case "word":
                guard let start = word.start else { continue }
                result.append(DiarizedWord(text: word.text, start: start, end: word.end ?? start, speaker: word.speaker_id))
            case "spacing":
                let start = word.start ?? result.last?.end ?? 0
                result.append(DiarizedWord(text: word.text, start: start, end: word.end ?? start, speaker: word.speaker_id, isSpacing: true))
            default: continue
            }
        }
        return result
    }
}

/// Deepgram's prerecorded API, which numbers voices when asked to diarize.
struct DeepgramDiarizer: MeetingDiarizing {
    let preset: DictationPreset
    var endpoint: String?

    func request(_ audio: Data, file: URL, identifySpeakers: Bool, key: String) throws -> URLRequest {
        guard var parts = URLComponents(string: (endpoint ?? "https://api.deepgram.com") + "/v1/listen") else { throw VoiceError.unsupportedProvider }
        parts.queryItems = [URLQueryItem(name: "model", value: preset.speechModel), URLQueryItem(name: "punctuate", value: "true"),
                            URLQueryItem(name: "smart_format", value: String(preset.smartFormatting)),
                            URLQueryItem(name: "diarize", value: String(identifySpeakers))]
        if case .string(let language)? = UnifiedVoiceBackend.speechOptions(preset)["deepgram"]?["language"] {
            parts.queryItems?.append(URLQueryItem(name: "language", value: language))
        }
        guard let url = parts.url else { throw VoiceError.unsupportedProvider }
        var request = URLRequest(url: UnifiedVoiceBackend.deepgramURL(url, preset), timeoutInterval: MeetingDiarizers.timeout)
        request.httpMethod = "POST"
        request.setValue("Token " + key, forHTTPHeaderField: "Authorization")
        request.setValue(MeetingDiarizers.contentType(file), forHTTPHeaderField: "Content-Type")
        request.httpBody = audio
        return request
    }

    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord] {
        let audio = try Data(contentsOf: file)
        let data = try await MeetingDiarizers.send(try request(audio, file: file, identifySpeakers: identifySpeakers,
                                                               key: MeetingDiarizers.key(.deepgram, preset)))
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> [DiarizedWord] {
        struct Response: Decodable {
            struct Results: Decodable { var channels: [Channel] }
            struct Channel: Decodable { var alternatives: [Alternative] }
            struct Alternative: Decodable { var words: [Word]? }
            struct Word: Decodable {
                var word: String
                var punctuated_word: String?
                var start: Double
                var end: Double
                var speaker: Int?
            }
            var results: Results
        }
        let words = try JSONDecoder().decode(Response.self, from: data).results.channels.first?.alternatives.first?.words ?? []
        var result: [DiarizedWord] = []
        for word in words {
            if !result.isEmpty { result.append(DiarizedWord(text: " ", start: word.start, end: word.start, speaker: word.speaker.map(String.init), isSpacing: true)) }
            result.append(DiarizedWord(text: word.punctuated_word ?? word.word, start: word.start, end: word.end, speaker: word.speaker.map(String.init)))
        }
        return result
    }
}

/// Groups words into segments: a new segment starts when the voice changes, after a pause, or once a long
/// stretch reaches the end of a sentence.
enum MeetingTurns {
    static let pause: TimeInterval = 1.5
    static let sentenceSeconds: TimeInterval = 20
    static let longestSeconds: TimeInterval = 45

    static func segments(_ words: [DiarizedWord], speaker: MeetingSpeaker, offset: TimeInterval, identified: Bool) -> [MeetingSegment] {
        var voices: [String: Int] = [:]
        func voice(_ id: String?) -> Int? {
            guard identified else { return nil }
            let id = id ?? ""
            if let number = voices[id] { return number }
            let number = voices.count + 1
            voices[id] = number
            return number
        }

        var segments: [MeetingSegment] = []
        var current: (start: TimeInterval, end: TimeInterval, voice: Int?, text: String)?
        func close() {
            if let segment = current {
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    segments.append(MeetingSegment(start: offset + segment.start, end: offset + segment.end, speaker: speaker, text: text,
                                                   voice: segment.voice))
                }
            }
            current = nil
        }
        for word in words {
            if word.isSpacing {
                current?.text += word.text
                continue
            }
            let number = voice(word.speaker)
            if let segment = current {
                let length = word.end - segment.start
                let endsSentence = segment.text.trimmingCharacters(in: .whitespaces).last.map { ".?!…".contains($0) } ?? false
                if segment.voice != number || word.start - segment.end > pause || length > longestSeconds
                    || (endsSentence && segment.end - segment.start > sentenceSeconds) {
                    close()
                }
            }
            if var segment = current {
                // Spacing may have been skipped by the provider.
                if let last = segment.text.last, !last.isWhitespace, !(word.text.first?.isPunctuation ?? false) { segment.text += " " }
                segment.text += word.text
                segment.end = max(segment.end, word.end)
                current = segment
            } else {
                current = (word.start, word.end, number, word.text)
            }
        }
        close()
        return segments
    }
}
