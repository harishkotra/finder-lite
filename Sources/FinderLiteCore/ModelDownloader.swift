import Foundation
import CryptoKit

public enum ModelState {
    case missing
    case installed(URL)
    case corrupt(String)
}

/// Downloads the 295.5 MB text-only EmbeddingGemma 2 weights once, verifies them, and keeps them
/// in Application Support. Nothing else in this app ever touches the network.
public final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    private var progressHandler: ((Double) -> Void)?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var session: URLSession?

    public enum DownloadError: Error, CustomStringConvertible {
        case badStatus(Int)
        case checksumMismatch(expected: String, got: String)
        case sizeMismatch(expected: Int64, got: Int64)

        public var description: String {
            switch self {
            case .badStatus(let c): return "download failed with HTTP \(c)"
            case .checksumMismatch(let e, let g): return "checksum mismatch, expected \(e.prefix(12))..., got \(g.prefix(12))..."
            case .sizeMismatch(let e, let g): return "size mismatch, expected \(e) bytes, got \(g)"
            }
        }
    }

    /// True when the file is present with the exact expected size.
    public static func state() -> ModelState {
        let url = Paths.modelFile
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64 ?? 0
        if size == ModelSpec.byteSize { return .installed(url) }
        return .corrupt("expected \(ModelSpec.byteSize) bytes, found \(size)")
    }

    public static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = (try? handle.read(upToCount: 4 * 1024 * 1024)) ?? nil
            guard let d = data, !d.isEmpty else { break }
            hasher.update(data: d)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func download(progress: @escaping (Double) -> Void,
                         completion: @escaping (Result<URL, Error>) -> Void) {
        self.progressHandler = progress
        self.completion = completion
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        session.downloadTask(with: ModelSpec.downloadURL).resume()
    }

    /// Blocking convenience used by the command line.
    public func downloadAndWait(progress: @escaping (Double) -> Void) throws -> URL {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<URL, Error>?
        download(progress: progress) { r in
            result = r
            sem.signal()
        }
        sem.wait()
        switch result {
        case .success(let u): return u
        case .failure(let e): throw e
        case nil: throw DownloadError.badStatus(0)
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : ModelSpec.byteSize
        progressHandler?(min(1.0, Double(totalBytesWritten) / Double(total)))
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        defer { session.finishTasksAndInvalidate() }
        if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
            completion?(.failure(DownloadError.badStatus(response.statusCode)))
            return
        }
        let dest = Paths.modelFile
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            guard size == ModelSpec.byteSize else {
                try? FileManager.default.removeItem(at: dest)
                completion?(.failure(DownloadError.sizeMismatch(expected: ModelSpec.byteSize, got: size)))
                return
            }
            if let digest = ModelDownloader.sha256(of: dest), digest != ModelSpec.sha256 {
                try? FileManager.default.removeItem(at: dest)
                completion?(.failure(DownloadError.checksumMismatch(expected: ModelSpec.sha256, got: digest)))
                return
            }
            completion?(.success(dest))
        } catch {
            completion?(.failure(error))
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error { completion?(.failure(e)) }
    }
}
