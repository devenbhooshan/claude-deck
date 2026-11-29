import AppKit
import Foundation

/// Drives Ghostty (1.3+) over AppleScript: find the terminal hosting a session,
/// type into it, press keys, and bring it to the front.
///
/// Safety rules, enforced here so every caller gets them:
/// - Before any action, the same script re-checks that the terminal is still in the session's
///   folder and still shows a Claude title; otherwise nothing is typed (`mismatch`).
/// - Messages are only typed when the session isn't showing a dialog, and keys only answer
///   the dialog you were shown (`PromptGuard`, from a fresh read of the session's record).
/// - Only "terminal not found / moved" is retried, never a half-finished action.
enum Ghostty {
    enum Failure: LocalizedError {
        case script(String)
        case notFound
        case promptOpen
        case promptChanged
        case invalidSession
        case notWorking
        case notIdle
        case stillRunning
        case wontStop
        case queueTaken
        case queuedImage
        case notPutBack
        case background

        var errorDescription: String? {
            switch self {
            case .script(let msg): msg
            case .notFound: "Couldn't find this session's Ghostty terminal. Is it running in Ghostty?"
            case .promptOpen: "Claude is showing a prompt. Answer it first, then send your message."
            case .promptChanged: "That prompt was already answered or has changed. Nothing was sent."
            case .invalidSession: "This doesn't look like a Claude Code session id, so it wasn't resumed."
            case .notWorking: "Claude had already finished that step, so nothing was stopped."
            case .notIdle: "Claude is working or showing a prompt. Restart once it's idle."
            case .stillRunning: "Claude didn't quit, so it wasn't restarted. Check the terminal."
            case .wontStop: "Claude didn't stop, so the session was left open. Check the terminal."
            case .queueTaken: "Claude already picked that message up, or is showing a prompt. Nothing was removed."
            case .queuedImage: "Another queued message has an image, which Deck can't put back. Press ↑ in the terminal to edit the queue there."
            case .notPutBack: "That message was removed, but your other queued messages couldn't go back, so they're on the clipboard."
            case .background: "This is a background session (claude --bg), and Deck has no attached window for it that's ready, so nothing was typed or pressed. Click Open to attach one (or give a just-opened one a moment), then try again."
            }
        }
    }

    private final class IdCache: @unchecked Sendable {
        private var ids: [String: String] = [:]
        private let lock = NSLock()

        subscript(key: String) -> String? {
            get { lock.withLock { ids[key] } }
            set { lock.withLock { ids[key] = newValue } }
        }

        func values(except key: String) -> Set<String> {
            lock.withLock { Set(ids.filter { $0.key != key }.values) }
        }
    }

    /// Terminal ids by session (and process), once found.
    private static let cache = IdCache()
    /// Terminals Deck opened for a session, by session id: the way to tell apart two Claude
    /// sessions in the same folder before the new one has a title. Survives restarts.
    private static let opened = IdCache()
    /// Windows Deck opened to attach a background session (`claude attach`), by session id. Never
    /// picked for any other session, though they're Claude terminals in that session's folder.
    private static let attachWindows = IdCache()

    /// Remembers that `terminalId` (from `newSession`) is running this session.
    static func adopt(_ terminalId: String, for sessionId: String) {
        opened[sessionId] = terminalId
    }

    private static func cacheKey(_ s: Session) -> String { "\(s.sessionId):\(s.pid ?? 0)" }

    /// Every character Claude Code starts its title with, for the in-script check.
    private static let marks: String = String(TerminalMatch.claudeMarks)
        + String(String.UnicodeScalarView((0x2800...0x28FF).compactMap(Unicode.Scalar.init)))

    // MARK: - Actions

    /// Resolves and caches the session's terminal ahead of time so the first action is instant.
    static func prewarm(_ session: Session) async {
        guard !session.isDeckRun else { return }
        _ = try? await terminalId(for: session)
    }

    /// Types a message (as typed input, not a paste, so Claude treats it as yours) and presses Return.
    /// Images are pasted as file paths first, which Claude Code turns into image attachments.
    static func send(text: String, images: [URL] = [], to session: Session) async throws {
        if session.isDeckRun { return try await DeckRunDriver.send(text: text, images: images, to: session) }
        guard PromptGuard.canType(session.pid.flatMap(SessionLoader.record(pid:))) else { throw Failure.promptOpen }
        let typed = text.isEmpty ? "" : Safety.typedTextAction(text)
        try await act(on: session, """
              repeat with i from 6 to count of argv
                input text (item i of argv) to t
                -- Give Claude Code a moment to load each image before the next paste.
                delay 0.3
              end repeat
              if (item 4 of argv) is not "" then
                if (count of argv) > 5 then input text " " to t
                perform action (item 4 of argv) on t
              end if
              -- Return right after typing counts as part of the typing burst (a new line); pause first.
              delay 0.25
              send key "enter" to t
            """, args: [typed, ""] + images.map(\.path))
    }

    /// Presses a key in the session's permission dialog, only if it's still the one you saw.
    static func press(key: String, on session: Session, expectedSince: Double?) async throws {
        if session.isDeckRun { return try await DeckRunDriver.press(key: key, on: session, expectedSince: expectedSince) }
        let record = session.pid.flatMap(SessionLoader.record(pid:))
        guard PromptGuard.canAnswer(record, expectedSince: expectedSince) else { throw Failure.promptChanged }
        // Ghostty's `send key` has no name for digit keys, so option numbers ("2" = Always Allow)
        // are typed instead; Enter and Escape are sent as keys.
        if key.count == 1, key.first!.isNumber {
            try await act(on: session, """
                  perform action ("text:" & (item 4 of argv)) on t
                """, args: [key, ""])
        } else {
            try await act(on: session, """
                  send key (item 4 of argv) to t
                """, args: [key, ""])
        }
    }

    /// Turns Remote Control on or off with Claude Code's /remote-control. Off opens its dialog
    /// (Disconnect, Show QR code, Continue, with Continue selected) and picks Disconnect. Both work
    /// while Claude is mid-step. Ghostty's `send key` has no arrow keys, so ↑ is typed as its escape
    /// sequence, passed in rather than written in the script, where AppleScript would reject `\x`.
    static func setRemoteControl(_ on: Bool, for session: Session) async throws {
        if session.isDeckRun { throw DeckRunHost.Failure(message: "Remote Control needs a terminal. Move this session to Ghostty first (More ▸ Move to Ghostty).") }
        guard PromptGuard.canType(session.pid.flatMap(SessionLoader.record(pid:))) else { throw Failure.promptOpen }
        try await act(on: session, """
              perform action "text:/remote-control" on t
              delay 0.25
              send key "enter" to t
              if (item 4 of argv) is "off" then
                delay 1
                perform action (item 5 of argv) on t
                delay 0.2
                perform action (item 5 of argv) on t
                delay 0.2
                send key "enter" to t
              end if
            """, args: [on ? "on" : "off", #"text:\x1b[A"#])
    }

    /// Stops Claude's current step (Esc), only if it's still working.
    static func interrupt(_ session: Session) async throws {
        if session.isDeckRun { return try await DeckRunDriver.interrupt(session) }
        guard PromptGuard.canInterrupt(session.pid.flatMap(SessionLoader.record(pid:))) else { throw Failure.notWorking }
        try await act(on: session, """
              send key "escape" to t
            """, args: ["", ""])
    }

    /// Moves the command or agent Claude is waiting on to the background (Ctrl+B), only if it's
    /// still working: at the prompt Ctrl+B would move the cursor. Ghostty's `send key` takes no
    /// modifiers, so it's typed as its control character, passed in like the ↑ above.
    static func background(_ session: Session) async throws {
        if session.isDeckRun { throw DeckRunHost.Failure(message: "Moving a running command to the background needs a terminal, so Deck can't do it for this session.") }
        guard PromptGuard.canInterrupt(session.pid.flatMap(SessionLoader.record(pid:))) else { throw Failure.notWorking }
        try await act(on: session, """
              perform action (item 4 of argv) on t
            """, args: [#"text:\x02"#, ""])
    }

    /// Takes one message out of Claude's queue (see `QueuedMessages`). `pulledBack` says the queue
    /// really came back: if Claude took it first, ↑ recalled an old prompt, which is cleared without
    /// retyping anything, or the kept messages would be sent twice.
    static func removeQueued(_ text: String, from queued: [String], in session: Session,
                             pulledBack: @MainActor () -> Bool) async throws {
        // A session Deck runs sent it to Claude Code already: no taking it back, as in the terminal.
        if session.isDeckRun { throw Failure.queueTaken }
        let kept = QueuedMessages.without(text, in: queued)
        guard !kept.contains(where: QueuedMessages.hasImage) else { throw Failure.queuedImage }
        guard PromptGuard.canInterrupt(session.pid.flatMap(SessionLoader.record(pid:))) else { throw Failure.queueTaken }
        try await act(on: session, """
              perform action (item 4 of argv) on t
            """, args: [#"text:\x1b[A"#, ""])
        let deadline = Date().addingTimeInterval(2)
        var pulled = false
        while !pulled, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            pulled = await pulledBack()
        }
        try await act(on: session, """
              perform action (item 4 of argv) on t
              delay 0.3
            """, args: [QueuedMessages.clearAction(for: queued), ""])
        guard pulled else { throw Failure.queueTaken }
        for (i, message) in kept.enumerated() {
            do {
                try await send(text: message, to: session)
            } catch {
                await MainActor.run {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(kept[i...].joined(separator: "\n\n"), forType: .string)
                }
                throw Failure.notPutBack
            }
        }
    }

    /// Restarts Claude in the session's own terminal so it picks up new skills, MCP servers and
    /// settings: types /exit, waits for the process to quit, then runs `claude --resume <id>` in
    /// the same shell (keeping its well-known launch flags).
    static func restart(_ session: Session) async throws {
        if session.isDeckRun { return try await DeckRunDriver.restart(session) }
        guard !session.isBackground else { throw Failure.background }
        guard let pid = session.pid, PromptGuard.canRestart(SessionLoader.record(pid: pid)) else { throw Failure.notIdle }
        guard let command = Safety.resumeCommand(sessionId: session.sessionId, originalArgs: arguments(of: pid), addDirs: readable)
        else { throw Failure.invalidSession }
        try await send(text: "/exit", to: session)
        let id = try await terminalId(for: session)
        // The resumed session keeps its id but gets a new process: point it at this terminal.
        adopt(id, for: session.sessionId)
        let deadline = Date().addingTimeInterval(15)
        while SessionLoader.isAlive(pid) {
            if Date() > deadline { throw Failure.stillRunning }
            try await Task.sleep(for: .milliseconds(250))
        }
        // Let the shell print its prompt before typing.
        try await Task.sleep(for: .milliseconds(400))
        let result = try await run("""
            on run argv
              tell application "Ghostty"
                set t to terminal id (item 1 of argv)
                if (working directory of t) is not (item 2 of argv) then return "mismatch"
                perform action (item 3 of argv) on t
                delay 0.25
                send key "enter" to t
              end tell
              return "ok"
            end run
            """, args: [id, session.cwd, Safety.typedTextAction(command)])
        if result.trimmingCharacters(in: .whitespacesAndNewlines) != "ok" { throw Failure.notFound }
    }

    /// Ends a session: stops Claude's current step or dismisses its prompt (Esc), quits it with
    /// /exit, and once it has quit closes its terminal (only if it's still in the session's folder).
    static func end(_ session: Session) async throws {
        if session.isDeckRun { return await DeckRunDriver.end(session) }
        guard !session.isBackground else { throw Failure.background }
        guard let pid = session.pid, SessionLoader.isAlive(pid) else { return }
        // Back to Claude's prompt first: /exit can only be typed there.
        for _ in 0..<3 {
            guard let status = SessionLoader.record(pid: pid)?.status, status == "busy" || status == "waiting" else { break }
            try await act(on: session, """
                  send key "escape" to t
                """, args: ["", ""])
            try await waitFor(seconds: 5) {
                let s = SessionLoader.record(pid: pid)?.status
                return s != "busy" && s != "waiting"
            }
        }
        guard PromptGuard.canEnd(SessionLoader.record(pid: pid)) else { throw Failure.wontStop }
        let id = try await terminalId(for: session)
        try await send(text: "/exit", to: session)
        guard try await waitFor(seconds: 15, { !SessionLoader.isAlive(pid) }) else { throw Failure.stillRunning }
        // Let Claude's exit settle so the shell is back at its prompt.
        try await Task.sleep(for: .milliseconds(300))
        _ = try await run("""
            on run argv
              tell application "Ghostty"
                set t to terminal id (item 1 of argv)
                set AppleScript's text item delimiters to character id 31
                set okDirs to text items of (item 2 of argv)
                set AppleScript's text item delimiters to ""
                if okDirs does not contain (working directory of t) then return "mismatch"
                close t
              end tell
              return "ok"
            end run
            """, args: [id, TerminalMatch.foldersArgument(session.cwd)])
    }

    /// Polls `done` every 250ms; false if it's still not true after `seconds`.
    @discardableResult
    private static func waitFor(seconds: Double, _ done: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > deadline { return false }
            try await Task.sleep(for: .milliseconds(250))
        }
        return true
    }

    /// A process's command line, split on spaces (enough for the plain flags a restart keeps).
    private static func arguments(of pid: Int32) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "args=", "-p", String(pid)]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static let bundleId = "com.mitchellh.ghostty"

    /// Brings up a terminal Deck opened, by id: one whose session hasn't started yet.
    static func focus(terminal id: String) async throws {
        _ = try await run("""
            on run argv
              tell application "Ghostty"
                set t to terminal id (item 1 of argv)
                activate
                focus t
              end tell
            end run
            """, args: [id])
    }

    static func focus(_ session: Session) async throws {
        if session.isDeckRun { throw await DeckRunDriver.noTerminal }
        try await act(on: session, """
              focus t
              activate
            """, args: ["", ""])
    }

    /// Opens a new Ghostty window that resumes an ended session.
    /// Folders every session Deck starts may read: its attachments, so Claude can open the
    /// screenshots and files you send without asking for the folder first.
    private static var readable: [String] { [AttachmentStore.dir.path] }

    static func resume(_ session: Session) async throws {
        if session.isDeckRun { return try await DeckRunDriver.resume(session) }
        // `--resume` on a background session starts a copy of it.
        guard !session.isBackground else { throw Failure.background }
        // The id is typed into a shell, so it must be exactly a session id.
        guard Safety.isSessionId(session.sessionId) else { throw Failure.invalidSession }
        guard let command = Safety.resumeCommand(sessionId: session.sessionId, originalArgs: [], addDirs: readable)
        else { throw Failure.invalidSession }
        let id = try await openWindow(in: session.cwd, typing: command)
        adopt(id, for: session.sessionId)
    }

    /// Opens a new Ghostty window in `folder` and starts Claude Code there, new or forked, with the
    /// options asked for. Returns the new terminal's id, to `adopt` once the session appears.
    static func newSession(in folder: String, _ launch: SessionLaunch) async throws -> String {
        var launch = launch
        launch.addDirs = readable
        guard let command = Safety.launchCommand(launch) else { throw Failure.invalidSession }
        return try await openWindow(in: folder, typing: command)
    }

    /// Opens a new Ghostty window in a background session's folder running `claude attach <id>`, and
    /// makes it the one window that session is answered and typed in. Returns its id.
    static func attach(_ session: Session) async throws -> String {
        guard session.isBackground, let command = session.jobId.flatMap(BackgroundAgents.attachCommand) else {
            throw Failure.invalidSession
        }
        let id = try await openWindow(in: session.cwd, typing: command)
        adopt(id, for: session.sessionId)
        attachWindows[session.sessionId] = id
        return id
    }

    /// Whether the window Deck attached to this background session is still open.
    static func attachWindowIsOpen(for sessionId: String) async -> Bool {
        guard let id = attachWindows[sessionId], let all = try? await terminals() else { return false }
        return all.contains { $0.id == id }
    }

    /// The folder is passed as Ghostty's working directory (never through the shell); `command`
    /// is a fixed string we built, typed into the new shell.
    private static func openWindow(in folder: String, typing command: String) async throws -> String {
        let id = try await run("""
            on run argv
              tell application "Ghostty"
                set cfg to new surface configuration
                set initial working directory of cfg to (item 1 of argv)
                set initial input of cfg to ((item 2 of argv) & linefeed)
                set w to new window with configuration cfg
                set t to focused terminal of selected tab of w
                -- Activating alone can raise another Ghostty window (one in a full-screen Space);
                -- focusing the new terminal brings up the window that may be asking you something.
                activate
                focus t
                return id of t
              end tell
            end run
            """, args: [folder, command])
        return id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Terminal lookup

    /// Runs `body` (AppleScript using `t`) on the session's terminal after re-checking, in the same
    /// script, that it's still in the session's folder with a Claude title. argv: 1 id, 2 folder,
    /// 3 marks, then `args`. A stale cached id is re-resolved once; other failures aren't retried.
    private static func act(on session: Session, _ body: String, args: [String]) async throws {
        let script = """
            on run argv
              tell application "Ghostty"
                set t to terminal id (item 1 of argv)
                set n to name of t
                set d to working directory of t
              end tell
              set AppleScript's text item delimiters to character id 31
              set okDirs to text items of (item 2 of argv)
              set AppleScript's text item delimiters to ""
              if okDirs does not contain d then return "mismatch"
              if n is "" then return "mismatch"
              if (character 1 of n) is not in (item 3 of argv) then return "mismatch"
              tell application "Ghostty"
            \(body)
              end tell
              return "ok"
            end run
            """
        let key = cacheKey(session)
        for attempt in 0..<2 {
            let id = try await terminalId(for: session)
            let result: String
            do {
                result = try await run(script, args: [id, TerminalMatch.foldersArgument(session.cwd), marks] + args)
            } catch Failure.script(let msg) where msg.contains("-1728") || msg.contains("terminal id") {
                result = "mismatch" // The cached terminal is gone.
            }
            if result.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" { return }
            cache[key] = nil
            if attempt == 1 { throw Failure.notFound }
        }
    }

    private static func terminalId(for session: Session) async throws -> String {
        let key = cacheKey(session)
        if let id = cache[key] { return id }
        let found = TerminalMatch.find(for: session, in: try await terminals(),
                                       claimed: cache.values(except: key).union(attachWindows.values(except: session.sessionId)),
                                       preferred: opened[session.sessionId])
        guard let id = found?.id else { throw session.isBackground ? Failure.background : Failure.notFound }
        cache[key] = id
        return id
    }

    static func terminals() async throws -> [GhosttyTerminal] {
        // Fetch each property for all terminals in one Apple event, then join locally with
        // separators (US/RS) that can't appear in titles.
        let out = try await run("""
            on run argv
              set fs to character id 31
              set rs to character id 30
              tell application "Ghostty"
                set ids to id of terminals
                set names to name of terminals
                set dirs to working directory of terminals
              end tell
              set out to ""
              repeat with i from 1 to count of ids
                set d to ""
                try
                  set d to item i of dirs as text
                end try
                set out to out & (item i of ids) & fs & (item i of names) & fs & d & rs
              end repeat
              return out
            end run
            """)
        return TerminalMatch.parse(out)
    }

    private static func run(_ script: String, args: [String] = []) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", script] + args
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do {
                    try p.run()
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    let errData = err.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if p.terminationStatus != 0 {
                        let msg = String(data: errData, encoding: .utf8) ?? "osascript failed"
                        cont.resume(throwing: Failure.script(msg.trimmingCharacters(in: .whitespacesAndNewlines)))
                    } else {
                        cont.resume(returning: String(data: data, encoding: .utf8) ?? "")
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
