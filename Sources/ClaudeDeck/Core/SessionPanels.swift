import Foundation

// What the command panels (/mcp, /permissions…) show, read from Claude Code's replies to Deck's
// requests. Every field is optional on the wire, so a newer or older Claude Code leaves gaps
// rather than breaking a panel.

typealias JSONObject = [String: Any]

struct MCPServer: Equatable, Identifiable {
    enum State: String { case connected, failed, needsAuth = "needs-auth", pending, disabled, unknown }

    let name: String
    let state: State
    let error: String?
    /// Its address, or the command it runs.
    let target: String
    /// Where it's set up: "user", "project", "claudeai", "plugin"…
    let source: String
    let tools: [String]

    var id: String { name }

    var label: String {
        switch state {
        case .connected: "Connected · \(tools.count) tool\(tools.count == 1 ? "" : "s")"
        case .failed: "Failed"
        case .needsAuth: "Needs sign-in"
        case .pending: "Connecting…"
        case .disabled: "Off"
        case .unknown: "Unknown"
        }
    }

    static func list(_ reply: JSONObject) -> [MCPServer] {
        (reply["mcpServers"] as? [JSONObject] ?? []).compactMap { s in
            guard let name = s["name"] as? String else { return nil }
            let config = s["config"] as? JSONObject ?? [:]
            let command = ([config["command"] as? String].compactMap { $0 } + (config["args"] as? [String] ?? [])).joined(separator: " ")
            return MCPServer(name: name, state: State(rawValue: s["status"] as? String ?? "") ?? .unknown,
                             error: s["error"] as? String, target: config["url"] as? String ?? command,
                             source: s["source"] as? String ?? s["scope"] as? String ?? "",
                             tools: (s["tools"] as? [JSONObject] ?? []).compactMap { $0["name"] as? String })
        }
    }

    /// The servers `/mcp reconnect all` (or enable, disable) is for.
    static func targets(_ action: MCPAction, in servers: [MCPServer]) -> [MCPServer] {
        servers.filter { action == .enable ? $0.state == .disabled : $0.state != .disabled }
    }

    /// The sign-in page Claude Code answered with. Only ever a web address.
    static func signInURL(_ reply: JSONObject) -> URL? {
        guard let url = (reply["authUrl"] as? String).flatMap(URL.init(string:)),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

struct StatusSection: Equatable {
    struct Row: Equatable { let label: String, value: String }
    let title: String
    let rows: [Row]

    static func list(_ reply: JSONObject) -> [StatusSection] {
        (reply["sections"] as? [JSONObject] ?? []).map { s in
            StatusSection(title: s["title"] as? String ?? "", rows: (s["rows"] as? [JSONObject] ?? []).compactMap { r in
                guard let label = r["label"] as? String, let value = r["value"] as? String else { return nil }
                return Row(label: label, value: value)
            })
        }
    }
}

struct PermissionRule: Equatable, Identifiable {
    /// "allow", "ask" or "deny".
    let behavior: String
    let rule: String
    let source: String

    var id: String { "\(source)/\(behavior)/\(rule)" }

    var sourceLabel: String {
        switch source {
        case "userSettings": "All projects"
        case "projectSettings": "This project, shared"
        case "localSettings": "This project, just you"
        case "session": "This session"
        case "cliArg", "flagSettings": "Set by Deck"
        case "policySettings": "Your organization"
        default: source
        }
    }

    /// The settings file it's in, when it's one Deck can change.
    func file(cwd: String) -> URL? { Self.file(source, cwd: cwd) }

    static func file(_ source: String, cwd: String) -> URL? {
        let project = URL(fileURLWithPath: cwd).appendingPathComponent(".claude")
        switch source {
        case "userSettings": return ClaudeSettings.url
        case "projectSettings": return project.appendingPathComponent("settings.json")
        case "localSettings": return project.appendingPathComponent("settings.local.json")
        default: return nil
        }
    }

    static func list(_ reply: JSONObject) -> [PermissionRule] {
        ((reply["state"] as? JSONObject)?["rules"] as? [JSONObject] ?? []).compactMap { r in
            guard let behavior = r["behavior"] as? String, let rule = r["rule"] as? String else { return nil }
            return PermissionRule(behavior: behavior, rule: rule, source: r["source"] as? String ?? "")
        }
    }

    /// The folders Claude may work in.
    static func folders(_ reply: JSONObject) -> [String] {
        ((reply["state"] as? JSONObject)?["workspaceDirectories"] as? [JSONObject] ?? []).compactMap { $0["path"] as? String }
    }
}

struct HookRow: Equatable {
    let event: String
    let matcher: String
    let command: String
    let source: String

    static func list(_ reply: JSONObject) -> [HookRow] {
        (reply["hooks"] as? [JSONObject] ?? []).compactMap { h in
            guard let event = h["event"] as? String else { return nil }
            return HookRow(event: event, matcher: h["matcher"] as? String ?? "", command: h["commandText"] as? String ?? "",
                           source: h["pluginName"] as? String ?? h["sourceLabel"] as? String ?? "")
        }
    }
}

struct MemoryEntry: Equatable {
    let label: String
    let path: String
    let isFolder: Bool
    let exists: Bool

    static func list(_ reply: JSONObject) -> [MemoryEntry] {
        func entries(_ key: String, folder: Bool) -> [MemoryEntry] {
            (reply[key] as? [JSONObject] ?? []).compactMap { f in
                guard let path = f["path"] as? String else { return nil }
                return MemoryEntry(label: f["label"] as? String ?? (path as NSString).lastPathComponent, path: path, isFolder: folder,
                                   exists: f["exists"] as? Bool ?? true)
            }
        }
        return entries("files", folder: false) + entries("folders", folder: true)
    }
}

struct SkillRow: Equatable {
    let name: String
    let description: String
    let source: String
    let tokens: Int
    let on: Bool

    static func list(_ reply: JSONObject) -> [SkillRow] {
        (reply["skills"] as? [JSONObject] ?? []).compactMap { s in
            guard let name = s["name"] as? String else { return nil }
            return SkillRow(name: name, description: s["description"] as? String ?? "", source: s["source"] as? String ?? "",
                            tokens: s["tokens"] as? Int ?? 0, on: s["state"] as? String != "off")
        }
    }
}

struct ModelChoice: Equatable {
    let value: String
    let name: String
    let description: String

    static func list(_ reply: JSONObject) -> [ModelChoice] {
        (reply["models"] as? [JSONObject] ?? []).compactMap { m in
            guard let value = m["value"] as? String else { return nil }
            return ModelChoice(value: value, name: m["displayName"] as? String ?? value, description: m["description"] as? String ?? "")
        }
    }
}

/// The uncommitted changes in a session's folder.
struct WorkspaceDiff: Equatable {
    struct File: Equatable {
        let path: String
        let added: Int
        let removed: Int
        let isNew: Bool
        let lines: [DiffLine]
    }

    let files: [File]
    /// Why there's nothing to show.
    let note: String?

    init(_ reply: JSONObject) {
        guard let diff = reply["diff"] as? JSONObject else {
            files = []
            note = reply["noDiffReason"] as? String == "no-repository" ? "This folder isn't a git repository." : "Nothing has changed since the last commit."
            return
        }
        var hunks: [String: [DiffLine]] = [:]
        for file in diff["hunks"] as? [JSONObject] ?? [] {
            guard let path = file["path"] as? String else { continue }
            var lines: [DiffLine] = []
            for hunk in file["hunks"] as? [JSONObject] ?? [] {
                if !lines.isEmpty { lines.append(DiffLine(kind: .gap, text: "⋯")) }
                lines += (hunk["lines"] as? [String] ?? []).map { line in
                    let kind: DiffLine.Kind = line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : .context
                    return DiffLine(kind: kind, text: String(line.dropFirst()))
                }
            }
            hunks[path] = lines
        }
        files = (diff["perFileStats"] as? [JSONObject] ?? []).compactMap { f in
            guard let path = f["path"] as? String else { return nil }
            return File(path: path, added: f["added"] as? Int ?? 0, removed: f["removed"] as? Int ?? 0,
                        isNew: f["isUntracked"] as? Bool ?? false, lines: hunks[path] ?? [])
        }
        note = files.isEmpty ? "Nothing has changed since the last commit." : nil
    }
}

/// One of your messages, to rewind to.
struct RewindPoint: Equatable, Identifiable {
    /// The message's uuid in the transcript.
    let id: String
    let text: String
    let at: Date?

    /// Newest first.
    static func list(_ blocks: [TranscriptBlock]) -> [RewindPoint] {
        blocks.reversed().compactMap { block in
            guard case .item(let item) = block, case .user(let text, _) = item.kind, let id = uuid(ofItem: item.id) else { return nil }
            return RewindPoint(id: id, text: text, at: item.timestamp)
        }
    }

    /// A transcript item's id is its record's uuid and a counter.
    static func uuid(ofItem id: String) -> String? {
        let uuid = String(id.prefix(36))
        return UUID(uuidString: uuid) == nil ? nil : uuid
    }
}

/// What going back would do to the files, from a `rewind_files` dry run.
struct RewindFiles: Equatable {
    let possible: Bool
    let files: [String]
    /// What to tell you about the files.
    let note: String

    init(_ reply: JSONObject) {
        possible = reply["canRewind"] as? Bool ?? false
        files = reply["filesChanged"] as? [String] ?? []
        if !possible {
            note = "Files can't go back to this point: Claude Code has no saved copy from then. (It keeps them for sessions started or restarted since this version of Deck.)"
        } else if files.isEmpty {
            note = "Claude hasn't changed any files with its edit tools since then."
        } else {
            note = "\(files.count) file\(files.count == 1 ? "" : "s") would change back (+\(reply["insertions"] as? Int ?? 0) −\(reply["deletions"] as? Int ?? 0)). Changes made by commands aren't undone."
        }
    }
}
