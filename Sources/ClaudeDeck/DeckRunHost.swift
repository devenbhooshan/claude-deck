import AppKit
import Foundation
import Observation

/// One session Deck runs itself: the `claude -p` process, its pipes, and its state.
///
/// What Claude Code prints is handled by `HeadlessState.apply` (Core/Headless.swift), which never
/// answers a prompt; the only way an answer is written is `answer`, called when you click.
@MainActor
@Observable
final class DeckRunSession {
    let cwd: String
    let name: String?
    let startedAt: Date
    /// Proves a terminal tool call comes from this session's own `deck-terminal` (a new one each run).
    var terminalToken = UUID().uuidString
    private(set) var state: HeadlessState
    private(set) var pid: Int32?
    private(set) var running = false
    /// The end of what Claude Code wrote to stderr, to explain an unexpected exit.
    private(set) var stderrTail = ""
    /// Bumped as the reply streams (at most every `publishEvery`), so the conversation redraws.
    private(set) var liveRevision = 0
    /// The claude.ai session it's connected to with Remote Control, if it is.
    private(set) var remoteId: String?
    /// Folders added with /add-dir, for as long as the session runs in Deck.
    private(set) var extraDirs: [String] = []
    /// Requests Claude Code hasn't answered yet, by id.
    @ObservationIgnored private var requests: [String: CheckedContinuation<Data, Error>] = [:]

    var sessionId: String { state.sessionId }

    /// Its status or prompts changed (not each word): the sidebar refreshes.
    @ObservationIgnored var onChange: (() -> Void)?
    /// `/clear` started a new conversation, with a new id, in the same process.
    @ObservationIgnored var onIdChange: ((_ old: String, _ new: String) -> Void)?
    @ObservationIgnored var onExit: ((DeckRunSession) -> Void)?
    /// Claude Code couldn't move what's running to the background: why.
    @ObservationIgnored var onFailure: ((_ message: String) -> Void)?

    @ObservationIgnored private let process = Process()
    @ObservationIgnored private let input = Pipe()
    @ObservationIgnored private var buffer = Data()
    @ObservationIgnored private var publishPending = false
    @ObservationIgnored private var holdTimer: Timer?
    @ObservationIgnored private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private static let publishEvery: TimeInterval = 0.08

    init(sessionId: String, cwd: String, name: String?, startedAt: Date = Date()) {
        self.cwd = cwd
        self.name = name
        self.startedAt = startedAt
        state = HeadlessState(sessionId: sessionId)
    }

    func launch(executable: String, arguments: [String], path: String) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        // Keeps a copy of each file before Claude edits it, so /rewind can put files back.
        env["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "1"
        process.environment = env
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data) } }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteError(data) } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.didExit() } }
        }
        try process.run()
        pid = process.processIdentifier
        running = true
    }

    // MARK: What you do

    /// Sends your message: Claude Code reads it at its next step if Claude is working.
    func send(_ text: String, images: [ImagePayload] = []) {
        write(state.send(text, images: images))
        onChange?()
    }

    /// Stops Claude's current turn. The messages you'd queued stay queued and are sent next.
    func interrupt() {
        write(state.interrupt())
        onChange?()
    }

    /// Moves the command or agent Claude is waiting on to the background (Ctrl+B in the terminal).
    func background() {
        write(state.background())
    }

    /// Stops one of Claude's tasks (a command or agent in the background).
    func stopTask(_ id: String) {
        write(state.stopTask(id))
    }

    /// Answers the open prompt with what you chose. False if there's no such prompt any more
    /// (or the answer doesn't fit it), in which case nothing is sent.
    @discardableResult
    func answer(_ answer: PermissionAnswer, expectedStamp: Double? = nil) -> Bool {
        guard let line = state.answer(answer, expectedStamp: expectedStamp) else { return false }
        write([line])
        onChange?()
        return true
    }

    /// Asks Claude Code something and waits for its answer, whether or not Claude is working.
    func request(_ body: JSONObject, timeout: TimeInterval = 20) async throws -> JSONObject {
        guard running else { throw DeckRunHost.Failure(message: "This session isn't running in Deck any more.") }
        let (id, line) = state.request(body)
        let data = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            requests[id] = c
            write([line])
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated { self?.finish(id, .failure(DeckRunHost.Failure(message: "Claude Code didn't answer in time. Try again."))) }
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:]
    }

    /// The first of its answer, its failure and the time limit wins.
    private func finish(_ id: String, _ result: Result<Data, Error>) {
        requests.removeValue(forKey: id)?.resume(with: result)
    }

    func addDir(_ path: String) async throws {
        let dirs = extraDirs.contains(path) ? extraDirs : extraDirs + [path]
        _ = try await request(["subtype": "apply_flag_settings", "settings": ["permissions": ["additionalDirectories": dirs]]])
        extraDirs = dirs
    }

    func setRemoteControl(_ on: Bool) async throws {
        let reply = try await request(["subtype": "remote_control", "enabled": on], timeout: 30)
        remoteId = on ? (reply["session_url"] as? String).flatMap(URL.init(string:))?.lastPathComponent : nil
        onChange?()
    }

    /// Switches who approves what (Auto, Ask…) without restarting.
    func setMode(_ mode: PermissionMode) {
        write(state.setMode(mode))
        onChange?()
    }

    /// Ends the session: stops any turn, then closes Claude Code's input so it exits on its own;
    /// if it hasn't after a few seconds, it's terminated. Returns once it has exited.
    func end() async {
        guard running else { return }
        if state.busy { interrupt() }
        try? input.fileHandleForWriting.close()
        let process = self.process
        Task.detached {
            try? await Task.sleep(for: .seconds(4))
            if process.isRunning { process.terminate() }
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        await withCheckedContinuation { exitWaiters.append($0) }
    }

    // MARK: What Claude Code sends

    private func receive(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            handle(HeadlessEvent.parse(Data(line)))
        }
    }

    private func handle(_ event: HeadlessEvent) {
        let before = (state.sessionId, state.status, state.asks.map(\.requestId), state.queued.count)
        let beforeTasks = state.tasks
        let beforeInfo = (state.title, state.lastError, state.mode)
        write(state.apply(event))
        switch event {
        case .textStart, .textDelta:
            schedulePublish()
        default:
            liveRevision += 1
        }
        if case .text = event { keepPruning() }
        if case .requestFailed(let message) = event { onFailure?(message) }
        if case let .reply(id, json, error) = event {
            finish(id, json.map { .success($0) } ?? .failure(DeckRunHost.Failure(message: error ?? "Claude Code couldn't do that.")))
        }
        if state.sessionId != before.0 { onIdChange?(before.0, state.sessionId) }
        let after = (state.sessionId, state.status, state.asks.map(\.requestId), state.queued.count)
        let afterInfo = (state.title, state.lastError, state.mode)
        if after != before || afterInfo != beforeInfo || state.tasks != beforeTasks { onChange?() }
    }

    /// Redraws for streamed words at most every `publishEvery`: each redraw lays out the whole
    /// conversation, and words arrive far faster than anyone reads.
    private func schedulePublish() {
        guard !publishPending else { return }
        publishPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.publishEvery) { [weak self] in
            MainActor.assumeIsolated {
                self?.publishPending = false
                self?.liveRevision += 1
            }
        }
    }

    /// A finished block stays on screen until the transcript has it, but no longer than
    /// `LiveReply.holdFor`: this makes sure it's redrawn once that time is up.
    private func keepPruning() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.state.pruneLive()
                self.liveRevision += 1
                if self.state.live.finished.isEmpty { timer.invalidate() }
            }
        }
    }

    private func noteError(_ data: Data) {
        stderrTail = String((stderrTail + String(decoding: data, as: UTF8.self)).suffix(2000))
    }

    private func didExit() {
        guard running else { return }
        running = false
        holdTimer?.invalidate()
        try? input.fileHandleForWriting.close()
        let waiters = exitWaiters
        exitWaiters = []
        for id in Array(requests.keys) { finish(id, .failure(DeckRunHost.Failure(message: "The session ended."))) }
        waiters.forEach { $0.resume() }
        onExit?(self)
    }

    private func write(_ lines: [Data]) {
        guard running, !lines.isEmpty else { return }
        for line in lines {
            // Throws (instead of raising SIGPIPE, which Deck ignores) if Claude Code has exited.
            do { try input.fileHandleForWriting.write(contentsOf: line) } catch { return }
        }
    }
}

/// All the sessions Deck runs itself, by their current session id.
@MainActor
@Observable
final class DeckRunHost {
    static let shared = DeckRunHost()

    private(set) var runs: [String: DeckRunSession] = [:]
    /// Something the sidebar shows changed (a session started, ended, or changed status).
    @ObservationIgnored var onChange: (() -> Void)?
    /// Something you asked of a session failed (moving its work to the background): why.
    @ObservationIgnored var onFailure: ((_ message: String) -> Void)?
    /// A session exited (however it ended).
    @ObservationIgnored var onExited: (() -> Void)?
    /// A session exited without you ending it: what it said, for an alert.
    @ObservationIgnored var onCrash: ((_ name: String, _ detail: String) -> Void)?
    @ObservationIgnored private var ending: Set<String> = []

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Writing to a session that has just exited must fail, not kill Deck.
    private init() { signal(SIGPIPE, SIG_IGN) }

    func run(for sessionId: String) -> DeckRunSession? { runs[sessionId] }
    func run(forTerminalToken token: String) -> DeckRunSession? { runs.values.first { $0.terminalToken == token } }
    func owns(_ s: Session) -> Bool { s.isDeckRun && runs[s.sessionId] != nil }

    var snapshots: [DeckRunSnapshot] {
        runs.values.filter(\.running).map { r in
            DeckRunSnapshot(sessionId: r.sessionId, pid: r.pid, cwd: r.cwd, name: r.name, title: r.state.title,
                            startedAt: r.startedAt, status: r.state.status, statusSince: r.state.statusSince,
                            ask: r.state.asks.first, mode: r.state.mode, tasks: r.state.tasks, remoteId: r.remoteId)
        }
    }

    /// Starts (or resumes) a session in `folder`. The first message, if any, is sent right away.
    @discardableResult
    func start(in folder: String, _ launch: HeadlessLaunch, firstMessage: String? = nil) throws -> DeckRunSession {
        guard runs[launch.sessionId]?.running != true else { throw Failure(message: "That session is already running in Deck.") }
        guard let claude = ClaudeCLI.locate() else {
            throw Failure(message: "Couldn't find the claude command. Install Claude Code, then try again.")
        }
        // Its terminal tools: Deck's own card asks you before any command Claude sends runs.
        let token = UUID().uuidString
        var launch = launch
        if let binary = TerminalHub.binary {
            launch.mcpConfig = TerminalMCP.config(binary: binary, socket: TerminalHub.socketPath, token: token)
            launch.allowedTools = TerminalMCP.allowedTools
        }
        // Claude in Chrome, as in your terminal sessions: `-p` ignores "Enabled by default" itself.
        launch.chrome = ClaudeGlobalConfig.chromeByDefault
        guard let args = HeadlessCLI.arguments(launch) else { throw Failure(message: "That isn't a valid session id.") }
        let started = DeckRuns.all().first { $0.sessionId == launch.sessionId }?.startedAt ?? Date()
        let name = launch.name.trimmingCharacters(in: .whitespaces)
        let run = DeckRunSession(sessionId: launch.sessionId, cwd: folder, name: name.isEmpty ? nil : name,
                                 startedAt: launch.resume ? started : Date())
        run.terminalToken = token
        run.onChange = { [weak self] in self?.onChange?() }
        run.onIdChange = { [weak self, weak run] old, new in
            guard let self, let run else { return }
            runs[old] = nil
            runs[new] = run
            DeckRuns.record(DeckRun(sessionId: new, cwd: run.cwd, name: run.name, startedAt: Date()))
            onChange?()
        }
        run.onExit = { [weak self] run in self?.exited(run) }
        run.onFailure = { [weak self] message in self?.onFailure?(message) }
        try run.launch(executable: claude, arguments: args, path: Self.path)
        runs[launch.sessionId] = run
        DeckRuns.record(DeckRun(sessionId: launch.sessionId, cwd: folder, name: run.name, startedAt: run.startedAt))
        if let firstMessage, !firstMessage.isEmpty { run.send(firstMessage) }
        onChange?()
        return run
    }

    /// Ends a session and waits for it to exit.
    func end(_ sessionId: String) async {
        guard let run = runs[sessionId] else { return }
        ending.insert(run.sessionId)
        await run.end()
    }

    /// Before Deck quits: remembers which sessions were running (to offer them back next time)
    /// and ends them all.
    func endAllForQuit() async {
        DeckRuns.setResumeOnLaunch(Set(runs.values.filter(\.running).map(\.sessionId)))
        await withTaskGroup(of: Void.self) { group in
            for run in runs.values where run.running {
                ending.insert(run.sessionId)
                group.addTask { await run.end() }
            }
        }
    }

    var runningCount: Int { runs.values.filter(\.running).count }
    var working: [DeckRunSession] { runs.values.filter { $0.running && $0.state.status != "idle" } }

    private func exited(_ run: DeckRunSession) {
        runs[run.sessionId] = nil
        TerminalHub.shared.close(run.sessionId)
        let byYou = ending.remove(run.sessionId) != nil
        if !byYou {
            let detail = run.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            onCrash?(run.name ?? (run.cwd as NSString).lastPathComponent,
                     detail.isEmpty ? "Claude Code exited. The conversation is kept: you can resume it." : String(detail.suffix(600)))
        }
        onExited?()
    }

    /// Your shell's PATH (read once), then the usual places.
    nonisolated static let path: String = {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-ilc", ShellPath.probe]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        var found: String?
        if (try? p.run()) != nil {
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            found = ShellPath.extract(String(decoding: data, as: UTF8.self))
        }
        return ShellPath.merged(found, fallback: Routines.searchPath)
    }()
}

/// What Deck does for a session it runs, in place of typing into a terminal. `Ghostty`'s actions
/// hand over to these first, so nothing ever looks for a terminal for one of these sessions.
@MainActor
enum DeckRunDriver {
    typealias Failure = DeckRunHost.Failure

    private static func run(_ s: Session) throws -> DeckRunSession {
        guard let run = DeckRunHost.shared.run(for: s.sessionId), run.running else {
            throw Failure(message: "This session isn't running in Deck any more.")
        }
        return run
    }

    static func send(text: String, images: [URL], to s: Session) throws {
        let run = try run(s)
        // Images go as images; anything Deck can't read is named by path, for Claude to open.
        var payloads: [ImagePayload] = []
        var unread: [String] = []
        for url in images {
            if let p = ImagePayload.load(url) { payloads.append(p) } else { unread.append(url.path) }
        }
        let message = ([text] + unread).filter { !$0.isEmpty }.joined(separator: "\n")
        run.send(message, images: payloads)
    }

    /// Enter: allow once; 2: always allow (only where Claude Code offered a rule); Escape: deny.
    /// Only ever called for a click or the approval shortcut.
    static func press(key: String, on s: Session, expectedSince: Double?) throws {
        let answer: PermissionAnswer
        switch key {
        case "enter": answer = .allowOnce
        case "2": answer = .allowAlways
        case "escape": answer = .deny(reason: nil)
        default: throw Failure(message: "Deck doesn't answer prompts with that key.")
        }
        guard try run(s).answer(answer, expectedStamp: expectedSince) else { throw Ghostty.Failure.promptChanged }
    }

    static func answer(_ answer: PermissionAnswer, for s: Session) throws {
        guard try run(s).answer(answer) else { throw Ghostty.Failure.promptChanged }
    }

    static func interrupt(_ s: Session) throws {
        let run = try run(s)
        guard run.state.busy else { throw Ghostty.Failure.notWorking }
        run.interrupt()
    }

    static func stopTask(_ taskId: String, in s: Session) throws {
        let run = try run(s)
        guard run.state.tasks.contains(where: { $0.id == taskId && $0.state == .running }) else {
            throw Failure(message: "That task has already ended.")
        }
        run.stopTask(taskId)
    }

    static func background(_ s: Session) throws {
        let run = try run(s)
        guard run.state.status == "busy" else { throw Ghostty.Failure.notWorking }
        run.background()
    }

    /// Ends and resumes it, so new skills, MCP servers and settings load. Only between turns.
    /// `folder`: where to carry on (/cd), else where it is.
    static func restart(_ s: Session, in folder: String? = nil) async throws {
        let run = try run(s)
        guard run.state.status == "idle" else { throw Ghostty.Failure.notIdle }
        // Back in the same mode it was in.
        let (cwd, name, mode) = (folder ?? run.cwd, run.name ?? "", PermissionMode(claudeCode: run.state.mode))
        let dirs = [AttachmentStore.dir.path] + run.extraDirs
        await DeckRunHost.shared.end(s.sessionId)
        try DeckRunHost.shared.start(in: cwd, HeadlessLaunch(sessionId: s.sessionId, resume: true, name: name,
                                                              addDirs: dirs, mode: mode))
    }

    static func setRemoteControl(_ on: Bool, for s: Session) async throws { try await run(s).setRemoteControl(on) }

    static func end(_ s: Session) async {
        await DeckRunHost.shared.end(s.sessionId)
    }

    /// Resumes an ended session in Deck, in `mode` (else the one it last ran in).
    static func resume(_ s: Session, mode: PermissionMode? = nil) throws {
        let mode = mode ?? SessionLoader.lastPermissionMode(s.transcriptURL)
        try DeckRunHost.shared.start(in: s.cwd, HeadlessLaunch(sessionId: s.sessionId, resume: true, name: s.name ?? "",
                                                                addDirs: [AttachmentStore.dir.path], mode: mode))
    }

    static let noTerminal = Failure(message: "This session runs in Deck, so it has no terminal. To use one, move it to Ghostty (More ▸ Move to Ghostty).")
}
