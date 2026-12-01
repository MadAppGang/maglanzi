import Foundation
import MolanziCore

/// Sends audio while it is being recorded.
enum LiveUpdate: Equatable, Sendable { case connected, heard(text: String, interim: String) }

protocol LiveTranscribing: AnyObject, Sendable {
    /// Set before start.
    var onUpdate: (@Sendable (LiveUpdate) -> Void)? { get set }
    func start()
    func send(_ pcm: Data)
    func finish() async throws -> String
    func cancel()
}

protocol LiveSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> Data
    func close()
    /// Why the provider closed the connection, when it said so.
    var closeReason: String? { get }
}

final class URLSessionSocket: LiveSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    init(_ request: URLRequest) {
        task = URLSession.shared.webSocketTask(with: request)
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        case .string(let text): return Data(text.utf8)
        @unknown default: return Data()
        }
    }
    func close() { task.cancel(with: .normalClosure, reason: nil) }
    var closeReason: String? {
        if let data = task.closeReason, let text = String(data: data, encoding: .utf8), !text.isEmpty { return String(text.prefix(300)) }
        if let http = task.response as? HTTPURLResponse, http.statusCode != 101 { return "HTTP \(http.statusCode)" }
        return nil
    }
}

final class LiveSession: LiveTranscribing, @unchecked Sendable {
    struct Timing: Sendable {
        var ready = 10.0
        /// The provider may send the last words just after it reports completion.
        var drain = 0.3
        var emptyDrain = 1.5
        var quiet = 2.0
        var final = 12.0
    }

    private actor State {
        var dialect: LiveDialect
        var ready = false
        var closing = false
        var failure: Error?
        var completedAt: Date?
        var lastEvent = Date()
        var textAfterClosing = false

        init(_ dialect: LiveDialect) { self.dialect = dialect }
        func receive(_ data: Data) -> LiveUpdate? {
            do {
                let event = try dialect.receive(data)
                switch event {
                case .none: return nil
                case .ready: ready = true
                case .interim: break
                case .text: if closing { textAfterClosing = true }
                case .complete: if closing { completedAt = completedAt ?? Date(); textAfterClosing = true }
                }
                lastEvent = Date()
                return event == .ready ? .connected : .heard(text: dialect.text, interim: dialect.interim)
            } catch {
                failure = failure ?? error
                return nil
            }
        }
        func fail(_ error: Error) { failure = failure ?? error }
        func beginClosing() { closing = true; lastEvent = Date() }

        /// nil while the final text may still change.
        func result(_ timing: Timing) -> String? {
            let quiet = Date().timeIntervalSince(lastEvent)
            let text = dialect.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let completedAt {
                if !text.isEmpty, quiet >= timing.drain || failure != nil { return text }
                if text.isEmpty, Date().timeIntervalSince(completedAt) >= timing.emptyDrain { return "" }
            } else if textAfterClosing, !text.isEmpty, quiet >= timing.quiet { return text }
            return nil
        }
    }

    private let dialect: LiveDialect
    private let key: @Sendable () throws -> String
    private let endpoint: String?
    private let timing: Timing
    private let connect: @Sendable (URLRequest) -> LiveSocket
    private let audio: AsyncStream<Data>
    private let input: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var task: Task<String, Error>?
    var onUpdate: (@Sendable (LiveUpdate) -> Void)?

    init(dialect: LiveDialect, endpoint: String? = nil, timing: Timing = Timing(),
         connect: @escaping @Sendable (URLRequest) -> LiveSocket = { URLSessionSocket($0) },
         key: @escaping @Sendable () throws -> String) {
        self.dialect = dialect
        self.endpoint = endpoint
        self.timing = timing
        self.connect = connect
        self.key = key
        (audio, input) = AsyncStream.makeStream(of: Data.self)
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        task = Task { [self] in try await run() }
    }

    func send(_ pcm: Data) { input.yield(pcm) }

    func finish() async throws -> String {
        input.finish()
        guard let task = current else { throw CancellationError() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func cancel() {
        input.finish()
        current?.cancel()
    }

    private var current: Task<String, Error>? { lock.lock(); defer { lock.unlock() }; return task }

    private func run() async throws -> String {
        let secret = try key()
        let socket = connect(try dialect.request(key: secret, endpoint: endpoint))
        let state = State(dialect)
        let receiver = Task {
            do {
                while !Task.isCancelled {
                    if let update = await state.receive(try await socket.receive()) { onUpdate?(update) }
                }
            }
            catch {
                let reason = socket.closeReason ?? error.localizedDescription
                await state.fail(VoiceError.provider(reason.replacingOccurrences(of: secret.isEmpty ? "\0" : secret, with: "•••")))
            }
        }
        // Closing the socket also ends a pending send or receive.
        defer { receiver.cancel(); socket.close() }
        return try await withTaskCancellationHandler {
            for message in dialect.opening { try await send(message, socket, state) }
            let deadline = Date().addingTimeInterval(timing.ready)
            while await !state.ready {
                if let failure = await state.failure { throw failure }
                guard Date() < deadline else { throw VoiceError.provider("The live connection did not start in time.") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            for message in dialect.beforeAudio { try await send(message, socket, state) }
            var pending = Data()
            for await chunk in audio {
                try Task.checkCancellation()
                if let failure = await state.failure { throw failure }
                pending.append(chunk)
                // A tenth of a second of 16 kHz mono.
                if pending.count >= 3_200 {
                    try await send(dialect.audio(pending), socket, state)
                    pending = Data()
                }
            }
            try Task.checkCancellation()
            if !pending.isEmpty { try await send(dialect.audio(pending), socket, state) }
            await state.beginClosing()
            for message in dialect.closing { try await send(message, socket, state) }
            let final = Date().addingTimeInterval(timing.final)
            while true {
                if let text = await state.result(timing) { return text }
                if let failure = await state.failure { throw failure }
                guard Date() < final else { throw VoiceError.provider("The live connection did not return the final text in time.") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        } onCancel: { socket.close() }
    }

    /// Prefer the provider's explanation over the socket error that follows it.
    private func send(_ text: String, _ socket: LiveSocket, _ state: State) async throws {
        do { try await socket.send(text) } catch {
            for _ in 0..<10 {
                if let failure = await state.failure { throw failure }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw error
        }
    }
}
