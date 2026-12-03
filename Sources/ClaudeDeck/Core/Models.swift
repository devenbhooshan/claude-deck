import AppKit
import Foundation

/// A record from ~/.claude/sessions/<pid>.json, written by every running Claude Code process.
struct SessionRecord: Decodable {
    let pid: Int32
    let sessionId: String
    let cwd: String
    let startedAt: Double?
    let kind: String?
    /// "cli" for a terminal session; "sdk-cli" for headless runs (`claude -p`, the Agent SDK).
    var entrypoint: String? = nil
    let name: String?
    let status: String?
    let waitingFor: String?
    let updatedAt: Double?
    let statusUpdatedAt: Double?
    let detail: String?
    /// Set while the session is connected with Remote Control.
    var bridgeSessionId: String? = nil
    /// A background session's (`claude --bg`) short job id, for `claude attach / stop / rm`.
    var jobId: String? = nil
}

extension SessionRecord {
    /// A background session (`claude --bg`, kind "bg"): it has no terminal of its own.
    var isBackground: Bool { kind == "bg" || jobId != nil }

    /// Headless runs (Deck's own `claude -p /usage` checks, scripts, the Agent SDK) have no
    /// terminal to type into, so they aren't shown as sessions.
    var isHeadless: Bool { entrypoint == "sdk-cli" }
}

enum SessionStatus: String {
    /// `background`: Claude is at its prompt but a background task it started is still running
    /// (one that isn't a server; a session running only servers counts as idle).
    case waiting, busy, background, idle, ended

    var label: String {
        switch self {
        case .waiting: "Needs you"
        case .busy: "Working"
        case .background: "Background task"
        case .idle: "Idle"
        case .ended: "Ended"
        }
    }

    var sortRank: Int {
        switch self {
        case .waiting: 0
        case .busy: 1
        case .background: 2
        case .idle: 3
        case .ended: 4
        }
    }
}

struct Session: Identifiable, Equatable {
    var id: String { sessionId }
    let sessionId: String
    var pid: Int32?
    var cwd: String
    var name: String?
    var title: String?
    var status: SessionStatus
    var waitingFor: String?
    var updatedAt: Date
    var transcriptURL: URL?
    /// When the current status began (e.g. when Claude started working).
    var statusSince: Date? = nil
    /// What a permission prompt is asking about, when known.
    var pendingTool: ToolCall? = nil
    /// When the session started; running sessions keep this order so they never jump around.
    var startedAt: Date? = nil
    /// Commands Claude started in the background that are still running.
    var background: [BackgroundTask] = []
    /// When Claude wrote each reply since your last message, oldest first.
    var replies: [Date] = []
    /// Those replies' text (plain, without markdown marks), oldest first.
    var replyTexts: [String] = []
    /// The newest reply, on one line.
    var lastReply: String? { replyTexts.last.map(SessionLoader.oneLine) }
    /// Messages those replies drafted for you to send to other sessions.
    var handoffs: [Handoff] = []
    /// Its newest task board (a coordinator's `tasks` block), if it has posted one.
    var tasks: TaskBoard? = nil
    /// The newest message each other session sent it (see `PeerMessage`).
    var peers: [PeerMessage] = []
    /// The claude.ai session it's connected to with Remote Control, if it is.
    var remoteId: String? = nil
    /// When its transcript last changed: the last time Claude (or you) wrote anything.
    var activeAt: Date? = nil
    /// A background session (`claude --bg`): it runs without a terminal, so Deck never looks for
    /// one to type into or answer in.
    var isBackground = false
    /// Its short job id (`claude attach / stop / rm <id>`), for a background session.
    var jobId: String? = nil
    /// Where its job stands (done, failed…), from `claude agents`, for a background session.
    var agentState: AgentState? = nil
    /// A background session Deck opened a window for (`claude attach`): driven through that window only.
    var attached = false
    /// Deck runs it itself (`claude -p` with stream-json): no terminal; messages, prompts and
    /// interrupts go through Deck's own connection to it.
    var isDeckRun = false
    /// For a session Deck runs: the rules Always Allow would add for the open prompt. Empty: Claude
    /// Code offered none, so there's no Always Allow.
    var pendingRules: [String] = []
    /// For a session Deck runs: its permission mode ("auto", "default"…), as Claude Code reports it.
    var permissionMode: String? = nil
    /// For a session Deck runs: Claude's commands and agents that are running, or ran in the
    /// background, from Claude Code's task events.
    var deckTasks: [DeckTask] = []
    /// Those still running in the background.
    var inBackground: [DeckTask] { deckTasks.filter(\.inBackground) }

    var isLive: Bool { pid != nil }
    /// Whether Deck may drive it through a terminal (answer prompts, type, restart, end).
    var canDrive: Bool { !isBackground || attached }
    /// Where to open it on claude.ai or the Claude app; only a well-formed id becomes a link.
    var remoteURL: URL? {
        guard let remoteId, remoteId.range(of: #"^session_[A-Za-z0-9]+$"#, options: .regularExpression) != nil
        else { return nil }
        return URL(string: "https://claude.ai/code/\(remoteId)")
    }
    /// Only servers and watchers run in the background: shown as idle, with the server noted.
    var onlyServers: Bool { !background.isEmpty && background.allSatisfy(\.isServer) }

    /// `statusSince` as Claude Code writes it (milliseconds), to identify the prompt being answered.
    var statusStamp: Double? { statusSince.map { $0.timeIntervalSince1970 * 1000 } }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let name, !name.isEmpty { return name }
        return projectName
    }

    var projectName: String { (cwd as NSString).lastPathComponent }
}

/// One rendered row of a transcript.
struct TranscriptItem: Identifiable {
    enum Kind {
        /// Images are pre-decoded thumbnails, so views never decode on the main thread.
        case user(String, images: [NSImage])
        case command(String)
        case assistant(String)
        case tool(ToolCall)
        case notice(String)
        /// Output of a slash command that ran in the terminal (e.g. /cost, /context).
        case commandOutput(String)
        /// Claude Code's "※ recap" of where a session stands, shown when you come back to it.
        case recap(String)
        /// A message from another Claude session, e.g. a handover.
        case peer(from: String, text: String)
        /// A background task finished (from a <task-notification>).
        case taskEvent(String, ok: Bool)
    }

    let id: String
    let kind: Kind
    let timestamp: Date?
}

struct ToolCall: Identifiable, Equatable {
    let id: String
    let name: String
    let summary: String
    /// For file edits: the change, as a compact line diff.
    var diff: [DiffLine]? = nil
    /// What the call is for, in words, when Claude gave one (a Bash command's description).
    var purpose: String? = nil
}

struct ToolResult {
    let text: String
    let isError: Bool
}

/// Consecutive tool calls are grouped into one card in the UI.
enum TranscriptBlock: Identifiable {
    case item(TranscriptItem)
    case tools([ToolCall])

    var id: String {
        switch self {
        case .item(let i): i.id
        case .tools(let calls): "tools-" + (calls.first?.id ?? "")
        }
    }

    static func group(_ items: [TranscriptItem]) -> [TranscriptBlock] {
        var blocks: [TranscriptBlock] = []
        var run: [ToolCall] = []
        for item in items {
            if case .tool(let call) = item.kind {
                run.append(call)
                continue
            }
            if !run.isEmpty { blocks.append(.tools(run)); run = [] }
            blocks.append(.item(item))
        }
        if !run.isEmpty { blocks.append(.tools(run)) }
        return blocks
    }
}

/// Cached transcript title, keyed by transcript path.
struct TitleInfo: Equatable {
    let mtime: Date
    let title: String?
    let isCustom: Bool
    /// When Claude wrote each reply since your last message (for unread counts).
    var replies: [Date] = []
    var replyTexts: [String] = []
    var handoffs: [Handoff] = []
    var tasks: TaskBoard? = nil
    /// The newest message from each session that messaged this one (Claude Code's cross-session messages).
    var peers: [PeerMessage] = []
}

/// The newest cross-session message one session got from another: who sent it (the sender's name,
/// and its process when Claude Code verified it) and when.
struct PeerMessage: Equatable {
    let name: String
    let pid: Int32?
    let at: Date
    /// Its first line.
    let text: String
}

/// A message just sent from Deck, shown until the transcript catches up.
struct OutgoingMessage: Identifiable {
    let id: UUID
    let text: String
    let images: [NSImage]
    var sentAt: Date
    var delivered = false
    /// How long to show it if it never reaches the transcript. A routine run's reply only lands
    /// once Claude starts, after the run has checked its connectors.
    var timeout: TimeInterval

    init(text: String, images: [NSImage], sentAt: Date = Date(), timeout: TimeInterval = 20) {
        self.id = UUID()
        self.text = text
        self.images = images
        self.sentAt = sentAt
        self.timeout = timeout
    }
}
