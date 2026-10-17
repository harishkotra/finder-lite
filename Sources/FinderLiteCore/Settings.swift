import Foundation

/// Everything the user can change, in one JSON file.
///
/// The app and the CLI read the same file, so the settings screen and a terminal command can never
/// disagree about what is configured. Loading is deliberately forgiving: a missing key falls back to
/// its default rather than failing the whole load, so an older settings file keeps working after an
/// upgrade adds a field.
public struct AppSettings: Codable, Equatable, Sendable {
    // Model
    public var modelID: String
    public var customModelPath: String
    public var dim: Int

    // Search
    public var resultsPerSearch: Int

    // What gets indexed
    public var skipHiddenFiles: Bool
    public var maxFileSizeMB: Int
    public var excludePatterns: [String]

    // How the app shows up
    public var hotkey: String
    public var hotkeyEnabled: Bool
    public var launchAtLogin: Bool
    public var showInMenuBar: Bool
    public var showDockIcon: Bool

    public static let defaultExcludes = TextExtract.skippedDirNames.sorted()

    public static let `default` = AppSettings(
        modelID: ModelRegistry.defaultModelID,
        customModelPath: "",
        dim: 256,
        resultsPerSearch: 10,
        skipHiddenFiles: true,
        maxFileSizeMB: 8,
        excludePatterns: AppSettings.defaultExcludes,
        hotkey: "cmd+shift+space",
        hotkeyEnabled: true,
        launchAtLogin: false,
        showInMenuBar: true,
        showDockIcon: true)

    public init(modelID: String, customModelPath: String, dim: Int, resultsPerSearch: Int,
                skipHiddenFiles: Bool, maxFileSizeMB: Int, excludePatterns: [String],
                hotkey: String, hotkeyEnabled: Bool, launchAtLogin: Bool,
                showInMenuBar: Bool, showDockIcon: Bool) {
        self.modelID = modelID
        self.customModelPath = customModelPath
        self.dim = dim
        self.resultsPerSearch = resultsPerSearch
        self.skipHiddenFiles = skipHiddenFiles
        self.maxFileSizeMB = maxFileSizeMB
        self.excludePatterns = excludePatterns
        self.hotkey = hotkey
        self.hotkeyEnabled = hotkeyEnabled
        self.launchAtLogin = launchAtLogin
        self.showInMenuBar = showInMenuBar
        self.showDockIcon = showDockIcon
    }

    /// Clamps values the user can type into a text field, so a stray 0 or 100000 cannot wedge the
    /// app on the next launch.
    public func sanitised() -> AppSettings {
        var s = self
        s.dim = [128, 256, 512, 768].contains(dim) ? dim : 256
        s.resultsPerSearch = min(max(resultsPerSearch, 1), 100)
        s.maxFileSizeMB = min(max(maxFileSizeMB, 1), 200)
        s.excludePatterns = excludePatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !ModelRegistry.builtIn.contains(where: { $0.id == s.modelID }) && s.modelID != EmbeddingModel.customID {
            s.modelID = ModelRegistry.defaultModelID
        }
        return s
    }
}

public enum SettingsStore {
    public static var file: URL { Paths.supportDir.appendingPathComponent("settings.json") }

    /// Every field optional, so a file written by an older or newer build still loads.
    private struct Raw: Codable {
        var modelID: String?
        var customModelPath: String?
        var dim: Int?
        var resultsPerSearch: Int?
        var skipHiddenFiles: Bool?
        var maxFileSizeMB: Int?
        var excludePatterns: [String]?
        var hotkey: String?
        var hotkeyEnabled: Bool?
        var launchAtLogin: Bool?
        var showInMenuBar: Bool?
        var showDockIcon: Bool?
    }

    public static func load() -> AppSettings {
        let fallback = AppSettings.default
        guard let data = try? Data(contentsOf: file),
              let raw = try? JSONDecoder().decode(Raw.self, from: data) else {
            return fallback
        }
        return AppSettings(
            modelID: raw.modelID ?? fallback.modelID,
            customModelPath: raw.customModelPath ?? fallback.customModelPath,
            dim: raw.dim ?? fallback.dim,
            resultsPerSearch: raw.resultsPerSearch ?? fallback.resultsPerSearch,
            skipHiddenFiles: raw.skipHiddenFiles ?? fallback.skipHiddenFiles,
            maxFileSizeMB: raw.maxFileSizeMB ?? fallback.maxFileSizeMB,
            excludePatterns: raw.excludePatterns ?? fallback.excludePatterns,
            hotkey: raw.hotkey ?? fallback.hotkey,
            hotkeyEnabled: raw.hotkeyEnabled ?? fallback.hotkeyEnabled,
            launchAtLogin: raw.launchAtLogin ?? fallback.launchAtLogin,
            showInMenuBar: raw.showInMenuBar ?? fallback.showInMenuBar,
            showDockIcon: raw.showDockIcon ?? fallback.showDockIcon).sanitised()
    }

    @discardableResult
    public static func save(_ settings: AppSettings) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings.sanitised()) else { return false }
        do {
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
