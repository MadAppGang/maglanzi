import Foundation
import MolanziCore

/// Reads the models a provider offers.
public enum VoiceModelCatalog {
    /// vision: chat models that also read images.
    public enum Purpose: Sendable { case speech, text, vision }

    /// The speech model selected when the provider changes; the user picks the text model.
    public static func suggestedSpeechModel(_ provider: VoiceProvider) -> String {
        switch provider {
        case .local: return LocalModels.speech.first(where: \.recommended)?.id ?? LocalModels.speech[0].id
        case .openAI: return "gpt-transcribe"
        case .groq: return "whisper-large-v3-turbo"
        case .google: return "gemini-3.5-transcribe"
        case .deepgram: return "nova-3-general"
        case .elevenLabs: return "scribe_v3"
        case .mistral: return "voxtral-mini-latest"
        case .anthropic, .openRouter, .custom: return ""
        }
    }

    public static func models(for provider: VoiceProvider, purpose: Purpose, baseURL: String = "",
                              key: String) async throws -> [String] {
        // The local text engine reads no images.
        if provider == .local { return purpose == .vision ? [] : LocalModels.choices(purpose == .speech ? .speech : .text).map(\.id) }
        // This provider's model list has no speech recognition models.
        if provider == .elevenLabs { return purpose == .speech ? ["scribe_v3", "scribe_v3_live", "scribe_v2", "scribe_v2_medical", "scribe_v1"] : [] }
        let request = try request(for: provider, key: key, baseURL: baseURL)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw VoiceError.modelList(0, nil) }
        guard http.statusCode == 200 else {
            let reason = ProviderMessage.parse(data).map { key.isEmpty ? $0 : $0.replacingOccurrences(of: key, with: "•••") }
            throw VoiceError.modelList(http.statusCode, reason)
        }
        return try parse(data, provider: provider, purpose: purpose)
    }

    static func request(for provider: VoiceProvider, key: String, baseURL: String = "") throws -> URLRequest {
        let address: String
        var headers: [String: String] = [:]
        let bearer = key.isEmpty ? [:] : ["Authorization": "Bearer " + key]
        switch provider {
        case .openAI: address = "https://api.openai.com/v1/models"; headers = bearer
        case .groq: address = "https://api.groq.com/openai/v1/models"; headers = bearer
        case .mistral: address = "https://api.mistral.ai/v1/models"; headers = bearer
        case .openRouter: address = "https://openrouter.ai/api/v1/models"; headers = bearer
        case .google:
            address = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000"
            headers = ["x-goog-api-key": key]
        case .anthropic:
            address = "https://api.anthropic.com/v1/models?limit=1000"
            headers = ["x-api-key": key, "anthropic-version": "2023-06-01"]
        case .deepgram:
            address = "https://api.deepgram.com/v1/models"
            headers = key.isEmpty ? [:] : ["Authorization": "Token " + key]
        case .custom:
            // Never send a key to an address that could not be saved.
            guard DictationPreset.validAddress(baseURL) else { throw HostActionError.invalidDictation(.address) }
            address = (baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL) + "/models"
            headers = bearer
        case .local, .elevenLabs: throw VoiceError.unsupportedProvider
        }
        guard !key.isEmpty || [.openRouter, .custom, .deepgram].contains(provider) else { throw VoiceError.missingKey(provider.rawValue) }
        guard let url = URL(string: address) else { throw VoiceError.unsupportedProvider }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private struct Response: Decodable {
        struct Item: Decodable {
            struct Architecture: Decodable { var output_modalities: [String]?; var input_modalities: [String]? }
            struct Capabilities: Decodable { var completion_chat: Bool?; var audio_transcription: Bool?; var vision: Bool? }
            var id: String?
            var name: String?
            var canonical_name: String?
            var batch: Bool?
            var active: Bool?
            var supportedGenerationMethods: [String]?
            var architecture: Architecture?
            var capabilities: Capabilities?

            private enum CodingKeys: String, CodingKey {
                case id, name, canonical_name, batch, active, supportedGenerationMethods, architecture, capabilities
            }
            /// Providers use the same field names with different types; a mismatch counts as missing.
            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try? values.decode(String.self, forKey: .id)
                name = try? values.decode(String.self, forKey: .name)
                canonical_name = try? values.decode(String.self, forKey: .canonical_name)
                batch = try? values.decode(Bool.self, forKey: .batch)
                active = try? values.decode(Bool.self, forKey: .active)
                supportedGenerationMethods = try? values.decode([String].self, forKey: .supportedGenerationMethods)
                architecture = try? values.decode(Architecture.self, forKey: .architecture)
                capabilities = try? values.decode(Capabilities.self, forKey: .capabilities)
            }
        }
        var data: [Item]?
        var models: [Item]?
        var stt: [Item]?
    }
    /// Providers whose items only need an identifier.
    private struct Plain: Decodable {
        struct Item: Decodable { var id: String }
        var data: [Item]
    }

    static func parse(_ data: Data, provider: VoiceProvider, purpose: Purpose) throws -> [String] {
        guard purpose == .vision else { return try parseList(data, provider: provider, purpose: purpose) }
        guard provider.supportsImages else { return [] }
        let text = try parseList(data, provider: provider, purpose: .text)
        let response = try? JSONDecoder().decode(Response.self, from: data)
        switch provider {
        // These lists say which models read images.
        case .mistral:
            let readers = Set((response?.data ?? []).filter { $0.capabilities?.vision == true }.compactMap(\.id))
            return text.filter(readers.contains)
        case .openRouter:
            let readers = Set((response?.data ?? []).filter { $0.architecture?.input_modalities?.contains("image") == true }.compactMap(\.id))
            return text.filter(readers.contains)
        default: return text.filter { readsImages($0, provider: provider) }
        }
    }

    /// Families known to read images, for providers whose model lists do not say.
    public static func readsImages(_ id: String, provider: VoiceProvider) -> Bool {
        let id = id.lowercased()
        switch provider {
        case .openAI:
            if ["gpt-3.5", "o1-mini", "o3-mini"].contains(where: id.hasPrefix) { return false }
            return ["gpt-4o", "gpt-4.1", "gpt-4.5", "gpt-5", "chatgpt-4o", "o1", "o3", "o4"].contains(where: id.hasPrefix)
        case .anthropic:
            return id.hasPrefix("claude-") && !["claude-2", "claude-instant", "claude-3-5-haiku"].contains(where: id.hasPrefix)
        case .google: return id.hasPrefix("gemini-")
        case .groq: return id.contains("llama-4")
        case .mistral: return ["pixtral", "mistral-medium", "mistral-small"].contains(where: id.contains)
        case .openRouter: return false
        case .local, .deepgram, .elevenLabs, .custom: return false
        }
    }

    private static func parseList(_ data: Data, provider: VoiceProvider, purpose: Purpose) throws -> [String] {
        let decoder = JSONDecoder()
        var ids: [String]
        switch provider {
        case .anthropic, .custom, .openAI:
            ids = try decoder.decode(Plain.self, from: data).data.map(\.id)
            if provider == .openAI { ids = ids.filter { openAI($0, purpose) } }
        case .groq:
            ids = (try decoder.decode(Response.self, from: data).data ?? []).filter { $0.active != false }.compactMap(\.id).filter { id in
                let speech = id.contains("whisper")
                let other = ["tts", "guard", "orpheus", "safeguard"].contains { id.contains($0) }
                return purpose == .speech ? speech : !speech && !other
            }
        case .google:
            ids = (try decoder.decode(Response.self, from: data).models ?? []).compactMap { item in
                guard let name = item.name else { return nil }
                let id = name.hasPrefix("models/") ? String(name.dropFirst(7)) : name
                let speech = id.contains("transcribe")
                if speech { return purpose == .speech ? id : nil }
                guard item.supportedGenerationMethods?.contains("generateContent") == true else { return nil }
                // Other model families on this API do not take audio.
                if purpose == .speech, !id.hasPrefix("gemini-") { return nil }
                return ["tts", "image", "embedding", "live", "audio", "robotics", "computer-use"].contains { id.contains($0) } ? nil : id
            }
            // The streaming model shares the recording model's access even when the list omits it.
            if ids.contains("gemini-3.5-transcribe") { ids.append("gemini-3.5-transcribe-live") }
        case .mistral:
            ids = (try decoder.decode(Response.self, from: data).data ?? []).filter {
                purpose == .speech ? $0.capabilities?.audio_transcription == true : $0.capabilities?.completion_chat == true
            }.compactMap(\.id)
        case .deepgram:
            ids = purpose == .text ? [] : (try decoder.decode(Response.self, from: data).stt ?? []).filter { $0.batch == true }.compactMap(\.canonical_name)
        case .openRouter:
            ids = purpose == .speech ? [] : (try decoder.decode(Response.self, from: data).data ?? []).filter {
                $0.architecture?.output_modalities?.contains("text") != false
            }.compactMap(\.id)
        case .local, .elevenLabs: ids = []
        }
        return Set(ids).sorted {
            let first = isDedicated($0), second = isDedicated($1)
            if purpose == .speech, first != second { return first }
            return $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    /// Built for recognition only, as opposed to a general model that also takes audio.
    public static func isDedicated(_ id: String) -> Bool { id.contains("transcribe") }
    /// Transcribes while the user speaks.
    public static func isLive(_ id: String) -> Bool { LocalModels.isSpeech(id) || (id.contains("transcribe") && id.contains("-live")) || id == "scribe_v3_live" }
    /// The model that can take the finished recording when streaming fails.
    static func recordingModel(_ id: String) -> String {
        LocalModels.find(id) != nil ? id : id == "scribe_v3_live" ? "scribe_v3" : isLive(id) ? id.replacingOccurrences(of: "-live", with: "") : id
    }

    private static func openAI(_ id: String, _ purpose: Purpose) -> Bool {
        let speech = id.contains("transcribe") || id.hasPrefix("whisper")
        // Realtime and diarizing models use other request formats.
        if purpose == .speech { return speech && !id.contains("realtime") && !id.contains("diarize") }
        guard !speech, ["gpt-", "chatgpt-", "o1", "o3", "o4", "ft:gpt-"].contains(where: { id.hasPrefix($0) }) else { return false }
        return !["realtime", "audio", "image", "tts", "instruct", "search", "live"].contains { id.contains($0) }
    }
}
