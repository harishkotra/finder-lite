import AppKit
import Foundation
import FinderLiteCore
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Phase { case needsModel, downloading, needsFolders, ready }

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
            if !folders.isEmpty { startIndexing() }
        case .missing, .corrupt:
            phase = .needsModel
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
        }
    }

    func removeFolder(_ path: String) {
        folders.removeAll { $0 == path }
        try? IndexStore(path: Paths.indexFile.path, dim: 256).removeFolder(path)
        Engine.shared.reloadIndex()
        refreshStats()
    }

    // MARK: - Indexing

    func startIndexing() {
        guard !indexing else { return }
        indexing = true
        paused = false
        errorMessage = nil
        let urls = folders.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { indexing = false; return }

        Engine.shared.index(folders: urls, progress: { p in
            Task { @MainActor in
                self.progress = p
                if p.finished { self.indexing = false; self.refreshStats() }
            }
        }, done: { error in
            Task { @MainActor in
                self.indexing = false
                if let error { self.errorMessage = "Indexing stopped: \(error)" }
                self.refreshStats()
            }
        })
    }

    func pauseIndexing() {
        Engine.shared.requestCancel()
        paused = true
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
