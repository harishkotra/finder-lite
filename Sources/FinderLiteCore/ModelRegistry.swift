import Foundation

/// How a model wants its text wrapped before embedding.
///
/// This is not cosmetic. Each of these models was trained with a specific instruction in front of
/// the query and sometimes in front of the document, and using the wrong one measurably hurts
/// ranking. Because the vectors in the index were produced with one model's format, the format has
/// to travel with the model rather than be a global constant.
public struct PromptFormat: Equatable, Hashable, Sendable {
    public var documentTemplate: String      // {title} and {text} are substituted
    public var queryTemplate: String         // {query} is substituted

    public init(documentTemplate: String, queryTemplate: String) {
        self.documentTemplate = documentTemplate
        self.queryTemplate = queryTemplate
    }

    public func document(title: String, text: String) -> String {
        documentTemplate
            .replacingOccurrences(of: "{title}", with: title)
            .replacingOccurrences(of: "{text}", with: text)
    }

    public func query(_ q: String) -> String {
        queryTemplate.replacingOccurrences(of: "{query}", with: q)
    }

    /// EmbeddingGemma 2: short task prefixes on both sides.
    public static let embeddingGemma2 = PromptFormat(
        documentTemplate: "title: {title} | text: {text}",
        queryTemplate: "task: search result | query: {query}")

    /// BGE: the query carries an instruction, the document does not.
    public static let bge = PromptFormat(
        documentTemplate: "{text}",
        queryTemplate: "Represent this sentence for searching relevant passages: {query}")

    /// Nomic: a bare prefix on both sides.
    public static let nomic = PromptFormat(
        documentTemplate: "search_document: {text}",
        queryTemplate: "search_query: {query}")

    /// For a model we know nothing about: wrap nothing, and say so in the UI.
    public static let plain = PromptFormat(documentTemplate: "{text}", queryTemplate: "{query}")
}

public enum Pooling: String, Codable, Sendable {
    case mean
    case cls
}

/// One embedding model the app can use.
public struct EmbeddingModel: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let fileName: String
    public let downloadURL: URL?
    public let byteSize: Int64
    public let sha256: String?
    public let licence: String
    /// What the model actually outputs.
    public let nativeDim: Int
    /// What we store by default. Smaller than native only where the model supports truncation.
    public let recommendedDim: Int
    public let pooling: Pooling
    public let prompt: PromptFormat
    public let contextTokens: Int
    /// How this model was checked, or that it was not.
    public let verification: String

    public var humanSize: String { ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file) }
    public var isCustom: Bool { id == EmbeddingModel.customID }

    public static let customID = "custom"

    /// A GGUF the user already has on disk. Dimension is read from the file at load time, so the
    /// zero here means "ask the model".
    public static func custom(path: String) -> EmbeddingModel {
        let name = (path as NSString).lastPathComponent
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int64 ?? 0
        return EmbeddingModel(
            id: customID,
            displayName: name.isEmpty ? "Custom GGUF" : name,
            fileName: name,
            downloadURL: nil,
            byteSize: size,
            sha256: nil,
            licence: "whatever you agreed to",
            nativeDim: 0,
            recommendedDim: 0,
            pooling: .mean,
            prompt: .plain,
            contextTokens: 512,
            verification: "not verified by Finder Lite, you supplied it")
    }
}

/// The models the app knows about. EmbeddingGemma 2 is the default and the one the app is built
/// around; the others exist so nobody has to take that on faith.
public enum ModelRegistry {
    public static let embeddingGemma2 = EmbeddingModel(
        id: "embeddinggemma-2",
        displayName: "EmbeddingGemma 2 (text, Q8_0)",
        fileName: "embeddinggemma-2-Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/main/embeddinggemma-2-Q8_0.gguf")!,
        byteSize: 309_855_456,
        sha256: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135",
        licence: "Apache 2.0, by Google DeepMind",
        nativeDim: 768,
        recommendedDim: 256,
        pooling: .mean,
        prompt: .embeddingGemma2,
        contextTokens: 508,
        verification: "downloaded, hashed, and ranked correctly on this machine")

    public static let bgeSmall = EmbeddingModel(
        id: "bge-small-en-v1.5",
        displayName: "BGE small English v1.5 (f16)",
        fileName: "bge-small-en-v1.5-f16.gguf",
        downloadURL: URL(string: "https://huggingface.co/CompendiumLabs/bge-small-en-v1.5-gguf/resolve/main/bge-small-en-v1.5-f16.gguf")!,
        byteSize: 67_308_128,
        sha256: "f0b2fef971e8366438bfd2d9aefea1b0115919389448806d290237f638bae999",
        licence: "MIT",
        nativeDim: 384,
        recommendedDim: 384,
        pooling: .cls,
        prompt: .bge,
        contextTokens: 512,
        verification: "downloaded, hashed, and ranked correctly on this machine")

    public static let nomic = EmbeddingModel(
        id: "nomic-embed-text-v1.5",
        displayName: "Nomic Embed Text v1.5 (Q8_0)",
        fileName: "nomic-embed-text-v1.5.Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/nomic-ai/nomic-embed-text-v1.5-GGUF/resolve/main/nomic-embed-text-v1.5.Q8_0.gguf")!,
        byteSize: 146_146_432,
        sha256: "3e24342164b3d94991ba9692fdc0dd08e3fd7362e0aacc396a9a5c54a544c3b7",
        licence: "Apache 2.0",
        nativeDim: 768,
        recommendedDim: 256,
        pooling: .mean,
        prompt: .nomic,
        contextTokens: 512,
        verification: "downloaded, hashed, and ranked correctly on this machine")

    public static let builtIn: [EmbeddingModel] = [embeddingGemma2, bgeSmall, nomic]
    public static let defaultModelID = embeddingGemma2.id

    public static func model(id: String) -> EmbeddingModel? {
        builtIn.first { $0.id == id }
    }

    /// The model a given settings file selects, falling back to the default rather than failing.
    public static func active(_ settings: AppSettings) -> EmbeddingModel {
        if settings.modelID == EmbeddingModel.customID, !settings.customModelPath.isEmpty {
            return .custom(path: settings.customModelPath)
        }
        return model(id: settings.modelID) ?? embeddingGemma2
    }

    /// Where the weights live. Built-in models sit in Application Support; a custom model is used
    /// where it already is, so a large GGUF is never copied.
    public static func fileURL(for model: EmbeddingModel, customPath: String) -> URL {
        model.isCustom ? URL(fileURLWithPath: customPath) : Paths.modelsDir.appendingPathComponent(model.fileName)
    }
}
