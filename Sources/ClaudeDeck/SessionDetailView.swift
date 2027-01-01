import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Parses a transcript on a background queue and publishes snapshots to the UI.
@MainActor
@Observable
final class TranscriptModel {
    private(set) var blocks: [TranscriptBlock] = []
    private(set) var results: [String: ToolResult] = [:]
    private(set) var pendingTool: (name: String, summary: String)?
    private(set) var queued: [String] = []
    private(set) var pullBacks = 0
    private(set) var loaded = false
    /// Messages sent from Deck that haven't shown up in the transcript yet.
    private(set) var outgoing: [OutgoingMessage] = []


    private let queue = DispatchQueue(label: "transcript")
    private var parser: TranscriptParser?
    private var timer: Timer?
    private var watcher: FileWatcher?

    /// There's history before what's loaded (long sessions load their latest part first).
    private(set) var hasEarlier = false
    private var loadingEarlier = false

    /// Showing just the part of the transcript around a message (opened from search).
    private(set) var isWindow = false
    /// That message's text, to point it out.
    private(set) var focusText: String?

    func start(url: URL?, focus: FocusTarget? = nil) {
        guard let url else { loaded = true; return }
        let parser = TranscriptParser(url: url)
        self.parser = parser
        if let focus, let offset = focus.offset {
            // A fixed stretch of the file: it doesn't follow new lines (Back to Latest does).
            isWindow = true
            focusText = focus.text
            queue.async { [weak self] in
                parser.loadWindow(around: offset)
                let snapshot = (TranscriptBlock.group(parser.items), parser.results)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.blocks = snapshot.0
                    self.results = snapshot.1
                    self.loaded = true
                }
            }
            return
        }
        // Opened at a reply (an unread one): the latest part, pointing that reply out.
        focusText = focus?.text
        poll(force: true)
        // React to appends immediately; the timer is a fallback (e.g. the file was replaced).
        watcher = FileWatcher(url: url, events: [.extend, .write]) { [weak self] in
            MainActor.assumeIsolated { self?.poll(force: false) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll(force: false) }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        watcher = nil
    }

    func markdown(title: String) -> String { TranscriptExport.markdown(title: title, blocks: blocks) }

    /// Claude's latest replies in the transcript, so a reply streaming in (a session Deck runs)
    /// gives way to the transcript's copy once it's there.
    var recentAssistantTexts: [String] {
        blocks.suffix(12).compactMap { block in
            if case .item(let item) = block, case .assistant(let text) = item.kind { return text }
            return nil
        }
    }

    /// True from the moment you send until Claude reports it's working on it (or 15s pass).
    /// Kept separately from `outgoing`, which clears as soon as the message lands in the transcript,
    /// a moment before Claude Code marks the session busy; that gap made the working row flicker.
    private(set) var awaitingPickup = false
    /// When the current turn started: your send, else when Claude started. One timer for the whole turn.
    private(set) var turnStart: Date?

    /// Thumbnails of the pictures attached to messages you sent, by the message's text, for their
    /// queued bubbles (a queued message is only text). The latest few.
    private(set) var queuedImages: [String: [NSImage]] = [:]
    private var queuedImageOrder: [String] = []

    func rememberImages(_ images: [NSImage], for text: String) {
        guard !images.isEmpty else { return }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        queuedImageOrder.removeAll { $0 == key }
        queuedImageOrder.append(key)
        queuedImages[key] = images
        while queuedImageOrder.count > 20 { queuedImages[queuedImageOrder.removeFirst()] = nil }
    }

    /// How many messages you've sent here; the transcript jumps to the bottom on each.
    private(set) var sends = 0

    /// A message you sent, however it shows: the transcript jumps to the bottom and follows the reply.
    func noteSent() { sends += 1 }

    /// `whileBusy`: Claude is already working, so the message just queues; the current turn goes on.
    func addOutgoing(text: String, images: [NSImage], whileBusy: Bool = false, timeout: TimeInterval = 20) -> UUID {
        let o = OutgoingMessage(text: text, images: images, timeout: timeout)
        outgoing.append(o)
        noteSent()
        if whileBusy { return o.id }
        awaitingPickup = true
        if turnStart == nil { turnStart = o.sentAt }
        let sentAt = o.sentAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            // Never picked up (e.g. the send failed silently): stop showing activity.
            if self?.awaitingPickup == true, self?.turnStart == sentAt { self?.awaitingPickup = false }
        }
        return o.id
    }

    /// Follows the session's status: working → picked up; idle or waiting → the turn is over.
    func statusChanged(_ status: SessionStatus) {
        switch status {
        case .busy: awaitingPickup = false
        case .background, .idle, .waiting, .ended: if !awaitingPickup { turnStart = nil }
        }
    }

    func markDelivered(_ id: UUID) {
        if let i = outgoing.firstIndex(where: { $0.id == id }) { outgoing[i].delivered = true }
    }

    func removeOutgoing(_ id: UUID) {
        awaitingPickup = false
        turnStart = nil
        outgoing.removeAll { $0.id == id }
    }

    private func reconcileOutgoing() {
        outgoing = TranscriptExport.reconcile(outgoing, queued: queued, blocks: blocks)
    }

    /// Loads the history before what's shown (scrolled to the top).
    func loadEarlier() {
        guard let parser, hasEarlier, !loadingEarlier, !isWindow else { return }
        loadingEarlier = true
        queue.async { [weak self] in
            parser.loadEarlier()
            let snapshot = (TranscriptBlock.group(parser.items), parser.results, parser.hasEarlier)
            DispatchQueue.main.async {
                guard let self else { return }
                self.blocks = snapshot.0
                self.results = snapshot.1
                self.hasEarlier = snapshot.2
                self.loadingEarlier = false
            }
        }
    }

    /// Takes the conversation back to before one of your messages, once Claude Code has.
    func rewind(to uuid: String) {
        guard let parser else { return }
        queue.async { parser.rewind(to: uuid) }
        poll(force: true)
    }

    private func poll(force: Bool) {
        guard let parser else { return }
        queue.async { [weak self] in
            let changed = parser.refresh()
            guard changed || force else { return }
            let snapshot = (TranscriptBlock.group(parser.items), parser.results, parser.pendingTool, parser.queued, parser.hasEarlier, parser.pullBacks)
            DispatchQueue.main.async {
                guard let self else { return }
                self.blocks = snapshot.0
                self.results = snapshot.1
                self.pendingTool = snapshot.2
                self.queued = snapshot.3
                self.hasEarlier = snapshot.4
                self.pullBacks = snapshot.5
                self.loaded = true
                self.reconcileOutgoing()
            }
        }
    }
}

struct SessionDetailView: View {
    @Environment(SessionStore.self) private var store
    let session: Session
    @State private var model = TranscriptModel()
    @State private var attachments: [Attachment] = []
    @State private var error: String?
    /// The Tasks panel floats over the coordinator's conversation; when there's room, the
    /// conversation keeps clear of it so lines Deck types (fleet updates, receipts) aren't hidden.
    @AppStorage("taskBoardExpanded") private var boardExpanded = true
    @State private var conversationWidth: CGFloat = 0
    /// Only as much as keeps the centered column clear of the panel (340 wide, 20 from the edge,
    /// plus a 12pt gap), so wide windows keep the column centered with no extra gutter.
    private var boardInset: CGFloat {
        guard session.sessionId == store.coordinatorId, boardExpanded, conversationWidth >= 860 else { return 0 }
        let columnHalf = ColumnTextView.maxColumn / 2 + 28
        // The column, centered in (width - inset), must end before the panel's left edge (width - 372).
        return min(360, max(0, 2 * (columnHalf + 372) - conversationWidth))
    }

    var body: some View {
        VStack(spacing: 0) {
            SessionWorkBar(session: session)
            if store.detailTab == .activity {
                ActivityPane(session: session)
            } else {
                if model.isWindow { EarlierPartBar { store.focus = nil } }
                conversation
            }
        }
        // Opened from search at a moment, or back to the latest part.
        .onChange(of: store.focus) { _, focus in
            guard focus == nil ? model.isWindow : focus?.sessionId == session.sessionId else { return }
            model.stop()
            model = TranscriptModel()
            model.start(url: transcript, focus: focus)
            if focus?.offset == nil, focus != nil { store.focus = nil }
        }
        .navigationTitle(store.iconTitle(session))
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .onAppear {
            model.start(url: transcript, focus: store.focus?.sessionId == session.sessionId ? store.focus : nil)
            // Pointing at a reply is done once; switching back later returns to where you were.
            if store.focus?.sessionId == session.sessionId, store.focus?.offset == nil { store.focus = nil }
            if session.isLive && session.canDrive && !session.isDeckRun { Task { await Ghostty.prewarm(session) } }
        }
        .onDisappear { model.stop() }
        .alert(session.isDeckRun ? "Couldn't do that" : "Couldn't reach the terminal", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            TranscriptView(model: model, placeKey: session.sessionId, cwd: session.cwd, status: session.status, statusSince: session.statusSince,
                           onStop: drivable ? { store.interrupt(session) } : nil,
                           onBackground: drivable ? { store.background(session) } : nil,
                           // A session Deck runs sent what's queued to Claude Code already.
                           onRemoveQueued: drivable && !session.isDeckRun ? { store.removeQueued($0, in: session, model: model) } : nil,
                           background: session.background,
                           onStopTask: session.isLive ? { store.stopTask($0, in: session) } : nil,
                           live: liveReply, held: session.isDeckRun ? store.held(session) : nil,
                           policyAllowed: store.policyAllowed,
                           deckTasks: session.deckTasks,
                           onStopDeckTask: session.isLive ? { id in
                               if let t = session.deckTasks.first(where: { $0.id == id }) { store.stopDeckTask(t, in: session) }
                           } : nil)
                .padding(.trailing, boardInset)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { conversationWidth = $0 }
                // A prompt waiting for you takes its own space under the conversation, rather than being
                // drawn over its last lines; the transcript gets shorter and stays on its last message.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if let ask = TerminalHub.shared.asks.first(where: { $0.sessionId == session.sessionId }) {
                            TerminalAskCard(ask: ask)
                                .id(ask.id)
                                .padding(.horizontal, 20).padding(.bottom, 12)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if session.status == .waiting && !store.isAnswered(session), let ask = deckRunAsk, ask.kind != .tool {
                            DeckRunPromptCard(session: session, ask: ask)
                                .id(ask.requestId)
                                .padding(.horizontal, 20).padding(.bottom, 12)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if session.status == .waiting && !store.isAnswered(session) {
                            PendingCard(session: session,
                                        tool: session.pendingTool.map { ($0.name, $0.summary) },
                                        diff: session.pendingTool?.diff,
                                        perform: act, respond: { store.respond(session, key: $0) })
                                .padding(.horizontal, 20).padding(.bottom, 12)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if session.sessionId == store.coordinatorId {
                        TaskBoardPanel(coordinator: session)
                            .padding(.top, 12).padding(.trailing, 20)
                    }
                }
            if session.isDeckRun, session.isLive, TerminalHub.shared.open.contains(session.sessionId),
               let terminal = TerminalHub.shared.terminals[session.sessionId] {
                TerminalDrawer(session: session, terminal: terminal)
            }
            if session.isBackground && !session.canDrive {
                BackgroundBar(session: session)
            } else if session.isLive {
                Composer(session: session, model: model, attachments: $attachments, onError: { error = $0 })
            } else {
                EndedBar(session: session)
            }
        }
        .animation(.snappy, value: session.status)
        .onChange(of: session.status) { model.statusChanged(session.status) }
        // A new session's file (or a fork's own) appears once you send it something: follow it.
        .onChange(of: session.transcriptURL) {
            guard !model.isWindow else { return }
            model.stop()
            model = TranscriptModel()
            model.start(url: transcript)
        }
        .background(Theme.surface)
        .modifier(AttachmentDrop(attachments: $attachments, enabled: drivable))
    }

    /// Running and reachable through a terminal (or Deck's own connection): a background session isn't.
    private var drivable: Bool { session.isLive && session.canDrive }

    /// A session Deck runs: the prompt waiting for you, as Claude Code sent it.
    private var deckRunAsk: PermissionAsk? {
        session.isDeckRun ? store.deckRuns.run(for: session.sessionId)?.state.asks.first : nil
    }

    /// Claude's reply as it streams in (a session Deck runs), until the transcript has it.
    private var liveReply: String? {
        guard session.isDeckRun, let run = store.deckRuns.run(for: session.sessionId) else { return nil }
        _ = run.liveRevision
        return run.state.live.visible(transcript: model.recentAssistantTexts)
    }

    /// The session's conversation; for a fork without one yet, the one it copied.
    private var transcript: URL? { session.transcriptURL ?? store.forkedFrom[session.sessionId] }

    private var subtitle: String {
        let status = store.restarting?.session.id == session.id ? "Restarting…"
            : store.ending.contains(session.sessionId) ? "Ending…"
            : session.status == .waiting ? "Waiting for \(session.waitingFor ?? "you")" : session.status.label
        let remote = session.isLive && store.isRemote(session) ? " · Remote Control" : ""
        let mode = PermissionMode(claudeCode: session.permissionMode).map { " · \($0.label)" } ?? ""
        let kind = session.isBackground ? " · Background" : session.isDeckRun ? " · In Deck\(session.isLive ? mode : "")" : ""
        return "\(status)\(kind)\(remote) · \(Theme.shortPath(session.cwd))"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if drivable {
                RemoteControlToggle(session: session)
            }
            if drivable && session.isDeckRun {
                ModeMenu(session: session)
                Button { store.toggleTerminal(session) } label: {
                    Label("Terminal", systemImage: "apple.terminal")
                }
                .keyboardShortcut("`", modifiers: .control)
                .help("Your shell in this session's folder (⌃`). Start a message with ! to run it there.")
            }
            // Resuming a background session would start a copy of it.
            if !session.isLive && !session.isBackground {
                Button {
                    if session.isDeckRun { store.resumeInDeck(session) } else { act { try await Ghostty.resume(session) } }
                } label: {
                    Label(session.isDeckRun ? "Resume in Deck" : "Resume in Ghostty", systemImage: "play.fill")
                }
                .help(session.isDeckRun ? "Pick this conversation up again, running in Deck" : "Open a Ghostty window running claude --resume")
            }
            Menu {
                if !session.isBackground {
                    Button("Rename…") { store.renameTarget = session }
                    Button("Fork…") { store.forkTarget = session }
                        .help("Start a new session with a copy of this conversation; this one carries on unchanged")
                }
                Button(store.icon(session) == nil ? "Set Icon…" : "Change Icon…") { store.iconTarget = session }
                    .help("An emoji next to its name, so you can spot it in the sidebar, dock and notifications")
                if !session.isLive && !session.isBackground {
                    Button(session.isDeckRun ? "Resume in Ghostty" : "Resume in Deck") {
                        if session.isDeckRun { store.resumeInGhostty(session) } else { store.resumeInDeck(session) }
                    }
                }
                if session.isLive && !session.isBackground {
                    Button("Restart Session") { store.restart(session) }
                        .disabled(session.status != .idle || store.restarting != nil)
                        .help("Quit and resume Claude here so new skills, MCP servers and settings load")
                    Button("End Session") { store.requestEnd(session) }
                        .disabled(store.ending.contains(session.sessionId))
                        .help(session.isDeckRun ? "Quit Claude (you can resume it later)" : "Quit Claude and close its terminal (you can resume it later)")
                    if session.isDeckRun {
                        Button("Move to Ghostty") { store.moveToGhostty(session) }
                            .disabled(session.status != .idle)
                            .help("End it here and resume it in a Ghostty window, for the terminal's own features")
                    } else {
                        Button("Move into Deck") { store.moveIntoDeck(session) }
                            .disabled(session.status != .idle)
                            .help("End it in its terminal and resume it in Deck, where replies stream in as Claude writes")
                    }
                    Menu("CI & Deploy") { CIMenuItems(session: session) }
                }
                Divider()
                Button("Copy Transcript") { copy(model.markdown(title: session.displayTitle)) }
                Button("Copy Session ID") { copy(session.sessionId) }
                if !session.isBackground {
                    Button("Copy Resume Command") {
                        copy("cd \(Safety.shellQuote(session.cwd)) && claude --resume \(Safety.shellQuote(session.sessionId))")
                    }
                }
                Divider()
                Button("Show Project in Finder") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.cwd)
                }
                if let url = session.transcriptURL {
                    Button("Show Transcript in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    private func act(_ op: @escaping () async throws -> Void) {
        Task {
            do { try await op() } catch { self.error = error.localizedDescription }
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

/// Floating card shown while Claude is blocked on you.
private struct PendingCard: View {
    let session: Session
    let tool: (name: String, summary: String)?
    /// For file edits: what will change.
    var diff: [DiffLine]? = nil
    let perform: (@escaping () async throws -> Void) -> Void
    let respond: (String) -> Void

    private var isPermission: Bool { Theme.isPermission(session) }

    private func size(of text: String) -> String {
        let lines = text.components(separatedBy: "\n").count
        return lines > 1 ? "\(lines) lines · \(text.count) chars" : "\(text.count) chars"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                StatusIcon(status: .waiting, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.isBackground && !session.canDrive
                         ? (isPermission ? "A background session wants to run a tool" : "A background session is waiting for you")
                         : (isPermission ? "Claude wants to run a tool" : "Claude is waiting for you"))
                        .font(.headline)
                    Text((session.waitingFor ?? "input").capitalizedFirst)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if session.canDrive && !session.isDeckRun {
                    OpenTerminalButton(session: session)
                        .buttonStyle(.deck(.link))
                }
            }

            if isPermission, let tool {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: ToolStyle.symbol(tool.name))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(ToolStyle.displayName(tool.name)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            // Size up front, so nothing long can hide below the fold.
                            if let diff {
                                let stats = LineDiff.stats(diff)
                                Text("+\(stats.added)").font(.caption2.monospacedDigit()).foregroundStyle(Theme.success)
                                Text("−\(stats.removed)").font(.caption2.monospacedDigit()).foregroundStyle(Theme.danger)
                            } else {
                                Text(size(of: tool.summary)).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        if let diff {
                            Text(Theme.shortPath(tool.summary))
                                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                            DiffView(lines: diff).frame(maxHeight: 220).fixedSize(horizontal: false, vertical: true)
                        } else {
                            ScrollView {
                                Text(tool.summary)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 180)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous).fill(Color.primary.opacity(0.05)))
            } else if isPermission {
                Label("Deck can't see what this prompt is asking. Check it in the terminal, or set up approval details from the sidebar.",
                      systemImage: "eye.slash")
                    .font(.callout).foregroundStyle(.secondary)
            }

            ApprovalButtons(session: session, size: .large)
            if session.isDeckRun && isPermission { DenyWithReason(session: session) }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(Theme.waiting.opacity(0.45), lineWidth: 1)
        }
        .frame(maxWidth: 760)
    }

}

/// In place of the message box for a background session: it has no terminal to type into until
/// you open it (`claude attach`). Stop and Remove run `claude stop` / `claude rm`.
private struct BackgroundBar: View {
    @Environment(SessionStore.self) private var store
    let session: Session

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.stars").foregroundStyle(.secondary)
            Text(session.isLive ? "Background session: open it to answer its prompts or type to it."
                 : "This background session has exited\(session.agentState.map { " (\($0.label.lowercased()))" } ?? ""). Its conversation is read-only.")
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            let busy = store.backgroundBusy.contains(session.sessionId)
            Button("Remove…") { store.removeTarget = session }
                .buttonStyle(.deck(.secondary))
                .disabled(session.jobId == nil || busy)
                .help("Take it off the list (claude rm); asks first")
            if session.isLive {
                Button("Stop") { store.stopBackground(session) }
                    .buttonStyle(.deck(.secondary))
                    .disabled(session.jobId == nil || busy)
                    .help("Stop it (claude stop); its conversation is kept")
                BackgroundOpenButton(session: session)
                    .buttonStyle(.deck(.primary))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct EndedBar: View {
    @Environment(SessionStore.self) private var store
    let session: Session

    var body: some View {
        HStack {
            Image(systemName: "moon.zzz").foregroundStyle(.secondary)
            Text("This session has ended.").foregroundStyle(.secondary)
            Spacer()
            // Where it ran is the default; the other is always there.
            if session.isDeckRun {
                Button("Resume in Ghostty") { store.resumeInGhostty(session) }.buttonStyle(.deck(.secondary))
                Button("Resume in Deck") { store.resumeInDeck(session) }.buttonStyle(.deck(.primary))
            } else {
                Button("Resume in Deck") { store.resumeInDeck(session) }.buttonStyle(.deck(.secondary))
                Button("Resume in Ghostty") { store.resumeInGhostty(session) }.buttonStyle(.deck(.primary))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// A line diff: removed lines on red, added on green, with +/− gutters.
struct DiffView: View {
    let lines: [DiffLine]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 6) {
                        Text(mark(line.kind)).foregroundStyle(.secondary).frame(width: 10)
                        Text(line.text.isEmpty ? " " : line.text)
                            .foregroundStyle(line.kind == .context ? .secondary : line.kind == .gap ? .tertiary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(fill(line.kind))
                }
            }
            .textSelection(.enabled)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
    }

    private func mark(_ k: DiffLine.Kind) -> String {
        switch k { case .added: "+"; case .removed: "−"; default: " " }
    }

    private func fill(_ k: DiffLine.Kind) -> Color {
        switch k {
        case .added: Theme.success.opacity(0.16)
        case .removed: Theme.danger.opacity(0.13)
        default: .clear
        }
    }
}

/// Above a transcript opened at an older message: says so, and goes back to the live end.
private struct EarlierPartBar: View {
    let backToLatest: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.accent)
            Text("Showing an earlier part of this session").font(.callout)
            Spacer()
            Button("Back to Latest", action: backToLatest)
                .buttonStyle(.deck(.secondary, size: .small))
                .help("Show the end of the conversation, live")
        }
        .padding(.horizontal, 16)
        .frame(height: 36)
        .background(Theme.accent.opacity(0.06))
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Remote Control as one switch: on, you can drive the session from the Claude app or claude.ai.
struct RemoteControlToggle: View {
    @Environment(SessionStore.self) private var store
    let session: Session

    var body: some View {
        let on = store.isRemote(session)
        // A toolbar hides a toggle's own label, so the name sits beside the switch.
        HStack(spacing: 6) {
            Label("Remote Control", systemImage: "iphone.radiowaves.left.and.right")
                .labelStyle(.titleAndIcon)
                .font(.callout)
                .foregroundStyle(on ? Theme.accent : .secondary)
            Toggle("Remote Control", isOn: Binding(get: { on }, set: { store.setRemote(session, on: $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Theme.accent)
        }
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { store.setRemote(session, on: !on) }
        .pointingHand()
        .disabled(store.remoteSwitching[session.sessionId] != nil)
        .help(on ? "Remote Control is on: drive this session from the Claude app or claude.ai. Turn off to disconnect."
                 : "Turn on to drive this session from the Claude app on your phone or claude.ai. It keeps running on this Mac.")
        .contextMenu {
            if let url = session.remoteURL {
                Button("Open on claude.ai") { NSWorkspace.shared.open(url) }
                Button("Copy Link") { Clipboard.copy(url.absoluteString) }
            }
        }
    }
}
