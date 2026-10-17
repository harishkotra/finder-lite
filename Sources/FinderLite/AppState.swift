import AppKit
import Foundation
import FinderLiteCore
import ServiceManagement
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

    /// The previous run's crash, if it left one. Shown on the first screen so a user who cannot find
    /// a crash report can still tell us what happened.
    var previousCrash: String? { CrashTrace.previousCrash }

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

    /// AppSettings are the single source of truth for the model, the search scope and how the app
    /// behaves. They are persisted on every change, so the CLI sees the same thing immediately.
    @Published var settings: AppSettings = .default

    /// Non-nil when the global shortcut could not be registered, which is worth telling the user
    /// rather than silently not working.
    @Published var hotKeyProblem: String?

    /// Called when the global shortcut fires. Set by the app to bring the window forward.
    var onHotKey: (() -> Void)?
    private var hotKeyManager: HotKeyManager?

    /// A folder waiting on the user's confirmation before its indexed rows are dropped.
    @Published var pendingRemoval: String?

    private var downloader: ModelDownloader?

    init() {
        settings = SettingsStore.load()
        Engine.shared.apply(settings)
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        CrashTrace.step("bootstrap: engine.apply")
        Engine.shared.apply(settings)
        CrashTrace.step("bootstrap: open the index")
        Engine.shared.openStoreOnly()
        CrashTrace.step("bootstrap: read the folder list")
        folders = Engine.shared.folderPaths()
        CrashTrace.step("bootstrap: work out the phase")
        refreshPhase()
        CrashTrace.note("phase \(phase), model \(modelState.isInstalled ? "installed" : "missing"), folders \(folders.count)")
        switch modelState {
        case .installed:
            CrashTrace.step("bootstrap: describe the model")
            Engine.shared.modelDescription { d in
                Task { @MainActor in self.modelDescription = d }
            }
            CrashTrace.step("bootstrap: read the counts")
            refreshStats()
            CrashTrace.step("bootstrap: estimate the work")
            refreshEstimate()
            if !folders.isEmpty {
                CrashTrace.step("bootstrap: start indexing")
                startIndexing()
            }
        case .missing, .corrupt:
            break
        }
        CrashTrace.step("bootstrap: set the dock icon behaviour")
        applyAppearance()
        CrashTrace.step("bootstrap: register the shortcut")
        registerHotKey()
        CrashTrace.step("bootstrap: done")
        CrashTrace.startupFinished()
    }

    var activeModel: EmbeddingModel { ModelRegistry.active(settings) }

    var modelState: ModelState {
        ModelDownloader.state(for: activeModel, customPath: settings.customModelPath)
    }

    func refreshPhase() {
        switch modelState {
        case .installed: phase = folders.isEmpty ? .needsFolders : .ready
        case .missing, .corrupt: phase = .needsModel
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

    // MARK: - AppSettings

    /// One place where a settings change is sanitised, saved, pushed into the engine, and reflected
    /// in the UI. Anything that changes the model or the dimension invalidates the loaded index, so
    /// those also refresh the counts.
    func update(_ mutate: (inout AppSettings) -> Void) {
        var next = settings
        mutate(&next)
        next = next.sanitised()
        let before = settings
        // A no-op change must not republish or rewrite the settings file: the menu bar extra
        // reports its state through this same path on every graph update, and a write back into
        // `settings` there re-enters SwiftUI mid-update.
        guard next != before else { return }
        settings = next
        SettingsStore.save(next)
        Engine.shared.apply(next)

        if before.modelID != next.modelID || before.customModelPath != next.customModelPath {
            // A different model means a different index file and a different vector space, so the
            // counts and the estimate both belong to the new one.
            refreshPhase()
            refreshStats()
            refreshEstimate()
            modelDescription = ""
            if case .installed = modelState {
                Engine.shared.modelDescription { d in
                    Task { @MainActor in self.modelDescription = d }
                }
            }
        } else if before.dim != next.dim || before.skipHiddenFiles != next.skipHiddenFiles
                    || before.maxFileSizeMB != next.maxFileSizeMB
                    || before.excludePatterns != next.excludePatterns {
            refreshEstimate()
        }
        if before.showDockIcon != next.showDockIcon { applyAppearance() }
        if before.launchAtLogin != next.launchAtLogin { applyLaunchAtLogin(next.launchAtLogin) }
        if before.hotkey != next.hotkey || before.hotkeyEnabled != next.hotkeyEnabled { registerHotKey() }
    }

    /// Registers the shortcut system-wide. Failure is reported rather than swallowed: the usual
    /// cause is another app already owning the combination.
    func registerHotKey() {
        hotKeyManager?.unregister()
        hotKeyManager = nil
        hotKeyProblem = nil
        // Carbon registers against the application event target, which only exists in the GUI build.
        guard NSApp != nil else { return }
        guard settings.hotkeyEnabled else { return }
        guard let spec = HotKeySpec.parse(settings.hotkey) else {
            hotKeyProblem = "\"\(settings.hotkey)\" is not a shortcut I can use. Try cmd+shift+space."
            return
        }
        let manager = HotKeyManager { [weak self] in
            Task { @MainActor in self?.onHotKey?() }
        }
        CrashTrace.step("hotkey: install the handler and register \(spec.display)")
        hotKeyProblem = manager.register(spec)
        hotKeyManager = manager
        CrashTrace.note("hotkey: \(hotKeyProblem ?? "registered")")
    }

    func applyAppearance() {
        // NSApp is nil when the same code runs in the command line build, where there is no GUI to
        // change. The headless smoke test drives this path on purpose.
        guard let app = NSApp else { return }
        app.setActivationPolicy(settings.showDockIcon ? .regular : .accessory)
        CrashTrace.note("appearance: activation policy \(settings.showDockIcon ? "regular" : "accessory")")
    }

    /// SMAppService is the supported way to be a login item on modern macOS. It can refuse an app
    /// that is not signed or not in /Applications, and when it refuses, the setting goes back to
    /// off rather than claiming to be on.
    private func applyLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            var s = settings
            s.launchAtLogin = false
            settings = s
            SettingsStore.save(s)
            errorMessage = "Could not \(on ? "add" : "remove") the login item: \(error.localizedDescription). Moving Finder Lite to /Applications usually fixes this."
        }
    }

    // MARK: - Model

    func downloadModel() {
        let model = activeModel
        let downloader = ModelDownloader(model: model, customPath: settings.customModelPath)
        self.downloader = downloader
        phase = .downloading
        downloadProgress = 0
        CrashTrace.step("download: start \(model.displayName) from \(model.downloadURL?.host ?? "no url")")
        var lastMilestone = -1
        downloader.download(progress: { fraction in
            let milestone = Int(fraction * 10)
            if milestone != lastMilestone {
                lastMilestone = milestone
                CrashTrace.note("download: \(milestone * 10)%")
            }
            Task { @MainActor in self.downloadProgress = fraction }
        }, completion: { result in
            Task { @MainActor in
                switch result {
                case .success:
                    CrashTrace.note("download: finished and verified")
                    self.refreshPhase()
                    Engine.shared.modelDescription { d in
                        Task { @MainActor in self.modelDescription = d }
                    }
                    self.refreshStats()
                    self.refreshEstimate()
                case .failure(let error):
                    CrashTrace.note("download: failed \(error)")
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
            refreshPhase()
            refreshEstimate()
        }
    }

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
        try? IndexStore(path: Engine.shared.indexURL.path, dim: settings.dim).removeFolder(path)
        Engine.shared.reloadIndex()
        refreshStats()
        refreshEstimate()
    }

    /// Empties the current model's index without touching the folder list.
    func clearIndex() {
        guard !indexing else { return }
        Engine.shared.clearIndex { error in
            Task { @MainActor in
                if let error { self.errorMessage = "Could not clear the index: \(error)" }
                self.paused = false
                self.refreshStats()
                self.refreshEstimate()
            }
        }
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
        Engine.shared.search(query: q, limit: settings.resultsPerSearch) { result in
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

    /// A one line summary for the menu bar item.
    var menuBarSummary: String {
        guard let s = stats else { return "Nothing indexed yet" }
        if indexing { return "Indexing, \(s.files.formatted()) files so far" }
        if paused { return "Indexing paused at \(s.files.formatted()) files" }
        return "\(s.files.formatted()) files searchable"
    }
}
