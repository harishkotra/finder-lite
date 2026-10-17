import Foundation

public struct ScanResult {
    /// Indexable files found in the folders.
    public let files: Int
    /// Of those, the ones that actually need (re)indexing: new, changed, or never seen.
    public let pending: Int
    public let bytes: Int64

    public init(files: Int, pending: Int, bytes: Int64) {
        self.files = files
        self.pending = pending
        self.bytes = bytes
    }
}

public struct IndexProgress {
    public var phase: String = "starting"
    public var filesTotal: Int = 0
    public var filesDone: Int = 0
    public var chunksDone: Int = 0
    public var filesSkipped: Int = 0
    public var currentPath: String = ""
    public var chunksPerSecond: Double = 0
    public var etaSeconds: Double? = nil
    public var finished: Bool = false

    public var fraction: Double {
        guard filesTotal > 0 else { return 0 }
        return min(1.0, Double(filesDone) / Double(filesTotal))
    }
}

/// Walks the chosen folders, embeds what changed, and stores it. Unchanged files are skipped by
/// mtime and size, which is what makes the second run fast.
public final class Indexer {
    private let store: IndexStore
    private let embedder: Embedder

    /// Used for the estimate before a machine has ever indexed anything. Measured runs overwrite it
    /// in the database, so the estimate sharpens after the first pass.
    public static let defaultFilesPerSecond: Double = 1.5

    /// Which files the walk is allowed to pick up. Defaults match the shipped behaviour, and the
    /// app sets it from the user's settings.
    public var options: WalkOptions = .default

    public init(store: IndexStore, embedder: Embedder) {
        self.store = store
        self.embedder = embedder
    }

    /// Counts the files a walk would find, and how many of them need work, without reading or
    /// embedding anything. Uses the same mtime and size comparison the real run uses, so the number
    /// the user is shown matches the number of files a run would touch.
    public static func plan(folders: [URL], store: IndexStore?, options: WalkOptions = .default) -> ScanResult {
        let known = store?.fileStates() ?? [:]
        var files = 0
        var pending = 0
        var bytes: Int64 = 0
        for url in FileWalker.files(in: folders, options: options) {
            files += 1
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = values.contentModificationDate, let size = values.fileSize else {
                pending += 1
                continue
            }
            bytes += Int64(size)
            let unchanged = known[url.path].map {
                abs($0.mtime - mtime.timeIntervalSince1970) < 0.5 && $0.size == Int64(size)
            } ?? false
            if !unchanged { pending += 1 }
        }
        return ScanResult(files: files, pending: pending, bytes: bytes)
    }

    /// What the user is about to be in for, in seconds, from the measured rate if we have one.
    public static func estimate(files: Int, filesPerSecond: Double) -> Double {
        guard files > 0 else { return 0 }
        return Double(files) / max(0.05, filesPerSecond)
    }

    /// - Parameter maxSeconds: stop cleanly after this long, the same way Pause does. Used by the
    ///   command line to time-box a run, and by the pause test.
    public func index(folders rawFolders: [URL],
                      maxSeconds: Double? = nil,
                      progress: @escaping (IndexProgress) -> Void,
                      isCancelled: () -> Bool = { false }) throws {
        // One canonical spelling per path, or the "files that disappeared" sweep below compares
        // /var against /private/var and quietly never cleans anything up.
        let folders = rawFolders.map { FSPath.canonical($0) }
        var p = IndexProgress(phase: "scanning folders")
        p.phase = "scanning folders"
        progress(p)

        let all = FileWalker.files(in: folders, options: options)
        let known = store.fileStates()

        // Anything previously indexed under these folders that is gone now gets dropped.
        let folderPrefixes = folders.map { $0.path.hasSuffix("/") ? $0.path : $0.path + "/" }
        var present = Set(all.map(\.path))
        for path in known.keys where folderPrefixes.contains(where: { path.hasPrefix($0) }) {
            if !present.contains(path) {
                try? store.deleteFile(path: path)
            }
        }
        present.removeAll()

        var todo: [URL] = []
        var skipped = 0
        for url in all {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = values.contentModificationDate, let size = values.fileSize else { continue }
            if let prev = known[url.path], abs(prev.mtime - mtime.timeIntervalSince1970) < 0.5, prev.size == Int64(size) {
                skipped += 1
                continue
            }
            todo.append(url)
        }

        p.phase = "indexing"
        p.filesTotal = todo.count
        p.filesSkipped = skipped
        progress(p)

        if todo.isEmpty {
            p.phase = "up to date"
            p.finished = true
            progress(p)
            return
        }

        let started = Date()
        var filesDone = 0
        var chunksDone = 0
        var pendingFlush = 0

        try store.begin()
        for url in todo {
            let overTime = maxSeconds.map { Date().timeIntervalSince(started) > $0 } ?? false
            if isCancelled() || overTime {
                try? store.commit()
                recordRate(filesDone: filesDone, elapsed: Date().timeIntervalSince(started))
                p.phase = "paused"
                p.filesDone = filesDone
                p.chunksDone = chunksDone
                progress(p)
                return
            }

            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970 ?? 0
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            let title = url.lastPathComponent

            guard let text = TextExtract.text(of: url) else {
                // Unreadable or binary: record it so we do not retry it every run.
                try store.upsertFile(path: url.path, mtime: mtime, size: size, chunkCount: 0)
                filesDone += 1
                continue
            }

            let pieces = Chunker.chunk(text)
            if pieces.isEmpty {
                try store.upsertFile(path: url.path, mtime: mtime, size: size, chunkCount: 0)
                filesDone += 1
                continue
            }

            var stored: [(offset: Int, text: String, vec: [Float])] = []
            var i = 0
            while i < pieces.count {
                let group = Array(pieces[i..<min(i + embedder.batchSeqs, pieces.count)])
                let inputs = group.map { embedder.prompt.document(title: title, text: $0.text) }
                let vectors = try embedder.embedMany(inputs)
                for (piece, vec) in zip(group, vectors) {
                    stored.append((offset: piece.offset, text: piece.text, vec: vec))
                }
                i += group.count
            }

            let fileId = try store.upsertFile(path: url.path, mtime: mtime, size: size, chunkCount: stored.count)
            try store.replaceChunks(fileId: fileId, chunks: stored)

            filesDone += 1
            chunksDone += stored.count
            pendingFlush += 1

            // Commit in batches so a long first run is not one giant transaction.
            if pendingFlush >= 25 {
                try store.commit()
                try store.begin()
                pendingFlush = 0
            }

            let elapsed = Date().timeIntervalSince(started)
            let rate = elapsed > 0 ? Double(chunksDone) / elapsed : 0
            var np = IndexProgress()
            np.phase = "indexing"
            np.filesTotal = todo.count
            np.filesDone = filesDone
            np.chunksDone = chunksDone
            np.filesSkipped = skipped
            np.currentPath = url.lastPathComponent
            np.chunksPerSecond = rate
            if filesDone > 0, rate > 0 {
                let avgChunks = Double(chunksDone) / Double(filesDone)
                let remainingChunks = avgChunks * Double(todo.count - filesDone)
                np.etaSeconds = remainingChunks / rate
            }
            progress(np)
        }
        try store.commit()

        var done = IndexProgress()
        done.phase = "done"
        done.filesTotal = todo.count
        done.filesDone = filesDone
        done.chunksDone = chunksDone
        done.filesSkipped = skipped
        done.finished = true
        let elapsed = Date().timeIntervalSince(started)
        done.chunksPerSecond = elapsed > 0 ? Double(chunksDone) / elapsed : 0
        progress(done)
        recordRate(filesDone: filesDone, elapsed: elapsed)
    }

    /// Remembers this machine's real throughput so the next estimate is honest rather than a guess.
    private func recordRate(filesDone: Int, elapsed: Double) {
        guard filesDone >= 20, elapsed > 0 else { return }
        try? store.recordMeta("files_per_second", String(format: "%.3f", Double(filesDone) / elapsed))
    }
}
