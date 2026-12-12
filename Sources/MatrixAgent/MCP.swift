import Foundation

// A Model Context Protocol server over stdio: one JSON-RPC 2.0 message per line in, one per line
// out. Only what tools need is implemented: `initialize`, `ping`, `tools/list` and `tools/call`.
// Everything the server says outside the protocol goes to standard error, never standard output.

/// A tool the server offers.
public struct MCPTool {
    public let name: String
    public let title: String
    public let description: String
    /// JSON Schema for the arguments.
    public let inputSchema: [String: Any]
    /// Hints for the client (`readOnlyHint`, `destructiveHint`, `openWorldHint`, …).
    public let annotations: [String: Any]
    public let call: ([String: Any]) throws -> MCPToolResult

    public init(name: String, title: String, description: String, properties: [String: Any] = [:], required: [String] = [],
                annotations: [String: Any] = [:], call: @escaping ([String: Any]) throws -> MCPToolResult) {
        self.name = name; self.title = title; self.description = description
        self.inputSchema = ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        self.annotations = annotations; self.call = call
    }

    var listing: [String: Any] {
        var d: [String: Any] = ["name": name, "title": title, "description": description, "inputSchema": inputSchema]
        if !annotations.isEmpty { d["annotations"] = annotations.merging(["title": title]) { a, _ in a } }
        return d
    }
}

/// What a tool returns: text and images for the model, or an error it can act on.
public struct MCPToolResult {
    public var content: [[String: Any]]
    public var isError: Bool

    public init(content: [[String: Any]], isError: Bool = false) { self.content = content; self.isError = isError }
    public static func text(_ s: String) -> MCPToolResult { MCPToolResult(content: [["type": "text", "text": s]]) }
    public static func error(_ s: String) -> MCPToolResult { MCPToolResult(content: [["type": "text", "text": s]], isError: true) }
    public static func image(_ data: Data, mimeType: String) -> [String: Any] {
        ["type": "image", "data": data.base64EncodedString(), "mimeType": mimeType]
    }
}

/// A failure a tool reports to the model as a result with `isError` (the model can read it and try
/// something else), not as a protocol error.
public struct ToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public final class MCPServer {
    /// Protocol revisions this server speaks, newest first. A client asking for one of them gets
    /// it; any other gets the newest.
    public static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public let name: String, version: String
    /// Said to the client at `initialize`, for the model: how the tools fit together.
    public let instructions: String?
    public private(set) var tools: [MCPTool]
    private let output = NSLock()

    public init(name: String, version: String, instructions: String? = nil, tools: [MCPTool]) {
        self.name = name; self.version = version; self.instructions = instructions; self.tools = tools
    }

    /// Read requests from `input` until it closes, answering each on `output`. Requests are handled
    /// one at a time, in order. Blocks.
    public func run(input: FileHandle = .standardInput, write: @escaping (String) -> Void = MCPServer.writeStdout) {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }                      // end of input: the client has gone
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                if let reply = handle(line: text) { output.lock(); write(reply); output.unlock() }
            }
        }
    }

    public static func writeStdout(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    /// Handle one message; returns the reply, or nil for a notification (or a batch of them).
    public func handle(line: String) -> String? {
        guard let data = line.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return encode(errorReply(id: NSNull(), code: -32700, message: "parse error"))
        }
        if let batch = parsed as? [Any] {
            let replies = batch.compactMap { handle(message: $0) }
            return replies.isEmpty ? nil : encode(replies)
        }
        return handle(message: parsed).map(encode)
    }

    private func handle(message: Any) -> [String: Any]? {
        guard let m = message as? [String: Any], m["jsonrpc"] as? String == "2.0", let method = m["method"] as? String else {
            // A response to something this server sent (it sends nothing), or rubbish.
            if let m = message as? [String: Any], m["method"] == nil, m["id"] != nil { return nil }
            return errorReply(id: (message as? [String: Any])?["id"] ?? NSNull(), code: -32600, message: "invalid request")
        }
        guard let id = m["id"], !(id is NSNull) else { return nil }        // a notification: nothing to say
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            var result: [String: Any] = [
                "protocolVersion": MCPServer.protocolVersions.contains(asked) ? asked : MCPServer.protocolVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": name, "version": version],
            ]
            if let instructions { result["instructions"] = instructions }
            return reply(id: id, result)
        case "ping":
            return reply(id: id, [:])
        case "tools/list":
            return reply(id: id, ["tools": tools.map(\.listing)])
        case "tools/call":
            guard let name = params["name"] as? String else { return errorReply(id: id, code: -32602, message: "tools/call needs a tool name") }
            guard let tool = tools.first(where: { $0.name == name }) else { return errorReply(id: id, code: -32602, message: "unknown tool: \(name)") }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let result: MCPToolResult
            do { result = try tool.call(arguments) }
            catch let e as ToolError { result = .error(e.description) }
            catch { result = .error("\(error)") }
            return reply(id: id, ["content": result.content, "isError": result.isError])
        default:
            return errorReply(id: id, code: -32601, message: "method not found: \(method)")
        }
    }

    private func reply(id: Any, _ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
    private func errorReply(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
    private func encode(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"internal error"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: reading arguments

extension Dictionary where Key == String, Value == Any {
    func string(_ k: String) -> String? { (self[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    func bool(_ k: String) -> Bool? { self[k] as? Bool }
    func number(_ k: String) -> Double? {
        if let n = self[k] as? NSNumber, !(self[k] is Bool) { return n.doubleValue }
        if let s = self[k] as? String { return Double(s) }
        return nil
    }
    func int(_ k: String) -> Int? { number(k).map { Int($0.rounded()) } }
    func required(_ k: String) throws -> Double {
        guard let v = number(k) else { throw ToolError("missing number: \(k)") }
        return v
    }
}
