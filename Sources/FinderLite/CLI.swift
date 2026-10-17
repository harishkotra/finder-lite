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
            case "models":          try models()
            case "settings":        try settings(rest)
            case "clear-index":     try clearIndex()
            case "hotkeytest":      hotkeytest(rest)
            case "index":           try index(rest)
            case "remove-folder":   try removeFolder(rest)
            case "search":          try search(rest)
            case "stats":           try stats()
            case "bench":           try bench(rest)
            case "selftest":        try selftest()
            case "smoke":           smoke()
            case "pausetest":       pausetest()
            case "trace":           trace(rest)
            case "crashtest":       crashtest()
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

    /// Prints the previous run's log and this one, so a hung run can be read after the fact.
    static func trace(_ args: [String]) {
        let lines = args.contains("--all") ? 400 : 30
        if let crash = CrashTrace.previousCrash {
            print("previous run: \(crash)")
        } else {
            print("previous run: no crash and no stall recorded")
        }
        for (label, url) in [("previous run", CrashTrace.previousFileURL),
                             ("this run", CrashTrace.fileURL)] {
            print("\n\(label) log: \(url.path)")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                print("  (nothing)")
                continue
            }
            for line in text.split(separator: "\n").suffix(lines) {
                print("  \(line)")
            }
        }
    }

    /// Segfaults on purpose, so the crash trace can be verified rather than assumed. Run it, then
    /// run `trace`: the crash line and the step it happened in must both be there.
    static func crashtest() {
        CrashTrace.step("crashtest: about to die on purpose")
        print("deliberately crashing now; run 'finder-lite trace' afterwards to see what was recorded")
        fflush(stdout)
        let null = UnsafeMutableRawPointer(bitPattern: 0x1)
        null!.storeBytes(of: UInt8(1), as: UInt8.self)
    }

    static func printHelp() {
        print("""
        finder-lite, local semantic file search for macOS

          finder-lite                     open the app
          finder-lite download-model      fetch the weights for the selected model
          finder-lite models              list the models and what is installed
          finder-lite settings            show settings; "settings set <key> <value>" to change one
          finder-lite clear-index         forget every indexed file, keep the folder list
          finder-lite hotkeytest [spec]   check a global shortcut parses (and --register to try it)
          finder-lite index <folder>...   index folders (repeatable, incremental)
          finder-lite remove-folder <dir> stop indexing a folder and forget its files
          finder-lite search "query"      search the index from the terminal
          finder-lite stats               what is indexed, how big, which model dimension
          finder-lite bench <folder>      measure embedding throughput on your machine
          finder-lite selftest            verify the embedding pipeline against itself
          finder-lite smoke               drive the app's own state machine with no window
          finder-lite pausetest           prove that Pause actually stops a running index
          finder-lite trace               the launch log, and the crash the last run left
          finder-lite crashtest           die on purpose, to verify the crash trace works

        Options
          --dim N        vector dimension: 768, 512, 256 (default) or 128
          --limit N      number of search results (default 10)
          --files N      files to sample in bench (default 100)
          --stop-after N index for at most N seconds, then stop cleanly
          --cpu          run the encoder on the CPU instead of the GPU
        """)
    }

    static func downloadModel() throws {
        let settings = SettingsStore.load()
        let model = ModelRegistry.active(settings)
        if case .installed(let url) = ModelDownloader.state(for: model, customPath: settings.customModelPath) {
            print("already installed: \(url.path) (\(model.humanSize))")
            return
        }
        guard model.downloadURL != nil else {
            print("\(model.displayName) is a file you supply, so there is nothing to download.")
            print("point at it with: finder-lite settings set custom-model /path/to/model.gguf")
            exit(2)
        }
        print("downloading \(model.displayName), \(model.humanSize), \(model.licence)")
        let downloader = ModelDownloader(model: model, customPath: settings.customModelPath)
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
        let dim = Int(opts["dim"] ?? "") ?? SettingsStore.load().dim
        let embedder = try makeEmbedder(dim: dim, cpu: opts["cpu"] != nil)
        let store = try makeStore(dim: dim)
        let indexer = Indexer(store: store, embedder: embedder)
        let folders = positional.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for f in folders { try store.addFolder(f) }
        print("model: \(embedder.description)")

        // The same walk rules the app uses. Passing them here matters: otherwise the command line
        // quietly indexes hidden files and node_modules that the settings say to skip.
        let walk = WalkOptions(settings: SettingsStore.load())
        indexer.options = walk

        // Say how much work this is before doing any of it.
        let plan = Indexer.plan(folders: folders, store: store, options: walk)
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
        let dim = Int(opts["dim"] ?? "") ?? SettingsStore.load().dim
        let embedder = try makeEmbedder(dim: dim, cpu: opts["cpu"] != nil)
        let store = try makeStore(dim: dim)
        let engine = SearchEngine(store: store, embedder: embedder)
        let started = Date()
        engine.reload()
        let loadMs = Date().timeIntervalSince(started) * 1000
        let hits = try engine.search(query, limit: Int(opts["limit"] ?? "") ?? SettingsStore.load().resultsPerSearch)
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
        switch ModelDownloader.state(for: ModelRegistry.active(SettingsStore.load())) {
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
        let dim = Int(opts["dim"] ?? "") ?? SettingsStore.load().dim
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
            _ = try embedder.embedMany(group.map { embedder.prompt.document(title: $0.0, text: $0.1) })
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
        let singles = try samples.map { try embedder.embedOne(embedder.prompt.document(title: "t", text: $0)) }
        let before = embedder.packedCalls
        let packed = try embedder.embedMany(samples.map { embedder.prompt.document(title: "t", text: $0) })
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
        let model = ModelRegistry.active(SettingsStore.load())
        guard case .installed = ModelDownloader.state(for: model, customPath: SettingsStore.load().customModelPath) else {
            print("\(model.displayName) is not installed. run: finder-lite download-model")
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

        try? IndexStore(path: Engine.shared.indexURL.path, dim: 256).removeFolder(root.path)
        try? FileManager.default.removeItem(at: root)

        let passed = outcome == .success && seen.paused && seen.done > 0 && seen.done < seen.total
        print("\npause stops a running index: \(passed ? "PASS" : "FAIL")")
        Engine.shared.shutdown()
        exit(passed ? 0 : 1)
    }

    /// Lists every model the app can embed with, where each stands on this machine, and how it was
    /// checked. The verification line is the honest part: it says what was actually run.
    static func models() throws {
        let settings = SettingsStore.load()
        let active = ModelRegistry.active(settings)
        print("active: \(active.displayName)")
        print("index:  \(AppState.abbreviate(Paths.indexFile(for: active.id).path))")
        print()
        for m in ModelRegistry.builtIn {
            let state = ModelDownloader.state(for: m)
            let mark = m.id == active.id ? "*" : " "
            print("\(mark) \(m.id)")
            print("    \(m.displayName), \(m.humanSize), \(m.nativeDim)d native, \(m.pooling.rawValue) pooled")
            print("    licence: \(m.licence)")
            print("    \(state.isInstalled ? "installed" : "not downloaded")")
            print("    checked: \(m.verification)")
        }
        if !settings.customModelPath.isEmpty {
            let custom = EmbeddingModel.custom(path: settings.customModelPath)
            let state = ModelDownloader.state(for: custom, customPath: settings.customModelPath)
            print("\(settings.modelID == EmbeddingModel.customID ? "*" : " ") custom")
            print("    \(AppState.abbreviate(settings.customModelPath)) (\(custom.humanSize))")
            print("    \(state.isInstalled ? "present" : "missing"), dimension read at load time")
        }
        print()
        print("switch with: finder-lite settings set model <id>")
    }

    static func settings(_ args: [String]) throws {
        var s = SettingsStore.load()
        if args.first == "set" {
            guard args.count >= 3 else {
                print("usage: finder-lite settings set <key> <value>")
                printSettingsKeys()
                exit(2)
            }
            let key = args[1]
            let value = args[2]
            let flag = ["on", "true", "1", "yes"].contains(value.lowercased())
            switch key {
            case "model":          s.modelID = value
            case "custom-model":
                s.customModelPath = (value as NSString).expandingTildeInPath
                s.modelID = EmbeddingModel.customID
            case "dim":            s.dim = Int(value) ?? s.dim
            case "results":        s.resultsPerSearch = Int(value) ?? s.resultsPerSearch
            case "skip-hidden":    s.skipHiddenFiles = flag
            case "max-file-mb":    s.maxFileSizeMB = Int(value) ?? s.maxFileSizeMB
            case "excludes":       s.excludePatterns = value.split(separator: ",").map(String.init)
            case "hotkey":         s.hotkey = value
            case "hotkey-enabled": s.hotkeyEnabled = flag
            case "launch-at-login": s.launchAtLogin = flag
            case "menu-bar":       s.showInMenuBar = flag
            case "dock-icon":      s.showDockIcon = flag
            default:
                print("unknown key: \(key)")
                printSettingsKeys()
                exit(2)
            }
            guard SettingsStore.save(s) else {
                print("could not write \(SettingsStore.file.path)")
                exit(5)
            }
            print("saved \(SettingsStore.file.path)")
            print()
        }
        printSettings(s)
    }

    static func printSettingsKeys() {
        print("keys: model, custom-model, dim, results, skip-hidden, max-file-mb, excludes,")
        print("      hotkey, hotkey-enabled, launch-at-login, menu-bar, dock-icon")
    }

    static func printSettings(_ s: AppSettings) {
        let model = ModelRegistry.active(s)
        print("file:           \(AppState.abbreviate(SettingsStore.file.path))")
        print("model:          \(s.modelID)  (\(model.displayName))")
        if !s.customModelPath.isEmpty { print("custom model:   \(AppState.abbreviate(s.customModelPath))") }
        print("dim:            \(s.dim)")
        print("results:        \(s.resultsPerSearch)")
        print("skip hidden:    \(s.skipHiddenFiles)")
        print("max file size:  \(s.maxFileSizeMB) MB")
        print("excludes:       \(s.excludePatterns.count) names, e.g. \(s.excludePatterns.prefix(5).joined(separator: ", "))")
        print("hotkey:         \(s.hotkey)\(s.hotkeyEnabled ? "" : "  (off)")")
        print("launch at login:\(s.launchAtLogin ? " on" : " off")")
        print("menu bar icon:  \(s.showInMenuBar ? "on" : "off")")
        print("dock icon:      \(s.showDockIcon ? "on" : "off")")
    }

    static func clearIndex() throws {
        let settings = SettingsStore.load()
        let model = ModelRegistry.active(settings)
        let path = Paths.indexFile(for: model.id)
        let store = try IndexStore(path: path.path, dim: settings.dim)
        let before = store.stats()
        try store.clearFiles()
        let after = store.stats()
        print("cleared: \(AppState.abbreviate(path.path))")
        print("files:   \(before.files) -> \(after.files)")
        print("chunks:  \(before.chunks) -> \(after.chunks)")
        print("folders kept: \(after.folders.count)")
        print("the files themselves were not touched")
    }

    /// The shortcut parser is pure, so it can be checked without a window. Registration is a
    /// different matter: it needs a window server connection, so it only runs with --register.
    static func hotkeytest(_ args: [String]) {
        let wantRegister = args.contains("--register")
        let specs = args.filter { !$0.hasPrefix("--") }
        // Deliberately built with appends rather than `toTry = [literal]`, or the ternary version of
        // the same thing. Both miscompiled in the optimised build: the six element literal came back
        // with a count of 17, the loop walked into garbage and the release binary segfaulted with no
        // output at all. A `let` literal of the same strings is fine, and appends are fine. The debug
        // build never reproduced it, which is the whole argument for testing the release binary.
        var toTry: [String] = specs
        if toTry.isEmpty {
            toTry.append("cmd+shift+space")
            toTry.append("Shift+Cmd+Space")
            toTry.append("⌘⇧space")
            toTry.append("cmd space")
            toTry.append("ctrl+opt+f")
            toTry.append("cmd+shift+/")
        }
        var rejected: [String] = []
        for text in toTry {
            if let spec = HotKeySpec.parse(text) {
                print("parsed:   \(text)  ->  \(spec.display)   glyphs \(spec.symbols)   keyCode \(spec.keyCode) modifiers \(spec.modifiers)")
            } else {
                print("rejected: \(text)  (a shortcut needs one key and at least one modifier)")
                rejected.append(text)
            }
        }
        // A bare key or a modifier with no key must never be accepted: either would swallow typing
        // everywhere on the system.
        let mustReject = ["space", "cmd", "cmd+shift", "shift+", "", "cmd+cmd"]
        for text in mustReject where HotKeySpec.parse(text) != nil {
            print("rejected: \(text) was accepted but should not have been")
            rejected.append(text)
        }

        if wantRegister {
            let spec = HotKeySpec.parse(specs.first ?? "cmd+shift+space")
            if let spec {
                let manager = HotKeyManager {}
                if let problem = manager.register(spec) {
                    print("register: \(spec.display) failed: \(problem)")
                } else {
                    print("register: \(spec.display) was accepted by the window server, and released again")
                    manager.unregister()
                }
            }
        } else {
            print("registration not attempted (pass --register to try it)")
        }

        let passed = rejected.isEmpty
        print("\nshortcut parsing: \(passed ? "PASS" : "FAIL")")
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
        let settings = SettingsStore.load()
        let model = ModelRegistry.active(settings)
        guard let url = ModelDownloader.state(for: model, customPath: settings.customModelPath).installedURL else {
            print("\(model.displayName) is not installed. run: finder-lite download-model")
            exit(3)
        }
        // A custom GGUF has no recommended dimension, so let the model's own width decide.
        return try Embedder(spec: model, modelPath: url.path, dim: model.isCustom ? nil : dim, useGPU: !cpu)
    }

    static func makeStore(dim: Int) throws -> IndexStore {
        let settings = SettingsStore.load()
        let model = ModelRegistry.active(settings)
        let path = Paths.indexFile(for: model.id)
        let store = try IndexStore(path: path.path, dim: dim)
        if let stored = store.meta("dim"), let d = Int(stored), d != dim {
            print("index was built at \(d)d, refusing to mix dimensions. delete \(path.path) or pass --dim \(d)")
            exit(4)
        }
        return store
    }

    static func format(seconds: Double) -> String { Duration.short(seconds) }
}
