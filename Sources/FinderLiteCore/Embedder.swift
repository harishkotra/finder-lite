import Foundation
import llama

/// llama.cpp is chatty by default (it dumps every tensor on load). Keep warnings and errors,
/// drop the rest, so the CLI output and the app's console stay readable.
private func finderLiteLogCallback(_ level: ggml_log_level, _ text: UnsafePointer<CChar>?, _ userData: UnsafeMutableRawPointer?) {
    guard level == GGML_LOG_LEVEL_WARN || level == GGML_LOG_LEVEL_ERROR, let text else { return }
    let message = String(cString: text)
    // Expected and harmless: llama.cpp forces every token to be an output when a model is used
    // for embeddings. It says so once per encode call, which would otherwise flood the console.
    if message.contains("embeddings required but some input tokens were not marked as outputs") { return }
    FileHandle.standardError.write(Data(message.utf8))
}

public enum EmbedderError: Error, CustomStringConvertible {
    case modelMissing(String)
    case modelLoadFailed(String)
    case contextFailed
    case encodeFailed(Int32)
    case noEmbedding

    public var description: String {
        switch self {
        case .modelMissing(let p): return "Model file not found at \(p)"
        case .modelLoadFailed(let p): return "llama.cpp could not load \(p)"
        case .contextFailed: return "llama.cpp could not create a context"
        case .encodeFailed(let rc): return "llama.cpp encode returned \(rc)"
        case .noEmbedding: return "llama.cpp returned no embedding for the sequence"
        }
    }
}

/// Thin, honest wrapper over llama.cpp for EmbeddingGemma 2.
///
/// Notes that cost real debugging time:
/// - This model uses the *encoder* path (`llama_encode`), not `llama_decode`.
/// - The encoder asserts `n_ubatch >= n_tokens`, so every call must fit inside the ubatch.
///   We cap a chunk at `maxTokens` and size the context from that.
/// - Output is 768d natively; Matryoshka truncation to 256d is near-lossless and shrinks the
///   index 3x. We truncate, then re-normalise, exactly as the model card instructs.
public final class Embedder {
    private let model: OpaquePointer
    private let ctx: OpaquePointer
    private let vocab: OpaquePointer
    private let isEncoder: Bool

    public let spec: EmbeddingModel
    /// The instruction format this model was trained with. It travels with the model because the
    /// vectors in the index were produced with it.
    public let prompt: PromptFormat
    public let nativeDim: Int
    public let dim: Int
    public let maxTokens: Int
    public let batchSeqs: Int

    /// Counters so a test can prove which path actually ran. A comparison that silently falls back
    /// to one implementation is a test that cannot fail.
    public private(set) var packedCalls = 0
    public private(set) var singleCalls = 0

    /// - Parameters:
    ///   - spec: which model this is, which decides pooling, prompt format and context limit.
    ///   - dim: how many dimensions to store. Defaults to the model's recommendation. Truncation is
    ///     only safe where the model was trained for it, which is what `recommendedDim` records.
    ///   - batchSeqs: how many chunks share one encode call (one sequence each).
    public init(spec: EmbeddingModel,
                modelPath: String,
                dim: Int? = nil,
                batchSeqs: Int = 8,
                useGPU: Bool = true,
                threads: Int = 4) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw EmbedderError.modelMissing(modelPath)
        }

        // Install the log filter before the backend comes up: llama_backend_init() initialises
        // Metal and would otherwise print its device banner straight to stderr.
        llama_log_set(finderLiteLogCallback, nil)
        llama_backend_init()

        var mp = llama_model_default_params()
        mp.n_gpu_layers = useGPU ? -1 : 0   // negative means all layers on the GPU

        guard let model = llama_model_load_from_file(modelPath, mp) else {
            throw EmbedderError.modelLoadFailed(modelPath)
        }
        self.model = model
        self.spec = spec
        self.prompt = spec.prompt
        self.isEncoder = llama_model_has_encoder(model)
        // n_embd is the hidden width; the usable embedding is the projected output. Getting this
        // wrong silently returns a truncated vector, so read the output width.
        let outputWidth = Int(llama_model_n_embd_out(model))
        self.nativeDim = outputWidth
        let requested = dim ?? (spec.recommendedDim > 0 ? spec.recommendedDim : outputWidth)
        self.dim = min(requested, outputWidth)
        self.maxTokens = max(64, spec.contextTokens)
        self.batchSeqs = max(1, batchSeqs)

        guard let vocab = llama_model_get_vocab(model) else { throw EmbedderError.modelLoadFailed(modelPath) }
        self.vocab = vocab

        var cp = llama_context_default_params()
        let window = UInt32(maxTokens * self.batchSeqs)
        cp.n_ctx = window
        cp.n_batch = window
        cp.n_ubatch = window            // must cover every token in one call
        cp.n_seq_max = UInt32(self.batchSeqs)
        cp.n_threads = Int32(threads)
        cp.n_threads_batch = Int32(threads)
        cp.pooling_type = spec.pooling == .cls ? LLAMA_POOLING_TYPE_CLS : LLAMA_POOLING_TYPE_MEAN
        cp.embeddings = true

        guard let ctx = llama_init_from_model(model, cp) else {
            llama_model_free(model)
            throw EmbedderError.contextFailed
        }
        self.ctx = ctx
    }

    deinit {
        llama_free(ctx)
        llama_model_free(model)
        // Deliberately no llama_backend_free() here. ggml keeps a process-wide Metal device
        // registry with C++ static destructors; freeing the backend first makes those destructors
        // run against an already-freed device and abort during process exit. Short-lived processes
        // do not need the backend torn down, the OS reclaims it.
    }

    public var description: String {
        "\(spec.displayName) | \(nativeDim)d native -> \(dim)d stored | \(spec.pooling.rawValue) pooled | batch \(batchSeqs)"
    }

    // MARK: - Public API

    public func embedQuery(_ query: String) throws -> [Float] {
        try embedOne(prompt.query(query))
    }

    public func embedDocument(title: String, text: String) throws -> [Float] {
        try embedOne(prompt.document(title: title, text: text))
    }

    /// Embeds one text as a single sequence. Returns a unit-length vector truncated to `dim`.
    ///
    /// Uses `llama_batch_init` rather than `llama_batch_get_one`. The latter returns a batch that
    /// points at the caller's token array, and Swift only guarantees that pointer for the duration
    /// of that one call, so under optimisation the batch can dangle before the encode reads it.
    /// The heap-allocated batch owns its memory and cannot.
    public func embedOne(_ text: String) throws -> [Float] {
        let toks = fitTokens(text)
        guard !toks.isEmpty else { throw EmbedderError.noEmbedding }
        singleCalls += 1

        var batch = llama_batch_init(Int32(toks.count), 0, 1)
        defer { llama_batch_free(batch) }
        for (i, tok) in toks.enumerated() {
            batch.token[i] = tok
            batch.pos[i] = Int32(i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = 0
            batch.logits[i] = 0
        }
        batch.n_tokens = Int32(toks.count)

        let rc = isEncoder ? llama_encode(ctx, batch) : llama_decode(ctx, batch)
        guard rc == 0 else { throw EmbedderError.encodeFailed(rc) }
        guard let ptr = llama_get_embeddings_seq(ctx, 0) else { throw EmbedderError.noEmbedding }
        return finish(ptr)
    }

    /// Embeds many texts, packing `batchSeqs` sequences into each encode call.
    /// Falls back to one-at-a-time if a packed call fails, so an odd input can never lose a file.
    public func embedMany(_ texts: [String]) throws -> [[Float]] {
        var out: [[Float]] = []
        out.reserveCapacity(texts.count)

        var i = 0
        while i < texts.count {
            let group = Array(texts[i..<min(i + batchSeqs, texts.count)])
            if group.count == 1 {
                out.append(try embedOne(group[0]))
            } else if let packed = try? embedPacked(group), packed.count == group.count {
                out.append(contentsOf: packed)
            } else {
                for t in group { out.append(try embedOne(t)) }
            }
            i += group.count
        }
        return out
    }

    // MARK: - Internals

    private func embedPacked(_ texts: [String]) throws -> [[Float]] {
        var flat: [llama_token] = []
        var lengths: [Int] = []
        for t in texts {
            let toks = fitTokens(t)
            guard !toks.isEmpty else { return [] }
            flat.append(contentsOf: toks)
            lengths.append(toks.count)
        }
        guard !flat.isEmpty, flat.count <= maxTokens * batchSeqs else { return [] }

        var batch = llama_batch_init(Int32(flat.count), 0, Int32(texts.count))
        defer { llama_batch_free(batch) }

        var idx = 0
        for (seq, len) in lengths.enumerated() {
            for pos in 0..<len {
                batch.token[idx] = flat[idx]
                batch.pos[idx] = Int32(pos)
                batch.n_seq_id[idx] = 1
                batch.seq_id[idx]![0] = Int32(seq)
                batch.logits[idx] = 0
                idx += 1
            }
        }
        batch.n_tokens = Int32(flat.count)

        let rc = isEncoder ? llama_encode(ctx, batch) : llama_decode(ctx, batch)
        guard rc == 0 else { return [] }
        packedCalls += 1

        var out: [[Float]] = []
        for seq in 0..<texts.count {
            guard let ptr = llama_get_embeddings_seq(ctx, Int32(seq)) else { return [] }
            out.append(finish(ptr))
        }
        return out
    }

    private func finish(_ ptr: UnsafeMutablePointer<Float>) -> [Float] {
        var v = Array(UnsafeBufferPointer(start: ptr, count: nativeDim))
        if dim < nativeDim { v = Array(v[0..<dim]) }
        var norm: Float = 0
        for x in v { norm += x * x }
        norm = sqrt(norm)
        if norm > 0 { for i in v.indices { v[i] /= norm } }
        return v
    }

    /// Tokenizes, shrinking the text until it fits the encoder's window.
    private func fitTokens(_ text: String) -> [llama_token] {
        var candidate = text
        for _ in 0..<10 {
            var buf = [llama_token](repeating: 0, count: maxTokens + 4)
            let n = llama_tokenize(vocab, candidate, Int32(candidate.utf8.count),
                                   &buf, Int32(buf.count), true, false)
            if n > 0 { return Array(buf[0..<Int(n)]) }
            if n == 0 { return [] }
            // n < 0: the buffer was too small (or overflow). Shrink and retry.
            let keep = max(64, Int(Double(candidate.count) * 0.7))
            if keep >= candidate.count { break }
            candidate = String(candidate.prefix(keep))
        }
        return []
    }
}
