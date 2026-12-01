import Foundation
import LocalText
import SQLite3

/// Text models that LM Studio, Ollama or the Hugging Face cache already downloaded, used where they are.
/// Only GGUF files with a chat template are listed: the engine runs GGUF, and the template says how
/// to talk to the model. Vision projectors and embedding models have no chat template.
/// Nothing here writes, moves or deletes another app's files.
public enum ExternalModels {
    public enum Source: String, Sendable, CaseIterable {
        case lmStudio = "LM Studio", ollama = "Ollama", huggingFace = "Hugging Face", folder = "your folders"
    }

    /// More folders to search, chosen by the user.
    public static let foldersKey = "localModelFolders"
    public static var folders: [String] {
        get { UserDefaults.standard.stringArray(forKey: foldersKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: foldersKey) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: [LocalModel]?

    /// The models found by the last scan; the first call scans.
    public static var all: [LocalModel] {
        if let found = lock.withLock({ cached }) { return found }
        return rescan()
    }

    @discardableResult
    public static func rescan() -> [LocalModel] {
        let found = scan()
        lock.withLock { cached = found }
        return found
    }

    public static func find(_ id: String) -> LocalModel? { all.first { $0.id == id } }

    /// Every usable model in the usual places, each file once.
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     environment: [String: String] = ProcessInfo.processInfo.environment,
                     folders: [String] = ExternalModels.folders) -> [LocalModel] {
        var seen = Set<String>()
        var models: [LocalModel] = []
        let candidates = lmStudio(home) + ollama(home, environment) + huggingFace(home, environment) + chosen(folders)
        for (id, name, source, file) in candidates {
            let real = file.resolvingSymlinksInPath().path
            guard !seen.contains(real), let header = GGUFHeader(path: real), header.isChatModel else { continue }
            seen.insert(real)
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: real)[.size]) as? NSNumber)?.int64Value ?? 0
            var model = LocalModel(id: id, name: header.name ?? name, repository: "", commit: "", file: real, bytes: bytes, sha256: "",
                                   license: "", languages: "", note: "From " + source.rawValue, format: .embedded)
            model.source = source.rawValue
            if source == .folder { model.note = "From " + file.deletingLastPathComponent().lastPathComponent }
            models.append(model)
        }
        return models.sorted { $0.bytes < $1.bytes }
    }

    // MARK: LM Studio

    static func lmStudio(_ home: URL) -> [(String, String, Source, URL)] {
        var roots = [home.appendingPathComponent(".lmstudio/models"), home.appendingPathComponent(".cache/lm-studio/models")]
        if let data = try? Data(contentsOf: home.appendingPathComponent(".lmstudio/settings.json")),
           let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let folder = settings["downloadsFolder"] as? String {
            roots.insert(folder.hasPrefix("~/") ? home.appendingPathComponent(String(folder.dropFirst(2))) : URL(fileURLWithPath: folder), at: 0)
        }
        var found: [(String, String, Source, URL)] = []
        var seen = Set<String>()
        for root in roots.map({ $0.resolvingSymlinksInPath() }) where seen.insert(root.path).inserted {
            for file in ggufFiles(in: root, skipping: ["blobs", "manifests", "manifests-v2", "metadata"]) {
                let relative = String(file.resolvingSymlinksInPath().path.dropFirst(root.path.count + 1))
                found.append(("lmstudio:" + relative, file.deletingPathExtension().lastPathComponent, .lmStudio, file))
            }
        }
        return found
    }

    // MARK: Ollama

    /// Ollama keeps the weights as a GGUF blob named by its digest; a manifest names it.
    /// The folders the server may use: its variable, the one chosen in the Ollama app, and the default.
    static func ollama(_ home: URL, _ environment: [String: String]) -> [(String, String, Source, URL)] {
        let folders = [environment["OLLAMA_MODELS"], ollamaAppFolder(home), "~/.ollama/models"].compactMap { $0 }.filter { !$0.isEmpty }
            .map { $0.hasPrefix("~/") ? home.appendingPathComponent(String($0.dropFirst(2))) : URL(fileURLWithPath: $0) }
        var seen = Set<String>()
        return folders.map { $0.resolvingSymlinksInPath() }.filter { seen.insert($0.path).inserted }.flatMap { ollama(root: $0) }
    }

    /// The Ollama app keeps its "Model location" setting in its own database, read here without writing.
    static func ollamaAppFolder(_ home: URL) -> String? {
        let path = home.appendingPathComponent("Library/Application Support/Ollama/db.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "SELECT models FROM settings LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    static func ollama(root: URL) -> [(String, String, Source, URL)] {
        let manifests = root.appendingPathComponent("manifests")
        guard let walker = FileManager.default.enumerator(at: manifests, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var found: [(String, String, Source, URL)] = []
        for case let file as URL in walker {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file),
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let layers = manifest["layers"] as? [[String: Any]],
                  let digest = layers.first(where: { $0["mediaType"] as? String == "application/vnd.ollama.image.model" })?["digest"] as? String
            else { continue }
            // manifests/<host>/<namespace>/<model>/<tag>
            let parts = file.resolvingSymlinksInPath().path.dropFirst(manifests.path.count + 1).split(separator: "/").map(String.init)
            guard parts.count == 4 else { continue }
            var name = parts[2] + ":" + parts[3]
            if parts[1] != "library" { name = parts[1] + "/" + name }
            if parts[0] != "registry.ollama.ai" { name = parts[0] + "/" + name }
            let blob = root.appendingPathComponent("blobs/" + digest.replacingOccurrences(of: ":", with: "-"))
            found.append(("ollama:" + name, name, .ollama, blob))
        }
        return found
    }

    // MARK: Folders the user added

    static func chosen(_ folders: [String]) -> [(String, String, Source, URL)] {
        folders.flatMap { folder -> [(String, String, Source, URL)] in
            let root = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).resolvingSymlinksInPath()
            return ggufFiles(in: root, skipping: []).map { file in
                ("file:" + file.resolvingSymlinksInPath().path, file.deletingPathExtension().lastPathComponent, .folder, file)
            }
        }
    }

    // MARK: Hugging Face

    static func huggingFace(_ home: URL, _ environment: [String: String]) -> [(String, String, Source, URL)] {
        let hub = environment["HF_HUB_CACHE"].map { URL(fileURLWithPath: $0) }
            ?? environment["HF_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("hub") }
            ?? home.appendingPathComponent(".cache/huggingface/hub")
        guard let repositories = try? FileManager.default.contentsOfDirectory(at: hub, includingPropertiesForKeys: nil) else { return [] }
        var found: [(String, String, Source, URL)] = []
        for repository in repositories where repository.lastPathComponent.hasPrefix("models--") {
            let name = repository.lastPathComponent.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/")
            for file in ggufFiles(in: repository.appendingPathComponent("snapshots"), skipping: []) {
                found.append(("hf:" + name + "/" + file.lastPathComponent, file.deletingPathExtension().lastPathComponent, .huggingFace, file))
            }
        }
        return found
    }

    private static func ggufFiles(in root: URL, skipping: Set<String>) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        for case let item as URL in walker {
            if skipping.contains(item.lastPathComponent), walker.level == 1 { walker.skipDescendants(); continue }
            let name = item.lastPathComponent.lowercased()
            guard name.hasSuffix(".gguf"), !name.hasPrefix("mmproj") else { continue }
            // A model split in parts loads from its first part.
            if let range = name.range(of: #"-(\d{5})-of-\d{5}\.gguf$"#, options: .regularExpression), name[range].dropFirst().prefix(5) != "00001" { continue }
            files.append(item)
        }
        return files
    }
}

/// The few metadata values of a GGUF file that tell what it is. The file is mapped, not read.
struct GGUFHeader {
    var architecture: String?
    var name: String?
    var type: String?
    var hasChatTemplate = false

    /// A model that answers chat messages: not a vision projector, an adapter or an embedding model.
    var isChatModel: Bool {
        hasChatTemplate && !["mmproj", "adapter", "vocab"].contains(type ?? "") && architecture != "clip"
    }

    init?(path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped), data.count > 24 else { return nil }
        var reader = Reader(data: data)
        guard reader.bytes(4) == Data("GGUF".utf8), let version = reader.u32(), version >= 2,
              reader.u64() != nil, let count = reader.u64() else { return nil }
        for _ in 0..<min(count, 100_000) {
            guard let key = reader.string(), let kind = reader.u32() else { return nil }
            switch key {
            case "general.architecture": architecture = reader.value(kind) as? String
            case "general.name": name = reader.value(kind) as? String
            case "general.type": type = reader.value(kind) as? String
            case "tokenizer.chat_template": hasChatTemplate = (reader.value(kind) as? String).map { !$0.isEmpty } ?? false
            default: guard reader.skip(kind) else { return nil }
            }
        }
    }

    private struct Reader {
        let data: Data
        var offset = 0

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            defer { offset += count }
            return data.subdata(in: data.startIndex + offset ..< data.startIndex + offset + count)
        }
        mutating func advance(_ count: Int) -> Bool {
            guard count >= 0, offset + count <= data.count else { return false }
            offset += count
            return true
        }
        mutating func number<T: FixedWidthInteger>(_: T.Type) -> T? {
            guard let raw = bytes(MemoryLayout<T>.size) else { return nil }
            return raw.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) }
        }
        mutating func u32() -> UInt32? { number(UInt32.self) }
        mutating func u64() -> UInt64? { number(UInt64.self) }
        mutating func string() -> String? {
            guard let length = u64(), length < 1 << 26, let raw = bytes(Int(length)) else { return nil }
            return String(decoding: raw, as: UTF8.self)
        }
        static func size(_ kind: UInt32) -> Int? {
            switch kind {
            case 0, 1, 7: return 1
            case 2, 3: return 2
            case 4, 5, 6: return 4
            case 10, 11, 12: return 8
            default: return nil
            }
        }
        mutating func value(_ kind: UInt32) -> Any? {
            if kind == 8 { return string() }
            _ = skip(kind)
            return nil
        }
        mutating func skip(_ kind: UInt32) -> Bool {
            if let size = Self.size(kind) { return advance(size) }
            if kind == 8 { guard let length = u64(), length < 1 << 26 else { return false }; return advance(Int(length)) }
            guard kind == 9, let inner = u32(), let count = u64() else { return false }
            if let size = Self.size(inner) {
                guard count < UInt64(Int.max / max(size, 1)) else { return false }
                return advance(Int(count) * size)
            }
            for _ in 0..<count { guard skip(inner) else { return false } }
            return true
        }
    }
}
