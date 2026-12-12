import Foundation
import CryptoKit

public enum DownloadError: Error, CustomStringConvertible, Equatable {
    case http(Int, String)
    case tooLarge(String)
    case sizeMismatch(expected: Int64, got: Int64)
    case hashMismatch
    case failed(String)

    public var description: String {
        switch self {
        case .http(let code, let url): return "the server answered \(code) for \(url)"
        case .tooLarge(let url): return "\(url) is larger than expected"
        case .sizeMismatch(let e, let g): return "the download is \(g) bytes, the manifest says \(e)"
        case .hashMismatch: return "the download does not match the manifest's SHA-384"
        case .failed(let why): return why
        }
    }
}

/// Fetches over HTTP(S) with URLSession (redirects are followed, as GitHub's release links need),
/// streaming the body so that a limit on its size, and the SHA-384 of a download, are checked as
/// the bytes arrive rather than after.
public final class Fetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public static let manifestLimit: Int64 = 1 << 20

    private let lock = NSLock()
    private var tasks = [Int: Transfer]()
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 60 * 60
        c.httpAdditionalHeaders = ["User-Agent": "Matrix-Updater"]
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    private final class Transfer {
        let url: URL
        let limit: Int64
        let exact: Int64?
        var hasher = SHA384()
        var count: Int64 = 0
        var memory = Data()
        let file: FileHandle?
        var failure: DownloadError?
        let progress: (@Sendable (Double) -> Void)?
        let done: (Result<(Data, SHA384.Digest, Int64), DownloadError>) -> Void
        init(url: URL, limit: Int64, exact: Int64?, file: FileHandle?, progress: (@Sendable (Double) -> Void)?,
             done: @escaping (Result<(Data, SHA384.Digest, Int64), DownloadError>) -> Void) {
            self.url = url; self.limit = limit; self.exact = exact; self.file = file; self.progress = progress; self.done = done
        }
    }

    public override init() { super.init() }

    /// A small document (the manifest, its signature), at most `limit` bytes.
    public func fetch(_ url: URL, limit: Int64 = Fetcher.manifestLimit) async throws -> Data {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Data, Error>) in
            start(url, limit: limit, exact: nil, file: nil, progress: nil) { r in k.resume(with: r.map(\.0).mapError { $0 as Error }) }
        }
    }

    /// Download `url` to `destination` (created 0600), checking `size` and `sha384` (hex) on the way.
    /// A body larger than `size` is cut off as soon as it is.
    public func download(_ url: URL, to destination: URL, size: Int64, sha384: String, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try? FileManager.default.removeItem(at: destination)
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DownloadError.failed("cannot create \(destination.path): \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let (digest, count): (SHA384.Digest, Int64) = try await withCheckedThrowingContinuation { k in
            start(url, limit: size, exact: size, file: handle, progress: progress) { r in
                k.resume(with: r.map { ($0.1, $0.2) }.mapError { $0 as Error })
            }
        }
        try? handle.close()
        do {
            try Fetcher.check(digest: digest, count: count, size: size, sha384: sha384)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// The checks a finished download must pass.
    static func check(digest: SHA384.Digest, count: Int64, size: Int64, sha384: String) throws {
        guard count == size else { throw DownloadError.sizeMismatch(expected: size, got: count) }
        guard Data(digest).hexString == sha384.lowercased() else { throw DownloadError.hashMismatch }
    }

    private func start(_ url: URL, limit: Int64, exact: Int64?, file: FileHandle?, progress: (@Sendable (Double) -> Void)?,
                       done: @escaping (Result<(Data, SHA384.Digest, Int64), DownloadError>) -> Void) {
        let task = session.dataTask(with: url)
        lock.lock(); tasks[task.taskIdentifier] = Transfer(url: url, limit: limit, exact: exact, file: file, progress: progress, done: done); lock.unlock()
        task.resume()
    }

    private func transfer(_ task: URLSessionTask) -> Transfer? { lock.lock(); defer { lock.unlock() }; return tasks[task.taskIdentifier] }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let t = transfer(dataTask) else { completionHandler(.cancel); return }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            t.failure = .http(http.statusCode, t.url.absoluteString); completionHandler(.cancel); return
        }
        if response.expectedContentLength > t.limit { t.failure = .tooLarge(t.url.absoluteString); completionHandler(.cancel); return }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let t = transfer(dataTask), t.failure == nil else { return }
        t.count += Int64(data.count)
        if t.count > t.limit {
            t.failure = t.exact != nil ? .sizeMismatch(expected: t.limit, got: t.count) : .tooLarge(t.url.absoluteString)
            dataTask.cancel(); return
        }
        t.hasher.update(data: data)
        if let f = t.file {
            do { try f.write(contentsOf: data) } catch { t.failure = .failed("cannot write the download: \(error.localizedDescription)"); dataTask.cancel(); return }
            if let exact = t.exact, exact > 0 { t.progress?(Double(t.count) / Double(exact)) }
        } else {
            t.memory.append(data)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let t = tasks.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let t else { return }
        if let f = t.failure { t.done(.failure(f)); return }
        if let error { t.done(.failure(.failed("\(t.url.host ?? t.url.absoluteString): \(error.localizedDescription)"))); return }
        t.done(.success((t.memory, t.hasher.finalize(), t.count)))
    }
}
