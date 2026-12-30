import Foundation

// The terminal under each session (Core/Terminal.swift, Core/TerminalMCP.swift).

private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
private func mark(_ s: String) -> String { "\u{1B}]6973;\(s)\u{07}" }
private func started(_ by: String, _ command: String) -> String {
    mark("C;\(by);\(Data(command.utf8).base64EncodedString())")
}
private func obj(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

func deckTerminalTests() {
    test("shell hooks: your config first, then the marks and Deck's run key") {
        let f = ShellIntegration.files()
        expectEqual(Set(f.keys), [".zshenv", ".zprofile", ".zshrc", ".zlogin"])
        expect(f[".zshrc"]!.contains(#"source "$ZDOTDIR/.zshrc""#))
        expect(f[".zshrc"]!.contains("add-zsh-hook preexec __deck_preexec"))
        expect(f[".zlogin"]!.hasSuffix("ZDOTDIR=$__DECK_USER_ZDOTDIR\n"))
        expect(ShellIntegration.hooks.contains(#"\e[5973~"#) && ShellIntegration.runKey == "\u{1B}[5973~")
        expect(ShellIntegration.hooks.contains("Claude ran this"))
    }

    test("the log: commands, who ran them, their output and exit codes") {
        let t0 = Date(timeIntervalSince1970: 0)
        var log = TerminalLog()
        log.feed(bytes("Last login\r\n" + mark("A") + "~/app ❯ "), now: t0)
        expect(log.atPrompt && log.blocks.isEmpty)
        expectEqual(log.lastLine, "~/app ❯ ")
        log.feed(bytes("ls\r\n\u{1B}[2m◇ you\u{1B}[0m\r\n" + started("you", "ls -la") + "\u{1B}[32mone\u{1B}[0m\r\ntwo\r\n"), now: t0)
        expect(!log.atPrompt)
        expectEqual(log.current?.command, "ls -la")
        expectEqual(log.current?.by, .you)
        log.feed(bytes(mark("D;0") + mark("A")), now: t0.addingTimeInterval(1))
        let b = log.blocks[0]
        expectEqual(b.output, "one\ntwo")
        expectEqual(b.exitCode, 0)
        expectEqual(b.endedAt, t0.addingTimeInterval(1))
        expect(b.finished && log.current == nil && log.atPrompt)
        // Claude's, with a failure; an unknown author is yours; a bad code reads as 0.
        log.feed(bytes(started("claude", "false") + mark("D;1")))
        expectEqual(log.blocks[1].by, .claude)
        expectEqual(log.blocks[1].exitCode, 1)
        log.feed(bytes(started("someone", "x") + mark("D;oops")))
        expectEqual(log.blocks[2].by, .you)
        expectEqual(log.blocks[2].exitCode, 0)
        log.feed(bytes(mark("C") + mark("D")))
        expectEqual(log.blocks[3].command, "")
        log.feed(bytes(mark("C;you;%%%not-base64") + "🚀 done\r\n" + mark("D;0")))
        expectEqual(log.blocks[4].command, "")
        expectEqual(log.blocks[4].output, "🚀 done")
        expectEqual(log.blocks.map(\.id), [1, 2, 3, 4, 5])
        // Marks Deck doesn't use, and other programs' OSC, change nothing.
        log.feed(bytes(mark("B") + "\u{1B}]0;title\u{07}" + "\u{1B}]133;A\u{1B}\\"))
        expectEqual(log.blocks.count, 5)
        // A D with no command open is ignored.
        log.feed(bytes(mark("D;3")))
        expectEqual(log.blocks.count, 5)
    }

    test("the log: progress bars, backspaces, tabs, other escapes, split chunks") {
        var log = TerminalLog()
        log.feed(bytes(started("you", "npm i")))
        log.feed(bytes("10%\r50%\r100%\r\n"))        // overwritten in place
        log.feed(bytes("ab\u{8}c\tx\r\n"))            // backspace, tab
        log.feed(bytes("\u{1B}(B\u{1B}7\u{1B}P1;2|x\u{1B}\\ok\u{7}\r\n")) // charset, save, DCS, bell
        log.feed(bytes("caf"))
        log.feed([0xC3])                               // half a "é"
        log.feed([0xA9] + bytes("\r\n"))
        log.feed([0xFF] + bytes("\r\n"))               // not UTF-8: skipped
        log.feed(bytes("\u{1B}"))                       // an escape split across reads
        log.feed(bytes("[31mred\u{1B}["))
        log.feed(bytes("0m\r\n\u{1B}]6973;D"))
        log.feed(bytes(";0\u{1B}"))
        log.feed(bytes("\\"))
        expectEqual(log.blocks[0].output, "100%\nac\tx\nok\ncafé\n\nred")
        expectEqual(log.blocks[0].exitCode, 0)
        // Incomplete sequences wait for more instead of being misread.
        expect(TerminalLog.escape(in: [0x1B], at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}]6973;A"), at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}]6973;A\u{1B}"), at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}[12"), at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}P1"), at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}("), at: 0) == nil)
        expect(TerminalLog.escape(in: bytes("\u{1B}]x\u{1B}y\u{07}"), at: 0)! == (6, nil))
    }

    test("the log: what's typed at a hidden prompt is never kept, and long output keeps its end") {
        var log = TerminalLog()
        log.setSecret(true) // no command: nothing to mark
        log.setSecret(true)
        log.feed(bytes(started("claude", "railway login") + "Password: "))
        log.setSecret(true)
        log.feed(bytes("hunter2\r\n"))
        log.setSecret(false)
        log.feed(bytes("Logged in\r\n" + mark("D;0")))
        let b = log.blocks[0]
        expect(b.hadSecret)
        expect(!b.output.contains("hunter2"))
        expect(b.output.contains("[hidden: typed by you]") && b.output.hasSuffix("Logged in"))
        var long = TerminalLog()
        long.feed(bytes(started("you", "yes")))
        long.feed(bytes(String(repeating: "y\r\n", count: TerminalLog.keep)))
        expect(long.current!.output.hasPrefix("… (earlier output cut)"))
        expect(long.current!.output.count <= TerminalLog.keep + 40)
    }

    test("prompts: hidden ones, by wording or by the terminal's settings; questions") {
        for line in ["Password:", "Enter passphrase for key '/u/id': ", "Paste your token: ****", "One-time code?", "PIN: ", "2FA code:"] {
            expect(TerminalPrompt.looksSecret(line), line)
        }
        for line in ["Logged in as dev", "token saved to ~/.config", "Pinned 3 packages"] {
            expect(!TerminalPrompt.looksSecret(line), line)
        }
        expect(TerminalPrompt.looksLikeQuestion("? Select a workspace ›"))
        expect(TerminalPrompt.looksLikeQuestion("Continue? (y/N)"))
        expect(TerminalPrompt.looksLikeQuestion("Press Enter to open the browser"))
        expect(TerminalPrompt.looksLikeQuestion("Name: "))
        expect(!TerminalPrompt.looksLikeQuestion("Downloading 3 files"))
        expect(!TerminalPrompt.looksLikeQuestion("   "))
        expect(TerminalPrompt.isHiddenPrompt(echo: false, lineInput: true))
        expect(!TerminalPrompt.isHiddenPrompt(echo: false, lineInput: false)) // zsh's own editor, full-screen apps
        expect(!TerminalPrompt.isHiddenPrompt(echo: true, lineInput: true))
    }

    test("Claude's commands: deny rules and deny policies refuse; everything else asks you") {
        let settings = [
            Data(#"{"permissions":{"deny":["Bash(git push:*)","Read(./.env)","Bash(rm -rf *)"],"allow":["Bash(ls:*)"]}}"#.utf8),
            Data(#"{"permissions":{"deny":["Bash(curl evil.sh)"]}}"#.utf8),
            Data("not json".utf8), Data(#"{"other":1}"#.utf8),
        ]
        let rules = TerminalGuard.bashDenyRules(settings)
        expectEqual(rules, ["Bash(git push:*)", "Bash(rm -rf *)", "Bash(curl evil.sh)"])
        let none = PolicySettings()
        func check(_ c: String, _ r: [String] = rules, _ p: PolicySettings = none) -> TerminalVerdict {
            TerminalGuard.check(c, denyRules: r, policies: p, cwd: "/p")
        }
        expectEqual(check("railway login"), .ask(note: nil))
        expectEqual(check("ls -la"), .ask(note: nil)) // allowed by a rule, still yours to click
        expectEqual(check("git push origin main"), .deny("Your Claude Code settings deny this (Bash(git push:*))."))
        // Hidden behind another command, a pipe, a new line.
        expect(check("ls && git push").isDeny)
        expect(check("echo hi | rm -rf /tmp/x").isDeny)
        expect(check("true\ncurl evil.sh").isDeny)
        expect(check("curl evil.sh --flag").isDeny)
        expect(check("anything", ["Bash"]).isDeny)
        expect(!check("git pull", ["Read(x)"]).isDeny)
        // Deck's policies: a deny refuses, an ask adds a note, an allow still asks.
        let pol = PolicySettings(rules: [
            PolicyRule(id: "d", name: "No prod", tools: ["Bash"], pattern: "prod", except: nil, decision: .deny, message: "Not prod"),
            PolicyRule(id: "a", name: "Logins", tools: ["Bash"], pattern: "login", except: nil, decision: .ask, message: "Check it"),
            PolicyRule(id: "y", name: "Fine", tools: ["Bash"], pattern: "^echo", except: nil, decision: .allow, message: "ok"),
        ])
        expectEqual(check("railway login", [], pol), .ask(note: "Deck policy \u{201C}Logins\u{201D}: Check it"))
        expectEqual(check("railway run --env prod", [], pol), .deny("Claude Deck policy \u{201C}No prod\u{201D}: Not prod"))
        expectEqual(check("echo hi", [], pol), .ask(note: nil))
        expectEqual(TerminalGuard.parts(" a; b && c "), ["a; b && c", "a", "b", "c"])
        expect(TerminalGuard.matches("Bash(npm test)", "npm test --watch"))
        expect(!TerminalGuard.matches("Bash(npm test)", "npm testing"))
        expect(!TerminalGuard.matches("Bashful", "x"))
    }

    test("what Claude reads back") {
        var b = TerminalBlock(id: 3, command: "railway login", by: .claude, startedAt: Date())
        expect(TerminalReport.text(b, waitingForYou: true).contains("waiting for the user"))
        expect(TerminalReport.text(b, waitingForYou: false).contains("Still running. Check back"))
        expect(TerminalReport.text(b, waitingForYou: false).hasSuffix("(no output yet)"))
        b.output = String(repeating: "x", count: TerminalReport.limit + 5)
        b.exitCode = 0
        let done = TerminalReport.text(b, waitingForYou: false)
        expect(done.hasPrefix("Command 3 (run by Claude): railway login\nFinished, exit code 0."))
        expect(done.contains("earlier output cut"))
        let yours = TerminalBlock(id: 1, command: "ls", by: .you, startedAt: Date())
        expect(TerminalReport.text(yours, waitingForYou: false).contains("run by the user"))
    }
}

private extension TerminalVerdict {
    var isDeny: Bool { if case .deny = self { return true }; return false }
}

func terminalMCPTests() {
    func step(_ s: String) -> TerminalMCP.Step { TerminalMCP.step(Data(s.utf8), token: "tok") }
    test("MCP: handshake and tool list answered here; notifications and junk ignored") {
        guard case .reply(let r) = step(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#) else { return expect(false) }
        let o = obj(r)
        expectEqual(o["id"] as? Int, 1)
        expectEqual((o["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")
        guard case .reply(let r2) = step(#"{"jsonrpc":"2.0","id":"a","method":"initialize"}"#) else { return expect(false) }
        expectEqual(obj(r2)["id"] as? String, "a")
        guard case .reply(let list) = step(#"{"id":2,"method":"tools/list"}"#) else { return expect(false) }
        let names = ((obj(list)["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        expectEqual(names, ["terminal_run", "terminal_read", "preview_open"])
        expectEqual(step(#"{"method":"notifications/initialized"}"#), .none)
        expectEqual(step(#"{"id":null,"method":"x"}"#), .none)
        expectEqual(step("junk"), .none)
        guard case .reply(let unknown) = step(#"{"id":3,"method":"resources/list"}"#) else { return expect(false) }
        expectEqual((obj(unknown)["error"] as? [String: Any])?["code"] as? Int, -32601)
    }
    test("MCP: preview_open goes to Deck with the path; one without a path is refused here") {
        guard case let .forward(_, req) = step(#"{"id":4,"method":"tools/call","params":{"name":"preview_open","arguments":{"path":"out/chart.png"}}}"#) else { return expect(false) }
        let r = obj(req)
        expectEqual(r["op"] as? String, "preview")
        expectEqual(r["path"] as? String, "out/chart.png")
        expectEqual(r["token"] as? String, "tok")
        for bad in [#"{"id":5,"method":"tools/call","params":{"name":"preview_open","arguments":{"path":"  "}}}"#,
                    #"{"id":5,"method":"tools/call","params":{"name":"preview_open","arguments":{}}}"#] {
            guard case .reply(let e) = step(bad) else { return expect(false) }
            expectEqual((obj(e)["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        expect(TerminalMCP.allowedTools.contains(TerminalMCP.previewTool), "it only shows you a file: no prompt")
        expectEqual(ToolStyle.symbol(TerminalMCP.previewTool), "eye")
        expectEqual(ToolStyle.displayName(TerminalMCP.previewTool), "preview_open")
    }
    test("MCP: tool calls go to Deck with the session's token, waits capped") {
        guard case let .forward(id, req) = step(#"{"id":7,"method":"tools/call","params":{"name":"terminal_run","arguments":{"command":"railway login"},"_meta":{"claudecode/toolUseId":"toolu_1"}}}"#) else { return expect(false) }
        let r = obj(req)
        expectEqual(r["op"] as? String, "run")
        expectEqual(r["command"] as? String, "railway login")
        expectEqual(r["token"] as? String, "tok")
        expectEqual(r["wait"] as? Double, 30)
        expectEqual(r["toolUseId"] as? String, "toolu_1")
        expectEqual(String(decoding: id, as: UTF8.self), "[7]")
        guard case let .forward(_, req2) = step(#"{"id":8,"method":"tools/call","params":{"name":"terminal_run","arguments":{"command":"x","wait":999}}}"#) else { return expect(false) }
        expectEqual(obj(req2)["wait"] as? Double, TerminalMCP.maxWait)
        expectEqual(obj(req2)["toolUseId"] as? String, "")
        guard case let .forward(_, read) = step(#"{"id":9,"method":"tools/call","params":{"name":"terminal_read","arguments":{"id":3,"wait":-5}}}"#) else { return expect(false) }
        expectEqual(obj(read)["op"] as? String, "read")
        expectEqual(obj(read)["id"] as? Int, 3)
        expectEqual(obj(read)["wait"] as? Double, 0)
        // Bad calls are answered here.
        for bad in [#"{"id":1,"method":"tools/call","params":{"name":"terminal_run","arguments":{"command":"  "}}}"#,
                    #"{"id":1,"method":"tools/call","params":{"name":"terminal_read","arguments":{}}}"#] {
            guard case .reply(let r) = step(bad) else { return expect(false) }
            expectEqual((obj(r)["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        guard case .reply(let r) = step(#"{"id":1,"method":"tools/call","params":{"name":"rm_rf"}}"#) else { return expect(false) }
        expectEqual((obj(r)["error"] as? [String: Any])?["code"] as? Int, -32602)
    }
    test("MCP: Deck's answer becomes the result; no answer is an error Claude can explain") {
        let id = Data("[5]".utf8)
        let ok = obj(TerminalMCP.toolResult(id, deckReply: Data(#"{"text":"done"}"#.utf8)))
        let result = ok["result"] as? [String: Any]
        expectEqual((result?["content"] as? [[String: Any]])?.first?["text"] as? String, "done")
        expectEqual(result?["isError"] as? Bool, false)
        expectEqual(ok["id"] as? Int, 5)
        let refused = obj(TerminalMCP.toolResult(id, deckReply: Data(#"{"text":"no","error":true}"#.utf8)))
        expectEqual((refused["result"] as? [String: Any])?["isError"] as? Bool, true)
        for missing in [nil, Data("junk".utf8), Data(#"{"x":1}"#.utf8)] {
            let r = obj(TerminalMCP.toolResult(id, deckReply: missing))["result"] as? [String: Any]
            expect(((r?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "").contains("didn't answer"))
        }
    }
    test("MCP: the session's config and launch options") {
        let config = TerminalMCP.config(binary: "/A/deck-terminal", socket: "/s/t.sock", token: "tok")
        let server = ((obj(Data(config.utf8))["mcpServers"] as? [String: Any])?["deck"] as? [String: Any])
        expectEqual(server?["command"] as? String, "/A/deck-terminal")
        expectEqual((server?["env"] as? [String: String])?["DECK_TERMINAL_TOKEN"], "tok")
        let args = HeadlessCLI.arguments(HeadlessLaunch(sessionId: "11111111-2222-3333-4444-555555555555", mcpConfig: config,
                                                        allowedTools: TerminalMCP.allowedTools))!
        expectEqual(Array(args.suffix(4)), ["--mcp-config", config, "--allowedTools", "mcp__deck__terminal_run,mcp__deck__terminal_read,mcp__deck__preview_open"])
    }
}

func terminalRedrawTests() {
    test("lines redrawn in place: cursor moves, erases, columns; trailing spaces dropped") {
        var log = TerminalLog()
        log.feed(Array(("\u{1B}]6973;C;claude;" + Data("railway login".utf8).base64EncodedString() + "\u{07}").utf8))
        // As Railway draws it: the question, then it erases the hint and writes the answer.
        log.feed(Array("> Open the browser? (Y/n)".utf8))
        expectEqual(log.lastLine, "> Open the browser? (Y/n)")
        log.feed(Array("\u{1B}[5D\u{1B}[KYes   \r\n".utf8))
        log.feed(Array("abcdef\u{1B}[3G\u{1B}[1K|\u{1B}[2CX\r\n".utf8))   // to column 3, erase to there, skip right
        log.feed(Array("gone\u{1B}[2K\r\n".utf8))                              // whole line erased
        log.feed(Array("x\u{1B}[3Cy\u{1B}[s\u{1B}[?25h\r\n".utf8))             // padding; sequences that don't change text
        log.feed(Array("\u{1B}]6973;D;0\u{07}".utf8))
        expectEqual(log.blocks[0].output, "> Open the browser? Yes\n  |deX\n\nx   y")
    }
    test("a prompt still waiting is part of what Claude reads") {
        let b = TerminalBlock(id: 1, command: "railway login", by: .claude, startedAt: Date())
        expect(TerminalReport.text(b, waitingForYou: true, line: "> Open the browser? (Y/n) ").hasSuffix("Output:\n> Open the browser? (Y/n)"))
        var more = b
        more.output = "Starting"
        expect(TerminalReport.text(more, waitingForYou: true, line: "Name:").hasSuffix("Starting\nName:"))
        more.exitCode = 0
        more.endedAt = Date()
        expect(!TerminalReport.text(more, waitingForYou: false, line: "stale").contains("stale"))
        expect(TerminalReport.text(b, waitingForYou: true, line: "   ").hasSuffix("(no output yet)"))
    }
}
