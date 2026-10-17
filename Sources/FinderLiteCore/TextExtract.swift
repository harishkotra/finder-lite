import Foundation
import PDFKit

/// What we are willing to read. Text and code only: no OCR, no audio, no video, no images.
/// That is the whole point of this app being a 295 MB download instead of 865 MB.
public enum TextExtract {
    public static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "rst", "org", "tex",
        "csv", "tsv", "json", "jsonl", "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "properties",
        "xml", "html", "htm", "css", "scss", "sass", "less", "svg",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte", "astro",
        "py", "pyi", "rb", "go", "rs", "java", "kt", "kts", "scala", "swift", "m", "mm",
        "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "cs", "php", "pl", "lua", "r", "jl", "dart",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "sql", "graphql", "gql", "proto", "tf", "hcl",
        "gradle", "makefile", "dockerfile", "gitignore", "editorconfig", "lock",
    ]

    public static let pdfExtensions: Set<String> = ["pdf"]

    /// Directories never worth walking into.
    public static let skippedDirNames: Set<String> = [
        "node_modules", ".git", ".svn", ".hg", "Library", ".Trash", "Caches",
        "__pycache__", ".venv", "venv", "env", ".tox", ".mypy_cache", ".pytest_cache",
        "dist", "build", ".next", ".nuxt", ".cache", "target", "Pods", "DerivedData",
        ".gradle", ".idea", ".vscode", "vendor", "site-packages", ".terraform",
    ]

    public static let maxFileBytes = 8 * 1024 * 1024      // 8 MB of text is plenty
    public static let maxPDFPages = 400

    public static func isSupported(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if textExtensions.contains(ext) { return true }
        if pdfExtensions.contains(ext) { return true }
        // extensionless files that are usually text
        if ext.isEmpty {
            let name = url.lastPathComponent.lowercased()
            return ["makefile", "dockerfile", "readme", "license", "rakefile", "gemfile", "procfile"].contains(name)
        }
        return false
    }

    /// Returns the plain text of a file, or nil when it is not readable text.
    public static func text(of url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if pdfExtensions.contains(ext) { return pdfText(of: url) }

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard data.count <= maxFileBytes else { return nil }

        // Reject binaries cheaply: a NUL byte in the first 4 KB means "not text".
        let probe = data.prefix(4096)
        if probe.contains(0) { return nil }

        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        return nil
    }

    private static func pdfText(of url: URL) -> String? {
        guard let doc = PDFDocument(url: url) else { return nil }
        var out = ""
        let limit = min(doc.pageCount, maxPDFPages)
        for i in 0..<limit {
            guard let page = doc.page(at: i), let s = page.string else { continue }
            out += "\n" + s
            if out.utf8.count > maxFileBytes { break }
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct Chunk {
    public let offset: Int
    public let text: String
}

public enum Chunker {
    public static let defaultSize = 1200
    public static let defaultOverlap = 200
    public static let minimumUseful = 40

    /// Splits text into overlapping windows, preferring to break on a line boundary.
    public static func chunk(_ text: String, size: Int = defaultSize, overlap: Int = defaultOverlap) -> [Chunk] {
        guard !text.isEmpty else { return [] }
        let total = text.utf16.count
        var result: [Chunk] = []
        var start = 0

        while start < total {
            let end = min(start + size, total)
            var cut = end
            if end < total {
                let from = index(start + Int(Double(size) * 0.55), in: text, clamp: total)
                let to = index(end, in: text, clamp: total)
                if from < to, let nl = text.range(of: "\n", options: .backwards, range: from..<to) {
                    cut = offset(of: nl.lowerBound, in: text)
                }
            }
            let s = index(start, in: text, clamp: total)
            let e = index(cut, in: text, clamp: total)
            if s < e {
                let piece = String(text[s..<e])
                if piece.trimmingCharacters(in: .whitespacesAndNewlines).count >= minimumUseful {
                    result.append(Chunk(offset: start, text: piece))
                }
            }
            if cut >= total { break }
            start = max(cut - overlap, start + 1)
        }
        return result
    }

    private static func index(_ utf16Offset: Int, in s: String, clamp: Int) -> String.Index {
        String.Index(utf16Offset: min(max(utf16Offset, 0), clamp), in: s)
    }

    private static func offset(of i: String.Index, in s: String) -> Int {
        s.utf16.distance(from: s.startIndex, to: i)
    }
}

/// What the walker is allowed to pick up. Derived from the user's settings, so the count the app
/// promises before indexing is the same set of files the indexer then reads.
public struct WalkOptions: Sendable {
    public var skipHiddenFiles: Bool
    public var maxFileBytes: Int64
    public var excludeNames: Set<String>

    public init(skipHiddenFiles: Bool = true,
                maxFileBytes: Int64 = Int64(TextExtract.maxFileBytes),
                excludeNames: Set<String> = TextExtract.skippedDirNames) {
        self.skipHiddenFiles = skipHiddenFiles
        self.maxFileBytes = maxFileBytes
        self.excludeNames = Set(excludeNames.map { $0.lowercased() })
    }

    public init(settings: AppSettings) {
        self.init(skipHiddenFiles: settings.skipHiddenFiles,
                  maxFileBytes: Int64(max(1, settings.maxFileSizeMB)) * 1024 * 1024,
                  excludeNames: Set(settings.excludePatterns))
    }

    public static let `default` = WalkOptions()

    public func excludes(_ name: String) -> Bool {
        excludeNames.contains(name.lowercased())
    }
}

/// Walks folders and yields indexable files, with the skip rules applied.
public enum FileWalker {
    public static func files(in folders: [URL],
                             options: WalkOptions = .default,
                             progress: ((Int) -> Void)? = nil) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        var walk: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if options.skipHiddenFiles { walk.insert(.skipsHiddenFiles) }
        for folder in folders {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
            guard let e = fm.enumerator(at: folder, includingPropertiesForKeys: keys,
                                        options: walk,
                                        errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in e {
                let name = url.lastPathComponent
                if name.hasSuffix(".icloud") { continue }                       // iCloud placeholder, not local
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    if options.excludes(name) { e.skipDescendants() }
                    continue
                }
                if !options.skipHiddenFiles && name.hasPrefix(".") {
                    // A hidden file the user asked to include is still only indexable if we know
                    // how to read it, which isSupported decides below.
                }
                if !TextExtract.isSupported(url) { continue }
                if let size = values?.fileSize, Int64(size) > options.maxFileBytes { continue }
                found.append(FSPath.canonical(url))
                if found.count % 500 == 0 { progress?(found.count) }
            }
        }
        return found
    }
}
