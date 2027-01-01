import Foundation

// Sessions Deck runs itself: `claude -p` speaking stream-json on stdin/stdout, so replies stream in
// word by word and permission prompts come to Deck as requests it answers. This file is the
// protocol and the session's state, with no process or UI, so all of it can be tested.
//
// Deck never approves anything by itself. The only way an "allow" is ever written is
// `HeadlessState.answer`, which Deck calls when you click (or press the approval shortcut). Nothing
// in `apply`, which handles everything Claude Code sends, can produce one.

/// Who approves what in a session Deck runs, as Claude Code's `--permission-mode`. Deck offers
/// only these: never `bypassPermissions` (everything allowed) or `dontAsk` (prompts denied unseen).
enum PermissionMode: String, CaseIterable, Identifiable {
    /// Claude Code approves routine actions itself and asks about risky ones.
    case auto
    /// Asks before anything your allow rules and policies don't already allow.
    case ask = "default"
    /// File edits go ahead; commands and other tools still ask.
    case acceptEdits
    /// Claude plans first and asks you to approve the plan before changing anything.
    case plan

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: "Auto"
        case .ask: "Ask"
        case .acceptEdits: "Accept Edits"
        case .plan: "Plan"
        }
    }

    var explanation: String {
        switch self {
        case .auto: "Claude Code approves routine actions itself and asks about risky ones, as in your terminal sessions."
        case .ask: "Asks before anything your allow rules and Deck's policies don't already allow."
        case .acceptEdits: "File edits go ahead; commands and other tools still ask."
        case .plan: "Claude plans first, and asks you to approve the plan before it changes anything."
        }
    }

    /// A mode as Claude Code names it, if it's one Deck offers.
    init?(claudeCode name: String?) {
        guard let name, let mode = PermissionMode(rawValue: name) else { return nil }
        self = mode
    }
}

/// How Deck starts (or resumes) a session it runs.
struct HeadlessLaunch: Equatable {
    /// The session's id: chosen up front for a new session, or the one being resumed.
    var sessionId: String
    /// Continue an existing conversation (`--resume`) rather than start a new one.
    var resume = false
    /// Start as a copy of this session (`--resume <id> --fork-session`).
    var fork: String? = nil
    var name = ""
    /// Folders it may also read: Deck's attachments.
    var addDirs: [String] = []
    /// Who approves what; Claude Code's own default when nil.
    var mode: PermissionMode? = nil
    /// Deck's terminal tools (`TerminalMCP.config`), when the session gets them.
    var mcpConfig: String? = nil
    /// Tools Claude Code runs without asking: only Deck's terminal tools, whose own card asks.
    var allowedTools: [String] = []
    /// Connect Claude in Chrome (`--chrome`). Claude Code ignores its "Enabled by default" setting
    /// in `-p` sessions, so Deck passes it when that setting is on (`ClaudeGlobalConfig`).
    var chrome = false
}

enum HeadlessCLI {
    /// The arguments after `claude`. Passed to the process directly (no shell), so nothing needs
    /// quoting, but ids must still be session ids. Never any option that loosens permissions:
    /// every prompt comes to Deck (`--permission-prompt-tool stdio`).
    static func arguments(_ launch: HeadlessLaunch) -> [String]? {
        for id in [launch.sessionId, launch.fork].compactMap({ $0 }) where !Safety.isSessionId(id) { return nil }
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio"]
        if let fork = launch.fork {
            args += ["--resume", fork, "--fork-session", "--session-id", launch.sessionId]
        } else if launch.resume {
            args += ["--resume", launch.sessionId]
        } else {
            args += ["--session-id", launch.sessionId]
        }
        let name = Safety.stripControls(launch.name, keepNewlines: false).trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { args += ["--name", name] }
        for dir in launch.addDirs { args += ["--add-dir", dir] }
        if let mode = launch.mode { args += ["--permission-mode", mode.rawValue] }
        if let config = launch.mcpConfig { args += ["--mcp-config", config] }
        if !launch.allowedTools.isEmpty { args += ["--allowedTools", launch.allowedTools.joined(separator: ",")] }
        if launch.chrome { args.append("--chrome") }
        return args
    }
}

/// A permission prompt Claude Code sent Deck (`can_use_tool`), waiting for you.
struct PermissionAsk: Equatable {
    enum Kind: Equatable {
        /// Run a tool: Allow once, Always Allow (when Claude Code offers a rule), or Deny.
        case tool
        /// Claude's multiple-choice questions (AskUserQuestion): your picks go back as answers.
        case questions([Question])
        /// Approve Claude's plan (ExitPlanMode), or keep planning.
        case plan(String)
    }

    struct Question: Equatable {
        let question: String
        let header: String
        let options: [Option]
        let multiSelect: Bool
    }

    struct Option: Equatable {
        let label: String
        let description: String
    }

    let requestId: String
    let toolName: String
    /// The tool's input exactly as Claude Code sent it (JSON), echoed back when it's allowed.
    let inputJSON: Data
    let kind: Kind
    /// What it's for, in Claude's words.
    let description: String?
    /// The rules Always Allow would add, e.g. "Bash(touch notes.txt)". Empty: no Always Allow.
    let rules: [String]
    /// Claude Code's suggestions that Always Allow sends back: rules and folders only, never a
    /// change of permission mode (that would let later calls through without asking).
    let alwaysJSON: Data?
    let receivedAt: Date

    var input: [String: Any] { (try? JSONSerialization.jsonObject(with: inputJSON)) as? [String: Any] ?? [:] }

    /// As Deck shows any prompt: the command or path in full, an edit as its diff.
    var tool: ToolCall {
        let input = self.input
        let summary = PendingRequests.describe(name: toolName, input: input)
        let diff = EditDiff.lines(toolName: toolName, input: input)
        return ToolCall(id: requestId, name: toolName,
                        summary: diff != nil ? (input["file_path"] as? String ?? summary) : summary,
                        diff: diff, purpose: description)
    }

    /// How the sidebar and notifications describe what it's waiting for.
    var waitingFor: String {
        switch kind {
        case .tool: "permission to use \(ToolStyle.displayName(toolName))"
        case .questions: "your answer"
        case .plan: "plan approval"
        }
    }

    /// Milliseconds, as `Session.statusStamp`: the prompt a notification's Allow was about.
    var stamp: Double { receivedAt.timeIntervalSince1970 * 1000 }
}

/// Your answer to a prompt. Built only from what you clicked.
enum PermissionAnswer: Equatable {
    case allowOnce
    /// Allow, and add the prompt's rules so Claude Code doesn't ask again.
    case allowAlways
    /// Deny (any prompt: a tool, a question you'd rather not answer, a plan). Without a reason
    /// Claude stops and waits for you (as Esc does in the terminal); with one, Claude reads it and
    /// carries on.
    case deny(reason: String?)
    /// Answers to Claude's questions, by question.
    case answers([String: String])
    case approvePlan
    /// Keep planning, optionally saying what to change.
    case keepPlanning(feedback: String?)
}

/// An image attachment, sent with a message as base64.
struct ImagePayload: Equatable {
    let mediaType: String
    let base64: String

    static func load(_ url: URL) -> ImagePayload? {
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        guard let type = types[url.pathExtension.lowercased()], let data = try? Data(contentsOf: url) else { return nil }
        return ImagePayload(mediaType: type, base64: data.base64EncodedString())
    }
}

/// A message you sent while Claude was working. It went to Claude Code at once, which reads it at
/// Claude's next step (between tool calls), as with what you type in the terminal mid-turn; until
/// then it shows as queued.
struct QueuedMessage: Equatable, Identifiable {
    let id: UUID
    let text: String
}

/// A command or agent Claude runs as a task in a session Deck runs, from Claude Code's task events:
/// what's in the background, and what became of it.
struct DeckTask: Equatable, Identifiable {
    enum Kind: Equatable {
        case command, agent, other

        init(_ taskType: String?) {
            switch taskType {
            case "local_bash": self = .command
            case "local_agent": self = .agent
            default: self = .other
            }
        }
    }

    enum State: Equatable { case running, finished, stopped, failed }

    let id: String
    /// The tool call that started it, to find its card in the conversation.
    let toolUseId: String?
    let kind: Kind
    let description: String
    let started: Date
    /// Moved to the background (⌃B), or started there.
    var backgrounded: Bool
    var state: State = .running
    /// How it ended, in Claude Code's words ("… completed (exit code 0)").
    var summary: String? = nil

    var inBackground: Bool { backgrounded && state == .running }
}

/// What Claude Code sent, one stdout line at a time.
enum HeadlessEvent: Equatable {
    /// A turn started (Claude Code sends one system/init per turn); `mode` is its permission mode.
    case started(sessionId: String, mode: String? = nil)
    /// Its permission mode changed.
    case mode(String)
    case title(String)
    /// A new block of Claude's reply text started streaming.
    case textStart
    case textDelta(String)
    /// A finished text block of Claude's reply (it's in the transcript now, or about to be).
    case text(String)
    case permission(PermissionAsk)
    /// Claude Code withdrew a prompt (the turn was interrupted).
    case cancelled(requestId: String)
    /// Claude Code asked something Deck doesn't handle; Deck says so rather than leave it hanging.
    case unsupported(requestId: String)
    /// Claude Code read the message Deck sent with this uuid (`--replay-user-messages`).
    case taken(uuid: String)
    /// Its answer to Deck's `interrupt`: the messages still queued, by uuid, to run as the next
    /// turn. Nil from a Claude Code too old to say (it keeps them all).
    case stopped(requestId: String, stillQueued: [String]?)
    /// A request Deck made (Background, stopping a task) failed: what to tell you.
    case requestFailed(String)
    /// Its answer to one of Deck's requests (`HeadlessState.request`): JSON, or why it failed.
    case reply(requestId: String, json: Data?, error: String?)
    /// Claude Code started a task (a command or agent of Claude's own, not one an agent started).
    case taskStarted(DeckTask)
    /// It moved a task to the background.
    case taskBackgrounded(id: String)
    /// A task ended: "completed", "stopped" or "failed", with Claude Code's summary.
    case taskEnded(id: String, status: String, summary: String?)
    /// The tasks running in the background now, by id (sent whenever that changes).
    case backgroundTasks([String])
    /// The turn ended. `error` is set when it failed for a reason other than being interrupted.
    case turnEnded(sessionId: String?, error: String?)
    case ignored

    static func parse(_ line: Data, now: Date = Date()) -> HeadlessEvent {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = obj["type"] as? String else { return .ignored }
        // A subagent's messages carry the tool call that started it; only Claude's own reply streams.
        let main = obj["parent_tool_use_id"] == nil || obj["parent_tool_use_id"] is NSNull
        switch type {
        case "system":
            switch obj["subtype"] as? String {
            case "init": return (obj["session_id"] as? String).map { .started(sessionId: $0, mode: obj["permissionMode"] as? String) } ?? .ignored
            case "status": return (obj["permissionMode"] as? String).map { .mode($0) } ?? .ignored
            case "session_title_changed": return (obj["title"] as? String).map { .title($0) } ?? .ignored
            case "task_started":
                // An agent's own commands end with it: only Claude's are listed.
                guard let id = obj["task_id"] as? String, obj["owned_by_subagent"] as? Bool != true else { return .ignored }
                return .taskStarted(DeckTask(id: id, toolUseId: obj["tool_use_id"] as? String, kind: .init(obj["task_type"] as? String),
                                             description: obj["description"] as? String ?? "", started: now,
                                             backgrounded: obj["is_backgrounded"] as? Bool == true))
            case "task_updated":
                guard let id = obj["task_id"] as? String,
                      (obj["patch"] as? [String: Any])?["is_backgrounded"] as? Bool == true else { return .ignored }
                return .taskBackgrounded(id: id)
            case "task_notification":
                guard let id = obj["task_id"] as? String, let status = obj["status"] as? String else { return .ignored }
                return .taskEnded(id: id, status: status, summary: (obj["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            case "background_tasks_changed":
                guard let tasks = obj["tasks"] as? [[String: Any]] else { return .ignored }
                return .backgroundTasks(tasks.compactMap { $0["task_id"] as? String })
            default: return .ignored
            }
        case "stream_event":
            guard main, let event = obj["event"] as? [String: Any] else { return .ignored }
            switch event["type"] as? String {
            case "content_block_start":
                return (event["content_block"] as? [String: Any])?["type"] as? String == "text" ? .textStart : .ignored
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String else { return .ignored }
                return .textDelta(text)
            default: return .ignored
            }
        case "assistant":
            guard main, let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return .ignored }
            let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            return text.isEmpty ? .ignored : .text(text)
        case "control_request":
            guard let id = obj["request_id"] as? String else { return .ignored }
            guard let request = obj["request"] as? [String: Any], request["subtype"] as? String == "can_use_tool",
                  let ask = permission(id: id, request, now: now) else { return .unsupported(requestId: id) }
            return .permission(ask)
        case "user":
            // Deck's own messages, echoed as Claude Code reads them (tool results aren't replays).
            guard obj["isReplay"] as? Bool == true, let uuid = obj["uuid"] as? String else { return .ignored }
            return .taken(uuid: uuid.lowercased())
        case "control_response":
            guard let response = obj["response"] as? [String: Any], let id = response["request_id"] as? String else { return .ignored }
            if id.hasPrefix(HeadlessOut.requestPrefix) {
                if response["subtype"] as? String == "error" {
                    return .reply(requestId: id, json: nil, error: response["error"] as? String ?? "Claude Code couldn't do that.")
                }
                // Parsed from JSON, so it always serializes back.
                let body = response["response"] as? [String: Any] ?? [:]
                return .reply(requestId: id, json: try! JSONSerialization.data(withJSONObject: body), error: nil)
            }
            if response["subtype"] as? String == "error" {
                let what: String
                if id.hasPrefix(HeadlessOut.backgroundPrefix) { what = "Couldn't move it to the background." }
                else if id.hasPrefix(HeadlessOut.stopTaskPrefix) { what = "Couldn't stop that task." }
                else { return .ignored }
                return .requestFailed((response["error"] as? String).map { "\(what) \($0)" } ?? what)
            }
            guard response["subtype"] as? String == "success", let body = response["response"] as? [String: Any],
                  id.hasPrefix(HeadlessOut.interruptPrefix) else { return .ignored }
            return .stopped(requestId: id, stillQueued: (body["still_queued"] as? [String])?.map { $0.lowercased() })
        case "control_cancel_request":
            return (obj["request_id"] as? String).map { .cancelled(requestId: $0) } ?? .ignored
        case "result":
            let sid = obj["session_id"] as? String
            // An interrupted turn ends as error_during_execution; that's not something to report.
            guard obj["is_error"] as? Bool == true, obj["subtype"] as? String != "error_during_execution" else {
                return .turnEnded(sessionId: sid, error: nil)
            }
            let message = (obj["result"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (obj["errors"] as? [String])?.first ?? "Claude stopped with an error."
            return .turnEnded(sessionId: sid, error: message)
        default:
            return .ignored
        }
    }

    private static func permission(id: String, _ r: [String: Any], now: Date) -> PermissionAsk? {
        guard let tool = r["tool_name"] as? String,
              let inputJSON = try? JSONSerialization.data(withJSONObject: r["input"] as? [String: Any] ?? [:], options: [.sortedKeys])
        else { return nil }
        let input = r["input"] as? [String: Any] ?? [:]
        let kind: PermissionAsk.Kind
        switch tool {
        case "AskUserQuestion":
            let questions = (input["questions"] as? [[String: Any]] ?? []).compactMap { q -> PermissionAsk.Question? in
                guard let text = q["question"] as? String else { return nil }
                let options = (q["options"] as? [[String: Any]] ?? []).compactMap { o in
                    (o["label"] as? String).map { PermissionAsk.Option(label: $0, description: o["description"] as? String ?? "") }
                }
                return PermissionAsk.Question(question: text, header: q["header"] as? String ?? "", options: options,
                                              multiSelect: q["multiSelect"] as? Bool ?? false)
            }
            kind = .questions(questions)
        case "ExitPlanMode":
            kind = .plan(input["plan"] as? String ?? "")
        default:
            kind = .tool
        }
        // Always Allow: only adding rules and folders. A suggested mode change is left out.
        let suggestions = (r["permission_suggestions"] as? [[String: Any]] ?? [])
            .filter { ["addRules", "addDirectories"].contains($0["type"] as? String ?? "") }
        let rules = suggestions.filter { $0["type"] as? String == "addRules" && $0["behavior"] as? String == "allow" }
            .flatMap { $0["rules"] as? [[String: Any]] ?? [] }
            .compactMap { rule -> String? in
                guard let name = rule["toolName"] as? String else { return nil }
                return (rule["ruleContent"] as? String).map { "\(name)(\($0))" } ?? name
            }
        let always = rules.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: suggestions, options: [.sortedKeys])
        return PermissionAsk(requestId: id, toolName: tool, inputJSON: inputJSON, kind: kind,
                             description: (r["description"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                             rules: rules, alwaysJSON: always, receivedAt: now)
    }
}

/// What Deck writes to Claude Code's stdin, one JSON line each.
enum HeadlessOut {
    static let interruptPrefix = "deck-interrupt-"
    static let backgroundPrefix = "deck-background-"
    static let stopTaskPrefix = "deck-stop-task-"
    static let requestPrefix = "deck-request-"

    /// A request whose answer Deck waits for (MCP servers, permission rules, a side question…).
    static func request(_ request: [String: Any], id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": request])
    }

    /// The uuid Claude Code echoes back when it reads the message (compared as an exact string).
    static func uuid(_ id: UUID) -> String { id.uuidString.lowercased() }

    static func message(_ text: String, images: [ImagePayload] = [], id: UUID? = nil) -> Data {
        let content: Any = images.isEmpty ? text : images.map {
            ["type": "image", "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.base64]] as [String: Any]
        } + [["type": "text", "text": text]]
        var obj: [String: Any] = ["type": "user", "message": ["role": "user", "content": content], "parent_tool_use_id": NSNull(), "session_id": ""]
        if let id { obj["uuid"] = uuid(id) }
        return line(obj)
    }

    static func setMode(_ mode: PermissionMode, id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "set_permission_mode", "mode": mode.rawValue]])
    }

    /// Stops the turn. Messages waiting for Claude's next step stay queued and run as the next turn
    /// (no `cancel_queued`: that would cancel them, and a message the stopped turn had just taken
    /// would be lost with it rather than put back).
    static func interrupt(id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "interrupt"]])
    }

    /// Moves the commands and agents Claude is waiting on to the background, as Ctrl+B does in the
    /// terminal: they keep running, and Claude carries on with its turn.
    static func background(id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "background_tasks"]])
    }

    /// Stops one task (a command, or an agent and what it started).
    static func stopTask(_ taskId: String, id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "stop_task", "task_id": taskId]])
    }

    /// The reply to a request Deck doesn't handle.
    static func unsupported(requestId: String) -> Data {
        line(["type": "control_response",
              "response": ["subtype": "error", "request_id": requestId, "error": "Claude Deck doesn't handle this request."]])
    }

    /// The reply to a prompt: what you chose, and nothing more. Nil when the answer doesn't fit the
    /// prompt (Always Allow with no rule to add, answers for a prompt that isn't a question…).
    static func answer(_ ask: PermissionAsk, _ answer: PermissionAnswer) -> Data? {
        let allow: (_ input: [String: Any]) -> [String: Any] = { ["behavior": "allow", "updatedInput": $0] }
        let response: [String: Any]
        switch (answer, ask.kind) {
        case (.allowOnce, .tool):
            response = allow(ask.input)
        case (.allowAlways, .tool):
            guard let data = ask.alwaysJSON, let suggestions = try? JSONSerialization.jsonObject(with: data) else { return nil }
            var r = allow(ask.input)
            r["updatedPermissions"] = suggestions
            response = r
        case (.deny(let reason), _):
            let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            response = trimmed.isEmpty
                ? ["behavior": "deny", "message": "You denied this in Claude Deck.", "interrupt": true]
                : ["behavior": "deny", "message": trimmed, "interrupt": false]
        case (.answers(let answers), .questions(let questions)):
            // Every question needs an answer, and only to the questions asked.
            guard Set(answers.keys) == Set(questions.map(\.question)) else { return nil }
            var input = ask.input
            input["answers"] = answers
            response = allow(input)
        case (.approvePlan, .plan):
            response = allow(ask.input)
        case (.keepPlanning(let feedback), .plan):
            let trimmed = feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            response = trimmed.isEmpty
                ? ["behavior": "deny", "message": "Keep planning: the plan isn't approved yet.", "interrupt": true]
                : ["behavior": "deny", "message": trimmed, "interrupt": false]
        default:
            return nil
        }
        return line(["type": "control_response",
                     "response": ["subtype": "success", "request_id": ask.requestId, "response": response]])
    }

    private static func line(_ obj: [String: Any]) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }
}

/// Claude's reply as it streams, until the transcript has it.
struct LiveReply: Equatable {
    /// The block streaming now.
    var current: String?
    /// Finished blocks, kept on screen until the transcript shows them (or a few seconds pass),
    /// so the text never blinks out between the two.
    var finished: [(text: String, at: Date)] = []

    static let holdFor: TimeInterval = 4

    static func == (a: LiveReply, b: LiveReply) -> Bool {
        a.current == b.current && a.finished.map(\.text) == b.finished.map(\.text) && a.finished.map(\.at) == b.finished.map(\.at)
    }

    /// What to show under the transcript: finished blocks it doesn't have yet, then the one
    /// streaming. Nil when there's nothing.
    func visible(transcript: [String], now: Date = Date()) -> String? {
        let shown = transcript.map(Self.key)
        let pending = finished.filter { now.timeIntervalSince($0.at) < Self.holdFor && !shown.contains(Self.key($0.text)) }.map(\.text)
        let parts = pending + (current.map { $0.isEmpty ? [] : [$0] } ?? [])
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The text's start, ignoring spacing: the transcript may format it a little differently.
    static func key(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
    }

    /// Drops finished blocks that are past their hold.
    mutating func prune(now: Date = Date()) {
        finished.removeAll { now.timeIntervalSince($0.at) >= Self.holdFor }
    }
}

/// One Deck-run session's state, driven by what Claude Code sends (`apply`) and what you do
/// (`send`, `interrupt`, `answer`). Each returns the lines to write to Claude Code's stdin.
struct HeadlessState {
    /// Follows `/clear`, which starts a new conversation (and id) in the same process.
    private(set) var sessionId: String
    private(set) var title: String?
    /// Its permission mode, as Claude Code last reported it ("auto", "default"…).
    private(set) var mode: String?
    /// Turns Claude Code has started (system/init) that haven't ended (result).
    private var openTurns = 0
    /// You sent a message while idle and its turn hasn't started yet.
    private var starting = false
    /// A turn is in progress, or about to start with a message Claude hasn't read yet.
    var busy: Bool { starting || openTurns > 0 || !queued.isEmpty }
    /// When the current turn (or, while one waits, the oldest prompt) began.
    private(set) var since: Date?
    /// Prompts waiting for you, oldest first.
    private(set) var asks: [PermissionAsk] = []
    /// Messages you sent while Claude was working that it hasn't read yet, oldest first.
    private(set) var queued: [QueuedMessage] = []
    /// What was queued when each Stop was sent, by request id, until Claude Code answers.
    private var stopping: [String: [UUID]] = [:]
    private(set) var live = LiveReply()
    /// Claude's tasks that are running, or ran in the background, oldest first. A task that ended in
    /// the foreground is dropped (its tool card says how it went); those that ended in the background
    /// are kept, the newest `keptEnded`, for their cards.
    private(set) var tasks: [DeckTask] = []
    static let keptEnded = 50
    /// What's running in the background now.
    var inBackground: [DeckTask] { tasks.filter(\.inBackground) }
    /// Why the last turn failed, until the next one starts.
    private(set) var lastError: String?
    private var interrupting = false
    private var nextRequestNumber = 0

    init(sessionId: String) { self.sessionId = sessionId }

    /// "waiting" while a prompt is open, "busy" during a turn, else "idle": as a session record says.
    var status: String { !asks.isEmpty ? "waiting" : busy ? "busy" : "idle" }

    /// When the current status began: the oldest open prompt, else the turn's start.
    var statusSince: Date? { asks.first?.receivedAt ?? since }

    /// Handles one line from Claude Code. Never answers a prompt: only `answer` does.
    mutating func apply(_ event: HeadlessEvent, now: Date = Date()) -> [Data] {
        switch event {
        case let .started(id, mode):
            sessionId = id
            if let mode { self.mode = mode }
            if !busy { since = now }
            starting = false
            openTurns += 1
        case .taken(let uuid):
            queued.removeAll { HeadlessOut.uuid($0.id) == uuid }
        case let .stopped(requestId, stillQueued):
            // What was queued at the Stop and isn't any more, the stopped turn had read.
            if let asked = stopping.removeValue(forKey: requestId), let stillQueued {
                let read = Set(asked.map(HeadlessOut.uuid)).subtracting(stillQueued)
                queued.removeAll { read.contains(HeadlessOut.uuid($0.id)) }
            }
        case .mode(let m):
            mode = m
        case .title(let t):
            title = t
        case .textStart:
            live.current = ""
        case .textDelta(let d):
            live.current = (live.current ?? "") + d
        case .text(let t):
            live.current = nil
            live.finished.append((t, now))
        case .permission(let ask):
            asks.append(ask)
        case .cancelled(let id):
            asks.removeAll { $0.requestId == id }
        case .unsupported(let id):
            return [HeadlessOut.unsupported(requestId: id)]
        case let .turnEnded(id, error):
            if let id { sessionId = id }
            // A result ends the oldest open turn, or (failing before it began) the one starting.
            if openTurns > 0 { openTurns -= 1 } else { starting = false }
            // Still busy: another turn is open, or Claude Code starts one with what's queued.
            since = busy ? now : nil
            asks = []
            live.current = nil
            lastError = interrupting ? nil : error
            interrupting = false
        case .taskStarted(let task):
            tasks.removeAll { $0.id == task.id }
            tasks.append(task)
        case .taskBackgrounded(let id):
            if let i = tasks.firstIndex(where: { $0.id == id }) { tasks[i].backgrounded = true }
        case let .taskEnded(id, status, summary):
            guard let i = tasks.firstIndex(where: { $0.id == id }) else { break }
            tasks[i].state = status == "completed" ? .finished : status == "stopped" ? .stopped : .failed
            tasks[i].summary = summary
            pruneTasks()
        case .backgroundTasks(let running):
            // The full list: anything else that was running there has ended (its notice may be lost).
            for i in tasks.indices where tasks[i].inBackground && !running.contains(tasks[i].id) { tasks[i].state = .finished }
            for i in tasks.indices where running.contains(tasks[i].id) { tasks[i].backgrounded = true }
            pruneTasks()
        case .requestFailed, .reply, .ignored:
            break
        }
        return []
    }

    /// Your message, sent now. While Claude works, Claude Code reads it at Claude's next step and
    /// it shows as queued until then; there's no taking it back once sent, as in the terminal.
    mutating func send(_ text: String, images: [ImagePayload] = [], id: UUID = UUID(), now: Date = Date()) -> [Data] {
        if busy {
            queued.append(QueuedMessage(id: id, text: text))
        } else {
            starting = true
            since = now
            lastError = nil
        }
        return [HeadlessOut.message(text, images: images, id: id)]
    }

    /// Stops the current turn. What's queued stays queued, and Claude Code runs it as the next
    /// turn; a message the stopped turn had already read stays part of that turn.
    mutating func interrupt() -> [Data] {
        guard busy else { return [] }
        let requestId = HeadlessOut.interruptPrefix + "\(nextRequest())"
        stopping[requestId] = queued.map(\.id)
        interrupting = true
        return [HeadlessOut.interrupt(id: requestId)]
    }

    /// Stops a task that's still running (one in the background, or what Claude waits on).
    mutating func stopTask(_ id: String) -> [Data] {
        guard tasks.contains(where: { $0.id == id && $0.state == .running }) else { return [] }
        return [HeadlessOut.stopTask(id, id: HeadlessOut.stopTaskPrefix + "\(nextRequest())")]
    }

    private mutating func pruneTasks() {
        tasks.removeAll { $0.state != .running && !$0.backgrounded }
        let ended = tasks.filter { $0.state != .running }
        if ended.count > Self.keptEnded {
            let drop = Set(ended.prefix(ended.count - Self.keptEnded).map(\.id))
            tasks.removeAll { drop.contains($0.id) }
        }
    }

    /// Moves what Claude is waiting on (a command, an agent) to the background, so the turn goes on.
    mutating func background() -> [Data] {
        guard openTurns > 0 else { return [] }
        return [HeadlessOut.background(id: HeadlessOut.backgroundPrefix + "\(nextRequest())")]
    }

    private mutating func nextRequest() -> Int {
        nextRequestNumber += 1
        return nextRequestNumber
    }

    /// Your answer to the oldest prompt, or to the one that opened at `expectedStamp` (a
    /// notification's Allow is only for the prompt it showed). Nil, with nothing sent, if that
    /// prompt is gone or the answer doesn't fit it.
    mutating func answer(_ answer: PermissionAnswer, expectedStamp: Double? = nil) -> Data? {
        guard let ask = asks.first else { return nil }
        if let expectedStamp, abs(ask.stamp - expectedStamp) >= 1 { return nil }
        guard let line = HeadlessOut.answer(ask, answer) else { return nil }
        asks.removeFirst()
        return line
    }

    /// One of Deck's requests, and the id its answer will carry. Works while Claude does too.
    mutating func request(_ request: [String: Any]) -> (id: String, line: Data) {
        let id = HeadlessOut.requestPrefix + "\(nextRequest())"
        return (id, HeadlessOut.request(request, id: id))
    }

    mutating func pruneLive(now: Date = Date()) { live.prune(now: now) }

    /// Switches its permission mode (Claude Code confirms with a status event).
    mutating func setMode(_ mode: PermissionMode) -> [Data] {
        self.mode = mode.rawValue
        return [HeadlessOut.setMode(mode, id: "deck-mode-\(nextRequest())")]
    }
}

/// Your shell's PATH, for the sessions Deck runs: a terminal session gets it from your shell, so
/// Claude's commands (node, git, uv…) find the same tools here. Read once from a login shell.
enum ShellPath {
    static let marker = "__DECK_PATH__"
    /// What the shell runs: the PATH between two markers, so anything your profile prints is ignored.
    static var probe: String { "printf '\(marker)%s\(marker)' \"$PATH\"" }

    static func extract(_ output: String) -> String? {
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return parts[1]
    }

    /// The shell's PATH (when it could be read), then the usual places, so `claude` is always found.
    static func merged(_ shell: String?, fallback: String) -> String {
        guard let shell else { return fallback }
        return shell + ":" + fallback
    }
}
