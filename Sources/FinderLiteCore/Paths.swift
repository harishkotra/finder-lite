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

    /// Weights for a built-in model. A custom GGUF is used where the user keeps it.
    public static func modelFile(for model: EmbeddingModel) -> URL {
        modelsDir.appendingPathComponent(model.fileName)
    }

    /// One index per model, because vectors from different models are not comparable: a search
    /// across two of them would return confident nonsense.
    ///
    /// The default model keeps the original name so an index built before this existed keeps
    /// working, with no migration and no re-index.
    public static func indexFile(for modelID: String) -> URL {
        if modelID == ModelRegistry.defaultModelID {
            return supportDir.appendingPathComponent("index.sqlite3")
        }
        let safe = modelID.replacingOccurrences(of: "/", with: "-")
        return supportDir.appendingPathComponent("index-\(safe).sqlite3")
    }

    /// The default model's index. Kept because most of the code and every existing install uses it.
    public static var indexFile: URL { indexFile(for: ModelRegistry.defaultModelID) }

    public static var settingsFile: URL { supportDir.appendingPathComponent("settings.json") }
}
