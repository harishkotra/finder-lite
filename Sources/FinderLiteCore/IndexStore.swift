import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct IndexedFolder: Identifiable, Hashable {
    public let id: Int64
    public let path: String
}

public struct IndexStats {
    public var files: Int = 0
    public var chunks: Int = 0
    public var dim: Int = 0
    public var dbBytes: Int64 = 0
    public var lastIndexed: Date?
    public var folders: [String] = []
}

/// One SQLite file holds everything: folders, file state for incremental runs, chunk text and vectors.
/// Vectors are stored as Float32 blobs, truncated to the configured dimension.
public final class IndexStore {
    private var db: OpaquePointer?
    public let dim: Int
    public let path: String

    public init(path: String, dim: Int) throws {
        self.path = path
        self.dim = dim
        if sqlite3_open(path, &db) != SQLITE_OK {
            throw StoreError.open(String(cString: sqlite3_errmsg(db)))
        }
        // Two Finder Lite processes can share this file: the app in the menu bar and a command in a
        // terminal. Without a busy timeout, the second one fails instantly with SQLITE_BUSY instead
        // of waiting its turn.
        sqlite3_busy_timeout(db, 10_000)
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
        try exec("PRAGMA foreign_keys=ON;")
        try migrate()
        try recordMeta("dim", String(dim))
    }

    deinit { sqlite3_close(db) }

    public enum StoreError: Error, CustomStringConvertible {
        case open(String), exec(String), prepare(String)
        public var description: String {
            switch self {
            case .open(let m): return "sqlite open failed: \(m)"
            case .exec(let m): return "sqlite exec failed: \(m)"
            case .prepare(let m): return "sqlite prepare failed: \(m)"
            }
        }
    }

    // MARK: - Schema

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS folders (id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL);
        CREATE TABLE IF NOT EXISTS files (
            id INTEGER PRIMARY KEY,
            path TEXT UNIQUE NOT NULL,
            mtime REAL NOT NULL,
            size INTEGER NOT NULL,
            chunks INTEGER NOT NULL DEFAULT 0,
            indexed_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY,
            file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
            ord INTEGER NOT NULL,
            offset INTEGER NOT NULL,
            text TEXT NOT NULL,
            vec BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_chunks_file ON chunks(file_id);
        """)
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw StoreError.exec(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    // MARK: - Meta

    public func recordMeta(_ k: String, _ v: String) throws {
        let stmt = try prepare("INSERT INTO meta(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, k, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, v, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    public func meta(_ k: String) -> String? {
        guard let stmt = try? prepare("SELECT v FROM meta WHERE k=?;") else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, k, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    // MARK: - Folders

    @discardableResult
    public func addFolder(_ url: URL) throws -> Int64 {
        let stmt = try prepare("INSERT OR IGNORE INTO folders(path) VALUES(?);")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, FSPath.canonical(url.path), -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
        return Int64(sqlite3_last_insert_rowid(db))
    }

    public func removeFolder(_ path: String) throws {
        let canonical = FSPath.canonical(path)
        let escaped = canonical.replacingOccurrences(of: "'", with: "''")
        try exec("DELETE FROM chunks WHERE file_id IN (SELECT id FROM files WHERE path LIKE '\(escaped)/%');")
        try exec("DELETE FROM files WHERE path LIKE '\(escaped)/%';")
        let stmt = try prepare("DELETE FROM folders WHERE path=?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, canonical, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    public func folders() -> [IndexedFolder] {
        guard let stmt = try? prepare("SELECT id, path FROM folders ORDER BY path;") else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [IndexedFolder] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let p = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            out.append(IndexedFolder(id: id, path: p))
        }
        return out
    }

    // MARK: - File state (for incremental runs)

    public struct FileState { public let id: Int64; public let mtime: Double; public let size: Int64 }

    public func fileStates() -> [String: FileState] {
        guard let stmt = try? prepare("SELECT id, path, mtime, size FROM files;") else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: FileState] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let p = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            out[p] = FileState(id: id, mtime: sqlite3_column_double(stmt, 2), size: sqlite3_column_int64(stmt, 3))
        }
        return out
    }

    public func begin() throws { try exec("BEGIN IMMEDIATE;") }
    public func commit() throws { try exec("COMMIT;") }

    @discardableResult
    public func upsertFile(path: String, mtime: Double, size: Int64, chunkCount: Int) throws -> Int64 {
        let stmt = try prepare("""
        INSERT INTO files(path, mtime, size, chunks, indexed_at) VALUES(?,?,?,?,?)
        ON CONFLICT(path) DO UPDATE SET mtime=excluded.mtime, size=excluded.size,
                                        chunks=excluded.chunks, indexed_at=excluded.indexed_at;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, mtime)
        sqlite3_bind_int64(stmt, 3, size)
        sqlite3_bind_int(stmt, 4, Int32(chunkCount))
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
        // After an ON CONFLICT DO UPDATE, last_insert_rowid() is stale and would point at some
        // earlier row. Always resolve the id by path, or chunks land on the wrong file.
        if let known = fileIdCache[path] { return known }
        if let id = fileId(for: path) { return id }
        let id = Int64(sqlite3_last_insert_rowid(db))
        fileIdCache[path] = id
        return id
    }

    private var fileIdCache: [String: Int64] = [:]

    /// Drops every file and vector but keeps the folder list, so the next run rebuilds the same
    /// scope from scratch. This is what "Clear index" does, and what switching model dimension needs.
    public func clearFiles() throws {
        try exec("DELETE FROM chunks;")
        try exec("DELETE FROM files;")
        try exec("DELETE FROM meta WHERE k='files_per_second';")
        fileIdCache.removeAll()
    }

    public func fileId(for path: String) -> Int64? {
        if let c = fileIdCache[path] { return c }
        guard let stmt = try? prepare("SELECT id FROM files WHERE path=?;") else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        fileIdCache[path] = id
        return id
    }

    public func deleteFile(path: String) throws {
        let stmt = try prepare("DELETE FROM files WHERE path=?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
        fileIdCache[path] = nil
    }

    // MARK: - Chunks

    public func replaceChunks(fileId: Int64, chunks: [(offset: Int, text: String, vec: [Float])]) throws {
        let del = try prepare("DELETE FROM chunks WHERE file_id=?;")
        sqlite3_bind_int64(del, 1, fileId)
        sqlite3_step(del)
        sqlite3_finalize(del)

        guard !chunks.isEmpty else { return }
        let ins = try prepare("INSERT INTO chunks(file_id, ord, offset, text, vec) VALUES(?,?,?,?,?);")
        defer { sqlite3_finalize(ins) }
        for (i, c) in chunks.enumerated() {
            sqlite3_reset(ins)
            sqlite3_bind_int64(ins, 1, fileId)
            sqlite3_bind_int(ins, 2, Int32(i))
            sqlite3_bind_int(ins, 3, Int32(c.offset))
            sqlite3_bind_text(ins, 4, c.text, -1, SQLITE_TRANSIENT)
            c.vec.withUnsafeBufferPointer { buf in
                _ = sqlite3_bind_blob(ins, 5, buf.baseAddress, Int32(buf.count * 4), SQLITE_TRANSIENT)
            }
            sqlite3_step(ins)
        }
    }

    public struct StoredChunk {
        public let filePath: String
        public let offset: Int
        public let text: String
        public let vec: [Float]
    }

    /// Loads every chunk into memory. At 256d this is about 1 KB of vector per chunk.
    public func loadAllChunks() -> [StoredChunk] {
        guard let stmt = try? prepare("""
        SELECT f.path, c.offset, c.text, c.vec FROM chunks c JOIN files f ON f.id = c.file_id;
        """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [StoredChunk] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let p = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let off = Int(sqlite3_column_int(stmt, 1))
            let t = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            var vec = [Float](repeating: 0, count: dim)
            if let blob = sqlite3_column_blob(stmt, 3) {
                let n = Int(sqlite3_column_bytes(stmt, 3)) / 4
                let count = min(n, dim)
                vec.withUnsafeMutableBytes { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: blob, count: count * 4))
                }
            }
            out.append(StoredChunk(filePath: p, offset: off, text: t, vec: vec))
        }
        return out
    }

    // MARK: - Stats

    public func stats() -> IndexStats {
        var s = IndexStats()
        s.dim = dim
        if let stmt = try? prepare("SELECT COUNT(*) FROM files;") {
            if sqlite3_step(stmt) == SQLITE_ROW { s.files = Int(sqlite3_column_int64(stmt, 0)) }
            sqlite3_finalize(stmt)
        }
        if let stmt = try? prepare("SELECT COUNT(*) FROM chunks;") {
            if sqlite3_step(stmt) == SQLITE_ROW { s.chunks = Int(sqlite3_column_int64(stmt, 0)) }
            sqlite3_finalize(stmt)
        }
        if let stmt = try? prepare("SELECT MAX(indexed_at) FROM files;") {
            if sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                s.lastIndexed = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        s.folders = folders().map(\.path)
        s.dbBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
        return s
    }
}
