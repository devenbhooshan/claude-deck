import Foundation

/// What a built-in command does in a session Deck runs. Claude Code answers its menu commands there
/// with "isn't available in this environment", so Deck does those itself: in a panel of its own,
/// over its connection to the session, or in the terminal under the session.
enum DeckCommand: Equatable {
    /// Claude Code runs it: sent as typed.
    case send
    /// `/exit`, `/quit`: End Session.
    case end
    /// `/resume`: Deck's own list of past sessions.
    case history
    /// `/usage`: Deck's plan usage.
    case usage
    case panel(CommandPanel)
    /// `/btw question`: answered in a panel, without adding to the conversation.
    case ask(String)
    /// `/mcp reconnect|enable|disable server`; nil is every server.
    case mcp(MCPAction, server: String?)
    /// `/plan`, with what to plan.
    case plan(String?)
    case addDir(String)
    case changeDir(String)
    /// `/branch`: a copy of the conversation, which you switch to.
    case branch(name: String?)
    /// `/fork`: a copy that works on its own while you stay here.
    case fork(prompt: String?)
    case restart
    case remoteControl
    /// `/copy 2`: Claude's second latest reply.
    case copy(Int)
    case export(String?)
    /// `/fast`, which Claude Code allows here once Deck opts in.
    case fast
    /// A command for the terminal under the session.
    case terminal(String)
    case open(URL)
    /// It can't work here (or was used wrongly): what to tell you.
    case refuse(String)
}

enum MCPAction: String, Equatable { case reconnect, enable, disable }

/// The commands Deck shows a panel for.
enum CommandPanel: String, Equatable, CaseIterable {
    case mcp, status, permissions, hooks, memory, skills, diff, tasks, model, rewind, help

    var title: String {
        switch self {
        case .mcp: "MCP servers"
        case .status: "Session status"
        case .permissions: "Permissions"
        case .hooks: "Hooks"
        case .memory: "Memory"
        case .skills: "Skills"
        case .diff: "Uncommitted changes"
        case .tasks: "Background work"
        case .model: "Model"
        case .rewind: "Rewind"
        case .help: "Commands"
        }
    }
}

/// Every built-in command of Claude Code, and how each works in a session Deck runs.
struct BuiltInCommand: Equatable {
    enum How: Equatable {
        /// Claude Code runs it itself.
        case works
        /// Deck does it, in its window.
        case deck
        /// Deck runs it in the terminal under the session.
        case terminal
        /// It can't work here: why.
        case no(String)
    }

    let name: String
    let aliases: [String]
    let description: String
    let how: How

    var names: [String] { [name] + aliases }
}

enum DeckCommands {
    private static func works(_ name: String, _ aliases: [String], _ d: String) -> BuiltInCommand {
        BuiltInCommand(name: name, aliases: aliases, description: d, how: .works)
    }
    private static func deck(_ name: String, _ aliases: [String], _ d: String) -> BuiltInCommand {
        BuiltInCommand(name: name, aliases: aliases, description: d, how: .deck)
    }
    private static func terminal(_ name: String, _ aliases: [String], _ d: String) -> BuiltInCommand {
        BuiltInCommand(name: name, aliases: aliases, description: d, how: .terminal)
    }
    private static func no(_ name: String, _ aliases: [String], _ d: String, _ why: String) -> BuiltInCommand {
        BuiltInCommand(name: name, aliases: aliases, description: d, how: .no(why))
    }

    static let all: [BuiltInCommand] = [
        // Deck's own way of doing it.
        deck("/mcp", "See MCP servers, reconnect, sign in, turn on or off"),
        deck("/usage", ["/stats"], "Plan usage limits"),
        deck("/model", "Switch the model"),
        deck("/permissions", ["/allowed-tools"], "See, add and remove permission rules"),
        deck("/memory", "Open Claude's memory files"),
        deck("/hooks", "See the hooks in effect"),
        deck("/status", "Version, model, account and connections"),
        deck("/skills", "See the skills Claude has here"),
        deck("/diff", "Review uncommitted changes"),
        deck("/tasks", ["/bashes", "/workflows"], "See and stop background work"),
        deck("/rewind", ["/checkpoint", "/undo"], "Go back to an earlier message: conversation, files or both"),
        deck("/btw", "Ask a side question without adding to the conversation"),
        deck("/plan", "Plan before changing anything"),
        deck("/branch", "Carry on in a copy of this conversation"),
        deck("/fork", "Start a copy of this conversation on its own task"),
        deck("/add-dir", "Give Claude access to another folder"),
        deck("/cd", "Move this session to another folder"),
        deck("/copy", "Copy Claude's latest reply (/copy 2: the one before)"),
        deck("/export", "Save the conversation as text"),
        deck("/restart", "Restart this session in place"),
        deck("/remote-control", ["/rc"], "Turn Remote Control on or off"),
        deck("/fast", "Turn fast mode on or off (uses usage credits)"),
        deck("/resume", ["/continue"], "Open a past session"),
        deck("/exit", ["/quit"], "End this session"),
        deck("/help", "Every command, and how it works here"),
        deck("/upgrade", "Open the plans page in your browser"),
        deck("/privacy-settings", "Open your privacy settings in your browser"),
        deck("/changelog", ["/release-notes"], "Open Claude Code's release notes in your browser"),
        // Claude Code runs these in any session.
        works("/clear", ["/reset", "/new"], "Start a fresh conversation"),
        works("/compact", "Summarize the conversation to free up context"),
        works("/context", "Show what's using the context window"),
        works("/cost", "Show token usage and cost for this session"),
        works("/config", ["/settings"], "Change a setting: /config key=value"),
        works("/rename", "Rename this session"),
        works("/review", "Review a pull request or your changes"),
        works("/security-review", "Check your branch for security problems"),
        works("/init", "Create a CLAUDE.md for this project"),
        works("/effort", "Set how hard the model thinks"),
        works("/autocompact", "Set how full the context gets before it's summarized"),
        works("/output-style", "Change how Claude writes"),
        works("/agents", "How to add subagents"),
        works("/list-agents", "List agents and sessions Claude can message"),
        works("/goal", "Keep working until a condition is met"),
        works("/recap", "One line on where this session stands"),
        works("/reload-skills", "Pick up new skills"),
        works("/reload-plugins", "Pick up plugin changes"),
        works("/skill-doctor", "Find unused skills that cost context"),
        works("/doctor", "Check the Claude Code installation"),
        works("/advisor", "Let Claude consult a stronger model"),
        works("/auto-mode-setup", "Teach auto mode about your environment"),
        works("/import", "Bring in config from another coding agent"),
        works("/insights", "A report on how you use Claude Code"),
        works("/team-onboarding", "A guide for teammates, from your usage"),
        works("/usage-credits", ["/extra-usage"], "Open usage credits in your browser"),
        works("/ultrareview", "A deep review in the cloud"),
        works("/big-bets", "Find the work worth the most"),
        works("/color", "Set the session's color in the terminal"),
        works("/heapdump", "Save a memory snapshot for a bug report"),
        // Settings of your account or this Mac, not of the session: Claude Code's own screen, in the
        // terminal under the session.
        terminal("/login", "Sign in to Claude"),
        terminal("/logout", "Sign out of Claude"),
        terminal("/plugin", ["/plugins", "/marketplace"], "Browse and manage plugins"),
        terminal("/sandbox", "Sandbox settings"),
        terminal("/theme", "Claude Code's colors in the terminal"),
        terminal("/chrome", "Claude in Chrome settings"),
        terminal("/keybindings", "Claude Code's keyboard shortcuts in the terminal"),
        terminal("/artifacts", "Your artifacts"),
        terminal("/install-github-app", "Set up the Claude GitHub app"),
        terminal("/install-slack-app", "Set up the Claude Slack app"),
        terminal("/web-setup", "Connect GitHub for cloud sessions"),
        terminal("/remote-env", "Default environment for cloud sessions"),
        terminal("/autofix-pr", "Have a cloud session watch this branch's PR"),
        terminal("/setup-bedrock", "Set up Amazon Bedrock"),
        terminal("/setup-vertex", "Set up Google Cloud"),
        terminal("/access", "Verification programs your account is in"),
        terminal("/mobile", ["/ios", "/android"], "QR code for the Claude app"),
        terminal("/powerup", "Short lessons on Claude Code"),
        terminal("/passes", "Share a free week"),
        terminal("/stickers", "Claude Code stickers"),
        terminal("/radio", "Claude FM"),
        // No way to do these outside Claude Code's own terminal.
        no("/background", ["/bg"], "Detach the session from its terminal",
           "The session is part of Deck and has no terminal to detach from: it already keeps working while you're elsewhere. /fork starts a copy on its own task."),
        no("/stop", "Stop a background session", "That's for sessions started with claude --bg. Use the Stop button, or /exit to end this one."),
        no("/subtask", "Run a task in a copy of this conversation",
           "Claude Code only starts these from its own terminal. Ask Claude to use a subagent, or use /fork."),
        no("/desktop", ["/app"], "Continue in the Claude desktop app", "Claude Code hands a session over only from its own terminal. Move this session to Ghostty first."),
        no("/teleport", ["/tp"], "Bring a cloud session here", "It replaces the conversation in a terminal. Run claude --teleport in Ghostty."),
        no("/bug", ["/feedback", "/share"], "Report a problem to Anthropic",
           "It sends this conversation after a consent screen that only the terminal has. Move this session to Ghostty first."),
        no("/project", "Set the claude.ai project for usage reports", "Claude Code only offers it in its own terminal. Move this session to Ghostty first."),
        no("/tags", "Tag this session's usage", "It's for Enterprise plans, and Claude Code only offers it in its own terminal."),
        no("/notifications", "List the session's notifications", "Claude Code only keeps that list in its own terminal. Servers that need sign-in are in /mcp."),
        no("/rate-limit-options", "Ways to go on at a usage limit", "It's the terminal's menu for a reached limit. /usage shows your limits and /usage-credits opens credits."),
        no("/ide", "Connect to an editor", "It links a terminal session to the editor beside it, and Claude Code only offers it there."),
        no("/statusline", "Set up the terminal's status line", "It's the line under Claude Code's own terminal; Deck doesn't show it."),
        no("/terminal-setup", "Set up ⇧↩ in your terminal", "It changes terminal apps. ⇧↩ already starts a new line in Deck."),
        no("/tui", "Switch the terminal's renderer", "It changes how Claude Code draws in a terminal; Deck draws the conversation itself."),
        no("/focus", "Show only prompts and results", "It changes how Claude Code draws in a terminal; Deck draws the conversation itself."),
        no("/scroll-speed", "Set the terminal's scroll speed", "It changes scrolling in Claude Code's terminal; Deck uses your Mac's."),
        no("/voice", "Dictate your message", "It listens through Claude Code's terminal. Use your Mac's dictation in the message box."),
        no("/buddy", "A pet beside the message box", "It lives in Claude Code's terminal."),
        no("/vim", "Vim keys", "Claude Code removed it; the terminal's editor mode is in /config."),
        no("/pr-comments", "Show a PR's comments", "Claude Code removed it. Ask Claude to read the PR's comments."),
        no("/ultraplan", "Plan in the cloud", "Claude Code removed it. Use /plan."),
    ]

    private static func deck(_ name: String, _ d: String) -> BuiltInCommand { deck(name, [], d) }
    private static func works(_ name: String, _ d: String) -> BuiltInCommand { works(name, [], d) }
    private static func terminal(_ name: String, _ d: String) -> BuiltInCommand { terminal(name, [], d) }
    private static func no(_ name: String, _ d: String, _ why: String) -> BuiltInCommand { no(name, [], d, why) }

    static func find(_ name: String) -> BuiltInCommand? { all.first { $0.names.contains(name) } }

    /// The "/" menu for a session Deck runs: your own commands and skills as they are, then every
    /// built-in, marked with how it works here. A command of yours with a built-in's name wins.
    static func menu(_ commands: [SlashCommand]) -> [SlashCommand] {
        let own = commands.filter { $0.source != CommandCatalog.builtInSource }
        let taken = Set(own.map(\.command))
        return own + all.filter { !taken.contains($0.name) }.map { c in
            let kind: SlashCommand.Kind = switch c.how {
            case .works: .send
            case .deck: .deck
            case .terminal: .terminal
            case .no: .unavailable
            }
            return SlashCommand(command: c.name, description: c.description, source: CommandCatalog.builtInSource, kind: kind)
        }
    }

    /// What to do with a message. `own`: your own commands and skills, which win over built-ins.
    static func action(of message: String, own: Set<String> = []) -> DeckCommand {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let typed = parts.first, typed.hasPrefix("/"), !own.contains(typed), let command = find(typed) else { return .send }
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        let arg = rest.isEmpty ? nil : rest
        switch command.how {
        case .works: return .send
        case .no(let why): return .refuse("\(typed) doesn't work in Deck. \(why)")
        case .terminal: return .terminal(shell(command.name, arg))
        case .deck: return deckAction(command.name, arg)
        }
    }

    private static func deckAction(_ name: String, _ arg: String?) -> DeckCommand {
        switch name {
        case "/mcp": return mcp(arg)
        case "/usage": return .usage
        // With a model named, Claude Code switches itself.
        case "/model": return arg == nil ? .panel(.model) : .send
        case "/btw": return arg.map { .ask($0) } ?? .refuse("Type your question after it: /btw what does this flag do?")
        case "/plan":
            return arg == "open" ? .refuse("Claude's plan shows in the conversation, with its buttons, when it's ready.") : .plan(arg)
        case "/branch": return .branch(name: arg)
        case "/fork": return .fork(prompt: arg)
        case "/add-dir": return arg.map { .addDir($0) } ?? .refuse("Type the folder after it: /add-dir ~/code/other")
        case "/cd": return arg.map { .changeDir($0) } ?? .refuse("Type the folder after it: /cd ~/code/other")
        case "/copy":
            guard let arg else { return .copy(1) }
            guard let n = Int(arg), n > 0 else { return .refuse("Type which reply to copy: /copy 2 is the one before the latest.") }
            return .copy(n)
        case "/export": return .export(arg)
        case "/restart": return .restart
        case "/remote-control": return .remoteControl
        case "/fast": return .fast
        case "/resume": return .history
        case "/exit": return .end
        case "/upgrade": return .open(URL(string: "https://claude.ai/upgrade")!)
        case "/privacy-settings": return .open(URL(string: "https://claude.ai/settings/data-privacy-controls")!)
        case "/changelog": return .open(URL(string: "https://code.claude.com/docs/en/changelog")!)
        default: return .panel(CommandPanel(rawValue: String(name.dropFirst()))!)
        }
    }

    private static func mcp(_ arg: String?) -> DeckCommand {
        guard let arg else { return .panel(.mcp) }
        // A server's name can have spaces ("claude.ai Linear").
        let words = arg.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let action = MCPAction(rawValue: words[0]) else {
            return .refuse("Use /mcp, or /mcp reconnect, enable or disable with a server's name (or all).")
        }
        guard words.count > 1 else { return .panel(.mcp) }
        let server = words[1].trimmingCharacters(in: .whitespaces)
        return .mcp(action, server: server == "all" ? nil : server)
    }

    /// The command line for a command Deck runs in the terminal. What you typed after it is quoted,
    /// so it stays one argument (or, for `claude plugin`, separate words).
    static func shell(_ name: String, _ arg: String?) -> String {
        switch (name, arg) {
        case ("/login", _): return "claude auth login"
        case ("/logout", _): return "claude auth logout"
        case ("/plugin", let arg?):
            return "claude plugin " + arg.split(whereSeparator: \.isWhitespace).map { Safety.shellQuote(String($0)) }.joined(separator: " ")
        default: return "claude " + Safety.shellQuote([name, arg].compactMap { $0 }.joined(separator: " "))
        }
    }

    /// The folder typed after /add-dir or /cd: `~` and paths relative to the session's folder work.
    /// Nil when there's no such folder.
    static func folder(_ typed: String, from cwd: String) -> String? {
        var path = typed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (cwd as NSString).appendingPathComponent(path) }
        path = URL(fileURLWithPath: path).standardizedFileURL.path
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue ? path : nil
    }
}
