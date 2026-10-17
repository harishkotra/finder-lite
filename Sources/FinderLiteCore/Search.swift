import Foundation
import Accelerate

public struct SearchHit: Identifiable {
    public let id: String
    public let path: String
    public let fileName: String
    public let score: Float
    public let snippet: String
    public var url: URL { URL(fileURLWithPath: path) }
}

/// Brute-force cosine search over every stored chunk, using Accelerate for the dot products.
///
/// At 256d, 100k chunks is 100 MB of vectors and a query is a few tens of milliseconds on an M2.
/// That is deliberately simple: no ANN index, no second database, one SQLite file.
public final class SearchEngine {
    private let store: IndexStore
    private let embedder: Embedder

    private var matrix: [Float] = []          // n * dim, rows are unit vectors
    private var rows: [IndexStore.StoredChunk] = []
    private var n: Int = 0
    public private(set) var loadedAt: Date?

    public init(store: IndexStore, embedder: Embedder) {
        self.store = store
        self.embedder = embedder
    }

    public var chunkCount: Int { n }

    public func reload() {
        let chunks = store.loadAllChunks()
        rows = chunks
        n = chunks.count
        let dim = store.dim
        matrix = [Float](repeating: 0, count: n * dim)
        matrix.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            for (i, c) in chunks.enumerated() {
                c.vec.withUnsafeBufferPointer { src in
                    if let s = src.baseAddress {
                        (base + i * dim).update(from: s, count: min(dim, src.count))
                    }
                }
            }
        }
        loadedAt = Date()
    }

    public func search(_ query: String, limit: Int = 20) throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if n == 0 || matrix.isEmpty { reload() }
        guard n > 0 else { return [] }

        let q = try embedder.embedQuery(trimmed)
        let dim = store.dim
        guard q.count == dim else { return [] }

        var scores = [Float](repeating: 0, count: n)
        matrix.withUnsafeBufferPointer { m in
            q.withUnsafeBufferPointer { qp in
                guard let mb = m.baseAddress, let qb = qp.baseAddress else { return }
                for i in 0..<n {
                    var dot: Float = 0
                    vDSP_dotpr(mb + i * dim, 1, qb, 1, &dot, vDSP_Length(dim))
                    scores[i] = dot
                }
            }
        }

        // Small, explicit filename boost: users still expect typing a file name to find that file.
        let words = trimmed.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        if !words.isEmpty {
            for i in 0..<n {
                let name = (rows[i].filePath as NSString).lastPathComponent.lowercased()
                let matched = words.filter { name.contains($0) }.count
                if matched > 0 { scores[i] += 0.04 * Float(matched) }
            }
        }

        // Best chunk per file, then the top files.
        var best: [String: Int] = [:]
        for i in 0..<n {
            if let existing = best[rows[i].filePath] {
                if scores[i] > scores[existing] { best[rows[i].filePath] = i }
            } else {
                best[rows[i].filePath] = i
            }
        }

        let ranked = best.values.sorted { scores[$0] > scores[$1] }.prefix(limit)
        return ranked.map { i in
            let row = rows[i]
            return SearchHit(id: "\(row.filePath)#\(row.offset)",
                             path: row.filePath,
                             fileName: (row.filePath as NSString).lastPathComponent,
                             score: scores[i],
                             snippet: Self.snippet(from: row.text, query: trimmed))
        }
    }

    /// Shows the part of the passage that best overlaps the query, so the result reads like an answer.
    static func snippet(from text: String, query: String, width: Int = 220) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > width else { return flat }
        let words = query.lowercased().split(separator: " ").map(String.init).filter { $0.count > 2 }
        let lower = flat.lowercased()
        var pivot = flat.startIndex
        for w in words {
            if let r = lower.range(of: w) {
                pivot = r.lowerBound
                break
            }
        }
        let half = width / 2
        let start = flat.index(pivot, offsetBy: -min(half, flat.distance(from: flat.startIndex, to: pivot)),
                               limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(start, offsetBy: width, limitedBy: flat.endIndex) ?? flat.endIndex
        var out = String(flat[start..<end]).trimmingCharacters(in: .whitespaces)
        if start != flat.startIndex { out = "..." + out }
        if end != flat.endIndex { out += "..." }
        return out
    }
}
