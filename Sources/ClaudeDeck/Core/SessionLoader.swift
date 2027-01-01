import Foundation

/// Reads Claude Code's session records (~/.claude/sessions) and transcripts (~/.claude/projects).
enum SessionLoader {
    /// A fresh read of one session's record, used right before typing into or answering it.
    static func record(pid: Int32) -> SessionRecord? {
        let url = ClaudePaths.sessions.appendingPathComponent("\(pid).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionRecord.self, from: data)
    }

    static func loadLive(cache: [String: TitleInfo], alive: (Int32) -> Bool = isAlive,
                         tasks: () -> [Int32: [BackgroundTask]] = BackgroundTasks.snapshot) -> ([Session], [String: TitleInfo]) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: ClaudePaths.sessions.path) else { return ([], [:]) }
        let requests = PendingRequests.load()
        var updates: [String: TitleInfo] = [:]
        var sessions: [String: Session] = [:]
        // The process list is read once, and only if some session runs a background task.
        var running: [Int32: [BackgroundTask]]?
        for file in files where file.hasSuffix(".json") {
            let url = ClaudePaths.sessions.appendingPathComponent(file)
            guard let data = try? Data(contentsOf: url),
                  let rec = try? JSONDecoder().decode(SessionRecord.self, from: data),
                  !rec.isHeadless, alive(rec.pid) else { continue }
            let transcript = ClaudePaths.transcript(for: rec.sessionId, cwd: rec.cwd)
            let (title, update, info) = details(for: transcript, cache: cache)
            if let transcript, let update { updates[transcript.path] = update }
            let activeAt = transcript.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            // A working session that has written nothing for a while may be running a long command:
            // look, so it isn't taken for stuck.
            let quiet = rec.status == "busy" && activeAt.map { Date().timeIntervalSince($0) > 60 } == true
            var background: [BackgroundTask] = []
            if rec.status == "shell" || quiet {
                if running == nil { running = tasks() }
                background = running?[rec.pid] ?? []
            }
            let status: SessionStatus = switch rec.status {
            case "waiting": .waiting
            case "busy": .busy
            case "shell": !background.isEmpty && background.allSatisfy(\.isServer) ? .idle : .background
            default: .idle
            }
            var s = Session(
                sessionId: rec.sessionId, pid: rec.pid, cwd: rec.cwd, name: rec.name, title: title,
                status: status, waitingFor: rec.waitingFor,
                updatedAt: Date(timeIntervalSince1970: (rec.updatedAt ?? rec.startedAt ?? 0) / 1000),
                transcriptURL: transcript,
                statusSince: rec.statusUpdatedAt.map { Date(timeIntervalSince1970: $0 / 1000) },
                startedAt: rec.startedAt.map { Date(timeIntervalSince1970: $0 / 1000) }, background: background, replies: info.replies, replyTexts: info.replyTexts, handoffs: info.handoffs, tasks: info.tasks, peers: info.peers,
                remoteId: rec.bridgeSessionId, activeAt: activeAt, isBackground: rec.isBackground, jobId: rec.jobId)
            // Only trust a captured request made around the time this prompt opened.
            if status == .waiting, let req = requests[rec.sessionId],
               req.date.timeIntervalSince(s.statusSince ?? .distantPast) > -10 {
                s.pendingTool = req.tool
            }
            // A resumed session can briefly have two records; keep the newest.
            if let existing = sessions[s.id], existing.updatedAt > s.updatedAt { continue }
            sessions[s.id] = s
        }
        // A stable order: by start time (oldest first), never by status or activity, so a session
        // doesn't move when it starts or stops working. New sessions join at the end.
        return (sessions.values.sorted(by: startOrder), updates)
    }

    static func startOrder(_ a: Session, _ b: Session) -> Bool {
        (a.startedAt ?? .distantFuture, a.sessionId) < (b.startedAt ?? .distantFuture, b.sessionId)
    }

    /// A session Deck runs, as the sidebar shows it: its state comes from Deck's own connection to
    /// it, its title and replies from its transcript (once it has one).
    static func deckRun(_ run: DeckRunSnapshot, cache: [String: TitleInfo]) -> (Session, TitleInfo?) {
        let transcript = ClaudePaths.transcript(for: run.sessionId, cwd: run.cwd)
        let (title, update, info) = details(for: transcript, cache: cache)
        let status: SessionStatus = switch run.status {
        case "waiting": .waiting
        case "busy": .busy
        default: .idle
        }
        let activeAt = transcript.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        var s = Session(sessionId: run.sessionId, pid: run.pid, cwd: run.cwd, name: run.name, title: title ?? run.title,
                        status: status, waitingFor: run.ask?.waitingFor, updatedAt: activeAt ?? run.startedAt,
                        transcriptURL: transcript, statusSince: run.statusSince, startedAt: run.startedAt,
                        replies: info.replies, replyTexts: info.replyTexts, handoffs: info.handoffs, tasks: info.tasks, peers: info.peers,
                        activeAt: activeAt)
        s.isDeckRun = true
        s.permissionMode = run.mode
        s.deckTasks = run.tasks
        s.remoteId = run.remoteId
        if let ask = run.ask, ask.kind == .tool {
            s.pendingTool = ask.tool
            s.pendingRules = ask.rules
        }
        return (s, update)
    }

    /// The permission mode a session last ran in, from its transcript (each message records it):
    /// what resuming it offers first.
    static func lastPermissionMode(_ url: URL?) -> PermissionMode? {
        guard let url else { return nil }
        let (lines, _) = TailReader.read(url, from: nil, maxBytes: 512_000)
        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let mode = obj["permissionMode"] as? String else { continue }
            return PermissionMode(claudeCode: mode)
        }
        return nil
    }

    /// `deckRuns`: sessions Deck ran itself. Their transcripts are marked headless like a script's,
    /// but they're yours, so they're listed (and marked as Deck's, to resume in Deck).
    static func loadRecent(excluding: Set<String>, cache: [String: TitleInfo], now: Date = Date(),
                           deckRuns: Set<String> = []) -> [Session] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: ClaudePaths.projects, includingPropertiesForKeys: nil) else { return [] }
        let cutoff = now.addingTimeInterval(-7 * 86400)
        var found: [(URL, Date)] = []
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for f in files where f.pathExtension == "jsonl" {
                let id = f.deletingPathExtension().lastPathComponent
                guard !excluding.contains(id),
                      let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      m > cutoff else { continue }
                found.append((f, m))
            }
        }
        return found.sorted { $0.1 > $1.1 }.prefix(40).compactMap { url, mtime in
            let id = url.deletingPathExtension().lastPathComponent
            let ours = deckRuns.contains(id)
            // Script/SDK runs (`claude -p`) aren't sessions you'd reopen.
            guard ours || !isNonInteractive(url) else { return nil }
            let (title, _) = title(for: url, cache: cache)
            guard let cwd = cwd(of: url) else { return nil }
            var s = Session(sessionId: id, pid: nil, cwd: cwd,
                            name: nil, title: title, status: .ended, waitingFor: nil, updatedAt: mtime, transcriptURL: url)
            s.isDeckRun = ours
            return s
        }
    }

    static func title(for url: URL?, cache: [String: TitleInfo]) -> (String?, TitleInfo?) {
        let (title, info, _) = details(for: url, cache: cache)
        return (title, info)
    }

    /// The session's title, Claude's replies since your last message and their text, from
    /// the transcript's tail (re-read only when the file changed; the info is nil when the cache was used).
    typealias Replies = (replies: [Date], replyTexts: [String], handoffs: [Handoff], tasks: TaskBoard?, peers: [PeerMessage])

    static func details(for url: URL?, cache: [String: TitleInfo]) -> (String?, TitleInfo?, Replies) {
        guard let url,
              let mtime = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return (nil, nil, ([], [], [], nil, [])) }
        if let hit = cache[url.path], hit.mtime == mtime { return (hit.title, nil, (hit.replies, hit.replyTexts, hit.handoffs, hit.tasks, hit.peers)) }
        let (lines, _) = TailReader.read(url, from: nil, maxBytes: 256_000)
        let replies = Self.replies(in: lines)
        let replyTexts = Self.replyTexts(in: lines)
        let handoffs = Self.handoffs(in: lines)
        // An older board can scroll out of what's read: keep the one already found.
        let tasks = TaskBoard.latest(in: lines) ?? cache[url.path]?.tasks
        // Likewise messages from other sessions: newest per sender, older ones kept from before.
        let peers = PeerMessage.merge(PeerMessage.all(in: lines), cache[url.path]?.peers ?? [])
        var custom: String?
        var auto: String?
        for line in lines.reversed() {
            // Cheap pre-filter: only parse the title records.
            guard line.range(of: Data("-title\"".utf8)) != nil,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if obj["type"] as? String == "custom-title", let t = obj["customTitle"] as? String { custom = t; break }
            if auto == nil, obj["type"] as? String == "ai-title", let t = obj["aiTitle"] as? String { auto = t }
        }
        // A custom name (/rename) wins over the auto title, which Claude keeps re-writing.
        var title = custom ?? auto
        if custom == nil, let cached = cache[url.path]?.title, cache[url.path]?.isCustom == true { title = cached }
        if title == nil { title = cache[url.path]?.title }
        return (title, TitleInfo(mtime: mtime, title: title, isCustom: custom != nil || cache[url.path]?.isCustom == true,
                                 replies: replies, replyTexts: replyTexts, handoffs: handoffs, tasks: tasks, peers: peers),
                (replies, replyTexts, handoffs, tasks, peers))
    }

    /// When Claude wrote each reply (a message with text, not just tool calls) after the last thing
    /// you typed, oldest first. Notices Claude Code adds (background task results, command output)
    /// aren't you, and subagents' messages aren't replies to you.
    static func replies(in lines: [Data]) -> [Date] { scanReplies(lines).map(\.at) }

    /// The text of each of those replies, as plain text (no markdown marks), oldest first.
    static func replyTexts(in lines: [Data]) -> [String] {
        scanReplies(lines).map { reply in
            reply.text
                .replacingOccurrences(of: #"(?m)^\s*(?:#{1,6}\s+|>\s?|[-*+]\s+(?:\[[ xX]\]\s+)?)"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\*\*|__|`|~~"#, with: "", options: .regularExpression)
        }
    }

    /// Messages Claude's replies since your last message drafted for other sessions.
    static func handoffs(in lines: [Data]) -> [Handoff] { scanReplies(lines).flatMap { Handoff.all(in: $0.text) } }

    /// The newest reply on one line (for a preview), or nil when there are none.
    static func lastReply(in lines: [Data]) -> String? { replyTexts(in: lines).last.map(oneLine) }

    static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private static func scanReplies(_ lines: [Data]) -> [(at: Date, text: String)] {
        var out: [(at: Date, text: String)] = []
        for line in lines.reversed() {
            let isUser = line.range(of: Data(#""type":"user""#.utf8)) != nil
            guard isUser || line.range(of: Data(#""type":"text""#.utf8)) != nil,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["isSidechain"] as? Bool != true, obj["isMeta"] as? Bool != true else { continue }
            let content = (obj["message"] as? [String: Any])?["content"]
            let texts: [String] = (content as? String).map { [$0] }
                ?? (content as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
            switch obj["type"] as? String {
            case "user":
                let typed = texts.contains { !$0.hasPrefix("<task-notification>") && !$0.hasPrefix("<local-command-stdout>") }
                if typed { return out.reversed() }
            case "assistant":
                let said = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !said.isEmpty, let at = (obj["timestamp"] as? String).flatMap(ISO8601DateFormatter.withFractions.date(from:)) {
                    out.append((at, said.joined(separator: "\n\n")))
                }
            default: break
            }
        }
        return out.reversed()
    }

    /// Whether a transcript came from `claude -p` or the SDK (entrypoint "sdk-…") rather than you.
    static func isNonInteractive(_ url: URL) -> Bool {
        let (lines, _) = TailReader.read(url, from: nil, maxBytes: 64_000)
        for line in lines {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let entry = obj["entrypoint"] as? String {
                return entry.hasPrefix("sdk")
            }
        }
        return false
    }

    static func cwd(of url: URL) -> String? {
        let (lines, _) = TailReader.read(url, from: nil, maxBytes: 64_000)
        for line in lines.reversed() {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let c = obj["cwd"] as? String { return c }
        }
        return nil
    }

    static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
