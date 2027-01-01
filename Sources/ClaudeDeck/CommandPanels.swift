import AppKit
import SwiftUI

/// A command panel to show, and the session it's about.
struct PanelTarget: Identifiable {
    /// Nil for a side question.
    var panel: CommandPanel?
    var question: String?
    let session: Session
    let model: TranscriptModel
    let id = UUID()

    init(panel: CommandPanel? = nil, question: String? = nil, session: Session, model: TranscriptModel) {
        (self.panel, self.question, self.session, self.model) = (panel, question, session, model)
    }
}

/// What a command Claude Code only shows in its own terminal shows in Deck: /mcp, /permissions, /rewind…
struct CommandPanelSheet: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let target: PanelTarget

    private var run: DeckRunSession? { store.deckRuns.run(for: target.session.sessionId) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(target.panel?.title ?? "Side question").font(.title3.weight(.semibold))
                Text(target.session.displayTitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            if let run {
                content(run)
            } else {
                Label("This session isn't running in Deck any more.", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.deck(.primary))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: target.panel == .diff ? 760 : 600)
        .tint(Theme.accent)
    }

    @ViewBuilder
    private func content(_ run: DeckRunSession) -> some View {
        switch target.panel {
        case .mcp: MCPPanel(run: run)
        case .permissions: PermissionsPanel(run: run)
        case .rewind: RewindPanel(run: run, target: target)
        case .model: ModelPanel(run: run)
        case .tasks: TasksPanel(session: target.session)
        case .help: HelpPanel()
        case .status:
            Loaded(run: run, ask: "get_status", read: StatusSection.list) { sections in
                ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                    SectionTitle(section.title)
                    ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top) {
                            Text(row.label).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
                            Text(row.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.callout)
                    }
                }
            }
        case .hooks:
            Loaded(run: run, ask: "get_hooks_listing", read: HookRow.list) { hooks in
                if hooks.isEmpty { Text("No hooks are set up.").foregroundStyle(.secondary) }
                ForEach(Array(hooks.enumerated()), id: \.offset) { _, h in
                    Row(title: h.matcher.isEmpty ? h.event : "\(h.event) · \(h.matcher)", detail: h.command, note: h.source) { EmptyView() }
                }
            }
        case .skills:
            Loaded(run: run, ask: "get_skills_dialog", read: SkillRow.list) { skills in
                if skills.isEmpty { Text("No skills here.").foregroundStyle(.secondary) }
                ForEach(Array(skills.enumerated()), id: \.offset) { _, s in
                    Row(title: "/\(s.name)", detail: s.description, note: "\(s.source) · \(s.tokens) tokens\(s.on ? "" : " · off")") {
                        Button("Use") {
                            dismiss()
                            store.composerInsert = "/\(s.name) "
                        }
                        .buttonStyle(.deck(.secondary, size: .small))
                    }
                }
            }
        case .memory:
            Loaded(run: run, ask: "get_memory_dialog", read: MemoryEntry.list) { entries in
                ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
                    Row(title: e.label, detail: Theme.shortPath(e.path), note: e.exists ? "" : "Not created yet") {
                        Button(e.isFolder ? "Show in Finder" : e.exists ? "Open" : "Create") { open(e) }
                            .buttonStyle(.deck(.secondary, size: .small))
                    }
                }
            }
        case .diff:
            Loaded(run: run, ask: "get_workspace_diff", read: { [WorkspaceDiff($0)] }) { diffs in
                if let note = diffs.first?.note { Text(note).foregroundStyle(.secondary) }
                ForEach(Array((diffs.first?.files ?? []).enumerated()), id: \.offset) { _, f in
                    DisclosureGroup {
                        if f.lines.isEmpty {
                            Text("Nothing to show for this file.").font(.caption).foregroundStyle(.secondary)
                        } else {
                            DiffView(lines: f.lines).frame(height: min(320, CGFloat(f.lines.count) * 17 + 4))
                        }
                    } label: {
                        HStack {
                            Text(f.path).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            if f.isNew { Text("new").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text("+\(f.added)").foregroundStyle(Theme.success)
                            Text("−\(f.removed)").foregroundStyle(Theme.danger)
                        }
                        .font(.callout.monospacedDigit())
                    }
                }
            }
        case nil: SideQuestionPanel(run: run, question: target.question ?? "")
        }
    }

    private func open(_ e: MemoryEntry) {
        let url = URL(fileURLWithPath: e.path)
        if e.isFolder {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
            return
        }
        if !FileManager.default.fileExists(atPath: e.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: e.path, contents: nil)
        }
        dismiss()
        // One sheet at a time: the editor opens once this one is gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { store.viewing = ViewedFile(url: url) }
    }
}

// MARK: Parts

private func when(_ date: Date) -> String {
    let ago = Theme.ago(date)
    return ago == "now" ? "just now" : "\(ago) ago"
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
    }
}

/// One line of a panel: a title, what it is, where it's from, and its buttons.
private struct Row<Buttons: View>: View {
    let title: String
    var detail = ""
    var note = ""
    var warning: String? = nil
    var dot: Color? = nil
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium)).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(detail) }
                if !note.isEmpty { Text(note).font(.caption2).foregroundStyle(.secondary) }
                if let warning { Text(warning).font(.caption).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            buttons()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

private struct PanelScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 6) { content() }.frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxHeight: 440)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PanelError: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.danger)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A list Claude Code answers in one go.
private struct Loaded<Item, Content: View>: View {
    let run: DeckRunSession
    let ask: String
    let read: (JSONObject) -> [Item]
    @ViewBuilder let content: ([Item]) -> Content
    @State private var items: [Item]?
    @State private var error: String?

    var body: some View {
        Group {
            if let items { PanelScroll { content(items) } } else if let error { PanelError(text: error) } else { ProgressView().controlSize(.small) }
        }
        .task {
            do { items = read(try await run.request(["subtype": ask])) } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: /mcp

private struct MCPPanel: View {
    let run: DeckRunSession
    @State private var servers: [MCPServer]?
    @State private var busy: Set<String> = []
    /// Servers whose sign-in page is open in the browser; true when Claude Code connects them itself after.
    @State private var signingIn: [String: Bool] = [:]
    @State private var errors: [String: String] = [:]
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error { PanelError(text: error) }
            if let servers {
                if servers.isEmpty { Text("No MCP servers are set up here.").foregroundStyle(.secondary) }
                PanelScroll { ForEach(servers) { row($0) } }
                Text("On and off is for this project, as in the terminal. Servers added since the session started need a restart (/restart).")
                    .font(.caption).foregroundStyle(.secondary)
            } else if error == nil { ProgressView().controlSize(.small) }
        }
        .task {
            // Servers connect and sign-ins finish on their own time: keep the list current.
            var ticks = 0
            while !Task.isCancelled {
                await load()
                if ticks % 3 == 2 {
                    for (name, automatic) in signingIn where !automatic { try? await CommandRunner.one(.reconnect, name, in: run) }
                }
                ticks += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func row(_ s: MCPServer) -> some View {
        Row(title: s.name, detail: s.target,
            note: [busy.contains(s.name) ? "Working…" : signingIn[s.name] != nil ? "Finish signing in in your browser" : s.label, s.source]
                .filter { !$0.isEmpty }.joined(separator: " · "),
            warning: errors[s.name] ?? s.error, dot: color(s.state)) {
            HStack(spacing: 6) {
                if s.state == .needsAuth { Button("Sign In") { signIn(s) }.buttonStyle(.deck(.primary, size: .small)) }
                if s.state != .disabled { Button("Reconnect") { act(.reconnect, s) }.buttonStyle(.deck(.secondary, size: .small)) }
                Button(s.state == .disabled ? "Turn On" : "Turn Off") { act(s.state == .disabled ? .enable : .disable, s) }
                    .buttonStyle(.deck(.secondary, size: .small))
            }
            .disabled(busy.contains(s.name))
        }
        .help(s.tools.isEmpty ? "" : s.tools.joined(separator: ", "))
    }

    private func color(_ s: MCPServer.State) -> Color {
        switch s {
        case .connected: Theme.success
        case .failed: Theme.danger
        case .needsAuth, .pending: Theme.waiting
        case .disabled, .unknown: .secondary
        }
    }

    private func load() async {
        do {
            let now = MCPServer.list(try await run.request(["subtype": "mcp_status"]))
            if servers != now { servers = now }
            for s in now where s.state == .connected { signingIn[s.name] = nil; errors[s.name] = nil }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func act(_ action: MCPAction, _ s: MCPServer) {
        busy.insert(s.name)
        errors[s.name] = nil
        Task {
            do { try await CommandRunner.one(action, s.name, in: run) } catch { errors[s.name] = error.localizedDescription }
            await load()
            busy.remove(s.name)
        }
    }

    private func signIn(_ s: MCPServer) {
        busy.insert(s.name)
        errors[s.name] = nil
        Task {
            do {
                let reply = try await run.request(["subtype": "mcp_authenticate", "serverName": s.name], timeout: 30)
                if let url = MCPServer.signInURL(reply) {
                    signingIn[s.name] = reply["callbackExpected"] as? Bool ?? false
                    NSWorkspace.shared.open(url)
                } else {
                    // Already signed in: it only needs connecting.
                    try await CommandRunner.one(.reconnect, s.name, in: run)
                }
            } catch { errors[s.name] = error.localizedDescription }
            await load()
            busy.remove(s.name)
        }
    }
}

// MARK: /permissions

private struct PermissionsPanel: View {
    let run: DeckRunSession
    @State private var rules: [PermissionRule]?
    @State private var folders: [String] = []
    @State private var behavior = "allow"
    @State private var source = "localSettings"
    @State private var typed = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("", selection: $behavior) {
                    Text("Allow").tag("allow"); Text("Ask").tag("ask"); Text("Deny").tag("deny")
                }
                .labelsHidden().fixedSize()
                TextField("", text: $typed, prompt: Text("Bash(npm test:*)")).textFieldStyle(.roundedBorder).onSubmit(add)
                Picker("", selection: $source) {
                    Text("This project").tag("localSettings"); Text("All projects").tag("userSettings")
                }
                .labelsHidden().fixedSize()
                Button("Add", action: add).buttonStyle(.deck(.secondary)).disabled(rule.isEmpty)
            }
            if let error { PanelError(text: error) }
            if let rules {
                PanelScroll {
                    ForEach(["allow", "ask", "deny"], id: \.self) { b in
                        let these = rules.filter { $0.behavior == b }
                        if !these.isEmpty {
                            SectionTitle(b.capitalized)
                            ForEach(Array(these.enumerated()), id: \.offset) { _, r in
                                Row(title: r.rule, note: r.sourceLabel) {
                                    if r.file(cwd: run.cwd) != nil {
                                        Button("Remove") { change(r.rule, r.behavior, r.source, on: false) }
                                            .buttonStyle(.deck(.secondary, size: .small))
                                    }
                                }
                            }
                        }
                    }
                    SectionTitle("Folders Claude can use (/add-dir adds one)")
                    ForEach(folders, id: \.self) { Text(Theme.shortPath($0)).font(.callout) }
                }
            } else if error == nil { ProgressView().controlSize(.small) }
        }
        .task { await load() }
    }

    private var rule: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func add() {
        guard !rule.isEmpty else { return }
        change(rule, behavior, source, on: true)
        typed = ""
    }

    private func change(_ rule: String, _ behavior: String, _ source: String, on: Bool) {
        guard let file = PermissionRule.file(source, cwd: run.cwd) else { return }
        do {
            try ClaudeSettings.setRule(rule, behavior: behavior, on: on, in: file)
            error = nil
        } catch { self.error = error.localizedDescription; return }
        Task {
            // Claude Code watches its settings files and takes the change up a moment later.
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(400))
                await load()
                if rules?.contains(where: { $0.rule == rule && $0.behavior == behavior && $0.source == source }) == on { return }
            }
            error = "It's saved, but this session hasn't picked it up. /restart loads it."
        }
    }

    private func load() async {
        do {
            let reply = try await run.request(["subtype": "list_permission_rules"])
            rules = PermissionRule.list(reply)
            folders = PermissionRule.folders(reply)
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: /model

private struct ModelPanel: View {
    @Environment(\.dismiss) private var dismiss
    let run: DeckRunSession

    var body: some View {
        Loaded(run: run, ask: "list_models", read: ModelChoice.list) { models in
            ForEach(Array(models.enumerated()), id: \.offset) { _, m in
                Row(title: m.name, detail: m.description, note: m.value) {
                    Button("Use") {
                        // As typed, so Claude Code confirms it in the conversation and keeps it as your default.
                        run.send("/model \(m.value)")
                        dismiss()
                    }
                    .buttonStyle(.deck(.secondary, size: .small))
                }
            }
        }
    }
}

// MARK: /tasks

private struct TasksPanel: View {
    @Environment(SessionStore.self) private var store
    let session: Session

    var body: some View {
        let tasks = (store.deckRuns.run(for: session.sessionId)?.state.tasks ?? []).reversed()
        if tasks.isEmpty {
            Text("Nothing is running in the background.").foregroundStyle(.secondary)
        } else {
            PanelScroll {
                ForEach(Array(tasks)) { t in
                    Row(title: t.description.isEmpty ? "Task" : t.description, detail: t.summary ?? "", note: note(t),
                        dot: t.state == .running ? Theme.accent : t.state == .failed ? Theme.danger : .secondary) {
                        if t.state == .running {
                            Button("Stop") { store.stopDeckTask(t, in: session) }.buttonStyle(.deck(.secondary, size: .small))
                        }
                    }
                }
            }
        }
    }

    private func note(_ t: DeckTask) -> String {
        let state = switch t.state { case .running: "Running"; case .finished: "Finished"; case .stopped: "Stopped"; case .failed: "Failed" }
        return "\(state) · started \(when(t.started))"
    }
}

// MARK: /btw

private struct SideQuestionPanel: View {
    let run: DeckRunSession
    let question: String
    @State private var answer: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if let answer {
                PanelScroll {
                    Text((try? AttributedString(markdown: answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(answer))
                        .font(.callout).textSelection(.enabled)
                }
                Button("Copy Answer") { Clipboard.copy(answer) }.buttonStyle(.deck(.secondary, size: .small))
            } else if let error { PanelError(text: error) } else { ProgressView().controlSize(.small) }
            Text("Claude answers from this conversation. Neither the question nor the answer is added to it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            do {
                let reply = try await run.request(["subtype": "side_question", "question": question], timeout: 180)
                answer = reply["response"] as? String
                if answer == nil { error = "Claude has nothing to answer from yet. Send a message first." }
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: /rewind

private struct RewindPanel: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let run: DeckRunSession
    let target: PanelTarget
    @State private var picked: RewindPoint?
    @State private var files: RewindFiles?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        let points = RewindPoint.list(target.model.blocks)
        VStack(alignment: .leading, spacing: 10) {
            if run.state.status != "idle" {
                Text("Claude is working or waiting on you. Rewind once it's idle.").foregroundStyle(.secondary)
            } else if let picked {
                Text("Go back to just before this message:").font(.callout).foregroundStyle(.secondary)
                Text(picked.text).font(.callout.weight(.medium)).lineLimit(4)
                if let files {
                    Text(files.note).font(.callout).fixedSize(horizontal: false, vertical: true)
                    if !files.files.isEmpty {
                        PanelScroll { ForEach(files.files, id: \.self) { Text(Theme.shortPath($0)).font(.system(.caption, design: .monospaced)) } }
                    }
                    HStack(spacing: 8) {
                        if files.possible && !files.files.isEmpty {
                            Button("Conversation and Files") { rewind(conversation: true, files: true) }.buttonStyle(.deck(.primary))
                            Button("Files Only") { rewind(conversation: false, files: true) }.buttonStyle(.deck(.secondary))
                        }
                        Button("Conversation Only") { rewind(conversation: true, files: false) }.buttonStyle(.deck(.secondary))
                        Button("Back") { self.picked = nil; self.files = nil; error = nil }.buttonStyle(.deck(.secondary))
                    }
                    .disabled(working)
                } else if error == nil { ProgressView().controlSize(.small) }
            } else if points.isEmpty {
                Text("There are no messages to go back to yet.").foregroundStyle(.secondary)
            } else {
                Text("Pick a message. Nothing changes until you choose what to take back.").font(.callout).foregroundStyle(.secondary)
                PanelScroll {
                    ForEach(points) { p in
                        Row(title: SessionLoader.oneLine(p.text), note: p.at.map(when) ?? "") {
                            Button("Choose") { choose(p) }.buttonStyle(.deck(.secondary, size: .small))
                        }
                    }
                }
            }
            if let error { PanelError(text: error) }
        }
    }

    private func choose(_ p: RewindPoint) {
        picked = p
        Task {
            do { files = RewindFiles(try await run.request(["subtype": "rewind_files", "user_message_id": p.id, "dry_run": true])) } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func rewind(conversation: Bool, files: Bool) {
        guard let picked else { return }
        working = true
        Task {
            defer { working = false }
            do {
                if files {
                    let reply = RewindFiles(try await run.request(["subtype": "rewind_files", "user_message_id": picked.id], timeout: 60))
                    guard reply.possible else { error = reply.note; return }
                }
                if conversation {
                    let reply = try await run.request(["subtype": "rewind_conversation", "target_message_uuid": picked.id], timeout: 60)
                    guard reply["rewound"] as? Bool == true else {
                        error = (files ? "The files went back, but not the conversation. " : "") + "Claude Code can't go back to this message."
                        return
                    }
                    target.model.rewind(to: picked.id)
                    store.composerInsert = reply["prefillText"] as? String ?? picked.text
                }
                dismiss()
                HUD.show("Rewound", detail: SessionLoader.oneLine(picked.text), symbol: "arrow.uturn.backward.circle.fill", tint: Theme.accent)
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: /help

private struct HelpPanel: View {
    @State private var filter = ""

    var body: some View {
        let q = filter.lowercased()
        let shown = DeckCommands.all.filter { q.isEmpty || $0.names.contains { $0.contains(q) } || $0.description.lowercased().contains(q) }
        VStack(alignment: .leading, spacing: 10) {
            TextField("", text: $filter, prompt: Text("Filter")).textFieldStyle(.roundedBorder)
            PanelScroll {
                group("In Deck", shown.filter { $0.how == .deck })
                group("Run by Claude Code", shown.filter { $0.how == .works })
                group("In the terminal under the session", shown.filter { $0.how == .terminal })
                group("Not in Deck", shown.filter { if case .no = $0.how { true } else { false } })
            }
            .frame(height: 440, alignment: .top)
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ commands: [BuiltInCommand]) -> some View {
        if !commands.isEmpty {
            SectionTitle(title)
            ForEach(commands, id: \.name) { c in
                HStack(alignment: .top) {
                    Text(c.names.joined(separator: ", ")).font(.system(.caption, design: .monospaced).weight(.medium)).frame(width: 200, alignment: .leading)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.description)
                        if case .no(let why) = c.how { Text(why).foregroundStyle(.secondary) }
                    }
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
