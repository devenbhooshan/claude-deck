import Foundation

/// The MCP server Claude uses to reach your terminal (the `deck-terminal` binary, built from this
/// file alone): Claude Code speaks JSON-RPC to it on stdin/stdout, and it passes each tool call
/// to Deck over a local socket, where you approve what runs. It decides nothing itself.
enum TerminalMCP {
    static let tools: [[String: Any]] = [
        ["name": "terminal_run",
         "description": "Run a shell command in the user's terminal in Claude Deck (their login zsh, in this session's folder). Use it for commands that need the user, such as interactive logins (railway login, gh auth login, op signin): you start it, the user answers any prompt. The user approves each command before it runs, and anything they type at a prompt is hidden from you. Returns the output so far once it finishes or after `wait` seconds (default 30, at most 110).",
         "inputSchema": ["type": "object",
                         "properties": ["command": ["type": "string", "description": "One command line, as you'd type it."],
                                        "wait": ["type": "number", "description": "Seconds to wait for it to finish before returning (default 30, at most 110)."]],
                         "required": ["command"]]],
        ["name": "terminal_read",
         "description": "What a command run in the user's terminal has printed so far, and whether it finished or is waiting for the user. Waits up to `wait` seconds (default 0, at most 110) for it to finish.",
         "inputSchema": ["type": "object",
                         "properties": ["id": ["type": "number", "description": "The command's number, from terminal_run."],
                                        "wait": ["type": "number"]],
                         "required": ["id"]]],
        ["name": "preview_open",
         "description": "Show the user a file in Claude Deck's viewer, inside Deck: an image, PDF, video (mp4, mov), web page or markdown file. Use it instead of `open` (which opens another app) whenever you want the user to look at a file you made or found, such as a screenshot, chart, report or recording. It opens at once if the user is looking at this session; otherwise the file waits in this conversation. It shows the file only; you get nothing back from it.",
         "inputSchema": ["type": "object",
                         "properties": ["path": ["type": "string", "description": "The file: an absolute path, ~/…, or relative to this session's folder."]],
                         "required": ["path"]]],
    ]

    /// The viewer tool, as Claude Code names it.
    static let previewTool = "mcp__deck__preview_open"

    /// The longest a call waits before it returns: Claude Code allows longer, but a call that
    /// returns lets Claude tell the user what's happening.
    static let maxWait = 110.0

    /// What to do with one JSON-RPC message from Claude Code: answer it right away (`reply`), or
    /// pass a tool call to Deck (`forward`, the request for the socket) and answer with what
    /// Deck says (see `toolResult`). Notifications get neither.
    enum Step: Equatable {
        case reply(Data)
        case forward(id: Data, request: Data)
        case none
    }

    static func step(_ message: Data, token: String) -> Step {
        guard let obj = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else { return .none }
        let id = obj["id"]
        guard let id, !(id is NSNull) else { return .none }
        // It came out of JSON, so it goes back in.
        let idData = try! JSONSerialization.data(withJSONObject: [id])
        let params = obj["params"] as? [String: Any] ?? [:]
        switch obj["method"] as? String {
        case "initialize":
            return .reply(response(idData, ["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                                            "capabilities": ["tools": [:]],
                                            "serverInfo": ["name": "deck", "version": "1"]]))
        case "tools/list":
            return .reply(response(idData, ["tools": tools]))
        case "tools/call":
            let args = params["arguments"] as? [String: Any] ?? [:]
            let wait = min(max(args["wait"] as? Double ?? 0, 0), maxWait)
            let meta = params["_meta"] as? [String: Any] ?? [:]
            var request: [String: Any] = ["token": token, "wait": wait]
            switch params["name"] as? String {
            case "terminal_run":
                guard let command = args["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .reply(toolResult(idData, text: "terminal_run needs a command.", isError: true))
                }
                request["op"] = "run"
                request["command"] = command
                if args["wait"] == nil { request["wait"] = 30.0 }
                request["toolUseId"] = meta["claudecode/toolUseId"] as? String ?? ""
            case "terminal_read":
                guard let n = args["id"] as? Int else {
                    return .reply(toolResult(idData, text: "terminal_read needs the command's id.", isError: true))
                }
                request["op"] = "read"
                request["id"] = n
            case "preview_open":
                guard let path = args["path"] as? String, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .reply(toolResult(idData, text: "preview_open needs a file's path.", isError: true))
                }
                request["op"] = "preview"
                request["path"] = path
            default:
                return .reply(errorResponse(idData, code: -32602, message: "Unknown tool"))
            }
            return .forward(id: idData, request: line(request))
        default:
            return .reply(errorResponse(idData, code: -32601, message: "Method not found"))
        }
    }

    /// Deck's answer (`{"text":…, "error":bool}`), as the tool call's result. Deck not answering
    /// (it quit, or isn't running) is an error Claude can tell the user about.
    static func toolResult(_ id: Data, deckReply: Data?) -> Data {
        guard let deckReply, let obj = (try? JSONSerialization.jsonObject(with: deckReply)) as? [String: Any],
              let text = obj["text"] as? String else {
            return toolResult(id, text: "Claude Deck didn't answer. Is it running? Deck's tools only work in sessions Deck runs.", isError: true)
        }
        return toolResult(id, text: text, isError: obj["error"] as? Bool ?? false)
    }

    static func toolResult(_ id: Data, text: String, isError: Bool) -> Data {
        response(id, ["content": [["type": "text", "text": text]], "isError": isError])
    }

    private static func response(_ id: Data, _ result: [String: Any]) -> Data {
        envelope(id, ["result": result])
    }

    private static func errorResponse(_ id: Data, code: Int, message: String) -> Data {
        envelope(id, ["error": ["code": code, "message": message]])
    }

    /// The id goes back exactly as it came (a number or a string), so it's spliced in as JSON.
    private static func envelope(_ id: Data, _ body: [String: Any]) -> Data {
        let idJSON = String(decoding: id, as: UTF8.self).dropFirst().dropLast() // "[x]" → "x"
        var obj = body
        obj["jsonrpc"] = "2.0"
        obj["id"] = "__ID__"
        var text = String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        text = text.replacingOccurrences(of: "\"__ID__\"", with: String(idJSON))
        return Data((text + "\n").utf8)
    }

    static func line(_ obj: [String: Any]) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    /// The tools Deck-run sessions may call without Claude Code asking: Deck's own card is the
    /// one that asks you, for every command; the viewer only shows you a file and tells Claude nothing of it.
    static let allowedTools = ["mcp__deck__terminal_run", "mcp__deck__terminal_read", previewTool]

    /// `--mcp-config` for a session: this server, the socket, and the session's token.
    static func config(binary: String, socket: String, token: String) -> String {
        String(decoding: line(["mcpServers": ["deck": ["command": binary, "args": [],
                                                       "env": ["DECK_TERMINAL_SOCKET": socket, "DECK_TERMINAL_TOKEN": token]]]]),
               as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
