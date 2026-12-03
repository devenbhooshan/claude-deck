import AppKit

// Sessions Deck runs itself (Core/Headless.swift, Core/DeckRuns.swift) and the pieces around them:
// slash commands, the approval guard, policy attribution and the live reply in the renderer.

private func json(_ obj: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: obj) }
private func decode(_ line: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:] }
private func ev(_ obj: [String: Any], now: Date = Date(timeIntervalSince1970: 1000)) -> HeadlessEvent { HeadlessEvent.parse(json(obj), now: now) }

private let id1 = "11111111-2222-3333-4444-555555555555"
private let id2 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

private func canUseTool(_ tool: String, input: [String: Any], suggestions: [[String: Any]]? = nil,
                        description: String? = nil, id: String = "req-1") -> [String: Any] {
    var request: [String: Any] = ["subtype": "can_use_tool", "tool_name": tool, "input": input]
    if let suggestions { request["permission_suggestions"] = suggestions }
    if let description { request["description"] = description }
    return ["type": "control_request", "request_id": id, "request": request]
}

private let bashSuggestions: [[String: Any]] = [
    ["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "touch notes.txt"]], "behavior": "allow", "destination": "localSettings"],
    ["type": "addDirectories", "directories": ["/p"], "destination": "session"],
    ["type": "setMode", "mode": "acceptEdits", "destination": "session"],
]

private func ask(_ obj: [String: Any]) -> PermissionAsk {
    guard case .permission(let a) = ev(obj) else { fatalError("not a permission request") }
    return a
}

private let bashAsk = ask(canUseTool("Bash", input: ["command": "touch notes.txt", "description": "Make notes"],
                                     suggestions: bashSuggestions, description: "Make notes"))
private let questionAsk = ask(canUseTool("AskUserQuestion", input: ["questions": [
    ["question": "Tea or coffee?", "header": "Drink", "multiSelect": false,
     "options": [["label": "Tea", "description": "Leaves"], ["label": "Coffee"], ["description": "no label"]]],
    ["header": "no question text"],
]]))
private let planAsk = ask(canUseTool("ExitPlanMode", input: ["plan": "1. Do it"]))

func headlessTests() {
    test("arguments: stream-json both ways, every prompt to Deck, nothing that loosens permissions") {
        let new = HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, name: " My\u{7}name ", addDirs: ["/a b"]))!
        expectEqual(Array(new.prefix(10)), ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                                             "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio"])
        expectEqual(Array(new.dropFirst(10)), ["--session-id", id1, "--name", "Myname", "--add-dir", "/a b"])
        expectEqual(Array(HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, resume: true))!.dropFirst(10)), ["--resume", id1])
        expectEqual(Array(HeadlessCLI.arguments(HeadlessLaunch(sessionId: id2, fork: id1))!.dropFirst(10)),
                    ["--resume", id1, "--fork-session", "--session-id", id2])
        expect(HeadlessCLI.arguments(HeadlessLaunch(sessionId: "x; rm -rf /")) == nil)
        expect(HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, fork: "nope")) == nil)
        for args in [new, HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, resume: true))!] {
            for loose in ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--permission-mode", "--permission-prompts"] {
                expect(!args.contains(loose), "\(loose) must never be passed")
            }
        }
    }

    test("parse: session, title and the streaming reply") {
        expectEqual(HeadlessEvent.parse(Data("junk".utf8)), .ignored)
        expectEqual(ev(["no": "type"]), .ignored)
        expectEqual(ev(["type": "system", "subtype": "init", "session_id": id1]), .started(sessionId: id1))
        expectEqual(ev(["type": "system", "subtype": "init"]), .ignored)
        expectEqual(ev(["type": "system", "subtype": "session_title_changed", "title": "Fix login"]), .title("Fix login"))
        expectEqual(ev(["type": "system", "subtype": "session_title_changed"]), .ignored)
        expectEqual(ev(["type": "system", "subtype": "status"]), .ignored)
        let start: [String: Any] = ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]
        expectEqual(ev(["type": "stream_event", "event": start, "parent_tool_use_id": NSNull()]), .textStart)
        expectEqual(ev(["type": "stream_event", "event": ["type": "content_block_start", "content_block": ["type": "tool_use"]]]), .ignored)
        expectEqual(ev(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Hel"]]]),
                    .textDelta("Hel"))
        expectEqual(ev(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "input_json_delta", "partial_json": "{"]]]),
                    .ignored)
        expectEqual(ev(["type": "stream_event", "event": ["type": "message_stop"]]), .ignored)
        expectEqual(ev(["type": "stream_event"]), .ignored)
        // A subagent's stream isn't Claude's reply to you.
        expectEqual(ev(["type": "stream_event", "event": start, "parent_tool_use_id": "toolu_1"]), .ignored)
        let reply: [String: Any] = ["content": [["type": "text", "text": "Hello "], ["type": "tool_use", "name": "Bash"], ["type": "text", "text": "there"]]]
        expectEqual(ev(["type": "assistant", "message": reply, "parent_tool_use_id": NSNull()]), .text("Hello there"))
        expectEqual(ev(["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Bash"]]]]), .ignored)
        expectEqual(ev(["type": "assistant", "message": reply, "parent_tool_use_id": "toolu_1"]), .ignored)
        expectEqual(ev(["type": "assistant"]), .ignored)
        expectEqual(ev(["type": "user", "message": ["content": "hi"]]), .ignored)
    }

    test("parse: a tool prompt, with Always Allow limited to rules and folders") {
        expectEqual(bashAsk.requestId, "req-1")
        expectEqual(bashAsk.kind, .tool)
        expectEqual(bashAsk.rules, ["Bash(touch notes.txt)"])
        expectEqual(bashAsk.description, "Make notes")
        expectEqual(bashAsk.receivedAt, Date(timeIntervalSince1970: 1000))
        let always = try JSONSerialization.jsonObject(with: bashAsk.alwaysJSON!) as! [[String: Any]]
        expectEqual(always.map { $0["type"] as? String }, ["addRules", "addDirectories"]) // no setMode
        expectEqual(bashAsk.input["command"] as? String, "touch notes.txt")
        // A rule for the whole tool has no content; a deny suggestion isn't an Always Allow.
        let fetch = ask(canUseTool("WebFetch", input: ["url": "https://x"], suggestions: [
            ["type": "addRules", "rules": [["toolName": "WebFetch"], ["ruleContent": "no tool"]], "behavior": "allow"],
            ["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "x"]], "behavior": "deny"],
        ], description: ""))
        expectEqual(fetch.rules, ["WebFetch"])
        expect(fetch.description == nil)
        // Only a mode change on offer: no Always Allow at all.
        let edit = ask(canUseTool("Write", input: ["file_path": "/p/a.txt", "content": "hi"],
                                  suggestions: [["type": "setMode", "mode": "acceptEdits"]]))
        expect(edit.rules.isEmpty && edit.alwaysJSON == nil)
        expect(ask(canUseTool("Read", input: ["file_path": "/p/a"])).rules.isEmpty)
        // Odd shapes: no input at all, a suggestion with no type, an addRules with no rules.
        let bare = ask(["type": "control_request", "request_id": "r6", "request": [
            "subtype": "can_use_tool", "tool_name": "Bash",
            "permission_suggestions": [["behavior": "allow"], ["type": "addRules", "behavior": "allow"]],
        ]])
        expect(bare.input.isEmpty && bare.rules.isEmpty && bare.alwaysJSON == nil)
        // Input that can't be read back is shown as no input.
        let broken = PermissionAsk(requestId: "r", toolName: "Bash", inputJSON: Data("nope".utf8), kind: .tool,
                                   description: nil, rules: [], alwaysJSON: nil, receivedAt: Date())
        expect(broken.input.isEmpty)
        // Missing pieces: no tool name, another kind of request, no id.
        expectEqual(ev(["type": "control_request", "request_id": "r9", "request": ["subtype": "can_use_tool"]]), .unsupported(requestId: "r9"))
        expectEqual(ev(["type": "control_request", "request_id": "r8", "request": ["subtype": "hook_callback"]]), .unsupported(requestId: "r8"))
        expectEqual(ev(["type": "control_request", "request_id": "r7"]), .unsupported(requestId: "r7"))
        expectEqual(ev(["type": "control_request", "request": ["subtype": "can_use_tool"]]), .ignored)
        expectEqual(ev(["type": "control_cancel_request", "request_id": "req-1"]), .cancelled(requestId: "req-1"))
        expectEqual(ev(["type": "control_cancel_request"]), .ignored)
    }

    test("parse: questions and plans") {
        guard case .questions(let qs) = questionAsk.kind else { return expect(false, "not questions") }
        expectEqual(qs, [PermissionAsk.Question(question: "Tea or coffee?", header: "Drink",
                                                options: [.init(label: "Tea", description: "Leaves"), .init(label: "Coffee", description: "")],
                                                multiSelect: false)])
        let bare = ask(canUseTool("AskUserQuestion", input: ["questions": [["question": "Why?"]]]))
        expectEqual(bare.kind, .questions([.init(question: "Why?", header: "", options: [], multiSelect: false)]))
        expectEqual(ask(canUseTool("AskUserQuestion", input: [:])).kind, .questions([]))
        expectEqual(planAsk.kind, .plan("1. Do it"))
        expectEqual(ask(canUseTool("ExitPlanMode", input: [:])).kind, .plan(""))
    }

    test("parse: a turn's end, with a failure reported unless you interrupted it") {
        expectEqual(ev(["type": "result", "subtype": "success", "is_error": false, "session_id": id1]), .turnEnded(sessionId: id1, error: nil))
        expectEqual(ev(["type": "result", "subtype": "error_during_execution", "is_error": true]), .turnEnded(sessionId: nil, error: nil))
        expectEqual(ev(["type": "result", "subtype": "error_max_turns", "is_error": true, "result": "Too many turns"]),
                    .turnEnded(sessionId: nil, error: "Too many turns"))
        expectEqual(ev(["type": "result", "subtype": "x", "is_error": true, "result": "", "errors": ["Not logged in"]]),
                    .turnEnded(sessionId: nil, error: "Not logged in"))
        expectEqual(ev(["type": "result", "subtype": "x", "is_error": true]), .turnEnded(sessionId: nil, error: "Claude stopped with an error."))
        expectEqual(ev(["type": "rate_limit_event"]), .ignored)
    }

    test("a prompt as Deck shows it") {
        let t = bashAsk.tool
        expectEqual(t.id, "req-1")
        expectEqual(t.summary, "touch notes.txt")
        expectEqual(t.purpose, "Make notes")
        let edit = ask(canUseTool("Edit", input: ["file_path": "/p/a.swift", "old_string": "a", "new_string": "b"])).tool
        expectEqual(edit.summary, "/p/a.swift")
        expect(edit.diff != nil)
        // An edit with no path still shows its diff, with the request as the summary.
        let pathless = ask(canUseTool("Edit", input: ["old_string": "a", "new_string": "b"])).tool
        expect(pathless.diff != nil && pathless.summary.contains("old_string"))
        expectEqual(bashAsk.waitingFor, "permission to use Bash")
        expectEqual(questionAsk.waitingFor, "your answer")
        expectEqual(planAsk.waitingFor, "plan approval")
        expectEqual(bashAsk.stamp, 1_000_000)
    }

    test("images load as base64 by type") {
        let box = Sandbox(); defer { box.cleanup() }
        let png = box.write("shot.PNG", "png-bytes")
        expectEqual(ImagePayload.load(png), ImagePayload(mediaType: "image/png", base64: Data("png-bytes".utf8).base64EncodedString()))
        expect(ImagePayload.load(box.write("notes.txt", "x")) == nil)
        expect(ImagePayload.load(box.root.appendingPathComponent("gone.jpg")) == nil)
    }

    test("what Deck writes: messages, interrupts, refusals") {
        let plain = HeadlessOut.message("hi")
        expectEqual(plain.last, 0x0A)
        let m = decode(plain)
        expectEqual(m["type"] as? String, "user")
        expectEqual((m["message"] as? [String: Any])?["content"] as? String, "hi")
        expect(m["parent_tool_use_id"] is NSNull)
        let withImage = decode(HeadlessOut.message("look", images: [ImagePayload(mediaType: "image/png", base64: "AAA")]))
        let content = (withImage["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        expectEqual(content.map { $0["type"] as? String }, ["image", "text"])
        expectEqual((content.first?["source"] as? [String: Any])?["data"] as? String, "AAA")
        expectEqual(content.last?["text"] as? String, "look")
        let i = decode(HeadlessOut.interrupt(id: "x1"))
        expectEqual(i["request_id"] as? String, "x1")
        expectEqual((i["request"] as? [String: Any])?["subtype"] as? String, "interrupt")
        // Stop never cancels what's queued: it's sent once the turn stops.
        expect((i["request"] as? [String: Any])?["cancel_queued"] == nil)
        // A message carries the uuid Claude Code echoes back, lower case (it compares exact strings).
        let mid = UUID()
        expect(m["uuid"] == nil)
        expectEqual(decode(HeadlessOut.message("hi", id: mid))["uuid"] as? String, mid.uuidString.lowercased())
        let u = decode(HeadlessOut.unsupported(requestId: "r1"))["response"] as? [String: Any]
        expectEqual(u?["subtype"] as? String, "error")
        expectEqual(u?["request_id"] as? String, "r1")
    }

    test("answers: exactly what you chose, and nothing that doesn't fit the prompt") {
        func reply(_ a: PermissionAsk, _ answer: PermissionAnswer) -> [String: Any]? {
            HeadlessOut.answer(a, answer).map { (decode($0)["response"] as? [String: Any])?["response"] as? [String: Any] ?? [:] }
        }
        let once = reply(bashAsk, .allowOnce)!
        expectEqual(once["behavior"] as? String, "allow")
        expectEqual((once["updatedInput"] as? [String: Any])?["command"] as? String, "touch notes.txt")
        expect(once["updatedPermissions"] == nil)
        let line = decode(HeadlessOut.answer(bashAsk, .allowOnce)!)
        expectEqual((line["response"] as? [String: Any])?["request_id"] as? String, "req-1")
        let always = reply(bashAsk, .allowAlways)!
        expectEqual((always["updatedPermissions"] as? [[String: Any]])?.count, 2)
        let noRule = ask(canUseTool("Read", input: ["file_path": "/p/a"]))
        expect(reply(noRule, .allowAlways) == nil)
        let stop = reply(bashAsk, .deny(reason: nil))!
        expectEqual(stop["behavior"] as? String, "deny")
        expectEqual(stop["interrupt"] as? Bool, true)
        expectEqual(reply(bashAsk, .deny(reason: "  "))!["interrupt"] as? Bool, true)
        let told = reply(bashAsk, .deny(reason: " Use the other folder "))!
        expectEqual(told["message"] as? String, "Use the other folder")
        expectEqual(told["interrupt"] as? Bool, false)
        let answered = reply(questionAsk, .answers(["Tea or coffee?": "Tea"]))!
        expectEqual(answered["behavior"] as? String, "allow")
        expectEqual(((answered["updatedInput"] as? [String: Any])?["answers"] as? [String: String]), ["Tea or coffee?": "Tea"])
        expect(reply(questionAsk, .answers([:])) == nil)
        expect(reply(questionAsk, .answers(["Something else?": "x"])) == nil)
        expectEqual(reply(planAsk, .approvePlan)!["behavior"] as? String, "allow")
        expectEqual(reply(planAsk, .keepPlanning(feedback: nil))!["interrupt"] as? Bool, true)
        let feedback = reply(planAsk, .keepPlanning(feedback: "Add tests"))!
        expectEqual(feedback["message"] as? String, "Add tests")
        expectEqual(feedback["interrupt"] as? Bool, false)
        // Mismatches are refused, never turned into something else.
        expect(reply(planAsk, .allowOnce) == nil)
        expect(reply(questionAsk, .allowOnce) == nil)
        expect(reply(bashAsk, .approvePlan) == nil)
        expect(reply(bashAsk, .answers([:])) == nil)
        // Declining is always possible.
        expectEqual(reply(questionAsk, .deny(reason: nil))!["behavior"] as? String, "deny")
        expectEqual(reply(planAsk, .deny(reason: "No"))!["message"] as? String, "No")
    }

    test("the live reply stays until the transcript has it") {
        let t0 = Date(timeIntervalSince1970: 0)
        var live = LiveReply()
        expect(live.visible(transcript: [], now: t0) == nil)
        live.current = ""
        expect(live.visible(transcript: [], now: t0) == nil)
        live.current = "Writing"
        expectEqual(live.visible(transcript: [], now: t0), "Writing")
        live.finished = [("First   part\nhere", t0)]
        expectEqual(live.visible(transcript: [], now: t0), "First   part\nhere\n\nWriting")
        // The transcript has it (spaced a little differently): it goes.
        expectEqual(live.visible(transcript: ["First part here"], now: t0), "Writing")
        // Or it's been long enough.
        expectEqual(live.visible(transcript: [], now: t0.addingTimeInterval(LiveReply.holdFor)), "Writing")
        var copy = live
        expect(copy == live)
        copy.prune(now: t0.addingTimeInterval(1))
        expect(copy == live)
        copy.prune(now: t0.addingTimeInterval(LiveReply.holdFor))
        expect(copy.finished.isEmpty && copy != live)
        expectEqual(LiveReply.key(String(repeating: "a ", count: 100)).count, 80)
    }

    test("a session's turns: one per system/init, each ended by a result") {
        let t0 = Date(timeIntervalSince1970: 0)
        var s = HeadlessState(sessionId: id1)
        expectEqual(s.status, "idle")
        expect(s.statusSince == nil)
        expectEqual(s.apply(.ignored), [])
        _ = s.apply(.title("Fix login"))
        expectEqual(s.title, "Fix login")
        let helloId = UUID()
        expectEqual(s.send("hello", id: helloId, now: t0), [HeadlessOut.message("hello", id: helloId)])
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t0)
        // A turn that fails before it starts ends with a result and no init.
        _ = s.apply(.turnEnded(sessionId: nil, error: "Not logged in"))
        expectEqual(s.status, "idle")
        expect(s.statusSince == nil)
        expectEqual(s.lastError, "Not logged in")
        _ = s.send("again", now: t0)
        expect(s.lastError == nil)
        _ = s.apply(.started(sessionId: id2))
        expectEqual(s.sessionId, id2)
        expectEqual(s.status, "busy")
        _ = s.apply(.textStart)
        _ = s.apply(.textDelta("Hi "))
        _ = s.apply(.textDelta("there"))
        expectEqual(s.live.current, "Hi there")
        _ = s.apply(.text("Hi there"), now: t0)
        expect(s.live.current == nil)
        expectEqual(s.live.finished.map(\.text), ["Hi there"])
        _ = s.apply(.textDelta("More"))
        expectEqual(s.apply(.turnEnded(sessionId: id1, error: nil)), [])
        expectEqual(s.sessionId, id1)
        expectEqual(s.status, "idle")
        expect(s.live.current == nil)
        // A result with no turn open (nothing Deck sent) changes nothing.
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
        expectEqual(s.interrupt(), []) // nothing to stop
        _ = s.apply(.unsupported(requestId: "r1"))
        expectEqual(s.apply(.unsupported(requestId: "r1")), [HeadlessOut.unsupported(requestId: "r1")])
        s.pruneLive(now: t0.addingTimeInterval(LiveReply.holdFor))
        expect(s.live.finished.isEmpty)
    }

    test("parse: Claude Code reading Deck's messages, and answering Stop") {
        // The echo of a message Deck sent, as Claude Code reads it; tool results and plain user lines aren't.
        expectEqual(ev(["type": "user", "isReplay": true, "uuid": "ABC-1", "message": ["role": "user", "content": "hi"]]), .taken(uuid: "abc-1"))
        expectEqual(ev(["type": "user", "uuid": "abc-1", "message": ["role": "user", "content": [["type": "tool_result"]]]]), .ignored)
        expectEqual(ev(["type": "user", "isReplay": true]), .ignored)
        let ok: (String, [String: Any]) -> [String: Any] = { id, body in
            ["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]]
        }
        expectEqual(ev(ok("deck-interrupt-4", ["still_queued": ["AA-1"]])), .stopped(requestId: "deck-interrupt-4", stillQueued: ["aa-1"]))
        expectEqual(ev(ok("deck-interrupt-5", ["still_queued": []])), .stopped(requestId: "deck-interrupt-5", stillQueued: []))
        // Older Claude Code: no receipt.
        expectEqual(ev(ok("deck-interrupt-6", [:])), .stopped(requestId: "deck-interrupt-6", stillQueued: nil))
        expectEqual(ev(ok("deck-mode-8", [:])), .ignored)
        expectEqual(ev(ok("deck-background-2", [:])), .ignored)
        let failed: (String, String?) -> [String: Any] = { id, error in
            var r: [String: Any] = ["subtype": "error", "request_id": id]
            if let error { r["error"] = error }
            return ["type": "control_response", "response": r]
        }
        expectEqual(ev(failed("deck-interrupt-9", "no")), .ignored)
        expectEqual(ev(failed("deck-background-3", "Background tasks are turned off.")),
                    .requestFailed("Couldn't move it to the background. Background tasks are turned off."))
        expectEqual(ev(failed("deck-background-4", nil)), .requestFailed("Couldn't move it to the background."))
        expectEqual(ev(failed("deck-stop-task-5", "gone")), .requestFailed("Couldn't stop that task. gone"))
        expectEqual(ev(["type": "control_response", "response": ["subtype": "success", "request_id": "deck-interrupt-7"]]), .ignored)
        expectEqual(ev(["type": "control_response"]), .ignored)
    }

    test("a message sent mid-turn goes to Claude Code at once and is read at Claude's next step") {
        let t0 = Date(timeIntervalSince1970: 0)
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID()
        _ = s.send("start", id: a, now: t0)
        _ = s.apply(.started(sessionId: id1))
        expectEqual(s.send("also this", id: b), [HeadlessOut.message("also this", id: b)])
        expectEqual(s.queued.map(\.text), ["also this"])
        // The first message's own echo changes nothing; this one's means Claude read it this turn.
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(a)))
        expectEqual(s.queued.count, 1)
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(b)))
        expect(s.queued.isEmpty)
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t0)
        // One turn, one result, two messages: done.
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
    }

    test("a message sent after Claude's last step is the next turn, and the session stays working in between") {
        let t0 = Date(timeIntervalSince1970: 0), t1 = t0.addingTimeInterval(5)
        var s = HeadlessState(sessionId: id1)
        let c = UUID()
        _ = s.send("start", now: t0)
        _ = s.apply(.started(sessionId: id1))
        _ = s.send("late", id: c)
        _ = s.apply(.turnEnded(sessionId: nil, error: nil), now: t1)
        expectEqual(s.status, "busy") // Claude Code is about to start a turn with "late"
        expectEqual(s.statusSince, t1)
        _ = s.apply(.started(sessionId: id1))
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(c)))
        expectEqual(s.status, "busy")
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
        // A turn Claude Code starts by itself counts too.
        _ = s.apply(.started(sessionId: id1), now: t1)
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t1)
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
    }

    test("Stop keeps what's queued: Claude Code sends it as the next turn") {
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID(), c = UUID()
        _ = s.send("start")
        _ = s.apply(.started(sessionId: id1))
        _ = s.send("one", id: a)
        _ = s.send("two", id: b)
        let lines = s.interrupt()
        let request = decode(lines[0])
        let requestId = request["request_id"] as! String
        expect(requestId.hasPrefix(HeadlessOut.interruptPrefix))
        // Nothing is cancelled: no cancel_queued, so Claude Code keeps the queue.
        expectEqual(request["request"] as? [String: String], ["subtype": "interrupt"])
        expectEqual(s.queued.map(\.text), ["one", "two"])
        expectEqual(s.status, "busy")
        expectEqual(s.interrupt().count, 1) // a second Esc while it stops
        // Sent after the Stop, before its answer: not something that Stop could have kept.
        _ = s.send("three", id: c)
        // The stopped turn had read "one"; "two" is still queued.
        _ = s.apply(.stopped(requestId: requestId, stillQueued: [HeadlessOut.uuid(b)]))
        expectEqual(s.queued.map(\.text), ["two", "three"])
        // An answer to a Stop Deck doesn't know about, or a second one, changes nothing.
        _ = s.apply(.stopped(requestId: requestId, stillQueued: []))
        _ = s.apply(.stopped(requestId: "deck-interrupt-99", stillQueued: []))
        expectEqual(s.queued.map(\.text), ["two", "three"])
        // The interrupted turn's failure isn't reported, and the session stays working: the queue is next.
        _ = s.apply(.turnEnded(sessionId: nil, error: "interrupted"))
        expect(s.lastError == nil)
        expectEqual(s.status, "busy")
        _ = s.apply(.started(sessionId: id1))
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(b)))
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(c)))
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
    }

    test("Stop: a Claude Code that doesn't list what's still queued keeps it all queued") {
        var s = HeadlessState(sessionId: id1)
        _ = s.send("start")
        _ = s.apply(.started(sessionId: id1))
        _ = s.send("one")
        let id = decode(s.interrupt()[0])["request_id"] as! String
        _ = s.apply(.stopped(requestId: id, stillQueued: nil))
        expectEqual(s.queued.map(\.text), ["one"])
    }

    test("Background moves what Claude is waiting on to the background, only during a turn") {
        var s = HeadlessState(sessionId: id1)
        expectEqual(s.background(), []) // idle
        _ = s.send("start")
        expectEqual(s.background(), []) // its turn hasn't started
        _ = s.apply(.started(sessionId: id1))
        let lines = s.background()
        expectEqual(lines.count, 1)
        let request = decode(lines[0])
        expect((request["request_id"] as! String).hasPrefix(HeadlessOut.backgroundPrefix))
        expectEqual(request["type"] as? String, "control_request")
        // No tool_use_id: everything running in the foreground, as Ctrl+B does.
        expectEqual(request["request"] as? [String: String], ["subtype": "background_tasks"])
        // A failure changes nothing about the turn.
        _ = s.apply(.requestFailed("no"))
        expectEqual(s.status, "busy")
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.background(), [])
    }

    test("parse: Claude Code's task events (as 2.1.332 sends them)") {
        let t = Date(timeIntervalSince1970: 1000)
        let sys: ([String: Any]) -> [String: Any] = { var o = $0; o["type"] = "system"; return o }
        expectEqual(ev(sys(["subtype": "task_started", "task_id": "b1", "tool_use_id": "toolu_1", "description": "Sleep",
                            "is_backgrounded": false, "task_type": "local_bash"])),
                    .taskStarted(DeckTask(id: "b1", toolUseId: "toolu_1", kind: .command, description: "Sleep", started: t, backgrounded: false)))
        expectEqual(ev(sys(["subtype": "task_started", "task_id": "a1", "task_type": "local_agent", "is_backgrounded": true])),
                    .taskStarted(DeckTask(id: "a1", toolUseId: nil, kind: .agent, description: "", started: t, backgrounded: true)))
        expectEqual(ev(sys(["subtype": "task_started", "task_id": "w1", "task_type": "local_workflow"])),
                    .taskStarted(DeckTask(id: "w1", toolUseId: nil, kind: .other, description: "", started: t, backgrounded: false)))
        // An agent's own command ends with the agent: not listed.
        expectEqual(ev(sys(["subtype": "task_started", "task_id": "b2", "owned_by_subagent": true, "task_type": "local_bash"])), .ignored)
        expectEqual(ev(sys(["subtype": "task_started"])), .ignored)
        expectEqual(ev(sys(["subtype": "task_updated", "task_id": "b1", "patch": ["is_backgrounded": true]])), .taskBackgrounded(id: "b1"))
        expectEqual(ev(sys(["subtype": "task_updated", "task_id": "b1", "patch": ["status": "killed"]])), .ignored)
        expectEqual(ev(sys(["subtype": "task_notification", "task_id": "b1", "status": "completed",
                            "summary": "Background command \"Sleep\" completed (exit code 0)"])),
                    .taskEnded(id: "b1", status: "completed", summary: "Background command \"Sleep\" completed (exit code 0)"))
        expectEqual(ev(sys(["subtype": "task_notification", "task_id": "b1", "status": "stopped", "summary": ""])),
                    .taskEnded(id: "b1", status: "stopped", summary: nil))
        expectEqual(ev(sys(["subtype": "task_notification", "task_id": "b1"])), .ignored)
        expectEqual(ev(sys(["subtype": "background_tasks_changed", "tasks": [["task_id": "b1", "task_type": "local_bash"], ["x": 1]]])),
                    .backgroundTasks(["b1"]))
        expectEqual(ev(sys(["subtype": "background_tasks_changed"])), .ignored)
    }

    test("tasks: what's in the background, how each ended, and Stop") {
        let t = Date(timeIntervalSince1970: 1000)
        func task(_ id: String, _ kind: DeckTask.Kind = .command, bg: Bool = false) -> DeckTask {
            DeckTask(id: id, toolUseId: "toolu_" + id, kind: kind, description: id, started: t, backgrounded: bg)
        }
        var s = HeadlessState(sessionId: id1)
        _ = s.send("go")
        _ = s.apply(.started(sessionId: id1))
        _ = s.apply(.taskStarted(task("fg")))
        _ = s.apply(.taskStarted(task("b1")))
        _ = s.apply(.taskStarted(task("a1", .agent, bg: true)))
        expectEqual(s.inBackground.map(\.id), ["a1"])
        // A repeated start replaces it rather than listing it twice.
        _ = s.apply(.taskStarted(task("a1", .agent, bg: true)))
        expectEqual(s.tasks.map(\.id), ["fg", "b1", "a1"])
        _ = s.apply(.taskBackgrounded(id: "b1"))
        _ = s.apply(.taskBackgrounded(id: "nope"))
        expectEqual(s.inBackground.map(\.id), ["b1", "a1"])
        // A foreground task that ends is dropped: its card has its result.
        _ = s.apply(.taskEnded(id: "fg", status: "completed", summary: nil))
        _ = s.apply(.taskEnded(id: "nope", status: "completed", summary: nil))
        expectEqual(s.tasks.map(\.id), ["b1", "a1"])
        // Stop: only a task that's still running.
        let stop = decode(s.stopTask("a1")[0])
        expect((stop["request_id"] as! String).hasPrefix(HeadlessOut.stopTaskPrefix))
        expectEqual(stop["request"] as? [String: String], ["subtype": "stop_task", "task_id": "a1"])
        expectEqual(s.stopTask("nope"), [])
        _ = s.apply(.taskEnded(id: "a1", status: "stopped", summary: "Agent stopped"))
        expectEqual(s.stopTask("a1"), [])
        expectEqual(s.tasks.last?.state, .stopped)
        expectEqual(s.tasks.last?.summary, "Agent stopped")
        _ = s.apply(.taskStarted(task("b2", bg: true)))
        _ = s.apply(.taskEnded(id: "b2", status: "failed", summary: nil))
        expectEqual(s.tasks.last?.state, .failed)
        // The full list: one that left it without a notice has ended; one in it is in the background.
        _ = s.apply(.taskStarted(task("b3")))
        _ = s.apply(.backgroundTasks(["b3"]))
        expectEqual(s.inBackground.map(\.id), ["b3"])
        expectEqual(s.tasks.first { $0.id == "b1" }?.state, .finished)
        // Ended tasks are kept for their cards, up to a limit, oldest dropped first.
        for i in 0..<(HeadlessState.keptEnded + 5) {
            _ = s.apply(.taskStarted(task("x\(i)", bg: true)))
            _ = s.apply(.taskEnded(id: "x\(i)", status: "completed", summary: nil))
        }
        expectEqual(s.tasks.filter { $0.state != .running }.count, HeadlessState.keptEnded)
        expect(!s.tasks.contains { $0.id == "b1" })
        expectEqual(s.inBackground.map(\.id), ["b3"])
    }

    test("a tool card says how its task in the background is doing, with Stop while it runs") {
        let r = TranscriptRenderer(width: 700, cwd: "/p", expanded: [])
        let t = Date(timeIntervalSince1970: 1000)
        let calls = [ToolCall(id: "toolu_1", name: "Bash", summary: "sleep 60"), ToolCall(id: "toolu_2", name: "Agent", summary: "look"),
                     ToolCall(id: "toolu_3", name: "Bash", summary: "make", purpose: "Build it"), ToolCall(id: "toolu_4", name: "Bash", summary: "ls")]
        var c = TranscriptContent(blocks: [.tools(calls)], results: ["toolu_1": ToolResult(text: "Command was manually backgrounded", isError: false),
                                                                     "toolu_4": ToolResult(text: "a", isError: false)],
                                  queued: [], outgoing: [], cwd: "/p", status: .busy, openToolId: nil, loaded: true)
        let before = c.signature
        var agent = DeckTask(id: "a1", toolUseId: "toolu_2", kind: .agent, description: "look", started: t, backgrounded: true)
        c.tasks = ["toolu_1": DeckTask(id: "b1", toolUseId: "toolu_1", kind: .command, description: "sleep", started: t, backgrounded: true),
                   "toolu_2": agent,
                   "toolu_3": DeckTask(id: "b3", toolUseId: "toolu_3", kind: .command, description: "make", started: t, backgrounded: true,
                                       state: .finished, summary: "completed (exit code 0)"),
                   "toolu_4": DeckTask(id: "b4", toolUseId: "toolu_4", kind: .command, description: "ls", started: t, backgrounded: false)]
        expect(c.signature != before)
        let out = r.render(c)
        let s = out.string
        expectEqual(s.components(separatedBy: "In background").count, 3)
        expect(s.contains("Finished in background"))
        expect(!s.contains("Stopped"))
        // Each running task's Stop is its own link; the rest of the row still expands the card.
        var stops: [URL] = []
        var rows = 0
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length)) { v, range, _ in
            guard let url = v as? URL else { return }
            if url.host == "stop-task" {
                stops.append(url)
                expectEqual((out.string as NSString).substring(with: range), TranscriptRenderer.stopTaskLabel)
            }
            if url.host == "tool" { rows += 1 }
        }
        expectEqual(stops, [TranscriptRenderer.stopTaskLink("b1"), TranscriptRenderer.stopTaskLink("a1")])
        expect(rows >= 4)
        // How it ended shows on hover; a row with a description keeps the badge's own hint.
        var tips: [String] = []
        out.enumerateAttribute(.toolTip, in: NSRange(location: 0, length: out.length)) { v, _, _ in if let v = v as? String { tips.append(v) } }
        expect(tips.contains("completed (exit code 0)"))
        expect(tips.contains("Stop this agent and what it started") && tips.contains("Stop this command"))
        expect(tips.contains("make"))
        agent.state = .stopped
        c.tasks["toolu_2"] = agent
        expect(r.render(c).string.contains("Stopped"))
        agent.state = .failed
        c.tasks["toolu_2"] = agent
        expect(r.render(c).string.contains("Failed in background"))
    }

    test("a long tool row gives way to its status, which is never cut off") {
        // Deven's card: a description too long for the column cut the row's end, status and all.
        let call = ToolCall(id: "toolu_1", name: "Bash", summary: "for i in $(seq 1 36); do echo tick; sleep 5; done",
                            purpose: "Run a 3-minute ticking loop to test the background row")
        var c = TranscriptContent(blocks: [.tools([call, ToolCall(id: "toolu_2", name: "Bash", summary: String(repeating: "x", count: 200))])],
                                  results: [call.id: ToolResult(text: "backgrounded", isError: false), "toolu_2": ToolResult(text: "", isError: false)],
                                  queued: [], outgoing: [], cwd: "/p", status: .busy, openToolId: nil, loaded: true)
        c.tasks = [call.id: DeckTask(id: "b1", toolUseId: call.id, kind: .command, description: "loop", started: Date(), backgrounded: true)]
        let rows = { (width: CGFloat) in
            TranscriptRenderer(width: width, cwd: "/p", expanded: []).render(c).string.split(separator: "\n").filter { $0.contains("\t") }.map(String.init)
        }
        // Wide: the whole description.
        expect(rows(900)[0].hasSuffix("\tRun a 3-minute ticking loop to test the background row\tIn background  Stop"))
        // Narrow: the description is cut, the status kept whole, and the row fits on its line.
        let narrow = rows(420)
        expect(narrow[0].hasSuffix("…\tIn background  Stop"), narrow[0])
        expect(narrow[1].hasSuffix("…\t✓"), narrow[1])
        let tv = ColumnTextView(frame: .zero)
        tv.setFrameSize(NSSize(width: 420 + 56, height: 200))
        let text = TranscriptRenderer(width: tv.columnWidth, cwd: "/p", expanded: []).render(c)
        tv.textStorage!.setAttributedString(text)
        tv.layoutManager!.ensureLayout(for: tv.textContainer!)
        let badge = tv.layoutManager!.glyphIndexForCharacter(at: (text.string as NSString).range(of: "In background").location)
        expectEqual(tv.layoutManager!.truncatedGlyphRange(inLineFragmentForGlyphAt: badge).location, NSNotFound)
    }

    test("fitted: whole when it fits, else the longest start that fits, with …") {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        expectEqual(TranscriptRenderer.fitted("short", attrs, width: 500).string, "short")
        let cut = TranscriptRenderer.fitted("a fairly long description of a step", attrs, width: 80)
        expect(cut.string.hasSuffix("…") && cut.size().width <= 80, cut.string)
        expect(!cut.string.contains(" …")) // no space before the …
        expectEqual(TranscriptRenderer.fitted("anything", attrs, width: 0).string, "…")
    }

    test("a tool card's Stop stops its task") {
        let ctl = TranscriptTextController(openURL: { _ in true })
        let tv = NSTextView()
        var stopped: [String] = []
        expect(ctl.textView(tv, clickedOnLink: TranscriptRenderer.stopTaskLink("b1"), at: 0)) // nothing to call yet
        ctl.onStopTask = { stopped.append($0) }
        expect(ctl.textView(tv, clickedOnLink: TranscriptRenderer.stopTaskLink("b1"), at: 0))
        expectEqual(stopped, ["b1"])
    }

    test("prompts: waiting, withdrawn, and answered only as you chose") {
        var s = HeadlessState(sessionId: id1)
        _ = s.send("go")
        _ = s.apply(.permission(bashAsk))
        _ = s.apply(.permission(planAsk))
        expectEqual(s.status, "waiting")
        expectEqual(s.statusSince, bashAsk.receivedAt)
        // A notification's Allow for another prompt does nothing.
        expect(s.answer(.allowOnce, expectedStamp: 5) == nil)
        // An answer that doesn't fit leaves the prompt open.
        expect(s.answer(.approvePlan) == nil)
        expectEqual(s.asks.count, 2)
        expect(s.answer(.allowOnce, expectedStamp: bashAsk.stamp) != nil)
        expectEqual(s.asks.map(\.requestId), [planAsk.requestId])
        _ = s.apply(.cancelled(requestId: planAsk.requestId))
        expect(s.asks.isEmpty)
        expect(s.answer(.allowOnce) == nil)
        _ = s.apply(.permission(bashAsk))
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expect(s.asks.isEmpty) // a prompt doesn't outlive its turn
    }

    test("nothing Claude Code sends is ever answered with an allow") {
        var s = HeadlessState(sessionId: id1)
        _ = s.send("go")
        var written: [Data] = []
        let events: [HeadlessEvent] = [
            .started(sessionId: id1), .title("t"), .textStart, .textDelta("x"), .text("x"),
            .permission(bashAsk), .permission(questionAsk), .permission(planAsk), .cancelled(requestId: "req-1"),
            .unsupported(requestId: "r2"), .ignored, .turnEnded(sessionId: id1, error: nil),
        ]
        for e in events + events { written += s.apply(e) }
        for line in written {
            let text = String(decoding: line, as: UTF8.self)
            expect(!text.contains("\"allow\""), "an event produced an allow: \(text)")
        }
    }
}

func deckRunTests() {
    test("the list of sessions Deck runs: recorded, updated, offered back after a quit") {
        let box = Sandbox(); defer { box.cleanup() }
        expect(DeckRuns.all().isEmpty)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        DeckRuns.record(DeckRun(sessionId: id1, cwd: "/p", name: "One", startedAt: t0))
        DeckRuns.record(DeckRun(sessionId: id2, cwd: "/q", name: nil, startedAt: t0.addingTimeInterval(60)))
        // Recording again keeps the name you gave unless there's a new one.
        DeckRuns.record(DeckRun(sessionId: id1, cwd: "/p", name: nil, startedAt: t0.addingTimeInterval(999)))
        expectEqual(DeckRuns.all().count, 2)
        expectEqual(DeckRuns.all().first?.name, "One")
        expectEqual(DeckRuns.all().first?.startedAt, t0)
        expectEqual(DeckRuns.ids, [id1, id2])
        expect(DeckRuns.toResume.isEmpty)
        DeckRuns.setResumeOnLaunch([id1, id2])
        expectEqual(DeckRuns.toResume.map(\.sessionId), [id2, id1]) // newest first
        DeckRuns.record(DeckRun(sessionId: id2, cwd: "/q", name: "Two", startedAt: t0))
        expectEqual(DeckRuns.toResume.map(\.sessionId), [id1])
        DeckRuns.setResumeOnLaunch([])
        expect(DeckRuns.toResume.isEmpty)
        DeckRuns.forget(id2)
        expectEqual(DeckRuns.ids, [id1])
        box.write("deckruns/deck-runs.json", "nope")
        expect(DeckRuns.all().isEmpty)
    }
    test("the list keeps the newest sessions past its limit") {
        let box = Sandbox(); defer { box.cleanup() }
        let saved = DeckRuns.limit; defer { DeckRuns.limit = saved }
        DeckRuns.limit = 2
        for (i, id) in [id1, id2, "99999999-2222-3333-4444-555555555555"].enumerated() {
            DeckRuns.record(DeckRun(sessionId: id, cwd: "/p", name: nil, startedAt: Date(timeIntervalSince1970: Double(i))))
        }
        expectEqual(Set(DeckRuns.all().map(\.sessionId)), [id2, "99999999-2222-3333-4444-555555555555"])
    }
}

func deckRunSurroundTests() {
    test("slash commands in a session Deck runs") {
        expectEqual(CommandCatalog.headlessAction(of: " /exit "), .end)
        expectEqual(CommandCatalog.headlessAction(of: "/quit now"), .end)
        expectEqual(CommandCatalog.headlessAction(of: "/resume"), .history)
        expectEqual(CommandCatalog.headlessAction(of: "/compact"), .send)
        expectEqual(CommandCatalog.headlessAction(of: "exit"), .send)
        expectEqual(CommandCatalog.headlessAction(of: ""), .send)
    }
    test("a session Deck runs can answer any tool prompt in place") {
        var s = Session(sessionId: id1, pid: 1, cwd: "/p", name: nil, title: nil, status: .waiting,
                        waitingFor: "permission to use Frobnicate", updatedAt: Date(), transcriptURL: nil)
        s.pendingTool = ToolCall(id: "r", name: "Frobnicate", summary: "x")
        expect(!PromptGuard.canAnswerHere(s))
        s.isDeckRun = true
        expect(PromptGuard.canAnswerHere(s))
        s.waitingFor = "your answer"
        expect(!PromptGuard.canAnswerHere(s)) // questions have their own card
    }
    test("policies: which calls a policy let through, by name") {
        let box = Sandbox(); defer { box.cleanup() }
        let mine = PolicyRule(id: "mine", name: "Tests are fine", tools: ["Bash"], pattern: "^npm test", except: nil, decision: .allow, message: "ok")
        let settings = PolicySettings(rules: [mine])
        func event(_ rule: String, _ decision: PolicyDecision, _ call: String?) -> PolicyEvent {
            PolicyEvent(at: Date(), session: "s", cwd: "/p", tool: "Bash", rule: rule, decision: decision, subject: "x", toolUseId: call)
        }
        let allowed = Policies.allowedCalls([event("mine", .allow, "t1"), event("gone", .allow, "t2"), event("mine", .allow, nil),
                                             event("block-sudo", .deny, "t3"), event(Policies.builtins[0].id, .allow, "t4")],
                                            settings: settings)
        expectEqual(allowed, ["t1": "Tests are fine", "t2": "gone", "t4": Policies.builtins[0].name])
        // A rule of yours that reuses a built-in's id: the built-in's name (it's checked first).
        var clash = mine
        clash.id = Policies.builtins[0].id
        expectEqual(Policies.allowedCalls([event(clash.id, .allow, "t5")], settings: PolicySettings(rules: [clash])),
                    ["t5": Policies.builtins[0].name])
        // The checker records which call it decided.
        let call = #"{"hook_event_name":"PreToolUse","session_id":"s1","tool_use_id":"toolu_9","tool_name":"Bash","tool_input":{"command":"sudo ls"}}"#
        _ = Policies.check(Data(call.utf8))
        expectEqual(Policies.recent().first?.toolUseId, "toolu_9")
        // Older log lines have no call id.
        box.write("policies/policy-log.jsonl", #"{"at":"2026-01-01T00:00:00Z","cwd":"","decision":"allow","rule":"r","session":"s","subject":"x","tool":"Bash"}"# + "\n")
        expect(Policies.recent().first?.toolUseId == nil)
    }
    test("the renderer shows the live reply and the policy that allowed a call") {
        let r = TranscriptRenderer(width: 700, cwd: "/p", expanded: [])
        var c = TranscriptContent(blocks: [.tools([ToolCall(id: "t1", name: "Bash", summary: "npm test"),
                                                   ToolCall(id: "t2", name: "Bash", summary: "ls")])],
                                  results: [:], queued: [], outgoing: [], cwd: "/p", status: .busy, openToolId: nil, loaded: true)
        let before = c.signature
        c.live = "Streaming **now**"
        c.policyAllowed = ["t1": "Tests are fine"]
        expect(c.signature != before)
        let s = r.render(c).string
        expect(s.contains("Streaming now"))
        expect(s.contains("Allowed by policy \u{201C}Tests are fine\u{201D}"))
        expectEqual(s.components(separatedBy: "Allowed by policy").count, 2) // only the call it allowed
    }
}

func shellPathTests() {
    test("your shell's PATH, between markers, with the usual places after it") {
        expectEqual(ShellPath.extract("motd\n\(ShellPath.marker)/a:/b\(ShellPath.marker)"), "/a:/b")
        expect(ShellPath.extract("nothing") == nil)
        expect(ShellPath.extract("\(ShellPath.marker)\(ShellPath.marker)") == nil)
        expect(ShellPath.probe.contains(ShellPath.marker) && ShellPath.probe.contains("$PATH"))
        expectEqual(ShellPath.merged("/a", fallback: "/usr/bin"), "/a:/usr/bin")
        expectEqual(ShellPath.merged(nil, fallback: "/usr/bin"), "/usr/bin")
    }
}

func deckRunLoaderTests() {
    test("a running session Deck runs, as the sidebar shows it") {
        let box = Sandbox(); defer { box.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func snap(_ status: String, ask: PermissionAsk? = nil, id: String = id1) -> DeckRunSnapshot {
            DeckRunSnapshot(sessionId: id, pid: 42, cwd: "/p/app", name: "Mine", title: "Named by Claude",
                            startedAt: t0, status: status, statusSince: t0, ask: ask)
        }
        let (busy, _) = SessionLoader.deckRun(snap("busy"), cache: [:])
        expect(busy.isDeckRun && busy.isLive && busy.canDrive)
        expectEqual(busy.status, .busy)
        expectEqual(busy.title, "Named by Claude") // no transcript yet
        expectEqual(busy.updatedAt, t0)
        expect(busy.transcriptURL == nil)
        expectEqual(SessionLoader.deckRun(snap("idle"), cache: [:]).0.status, .idle)
        let (waiting, _) = SessionLoader.deckRun(snap("waiting", ask: bashAsk), cache: [:])
        expectEqual(waiting.status, .waiting)
        expectEqual(waiting.waitingFor, "permission to use Bash")
        expectEqual(waiting.pendingTool?.summary, "touch notes.txt")
        expectEqual(waiting.pendingRules, ["Bash(touch notes.txt)"])
        expect(PromptGuard.canAnswerHere(waiting))
        // A question isn't a tool prompt: no Allow / Deny, its own card.
        let (asking, _) = SessionLoader.deckRun(snap("waiting", ask: questionAsk), cache: [:])
        expect(asking.pendingTool == nil && !PromptGuard.canAnswerHere(asking))
        // Its tasks: those in the background are what the bar's chip lists.
        var withTasks = snap("busy")
        withTasks.tasks = [DeckTask(id: "b1", toolUseId: nil, kind: .command, description: "sleep", started: t0, backgrounded: true),
                           DeckTask(id: "b2", toolUseId: nil, kind: .command, description: "ls", started: t0, backgrounded: false)]
        let tasked = SessionLoader.deckRun(withTasks, cache: [:]).0
        expectEqual(tasked.deckTasks.count, 2)
        expectEqual(tasked.inBackground.map(\.id), ["b1"])
        // Once it has a transcript, its title and activity come from there.
        box.jsonl("claude/projects/-p-app/\(id2).jsonl", [
            ["type": "custom-title", "customTitle": "From transcript", "sessionId": id2],
            ["type": "user", "cwd": "/p/app", "entrypoint": "sdk-cli", "message": ["role": "user", "content": "hi"]],
        ])
        let (written, _) = SessionLoader.deckRun(snap("idle", id: id2), cache: [:])
        expect(written.transcriptURL != nil && written.activeAt != nil)
        expectEqual(written.updatedAt, written.activeAt!)
    }
    test("Recent lists the headless transcripts Deck ran, and only those") {
        let box = Sandbox(); defer { box.cleanup() }
        box.jsonl("claude/projects/p/\(id1).jsonl", [["type": "user", "cwd": "/p", "entrypoint": "sdk-cli"]])
        box.jsonl("claude/projects/p/\(id2).jsonl", [["type": "user", "cwd": "/p", "entrypoint": "sdk-cli"]])
        let recent = SessionLoader.loadRecent(excluding: [], cache: [:], deckRuns: [id1])
        expectEqual(recent.map(\.sessionId), [id1])
        expect(recent.first?.isDeckRun == true)
        expect(SessionLoader.loadRecent(excluding: [], cache: [:]).isEmpty)
    }
}

func permissionModeTests() {
    test("modes: the four Deck offers, by Claude Code's names; never bypass or don't-ask") {
        expectEqual(PermissionMode.allCases.map(\.rawValue), ["auto", "default", "acceptEdits", "plan"])
        expectEqual(PermissionMode.allCases.map(\.label), ["Auto", "Ask", "Accept Edits", "Plan"])
        expect(PermissionMode.allCases.allSatisfy { !$0.explanation.isEmpty && $0.id == $0.rawValue })
        expectEqual(PermissionMode(claudeCode: "default"), .ask)
        expect(PermissionMode(claudeCode: "bypassPermissions") == nil)
        expect(PermissionMode(claudeCode: "dontAsk") == nil)
        expect(PermissionMode(claudeCode: nil) == nil)
    }
    test("a launch passes its mode; none leaves Claude Code's default") {
        let auto = HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, resume: true, mode: .auto))!
        expectEqual(Array(auto.suffix(2)), ["--permission-mode", "auto"])
        expectEqual(Array(HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, mode: .ask))!.suffix(2)), ["--permission-mode", "default"])
        expect(!HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1))!.contains("--permission-mode"))
    }
    test("Claude in Chrome: --chrome when Claude Code's \"Enabled by default\" is on, which -p ignores") {
        let box = Sandbox(); defer { box.cleanup() }
        expect(!HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1))!.contains("--chrome"))
        expectEqual(HeadlessCLI.arguments(HeadlessLaunch(sessionId: id1, resume: true, chrome: true))!.last, "--chrome")
        expect(!ClaudeGlobalConfig.chromeByDefault) // no ~/.claude.json
        box.write(".claude.json", "not json")
        expect(!ClaudeGlobalConfig.chromeByDefault)
        box.write(".claude.json", #"{"claudeInChromeDefaultEnabled":"yes"}"#)
        expect(!ClaudeGlobalConfig.chromeByDefault)
        box.write(".claude.json", #"{"claudeInChromeDefaultEnabled":false}"#)
        expect(!ClaudeGlobalConfig.chromeByDefault)
        box.write(".claude.json", #"{"numStartups":3,"claudeInChromeDefaultEnabled":true}"#)
        expect(ClaudeGlobalConfig.chromeByDefault)
    }
    test("the mode Claude Code reports, and switching it") {
        expectEqual(ev(["type": "system", "subtype": "init", "session_id": id1, "permissionMode": "auto"]), .started(sessionId: id1, mode: "auto"))
        expectEqual(ev(["type": "system", "subtype": "status", "permissionMode": "plan"]), .mode("plan"))
        expectEqual(ev(["type": "system", "subtype": "status", "status": "requesting"]), .ignored)
        var s = HeadlessState(sessionId: id1)
        _ = s.apply(.started(sessionId: id1))
        expect(s.mode == nil)
        _ = s.apply(.started(sessionId: id1, mode: "auto"))
        expectEqual(s.mode, "auto")
        _ = s.apply(.mode("plan"))
        expectEqual(s.mode, "plan")
        let lines = s.setMode(.acceptEdits)
        expectEqual(s.mode, "acceptEdits")
        let req = decode(lines[0])["request"] as? [String: Any]
        expectEqual(req?["subtype"] as? String, "set_permission_mode")
        expectEqual(req?["mode"] as? String, "acceptEdits")
        expect(!String(decoding: lines[0], as: UTF8.self).contains("\"allow\""))
    }
    test("a session's last mode, from its transcript") {
        let box = Sandbox(); defer { box.cleanup() }
        expect(SessionLoader.lastPermissionMode(nil) == nil)
        let url = box.jsonl("t.jsonl", [["type": "user", "permissionMode": "default"], ["type": "user", "permissionMode": "auto"], ["type": "assistant"]])
        expectEqual(SessionLoader.lastPermissionMode(url), .auto)
        let bypass = box.jsonl("b.jsonl", [["type": "user", "permissionMode": "bypassPermissions"]])
        expect(SessionLoader.lastPermissionMode(bypass) == nil) // not one Deck offers
        expect(SessionLoader.lastPermissionMode(box.jsonl("n.jsonl", [["type": "user"]])) == nil)
        // The sidebar shows a running session's mode.
        let snap = DeckRunSnapshot(sessionId: id1, pid: 1, cwd: "/p", name: nil, title: nil, startedAt: Date(),
                                   status: "idle", statusSince: nil, ask: nil, mode: "auto")
        expectEqual(SessionLoader.deckRun(snap, cache: [:]).0.permissionMode, "auto")
    }
}
