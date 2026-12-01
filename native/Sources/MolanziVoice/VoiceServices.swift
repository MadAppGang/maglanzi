import Foundation
import MolanziCore

/// Keys, model lists and recording as the interface uses them; demo mode replaces all three.
public struct VoiceServices {
    public var hasKey: (VoiceProvider, String) -> Bool
    public var saveKey: (String, VoiceProvider, String) -> Bool
    public var models: (VoiceProvider, VoiceModelCatalog.Purpose, String) async throws -> [String]
    public var start: (DictationPreset) -> VoiceJob
    /// Transcribes a kept recording.
    public var transcribeAgain: (Data, UUID, DictationPreset, DictationObserver) -> Void

    public init(hasKey: @escaping (VoiceProvider, String) -> Bool, saveKey: @escaping (String, VoiceProvider, String) -> Bool,
                models: @escaping (VoiceProvider, VoiceModelCatalog.Purpose, String) async throws -> [String],
                start: @escaping (DictationPreset) -> VoiceJob,
                transcribeAgain: @escaping (Data, UUID, DictationPreset, DictationObserver) -> Void) {
        self.hasKey = hasKey
        self.saveKey = saveKey
        self.models = models
        self.start = start
        self.transcribeAgain = transcribeAgain
    }

    public static let native = VoiceServices(
        hasKey: { VoiceKeychain.hasKey(for: $0, baseURL: $1) },
        saveKey: { VoiceKeychain.save($0, for: $1, baseURL: $2) },
        models: { provider, purpose, baseURL in
            try await VoiceModelCatalog.models(for: provider, purpose: purpose, baseURL: baseURL,
                                               key: VoiceKeychain.key(for: provider, baseURL: baseURL) ?? "")
        },
        start: { VoiceDictation.start($0) },
        transcribeAgain: { VoiceDictation.transcribeAgain($0, id: $1, preset: $2, observer: $3) })

    /// Never opens the Keychain, the microphone or the network.
    public static func demo() -> VoiceServices {
        final class Keys: @unchecked Sendable { var saved: Set<String> = [] }
        let keys = Keys()
        return VoiceServices(
            hasKey: { provider, _ in keys.saved.contains(provider.rawValue) },
            saveKey: { value, provider, _ in
                if value.isEmpty { keys.saved.remove(provider.rawValue) } else { keys.saved.insert(provider.rawValue) }
                return true
            },
            models: { provider, purpose, _ in
                purpose == .speech ? [VoiceModelCatalog.suggestedSpeechModel(provider)] : ["demo-model"]
            },
            start: { preset in
                let job = VoiceDictationJob(preset: preset, backend: DemoBackend(), recorder: DemoRecorder(), playsSounds: false)
                DispatchQueue.main.async { job.begin(authorized: true) }
                return job
            },
            transcribeAgain: { VoiceDictation.run($0, id: $1, preset: $2, backend: DemoBackend(), observer: $3) })
    }

    private struct DemoBackend: VoiceBackend {
        func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { "this is um a demo transcript" }
        func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
            for text in ["This is", "This is a demo transcript."] {
                onPartial(text)
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            return RewriteResult(text: "This is a demo transcript.")
        }
    }
    private final class DemoRecorder: VoiceRecording {
        func start() throws {}
        func stop() -> Data? { Data(count: 64_000) }
    }
}

/// Records and processes a preset without pasting, copying or saving the result.
@MainActor
public final class DictationTester: ObservableObject {
    public enum Phase: Equatable { case idle, recording(Date), processing, finished(DictationResult), failed(String) }
    @Published public private(set) var phase = Phase.idle
    /// Text as it arrives.
    @Published public private(set) var progress: DictationProgress?
    private var job: VoiceJob?
    private var poll: Task<Void, Never>?

    public init() {}

    public var running: Bool {
        switch phase {
        case .recording, .processing: return true
        case .idle, .finished, .failed: return false
        }
    }

    public func start(_ preset: DictationPreset, services: VoiceServices) {
        cancel()
        let job = services.start(preset)
        self.job = job
        let started = Date()
        phase = .recording(started)
        progress = job.progress
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.progress != job.progress { self.progress = job.progress }
                switch job.state {
                case .recording: if Date().timeIntervalSince(started) >= 300 { job.finish() }
                case .processing: self.phase = .processing
                case .finished:
                    if let result = job.result, !result.raw.isEmpty { self.phase = .finished(result) }
                    else { self.phase = .failed(HostActionError.dictationEmpty.localizedDescription) }
                    return
                case .failed(let reason): self.phase = .failed(reason); return
                }
            }
        }
    }

    public func stop() { job?.finish() }

    public func cancel() {
        poll?.cancel()
        if running { job?.cancel() }
        job = nil
        progress = nil
        phase = .idle
    }
}
