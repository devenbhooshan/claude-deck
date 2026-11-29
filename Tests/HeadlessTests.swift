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
        expect((i["request"] as? [String: Any])?["cancel_queued"] == nil)
        expectEqual((decode(HeadlessOut.interrupt(id: "x2", cancelQueued: true))["request"] as? [String: Any])?["cancel_queued"] as? Bool, true)
        // A message carries the uuid Claude Code echoes back, lower case (it compares exact strings).
        let mid = UUID()
        expect(m["uuid"] == nil)
        expectEqual(decode(HeadlessOut.message("hi", id: mid))["uuid"] as? String, mid.uuidString.lowercased())
        let w = decode(HeadlessOut.withdraw(mid, requestId: "deck-withdraw-3"))
        expectEqual(w["request_id"] as? String, "deck-withdraw-3")
        expectEqual((w["request"] as? [String: Any])?["subtype"] as? String, "cancel_async_message")
        expectEqual((w["request"] as? [String: Any])?["message_uuid"] as? String, mid.uuidString.lowercased())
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

    test("a session's turns: messages, held messages, interrupts (a Claude Code that can't take messages back)") {
        let t0 = Date(timeIntervalSince1970: 0)
        var s = HeadlessState(sessionId: id1)
        expectEqual(s.status, "idle")
        expect(s.statusSince == nil)
        expectEqual(s.apply(.ignored), [])
        _ = s.apply(.started(sessionId: id2))
        expectEqual(s.sessionId, id2)
        _ = s.apply(.title("Fix login"))
        expectEqual(s.title, "Fix login")
        let helloId = UUID(), thenId = UUID()
        let first = s.send("hello", id: helloId, now: t0)
        expectEqual(first, [HeadlessOut.message("hello", id: helloId)])
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t0)
        // While Claude works, Deck holds what you send.
        let heldId = UUID()
        expectEqual(s.send("and this", id: heldId), [])
        expectEqual(s.send("then this", id: thenId), [])
        expectEqual(s.held.map(\.text), ["and this", "then this"])
        expect(!s.held.contains(where: \.sent))
        expectEqual(s.removeHeld(heldId), []) // Deck had it: nothing to ask Claude Code
        expect(s.removeHeld(heldId) == nil)
        _ = s.apply(.textStart)
        _ = s.apply(.textDelta("Hi "))
        _ = s.apply(.textDelta("there"))
        expectEqual(s.live.current, "Hi there")
        _ = s.apply(.text("Hi there"), now: t0)
        expect(s.live.current == nil)
        expectEqual(s.live.finished.map(\.text), ["Hi there"])
        _ = s.apply(.textDelta("More"))
        // The turn ends: the next held message starts the next one.
        let next = s.apply(.turnEnded(sessionId: id1, error: nil), now: t0)
        expectEqual(next, [HeadlessOut.message("then this", id: thenId)])
        expectEqual(s.sessionId, id1)
        expectEqual(s.status, "busy")
        expect(s.live.current == nil)
        _ = s.apply(.turnEnded(sessionId: nil, error: "Not logged in"))
        expectEqual(s.status, "idle")
        expectEqual(s.lastError, "Not logged in")
        _ = s.send("again")
        expect(s.lastError == nil)
        // Interrupting returns what you'd queued; the failure it causes isn't reported.
        _ = s.send("queued")
        let (lines, returned) = s.interrupt()
        expectEqual(returned.map(\.text), ["queued"])
        expect(s.held.isEmpty)
        expectEqual((decode(lines[0])["request"] as? [String: Any])?["subtype"] as? String, "interrupt")
        expect((decode(lines[0])["request"] as? [String: Any])?["cancel_queued"] == nil)
        expect(s.interrupt().lines.count == 1) // a second Esc while it stops
        _ = s.apply(.turnEnded(sessionId: nil, error: "interrupted"))
        expect(s.lastError == nil)
        expectEqual(s.interrupt().lines, []) // nothing to stop
        _ = s.apply(.unsupported(requestId: "r1"))
        expectEqual(s.apply(.unsupported(requestId: "r1")), [HeadlessOut.unsupported(requestId: "r1")])
        s.pruneLive(now: t0.addingTimeInterval(LiveReply.holdFor))
        expect(s.live.finished.isEmpty)
    }

    test("parse: what says Claude Code takes messages mid-turn, reads them, and answers Stop and take-back") {
        expectEqual(ev(["type": "system", "subtype": "init", "session_id": id1, "capabilities": ["x_v1", "interrupt_cancel_queued_v1"]]),
                    .started(sessionId: id1, queuesMidTurn: true))
        expectEqual(ev(["type": "system", "subtype": "init", "session_id": id1, "capabilities": ["x_v1"]]), .started(sessionId: id1))
        // The echo of a message Deck sent, as Claude Code reads it; tool results and plain user lines aren't.
        expectEqual(ev(["type": "user", "isReplay": true, "uuid": "ABC-1", "message": ["role": "user", "content": "hi"]]), .taken(uuid: "abc-1"))
        expectEqual(ev(["type": "user", "uuid": "abc-1", "message": ["role": "user", "content": [["type": "tool_result"]]]]), .ignored)
        expectEqual(ev(["type": "user", "isReplay": true]), .ignored)
        let ok: (String, [String: Any]) -> [String: Any] = { id, body in
            ["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]]
        }
        expectEqual(ev(ok("deck-interrupt-4", ["still_queued": [], "cancelled": ["AA-1"]])), .stopped(requestId: "deck-interrupt-4", cancelled: ["aa-1"]))
        expectEqual(ev(ok("deck-interrupt-5", ["still_queued": ["aa-1"]])), .stopped(requestId: "deck-interrupt-5", cancelled: []))
        expectEqual(ev(ok("deck-withdraw-6", ["cancelled": true, "message_uuid": "aa-1"])), .withdrawn(requestId: "deck-withdraw-6", cancelled: true))
        expectEqual(ev(ok("deck-withdraw-7", ["cancelled": false])), .withdrawn(requestId: "deck-withdraw-7", cancelled: false))
        expectEqual(ev(ok("deck-mode-8", [:])), .ignored)
        expectEqual(ev(["type": "control_response", "response": ["subtype": "error", "request_id": "deck-withdraw-9", "error": "no"]]), .ignored)
        expectEqual(ev(["type": "control_response"]), .ignored)
    }

    test("a message sent mid-turn goes to Claude Code at once and is queued until Claude reads it") {
        let t0 = Date(timeIntervalSince1970: 0), t1 = t0.addingTimeInterval(5)
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID(), c = UUID()
        _ = s.send("start", id: a, now: t0)
        _ = s.apply(.started(sessionId: id1, queuesMidTurn: true))
        expect(s.queuesMidTurn)
        expectEqual(s.send("also this", id: b), [HeadlessOut.message("also this", id: b)])
        expectEqual(s.held.map(\.text), ["also this"])
        expect(s.held[0].sent)
        // Its own first message's echo changes nothing; this one's echo means Claude read it this turn.
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(a)))
        expectEqual(s.held.count, 1)
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(b)))
        expect(s.held.isEmpty)
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t0)
        expectEqual(s.apply(.turnEnded(sessionId: nil, error: nil)), [])
        expectEqual(s.status, "idle")
        // Sent after Claude's last step: the turn ends without it, and Claude Code starts the next
        // one with it, so the session stays busy in between.
        _ = s.send("next", now: t0)
        _ = s.send("late", id: c)
        expectEqual(s.apply(.turnEnded(sessionId: nil, error: nil), now: t1), [])
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t1)
        _ = s.apply(.taken(uuid: HeadlessOut.uuid(c)))
        expect(s.held.isEmpty)
        _ = s.apply(.turnEnded(sessionId: nil, error: nil))
        expectEqual(s.status, "idle")
        // A message Claude Code reads while Deck thinks it's idle starts a turn.
        _ = s.apply(.taken(uuid: "someone-else"), now: t1)
        expectEqual(s.status, "busy")
        expectEqual(s.statusSince, t1)
    }

    test("what you sent before Deck knew Claude Code takes messages mid-turn goes to it then") {
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID()
        _ = s.send("start")
        _ = s.send("early", id: a)
        _ = s.send("earlier too", id: b)
        expectEqual(s.apply(.started(sessionId: id1, queuesMidTurn: true)),
                    [HeadlessOut.message("early", id: a), HeadlessOut.message("earlier too", id: b)])
        expect(s.held.allSatisfy(\.sent))
        // Each turn's init says it again: nothing more to send.
        expectEqual(s.apply(.started(sessionId: id1, queuesMidTurn: true)), [])
    }

    test("taking back a message Claude Code holds asks it to cancel it, and says if Claude had read it") {
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID()
        _ = s.apply(.started(sessionId: id1, queuesMidTurn: true))
        _ = s.send("start")
        _ = s.send("keep?", id: a)
        _ = s.send("this too?", id: b)
        let lines = s.removeHeld(a)!
        expectEqual(lines.count, 1)
        let request = decode(lines[0])
        let requestId = request["request_id"] as! String
        expect(requestId.hasPrefix(HeadlessOut.withdrawPrefix))
        expectEqual((request["request"] as? [String: Any])?["message_uuid"] as? String, HeadlessOut.uuid(a))
        expectEqual(s.held.map(\.text), ["this too?"])
        expect(s.removeHeld(a) == nil)
        _ = s.apply(.withdrawn(requestId: requestId, cancelled: true))
        expectEqual(s.takeNotes(), [])
        // Claude read the other one just before the cancel arrived.
        let late = decode(s.removeHeld(b)![0])["request_id"] as! String
        expect(late != requestId)
        _ = s.apply(.withdrawn(requestId: late, cancelled: false))
        expectEqual(s.takeNotes(), [.alreadyRead("this too?")])
        expectEqual(s.takeNotes(), [])
        _ = s.apply(.withdrawn(requestId: late, cancelled: false)) // answered once only
        expectEqual(s.takeNotes(), [])
    }

    test("Stop cancels what Claude Code holds, and gives back what it confirms it cancelled") {
        var s = HeadlessState(sessionId: id1)
        let a = UUID(), b = UUID()
        _ = s.send("start")
        _ = s.send("held by Deck") // sent before Deck knew
        _ = s.apply(.started(sessionId: id1, queuesMidTurn: true))
        _ = s.removeHeld(s.held[0].id)
        _ = s.send("one", id: a)
        _ = s.send("two", id: b)
        let (lines, returned) = s.interrupt()
        expectEqual(returned, [])
        expect(s.held.isEmpty)
        let request = decode(lines[0])
        let requestId = request["request_id"] as! String
        expect(requestId.hasPrefix(HeadlessOut.interruptPrefix))
        expectEqual((request["request"] as? [String: Any])?["cancel_queued"] as? Bool, true)
        // Claude had already read "one": only "two" comes back.
        _ = s.apply(.stopped(requestId: requestId, cancelled: [HeadlessOut.uuid(b)]))
        expectEqual(s.takeNotes(), [.returned(["two"])])
        _ = s.apply(.turnEnded(sessionId: nil, error: "interrupted"))
        expectEqual(s.status, "idle")
        expect(s.lastError == nil)
        // A Stop with nothing queued, or one Claude Code cancelled nothing for: nothing comes back.
        _ = s.send("again")
        let (more, _) = s.interrupt()
        _ = s.apply(.stopped(requestId: decode(more[0])["request_id"] as! String, cancelled: []))
        expectEqual(s.takeNotes(), [])
        // Messages Deck held, in a Claude Code that can't take them back, come back at once.
        var old = HeadlessState(sessionId: id1)
        _ = old.send("start")
        _ = old.send("mine")
        expectEqual(old.interrupt().returned.map(\.text), ["mine"])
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
