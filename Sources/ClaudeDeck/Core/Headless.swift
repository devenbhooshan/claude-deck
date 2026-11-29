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

/// A message you sent while Claude was working, that Claude hasn't read yet. Claude Code takes it in
/// at its next step, as it does with what you type in the terminal mid-turn (`sent`); a Claude Code
/// that can't take it back (no `interrupt_cancel_queued_v1`) gets it only once the turn ends.
/// Either way you can still take it back.
struct HeldMessage: Equatable, Identifiable {
    let id: UUID
    let text: String
    let images: [ImagePayload]
    /// It's with Claude Code, waiting for its next step; else Deck holds it until the turn ends.
    var sent: Bool
}

/// Something to tell you that came out of a later line from Claude Code.
enum HeadlessNote: Equatable {
    /// Stop cancelled these messages before Claude read them: back to the message box.
    case returned([String])
    /// Claude had read this one before you took it back, so it's part of the turn.
    case alreadyRead(String)
}

/// What Claude Code sent, one stdout line at a time.
enum HeadlessEvent: Equatable {
    /// The session (or a turn) started; `mode` is its permission mode as Claude Code reports it.
    /// `queuesMidTurn`: it takes messages sent during a turn at its next step and can take them back.
    case started(sessionId: String, mode: String? = nil, queuesMidTurn: Bool = false)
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
    /// Its answer to Deck's `interrupt`: the queued messages it cancelled, by uuid.
    case stopped(requestId: String, cancelled: [String])
    /// Its answer to Deck's `cancel_async_message`: false if the message had already been read.
    case withdrawn(requestId: String, cancelled: Bool)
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
            case "init":
                let queues = (obj["capabilities"] as? [String] ?? []).contains("interrupt_cancel_queued_v1")
                return (obj["session_id"] as? String).map {
                    .started(sessionId: $0, mode: obj["permissionMode"] as? String, queuesMidTurn: queues)
                } ?? .ignored
            case "status": return (obj["permissionMode"] as? String).map { .mode($0) } ?? .ignored
            case "session_title_changed": return (obj["title"] as? String).map { .title($0) } ?? .ignored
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
            guard let response = obj["response"] as? [String: Any], response["subtype"] as? String == "success",
                  let id = response["request_id"] as? String, let body = response["response"] as? [String: Any] else { return .ignored }
            if id.hasPrefix(HeadlessOut.interruptPrefix) {
                return .stopped(requestId: id, cancelled: (body["cancelled"] as? [String] ?? []).map { $0.lowercased() })
            }
            if id.hasPrefix(HeadlessOut.withdrawPrefix) { return .withdrawn(requestId: id, cancelled: body["cancelled"] as? Bool == true) }
            return .ignored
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
    static let withdrawPrefix = "deck-withdraw-"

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

    /// Takes back a message Claude Code is holding for its next step.
    static func withdraw(_ id: UUID, requestId: String) -> Data {
        line(["type": "control_request", "request_id": requestId, "request": ["subtype": "cancel_async_message", "message_uuid": uuid(id)]])
    }

    static func setMode(_ mode: PermissionMode, id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "set_permission_mode", "mode": mode.rawValue]])
    }

    /// `cancelQueued`: the messages waiting for its next step are cancelled too, not run as a new turn.
    static func interrupt(id: String, cancelQueued: Bool = false) -> Data {
        var request: [String: Any] = ["subtype": "interrupt"]
        if cancelQueued { request["cancel_queued"] = true }
        return line(["type": "control_request", "request_id": id, "request": request])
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
    /// A turn is in progress: from sending a message until Claude Code reports the turn ended.
    private(set) var busy = false
    /// When the current turn (or, while one waits, the oldest prompt) began.
    private(set) var since: Date?
    /// Prompts waiting for you, oldest first.
    private(set) var asks: [PermissionAsk] = []
    /// Messages you sent while Claude was working that it hasn't read yet, oldest first.
    private(set) var held: [HeldMessage] = []
    /// Claude Code takes what you send mid-turn at its next step (see `HeldMessage`).
    private(set) var queuesMidTurn = false
    /// What to tell you, from Claude Code's answers to Stop and take-back (`takeNotes`).
    private(set) var notes: [HeadlessNote] = []
    /// Messages a Stop or take-back asked Claude Code to cancel, by request id, until it answers.
    private var stopping: [String: [HeldMessage]] = [:]
    private var withdrawing: [String: HeldMessage] = [:]
    private(set) var live = LiveReply()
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
        case let .started(id, mode, queues):
            sessionId = id
            if let mode { self.mode = mode }
            if queues && !queuesMidTurn {
                queuesMidTurn = true
                // What you sent before Deck knew can go to Claude Code now.
                return held.indices.filter { !held[$0].sent }.map { i in
                    held[i].sent = true
                    return HeadlessOut.message(held[i].text, images: held[i].images, id: held[i].id)
                }
            }
        case .taken(let uuid):
            held.removeAll { HeadlessOut.uuid($0.id) == uuid }
            // A message that was waiting when the last turn ended starts the next one.
            if !busy { busy = true; since = now }
        case let .stopped(requestId, cancelled):
            let returned = (stopping.removeValue(forKey: requestId) ?? []).filter { cancelled.contains(HeadlessOut.uuid($0.id)) }
            if !returned.isEmpty { notes.append(.returned(returned.map(\.text))) }
        case let .withdrawn(requestId, cancelled):
            if let m = withdrawing.removeValue(forKey: requestId), !cancelled { notes.append(.alreadyRead(m.text)) }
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
            busy = false
            since = nil
            asks = []
            live.current = nil
            lastError = interrupting ? nil : error
            interrupting = false
            if held.contains(where: \.sent) {
                // Claude Code starts the next turn with what's still waiting for it.
                busy = true
                since = now
            } else if !held.isEmpty {
                // The next message Deck held meanwhile starts the next turn.
                let next = held.removeFirst()
                return begin(next.text, images: next.images, id: next.id, now: now)
            }
        case .ignored:
            break
        }
        return []
    }

    /// Your message: sent now. While Claude works it waits for Claude's next step (or, for a
    /// Claude Code that can't take it back, for the turn to end) and shows as queued until read.
    mutating func send(_ text: String, images: [ImagePayload] = [], id: UUID = UUID(), now: Date = Date()) -> [Data] {
        guard !busy else {
            held.append(HeldMessage(id: id, text: text, images: images, sent: queuesMidTurn))
            return queuesMidTurn ? [HeadlessOut.message(text, images: images, id: id)] : []
        }
        return begin(text, images: images, id: id, now: now)
    }

    private mutating func begin(_ text: String, images: [ImagePayload], id: UUID, now: Date) -> [Data] {
        busy = true
        since = now
        lastError = nil
        return [HeadlessOut.message(text, images: images, id: id)]
    }

    /// Takes a queued message back: the lines to write (asking Claude Code to cancel it, if it has
    /// it), or nil if Claude has already read it. If Claude reads it before the cancel arrives,
    /// `notes` says so.
    mutating func removeHeld(_ id: UUID) -> [Data]? {
        guard let i = held.firstIndex(where: { $0.id == id }) else { return nil }
        let m = held.remove(at: i)
        guard m.sent else { return [] }
        let requestId = HeadlessOut.withdrawPrefix + "\(nextRequest())"
        withdrawing[requestId] = m
        return [HeadlessOut.withdraw(m.id, requestId: requestId)]
    }

    /// Stops the current turn. The messages you'd queued come back (for the message box), as
    /// Claude Code does with what you queued when you press Esc: those Deck held at once, those
    /// Claude Code had in `notes` once it confirms it cancelled them (one it had read stays read).
    mutating func interrupt() -> (lines: [Data], returned: [HeldMessage]) {
        guard busy else { return ([], []) }
        let requestId = HeadlessOut.interruptPrefix + "\(nextRequest())"
        let sent = held.filter(\.sent)
        if !sent.isEmpty { stopping[requestId] = sent }
        let returned = held.filter { !$0.sent }
        held = []
        interrupting = true
        return ([HeadlessOut.interrupt(id: requestId, cancelQueued: queuesMidTurn)], returned)
    }

    /// What there is to tell you (`notes`), once.
    mutating func takeNotes() -> [HeadlessNote] {
        defer { notes = [] }
        return notes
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
