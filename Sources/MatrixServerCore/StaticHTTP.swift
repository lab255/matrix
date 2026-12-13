import Foundation
import Network

/// A deliberately tiny web server for the browser client's static files: GET only, one request per connection.
public final class StaticHTTPServer {
    private let root: URL
    private let tls: NWProtocolTLS.Options?
    private let queue = DispatchQueue(label: "matrix.http")
    private var listener: NWListener?

    /// Sent with every file: only the page's own scripts and styles run, it connects only to its own
    /// origin or a WebSocket (the server's port differs from this one), and no other site can frame
    /// it. web/index.html carries the same policy, less frame-ancestors, for relays that do not send it.
    static let contentSecurityPolicy = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self' wss: ws:; worker-src 'self' blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    static let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "mjs": "text/javascript; charset=utf-8",
                        "css": "text/css; charset=utf-8", "json": "application/json", "svg": "image/svg+xml", "png": "image/png", "ico": "image/x-icon"]

    public init(root: URL, tls: NWProtocolTLS.Options?) { self.root = root.standardizedFileURL; self.tls = tls }

    public func start(port: UInt16) throws -> UInt16 {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let l = try NWListener(using: NWParameters(tls: tls, tcp: tcp), on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failure = e; ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        if let failure { throw failure }
        listener = l
        return l.port?.rawValue ?? 0
    }

    public func stop() { listener?.cancel(); listener = nil }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        var buffer = Data()
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
                guard let self, error == nil else { c.cancel(); return }
                if let data { buffer.append(data) }
                if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    self.respond(c, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
                } else if done || buffer.count > 16384 { c.cancel() } else { read() }
            }
        }
        read()
        queue.asyncAfter(deadline: .now() + 10) { c.cancel() }       // slow or idle clients do not hold a connection open
    }

    /// Map a request path to a file under the root, refusing anything that would escape it.
    func resolve(_ rawPath: String) -> URL? {
        var path = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "/"
        guard path.hasPrefix("/"), let decoded = path.removingPercentEncoding, !decoded.contains("\0") else { return nil }
        path = decoded
        if path.hasSuffix("/") { path += "index.html" }
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.contains(".."), !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        let url = parts.reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { return nil }
        return url
    }

    private func respond(_ c: NWConnection, head: String) {
        let request = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        func send(_ status: String, _ type: String, _ body: Data, headOnly: Bool = false) {
            var h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            h += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
            h += "Content-Security-Policy: \(StaticHTTPServer.contentSecurityPolicy)\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
            var out = Data(h.utf8); if !headOnly { out.append(body) }
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
        }
        guard request.count >= 2, request[0] == "GET" || request[0] == "HEAD" else {
            send("405 Method Not Allowed", "text/plain", Data("method not allowed\n".utf8)); return
        }
        guard let url = resolve(String(request[1])), let body = try? Data(contentsOf: url),
              let type = StaticHTTPServer.types[url.pathExtension.lowercased()] else {
            send("404 Not Found", "text/plain", Data("not found\n".utf8)); return
        }
        send("200 OK", type, body, headOnly: request[0] == "HEAD")
    }
}
