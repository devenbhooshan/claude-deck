import Foundation

/// Something one session asks you to do for it in another, as a code block Deck shows as a card
/// you act on with one click; your click is what makes it yours, since a session rightly ignores
/// approvals passed on by another one.
///
/// - ```` ```send-to supergrow ```` : a message to type into a running session.
/// - ```` ```new-session taxes ~/work ```` : a session to start (in that folder, or the drafting
///   session's), with the block's text as your first message.
/// - ```` ```close-session review-747 review-544 ```` : running sessions to end, each by its exact
///   name, with an optional one-line reason as the block's text.
struct Handoff: Equatable, Hashable {
    /// The session's name as written.
    let target: String
    let text: String
    /// Start `target` as a new session instead of messaging a running one.
    var newSession = false
    /// For a new session, the folder to start it in, as written (`~` allowed).
    var folder: String? = nil
    /// End the running sessions named in `target` (space-separated) instead.
    var closeSession = false

    static let marker = "send-to"
    static let newMarker = "new-session"
    static let closeMarker = "close-session"

    /// The sessions a close-session card names, each once, in order.
    var closeTargets: [String] {
        guard closeSession else { return [] }
        var seen = Set<String>()
        return target.split(separator: " ").map(String.init).filter { seen.insert(SessionAddress.token($0)).inserted }
    }

    /// The session a code block's info string (```send-to supergrow) addresses, if it's a send-to.
    static func target(info: String?) -> String? {
        guard let info else { return nil }
        let parts = info.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == marker else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    /// The handoff a code block makes, from its info string and text, if it's one.
    static func from(info: String?, code: String) -> Handoff? {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let info else { return nil }
        var words = info.split(separator: " ").map(String.init)
        // Exact names only: the reason is optional, since closing needs no text to send.
        if words.count >= 2, words[0].lowercased() == closeMarker {
            return Handoff(target: words.dropFirst().joined(separator: " "), text: text, closeSession: true)
        }
        guard !text.isEmpty else { return nil }
        if let target = target(info: info) { return Handoff(target: target, text: text) }
        guard words.count >= 2, words.removeFirst().lowercased() == newMarker else { return nil }
        // A last word that's a path is the folder; the rest is the name.
        var folder: String?
        if words.count > 1, let last = words.last, last.hasPrefix("/") || last.hasPrefix("~") { folder = words.removeLast() }
        return Handoff(target: words.joined(separator: " "), text: text, newSession: true, folder: folder)
    }

    /// Whether a code block's info string makes it a handoff card.
    static func isCard(info: String?) -> Bool { from(info: info, code: "x") != nil }

    /// Every handoff in a reply, in order (not ones quoted inside a quote).
    static func all(in markdown: String) -> [Handoff] {
        Markdown.parse(markdown).compactMap { block in
            guard block.quoteDepth == 0, case .code(let code) = block.kind else { return nil }
            return from(info: block.info, code: code)
        }
    }

    /// Typed at Claude's prompt, `/` runs a command and `!` a shell command. Text another
    /// session wrote must never do either, so Deck only offers to copy it. A new session's first
    /// message goes on its command line, where a leading `-` would be read as an option.
    /// A close-session card types nothing, so its reason can say anything.
    var isTypeable: Bool {
        closeSession || !(text.hasPrefix("/") || text.hasPrefix("!") || (newSession && text.hasPrefix("-")))
    }

    /// Identifies it for "sent" and "dismissed".
    var key: String {
        (newSession ? "new\u{1}" : closeSession ? "close\u{1}" : "") + target.lowercased() + "\u{1}" + text
    }

    /// What a close-session card shows. Its key is only its text, and a later card can say
    /// exactly the same thing about a new session with the same name, so it's never "closed"
    /// while a running session has one of its names: each name is recorded once that card's
    /// Close has ended the session that had it (`closedRecord`).
    enum CloseState: Equatable {
        /// A running session has one of its names: Close ends it (these names).
        case open([String])
        /// Its Close ended these, and nothing running has its names now.
        case closed([String])
        /// No running session has any of its names, and this card closed none of them.
        case missing
    }

    /// Recorded in "sent" once a close-session card's Close ended the session called `name`.
    func closedRecord(_ name: String) -> String { "closed\u{2}" + key + "\u{2}" + SessionAddress.token(name) }

    /// The names this card's Close ended. An entry saved before names were recorded (the bare key)
    /// counts for all of them.
    func closedNames(sent: Set<String>) -> [String] {
        sent.contains(key) ? closeTargets : closeTargets.filter { sent.contains(closedRecord($0)) }
    }

    /// The @tokens of the running sessions, for `closeState`.
    static func running(_ live: [Session]) -> Set<String> {
        Set(live.filter(\.isLive).map { SessionAddress.token($0.displayTitle) })
    }

    /// `running`: the @tokens of running sessions, or nil when unknown (then only what's recorded counts).
    func closeState(running: Set<String>?, sent: Set<String>) -> CloseState {
        let closed = closedNames(sent: sent)
        let open = closeTargets.filter { name in
            running.map { $0.contains(SessionAddress.token(name)) } ?? !closed.contains(name)
        }
        if !open.isEmpty { return .open(open) }
        return closed.isEmpty ? .missing : .closed(closed)
    }

    /// The folder to start a new session in: its own (with `~` expanded), else `fallback`.
    func startFolder(home: String = NSHomeDirectory(), fallback: String) -> String {
        guard let folder else { return fallback }
        return folder == "~" ? home : folder.hasPrefix("~/") ? home + folder.dropFirst() : folder
    }

    /// What Deck types into the session that drafted handoffs once you've acted on them, so it
    /// knows (it can't see the other session). One line, however many there were. `text` is what
    /// was actually sent, which you may have edited.
    static func receipt(for done: [Handoff]) -> String {
        let parts = done.map { h in
            let quote = Receipt.quote(h.text)
            if h.closeSession { return "closed " + h.closeTargets.joined(separator: ", ") }
            return h.newSession ? "started the session \(h.target) with your first message \(quote)"
                                : "sent your message to \(h.target): \(quote)"
        }
        return "[Claude Deck] I " + parts.joined(separator: "; ") + ". No need to reply."
    }
}

/// What a close-session card would do right now: which sessions it can end, which are in the
/// middle of something (ended only if you say so), and which names it can't act on.
struct ClosePlan: Equatable {
    var ready: [Session] = []
    /// Working, waiting on you, or running a background task: ending cuts that short.
    var busy: [Session] = []
    /// Why a name can't be closed, one line each.
    var problems: [String] = []

    /// Nothing is closed while any name is wrong, so a typo can't end the wrong set.
    var canClose: Bool { problems.isEmpty && !(ready.isEmpty && busy.isEmpty) }

    /// `closed`: names this card already ended (`Handoff.closedNames`). One that nothing running
    /// has now is done, not wrong, so the rest of the card can still be closed.
    init(_ h: Handoff, live: [Session], source: Session?, closed: [String] = []) {
        for name in h.closeTargets {
            let wanted = SessionAddress.token(name)
            let matches = live.filter { $0.isLive && SessionAddress.token($0.displayTitle) == wanted }
            guard let s = matches.first else {
                if closed.contains(name) { continue }
                problems.append("There's no running session called \u{201C}\(name)\u{201D}.")
                continue
            }
            if matches.count > 1 {
                problems.append("\(matches.count) running sessions are called \u{201C}\(name)\u{201D}. Rename one so the name is exact.")
            } else if s.sessionId == source?.sessionId {
                problems.append("\u{201C}\(name)\u{201D} is the session asking. It can't close itself from a card.")
            } else if s.isBackground {
                problems.append("\u{201C}\(name)\u{201D} is a background session (claude --bg). Stop it from its row instead.")
            } else if [.busy, .waiting, .background].contains(s.status) {
                busy.append(s)
            } else {
                ready.append(s)
            }
        }
    }

    /// A busy session's state, as the card shows it.
    static func doing(_ s: Session) -> String {
        switch s.status {
        case .waiting: "waiting on you"
        case .background: "running a background task"
        default: "working"
        }
    }
}

/// Addressing a session by name: `@supergrow merge it` in any message box goes to supergrow.
enum SessionAddress {
    /// How a session is written after `@`: its name in lower case, spaces as hyphens.
    static func token(_ name: String) -> String {
        name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: "-")
    }

    /// `@name rest`: the name and the message, or nil if the draft isn't addressed.
    static func split(_ draft: String) -> (name: String, message: String)? {
        guard draft.hasPrefix("@"), let space = draft.firstIndex(where: \.isWhitespace) else { return nil }
        let name = String(draft[draft.index(after: draft.startIndex)..<space])
        let message = draft[space...].trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || message.isEmpty ? nil : (name, message)
    }

    /// The running session with that name (as `@token` or as written), only if exactly one has it.
    static func resolve(_ name: String, in sessions: [Session]) -> Session? {
        let wanted = token(name)
        let matches = sessions.filter { $0.isLive && token($0.displayTitle) == wanted }
        return matches.count == 1 ? matches[0] : nil
    }

    /// What's typed after a leading `@` while the name is still being typed, for the menu.
    static func query(in draft: String) -> String? {
        guard draft.hasPrefix("@"), !draft.contains(where: \.isWhitespace) else { return nil }
        return String(draft.dropFirst())
    }
}

/// What's waiting on you across every session, in one list.
enum Inbox {
    enum Item: Equatable, Identifiable {
        /// A permission prompt or dialog.
        case prompt(Session)
        /// Claude finished its turn on a question.
        case question(Session, String)
        /// A message a session drafted for you to send to another.
        case handoff(from: Session, Handoff)
        /// Claude finished its turn with a reply you haven't read (its last paragraph).
        case completed(Session, String)
        /// The session's last turn ended on an API error, or it ended while working or at a prompt.
        case error(Session, String, key: String)
        /// A PR's checks went green or red (or its deploy landed or broke).
        case ci(Session, CIAlert)

        var id: String {
            switch self {
            case .prompt(let s): "prompt:" + s.sessionId
            case .question(let s, _): "question:" + s.sessionId
            case let .handoff(s, h): "handoff:" + s.sessionId + ":" + h.key
            case .completed(let s, _): "completed:" + s.sessionId
            case .error(_, _, let key): key
            case let .ci(s, a): a.key + ":" + s.sessionId
            }
        }

        var session: Session {
            switch self {
            case .prompt(let s), .question(let s, _), .handoff(let s, _), .completed(let s, _), .error(let s, _, _), .ci(let s, _): s
            }
        }

        /// What dismissing it remembers (a prompt can't be dismissed: it holds the session up).
        var dismissKey: String? {
            switch self {
            case .prompt: nil
            case .question(let s, _): Inbox.questionKey(s)
            case .handoff(_, let h): h.key
            case .completed(let s, _): Inbox.completedKey(s)
            case .error(_, _, let key): key
            case .ci(_, let a): a.key
            }
        }

        /// A turn that errored, a session that died mid-work, or checks or a deploy that went red.
        var isError: Bool {
            switch self {
            case .error: true
            case .ci(_, let a): a.flip == .wentRed || a.flip == .deployFailed
            default: false
            }
        }

        /// Everything but a finished reply asks something of you; that one is just news.
        var needsAction: Bool { if case .completed = self { false } else { true } }
    }

    /// A session that ended while working or at a prompt, without you ending it from Deck.
    struct Failure: Equatable {
        let session: Session
        let at: Date
        var text: String { session.status == .waiting ? "Ended while waiting on you" : "Ended while working" }
        var key: String { "error:\(session.sessionId):\(at.timeIntervalSince1970)" }
    }

    /// Prompts first (they hold a session up), then errors, handoffs, CI changes, questions, and
    /// finished replies you haven't read. The coordinator's handoffs come before other sessions'.
    /// A CI alert shows on the first running session in its folder.
    static func items(live: [Session], sent: Set<String>, dismissed: Set<String>, coordinator: String? = nil,
                      ci: [CIAlert] = [], isAnswered: (Session) -> Bool = { _ in false }, failures: [Failure] = [],
                      isUnread: (Session) -> Bool = { _ in false }) -> [Item] {
        let prompts = live.filter { $0.status == .waiting && !isAnswered($0) }.map(Item.prompt)
        let liveIds = Set(live.map(\.sessionId))
        let turnErrors = live.compactMap { s -> Item? in
            guard s.status != .busy, s.status != .waiting, let e = turnError(in: s), !dismissed.contains(errorKey(s)) else { return nil }
            return .error(s, e, key: errorKey(s))
        }
        // An ended session that's running again (resumed) is no longer an error.
        let ended = failures.filter { !liveIds.contains($0.session.sessionId) && !dismissed.contains($0.key) }
            .map { Item.error($0.session, $0.text, key: $0.key) }
        let running = Handoff.running(live)
        let byCoordinator = live.filter { $0.sessionId == coordinator } + live.filter { $0.sessionId != coordinator }
        let handoffs = byCoordinator.flatMap { s in
            s.handoffs.filter { h in
                guard !dismissed.contains(h.key) else { return false }
                // A close card waits while a running session has one of its names, and only then.
                guard h.closeSession else { return !sent.contains(h.key) }
                if case .open = h.closeState(running: running, sent: sent) { return true }
                return false
            }.map { Item.handoff(from: s, $0) }
        }
        let questions = live.compactMap { s -> Item? in
            guard s.status == .idle, let q = question(in: s), !dismissed.contains(questionKey(s)) else { return nil }
            return .question(s, q)
        }
        let changes = ci.filter { !dismissed.contains($0.key) }.compactMap { a in
            live.first { $0.cwd == a.folder }.map { Item.ci($0, a) }
        }
        let completed = live.compactMap { s -> Item? in
            guard s.status == .idle, isUnread(s), let reply = s.replyTexts.last, question(in: s) == nil, turnError(in: s) == nil,
                  s.handoffs.isEmpty, !dismissed.contains(completedKey(s)) else { return nil }
            return .completed(s, lastParagraph(reply))
        }
        return prompts + turnErrors + ended + handoffs + changes + questions + completed
    }

    /// The question a session's last reply ends on: its last paragraph, if that asks something.
    static func question(in s: Session) -> String? {
        guard let reply = s.replyTexts.last else { return nil }
        let q = lastParagraph(reply)
        return q.hasSuffix("?") ? q : nil
    }

    /// A reply's last paragraph, at most 400 characters.
    static func lastParagraph(_ reply: String) -> String {
        let last = reply.components(separatedBy: "\n\n").last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let p = (last ?? reply).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.count > 400 ? "…" + p.suffix(399) : p
    }

    /// The error Claude Code wrote in place of a reply when the turn failed ("API Error: 529 …").
    static func turnError(in s: Session) -> String? {
        guard let reply = s.replyTexts.last?.trimmingCharacters(in: .whitespacesAndNewlines), reply.hasPrefix("API Error") else { return nil }
        let one = SessionLoader.oneLine(reply)
        return one.count > 300 ? one.prefix(299) + "…" : one
    }

    /// A question stays dismissed until Claude writes again.
    static func questionKey(_ s: Session) -> String {
        "question:\(s.sessionId):\(s.replies.last?.timeIntervalSince1970 ?? 0)"
    }

    static func completedKey(_ s: Session) -> String {
        "completed:\(s.sessionId):\(s.replies.last?.timeIntervalSince1970 ?? 0)"
    }

    static func errorKey(_ s: Session) -> String {
        "error:\(s.sessionId):\(s.replies.last?.timeIntervalSince1970 ?? 0)"
    }

    /// The inbox's filters.
    enum Filter: String, CaseIterable, Identifiable {
        case all, unread, errors
        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: "All"
            case .unread: "Unread"
            case .errors: "Errors"
            }
        }

        /// Unread: prompts, errors and CI changes (new until handled or dismissed), and anything
        /// from a session with replies you haven't read.
        func matches(_ item: Item, isUnread: (Session) -> Bool) -> Bool {
            switch self {
            case .all: true
            case .errors: item.isError
            case .unread:
                switch item {
                case .prompt, .error, .ci: true
                default: isUnread(item.session)
                }
            }
        }
    }

    /// The item after (or before, for a negative step) the highlighted one, staying in the list;
    /// with none highlighted, the first.
    static func step(_ items: [Item], from id: String?, by offset: Int) -> String? {
        guard !items.isEmpty else { return nil }
        guard let id, let i = items.firstIndex(where: { $0.id == id }) else { return items[0].id }
        return items[min(max(i + offset, 0), items.count - 1)].id
    }
}

/// A message one session sent another (Claude Code's SendMessage), or you sent from Deck.
struct CommsMessage: Equatable, Identifiable {
    let from: String
    let to: String
    let summary: String?
    let text: String
    let at: Date
    var id: String { "\(at.timeIntervalSince1970)|\(from)|\(to)|\(text.prefix(40))" }

    /// The messages a session sent, from lines of its transcript.
    static func sent(in lines: [Data], by sender: String) -> [CommsMessage] {
        var out: [CommsMessage] = []
        for line in lines where line.range(of: Data(#""name":"SendMessage""#.utf8)) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
                  let at = (obj["timestamp"] as? String).flatMap(ISO8601DateFormatter.withFractions.date(from:)),
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in content where block["name"] as? String == "SendMessage" {
                guard let input = block["input"] as? [String: Any], let to = input["to"] as? String,
                      let text = input["message"] as? String, !text.isEmpty else { continue }
                out.append(CommsMessage(from: sender, to: to, summary: input["summary"] as? String, text: text, at: at))
            }
        }
        return out
    }

    /// Everyone's messages, newest first, without repeats, keeping the newest `limit`.
    static func merge(_ lists: [[CommsMessage]], limit: Int = 500) -> [CommsMessage] {
        var seen = Set<String>()
        return lists.flatMap { $0 }.sorted { $0.at > $1.at }.filter { seen.insert($0.id).inserted }.prefix(limit).map { $0 }
    }

    /// The newest message from each sender, newest first.
    static func latestBySender(_ messages: [CommsMessage]) -> [CommsMessage] {
        var seen = Set<String>()
        return messages.sorted { $0.at > $1.at }.filter { seen.insert($0.from).inserted }
    }
}

/// One line of the coordinator's task board: `- [doing] Rotate keys @supergrow — testing the rake task`.
/// A session can carry several tasks, so each task names the session doing it, if any.
struct TaskItem: Equatable, Identifiable {
    enum State: String, CaseIterable {
        case you, blocked, doing, todo, done

        /// The words a coordinator might write between the brackets.
        static func parse(_ word: String) -> State {
            switch word.lowercased().trimmingCharacters(in: .whitespaces) {
            case "you", "needs you", "waiting", "ask": .you
            case "blocked", "stuck": .blocked
            case "doing", "working", "in progress", "wip", "~": .doing
            case "done", "x", "shipped": .done
            default: .todo
            }
        }

        var label: String {
            switch self {
            case .you: "Needs you"
            case .blocked: "Blocked"
            case .doing: "In progress"
            case .todo: "To do"
            case .done: "Done"
            }
        }
    }

    let state: State
    let title: String
    /// The session working on it, as written after `@`.
    let session: String?
    let note: String?
    var id: String { title + "\u{1}" + (session ?? "") }

    /// A board line, or nil if it isn't one.
    static func parse(line: String) -> TaskItem? {
        let pattern = #"^\s*[-*+]\s*\[([^\]]*)\]\s*(.+)$"#
        guard let m = line.range(of: pattern, options: .regularExpression) else { return nil }
        let body = String(line[m])
        guard let open = body.firstIndex(of: "["), let close = body.firstIndex(of: "]") else { return nil }
        let state = State.parse(String(body[body.index(after: open)..<close]))
        var rest = body[body.index(after: close)...].trimmingCharacters(in: .whitespaces)
        var note: String?
        if let dash = rest.range(of: " — ") ?? rest.range(of: " -- ") {
            note = rest[dash.upperBound...].trimmingCharacters(in: .whitespaces)
            rest = String(rest[..<dash.lowerBound])
        }
        var words = rest.split(separator: " ").map(String.init)
        var session: String?
        if let i = words.lastIndex(where: { $0.hasPrefix("@") && $0.count > 1 }) {
            session = String(words.remove(at: i).dropFirst())
        }
        let title = words.joined(separator: " ")
        guard !title.isEmpty else { return nil }
        return TaskItem(state: state, title: title, session: session, note: note?.isEmpty == true ? nil : note)
    }
}

/// The coordinator's task board: a code block marked `tasks` in a reply, the newest one winning.
struct TaskBoard: Equatable {
    let items: [TaskItem]
    let at: Date

    static let marker = "tasks"

    /// The board in a reply, if it has one (the last, if it has several).
    static func items(in markdown: String) -> [TaskItem]? {
        let blocks = Markdown.parse(markdown).filter { block in
            guard block.quoteDepth == 0, case .code = block.kind else { return false }
            return block.info?.trimmingCharacters(in: .whitespaces).lowercased() == marker
        }
        guard let last = blocks.last, case .code(let code) = last.kind else { return nil }
        return code.components(separatedBy: .newlines).compactMap(TaskItem.parse(line:))
    }

    /// The newest board in lines of a transcript, written by the main conversation.
    static func latest(in lines: [Data]) -> TaskBoard? {
        for line in lines.reversed() where line.range(of: Data("```tasks".utf8)) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
                  let at = (obj["timestamp"] as? String).flatMap(ISO8601DateFormatter.withFractions.date(from:)),
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
            if let items = items(in: text) { return TaskBoard(items: items, at: at) }
        }
        return nil
    }

    /// How many tasks are in each state, in board order, leaving out empty ones.
    var counts: [(TaskItem.State, Int)] {
        TaskItem.State.allCases.compactMap { s in
            let n = items.filter { $0.state == s }.count
            return n > 0 ? (s, n) : nil
        }
    }

    /// What to type into the coordinator when a task's next step isn't clear.
    static func ask(about task: TaskItem) -> String {
        "On the task “\(task.title)”: what exactly do you need from me? Give me the decision or action, the options if there are any, and your recommendation."
    }

    /// What to type into the coordinator to have it keep a board.
    static let request = """
    Please keep a task board for me in your replies. Whenever the work changes, end your reply with a code block whose info string is `tasks`, one task per line: `- [state] Task @session — short note`. State is one of you, blocked, doing, todo or done. Use you whenever the next step or a blocker is on me. For a you task the note is the exact action, starting with a verb, saying where I do it and what you need back, for example `Approve or reject posting the trace write-up on SUP-532 (reply here)`, never a status like `trace done`. Blocked is only for waiting on someone or something else; @session is the session working on it (leave it out if none); the note is optional. One session can have several tasks. Repost the whole board at the end of every sweep and whenever a task changes state, since Claude Deck shows only the latest one. Save this to memory so you keep doing it.
    """
}
