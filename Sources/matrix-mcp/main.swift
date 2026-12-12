import Foundation
import MatrixAgent

// matrix-mcp [--state-dir dir] [--name "agent name"]
// A Model Context Protocol server on standard input and output, for an AI agent to see and drive
// the computers behind Matrix servers. Add it to an MCP client as a stdio server, for example:
//   claude mcp add matrix -- /path/to/matrix-mcp
// It keeps its own key and the servers it has paired with in ~/.matrix/agent (mode 0700): whoever
// can read that directory can drive every machine paired with it. Logs go to standard error.

setvbuf(stderr, nil, _IONBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if args.contains("--help") || args.contains("-h") {
    print("usage: matrix-mcp [--state-dir ~/.matrix/agent] [--name \"name servers show\"]\nA stdio MCP server: add it to an MCP client, e.g. claude mcp add matrix -- \(args[0])")
    exit(0)
}
// Stdout carries the protocol: nothing else may be printed there.
signal(SIGPIPE, SIG_IGN)
let dir = URL(fileURLWithPath: ((opt("state-dir") ?? "~/.matrix/agent") as NSString).expandingTildeInPath, isDirectory: true)
let store: AgentStore
do { store = try AgentStore(directory: dir) } catch {
    FileHandle.standardError.write(Data("matrix-mcp: cannot open \(dir.path): \(error)\n".utf8)); exit(1)
}
let host = ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
let agent = MatrixAgent(store: store, clientName: opt("name") ?? "Agent on \(host)")
FileHandle.standardError.write(Data("matrix-mcp: \(store.machines.count) paired machine(s); state in \(dir.path)\n".utf8))
agent.makeServer(version: "1.0").run()
agent.shutdown()
