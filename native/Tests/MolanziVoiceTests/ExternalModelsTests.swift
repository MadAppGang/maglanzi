import Foundation
import LocalText
import MolanziCore
import SQLite3
import XCTest
@testable import MolanziVoice

final class ExternalModelsTests: XCTestCase {
    /// A GGUF header with string values and one large array, as the tokenizer has.
    static func gguf(_ values: [String: String]) -> Data {
        var data = Data("GGUF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ s: String) { u64(UInt64(s.utf8.count)); data.append(contentsOf: Data(s.utf8)) }
        u32(3); u64(0); u64(UInt64(values.count + 2))
        string("tokenizer.ggml.tokens"); u32(9); u32(8); u64(3); ["a", "bb", "ccc"].forEach(string)
        string("general.alignment"); u32(4); u32(32)
        for (key, value) in values.sorted(by: { $0.key < $1.key }) { string(key); u32(8); string(value) }
        return data
    }

    func testFindsChatModelsOfOtherAppsAndSkipsTheRest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ path: String, _ data: Data) throws {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let chat = Self.gguf(["general.architecture": "gemma4", "general.name": "Gemma Test", "tokenizer.chat_template": "{{ x }}"])
        // LM Studio: a chat model, its vision projector, an MLX folder, and a second part of a split model.
        try write(".lmstudio/models/org/gemma-GGUF/gemma-Q4.gguf", chat)
        try write(".lmstudio/models/org/gemma-GGUF/mmproj-F16.gguf", Self.gguf(["general.type": "mmproj", "tokenizer.chat_template": "x"]))
        try write(".lmstudio/models/org/qwen-MLX/model.safetensors", Data("x".utf8))
        try write(".lmstudio/models/org/big-GGUF/big-00002-of-00002.gguf", chat)
        // Ollama: a chat model and an embedding model without a chat template.
        try write(".ollama/models/blobs/sha256-aaa", Self.gguf(["general.architecture": "qwen2", "tokenizer.chat_template": "t"]))
        try write(".ollama/models/blobs/sha256-bbb", Self.gguf(["general.architecture": "nomic-bert"]))
        for (name, digest) in [("qwen2.5", "aaa"), ("nomic-embed-text", "bbb")] {
            let manifest = ["layers": [["mediaType": "application/vnd.ollama.image.model", "digest": "sha256:" + digest]]]
            try write(".ollama/models/manifests/registry.ollama.ai/library/\(name)/latest", JSONSerialization.data(withJSONObject: manifest))
        }
        // The Hugging Face cache, through a link as the cache keeps files.
        try write(".cache/huggingface/hub/models--org--tiny-GGUF/blobs/123", chat)
        let snapshot = home.appendingPathComponent(".cache/huggingface/hub/models--org--tiny-GGUF/snapshots/main")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: snapshot.appendingPathComponent("tiny.gguf"),
                                                   withDestinationURL: home.appendingPathComponent(".cache/huggingface/hub/models--org--tiny-GGUF/blobs/123"))

        // A folder the user added, searched with its subfolders.
        try write("Models/mine.gguf", chat)
        try write("Models/again/gemma-Q4.gguf", chat)
        let found = ExternalModels.scan(home: home, environment: [:], folders: [home.appendingPathComponent("Models").path])
        let mine = home.appendingPathComponent("Models").resolvingSymlinksInPath().path
        XCTAssertEqual(Set(found.map(\.id)), ["lmstudio:org/gemma-GGUF/gemma-Q4.gguf", "ollama:qwen2.5:latest", "hf:org/tiny-GGUF/tiny.gguf",
                                              "file:" + mine + "/mine.gguf", "file:" + mine + "/again/gemma-Q4.gguf"])
        XCTAssertEqual(found.first { $0.id.hasSuffix("mine.gguf") }?.note, "From Models")
        let gemma = try XCTUnwrap(found.first { $0.id.hasPrefix("lmstudio:") })
        XCTAssertEqual(gemma.name, "Gemma Test")
        XCTAssertEqual(gemma.source, "LM Studio")
        XCTAssertEqual(gemma.format, .embedded)
        XCTAssertEqual(gemma.kind, .text)
        XCTAssertTrue(gemma.isExternal)
        XCTAssertTrue(LocalModels.isReady(gemma, in: home))
        XCTAssertEqual(found.first { $0.source == "Ollama" }?.name, "qwen2.5:latest")
    }

    func testFindsTheModelLocationChosenInTheOllamaApp() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("Elsewhere/ollama")
        try FileManager.default.createDirectory(at: custom.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try Self.gguf(["tokenizer.chat_template": "t"]).write(to: custom.appendingPathComponent("blobs/sha256-ccc"))
        let manifest = custom.appendingPathComponent("manifests/registry.ollama.ai/library/llama/8b")
        try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["layers": [["mediaType": "application/vnd.ollama.image.model", "digest": "sha256:ccc"]]])
            .write(to: manifest)
        let folder = home.appendingPathComponent("Library/Application Support/Ollama")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("db.sqlite").path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "CREATE TABLE settings (id INTEGER PRIMARY KEY, models TEXT); INSERT INTO settings VALUES (1, '\(custom.path)');",
                                    nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        XCTAssertEqual(ExternalModels.ollamaAppFolder(home), custom.path)
        XCTAssertEqual(ExternalModels.scan(home: home, environment: [:], folders: []).map(\.id), ["ollama:llama:8b"])
    }

    func testHeaderRejectsOtherFiles() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try? Data("not a model at all, just text".utf8).write(to: file)
        XCTAssertNil(GGUFHeader(path: file.path))
        try? Self.gguf(["tokenizer.chat_template": "t"]).prefix(30).write(to: file)
        XCTAssertNil(GGUFHeader(path: file.path))
    }

    /// Set MOLANZI_EXTERNAL_MODELS to clean up a sentence with every chat model found on this Mac.
    func testRealModelsFromOtherApps() async throws {
        guard ProcessInfo.processInfo.environment["MOLANZI_EXTERNAL_MODELS"] != nil else { throw XCTSkip("set MOLANZI_EXTERNAL_MODELS") }
        let limit = Double(ProcessInfo.processInfo.physicalMemory) * 0.4
        for model in ExternalModels.rescan() where Double(model.bytes) < limit {
            let start = Date()
            do {
                let result = try await LocalCleanup.rewrite("so what do you think about that one", path: model.file, format: .embedded,
                                                            preset: DictationPreset()) { _ in }
                print("EXTERNAL", model.id, String(format: "%.1fs", Date().timeIntervalSince(start)), result.text)
            } catch { print("EXTERNAL", model.id, "failed:", error.localizedDescription) }
            TextEngine.shared.unload()
        }
    }
}
