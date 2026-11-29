import Foundation

// deck-terminal: the MCP server that gives a session Deck runs its terminal tools. Claude Code
// starts it with the socket and the session's token in its environment (see TerminalMCP.config).
// Each tool call goes to Deck over the socket and waits for its answer; nothing runs here.
// Built by build.sh together with Core/TerminalMCP.swift and bundled in Deck.app.

let env = ProcessInfo.processInfo.environment
let socketPath = env["DECK_TERMINAL_SOCKET"] ?? ""
let token = env["DECK_TERMINAL_TOKEN"] ?? ""

/// Sends one request line to Deck and reads its one-line answer. Nil if Deck isn't there.
func ask(_ request: Data) -> Data? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8CString)
    guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in path.withUnsafeBytes { buf.copyMemory(from: $0) } }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard ok == 0 else { return nil }
    let sent = request.withUnsafeBytes { write(fd, $0.baseAddress, request.count) }
    guard sent == request.count else { return nil }
    var reply = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        reply.append(contentsOf: buf[0..<n])
        if reply.last == 0x0A { break }
    }
    return reply.isEmpty ? nil : reply
}

while let line = readLine(strippingNewline: true) {
    switch TerminalMCP.step(Data(line.utf8), token: token) {
    case .reply(let data):
        FileHandle.standardOutput.write(data)
    case let .forward(id, request):
        FileHandle.standardOutput.write(TerminalMCP.toolResult(id, deckReply: ask(request)))
    case .none:
        break
    }
}
