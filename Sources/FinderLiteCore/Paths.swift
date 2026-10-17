import Foundation

/// Every path and constant the app cares about, in one place.
public enum Paths {
    /// ~/Library/Application Support/FinderLite
    /// Override with FINDERLITE_HOME to keep a second index somewhere else, which is also how the
    /// test suite isolates itself from your real index.
    public static var supportDir: URL {
        if let override = ProcessInfo.processInfo.environment["FINDERLITE_HOME"], !override.isEmpty {
            let dir = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("FinderLite", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var modelsDir: URL {
        let dir = supportDir.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var modelFile: URL {
        modelsDir.appendingPathComponent(ModelSpec.fileName)
    }

    public static var indexFile: URL {
        supportDir.appendingPathComponent("index.sqlite3")
    }
}

/// The model we ship: EmbeddingGemma 2, text and code only, Q8_0.
public enum ModelSpec {
    public static let fileName = "embeddinggemma-2-Q8_0.gguf"
    public static let displayName = "EmbeddingGemma 2 (text, Q8_0)"
    public static let downloadURL = URL(string:
        "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/main/embeddinggemma-2-Q8_0.gguf")!
    public static let byteSize: Int64 = 309_855_456
    public static let sha256 = "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135"
    public static let licence = "Apache 2.0, by Google DeepMind"
    public static var humanSize: String {
        ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }
}

/// EmbeddingGemma 2 uses short task prefixes. Using the right one measurably improves ranking.
public enum TaskPrefix {
    public static func document(title: String, text: String) -> String {
        "title: \(title) | text: \(text)"
    }
    public static func query(_ q: String) -> String {
        "task: search result | query: \(q)"
    }
}
