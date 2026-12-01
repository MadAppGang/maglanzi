import CryptoKit
import Foundation
import LocalText

/// A model that runs on this Mac. The commit and the checksum pin the exact file.
public struct LocalModel: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var repository: String
    public var commit: String
    public var file: String
    public var bytes: Int64
    public var sha256: String
    public var license: String
    public var languages: String
    public var note: String
    public var streaming = false
    public var owner = "handy-computer"
    /// How a text model expects its messages; nil for a speech model.
    public var format: ChatFormat?
    /// The best choice of its kind for most people.
    public var recommended = false
    /// The app that downloaded it, for a model used where another app keeps it. Its file is then a full path.
    public var source: String?

    public enum Kind: Sendable { case speech, text }
    public var kind: Kind { format == nil ? .speech : .text }
    /// The weights, the working memory, and the rest of the system have to fit together.
    public var fitsMemory: Bool { Double(bytes) < Double(ProcessInfo.processInfo.physicalMemory) * 0.6 }

    public var url: URL { URL(string: "https://huggingface.co/\(owner)/\(repository)/resolve/\(commit)/\(file)")! }
    public var page: URL { URL(string: "https://huggingface.co/\(owner)/\(repository)")! }
    public var isExternal: Bool { source != nil }
    public var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

public enum LocalModels {
    /// Built into macOS; nothing to download here.
    public static let apple = "apple-speech"
    public static let speech: [LocalModel] = [
        LocalModel(id: "parakeet-unified-en-0.6b", name: "Parakeet Unified 0.6B", repository: "parakeet-unified-en-0.6b-gguf", commit: "843b1b175ace04f5a89d379c79e2518c0d065b25",
                   file: "parakeet-unified-en-0.6b-Q8_0.gguf", bytes: 731_357_568,
                   sha256: "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795",
                   license: "NVIDIA Open Model License", languages: "English", note: "Live, most accurate while you speak", streaming: true),
        LocalModel(id: "nemotron-3.5-asr-streaming-0.6b", name: "Nemotron 3.5 Streaming 0.6B", repository: "nemotron-3.5-asr-streaming-0.6b-gguf", commit: "53ce288f69326b415aeef030cfcb02a08a8096dd",
                   file: "nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf", bytes: 751_094_240,
                   sha256: "b94545b313b3223fda7b2857a52681da813935c2127643d1e9ff0c23d988089c",
                   license: "NVIDIA, OpenMDW-1.1", languages: "28 languages", note: "Live, while you speak", streaming: true),
        LocalModel(id: "parakeet-tdt-0.6b-v3", name: "Parakeet TDT 0.6B v3", repository: "parakeet-tdt-0.6b-v3-gguf", commit: "d8d8c32cb2017c57e5307767343e97870f8a7f53",
                   file: "parakeet-tdt-0.6b-v3-Q8_0.gguf", bytes: 739_508_576,
                   sha256: "5859f77944efcd8eafa23a6350731960b2b55b2203df51f319665c807d802cc7",
                   license: "NVIDIA, CC-BY-4.0", languages: "25 European languages", note: "Fast"),
        LocalModel(id: "parakeet-tdt-0.6b-v2", name: "Parakeet TDT 0.6B v2", repository: "parakeet-tdt-0.6b-v2-gguf", commit: "58239cf6d0ecb0af921e7936c1e5e0a8dba91dbb",
                   file: "parakeet-tdt-0.6b-v2-Q8_0.gguf", bytes: 729_574_912,
                   sha256: "f0d0e99cebb6d3b83f1f7069b82b5d3c2e39a54545b0da039cb4bafd9c4e5caa",
                   license: "NVIDIA, CC-BY-4.0", languages: "English", note: "Fast"),
        LocalModel(id: "qwen3-asr-0.6b-q8", name: "Qwen3-ASR 0.6B (8-bit)", repository: "Qwen3-ASR-0.6B-gguf", commit: "7e7c69a577fa2725dfedbe34b5e999336e30a19b",
                   file: "Qwen3-ASR-0.6B-Q8_0.gguf", bytes: 850_423_456,
                   sha256: "f081b2d5e23bd669d92cc331d722a8a0681943b8e6f34b48996fd5c319b5acd8",
                   license: "Apache-2.0", languages: "30 languages", note: "Small"),
        LocalModel(id: "whisper-large-v3-turbo-local", name: "Whisper Large v3 Turbo", repository: "whisper-large-v3-turbo-gguf", commit: "18ada752005f5fddef499256f9a458d0b37a203a",
                   file: "whisper-large-v3-turbo-Q8_0.gguf", bytes: 886_381_728,
                   sha256: "257aa7ec9121c22c167d5e2c49e3e76b4ba0e6e27ebc13074eba0a80f8190220",
                   license: "OpenAI, MIT", languages: "About 100 languages", note: "Most languages"),
        LocalModel(id: "canary-1b-v2", name: "Canary 1B v2", repository: "canary-1b-v2-gguf", commit: "692af661b140183b60e44f55ad03c59e1e77d078",
                   file: "canary-1b-v2-Q8_0.gguf", bytes: 1_144_290_016,
                   sha256: "224f83d1bc487b3303b495a7d6874912fdece93de19d1a04b550829c30a5d289",
                   license: "NVIDIA, CC-BY-4.0", languages: "25 European languages", note: "Accurate"),
        LocalModel(id: "qwen3-asr-1.7b-q8", name: "Qwen3-ASR 1.7B (8-bit)", repository: "Qwen3-ASR-1.7B-gguf", commit: "0e0a596e3959c3f3f2ab7d443a5b6f0f4a4bba6f",
                   file: "Qwen3-ASR-1.7B-Q8_0.gguf", bytes: 2_185_030_624,
                   sha256: "9a0d81792dfea2d5f278b8a63deb3ea6e02139ce42c2301f32ea19c4f77526b7",
                   license: "Apache-2.0", languages: "30 languages", note: "Half the size"),
        LocalModel(id: "cohere-transcribe-q8", name: "Cohere Transcribe", repository: "cohere-transcribe-03-2026-gguf", commit: "7353b6040bdc1be9e5a3823d99d5fe12afe88264",
                   file: "cohere-transcribe-03-2026-Q8_0.gguf", bytes: 2_410_655_232,
                   sha256: "931916663432fd895423a4291a8400221802b288967ca2d435fc5e3141c9e71e",
                   license: "Apache-2.0", languages: "14 languages", note: "Most accurate in our tests", recommended: true),
        LocalModel(id: "qwen3-asr-1.7b-bf16", name: "Qwen3-ASR 1.7B (BF16)", repository: "Qwen3-ASR-1.7B-gguf", commit: "0e0a596e3959c3f3f2ab7d443a5b6f0f4a4bba6f",
                   file: "Qwen3-ASR-1.7B-BF16.gguf", bytes: 4_083_087_904,
                   sha256: "57db745f8ec3ad2ea391b0205661e7d74f76158877a33f151e4d4624ed2b7cc9",
                   license: "Apache-2.0", languages: "30 languages", note: "Full precision, largest")
    ]

    /// They rewrite the transcript.
    public static let text: [LocalModel] = [
        LocalModel(id: "gemma-4-e2b", name: "Gemma 4 E2B", repository: "gemma-4-E2B-it-GGUF", commit: "2a8538c2e2d4687953a86c422c7c623cfd022880",
                   file: "gemma-4-E2B-it-Q4_0.gguf", bytes: 2_841_481_184,
                   sha256: "8e30dff3ac4c8434c49a7036fa15564bdbb6044e42bf04550bf1a096ad7e6a52",
                   license: "Google, Apache-2.0", languages: "Many languages", note: "Fastest, best with short instructions", owner: "ggml-org", format: .gemma),
        LocalModel(id: "qwen3.5-4b", name: "Qwen3.5 4B", repository: "Qwen3.5-4B-GGUF", commit: "e87f176479d0855a907a41277aca2f8ee7a09523",
                   file: "Qwen3.5-4B-Q4_K_M.gguf", bytes: 2_740_937_888,
                   sha256: "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4",
                   license: "Qwen, Apache-2.0", languages: "Many languages", note: "Fast, may translate other languages", owner: "unsloth", format: .chatMLEmptyThink),
        LocalModel(id: "nemotron-3.5-bolt-e4b", name: "Nemotron 3.5 Bolt E4B", repository: "NVIDIA-Nemotron-3.5-Bolt-E4B-GGUF", commit: "b738967d6da3441a7d1c71fcec15e49e32e16ecd",
                   file: "NVIDIA-Nemotron-3.5-Bolt-E4B-UD-Q4_K_XL.gguf", bytes: 5_060_482_240,
                   sha256: "84ff34f5834b929043f5ae74799e8d562d4056998f6a5923ceb44831e8ad84d6",
                   license: "NVIDIA, OpenMDW-1.1", languages: "Many languages", note: "Good with short instructions", owner: "unsloth", format: .gemma),
        LocalModel(id: "gemma-4-e4b", name: "Gemma 4 E4B", repository: "gemma-4-E4B-it-qat-GGUF", commit: "8c5a9e4fd5482e2be20fe0bf013b4c262a8f4265",
                   file: "gemma-4-E4B-it-qat-UD-Q4_K_XL.gguf", bytes: 4_215_695_776,
                   sha256: "df0fd4ee07072c607c29a0a1cb4f98918426cca12f45a2776bdd6ee6d09a4de3",
                   license: "Google, Apache-2.0", languages: "Many languages", note: "Most accurate in our tests", owner: "unsloth", format: .gemma, recommended: true),
        LocalModel(id: "gemma-4-26b-a4b", name: "Gemma 4 26B A4B", repository: "gemma-4-26B-A4B-it-qat-q4_0-gguf", commit: "d1c082be9cf3c8a514acf63b8761f4b41935842e",
                   file: "gemma-4-26B_q4_0-it.gguf", bytes: 14_439_363_584,
                   sha256: "3eca3b8f6d7baf218a7dd6bba5fb59a56ee25fe2d567b6f5f589b4f697eca51d",
                   license: "Google, Apache-2.0", languages: "Many languages", note: "Mixture of experts, best for other languages", owner: "google", format: .gemmaEmptyThought)
    ]
    public static let all = speech + text
    public static func models(_ kind: LocalModel.Kind) -> [LocalModel] { kind == .speech ? speech : text }
    /// Downloaded text models first, then those found in other apps.
    public static func choices(_ kind: LocalModel.Kind) -> [LocalModel] { kind == .speech ? speech : text + ExternalModels.all }
    static func isSpeech(_ id: String) -> Bool { id == apple || find(id)?.kind == .speech }
    public static func find(_ id: String) -> LocalModel? { all.first { $0.id == id } ?? ExternalModels.find(id) }

    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Molanzi/Models")
    }

    static func isReady(_ model: LocalModel, in directory: URL) -> Bool {
        if model.isExternal { return FileManager.default.isReadableFile(atPath: model.file) }
        let path = directory.appendingPathComponent(model.file).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)??.int64Value == model.bytes
    }

    static func path(_ id: String) throws -> String {
        guard let model = find(id) else { throw VoiceError.provider("This local model is not available: " + id) }
        if model.isExternal {
            guard isReady(model, in: directory) else { throw VoiceError.provider("\(model.name) is no longer in \(model.source ?? "its folder").") }
            return model.file
        }
        guard isReady(model, in: directory) else { throw VoiceError.provider("Download \(model.name) on the Models page first.") }
        return directory.appendingPathComponent(model.file).path
    }

    static func checksum(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let data = try autoreleasepool { try handle.read(upToCount: 4 << 20) ?? Data() }
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Downloads, checks and deletes model files.
@MainActor
public final class LocalModelStore: ObservableObject {
    public enum State: Equatable { case absent, downloading(Double), checking, ready, failed(String) }
    @Published public private(set) var states: [String: State] = [:]
    private let directory: URL?
    private let source: (LocalModel) -> URL
    private var transfers: [String: ModelTransfer] = [:]
    private var resume: [String: Data] = [:]

    /// Without a directory nothing is read, downloaded or written.
    public init(directory: URL? = LocalModels.directory, source: @escaping (LocalModel) -> URL = { $0.url }) {
        self.directory = directory
        self.source = source
        refresh()
    }

    public func state(_ id: String) -> State { states[id] ?? .absent }
    public var usedBytes: Int64 { LocalModels.all.filter { state($0.id) == .ready }.reduce(0) { $0 + $1.bytes } }
    /// The folder with the models.
    public func folder() -> URL? {
        guard let directory else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    /// A downloaded text model, or the suggested one.
    public var suggestedTextModel: String {
        let best = LocalModels.text.first(where: \.recommended) ?? LocalModels.text[0]
        if state(best.id) == .ready { return best.id }
        return (LocalModels.text.first { state($0.id) == .ready } ?? best).id
    }

    /// Text models found in other apps' folders and in the folders the user added.
    @Published public private(set) var external: [LocalModel] = []
    @Published public private(set) var folders = ExternalModels.folders

    public func addFolder(_ folder: URL) {
        guard !folders.contains(folder.path) else { return }
        folders.append(folder.path)
        ExternalModels.folders = folders
        refresh()
    }

    public func removeFolder(_ path: String) {
        folders.removeAll { $0 == path }
        ExternalModels.folders = folders
        refresh()
    }

    public func refresh() {
        guard let directory else { return }
        Task {
            let found = await Task.detached(priority: .utility) { ExternalModels.rescan() }.value
            for model in external where !found.contains(model) { states[model.id] = nil }
            external = found
            for model in found { states[model.id] = .ready }
        }
        for model in LocalModels.all {
            switch state(model.id) {
            case .downloading, .checking: break
            case .absent, .ready, .failed: states[model.id] = LocalModels.isReady(model, in: directory) ? .ready : .absent
            }
        }
    }

    public func download(_ model: LocalModel) {
        guard let directory else { states[model.id] = .failed("Downloads are off in the demo."); return }
        guard transfers[model.id] == nil, state(model.id) != .ready, state(model.id) != .checking else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? .max
            guard free > model.bytes + 1_000_000_000 else {
                states[model.id] = .failed("Not enough free disk space: \(model.size) is needed.")
                return
            }
        } catch { states[model.id] = .failed(error.localizedDescription); return }
        states[model.id] = .downloading(0)
        let partial = directory.appendingPathComponent(model.file + ".partial")
        let transfer = ModelTransfer(url: source(model), resume: resume.removeValue(forKey: model.id), partial: partial, bytes: model.bytes)
        transfers[model.id] = transfer
        transfer.onProgress = { [weak self] value in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.transfers[model.id] === transfer, case .downloading = self.state(model.id) else { return }
                self.states[model.id] = .downloading(value)
            } }
        }
        transfer.onEnd = { [weak self] error, data in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(model, transfer, error, data) } }
        }
        transfer.start()
    }

    private func ended(_ model: LocalModel, _ transfer: ModelTransfer, _ error: String?, _ data: Data?) {
        guard let directory, transfers[model.id] === transfer else { return }
        transfers[model.id] = nil
        if let error {
            resume[model.id] = data
            states[model.id] = .failed(error)
            return
        }
        states[model.id] = .checking
        let final = directory.appendingPathComponent(model.file)
        Task {
            let problem: String? = await Task.detached(priority: .userInitiated) {
                do {
                    // A wrong or damaged file is never loaded.
                    guard try LocalModels.checksum(transfer.partial) == model.sha256 else {
                        try? FileManager.default.removeItem(at: transfer.partial)
                        return "The downloaded file is damaged. Try again."
                    }
                    if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
                    try FileManager.default.moveItem(at: transfer.partial, to: final)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            states[model.id] = problem.map { .failed($0) } ?? .ready
        }
    }

    public func cancel(_ model: LocalModel) {
        guard let transfer = transfers.removeValue(forKey: model.id) else { return }
        states[model.id] = .absent
        transfer.cancel { [weak self] data in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.resume[model.id] = data } }
        }
    }

    /// Another app's file is never deleted here.
    public func delete(_ model: LocalModel) {
        guard let directory, state(model.id) == .ready, !model.isExternal else { return }
        let path = directory.appendingPathComponent(model.file).path
        if model.kind == .speech { LocalEngine.shared.unload(path) } else { TextEngine.shared.unload(path) }
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(model.file))
            states[model.id] = .absent
        } catch { states[model.id] = .failed(error.localizedDescription) }
    }
}

/// One file transfer. Callbacks arrive on the session's own queue.
final class ModelTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let partial: URL
    private let url: URL
    private let resume: Data?
    private let bytes: Int64
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var stored = false
    private var failure: String?
    var onProgress: ((Double) -> Void)?
    var onEnd: ((String?, Data?) -> Void)?

    init(url: URL, resume: Data?, partial: URL, bytes: Int64) {
        self.url = url
        self.resume = resume
        self.partial = partial
        self.bytes = bytes
    }

    func start() {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        self.session = session
        task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
        task?.resume()
        session.finishTasksAndInvalidate()
    }

    func cancel(_ done: @escaping @Sendable (Data?) -> Void) { task?.cancel { done($0) } }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress?(min(1, Double(totalBytesWritten) / Double(max(bytes, 1))))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else { failure = "The download failed (HTTP \(status))."; return }
        do {
            if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
            try FileManager.default.moveItem(at: location, to: partial)
            stored = true
        } catch { failure = error.localizedDescription }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if stored { onEnd?(nil, nil); return }
        let data = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        onEnd?(failure ?? error?.localizedDescription ?? "The download failed.", data)
    }
}
