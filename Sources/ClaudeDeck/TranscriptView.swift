import AppKit
import SwiftUI

/// The conversation, rendered into one native text view so you can select and copy across
/// every message (⌘A, drag, ⌘C, right-click → Copy). SwiftUI can only select within a single
/// view, so a SwiftUI list of messages can't do that.
struct TranscriptView: View {
    let model: TranscriptModel
    /// The session, for remembering where you were reading.
    var placeKey: String? = nil
    let cwd: String
    let status: SessionStatus
    let statusSince: Date?
    /// Stops the current step (shown as a Stop button while Claude works).
    var onStop: (() -> Void)? = nil
    var onBackground: (() -> Void)? = nil
    var onRemoveQueued: ((String) -> Void)? = nil
    /// Commands Claude left running in the background, and how to stop one.
    var background: [BackgroundTask] = []
    var onStopTask: ((BackgroundTask) -> Void)? = nil
    /// Claude's reply as it streams in (a session Deck runs), until the transcript has it.
    var live: String? = nil
    /// Messages Deck is holding until Claude's turn ends (a session Deck runs), shown as queued.
    var held: [String]? = nil
    /// Tool calls one of Deck's policies allowed without asking: call id → policy name.
    var policyAllowed: [String: String] = [:]
    /// A session Deck runs: its tasks in (or done in) the background, for their tool cards, and their Stop.
    var deckTasks: [DeckTask] = []
    var onStopDeckTask: ((String) -> Void)? = nil
    /// Whether you've scrolled up from the latest message, and the way back down.
    @State private var scroller = TranscriptScroller()

    /// The last tool call, if it has no result yet. Older unresolved calls were interrupted.
    private var openTool: ToolCall? {
        guard case .tools(let calls)? = model.blocks.last, let last = calls.last,
              model.results[last.id] == nil else { return nil }
        return last
    }

    /// A message you just sent that Claude hasn't picked up yet: show activity right away,
    /// and keep it on continuously until Claude reports it's working (no gap, no flicker).
    private var sending: Bool { status != .busy && status != .waiting && model.awaitingPickup }

    /// What the row above the message box shows: Claude's turn, and what's running in the background.
    private var row: InputRow {
        InputRow(status: status, sending: sending, processes: !background.isEmpty, tasks: !inBackground.isEmpty)
    }

    /// A session Deck runs: its commands and agents running in the background now.
    private var inBackground: [DeckTask] { deckTasks.filter(\.inBackground) }

    var body: some View {
        TranscriptTextView(content: TranscriptContent(
            blocks: model.blocks, results: model.results, queued: held ?? model.queued, outgoing: model.outgoing,
            cwd: cwd, status: status,
            openToolId: status == .busy || status == .waiting ? openTool?.id : nil,
            loaded: model.loaded, focus: model.focusText, hasEarlier: model.hasEarlier,
            live: live, policyAllowed: policyAllowed, queuedImages: model.queuedImages,
            tasks: Dictionary(deckTasks.compactMap { t in t.toolUseId.map { ($0, t) } }, uniquingKeysWith: { $1 }),
            sends: model.sends),
                           placeKey: placeKey, onReachTop: { model.loadEarlier() }, onRemoveQueued: onRemoveQueued,
                           onStopTask: onStopDeckTask, scroller: scroller)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            // Over the transcript's own area, which ends above the Thinking/Stop row (below) and any
            // prompt card (the session's inset): it never sits on the row, a card or the message box.
            // Only shown when you're scrolled up, so the last message isn't in view to be covered.
            .overlay(alignment: .bottom) {
                if scroller.away {
                    GoToBottomButton { scroller.goToBottom() }
                        .padding(.bottom, 12)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.15), value: scroller.away)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The row's space is always reserved, so the transcript never jumps when it appears;
                // its contents fade in and out. Lined up with the reading column, under the last message.
                let row = self.row
                HStack(spacing: 8) {
                    if row.processes {
                        BackgroundTasksPill(tasks: background, since: statusSince, onStop: onStopTask)
                    } else if row.turn {
                        WorkingRow(tool: status == .busy ? openTool : nil, since: model.turnStart ?? statusSince,
                                   sending: sending)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.primary.opacity(0.05)))
                    }
                    if let onStop, row.turn {
                        // Present from the start (no second pop-in), usable once Claude is working.
                        Button(action: onStop) {
                            Label("Stop", systemImage: "stop.fill")
                        }
                        .buttonStyle(.deck(.secondary, size: .small))
                        .keyboardShortcut(".", modifiers: .command)
                        .disabled(status != .busy)
                        .help("Stop Claude's current step (⌘.)")
                    }
                    if let onBackground, row.turn {
                        Button(action: onBackground) {
                            Label("Background", systemImage: "arrow.down.right.square")
                        }
                        .buttonStyle(.deck(.secondary, size: .small))
                        .keyboardShortcut("b", modifiers: .control)
                        .disabled(status != .busy)
                        .help("Move the running command or agent to the background, so Claude can carry on (⌃B)")
                    }
                    if row.tasks {
                        DeckBackgroundPill(tasks: inBackground, onStop: { onStopDeckTask?($0.id) })
                    }
                    Spacer()
                }
                .frame(height: 30)
                .frame(maxWidth: ColumnTextView.maxColumn)
                .padding(.horizontal, 28)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .opacity(row.active ? 1 : 0)
                .allowsHitTesting(row.active)
                .animation(.easeInOut(duration: 0.2), value: row.active)
                .animation(.easeInOut(duration: 0.2), value: status)
            }
    }
}

// MARK: - AppKit text view

struct TranscriptTextView: NSViewRepresentable {
    let content: TranscriptContent
    var placeKey: String? = nil
    var onReachTop: (() -> Void)? = nil
    var onRemoveQueued: ((String) -> Void)? = nil
    var onStopTask: ((String) -> Void)? = nil
    var scroller: TranscriptScroller? = nil
    @Environment(SessionStore.self) private var store

    func makeCoordinator() -> Coordinator {
        Coordinator(openURL: { NSWorkspace.shared.open($0) }, openFile: { [store] in store.viewing = ViewedFile(url: $0) })
    }

    func makeNSView(context: Context) -> NSScrollView {
        if let scroller {
            scroller.controller = context.coordinator
            // Reported while SwiftUI is updating this view (from render): set on the next pass, from
            // the controller's state then, so a change that's been undone since can't stick.
            let coordinator = context.coordinator
            coordinator.onAwayChange = { [weak scroller, weak coordinator] _ in
                DispatchQueue.main.async {
                    guard let scroller, let coordinator, scroller.away != coordinator.away else { return }
                    scroller.away = coordinator.away
                }
            }
        }
        return context.coordinator.makeScrollView()
    }

    /// Take exactly the space offered. Without this SwiftUI sizes the view to the text's width,
    /// which widened the whole session column past the window.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 400)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        var content = content
        content.sentHandoffs = store.sentHandoffs
        content.running = Handoff.running(store.live)
        context.coordinator.content = content
        context.coordinator.onHandoff = { [store] h, edit in edit ? store.editHandoff(h) : store.sendHandoff(h) }
        context.coordinator.placeKey = placeKey
        context.coordinator.onReachTop = onReachTop
        context.coordinator.onRemoveQueued = onRemoveQueued
        context.coordinator.onStopTask = onStopTask
        context.coordinator.render(force: false)
    }

    final class Coordinator: TranscriptTextController {}
}

/// Links the transcript's text view to SwiftUI: whether the latest message is out of view, and
/// going back to it.
@Observable
final class TranscriptScroller {
    var away = false
    @ObservationIgnored weak var controller: TranscriptTextController?

    func goToBottom() {
        controller?.goToBottom()
        away = false
    }
}

/// The round "↓" over the bottom of the conversation while you're scrolled up: back to the
/// latest message, following new ones again.
struct GoToBottomButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(.regularMaterial))
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.1)))
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.deckPlain)
        .help("Go to the latest message")
        .accessibilityLabel("Go to bottom")
    }
}

/// Shown while Claude is busy. The transcript only gets complete messages, so this
/// fills the gap while Claude thinks or writes.
/// What Claude left running in the background, how long for, and a way to stop it. A server
/// (bin/dev, npm run dev…) is shown quietly: it's meant to keep running.
struct BackgroundTasksPill: View {
    let tasks: [BackgroundTask]
    /// When the session started running in the background, if the tasks themselves aren't known.
    let since: Date?
    let onStop: ((BackgroundTask) -> Void)?
    @State private var confirm: [BackgroundTask] = []
    @State private var pulse = false

    private var onlyServers: Bool { !tasks.isEmpty && tasks.allSatisfy(\.isServer) }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                if onlyServers {
                    Image(systemName: "server.rack")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.idle)
                } else {
                    Image(systemName: "sparkle")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .scaleEffect(pulse ? 1.15 : 0.8)
                        .opacity(pulse ? 1 : 0.6)
                        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
                }
                label
                if let start = tasks.first?.started ?? since {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(Format.elapsed(since: start, now: ctx.date))
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
            .help(tasks.map(\.command).joined(separator: "\n"))
            if let onStop, !tasks.isEmpty {
                // One task: confirm it. Several: the dialog asks which (that choice is the confirmation).
                Button { confirm = tasks } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(.deck(.secondary, size: .small))
                    .help(tasks.count == 1 ? "Stop \(tasks[0].command)" : "Stop a background task")
                    .confirmationDialog(confirm.count == 1 ? "Stop \(confirm[0].command)?" : "Stop which background task?",
                                        isPresented: Binding(get: { !confirm.isEmpty }, set: { if !$0 { confirm = [] } })) {
                        if confirm.count == 1 {
                            Button("Stop", role: .destructive) { confirm.forEach(onStop); confirm = [] }
                        } else {
                            ForEach(confirm) { t in Button("Stop \(t.command)", role: .destructive) { onStop(t); confirm = [] } }
                            Button("Stop All \(confirm.count)", role: .destructive) { confirm.forEach(onStop); confirm = [] }
                        }
                        Button("Cancel", role: .cancel) { confirm = [] }
                    } message: {
                        Text("Ends the command and everything it started. Claude keeps running, and you can ask it to start it again.")
                    }
            }
        }
        .onAppear { pulse = true }
    }

    @ViewBuilder private var label: some View {
        if let first = tasks.first {
            HStack(spacing: 4) {
                Text(first.command)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                Text(tasks.count > 1 ? "+ \(tasks.count - 1) more" : onlyServers ? "running" : "running in background")
                    .font(.callout)
            }
            .foregroundStyle(.secondary)
        } else {
            Text("Background task running").font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct WorkingRow: View {
    let tool: ToolCall?
    let since: Date?
    /// A message is on its way and Claude hasn't picked it up yet.
    var sending = false
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.accent)
                .scaleEffect(pulse ? 1.15 : 0.8)
                .opacity(pulse ? 1 : 0.6)
                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
            Text(label).font(.callout).foregroundStyle(.secondary)
            if let since {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(elapsed(since, ctx.date))
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .onAppear { pulse = true }
    }

    private var label: String {
        if sending { return "Sending…" }
        guard let tool else { return "Thinking…" }
        return "Running \(ToolStyle.displayName(tool.name))…"
    }

    private func elapsed(_ start: Date, _ now: Date) -> String { Format.elapsed(since: start, now: now) }
}

/// "2 in background · 3m", just above the message box: a session Deck runs has commands or agents
/// running in the background (moved there with ⌃B, or started there), busy or idle. A click opens
/// the list, each with how long it has run and Stop. A button with a popover, not a menu: a menu's
/// label is drawn as one icon and one line of text, which left out the time and the capsule.
struct DeckBackgroundPill: View {
    let tasks: [DeckTask]
    let onStop: (DeckTask) -> Void
    @State private var open = false

    static func title(_ tasks: [DeckTask]) -> String {
        if tasks.count == 1 { return tasks[0].kind == .agent ? "1 agent in background" : "1 in background" }
        return "\(tasks.count) in background"
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.right.square").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                Text(Self.title(tasks)).font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
                if let oldest = tasks.map(\.started).min() {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("· " + Format.elapsed(since: oldest, now: ctx.date))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                }
                Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Theme.accent.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.deckPlain)
        .fixedSize()
        .help(tasks.map(BackgroundTaskList.name).joined(separator: "\n"))
        .popover(isPresented: $open, arrowEdge: .top) {
            BackgroundTaskList(tasks: tasks, onStop: { task in
                onStop(task)
                if tasks.count == 1 { open = false }
            })
        }
    }
}

/// Each task in the background, how long it has run, and its Stop.
struct BackgroundTaskList: View {
    let tasks: [DeckTask]
    let onStop: (DeckTask) -> Void

    static func name(_ task: DeckTask) -> String {
        let what = task.description.isEmpty ? (task.kind == .agent ? "Agent" : "Command") : task.description
        return task.kind == .agent ? "Agent: \(what)" : what
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Running in the background").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tasks) { task in
                        HStack(spacing: 8) {
                            Image(systemName: task.kind == .agent ? "person.crop.circle" : "terminal")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(Self.name(task)).font(.callout).lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: 280, alignment: .leading)
                            Text(Format.elapsed(since: task.started, now: ctx.date))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                            Spacer(minLength: 8)
                            Button { onStop(task) } label: { Label("Stop", systemImage: "stop.fill") }
                                .buttonStyle(.deck(.secondary, size: .small))
                                .help(task.kind == .agent ? "Stop this agent and what it started" : "Stop this command")
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 300)
    }
}
