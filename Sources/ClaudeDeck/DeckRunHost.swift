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
    private(set) var state: HeadlessState
    private(set) var pid: Int32?
    private(set) var running = false
    /// The end of what Claude Code wrote to stderr, to explain an unexpected exit.
    private(set) var stderrTail = ""
    /// Bumped as the reply streams (at most every `publishEvery`), so the conversation redraws.
    private(set) var liveRevision = 0

    var sessionId: String { state.sessionId }

    /// Its status or prompts changed (not each word): the sidebar refreshes.
    @ObservationIgnored var onChange: (() -> Void)?
    /// `/clear` started a new conversation, with a new id, in the same process.
    @ObservationIgnored var onIdChange: ((_ old: String, _ new: String) -> Void)?
    @ObservationIgnored var onExit: ((DeckRunSession) -> Void)?
    /// Stop cancelled messages Claude Code was holding: back to the message box.
    @ObservationIgnored var onReturned: ((_ texts: [String]) -> Void)?
    /// A message you took back had already been read.
    @ObservationIgnored var onAlreadyRead: ((_ text: String) -> Void)?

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

    /// Stops Claude's current turn. The messages you'd queued go back to the message box (`onReturned`).
    func interrupt() {
        let (lines, returned) = state.interrupt()
        write(lines)
        if !returned.isEmpty { onReturned?(returned.map(\.text)) }
        onChange?()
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

    /// Switches who approves what (Auto, Ask…) without restarting.
    func setMode(_ mode: PermissionMode) {
        write(state.setMode(mode))
        onChange?()
    }

    /// Takes a queued message back. False if Claude has already read it.
    @discardableResult
    func removeHeld(_ id: UUID) -> Bool {
        guard let lines = state.removeHeld(id) else { return false }
        write(lines)
        onChange?()
        return true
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
        let before = (state.sessionId, state.status, state.asks.map(\.requestId), state.held.count)
        let beforeInfo = (state.title, state.lastError, state.mode)
        write(state.apply(event))
        switch event {
        case .textStart, .textDelta:
            schedulePublish()
        default:
            liveRevision += 1
        }
        if case .text = event { keepPruning() }
        for note in state.takeNotes() {
            switch note {
            case .returned(let texts): onReturned?(texts)
            case .alreadyRead(let text): onAlreadyRead?(text)
            }
        }
        if state.sessionId != before.0 { onIdChange?(before.0, state.sessionId) }
        let after = (state.sessionId, state.status, state.asks.map(\.requestId), state.held.count)
        let afterInfo = (state.title, state.lastError, state.mode)
        if after != before || afterInfo != beforeInfo { onChange?() }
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
    /// You interrupted a turn: the messages you'd queued, to put back in the message box.
    @ObservationIgnored var onReturned: ((_ sessionId: String, _ texts: [String]) -> Void)?
    /// A message you took back had already been read by Claude: what it was, for an alert.
    @ObservationIgnored var onAlreadyRead: ((_ sessionId: String, _ text: String) -> Void)?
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
    func owns(_ s: Session) -> Bool { s.isDeckRun && runs[s.sessionId] != nil }

    var snapshots: [DeckRunSnapshot] {
        runs.values.filter(\.running).map { r in
            DeckRunSnapshot(sessionId: r.sessionId, pid: r.pid, cwd: r.cwd, name: r.name, title: r.state.title,
                            startedAt: r.startedAt, status: r.state.status, statusSince: r.state.statusSince,
                            ask: r.state.asks.first, mode: r.state.mode)
        }
    }

    /// Starts (or resumes) a session in `folder`. The first message, if any, is sent right away.
    @discardableResult
    func start(in folder: String, _ launch: HeadlessLaunch, firstMessage: String? = nil) throws -> DeckRunSession {
        guard runs[launch.sessionId]?.running != true else { throw Failure(message: "That session is already running in Deck.") }
        guard let claude = ClaudeCLI.locate() else {
            throw Failure(message: "Couldn't find the claude command. Install Claude Code, then try again.")
        }
        guard let args = HeadlessCLI.arguments(launch) else { throw Failure(message: "That isn't a valid session id.") }
        let started = DeckRuns.all().first { $0.sessionId == launch.sessionId }?.startedAt ?? Date()
        let name = launch.name.trimmingCharacters(in: .whitespaces)
        let run = DeckRunSession(sessionId: launch.sessionId, cwd: folder, name: name.isEmpty ? nil : name,
                                 startedAt: launch.resume ? started : Date())
        run.onChange = { [weak self] in self?.onChange?() }
        run.onIdChange = { [weak self, weak run] old, new in
            guard let self, let run else { return }
            runs[old] = nil
            runs[new] = run
            DeckRuns.record(DeckRun(sessionId: new, cwd: run.cwd, name: run.name, startedAt: Date()))
            onChange?()
        }
        run.onExit = { [weak self] run in self?.exited(run) }
        run.onReturned = { [weak self, weak run] texts in
            guard let self, let run else { return }
            onReturned?(run.sessionId, texts)
        }
        run.onAlreadyRead = { [weak self, weak run] text in
            guard let self, let run else { return }
            onAlreadyRead?(run.sessionId, text)
        }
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

    static func removeQueued(_ text: String, in s: Session) throws {
        let run = try run(s)
        guard let held = run.state.held.first(where: { $0.text == text }), run.removeHeld(held.id) else {
            throw Ghostty.Failure.queueTaken
        }
    }

    /// Ends and resumes it, so new skills, MCP servers and settings load. Only between turns.
    static func restart(_ s: Session) async throws {
        let run = try run(s)
        guard run.state.status == "idle" else { throw Ghostty.Failure.notIdle }
        // Back in the same mode it was in.
        let (cwd, name, mode) = (run.cwd, run.name ?? "", PermissionMode(claudeCode: run.state.mode))
        await DeckRunHost.shared.end(s.sessionId)
        try DeckRunHost.shared.start(in: cwd, HeadlessLaunch(sessionId: s.sessionId, resume: true, name: name,
                                                              addDirs: [AttachmentStore.dir.path], mode: mode))
    }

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
