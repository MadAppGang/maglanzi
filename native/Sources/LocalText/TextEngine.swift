import Foundation
internal import llama

/// How a model expects its messages. Every format ends where the answer starts, with thinking off.
public enum ChatFormat: String, Sendable {
    case chatML, chatMLEmptyThink, chatMLClosedThink, gemma, gemmaEmptyThought
    /// The chat template stored in the model file, for models from other apps.
    case embedded

    /// Fixed pieces around the system and the user text.
    func pieces(_ model: OpaquePointer) throws -> (String, String, String) {
        switch self {
        case .embedded: return try Self.templatePieces(model)
        case .chatML, .chatMLEmptyThink, .chatMLClosedThink:
            let ending = self == .chatML ? "" : self == .chatMLEmptyThink ? "<think>\n\n</think>\n\n" : "<think></think>"
            return ("<|im_start|>system\n", "<|im_end|>\n<|im_start|>user\n", "<|im_end|>\n<|im_start|>assistant\n" + ending)
        case .gemma, .gemmaEmptyThought:
            let ending = self == .gemma ? "" : "<|channel>thought\n<channel|>"
            return ("<|turn>system\n", "<turn|>\n<|turn>user\n", "<turn|>\n<|turn>model\n" + ending)
        }
    }

    /// Renders the model's template around two markers and cuts it there. A template without a
    /// system turn puts the instructions into the user turn, which the cut keeps.
    static func templatePieces(_ model: OpaquePointer) throws -> (String, String, String) {
        guard let template = llama_model_chat_template(model, nil) else { throw TextEngineError.template }
        // Families with a known layout get the fixed format, with thinking turned off.
        let source = String(cString: template)
        if source.contains("<|turn>") { return try ChatFormat.gemmaEmptyThought.pieces(model) }
        if source.contains("<|im_start|>") { return try (source.contains("<think>") ? ChatFormat.chatMLEmptyThink : .chatML).pieces(model) }
        let system = "\u{1}SYSTEM\u{1}", user = "\u{1}USER\u{1}"
        let names: [String] = ["system", system, "user", user]
        let strings = names.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var messages = [llama_chat_message(role: strings[0], content: strings[1]), llama_chat_message(role: strings[2], content: strings[3])]
        var buffer = [CChar](repeating: 0, count: 16_384)
        var length = llama_chat_apply_template(template, &messages, 2, true, &buffer, Int32(buffer.count))
        if length > Int32(buffer.count) {
            buffer = [CChar](repeating: 0, count: Int(length))
            length = llama_chat_apply_template(template, &messages, 2, true, &buffer, Int32(buffer.count))
        }
        guard length > 0 else { throw TextEngineError.template }
        let text = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let first = text.components(separatedBy: system), second = first.count == 2 ? first[1].components(separatedBy: user) : []
        guard second.count == 2 else { throw TextEngineError.template }
        return (first[0], second[0], second[1])
    }
}

public enum TextEngineError: LocalizedError {
    case load, context, decode, outputLimit, tooLong, template
    public var errorDescription: String? {
        switch self {
        case .load: return "The local text model could not be loaded. Delete it and download it again."
        case .context: return "There is not enough memory for the local text model."
        case .decode: return "The local text model stopped with an error."
        case .outputLimit: return "The model reached its output limit before finishing."
        case .tooLong: return "The text and instructions are too long for the local text model."
        case .template: return "This model's chat format is not supported. Choose another text model."
        }
    }
}

public struct TextEngineResult: Sendable {
    public var text: String
    public var inputTokens: Int
    public var outputTokens: Int
}

/// Runs a downloaded language model on this Mac's GPU, one request at a time. Keeps the last model loaded.
public final class TextEngine: @unchecked Sendable {
    public static let shared = TextEngine()
    static let idleSeconds = 900.0
    static let maximumTokens = 32_768
    private let queue = DispatchQueue(label: "molanzi.local-text", qos: .userInitiated)
    private var loaded: (path: String, model: OpaquePointer)?
    private var lastUse = Date()
    /// Stays loaded while idle.
    private var pinned: String?
    private let stopLock = NSLock()
    private var stopping = false

    private init() {
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// Loads the model before it is needed.
    public func prepare(_ path: String) { queue.async { [self] in _ = try? model(path) } }

    /// Keeps a model loaded while idle; nil lets it go after the idle time.
    public func pin(_ path: String?) { queue.async { [self] in pinned = path } }

    /// Returns when the model is loaded.
    public func load(_ path: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in continuation.resume(with: Result { _ = try model(path) }) }
        }
    }

    /// nil releases whichever model is loaded.
    public func unload(_ path: String? = nil) { queue.async { [self] in release(path) } }

    /// Ends a running request and frees the model before the process ends.
    public func shutDown() {
        stopLock.withLock { stopping = true }
        queue.sync { release(nil) }
        stopLock.withLock { stopping = false }
    }

    public func generate(path: String, format: ChatFormat, system: String, user: String,
                         onText: @escaping @Sendable (String) -> Void) async throws -> TextEngineResult {
        let cancelled = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(with: Result {
                        try run(path, format, system, user, cancelled: { [self] in
                            cancelled.isSet || stopLock.withLock { stopping }
                        }, onText)
                    })
                }
            }
        } onCancel: { cancelled.set() }
    }

    private func release(_ path: String?) {
        guard let current = loaded, path == nil || current.path == path else { return }
        llama_model_free(current.model)
        loaded = nil
    }

    private func model(_ path: String) throws -> OpaquePointer {
        lastUse = Date()
        queue.asyncAfter(deadline: .now() + Self.idleSeconds + 1) { [self] in
            if Date().timeIntervalSince(lastUse) >= Self.idleSeconds, loaded?.path != pinned { release(nil) }
        }
        if let loaded, loaded.path == path { return loaded.model }
        release(nil)
        var parameters = llama_model_default_params()
        parameters.n_gpu_layers = -1
        guard let model = llama_model_load_from_file(path, parameters) else { throw TextEngineError.load }
        loaded = (path, model)
        return model
    }

    private func run(_ path: String, _ format: ChatFormat, _ system: String, _ user: String, cancelled: () -> Bool,
                     _ onText: (String) -> Void) throws -> TextEngineResult {
        if cancelled() { throw CancellationError() }
        let model = try model(path)
        defer { lastUse = Date() }
        let vocabulary = llama_model_get_vocab(model)
        func tokens(_ text: String, control: Bool, start: Bool = false) -> [llama_token] {
            let size = Int32(text.utf8.count)
            var result = [llama_token](repeating: 0, count: Int(size) + 8)
            let count = llama_tokenize(vocabulary, text, size, &result, Int32(result.count), start, control)
            return Array(result.prefix(Int(max(0, count))))
        }
        let (opening, middle, ending) = try format.pieces(model)
        // A template that writes the start token itself must not get a second one.
        let bos = llama_vocab_bos(vocabulary)
        let writesStart = bos >= 0 && llama_vocab_get_text(vocabulary, bos).map { opening.hasPrefix(String(cString: $0)) } == true
        // Only the fixed pieces may contain control tokens; spoken words never act as one.
        var prompt = tokens(opening, control: true, start: !writesStart) + tokens(system, control: false) + tokens(middle, control: true)
        let spoken = tokens(user, control: false)
        prompt += spoken + tokens(ending, control: true)
        // Instructions may ask for a longer text than was spoken.
        let budget = max(1_024, spoken.count * 3)
        guard prompt.count + budget <= min(Self.maximumTokens, Int(llama_model_n_ctx_train(model))) else { throw TextEngineError.tooLong }

        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(prompt.count + budget)
        parameters.n_batch = 2_048
        parameters.no_perf = true
        guard let context = llama_init_from_model(model, parameters) else { throw TextEngineError.context }
        defer { llama_free(context) }
        guard let sampler = llama_sampler_init_greedy() else { throw TextEngineError.context }
        defer { llama_sampler_free(sampler) }

        func decode(_ part: inout [llama_token]) throws {
            guard llama_decode(context, llama_batch_get_one(&part, Int32(part.count))) == 0 else { throw TextEngineError.decode }
        }
        for start in stride(from: 0, to: prompt.count, by: 2_048) {
            if cancelled() { throw CancellationError() }
            var part = Array(prompt[start..<min(start + 2_048, prompt.count)])
            try decode(&part)
        }
        var bytes: [UInt8] = []
        var shown = ""
        for count in 0..<budget {
            if cancelled() { throw CancellationError() }
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) {
                return TextEngineResult(text: String(decoding: bytes, as: UTF8.self), inputTokens: prompt.count, outputTokens: count)
            }
            var piece = [CChar](repeating: 0, count: 256)
            let length = llama_token_to_piece(vocabulary, token, &piece, Int32(piece.count), 0, false)
            if length > 0 { bytes += piece.prefix(Int(length)).map { UInt8(bitPattern: $0) } }
            // A character can span several tokens.
            if let text = String(validatingUTF8: bytes.map { CChar(bitPattern: $0) } + [0]), text != shown {
                shown = text
                onText(text)
            }
            var next = [token]
            try decode(&next)
        }
        throw TextEngineError.outputLimit
    }
}
