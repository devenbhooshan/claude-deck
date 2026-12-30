import Foundation

private func line(_ obj: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: obj) }
private func session(_ name: String, live: Bool = true, status: SessionStatus = .idle, id: String? = nil) -> Session {
    Session(sessionId: id ?? name, pid: live ? 1 : nil, cwd: "/tmp/\(name)", name: name, title: nil, status: status,
            waitingFor: nil, updatedAt: Date(), transcriptURL: nil)
}

func coordinationTests() {
    test("close-session cards: exact names, an optional reason, nothing typed") {
        let h = Handoff.from(info: "close-session review-747 review-544", code: "\n done with both \n")
        expectEqual(h, Handoff(target: "review-747 review-544", text: "done with both", closeSession: true))
        expectEqual(h?.closeTargets, ["review-747", "review-544"])
        expectEqual(Handoff.from(info: "close-session review-747", code: "")?.text, "")  // the reason is optional
        expectEqual(Handoff.from(info: "close-session a A a b", code: "")?.closeTargets, ["a", "b"])  // each once
        expect(Handoff.from(info: "close-session", code: "x") == nil)  // no names, no card
        expect(Handoff.from(info: "CLOSE-SESSION a", code: "")?.closeSession == true)
        expect(Handoff.from(info: "close-session a", code: "/exit")?.isTypeable == true)  // the reason is never typed
        expect(Handoff.isCard(info: "close-session a"))
        expect(Handoff(target: "a", text: "x").closeTargets.isEmpty)
        let keys = [Handoff(target: "a", text: "x", closeSession: true), Handoff(target: "a", text: "x"),
                    Handoff(target: "a", text: "x", newSession: true)].map(\.key)
        expectEqual(Set(keys).count, 3)
        expectEqual(Handoff.all(in: "```close-session a b\n```").map(\.closeTargets), [["a", "b"]])
        expectEqual(Handoff.receipt(for: [Handoff(target: "review-747 review-544", text: "", closeSession: true)]),
                    "[Claude Deck] I closed review-747, review-544. No need to reply.")
    }
    test("a close card is closed only while nothing running has its name, never by its text alone") {
        // shashank-review was closed by a card earlier; a new session took the name, and a new
        // card with the same text (so the same key) asks to close it.
        let h = Handoff(target: "shashank-review", text: "", closeSession: true)
        let old = session("shashank-review", id: "old"), new = session("shashank-review", id: "new")
        let cos = session("cos")
        var cosWithCard = cos; cosWithCard.handoffs = [h]
        let none = Set<String>()
        expectEqual(h.closeState(running: Handoff.running([cos, old]), sent: none), .open(["shashank-review"]))
        let sent: Set<String> = [h.closedRecord(old.displayTitle)]  // what close() records once the session ended
        expectEqual(h.closedNames(sent: sent), ["shashank-review"])
        expectEqual(h.closeState(running: Handoff.running([cos]), sent: sent), .closed(["shashank-review"]))
        // The new session: the card can close it, it isn't shown as done, and it's in Needs You.
        expectEqual(h.closeState(running: Handoff.running([cos, new]), sent: sent), .open(["shashank-review"]))
        expectEqual(h.closeState(running: Handoff.running([cos, new]), sent: [h.key]), .open(["shashank-review"]))  // saved before this fix
        expectEqual(Inbox.items(live: [cosWithCard, new], sent: sent, dismissed: []).map(\.id), ["handoff:cos:" + h.key])
        expect(ClosePlan(h, live: [cos, new], source: cos, closed: h.closedNames(sent: sent)).ready.map(\.sessionId) == ["new"])
        // Nothing running by that name, and this card closed none: it says so.
        expectEqual(h.closeState(running: Handoff.running([cos, session("shashank-review", live: false)]), sent: none), .missing)
        expect(Inbox.items(live: [cosWithCard], sent: none, dismissed: []).isEmpty)
        expect(Inbox.items(live: [cosWithCard], sent: sent, dismissed: []).isEmpty)
        // Not known what's running: only what's recorded counts.
        expectEqual(h.closeState(running: nil, sent: none), .open(["shashank-review"]))
        expectEqual(h.closeState(running: nil, sent: sent), .closed(["shashank-review"]))
        // Two names, one closed and one still running (its end failed): Close is for the one left,
        // and the closed one isn't a wrong name.
        let two = Handoff(target: "a b", text: "", closeSession: true)
        let half: Set<String> = [two.closedRecord("a")]
        expectEqual(two.closeState(running: Handoff.running([session("b")]), sent: half), .open(["b"]))
        let plan = ClosePlan(two, live: [cos, session("b")], source: cos, closed: two.closedNames(sent: half))
        expect(plan.problems.isEmpty && plan.ready.map(\.displayTitle) == ["b"])
        expectEqual(two.closeState(running: [], sent: half.union([two.closedRecord("B")])), .closed(["a", "b"]))
        // Other cards still go by their key.
        let msg = Handoff(target: "x", text: "hi")
        expectEqual(Inbox.items(live: [{ var s = cos; s.handoffs = [msg]; return s }()], sent: [msg.key], dismissed: []).count, 0)
    }
    test("what Close would do: refuses wrong names, holds busy sessions back") {
        let me = session("cos"), idle = session("review-747"), busy = session("review-544", status: .busy)
        let waiting = session("w", status: .waiting), bgTask = session("t", status: .background)
        var bg = session("bg"); bg.isBackground = true
        let twins = [session("dup", id: "1"), session("dup", id: "2")]
        let live = [me, idle, busy, waiting, bgTask, bg, session("gone", live: false)] + twins
        func plan(_ names: String) -> ClosePlan {
            ClosePlan(Handoff(target: names, text: "", closeSession: true), live: live, source: me)
        }
        let ok = plan("review-747 review-544 w t")
        expectEqual(ok.ready.map(\.displayTitle), ["review-747"])
        expectEqual(ok.busy.map(\.displayTitle), ["review-544", "w", "t"])
        expect(ok.problems.isEmpty && ok.canClose)
        expectEqual(ok.busy.map(ClosePlan.doing), ["working", "waiting on you", "running a background task"])
        expectEqual(plan("Review-747").ready.map(\.displayTitle), ["review-747"])  // names match as @tokens do
        let bad = plan("review-747 nope cos bg dup gone review-*")
        expectEqual(bad.problems.count, 6)
        expect(!bad.canClose)  // one wrong name and nothing closes
        expect(bad.problems[0].contains("no running session called \u{201C}nope"))
        expect(bad.problems[1].contains("can't close itself"))
        expect(bad.problems[2].contains("background session"))
        expect(bad.problems[3].contains("2 running sessions"))
        expect(bad.problems[5].contains("review-*"))  // no globs
        expect(!ClosePlan(Handoff(target: "a", text: ""), live: live, source: me).canClose)  // not a close card
    }
    test("new-session cards: name, optional folder, first message, safety") {
        expectEqual(Handoff.from(info: "new-session taxes ~/worksplace/ai-workspace", code: "\n Do my ITR \n"),
                    Handoff(target: "taxes", text: "Do my ITR", newSession: true, folder: "~/worksplace/ai-workspace"))
        expectEqual(Handoff.from(info: "New-Session tax filing /tmp", code: "go")?.target, "tax filing")
        expectEqual(Handoff.from(info: "new-session tax filing", code: "go")?.folder, nil)
        expectEqual(Handoff.from(info: "new-session ~/x", code: "go")?.target, "~/x")
        expect(Handoff.from(info: "new-session", code: "go") == nil)
        expect(Handoff.from(info: "swift", code: "go") == nil)
        expect(Handoff.from(info: nil, code: "go") == nil)
        expect(Handoff.from(info: "new-session a", code: "  ") == nil)
        expect(Handoff.isCard(info: "new-session a") && Handoff.isCard(info: "send-to b") && !Handoff.isCard(info: "tasks"))
        expect(!Handoff(target: "a", text: "-p hi", newSession: true).isTypeable)
        expect(Handoff(target: "a", text: "-p hi").isTypeable)
        expectEqual(Handoff(target: "A", text: "go", newSession: true).key, "new\u{1}a\u{1}go")
        let h = Handoff(target: "a", text: "go", newSession: true, folder: "~/w")
        expectEqual(h.startFolder(home: "/Users/me", fallback: "/f"), "/Users/me/w")
        expectEqual(Handoff(target: "a", text: "go", newSession: true, folder: "~").startFolder(home: "/Users/me", fallback: "/f"), "/Users/me")
        expectEqual(Handoff(target: "a", text: "go", newSession: true, folder: "/abs").startFolder(fallback: "/f"), "/abs")
        expectEqual(Handoff(target: "a", text: "go", newSession: true).startFolder(fallback: "/f"), "/f")
        expectEqual(Handoff.all(in: "```new-session taxes\nbrief\n```\n\n```send-to cos\nhi\n```").map(\.newSession), [true, false])
    }

    test("task board lines: state words, session, note") {
        let t = TaskItem.parse(line: "- [doing] Rotate encryption keys @supergrow — testing the rake task")
        expectEqual(t, TaskItem(state: .doing, title: "Rotate encryption keys", session: "supergrow", note: "testing the rake task"))
        expectEqual(TaskItem.parse(line: "* [x] Ship @nook @site -- live")?.session, "site")
        expectEqual(TaskItem.parse(line: "* [x] Ship @nook @site -- live")?.title, "Ship @nook")
        expectEqual(TaskItem.parse(line: "- [ ] Write spec")?.state, .todo)
        expect(TaskItem.parse(line: "- [ ] Write spec")?.session == nil)
        expect(TaskItem.parse(line: "- [you] Approve deploy — ")?.note == nil)
        expect(TaskItem.parse(line: "plain text") == nil)
        expect(TaskItem.parse(line: "- [doing] @only") == nil)
        expect(TaskItem.parse(line: "- [doing] Thing @")?.session == nil)
        for (word, state) in [("Needs You", TaskItem.State.you), ("waiting", .you), ("ask", .you), ("blocked", .blocked),
                              ("stuck", .blocked), ("working", .doing), ("in progress", .doing), ("wip", .doing), ("~", .doing),
                              ("done", .done), ("X", .done), ("shipped", .done), ("todo", .todo), ("later", .todo)] {
            expectEqual(TaskItem.State.parse(word), state)
        }
        expectEqual(TaskItem.State.allCases.map(\.label), ["Needs you", "Blocked", "In progress", "To do", "Done"])
        expectEqual(TaskItem(state: .todo, title: "a", session: "b", note: nil).id, "a\u{1}b")
        expectEqual(TaskItem(state: .todo, title: "a", session: nil, note: nil).id, "a\u{1}")
    }

    test("task board: the newest tasks block from the main conversation") {
        let reply = """
        Status:

        ```tasks
        - [doing] Keys @api
        - [done] JWKS
        not a task
        ```

        > ```tasks
        > - [todo] quoted
        > ```

        ```tasks
        - [you] Approve @api
        - [doing] Spec
        - [doing] Site
        ```
        """
        expectEqual(TaskBoard.items(in: reply)?.map(\.title), ["Approve", "Spec", "Site"])
        expect(TaskBoard.items(in: "```swift\nx\n```") == nil)
        let at = "2026-11-10T10:00:00.000Z"
        func msg(_ text: String, type: String = "assistant", side: Bool = false, ts: String? = at) -> Data {
            var o: [String: Any] = ["type": type, "isSidechain": side,
                                    "message": ["content": [["type": "text", "text": text], ["type": "tool_use", "name": "x"]]]]
            if let ts { o["timestamp"] = ts }
            return line(o)
        }
        let board = TaskBoard.latest(in: [
            msg("```tasks\n- [todo] Old\n```"),
            msg("```tasks\n- [doing] New\n- [done] A\n- [doing] B\n```"),
            msg("```tasks\n- [todo] Agent\n```", side: true),
            msg("```tasks\n- [todo] Mine\n```", type: "user"),
            msg("```tasks\n- [todo] No time\n```", ts: nil),
            msg("mentions ```tasks inline"),
            Data("```tasks broken".utf8),
            msg("no board"),
        ])
        expectEqual(board?.items.map(\.title), ["New", "A", "B"])
        expectEqual(board?.at, ISO8601DateFormatter.withFractions.date(from: at))
        expectEqual(board?.counts.map(\.0), [.doing, .done])
        expectEqual(board?.counts.map(\.1), [2, 1])
        expect(TaskBoard.latest(in: [msg("nothing")]) == nil)
        expect(TaskBoard.request.contains("```") == false && TaskBoard.request.contains("tasks"))
        expect(TaskBoard.ask(about: TaskItem(state: .you, title: "Radar", session: nil, note: nil)).contains("“Radar”"))
    }

    test("handoff blocks: target from the info string, text, safety") {
        expectEqual(Handoff.target(info: "send-to supergrow"), "supergrow")
        expectEqual(Handoff.target(info: " Send-To  chief of staff "), "chief of staff")
        expect(Handoff.target(info: nil) == nil)
        expect(Handoff.target(info: "swift") == nil)
        expect(Handoff.target(info: "send-to") == nil)
        let reply = """
        Paste this:

        ```send-to supergrow
        Merge #234
        ```

        ```swift
        let x = 1
        ```

        > ```send-to nook
        > quoted
        > ```

        ```send-to nook
           
        ```
        """
        expectEqual(Handoff.all(in: reply), [Handoff(target: "supergrow", text: "Merge #234")])
        expect(Handoff(target: "a", text: "go").isTypeable)
        expect(!Handoff(target: "a", text: "/exit").isTypeable)
        expect(!Handoff(target: "a", text: "!rm x").isTypeable)
        expectEqual(Handoff(target: "Nook", text: "hi").key, "nook\u{1}hi")
        expectEqual(Handoff.receipt(for: [Handoff(target: "supergrow", text: "Merge\n  #234")]),
                    "[Claude Deck] I sent your message to supergrow: “Merge #234”. No need to reply.")
        let long = String(repeating: "a", count: 100)
        expectEqual(Handoff.receipt(for: [Handoff(target: "a", text: "x"), Handoff(target: "taxes", text: long, newSession: true)]),
                    "[Claude Deck] I sent your message to a: “x”; started the session taxes with your first message “\(String(repeating: "a", count: 79))…”. No need to reply.")
    }

    test("addressing a session with @name") {
        expectEqual(SessionAddress.token("Chief of  Staff"), "chief-of-staff")
        expect(SessionAddress.split("@supergrow  merge it ").map { [$0.name, $0.message] } == ["supergrow", "merge it"])
        expect(SessionAddress.split("@supergrow\nline two").map { $0.message } == "line two")
        expect(SessionAddress.split("hello @x y") == nil)
        expect(SessionAddress.split("@supergrow") == nil)
        expect(SessionAddress.split("@ hi") == nil)
        expect(SessionAddress.split("@x   ") == nil)
        let all = [session("chief of staff"), session("nook"), session("old", live: false), session("dup", id: "1"), session("dup", id: "2")]
        expectEqual(SessionAddress.resolve("chief-of-staff", in: all)?.sessionId, "chief of staff")
        expectEqual(SessionAddress.resolve("Nook", in: all)?.sessionId, "nook")
        expect(SessionAddress.resolve("old", in: all) == nil)
        expect(SessionAddress.resolve("dup", in: all) == nil)
        expectEqual(SessionAddress.query(in: "@sup"), "sup")
        expect(SessionAddress.query(in: "@sup x") == nil)
        expect(SessionAddress.query(in: "sup") == nil)
    }

    test("needs-you list: prompts, handoffs (coordinator first), questions") {
        var waiting = session("w", status: .waiting)
        waiting.pendingTool = nil
        var answered = session("a", status: .waiting)
        answered.pendingTool = nil
        var cos = session("cos")
        cos.handoffs = [Handoff(target: "w", text: "go"), Handoff(target: "w", text: "sent")]
        var other = session("other")
        other.handoffs = [Handoff(target: "w", text: "later"), Handoff(target: "w", text: "hidden")]
        var asker = session("asker")
        asker.replyTexts = ["Done.\n\nShould I merge it?\n\n  "]
        asker.replies = [Date(timeIntervalSince1970: 5)]
        var busyAsker = session("busy", status: .busy)
        busyAsker.replyTexts = ["Merge?"]
        var told = session("told")
        told.replyTexts = ["Done."]
        var gone = session("gone")
        gone.replyTexts = ["Ok?"]
        let items = Inbox.items(live: [waiting, answered, other, cos, asker, busyAsker, told, gone, session("quiet")],
                                sent: [Handoff(target: "w", text: "sent").key],
                                dismissed: [Handoff(target: "w", text: "hidden").key, Inbox.questionKey(gone)],
                                coordinator: "cos", isAnswered: { $0.sessionId == "a" })
        expectEqual(items.map(\.id), ["prompt:w", "handoff:cos:w\u{1}go", "handoff:other:w\u{1}later", "question:asker"])
        expectEqual(items.map(\.session.sessionId), ["w", "cos", "other", "asker"])
        expect(items.last == .question(asker, "Should I merge it?"))
        expectEqual(Inbox.questionKey(asker), "question:asker:5.0")
        expectEqual(Inbox.questionKey(session("none")), "question:none:0.0")
        var long = session("long")
        long.replyTexts = [String(repeating: "x", count: 500) + "?"]
        expectEqual(Inbox.question(in: long)?.count, 400)
        expect(Inbox.items(live: [waiting], sent: [], dismissed: []).count == 1)
    }

    test("messages between sessions, from transcripts") {
        let at = "2026-11-09T10:00:00.000Z"
        let send: [String: Any] = ["type": "tool_use", "name": "SendMessage", "input": ["to": "supergrow", "summary": "Status", "message": "How's it going?"]]
        let empty: [String: Any] = ["type": "tool_use", "name": "SendMessage", "input": ["to": "supergrow", "message": ""]]
        let lines = [
            line(["type": "assistant", "timestamp": at, "message": ["content": [["type": "text", "text": "x"], send, empty]]]),
            line(["type": "assistant", "timestamp": at, "isSidechain": true, "message": ["content": [send]]]),
            line(["type": "assistant", "timestamp": "bad", "message": ["content": [send]]]),
            line(["type": "user", "timestamp": at, "message": ["content": [["name": "SendMessage"]]]]),
            line(["type": "assistant", "timestamp": at, "message": ["content": "\"name\":\"SendMessage\""]]),
            Data(#"{"name":"SendMessage" broken"#.utf8),
            line(["type": "assistant", "timestamp": at, "message": ["content": [["type": "text", "text": "no send"]]]]),
        ]
        let sent = CommsMessage.sent(in: lines, by: "cos")
        expectEqual(sent.count, 1)
        expectEqual(sent.first?.summary, "Status")
        expectEqual(sent.first?.to, "supergrow")
        let t = ISO8601DateFormatter.withFractions.date(from: at)!
        let a = CommsMessage(from: "cos", to: "x", summary: nil, text: "1", at: t)
        let b = CommsMessage(from: "nook", to: "cos", summary: nil, text: "2", at: t.addingTimeInterval(60))
        let c = CommsMessage(from: "cos", to: "y", summary: nil, text: "3", at: t.addingTimeInterval(120))
        expectEqual(CommsMessage.merge([[a, c], [b, a]]), [c, b, a])
        expectEqual(CommsMessage.merge([[a, b, c]], limit: 2), [c, b])
        expectEqual(CommsMessage.latestBySender([a, b, c]), [c, b])
    }

    test("handoffs found in a session's replies, and fence info kept") {
        let reply = line(["type": "assistant", "timestamp": "2026-11-09T10:00:00.000Z",
                          "message": ["content": [["type": "text", "text": "Ready.\n\n```send-to supergrow\nmerge it\n```"]]]])
        expectEqual(SessionLoader.handoffs(in: [reply]), [Handoff(target: "supergrow", text: "merge it")])
        expectEqual(Markdown.parse("```swift\nx\n```").first?.info, "swift")
    }
}
