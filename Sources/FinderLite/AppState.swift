import AppKit
import Foundation
import FinderLiteCore
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Phase { case needsModel, downloading, needsFolders, ready }

    /// What the user is about to be in for, worked out from a folder walk plus this machine's
    /// measured throughput (or a conservative default before the first run). `pending` is the point:
    /// after the first pass there is nothing to do, and the app should say nothing rather than
    /// re-announcing the whole folder every launch.
    struct IndexEstimate {
        let files: Int
        let pending: Int
        let seconds: Double
        let measured: Bool
        var isHeavy: Bool { seconds > 60 }
        var isUpToDate: Bool { pending == 0 }
    }

    @Published var phase: Phase = .needsModel
    @Published var downloadProgress: Double = 0
    @Published var folders: [String] = []
    @Published var query: String = ""
    @Published var hits: [SearchHit] = []
    @Published var searching = false
    @Published var searchMilliseconds: Double = 0
    @Published var stats: IndexStats?
    @Published var progress: IndexProgress?
    @Published var indexing = false
    @Published var paused = false
    @Published var pauseRequested = false
    @Published var estimate: IndexEstimate?
    @Published var errorMessage: String?
    @Published var modelDescription = ""
    @Published var hasSearched = false

    private let downloader = ModelDownloader()

    func bootstrap() async {
        Engine.shared.openStoreOnly()
        folders = Engine.shared.folderPaths()
        switch ModelDownloader.state() {
        case .installed:
            phase = folders.isEmpty ? .needsFolders : .ready
            Engine.shared.modelDescription { d in
                Task { @MainActor in self.modelDescription = d }
            }
            refreshStats()
            refreshEstimate()
            if !folders.isEmpty { startIndexing() }
        case .missing, .corrupt:
            phase = .needsModel
        }
    }

    /// Walks the chosen folders and works out how long a first pass would take, so the app can say
    /// so before the user starts, rather than after.
    func refreshEstimate() {
        let urls = folders.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { estimate = nil; return }
        Engine.shared.scan(folders: urls) { result, rate, measured in
            Task { @MainActor in
                self.estimate = IndexEstimate(
                    files: result.files,
                    pending: result.pending,
                    seconds: Indexer.estimate(files: result.pending, filesPerSecond: rate),
                    measured: measured)
            }
        }
    }

    // MARK: - Model

    func downloadModel() {
        phase = .downloading
        downloadProgress = 0
        downloader.download(progress: { fraction in
            Task { @MainActor in self.downloadProgress = fraction }
        }, completion: { result in
            Task { @MainActor in
                switch result {
                case .success:
                    self.phase = self.folders.isEmpty ? .needsFolders : .ready
                    Engine.shared.modelDescription { d in
                        Task { @MainActor in self.modelDescription = d }
                    }
                case .failure(let error):
                    self.errorMessage = "Download failed: \(error)"
                    self.phase = .needsModel
                }
            }
        })
    }

    // MARK: - Folders

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Index these"
        panel.message = "Pick folders to make searchable. You can add more later."
        if panel.runModal() == .OK {
            let chosen = panel.urls.map(\.path)
            folders = Array(Set(folders + chosen)).sorted()
            if case .installed = ModelDownloader.state(), phase == .needsFolders { phase = .ready }
            refreshEstimate()
        }
    }

    /// A folder waiting on the user's confirmation before its indexed rows are dropped.
    @Published var pendingRemoval: String?

    func askToRemoveFolder(_ path: String) { pendingRemoval = path }

    func cancelRemoval() { pendingRemoval = nil }

    /// Drops one folder's files and vectors. Every other folder is untouched and the files stay on
    /// disk: the index is a cache, so adding the folder again rebuilds it from scratch.
    func removeFolder(_ path: String) {
        pendingRemoval = nil
        // A run in flight would keep writing rows for a folder that is no longer in the list, so let
        // it finish or pause first. The UI disables the menu for the same reason.
        guard !indexing else { return }
        folders.removeAll { $0 == path }
        try? IndexStore(path: Paths.indexFile.path, dim: 256).removeFolder(path)
        Engine.shared.reloadIndex()
        refreshStats()
        refreshEstimate()
    }

    /// The home prefix shortened to a tilde, which is how the user thinks about their own paths.
    /// Nonisolated because the CLI formats paths too, and this touches nothing shared.
    nonisolated static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: - Indexing

    func startIndexing() {
        guard !indexing else { return }
        indexing = true
        paused = false
        pauseRequested = false
        errorMessage = nil
        let urls = folders.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { indexing = false; return }

        Engine.shared.index(folders: urls, progress: { p in
            Task { @MainActor in
                self.progress = p
                if p.phase == "paused" {
                    // The run really stopped: the indexer commits and reports this phase.
                    self.indexing = false
                    self.pauseRequested = false
                    self.paused = true
                    self.refreshStats()
                    self.refreshEstimate()
                }
                if p.finished {
                    self.indexing = false
                    self.paused = false
                    self.pauseRequested = false
                    self.refreshStats()
                    self.refreshEstimate()
                }
            }
        }, done: { error in
            Task { @MainActor in
                self.indexing = false
                self.pauseRequested = false
                if let error { self.errorMessage = "Indexing stopped: \(error)" }
                self.refreshStats()
            }
        })
    }

    /// Asks the running pass to stop at the next file boundary. The button reflects the request
    /// immediately, but `paused` only becomes true when the indexer confirms it has stopped.
    func pauseIndexing() {
        guard indexing, !pauseRequested else { return }
        pauseRequested = true
        Engine.shared.requestCancel()
    }

    func refreshStats() {
        Engine.shared.stats { s in
            Task { @MainActor in self.stats = s }
        }
    }

    // MARK: - Search

    func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { hits = []; hasSearched = false; return }
        searching = true
        hasSearched = true
        let started = Date()
        Engine.shared.search(query: q, limit: 30) { result in
            Task { @MainActor in
                self.searching = false
                self.searchMilliseconds = Date().timeIntervalSince(started) * 1000
                switch result {
                case .success(let h): self.hits = h
                case .failure(let e): self.errorMessage = "Search failed: \(e)"; self.hits = []
                }
            }
        }
    }

    func open(_ hit: SearchHit) {
        NSWorkspace.shared.open(hit.url)
    }

    func reveal(_ hit: SearchHit) {
        NSWorkspace.shared.activateFileViewerSelecting([hit.url])
    }

    var statusLine: String {
        guard let s = stats else { return "no index yet" }
        let size = ByteCountFormatter.string(fromByteCount: s.dbBytes, countStyle: .file)
        return "\(s.files.formatted()) files, \(s.chunks.formatted()) chunks, \(s.dim)d, \(size)"
    }
}
