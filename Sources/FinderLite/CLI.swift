import Foundation
import FinderLiteCore

/// Everything the app can do, also reachable from a terminal. The CLI is how the whole pipeline is
/// verified without a GUI, and how you check the numbers on your own machine.
enum CLI {

    static func run(_ args: [String]) {
        let command = args[0]
        let rest = Array(args.dropFirst())
        do {
            switch command {
            case "download-model":  try downloadModel()
            case "index":           try index(rest)
            case "remove-folder":   try removeFolder(rest)
            case "search":          try search(rest)
            case "stats":           try stats()
            case "bench":           try bench(rest)
            case "selftest":        try selftest()
            case "smoke":           smoke()
            case "pausetest":       pausetest()
            case "help", "-h", "--help": printHelp()
            default:
                FileHandle.standardError.write(Data("unknown command: \(command)\n\n".utf8))
                printHelp()
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    // MARK: - Commands

    static func printHelp() {
        print("""
        finder-lite, local semantic file search for macOS

          finder-lite                     open the app
          finder-lite download-model      fetch the 295 MB text-only EmbeddingGemma 2 weights
          finder-lite index <folder>...   index folders (repeatable, incremental)
          finder-lite remove-folder <dir> stop indexing a folder and forget its files
          finder-lite search "query"      search the index from the terminal
          finder-lite stats               what is indexed, how big, which model dimension
          finder-lite bench <folder>      measure embedding throughput on your machine
          finder-lite selftest            verify the embedding pipeline against itself
          finder-lite smoke               drive the app's own state machine with no window
          finder-lite pausetest           prove that Pause actually stops a running index

        Options
          --dim N        vector dimension: 768, 512, 256 (default) or 128
          --limit N      number of search results (default 10)
          --files N      files to sample in bench (default 100)
          --stop-after N index for at most N seconds, then stop cleanly
          --cpu          run the encoder on the CPU instead of the GPU
        """)
    }

    static func downloadModel() throws {
        if case .installed(let url) = ModelDownloader.state() {
            print("already installed: \(url.path) (\(ModelSpec.humanSize))")
            return
        }
        print("downloading \(ModelSpec.displayName), \(ModelSpec.humanSize), \(ModelSpec.licence)")
        let downloader = ModelDownloader()
        var lastShown = -1
        let url = try downloader.downloadAndWait { fraction in
            let pct = Int(fraction * 100)
            if pct / 5 != lastShown / 5 {
                lastShown = pct
                FileHandle.standardError.write(Data("\r  \(pct)%".utf8))
            }
        }
        FileHandle.standardError.write(Data("\r".utf8))
        print("installed and verified: \(url.path)")
    }

    static func index(_ args: [String]) throws {
        let (opts, positional) = parse(args)
        guard !positional.isEmpty else {
            print("usage: finder-lite index <folder>... [--dim N] [--cpu]")
            exit(2)
        }
        let dim = Int(opts["dim"] ?? "256") ?? 256
        let embedder = try makeEmbedder(dim: dim, cpu: opts["cpu"] != nil)
        let store = try makeStore(dim: dim)
        let indexer = Indexer(store: store, embedder: embedder)
        let folders = positional.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for f in folders { try store.addFolder(f) }
        print("model: \(embedder.description)")

        // Say how much work this is before doing any of it.
        let plan = Indexer.plan(folders: folders, store: store)
        let storedRate = store.meta("files_per_second").flatMap(Double.init)
        let rate = storedRate ?? Indexer.defaultFilesPerSecond
        let estimate = Indexer.estimate(files: plan.pending, filesPerSecond: rate)
        let volume = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
        print("found: \(plan.files) indexable files, \(volume); \(plan.pending) need indexing")
        if plan.pending == 0 {
            print("estimated time: nothing to do")
        } else {
            print("estimated time: \(Duration.human(estimate)) at \(String(format: "%.2f", rate)) files/s"
                  + (storedRate == nil ? " (default rate, measured on the first run)" : " (measured on this machine)"))
        }
        if let stop = opts["stop-after"].flatMap(Double.init) {
            print("time boxed: will stop cleanly after \(Duration.human(stop))")
        }

        var lastLine = ""
        let progressLock = NSLock()
        try indexer.index(folders: folders,
                          maxSeconds: opts["stop-after"].flatMap(Double.init),
                          progress: { p in
            progressLock.lock(); defer { progressLock.unlock() }
            let line: String
            switch p.phase {
            case "scanning folders": line = "scanning folders..."
            case "up to date":       line = "already up to date, nothing changed"
            case "done":
                line = "done: \(p.filesDone) files, \(p.chunksDone) chunks, \(String(format: "%.1f", p.chunksPerSecond)) chunks/s"
            case "paused":
                line = "stopped cleanly after \(p.filesDone) files, \(p.chunksDone) chunks. Run index again to carry on."
            default:
                let eta = p.etaSeconds.map { "eta \(Duration.short($0))" } ?? "eta ..."
                line = String(format: "%d/%d files  %d chunks  %.1f chunks/s  %@  %@",
                              p.filesDone, p.filesTotal, p.chunksDone, p.chunksPerSecond, eta, p.currentPath)
            }
            if line != lastLine {
                lastLine = line
                FileHandle.standardError.write(Data("\r\u{1B}[K\(line)".utf8))
            }
        })
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        let s = store.stats()
        print("index: \(s.files) files, \(s.chunks) chunks, \(ByteCountFormatter.string(fromByteCount: s.dbBytes, countStyle: .file)) at \(store.path)")
    }

    /// Stops indexing a folder and drops what was indexed under it. Every other folder is left
    /// alone, and the files themselves are never touched: the index is a cache.
    static func removeFolder(_ args: [String]) throws {
        let (_, positional) = parse(args)
        guard let raw = positional.first else {
            print("usage: finder-lite remove-folder <folder>")
            exit(2)
        }
        let canonical = FSPath.canonical((raw as NSString).expandingTildeInPath)
        let store = try makeStore(dim: 256)
        let indexed = store.folders().map(\.path)
        guard indexed.contains(canonical) else {
            print("not indexed: \(canonical)")
            print("folders currently indexed:")
            if indexed.isEmpty { print("  (none)") }
            for path in indexed { print("  \(AppState.abbreviate(path))") }
            exit(3)
        }
        let before = store.stats()
        try store.removeFolder(canonical)
        let after = store.stats()
        print("removed:  \(AppState.abbreviate(canonical))")
        print("files:    \(before.files) -> \(after.files)")
        print("chunks:   \(before.chunks) -> \(after.chunks)")
        print("folders:  \(after.folders.count) still indexed")
        print("nothing on disk was touched")
    }

    static func search(_ args: [String]) throws {
        let (opts, positional) = parse(args)
        guard let query = positional.first else {
            print("usage: finder-lite search \"query\" [--limit N]")
            exit(2)
        }
        let dim = Int(opts["dim"] ?? "256") ?? 256
        let embedder = try makeEmbedder(dim: dim, cpu: opts["cpu"] != nil)
        let store = try makeStore(dim: dim)
        let engine = SearchEngine(store: store, embedder: embedder)
        let started = Date()
        engine.reload()
        let loadMs = Date().timeIntervalSince(started) * 1000
        let hits = try engine.search(query, limit: Int(opts["limit"] ?? "10") ?? 10)
        let totalMs = Date().timeIntervalSince(started) * 1000
        if hits.isEmpty { print("no matches (is anything indexed? try: finder-lite stats)") ; return }
        for (i, h) in hits.enumerated() {
            print(String(format: "%2d. %.3f  %@", i + 1, h.score, h.path))
            print("        \(h.snippet)")
        }
        FileHandle.standardError.write(Data(String(format: "  %d chunks loaded in %.0f ms, %d hits in %.0f ms total\n",
                                                   engine.chunkCount, loadMs, hits.count, totalMs).utf8))
    }

    static func stats() throws {
        let dim = 256
        let store = try makeStore(dim: dim)
        let s = store.stats()
        let size = ByteCountFormatter.string(fromByteCount: s.dbBytes, countStyle: .file)
        print("index:     \(store.path)")
        print("dimension: \(s.dim)")
        print("files:     \(s.files)")
        print("chunks:    \(s.chunks)")
        print("db size:   \(size)")
        if let d = s.lastIndexed { print("indexed:   \(d.formatted(date: .abbreviated, time: .shortened))") }
        print("folders:   \(s.folders.isEmpty ? "none" : s.folders.joined(separator: "\n           "))")
        switch ModelDownloader.state() {
        case .installed(let u): print("model:     \(u.path)")
        case .missing:          print("model:     not downloaded (finder-lite download-model)")
        case .corrupt(let why): print("model:     corrupt, \(why)")
        }
    }

    static func bench(_ args: [String]) throws {
        let (opts, positional) = parse(args)
        guard let folder = positional.first else {
            print("usage: finder-lite bench <folder> [--files N] [--dim N] [--cpu]")
            exit(2)
        }
        let dim = Int(opts["dim"] ?? "256") ?? 256
        let want = Int(opts["files"] ?? "100") ?? 100
        let embedder = try makeEmbedder(dim: dim, cpu: opts["cpu"] != nil)
        print("model: \(embedder.description)")

        let root = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
        let files = Array(FileWalker.files(in: [root]).prefix(want))
        guard !files.isEmpty else { print("no indexable files under \(folder)") ; return }

        var chunks: [(String, String)] = []
        for url in files {
            guard let text = TextExtract.text(of: url) else { continue }
            for c in Chunker.chunk(text) {
                chunks.append((url.lastPathComponent, c.text))
            }
        }
        print("files: \(files.count), chunks: \(chunks.count)")

        let started = Date()
        var done = 0
        var i = 0
        while i < chunks.count {
            let group = Array(chunks[i..<min(i + embedder.batchSeqs, chunks.count)])
            _ = try embedder.embedMany(group.map { TaskPrefix.document(title: $0.0, text: $0.1) })
            done += group.count
            i += group.count
            let elapsed = Date().timeIntervalSince(started)
            FileHandle.standardError.write(Data(String(format: "\r  %d/%d chunks  %.1f chunks/s", done, chunks.count, Double(done) / elapsed).utf8))
        }
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        let elapsed = Date().timeIntervalSince(started)
        let cps = Double(chunks.count) / elapsed
        let fps = Double(files.count) / elapsed
        print(String(format: "embedding: %.1f chunks/s, %.2f files/s", cps, fps))
        print(String(format: "projection: 1,000 files ~= %@, 10,000 files ~= %@",
                     format(seconds: 1000 / fps), format(seconds: 10_000 / fps)))
    }

    /// Proves the packed multi-sequence path and the one-at-a-time path agree, and that
    /// semantically close text beats unrelated text. No network, no external service.
    static func selftest() throws {
        let embedder = try makeEmbedder(dim: 256, cpu: false)
        print("model: \(embedder.description)")

        let samples = [
            "The deploy failed because the database migration had not been applied.",
            "My neighbour's dog barks at the postman every morning at seven.",
            "Retry the upload with exponential backoff when the API returns 429.",
        ]
        let singles = try samples.map { try embedder.embedOne(TaskPrefix.document(title: "t", text: $0)) }
        let before = embedder.packedCalls
        let packed = try embedder.embedMany(samples.map { TaskPrefix.document(title: "t", text: $0) })
        var maxDelta: Float = 0
        for (a, b) in zip(singles, packed) {
            var dot: Float = 0
            for i in 0..<min(a.count, b.count) { dot += a[i] * b[i] }
            maxDelta = max(maxDelta, abs(1 - dot))
        }
        let packedRan = embedder.packedCalls > before
        print(String(format: "single vs packed embeddings: max |1 - cosine| = %.6f  %@",
                     maxDelta, maxDelta < 0.001 ? "PASS" : "FAIL"))
        print("  packed path exercised: \(packedRan ? "yes" : "no") (a fallback would make this test vacuous)")
        guard maxDelta < 0.001, packedRan else { exit(1) }

        let q = try embedder.embedQuery("why did the deployment break")
        func cos(_ a: [Float], _ b: [Float]) -> Float {
            var d: Float = 0
            for i in 0..<min(a.count, b.count) { d += a[i] * b[i] }
            return d
        }
        let scores = singles.map { cos(q, $0) }
        for (i, s) in scores.enumerated() {
            print(String(format: "  score %.3f  %@", s, String(samples[i].prefix(58))))
        }
        let ok = scores[0] > scores[1] && scores[2] > scores[1]
        print("semantic ranking: \(ok ? "PASS" : "FAIL")")
        if !ok { exit(1) }
    }

    // MARK: - Helpers

    /// Drives the exact state machine the window uses, without a window. This is how the app's
    /// first-run logic stays testable from a terminal or CI, where no GUI session exists.
    static func smoke() {
        Task { @MainActor in
            let state = AppState()
            await state.bootstrap()
            try? await Task.sleep(nanoseconds: 4_000_000_000)   // let stats and indexing report back

            print("phase:     \(state.phase)")
            print("folders:   \(state.folders.isEmpty ? "none" : state.folders.joined(separator: ", "))")
            print("index:     \(state.statusLine)")
            print("model:     \(state.modelDescription.isEmpty ? "not loaded" : state.modelDescription)")
            print("indexing:  \(state.indexing)")

            guard state.phase == .ready else {
                print("\nThe app would open on the onboarding screen. That is correct for a fresh install.")
                Engine.shared.shutdown()
                exit(state.phase == .needsModel || state.phase == .needsFolders ? 0 : 1)
            }

            state.query = "how do I write a changelog humans will read"
            state.runSearch()
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            print("\nsearch:    \"\(state.query)\"")
            print("results:   \(state.hits.count) in \(Int(state.searchMilliseconds)) ms")
            for hit in state.hits.prefix(3) {
                print(String(format: "  %.3f  %@", hit.score, hit.fileName))
            }
            let passed = !state.hits.isEmpty
            print("\napp state machine: \(passed ? "PASS" : "FAIL")")
            Engine.shared.shutdown()
            exit(passed ? 0 : 1)
        }
        dispatchMain()
    }

    /// Proves that Pause stops a run that is already in flight. The bug this guards against is
    /// subtle: setting the cancel flag through the same serial queue the index occupies means the
    /// write queues up behind the run it is meant to stop, so Pause only lands once indexing has
    /// already finished, while the UI happily says "paused".
    static func pausetest() {
        guard case .installed = ModelDownloader.state() else {
            print("model not installed. run: finder-lite download-model")
            exit(3)
        }

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var paused = false
            private var done = 0
            private var total = 0
            func record(_ p: IndexProgress) {
                lock.lock(); defer { lock.unlock() }
                paused = true; done = p.filesDone; total = p.filesTotal
            }
            var snapshot: (paused: Bool, done: Int, total: Int) {
                lock.lock(); defer { lock.unlock() }
                return (paused, done, total)
            }
        }

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("finderlite-pausetest", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var written = 0
        for i in 0..<200 {
            let body = "Document \(i).\n\n"
                + String(repeating: "The quick brown fox jumps over the lazy dog near the riverbank. ", count: 30)
            if (try? body.write(to: root.appendingPathComponent("doc-\(i).md"),
                                atomically: true, encoding: .utf8)) != nil { written += 1 }
        }
        print("corpus: \(written) files written, \(Indexer.plan(folders: [root], store: nil).files) indexable")
        print("indexing for 8 seconds, then pressing Pause the way the button does")

        let box = Box()
        let finished = DispatchSemaphore(value: 0)
        var engineError: String?
        Engine.shared.index(folders: [root], progress: { p in
            if p.phase == "paused" { box.record(p) }
        }, done: { error in
            if let error { engineError = "\(error)" }
            finished.signal()
        })

        Thread.sleep(forTimeInterval: 8)
        Engine.shared.requestCancel()
        let outcome = finished.wait(timeout: .now() + 120)
        let seen = box.snapshot

        print("indexer returned:      \(outcome == .success ? "yes" : "no, timed out")")
        print("reported paused phase: \(seen.paused ? "yes" : "no")")
        print("files indexed:         \(seen.done) of \(seen.total)")
        if let error = engineError { print("engine error:          \(error)") }

        try? IndexStore(path: Paths.indexFile.path, dim: 256).removeFolder(root.path)
        try? FileManager.default.removeItem(at: root)

        let passed = outcome == .success && seen.paused && seen.done > 0 && seen.done < seen.total
        print("\npause stops a running index: \(passed ? "PASS" : "FAIL")")
        Engine.shared.shutdown()
        exit(passed ? 0 : 1)
    }

    static func parse(_ args: [String]) -> (opts: [String: String], positional: [String]) {
        var opts: [String: String] = [:]
        var positional: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    opts[key] = args[i + 1]
                    i += 2
                } else {
                    opts[key] = "true"
                    i += 1
                }
            } else {
                positional.append(a)
                i += 1
            }
        }
        return (opts, positional)
    }

    static func makeEmbedder(dim: Int, cpu: Bool) throws -> Embedder {
        guard case .installed(let url) = ModelDownloader.state() else {
            print("model not installed. run: finder-lite download-model")
            exit(3)
        }
        return try Embedder(modelPath: url.path, dim: dim, useGPU: !cpu)
    }

    static func makeStore(dim: Int) throws -> IndexStore {
        let store = try IndexStore(path: Paths.indexFile.path, dim: dim)
        if let stored = store.meta("dim"), let d = Int(stored), d != dim {
            print("index was built at \(d)d, refusing to mix dimensions. delete \(Paths.indexFile.path) or pass --dim \(d)")
            exit(4)
        }
        return store
    }

    static func format(seconds: Double) -> String { Duration.short(seconds) }
}
