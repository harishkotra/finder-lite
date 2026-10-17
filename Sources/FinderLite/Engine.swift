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
    private var cancelRequested = false

    var dim: Int = 256

    private func prepareLocked() throws {
        guard case .installed(let modelURL) = ModelDownloader.state() else {
            throw NSError(domain: "FinderLite", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "model not downloaded yet"])
        }
        if store == nil {
            store = try IndexStore(path: Paths.indexFile.path, dim: dim)
        }
        if embedder == nil {
            embedder = try Embedder(modelPath: modelURL.path, dim: dim, useGPU: true)
        }
        if searcher == nil, let s = store, let e = embedder {
            searcher = SearchEngine(store: s, embedder: e)
        }
    }

    func modelDescription(_ done: @escaping (String) -> Void) {
        queue.async {
            try? self.prepareLocked()
            done(self.embedder?.description ?? "model not loaded")
        }
    }

    func stats(_ done: @escaping (IndexStats?) -> Void) {
        queue.async {
            try? self.prepareLocked()
            done(self.store?.stats())
        }
    }

    func requestCancel() {
        queue.async { self.cancelRequested = true }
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
        queue.sync { paths = self.store?.folders().map(\.path) ?? [] }
        return paths
    }

    /// Opens the store without loading the model, for the folder list on first run.
    func openStoreOnly() {
        queue.async {
            if self.store == nil {
                self.store = try? IndexStore(path: Paths.indexFile.path, dim: self.dim)
            }
        }
    }
}
