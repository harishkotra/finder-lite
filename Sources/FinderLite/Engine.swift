import Foundation
import FinderLiteCore

/// Owns the model, the index and the search engine, and funnels every heavy call through one
/// serial queue. Nothing else in the app touches llama.cpp or SQLite directly.
final class Engine {
    static let shared = Engine()

    private let queue = DispatchQueue(label: "xyz.dailybuild.finderlite.engine")
    private var store: IndexStore?
    private var embedder: Embedder?
    private var searcher: SearchEngine?

    /// Cancellation must be settable while `index` is running, and `index` occupies the serial
    /// queue for its whole duration. Setting this through the queue was a bug: the write would sit
    /// behind the run it was meant to stop, so Pause only took effect once indexing had finished.
    private let cancelLock = NSLock()
    private var _cancelRequested = false
    private var cancelRequested: Bool {
        get { cancelLock.lock(); defer { cancelLock.unlock() }; return _cancelRequested }
        set { cancelLock.lock(); _cancelRequested = newValue; cancelLock.unlock() }
    }

    /// The settings live behind their own lock for the same reason as cancellation: the UI reads
    /// them constantly, including while a long index is running, and must never block on the queue.
    private let settingsLock = NSLock()
    private var _settings = AppSettings.default
    var settings: AppSettings {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _settings }
        set { settingsLock.lock(); _settings = newValue; settingsLock.unlock() }
    }

    /// The model and the dimension decide which index file is open and how wide a vector is, so a
    /// change to either has to throw away the loaded store, model and search index and rebuild them
    /// on the next call.
    func apply(_ new: AppSettings) {
        let old = settings
        settings = new
        if old.modelID != new.modelID || old.customModelPath != new.customModelPath || old.dim != new.dim {
            queue.async {
                self.searcher = nil
                self.embedder = nil
                self.store = nil
            }
        }
    }

    var activeModel: EmbeddingModel {
        ModelRegistry.active(settings)
    }

    var indexURL: URL {
        Paths.indexFile(for: activeModel.id)
    }

    private func prepareLocked() throws {
        let settings = self.settings
        let model = ModelRegistry.active(settings)
        let modelURL = ModelRegistry.fileURL(for: model, customPath: settings.customModelPath)
        guard case .installed(let installed) = ModelDownloader.state(for: model, customPath: settings.customModelPath) else {
            throw NSError(domain: "FinderLite", code: 1,
                          userInfo: [NSLocalizedDescriptionKey:
                            "\(model.displayName) is not downloaded yet"])
        }
        if store == nil {
            store = try IndexStore(path: Paths.indexFile(for: model.id).path, dim: settings.dim)
        }
        if embedder == nil {
            // A custom GGUF has no recommended dimension, so the model's own output width wins and
            // the setting is ignored rather than silently truncating a vector.
            let dim = model.isCustom ? nil : settings.dim
            embedder = try Embedder(spec: model, modelPath: installed.path, dim: dim, useGPU: true)
        }
        if searcher == nil, let s = store, let e = embedder {
            searcher = SearchEngine(store: s, embedder: e)
        }
        _ = modelURL
    }

    func modelDescription(_ done: @escaping (String) -> Void) {
        queue.async {
            try? self.prepareLocked()
            done(self.embedder?.description ?? "model not loaded")
        }
    }

    func stats(_ done: @escaping (IndexStats?) -> Void) {
        queue.async {
            // Stats must work before the model is downloaded, since the folder list on first run
            // needs to know what is already indexed.
            if self.store == nil {
                self.store = try? IndexStore(path: self.indexURL.path, dim: self.settings.dim)
            }
            done(self.store?.stats())
        }
    }

    func requestCancel() {
        cancelRequested = true      // lock protected, deliberately not routed through the queue
    }

    /// Counts what a folder walk would find, without embedding anything. Cheap enough to run
    /// whenever the folder list changes, which is what lets the UI warn before indexing starts.
    func scan(folders: [URL], done: @escaping (ScanResult, Double, Bool) -> Void) {
        let options = WalkOptions(settings: settings)
        queue.async {
            if self.store == nil {
                self.store = try? IndexStore(path: self.indexURL.path, dim: self.settings.dim)
            }
            let result = Indexer.plan(folders: folders, store: self.store, options: options)
            let stored = self.store?.meta("files_per_second").flatMap(Double.init)
            done(result, stored ?? Indexer.defaultFilesPerSecond, stored != nil)
        }
    }

    func index(folders: [URL],
               progress: @escaping (IndexProgress) -> Void,
               done: @escaping (Error?) -> Void) {
        queue.async {
            do {
                try self.prepareLocked()
                self.cancelRequested = false
                guard let store = self.store, let embedder = self.embedder else {
                    throw NSError(domain: "FinderLite", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
                }
                for f in folders { try store.addFolder(f) }
                let indexer = Indexer(store: store, embedder: embedder)
                indexer.options = WalkOptions(settings: self.settings)
                try indexer.index(folders: folders,
                                  progress: progress,
                                  isCancelled: { self.cancelRequested })
                self.searcher?.reload()
                done(nil)
            } catch {
                done(error)
            }
        }
    }

    func search(query: String, limit: Int, done: @escaping (Result<[SearchHit], Error>) -> Void) {
        queue.async {
            do {
                try self.prepareLocked()
                guard let searcher = self.searcher else {
                    throw NSError(domain: "FinderLite", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "search engine not ready"])
                }
                if searcher.loadedAt == nil { searcher.reload() }
                done(.success(try searcher.search(query, limit: limit)))
            } catch {
                done(.failure(error))
            }
        }
    }

    func reloadIndex() {
        queue.async { self.searcher?.reload() }
    }

    /// Releases the model and the context. ggml asserts that its Metal device has zero references
    /// when the process tears down, so anything still holding a model at exit aborts on quit.
    /// Call this before the app terminates and before the CLI calls exit().
    func shutdown() {
        queue.sync {
            self.searcher = nil
            self.embedder = nil
            self.store = nil
        }
    }

    func folderPaths() -> [String] {
        var paths: [String] = []
        queue.sync {
            if self.store == nil {
                self.store = try? IndexStore(path: self.indexURL.path, dim: self.settings.dim)
            }
            paths = self.store?.folders().map(\.path) ?? []
        }
        return paths
    }

    /// Opens the store without loading the model, for the folder list on first run.
    func openStoreOnly() {
        queue.async {
            if self.store == nil {
                self.store = try? IndexStore(path: self.indexURL.path, dim: self.settings.dim)
            }
        }
    }

    /// Throws away every file and vector in the current model's index. The folders stay listed, so
    /// the next run rebuilds the same scope from scratch.
    func clearIndex(_ done: @escaping (Error?) -> Void) {
        queue.async {
            do {
                if self.store == nil {
                    self.store = try? IndexStore(path: self.indexURL.path, dim: self.settings.dim)
                }
                guard let store = self.store else {
                    throw NSError(domain: "FinderLite", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "no index to clear"])
                }
                try store.clearFiles()
                self.searcher?.reload()
                done(nil)
            } catch {
                done(error)
            }
        }
    }
}
