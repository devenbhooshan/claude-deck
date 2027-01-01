import Foundation

// What each built-in command does in a session Deck runs, and the replies its panels read.

func deckCommandTests() {
    func act(_ s: String, own: Set<String> = []) -> DeckCommand { DeckCommands.action(of: s, own: own) }
    func refused(_ s: String) -> Bool { if case .refuse = act(s) { true } else { false } }

    test("the table: every command once, every one does something") {
        let names = DeckCommands.all.flatMap(\.names)
        expectEqual(names.count, Set(names).count)
        for c in DeckCommands.all {
            expect(c.name.hasPrefix("/") && !c.description.isEmpty, c.name)
            for name in c.names {
                switch c.how {
                case .works: expectEqual(act(name), .send)
                case .no(let why): expect(!why.isEmpty && refused(name), name)
                case .terminal: if case .terminal(let line) = act(name) { expect(line.hasPrefix("claude "), name) } else { expect(false, name) }
                case .deck: expect(act(name) != .send, name)
                }
            }
        }
        for panel in CommandPanel.allCases { expect(!panel.title.isEmpty); expectEqual(act("/" + panel.rawValue), .panel(panel)) }
    }
    test("text and your own commands go to Claude, even with a built-in's name") {
        for s in ["hello", "", "mcp", "/deploy", "/compact focus on tests", "/config verbose=true"] { expectEqual(act(s), .send) }
        expectEqual(act("/diff", own: ["/diff"]), .send)
        expectEqual(act(" /exit "), .end)
        expectEqual(act("/quit now"), .end)
        expectEqual(act("/resume"), .history)
        expectEqual(act("/stats"), .usage)
    }
    test("/mcp: the panel, or one server or all") {
        expectEqual(act("/mcp"), .panel(.mcp))
        expectEqual(act("/mcp reconnect"), .panel(.mcp))
        expectEqual(act("/mcp reconnect nook"), .mcp(.reconnect, server: "nook"))
        expectEqual(act("/mcp disable claude.ai Linear"), .mcp(.disable, server: "claude.ai Linear"))
        expectEqual(act("/mcp enable all"), .mcp(.enable, server: nil))
        expect(refused("/mcp list"))
    }
    test("commands with something after them") {
        expectEqual(act("/model"), .panel(.model))
        expectEqual(act("/model sonnet"), .send)
        expectEqual(act("/btw what is this?"), .ask("what is this?"))
        expect(refused("/btw"))
        expectEqual(act("/plan"), .plan(nil))
        expectEqual(act("/plan\nadd a cache"), .plan("add a cache"))
        expect(refused("/plan open"))
        expectEqual(act("/branch try two"), .branch(name: "try two"))
        expectEqual(act("/fork fix the tests"), .fork(prompt: "fix the tests"))
        expectEqual(act("/add-dir ../x"), .addDir("../x"))
        expect(refused("/add-dir") && refused("/cd"))
        expectEqual(act("/cd ~"), .changeDir("~"))
        expectEqual(act("/copy"), .copy(1))
        expectEqual(act("/copy 3"), .copy(3))
        expect(refused("/copy 0") && refused("/copy all"))
        expectEqual(act("/export a.txt"), .export("a.txt"))
        expectEqual(act("/restart"), .restart)
        expectEqual(act("/rc"), .remoteControl)
        expectEqual(act("/fast on"), .fast)
        if case .open(let url) = act("/release-notes") { expectEqual(url.scheme, "https") } else { expect(false) }
    }
    test("what goes to the terminal is quoted") {
        expectEqual(act("/login"), .terminal("claude auth login"))
        expectEqual(act("/logout"), .terminal("claude auth logout"))
        expectEqual(act("/plugins"), .terminal("claude '/plugin'"))
        expectEqual(act("/plugin install a@b; rm -rf x"), .terminal("claude plugin 'install' 'a@b;' 'rm' '-rf' 'x'"))
        expectEqual(act("/autofix-pr it's $(x)"), .terminal(#"claude '/autofix-pr it'\''s $(x)'"#))
    }
    test("the / menu: yours first and as they are, built-ins marked with how they work") {
        let menu = DeckCommands.menu([SlashCommand(command: "/diff", description: "Mine", source: "Project"),
                                      SlashCommand(command: "/mcp", description: "old", source: CommandCatalog.builtInSource, kind: .terminal)])
        expectEqual(menu[0].description, "Mine")
        expectEqual(menu.filter { $0.command == "/diff" }.count, 1)
        func kind(_ c: String) -> SlashCommand.Kind? { menu.first { $0.command == c }?.kind }
        expectEqual(kind("/mcp"), .deck)
        expectEqual(kind("/compact"), .send)
        expectEqual(kind("/theme"), .terminal)
        expectEqual(kind("/voice"), .unavailable)
    }
    test("folders typed after /add-dir and /cd") {
        let box = Sandbox(); defer { box.cleanup() }
        box.write("a/b/x.txt", "x")
        let root = box.root.standardizedFileURL.path
        expectEqual(DeckCommands.folder("b", from: root + "/a"), root + "/a/b")
        expectEqual(DeckCommands.folder("..", from: root + "/a/b"), root + "/a")
        expectEqual(DeckCommands.folder("\"\(root)/a\"", from: "/"), root + "/a")
        expect(DeckCommands.folder("~", from: "/") != nil)
        expect(DeckCommands.folder("nope", from: root) == nil)
        expect(DeckCommands.folder("a/b/x.txt", from: root) == nil)
    }
}

func commandPanelTests() {
    test("a request and its answer") {
        var state = HeadlessState(sessionId: "s")
        let (id, line) = state.request(["subtype": "mcp_status"])
        let sent = try JSONSerialization.jsonObject(with: line) as? JSONObject
        expectEqual(sent?["request_id"] as? String, id)
        expectEqual((sent?["request"] as? JSONObject)?["subtype"] as? String, "mcp_status")
        expect(state.request(["subtype": "x"]).id != id)
        func reply(_ response: JSONObject) -> HeadlessEvent {
            HeadlessEvent.parse(try! JSONSerialization.data(withJSONObject: ["type": "control_response", "response": response]))
        }
        expectEqual(reply(["subtype": "success", "request_id": id, "response": ["a": 1]]),
                    .reply(requestId: id, json: Data(#"{"a":1}"#.utf8), error: nil))
        expectEqual(reply(["subtype": "success", "request_id": id]), .reply(requestId: id, json: Data("{}".utf8), error: nil))
        expectEqual(reply(["subtype": "error", "request_id": id, "error": "no"]), .reply(requestId: id, json: nil, error: "no"))
        if case .reply(_, nil, let why?) = reply(["subtype": "error", "request_id": id]) { expect(!why.isEmpty) } else { expect(false) }
        expect(state.apply(.reply(requestId: id, json: nil, error: "no")).isEmpty)
    }
    test("MCP servers") {
        let servers = MCPServer.list(["mcpServers": [
            ["name": "a", "status": "connected", "config": ["command": "/bin/a", "args": ["-x"]], "source": "user", "tools": [["name": "t"]]],
            ["name": "b", "status": "needs-auth", "config": ["url": "https://b"], "scope": "project"],
            ["name": "c", "status": "failed", "error": "boom"], ["name": "d", "status": "disabled"],
            ["name": "e", "status": "pending"], ["name": "f", "status": "new"], ["status": "connected"]] as [JSONObject]])
        expectEqual(servers.map(\.id), ["a", "b", "c", "d", "e", "f"])
        expectEqual(servers.map(\.label), ["Connected · 1 tool", "Needs sign-in", "Failed", "Off", "Connecting…", "Unknown"])
        expectEqual(servers.map(\.target), ["/bin/a -x", "https://b", "", "", "", ""])
        expectEqual(servers[1].source, "project")
        expectEqual(servers[2].error, "boom")
        expectEqual(MCPServer.targets(.enable, in: servers).map(\.name), ["d"])
        expectEqual(MCPServer.targets(.reconnect, in: servers).map(\.name), ["a", "b", "c", "e", "f"])
        expectEqual(MCPServer.signInURL(["authUrl": "https://b/auth"])?.host, "b")
        expect(MCPServer.signInURL(["authUrl": "file:///etc/passwd"]) == nil && MCPServer.signInURL([:]) == nil && MCPServer.signInURL(["authUrl": "b/auth"]) == nil)
        expectEqual(MCPServer.list(["mcpServers": [["name": "z", "status": "connected"]]]).first?.label, "Connected · 0 tools")
        expectEqual(MCPServer.list(["mcpServers": [["name": "z"]]]).first?.state, .unknown)
        expect(MCPServer.list([:]).isEmpty)
    }
    test("status, hooks, memory, skills and models") {
        let status = StatusSection.list(["sections": [["title": "Session", "rows": [["label": "Version", "value": "2"], ["label": "x"]]], [:]] as [JSONObject]])
        expectEqual(status, [StatusSection(title: "Session", rows: [.init(label: "Version", value: "2")]), StatusSection(title: "", rows: [])])
        let hooks = HookRow.list(["hooks": [["event": "Stop", "matcher": "m", "commandText": "c", "sourceLabel": "User"], ["event": "E", "pluginName": "p"], [:]] as [JSONObject]])
        expectEqual(hooks, [HookRow(event: "Stop", matcher: "m", command: "c", source: "User"), HookRow(event: "E", matcher: "", command: "", source: "p")])
        let memory = MemoryEntry.list(["files": [["path": "/p/CLAUDE.md", "label": "Project", "exists": false], [:]] as [JSONObject], "folders": [["path": "/p/memory"]]])
        expectEqual(memory, [MemoryEntry(label: "Project", path: "/p/CLAUDE.md", isFolder: false, exists: false),
                             MemoryEntry(label: "memory", path: "/p/memory", isFolder: true, exists: true)])
        let skills = SkillRow.list(["skills": [["name": "pdf", "description": "d", "source": "s", "tokens": 5, "state": "on"], ["name": "x", "state": "off"], [:]] as [JSONObject]])
        expectEqual(skills, [SkillRow(name: "pdf", description: "d", source: "s", tokens: 5, on: true), SkillRow(name: "x", description: "", source: "", tokens: 0, on: false)])
        let models = ModelChoice.list(["models": [["value": "opus", "displayName": "Opus", "description": "d"], ["value": "y"], [:]] as [JSONObject]])
        expectEqual(models, [ModelChoice(value: "opus", name: "Opus", description: "d"), ModelChoice(value: "y", name: "y", description: "")])
    }
    test("a reply that leaves everything out shows nothing") {
        expect(StatusSection.list([:]).isEmpty && HookRow.list([:]).isEmpty && MemoryEntry.list([:]).isEmpty)
        expect(SkillRow.list([:]).isEmpty && ModelChoice.list([:]).isEmpty)
        expect(PermissionRule.list([:]).isEmpty && PermissionRule.folders([:]).isEmpty)
        expectEqual(PermissionRule.list(["state": ["rules": [["behavior": "ask", "rule": "x"]]]]).first?.source, "")
        expectEqual(StatusSection.list(["sections": [[:]] as [JSONObject]]).first?.rows.count, 0)
        expectEqual(HookRow.list(["hooks": [["event": "E"]]]).first?.source, "")
        expect(!RewindFiles([:]).possible)
        expect(RewindFiles(["canRewind": true, "filesChanged": ["/a", "/b"]]).note.hasPrefix("2 files would change back (+0 −0)"))
        let bare = WorkspaceDiff(["diff": ["perFileStats": [["path": "f"]], "hunks": [["path": "f"], ["path": "f", "hunks": [[:]]]] as [JSONObject]] as JSONObject])
        expect(bare.files[0].lines.isEmpty)
    }
    test("permission rules: listed, and changed in the file they're in") {
        let box = Sandbox(); defer { box.cleanup() }
        let reply: JSONObject = ["state": ["rules": [["behavior": "allow", "rule": "Bash(ls)", "source": "userSettings"], ["rule": "x"]],
                                           "workspaceDirectories": [["path": "/p"], [:]]] as JSONObject]
        let rules = PermissionRule.list(reply)
        expectEqual(rules.map(\.id), ["userSettings/allow/Bash(ls)"])
        expectEqual(PermissionRule.folders(reply), ["/p"])
        expectEqual(rules[0].file(cwd: "/p"), ClaudeSettings.url)
        expectEqual(PermissionRule.file("projectSettings", cwd: "/p")?.path, "/p/.claude/settings.json")
        expectEqual(PermissionRule.file("localSettings", cwd: "/p")?.path, "/p/.claude/settings.local.json")
        expect(PermissionRule.file("session", cwd: "/p") == nil)
        let labels = ["userSettings", "projectSettings", "localSettings", "session", "cliArg", "policySettings", "odd"]
            .map { PermissionRule(behavior: "allow", rule: "x", source: $0).sourceLabel }
        expectEqual(Set(labels).count, 7)

        let file = box.root.appendingPathComponent("p/.claude/settings.local.json")
        func saved() -> JSONObject { (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? JSONObject ?? [:] }
        try ClaudeSettings.setRule("Bash(ls)", behavior: "allow", on: true, in: file)
        try ClaudeSettings.setRule("Bash(ls)", behavior: "allow", on: true, in: file)
        try ClaudeSettings.setRule("Read(x)", behavior: "deny", on: true, in: file)
        expectEqual((saved()["permissions"] as? JSONObject)?["allow"] as? [String], ["Bash(ls)"])
        try ClaudeSettings.setRule("Bash(ls)", behavior: "allow", on: false, in: file)
        expect((saved()["permissions"] as? JSONObject)?["allow"] == nil)
        expectEqual((saved()["permissions"] as? JSONObject)?["deny"] as? [String], ["Read(x)"])
        try ClaudeSettings.setRule("Read(x)", behavior: "deny", on: false, in: file)
        expect(saved().isEmpty)
    }
    test("uncommitted changes") {
        let d = WorkspaceDiff(["diff": ["perFileStats": [["path": "f", "added": 1, "removed": 1], ["path": "n", "isUntracked": true], [:]] as [JSONObject],
                                        "hunks": [["path": "f", "hunks": [["lines": [" a", "-b", "+c"]], ["lines": ["+d"]]]], [:]] as [JSONObject]] as JSONObject])
        expectEqual(d.files.map(\.path), ["f", "n"])
        expectEqual(d.files[0].lines.map(\.kind), [.context, .removed, .added, .gap, .added])
        expectEqual(d.files[0].lines[1].text, "b")
        expect(d.files[1].isNew && d.files[1].lines.isEmpty && d.note == nil)
        expect(WorkspaceDiff(["noDiffReason": "no-repository"]).note!.contains("git"))
        expect(WorkspaceDiff([:]).note!.contains("Nothing"))
        expect(WorkspaceDiff(["diff": [:] as JSONObject]).note!.contains("Nothing"))
    }
    test("rewind: the messages to go back to, and what it does to files") {
        let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        func item(_ id: String, _ k: TranscriptItem.Kind) -> TranscriptBlock { .item(TranscriptItem(id: id, kind: k, timestamp: nil)) }
        let blocks = [item(id + "-1", .user("first", images: [])), item("x-2", .user("odd", images: [])), item(id + "-3", .assistant("one")),
                      .tools([]), item("b", .assistant("two"))]
        expectEqual(RewindPoint.list(blocks), [RewindPoint(id: id, text: "first", at: nil)])
        expectEqual(TranscriptExport.reply(1, in: blocks), "two")
        expectEqual(TranscriptExport.reply(2, in: blocks), "one")
        expect(TranscriptExport.reply(3, in: blocks) == nil)
        expect(RewindFiles(["canRewind": false]).note.contains("no saved copy"))
        expect(RewindFiles(["canRewind": true]).note.contains("hasn't changed"))
        let f = RewindFiles(["canRewind": true, "filesChanged": ["/a"], "insertions": 2, "deletions": 1])
        expect(f.possible && f.note.hasPrefix("1 file would change back (+2 −1)"))
    }
    test("a rewound conversation drops what was taken back") {
        let box = Sandbox(); defer { box.cleanup() }
        func u(_ id: String, _ parent: String?, _ text: String) -> String {
            let p = parent.map { "\"\($0)\"" } ?? "null"
            return #"{"type":"user","uuid":"\#(id)","parentUuid":\#(p),"message":{"role":"user","content":"\#(text)"}}"#
        }
        func a(_ id: String, _ parent: String, _ text: String) -> String {
            #"{"type":"assistant","uuid":"\#(id)","parentUuid":"\#(parent)","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"#
        }
        func texts(_ p: TranscriptParser) -> [String] {
            p.items.compactMap { switch $0.kind { case .user(let t, _): t; case .assistant(let t): t; default: nil } }
        }
        let lines = [u("u1", nil, "one"), a("a1", "u1", "r1"), u("u2", "a1", "two"), a("a2", "u2", "r2"), u("u3", "a1", "three"), a("a3", "u3", "r3")]
        box.write("t.jsonl", lines.joined(separator: "\n") + "\n")
        let p = TranscriptParser(url: box.root.appendingPathComponent("t.jsonl"))
        _ = p.refresh()
        expectEqual(texts(p), ["one", "r1", "three", "r3"])
        expect(!p.rewind(to: "u2"))
        expect(p.rewind(to: "u3"))
        expectEqual(texts(p), ["one", "r1"])
    }
}
