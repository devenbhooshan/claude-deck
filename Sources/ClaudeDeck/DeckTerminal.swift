import AppKit
import Foundation
import Observation
import SwiftTerm

/// One session's terminal: your login zsh in a PTY, in the session's folder, shown in a SwiftTerm
/// view. Deck reads everything the shell prints (Core/Terminal.swift's `TerminalLog`) before the
/// view does, to know each command, who ran it, and when one is waiting for you.
@MainActor
@Observable
final class SessionTerminal: NSObject, LocalProcessDelegate, TerminalViewDelegate {
    let sessionId: String
    let cwd: String
    private(set) var log = TerminalLog()
    private(set) var running = false
    /// A command is waiting for you: a hidden prompt (a password), a question, or a full-screen app.
    private(set) var waitingForYou = false
    /// Bumped on every change worth redrawing the drawer's header for.
    private(set) var revision = 0

    @ObservationIgnored let view: TerminalView
    @ObservationIgnored private var process: LocalProcess!
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var lastOutputAt = Date()
    @ObservationIgnored private let commandFile: URL
    /// A command started waiting for you (the hub opens the drawer and says so).
    @ObservationIgnored var onWaiting: ((TerminalBlock) -> Void)?
    @ObservationIgnored var onExit: (() -> Void)?

    init(sessionId: String, cwd: String) {
        self.sessionId = sessionId
        self.cwd = cwd
        commandFile = TerminalHub.runDir.appendingPathComponent("cmd-\(UUID().uuidString)")
        view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 300),
                            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        super.init()
        view.terminalDelegate = self
        view.optionAsMetaKey = true
        process = LocalProcess(delegate: self, dispatchQueue: .main)
    }

    func start() {
        guard !running else { return }
        let dir = TerminalHub.shellDir
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["__DECK_USER_ZDOTDIR"] = env["ZDOTDIR"] ?? env["HOME"] ?? NSHomeDirectory()
        env["ZDOTDIR"] = dir.path
        env["__DECK_CMD_FILE"] = commandFile.path
        env["PATH"] = DeckRunHost.path
        env.removeValue(forKey: "CLAUDECODE")
        process.startProcess(executable: "/bin/zsh", args: ["-il"], environment: env.map { "\($0.key)=\($0.value)" },
                             execName: "-zsh", currentDirectory: cwd)
        running = true
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func stop() {
        poll?.invalidate()
        if running { process.terminate() }
        try? FileManager.default.removeItem(at: commandFile)
    }

    /// The shell is at its prompt, ready for a command.
    var ready: Bool { running && log.atPrompt }

    /// Runs Claude's command (once you've said yes): it's put in a file only you can read, and a key
    /// the shell hooks bind runs it, setting aside anything you'd half-typed. Labelled as Claude's.
    func runForClaude(_ command: String) {
        let data = Data(command.utf8)
        FileManager.default.createFile(atPath: commandFile.path, contents: data, attributes: [.posixPermissions: 0o600])
        process.send(data: Array(ShellIntegration.runKey.utf8)[...])
    }

    /// Types your command (`!` in the message box) and runs it.
    func runForYou(_ command: String) {
        let line = command.replacingOccurrences(of: "\n", with: " ") + "\r"
        process.send(data: Array(line.utf8)[...])
    }

    // MARK: What the shell prints

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            view.feed(byteArray: slice)
            log.feed(Array(slice))
            lastOutputAt = Date()
            revision += 1
        }
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            running = false
            poll?.invalidate()
            view.feed(text: "\r\n[The shell exited. Close and reopen the terminal to start a new one.]\r\n")
            revision += 1
            onExit?()
        }
    }

    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated {
            running = false
            view.feed(text: "Couldn't start zsh: \(error)\r\n")
        }
    }

    nonisolated func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            let d = view.terminalDimensions
            return winsize(ws_row: UInt16(d.rows), ws_col: UInt16(d.cols), ws_xpixel: 0, ws_ypixel: 0)
        }
    }

    /// Four times a second while a command runs: is it at a hidden prompt (nothing typed there is
    /// kept), or otherwise waiting for you?
    private func check() {
        guard running, let block = log.current else {
            if waitingForYou { waitingForYou = false; revision += 1 }
            return
        }
        var t = termios()
        let flags = tcgetattr(process.childfd, &t) == 0
            ? (echo: (t.c_lflag & tcflag_t(ECHO)) != 0, lineInput: (t.c_lflag & tcflag_t(ICANON)) != 0)
            : (echo: true, lineInput: true)
        let quiet = Date().timeIntervalSince(lastOutputAt) > 0.6
        let hidden = TerminalPrompt.isHiddenPrompt(echo: flags.echo, lineInput: flags.lineInput)
            || (quiet && TerminalPrompt.looksSecret(log.lastLine))
        log.setSecret(hidden)
        let waiting = hidden || !flags.lineInput || (quiet && TerminalPrompt.looksLikeQuestion(log.lastLine))
        if waiting != waitingForYou {
            waitingForYou = waiting
            revision += 1
            if waiting { onWaiting?(block) }
        }
    }

    // MARK: Keys and sizes from the view

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { process.send(data: data) }
    }

    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated {
            guard running else { return }
            var size = winsize(ws_row: UInt16(newRows), ws_col: UInt16(newCols), ws_xpixel: 0, ws_ypixel: 0)
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// A command Claude asked to run in your terminal, waiting for your click.
struct TerminalAsk: Identifiable, Equatable {
    let id = UUID()
    let sessionId: String
    let command: String
    /// What one of Deck's policies says about it, if anything.
    let note: String?
    static func == (a: TerminalAsk, b: TerminalAsk) -> Bool { a.id == b.id }
}

/// Every session's terminal, the socket Claude's terminal tools reach Deck on, and the commands
/// waiting for you to approve. Claude's commands run only after your click.
@MainActor
@Observable
final class TerminalHub {
    static let shared = TerminalHub()

    private(set) var terminals: [String: SessionTerminal] = [:]
    /// Sessions whose terminal drawer is open.
    var open: Set<String> = []
    /// Claude's commands waiting for you, oldest first.
    private(set) var asks: [TerminalAsk] = []
    @ObservationIgnored private var decisions: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var listener: Int32 = -1
    @ObservationIgnored var onYourTurn: ((_ sessionId: String, _ command: String) -> Void)?
    /// A session asked Deck's viewer to show you a file (`preview_open`).
    @ObservationIgnored var onPreview: ((_ sessionId: String, _ file: URL) -> Void)?

    /// Deck's own folder for the shell's startup files and Claude's queued command.
    static let runDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.devenbhooshan.claudedeck/terminal")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }()
    static var shellDir: URL {
        let dir = runDir.appendingPathComponent("zsh")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in ShellIntegration.files() {
            try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return dir
    }
    /// In your private temporary folder: short enough for a socket path (104 bytes at most), and
    /// one per copy of Deck (by bundle id), so a demo copy can't answer for the real one.
    static let socketPath: String = {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(Bundle.main.bundleIdentifier ?? "claudedeck")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("t.sock").path
    }()
    /// The MCP server bundled in Deck.app (absent when Deck runs from `swift build`).
    static var binary: String? {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/deck-terminal").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    func terminal(for s: Session) -> SessionTerminal {
        if let t = terminals[s.sessionId] { return t }
        let t = SessionTerminal(sessionId: s.sessionId, cwd: s.cwd)
        t.onWaiting = { [weak self] block in
            guard let self else { return }
            open.insert(s.sessionId)
            onYourTurn?(s.sessionId, block.command)
        }
        t.onExit = { [weak self] in self?.terminals[s.sessionId] = nil }
        terminals[s.sessionId] = t
        t.start()
        return t
    }

    func close(_ sessionId: String) {
        open.remove(sessionId)
        terminals.removeValue(forKey: sessionId)?.stop()
        for ask in asks where ask.sessionId == sessionId { decide(ask, run: false) }
    }

    /// Your answer to one of Claude's commands. Only from a click.
    func decide(_ ask: TerminalAsk, run: Bool) {
        asks.removeAll { $0.id == ask.id }
        decisions.removeValue(forKey: ask.id)?.resume(returning: run)
    }

    // MARK: Claude's tool calls

    /// Listens on the socket (owner-only) for the `deck-terminal` servers of sessions Deck runs.
    func listen() {
        guard listener < 0 else { return }
        let path = Self.socketPath
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in bytes.withUnsafeBytes { buf.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { Darwin.close(fd); return }
        chmod(path, 0o600)
        listener = fd
        Thread.detachNewThread {
            while true {
                let conn = accept(fd, nil, nil)
                if conn < 0 { continue }
                Thread.detachNewThread { Self.serve(conn) }
            }
        }
    }

    /// One request line in, one answer line out.
    private nonisolated static func serve(_ conn: Int32) {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while data.last != 0x0A {
            let n = read(conn, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        let request = data
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var reply = Data()
        Task { @MainActor in
            reply = await TerminalHub.shared.handle(request)
            done.signal()
        }
        done.wait()
        _ = reply.withUnsafeBytes { write(conn, $0.baseAddress, reply.count) }
        Darwin.close(conn)
    }

    private func answer(_ text: String, error: Bool = false) -> Data {
        TerminalMCP.line(["text": text, "error": error])
    }

    func handle(_ data: Data) async -> Data {
        guard let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = req["token"] as? String,
              let run = DeckRunHost.shared.run(forTerminalToken: token), run.running else {
            return answer("This session can't use Deck's terminal (it isn't running in Deck).", error: true)
        }
        let wait = req["wait"] as? Double ?? 0
        let session = Session(sessionId: run.sessionId, pid: run.pid, cwd: run.cwd, name: run.name, title: nil, status: .busy,
                              waitingFor: nil, updatedAt: Date(), transcriptURL: nil)
        switch req["op"] as? String {
        case "run":
            guard let command = req["command"] as? String else { return answer("No command.", error: true) }
            return await runForClaude(command, in: session, wait: wait)
        case "read":
            guard let id = req["id"] as? Int, let t = terminals[session.sessionId],
                  t.log.blocks.contains(where: { $0.id == id }) else {
                return answer("There's no command with that number in this session's terminal.", error: true)
            }
            return answer(await report(id, in: t, wait: wait))
        case "preview":
            switch FileLinks.previewTarget(req["path"] as? String ?? "", cwd: run.cwd) {
            case .failure(let refusal): return answer(refusal.message, error: true)
            case .success(let file):
                onPreview?(session.sessionId, file)
                return answer("Showing \(file.lastPathComponent) to the user in Claude Deck.")
            }
        default:
            return answer("Unknown request.", error: true)
        }
    }

    private func runForClaude(_ command: String, in s: Session, wait: Double) async -> Data {
        // Your deny rules and Deck's deny policies refuse it outright; anything else waits for you.
        let verdict = TerminalGuard.check(command, denyRules: Self.denyRules(cwd: s.cwd), policies: Policies.load(), cwd: s.cwd)
        let note: String?
        switch verdict {
        case .deny(let why): return answer("Not run: \(why)", error: true)
        case .ask(let n): note = n
        }
        let ask = TerminalAsk(sessionId: s.sessionId, command: command, note: note)
        asks.append(ask)
        open.insert(s.sessionId)
        let approved: Bool = await withCheckedContinuation { c in
            decisions[ask.id] = c
            // A question left unanswered is withdrawn rather than run later behind Claude's back.
            DispatchQueue.main.asyncAfter(deadline: .now() + TerminalMCP.maxWait) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.decisions[ask.id] != nil else { return }
                    self.asks.removeAll { $0.id == ask.id }
                    self.decisions.removeValue(forKey: ask.id)?.resume(returning: false)
                }
            }
        }
        guard approved else {
            return answer("Not run: the user didn't approve it (they declined, or didn't answer in time). Ask them in chat before trying again.", error: true)
        }
        let t = terminal(for: s)
        // Wait for the shell to be at its prompt (it may still be starting).
        let readyBy = Date().addingTimeInterval(15)
        while !t.ready && Date() < readyBy { try? await Task.sleep(for: .milliseconds(100)) }
        guard t.ready else {
            return answer("Not run: the terminal is busy with another command. Ask the user to finish it first.", error: true)
        }
        let before = t.log.blocks.count
        t.runForClaude(command)
        let startBy = Date().addingTimeInterval(5)
        while t.log.blocks.count == before && Date() < startBy { try? await Task.sleep(for: .milliseconds(50)) }
        guard let block = t.log.blocks.last, t.log.blocks.count > before else {
            return answer("The terminal didn't start the command. Ask the user to look at it.", error: true)
        }
        return answer(await report(block.id, in: t, wait: wait))
    }

    /// Waits up to `wait` seconds for the command to finish (or to start waiting for you), then
    /// says where it stands.
    private func report(_ id: Int, in t: SessionTerminal, wait: Double) async -> String {
        let until = Date().addingTimeInterval(wait)
        func block() -> TerminalBlock? { t.log.blocks.first { $0.id == id } }
        while let b = block(), !b.finished, !t.waitingForYou, Date() < until {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let b = block() else { return "That command is gone from the terminal." }
        return TerminalReport.text(b, waitingForYou: !b.finished && t.waitingForYou, line: t.log.lastLine)
    }

    /// Claude Code's Bash deny rules from every settings file that applies in `cwd`.
    static func denyRules(cwd: String) -> [String] {
        let home = ClaudePaths.home
        let files = [home.appendingPathComponent("settings.json"), home.appendingPathComponent("settings.local.json"),
                     URL(fileURLWithPath: cwd).appendingPathComponent(".claude/settings.json"),
                     URL(fileURLWithPath: cwd).appendingPathComponent(".claude/settings.local.json"),
                     URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")]
        return TerminalGuard.bashDenyRules(files.compactMap { try? Data(contentsOf: $0) })
    }
}
