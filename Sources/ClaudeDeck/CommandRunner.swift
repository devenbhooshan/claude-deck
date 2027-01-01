import AppKit
import SwiftUI

/// Does what a command asks in a session Deck runs, where Claude Code can't (see `DeckCommands`).
@MainActor
struct CommandRunner {
    let store: SessionStore
    let session: Session
    let model: TranscriptModel
    let onError: (String) -> Void
    /// Puts what you typed back in the message box, when it couldn't be done.
    let restore: () -> Void

    private func fail(_ message: String) {
        restore()
        onError(message)
    }

    private func attempt(_ work: @escaping (DeckRunSession) async throws -> Void) {
        guard let run = store.deckRuns.run(for: session.sessionId), run.running else {
            fail("This session isn't running in Deck any more.")
            return
        }
        Task {
            do { try await work(run) } catch { fail(error.localizedDescription) }
        }
    }

    func run(_ action: DeckCommand) {
        switch action {
        case .send: break
        case .end: store.requestEnd(session)
        case .history: store.showHistory = true
        case .usage: store.showUsage = true
        case .panel(let panel): store.commandPanel = PanelTarget(panel: panel, session: session, model: model)
        case .ask(let question): store.commandPanel = PanelTarget(question: question, session: session, model: model)
        case let .mcp(action, server): attempt { try await Self.mcp(action, server, in: $0) }
        case .plan(let what):
            store.setMode(session, .plan)
            if let what { attempt { $0.send(what) } }
        case .addDir(let typed):
            guard let path = DeckCommands.folder(typed, from: session.cwd) else { fail("There's no folder at \(typed)."); return }
            attempt {
                try await $0.addDir(path)
                HUD.show("Claude can use \(Theme.shortPath(path))", detail: session.displayTitle, symbol: "folder.badge.plus", tint: Theme.accent)
            }
        case .changeDir(let typed):
            guard let path = DeckCommands.folder(typed, from: session.cwd) else { fail("There's no folder at \(typed)."); return }
            guard idle("Move it") else { return }
            store.move(session, to: path)
        case .branch(let name):
            copy(named: name ?? "Branch of \(session.displayTitle)", prompt: nil)
        case .fork(let prompt):
            let here = (store.selectedId, store.officeChatId)
            copy(named: prompt.map { String(SessionLoader.oneLine($0).prefix(60)) } ?? "Fork of \(session.displayTitle)", prompt: prompt)
            (store.selectedId, store.officeChatId) = here
        case .restart:
            guard idle("Restart it") else { return }
            store.restart(session)
        case .remoteControl: store.setRemote(session, on: !store.isRemote(session))
        case .copy(let n):
            guard let reply = TranscriptExport.reply(n, in: model.blocks) else {
                fail(n == 1 ? "Claude hasn't replied yet." : "There aren't \(n) replies here.")
                return
            }
            Clipboard.copy(reply)
            HUD.show("Copied", detail: SessionLoader.oneLine(reply), symbol: "doc.on.doc.fill", tint: Theme.accent)
        case .export(let name): attempt { try await export($0, as: name) }
        case .fast:
            attempt { run in
                // Claude Code keeps fast mode off outside its terminal until the host opts in. It
                // says what it costs when it turns on.
                let on = try await Self.fastIsOn(run)
                _ = try await run.request(["subtype": "apply_flag_settings", "settings": ["fastMode": !on]])
                run.send(on ? "/fast off" : "/fast on")
            }
        case .terminal(let command): store.runInTerminal(command, for: session)
        case .open(let url): NSWorkspace.shared.open(url)
        case .refuse(let why): onError(why)
        }
    }

    private static func fastIsOn(_ run: DeckRunSession) async throws -> Bool {
        let settings = try await run.request(["subtype": "get_settings"])
        return (settings["effective"] as? JSONObject)?["fastMode"] as? Bool ?? false
    }

    private func idle(_ what: String) -> Bool {
        // With nothing said yet, Claude Code has saved nothing to carry on from.
        guard session.transcriptURL != nil else { fail("Send a message first: there's no conversation to carry on yet."); return false }
        if session.status == .idle { return true }
        fail("Claude is working or waiting on you. \(what) once it's idle.")
        return false
    }

    private func copy(named name: String, prompt: String?) {
        // A branch you haven't written in yet has no conversation of its own: copy the one it came from.
        var source = session
        if source.transcriptURL == nil {
            guard let original = store.forkedFrom[session.sessionId] else { fail("Send a message first: there's no conversation to copy yet."); return }
            source = Session(sessionId: original.deletingPathExtension().lastPathComponent, pid: nil, cwd: session.cwd, name: session.name,
                             title: session.title, status: session.status, waitingFor: nil, updatedAt: session.updatedAt, transcriptURL: original)
        }
        _ = store.startSession(in: session.cwd, SessionLaunch(name: name, prompt: prompt), forking: source, inDeck: true,
                               mode: PermissionMode(claudeCode: session.permissionMode))
    }

    /// Reconnects or switches one server, or all of them, and says how it went.
    static func mcp(_ action: MCPAction, _ server: String?, in run: DeckRunSession) async throws {
        var names = [server].compactMap { $0 }
        if names.isEmpty {
            names = MCPServer.targets(action, in: MCPServer.list(try await run.request(["subtype": "mcp_status"]))).map(\.name)
        }
        var failed: [String] = []
        for name in names {
            do { try await one(action, name, in: run) } catch {
                if server != nil { throw DeckRunHost.Failure(message: "\(name): \(error.localizedDescription)") }
                failed.append(name)
            }
        }
        let done = switch action { case .reconnect: "Reconnected"; case .enable: "Turned on"; case .disable: "Turned off" }
        if failed.isEmpty {
            HUD.show("\(done) \(server ?? "\(names.count) servers")", symbol: "point.3.connected.trianglepath.dotted", tint: Theme.accent)
        } else {
            throw DeckRunHost.Failure(message: "\(done) \(names.count - failed.count) of \(names.count) servers. Not: \(failed.joined(separator: ", ")). Type /mcp to see why.")
        }
    }

    static func one(_ action: MCPAction, _ name: String, in run: DeckRunSession) async throws {
        _ = switch action {
        case .reconnect: try await run.request(["subtype": "mcp_reconnect", "serverName": name], timeout: 60)
        case .enable, .disable: try await run.request(["subtype": "mcp_toggle", "serverName": name, "enabled": action == .enable], timeout: 60)
        }
    }

    private func export(_ run: DeckRunSession, as name: String?) async throws {
        let reply = try await run.request(["subtype": "export_conversation"])
        guard let text = reply["text"] as? String, !text.isEmpty else { throw DeckRunHost.Failure(message: "There's nothing to export yet.") }
        let url: URL
        if let name {
            let path = (name as NSString).expandingTildeInPath
            url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: session.cwd).appendingPathComponent(path)
            guard !FileManager.default.fileExists(atPath: url.path) else { throw DeckRunHost.Failure(message: "\(url.lastPathComponent) already exists. Choose another name.") }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = reply["default_filename"] as? String ?? "conversation.txt"
            panel.directoryURL = URL(fileURLWithPath: session.cwd)
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            url = picked
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        HUD.show("Exported", detail: Theme.shortPath(url.path), symbol: "square.and.arrow.down.fill", tint: Theme.accent)
    }
}
