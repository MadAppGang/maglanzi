import AISDKProvider
import XCTest
@testable import MolanziCore
@testable import MolanziVoice

private final class FakeRecorder: VoiceRecording {
    var started = 0
    var stopped = 0
    var data = Data(repeating: 1, count: 100)
    var onStart: (() -> Void)?
    func start() throws { started += 1; onStart?() }
    func stop() -> Data? { stopped += 1; return data }
}

private typealias ProviderOptionsProbe = [String: [String: JSONValue]]

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DictationResult] = []
    var all: [DictationResult] { lock.lock(); defer { lock.unlock() }; return values }
    func add(_ value: DictationResult) { lock.lock(); values.append(value); lock.unlock() }
}

private struct FakeBackend: VoiceBackend {
    var raw: Result<String, Error> = .success("raw")
    var edited: Result<String, Error> = .success("edited")
    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { try raw.get() }
    func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        let text = try edited.get()
        onPartial(String(text.prefix(2)))
        return RewriteResult(text: text, usage: "3 input tokens")
    }
}

final class VoiceTests: XCTestCase {
    private let cleanup = DictationPreset(textProvider: .openAI, textModel: "m")

    private func job(_ preset: DictationPreset, backend: FakeBackend = FakeBackend(),
                     recorder: FakeRecorder = FakeRecorder()) -> VoiceDictationJob {
        VoiceDictationJob(preset: preset, backend: backend, recorder: recorder, minimumBytes: 10)
    }
    private func settle(_ job: VoiceDictationJob) async {
        for _ in 0..<200 {
            switch job.state {
            case .finished, .failed: return
            case .recording, .processing: try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    func testTranscriptIsCleanedUpOnlyWhenConfigured() async {
        for (preset, expected) in [(DictationPreset(), "raw"), (cleanup, "edited")] {
            let job = job(preset)
            job.begin(authorized: true)
            XCTAssertEqual(job.state, .recording)
            job.finish()
            await settle(job)
            XCTAssertEqual(job.state, .finished(expected))
            XCTAssertNil(job.warning)
        }
    }

    func testFailedCleanupKeepsRawTranscriptAndWarns() async {
        let job = job(cleanup, backend: FakeBackend(edited: .failure(VoiceError.missingKey("openAI"))))
        job.begin(authorized: true)
        job.finish()
        await settle(job)
        XCTAssertEqual(job.state, .finished("raw"))
        XCTAssertTrue(job.warning?.contains("openAI") == true)
    }

    func testDeniedMicrophoneNeverRecords() {
        let recorder = FakeRecorder()
        let job = job(cleanup, recorder: recorder)
        job.begin(authorized: false)
        XCTAssertEqual(recorder.started, 0)
        XCTAssertEqual(job.state, .failed(VoiceError.microphoneDenied.localizedDescription))
    }

    func testReleaseBeforeAuthorizationNeverRecords() {
        let recorder = FakeRecorder()
        let job = job(cleanup, recorder: recorder)
        job.finish()
        job.begin(authorized: true)
        XCTAssertEqual(recorder.started, 0)
        XCTAssertEqual(job.state, .failed("Dictation was stopped before recording started."))
    }

    func testReleaseWhileRecorderStartsStillStops() async {
        let recorder = FakeRecorder()
        let job = job(DictationPreset(), recorder: recorder)
        recorder.onStart = { job.finish() }
        job.begin(authorized: true)
        await settle(job)
        XCTAssertEqual(recorder.stopped, 1)
        XCTAssertEqual(job.state, .finished("raw"))
    }

    func testVeryShortRecordingIsNotUploaded() async {
        let recorder = FakeRecorder()
        recorder.data = Data([1])
        let job = job(cleanup, backend: FakeBackend(raw: .failure(VoiceError.recordingFailed)), recorder: recorder)
        job.begin(authorized: true)
        job.finish()
        await settle(job)
        guard case .failed(let reason) = job.state else { return XCTFail("not reported") }
        XCTAssertTrue(reason.hasPrefix("The recording was too short"))
    }

    func testCustomKeysAreScopedToHostAndOtherProvidersIgnoreAddress() {
        XCTAssertNotEqual(VoiceKeychain.account(for: .custom, baseURL: "https://a.example/v1"),
                          VoiceKeychain.account(for: .custom, baseURL: "https://b.example/v1"))
        XCTAssertNil(VoiceKeychain.account(for: .custom, baseURL: ""))
        XCTAssertEqual(VoiceKeychain.account(for: .openAI, baseURL: "https://evil.example"), "openAI")
    }

    func testModelListsAreFilteredByPurpose() throws {
        func models(_ json: String, _ provider: VoiceProvider, _ purpose: VoiceModelCatalog.Purpose) throws -> [String] {
            try VoiceModelCatalog.parse(Data(json.utf8), provider: provider, purpose: purpose)
        }
        let openAI = #"{"data":[{"id":"gpt-4o-transcribe"},{"id":"gpt-4o-transcribe-diarize"},{"id":"whisper-1"},{"id":"gpt-5"},{"id":"gpt-realtime"},{"id":"dall-e-3"}]}"#
        XCTAssertEqual(try models(openAI, .openAI, .speech), ["gpt-4o-transcribe", "whisper-1"])
        XCTAssertEqual(try models(openAI, .openAI, .text), ["gpt-5"])
        let google = #"{"models":[{"name":"models/gemini-3.5-transcribe","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-3.5-transcribe-live"},{"name":"models/gemini-x","supportedGenerationMethods":["generateContent"]},{"name":"models/embedding","supportedGenerationMethods":["embedContent"]}]}"#
        XCTAssertEqual(try models(google, .google, .speech), ["gemini-3.5-transcribe", "gemini-3.5-transcribe-live", "gemini-x"])
        XCTAssertEqual(try models(google, .google, .text), ["gemini-x"])
        let mistral = #"{"data":[{"id":"a","capabilities":{"completion_chat":true}},{"id":"b","capabilities":{"audio_transcription":true}},{"id":"c","capabilities":{"audio_transcription_realtime":true}}]}"#
        XCTAssertEqual(try models(mistral, .mistral, .speech), ["b"])
        XCTAssertEqual(try models(mistral, .mistral, .text), ["a"])
        let deepgram = #"{"stt":[{"canonical_name":"nova-3","architecture":"nova-3","batch":true},{"canonical_name":"nova-3","batch":true},{"canonical_name":"flux","batch":false}]}"#
        XCTAssertEqual(try models(deepgram, .deepgram, .speech), ["nova-3"])
        let groq = #"{"data":[{"id":"whisper-large-v3","active":true},{"id":"llama","active":true},{"id":"old","active":false}]}"#
        XCTAssertEqual(try models(groq, .groq, .speech), ["whisper-large-v3"])
        XCTAssertEqual(try models(groq, .groq, .text), ["llama"])
        let anthropic = #"{"data":[{"id":"claude-x","capabilities":{"batch":{"supported":true}}}]}"#
        XCTAssertEqual(try models(anthropic, .anthropic, .text), ["claude-x"])
    }

    func testSpeechOptionsCarryDictionaryAndFormatting() {
        func options(_ provider: VoiceProvider, smart: Bool = true, model: String = "m") -> ProviderOptionsProbe {
            UnifiedVoiceBackend.speechOptions(DictationPreset(speechProvider: provider, speechModel: model,
                                                              dictionary: ["Vibe Key", "Olanzi"], smartFormatting: smart))
        }
        XCTAssertEqual(options(.google), ["google": ["mode": "SMART", "customVocabulary": ["Vibe Key", "Olanzi"]]])
        XCTAssertEqual(options(.google, smart: false)["google"]?["mode"], "VERBATIM")
        XCTAssertEqual(options(.mistral), ["mistral": ["contextBias": ["Vibe", "Key", "Olanzi"]]])
        XCTAssertEqual(options(.openAI), ["openai": ["prompt": "Vocabulary: Vibe Key, Olanzi."]])
        XCTAssertEqual(options(.groq), ["groq": ["prompt": "Vocabulary: Vibe Key, Olanzi."]])
        XCTAssertEqual(options(.deepgram)["deepgram"]?["smartFormat"], true)
        XCTAssertEqual(UnifiedVoiceBackend.speechOptions(DictationPreset()), [:])
        let long = DictationPreset(dictionary: (0..<100).map { "term-number-\($0)" })
        if case .string(let prompt)? = UnifiedVoiceBackend.speechOptions(long)["openai"]?["prompt"] {
            XCTAssertLessThan(prompt.count, 700)
        } else { XCTFail("no prompt") }
    }

    func testChosenLanguagesReachEachProviderTheWayItTakesThem() {
        func options(_ provider: VoiceProvider, _ languages: [String], model: String = "m") -> ProviderOptionsProbe {
            UnifiedVoiceBackend.speechOptions(DictationPreset(speechProvider: provider, speechModel: model, languages: languages))
        }
        XCTAssertEqual(options(.openAI, ["uk"]), ["openai": ["language": "uk"]])
        XCTAssertEqual(options(.groq, ["en", "uk"]), ["groq": ["prompt": "The speaker speaks English or Ukrainian."]])
        XCTAssertEqual(options(.google, ["en", "uk"])["google"]?["languageCodes"], ["en", "uk"])
        XCTAssertEqual(options(.mistral, ["pl"]), ["mistral": ["language": "pl"]])
        XCTAssertEqual(options(.deepgram, ["uk"], model: "nova-3")["deepgram"]?["language"], "uk")
        XCTAssertEqual(options(.deepgram, ["en", "uk"], model: "nova-3")["deepgram"]?["language"], "multi")
        XCTAssertNil(options(.deepgram, ["en", "uk"], model: "base")["deepgram"]?["language"])
        let preset = DictationPreset(speechProvider: .google, speechModel: "gemini-3-flash", textProvider: .openAI, languages: ["en", "pl", "uk"])
        XCTAssertTrue(UnifiedVoiceBackend.promptInstructions(preset).contains("English, Polish or Ukrainian"))
        XCTAssertTrue(UnifiedVoiceBackend.cleanupInstructions(preset).contains("speaks only English, Polish or Ukrainian"))
        XCTAssertTrue(UnifiedVoiceBackend.speechSummary(preset).contains("languages: en, pl, uk"))
        XCTAssertEqual(LocalEngine.language(["uk"], supported: ["en", "uk"]), "uk")
        XCTAssertNil(LocalEngine.language(["uk"], supported: ["en"]))
        XCTAssertNil(LocalEngine.language(["en", "uk"], supported: ["en", "uk"]))
    }

    func testTranslationIsTheLastCleanupInstruction() throws {
        var preset = DictationPreset(textProvider: .openAI, textModel: "m", translateTo: "en")
        let instructions = UnifiedVoiceBackend.cleanupInstructions(preset)
        XCTAssertTrue(instructions.hasSuffix("Return only the English text."))
        XCTAssertFalse(instructions.contains("Keep the language"))
        XCTAssertEqual(try JSONDecoder().decode(DictationPreset.self, from: JSONEncoder().encode(preset)), preset)
        preset.translateTo = nil
        XCTAssertFalse(UnifiedVoiceBackend.cleanupInstructions(preset).contains("translate"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(preset), as: UTF8.self).contains("translateTo"))
    }

    func testDeepgramReceivesEveryTermOnce() {
        let preset = DictationPreset(speechProvider: .deepgram, speechModel: "nova-3-general", dictionary: ["Vibe Key", "C++"])
        let url = UnifiedVoiceBackend.deepgramURL(URL(string: "https://api.deepgram.com/v1/listen?model=nova-3-general")!, preset)
        XCTAssertEqual(url.query, "model=nova-3-general&keyterm=Vibe%20Key&keyterm=C%2B%2B")
        var old = preset
        old.speechModel = "nova-2"
        XCTAssertTrue(UnifiedVoiceBackend.deepgramURL(URL(string: "https://a/")!, old).query!.contains("keywords=Vibe%20Key"))
    }

    func testGeneralGeminiModelsUseAPromptWithTheDictionary() {
        var preset = DictationPreset(speechProvider: .google, speechModel: "gemini-3-flash", dictionary: ["Olanzi"])
        XCTAssertTrue(UnifiedVoiceBackend.usesPrompt(preset))
        XCTAssertTrue(UnifiedVoiceBackend.promptInstructions(preset).contains("Olanzi"))
        let smart = UnifiedVoiceBackend.promptInstructions(preset)
        preset.smartFormatting = false
        XCTAssertNotEqual(UnifiedVoiceBackend.promptInstructions(preset), smart)
        preset.speechModel = "gemini-3.5-transcribe"
        XCTAssertFalse(UnifiedVoiceBackend.usesPrompt(preset))
        XCTAssertTrue(UnifiedVoiceBackend.cleanupInstructions(preset).contains("Olanzi"))
    }

    func testEveryEffortMapsToTheSDK() {
        for effort in DictationPreset.Effort.allCases {
            XCTAssertNotNil(LanguageModelV4ReasoningEffort(rawValue: effort.rawValue), effort.rawValue)
        }
    }

    func testProviderErrorsAreReadable() {
        func message(_ json: String) -> String? { ProviderMessage.parse(Data(json.utf8)) }
        XCTAssertEqual(message(#"{"error":{"code":400,"message":"API key not valid."}}"#), "API key not valid.")
        XCTAssertEqual(message(#"[{"error":{"message":"list"}}]"#), "list")
        XCTAssertEqual(message(#"{"error":"plain"}"#), "plain")
        XCTAssertEqual(message(#"{"detail":{"status":"x","message":"eleven"}}"#), "eleven")
        XCTAssertEqual(message(#"{"err_code":"X","err_msg":"deepgram"}"#), "deepgram")
        XCTAssertNil(message("<html>"))
        XCTAssertEqual(VoiceError.modelList(400, "API key not valid.").localizedDescription,
                       "The provider refused the model list (HTTP 400): API key not valid.")
        let call = APICallError(message: "Bad Request", url: "https://a", requestBodyValues: nil, statusCode: 400,
                                responseBody: #"{"error":{"message":"why"}}"#)
        XCTAssertEqual(ProviderMessage.describe(call), "HTTP 400: why")
    }

    func testResultCarriesRawAndCleanedTextOnlyOnce() async {
        let received = Received()
        let job = VoiceDictationJob(preset: cleanup, backend: FakeBackend(), recorder: FakeRecorder(), minimumBytes: 10,
                                    playsSounds: false, observer: DictationObserver(onResult: { received.add($0) }))
        job.begin(authorized: true)
        job.finish()
        await settle(job)
        XCTAssertEqual(received.all.map(\.raw), ["raw"])
        XCTAssertEqual(received.all.map(\.text), ["edited"])
        XCTAssertEqual(job.result, received.all.first)
        XCTAssertNotNil(job.result?.cleanupSeconds)

        let cancelled = VoiceDictationJob(preset: cleanup, backend: FakeBackend(), recorder: FakeRecorder(), minimumBytes: 10,
                                          playsSounds: false, observer: DictationObserver(onResult: { received.add($0) }))
        cancelled.begin(authorized: true)
        cancelled.cancel()
        cancelled.finish()
        await settle(cancelled)
        XCTAssertEqual(received.all.count, 1)
        XCTAssertNil(cancelled.result)
    }

    @MainActor
    func testTesterShowsRawAndCleanedText() async throws {
        let tester = DictationTester()
        tester.start(cleanup, services: .demo())
        guard case .recording = tester.phase else { return XCTFail("\(tester.phase)") }
        try await Task.sleep(nanoseconds: 300_000_000)
        tester.stop()
        for _ in 0..<50 where tester.running { try await Task.sleep(nanoseconds: 50_000_000) }
        guard case .finished(let result) = tester.phase else { return XCTFail("\(tester.phase)") }
        XCTAssertNotEqual(result.raw, result.text)
        XCTAssertEqual(result.audioSeconds, 2)
    }

    @MainActor
    func testHistoryIsPrivateSearchableAndSurvivesRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let suite = "history-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = DictationHistory(url: url, defaults: defaults)
        XCTAssertTrue(history.enabled)
        history.add(DictationResult(raw: "um first", text: "First", preset: cleanup))
        history.add(DictationResult(raw: "second", text: "second", preset: DictationPreset()))
        XCTAssertEqual(history.records.map(\.text), ["second", "First"])
        XCTAssertEqual(history.records.map(\.textModel), [nil, "m"])
        XCTAssertEqual(history.matching("UM F").map(\.text), ["First"])
        let stepped = DictationResult(raw: "third", text: "Third", preset: cleanup, steps: [DictationStep(at: 0, kind: .recording)])
        history.add(stepped)
        history.add(stepped)
        history.add(DictationStep(at: 1, kind: .delivered, text: "Pasted"), to: stepped.id)
        XCTAssertEqual(history.records.filter { $0.id == stepped.id }.count, 1)
        XCTAssertEqual(DictationHistory(url: url, defaults: defaults).steps(stepped.id).map(\.kind), [.recording, .delivered])
        let file = folder.appendingPathComponent("dictation-steps/\(stepped.id.uuidString).json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        history.remove(stepped.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        let again = DictationHistory(url: url, defaults: defaults)
        again.load()
        XCTAssertEqual(again.records, history.records)
        again.enabled = false
        again.add(DictationResult(raw: "x", text: "x", preset: cleanup))
        XCTAssertEqual(again.records.count, 2)
        XCTAssertFalse(DictationHistory(url: url, defaults: defaults).enabled)
        again.remove(again.records[0].id)
        XCTAssertEqual(again.records.map(\.text), ["First"])

        // A relaunched history that adds before it is shown must not erase older records.
        let third = DictationHistory(url: url, defaults: defaults)
        third.enabled = true
        third.add(DictationResult(raw: "y", text: "y", preset: cleanup))
        XCTAssertEqual(third.records.map(\.text), ["y", "First"])
        third.clear()
        let empty = DictationHistory(url: url, defaults: defaults)
        empty.load()
        XCTAssertEqual(empty.records, [])
    }

    @MainActor
    func testUnreadableHistoryIsKeptAside() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("history.json")
        try Data("broken".utf8).write(to: url)
        let history = DictationHistory(url: url)
        history.load()
        XCTAssertNotNil(history.error)
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(kept[0].contains("unreadable"))
    }

    func testModelRequestsNeedKeysAndSafeAddresses() throws {
        XCTAssertThrowsError(try VoiceModelCatalog.request(for: .openAI, key: ""))
        XCTAssertThrowsError(try VoiceModelCatalog.request(for: .custom, key: "k", baseURL: "http://example.com/v1"))
        let custom = try VoiceModelCatalog.request(for: .custom, key: "k", baseURL: "https://example.com/v1/")
        XCTAssertEqual(custom.url?.absoluteString, "https://example.com/v1/models")
        XCTAssertEqual(custom.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        // The key must never appear in the URL.
        XCTAssertFalse(try VoiceModelCatalog.request(for: .google, key: "secret").url!.absoluteString.contains("secret"))
        for provider in VoiceProvider.allCases where provider.supportsSpeech && provider.usesKey {
            XCTAssertFalse(VoiceModelCatalog.suggestedSpeechModel(provider).isEmpty)
        }
    }

    /// When MOLANZI_LIVE_MODELS is set, reads the public model lists that need no key.
    func testPublicModelListsLive() async throws {
        guard ProcessInfo.processInfo.environment["MOLANZI_LIVE_MODELS"] != nil else { throw XCTSkip("offline") }
        for (provider, purpose) in [(VoiceProvider.deepgram, VoiceModelCatalog.Purpose.speech), (.openRouter, .text)] {
            let request = try VoiceModelCatalog.request(for: provider, key: "")
            let (data, _) = try await URLSession.shared.data(for: request)
            let models = try VoiceModelCatalog.parse(data, provider: provider, purpose: purpose)
            print("LIVE", provider.rawValue, models.count, models.contains(VoiceModelCatalog.suggestedSpeechModel(provider)), models.prefix(60))
            XCTAssertGreaterThan(models.count, 5)
        }
    }

    /// When MOLANZI_VOICE_ENDPOINT points at a local mock server, runs the real SDK requests end to end.
    func testRequestsAgainstLocalServer() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["MOLANZI_VOICE_ENDPOINT"] else { throw XCTSkip("no local server") }
        var backend = UnifiedVoiceBackend(key: { _, _ in "k" })
        backend.endpoint = endpoint
        let speech = try await backend.transcribe(Data("RIFF0000WAVE".utf8), preset: DictationPreset())
        XCTAssertFalse(speech.isEmpty)
        for provider in [VoiceProvider.openAI, .custom, .anthropic] {
            let preset = DictationPreset(textProvider: provider, textModel: "m", instructions: "X", baseURL: endpoint,
                                         effort: provider == .anthropic ? nil : .low)
            do {
                let result = try await backend.rewrite("hello", preset: preset) { _ in }
                XCTAssertFalse(result.text.isEmpty, provider.rawValue)
            } catch { XCTFail("\(provider.rawValue): \(error)") }
        }
    }

    func testEveryAdvertisedProviderBuildsAModelAndMissingKeysFail() throws {
        let backend = UnifiedVoiceBackend(key: { _, _ in "k" })
        let empty = UnifiedVoiceBackend(key: { _, _ in nil })
        for provider in VoiceProvider.allCases {
            let preset = DictationPreset(speechProvider: provider, speechModel: "m", textProvider: provider,
                                         textModel: "m", baseURL: "http://localhost:1/v1")
            if provider.supportsSpeech && provider.usesKey {
                XCTAssertNoThrow(try backend.speechModel(preset), provider.rawValue)
                XCTAssertThrowsError(try empty.speechModel(preset), provider.rawValue)
            } else { XCTAssertThrowsError(try backend.speechModel(preset), provider.rawValue) }
            if provider.supportsText && provider.usesKey { XCTAssertNoThrow(try backend.textModel(preset), provider.rawValue) }
            else { XCTAssertThrowsError(try backend.textModel(preset), provider.rawValue) }
        }
    }
}
