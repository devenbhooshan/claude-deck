import SwiftUI

struct ContentView: View {
    @Environment(SessionStore.self) private var store
    @Environment(ToolboxStore.self) private var toolbox
    @State private var newName = ""
    @State private var confirmHook = false
    @AppStorage(SessionNav.recentExpandedKey) private var recentExpanded = false

    private var waiting: [Session] { store.live.filter { $0.status == .waiting } }

    var body: some View {
        Group {
            // The office is the whole window, with no sidebar; everything else is the list view.
            if store.showsOffice {
                OfficeView(setupHook: store.hookInstalled ? nil : { confirmHook = true }) { rowMenu($0) }
            } else {
                NavigationSplitView { sidebar } detail: { detail }
            }
        }
        .tint(Theme.accent)
        .overlay(alignment: .top) { switcherOverlay }
        .overlay { historyOverlay }
        .overlay { if let a = store.previewing { AttachmentPreviewOverlay(attachment: a).transition(.opacity) } }
        .animation(.easeOut(duration: 0.12), value: store.previewing?.id)
        .animation(.easeOut(duration: 0.12), value: store.showSwitcher)
        .animation(.easeOut(duration: 0.15), value: store.showHistory)
        .modifier(Dialogs(newName: $newName))
        .modifier(DeployCommandDialog())
        // Sheets hang off the window, not the sidebar, so they open in the office too.
        .modifier(AppSheets(confirmHook: $confirmHook))
        // The "/" menu's commands and skills follow the selected session's project.
        .onChange(of: store.selectedId, initial: true) {
            toolbox.focus(cwd: store.session(store.selectedId)?.cwd)
            store.previewing = nil
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let s = store.session(store.selectedId) {
            SessionDetailView(session: s).id(s.id)
        } else if store.selectedId == SessionStore.inboxId {
            InboxView()
        } else if store.selectedId == SessionStore.commsId {
            CommsView()
        } else if let id = store.selectedId, id.hasPrefix("routine:"), store.routines.routine(String(id.dropFirst(8))) != nil {
            RoutineDetailView(routineId: String(id.dropFirst(8))).id(id)
        } else {
            // A session that's still starting, or one that's gone.
            Text("Nothing to show here").foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sidebar: some View {
        @Bindable var store = store
        // Selection is drawn by Deck, not the system list: the system highlight switches from the
        // accent colour to grey when focus moves to the message box, which made the row flicker.
        // The usage strip sits below the list, not over it, so the last rows never draw under it.
        return VStack(spacing: 0) {
            List {
                Section {
                    CoordinationRow(title: "Office", systemImage: "building.2", count: nil, tint: nil,
                                    help: "Every running session at its desk: who's working, idle or needs you (⇧⌘O)")
                        .modifier(SelectableRow(id: SessionStore.officeId))
                    CoordinationRow(title: "Needs You", systemImage: "tray.full", count: store.inbox.filter(\.needsAction).count, tint: Theme.waiting,
                                    help: "Prompts, questions, errors and messages drafted for other sessions, answered in one place, plus finished replies you haven't read (⇧⌘I)")
                        .modifier(SelectableRow(id: SessionStore.inboxId))
                    CoordinationRow(title: "Messages Between Sessions", systemImage: "bubble.left.and.bubble.right", count: nil, tint: nil,
                                    help: "Everything sessions sent each other, and you sent from Deck (⇧⌘M)")
                        .modifier(SelectableRow(id: SessionStore.commsId))
                }
                // The coordinator in its own section, set apart; it keeps its ⌘ number.
                if let c = store.coordinator, let i = store.live.firstIndex(of: c) {
                    Section {
                        sessionRow(c, number: i + 1)
                            .modifier(SelectableRow(id: c.id))
                            .contextMenu { rowMenu(c) }
                    } header: {
                        HStack {
                            SectionHeader(title: "Coordinator", count: nil, tint: nil)
                            Spacer()
                            let on = store.focusOnCoordinator
                            Button { store.focusOnCoordinator.toggle() } label: {
                                Label(on ? "Others Muted" : "Mute Others", systemImage: on ? "bell.slash.fill" : "bell.slash")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Capsule().fill(on ? Theme.accent.opacity(0.18) : Color.primary.opacity(0.06)))
                                    .foregroundStyle(on ? Theme.accent : .secondary)
                            }
                            .buttonStyle(.deckBorderless)
                            .help(store.focusOnCoordinator
                                  ? "Only the coordinator counts as unread or makes a sound. Other sessions' prompts still show in the sidebar and Needs You. Click to hear from every session again."
                                  : "Hear only from the coordinator: other sessions' replies stop counting as unread, and their prompts make no banner or sound")
                        }
                    }
                }
                // One fixed list: a session keeps its place and number (⌘1–9) whatever its status.
                // Sessions waiting on you stay put and show Allow / Deny in place.
                Section {
                    if store.live.isEmpty && store.starting == nil {
                        Text("No running sessions").foregroundStyle(.tertiary).font(.callout)
                    }
                    ForEach(Array(store.live.enumerated()).filter { $0.element.sessionId != store.coordinatorId }, id: \.element.id) { i, s in
                        sessionRow(s, number: i + 1)
                        .modifier(SelectableRow(id: s.id))
                        .contextMenu { rowMenu(s) }
                    }
                    if let start = store.starting {
                        StartingRow(start: start)
                    }
                } header: {
                    HStack(spacing: 6) {
                        SectionHeader(title: "Running", count: store.live.count, tint: nil)
                        if store.focusOnCoordinator && store.coordinator != nil {
                            Text("muted")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                                .foregroundStyle(.secondary)
                                .help("You're only hearing from the coordinator")
                        }
                        if !waiting.isEmpty {
                            Text("\(waiting.count) need\(waiting.count == 1 ? "s" : "") you")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Theme.waiting.opacity(0.18)))
                                .foregroundStyle(Theme.waiting)
                        }
                    }
                }
                // Background sessions that have exited: how their job went, and their conversation.
                if !store.backgroundEnded.isEmpty {
                    Section {
                        ForEach(store.backgroundEnded) { s in
                            SessionRow(session: s).modifier(SelectableRow(id: s.id)).contextMenu { rowMenu(s) }
                        }
                    } header: {
                        SectionHeader(title: "Background", count: nil, tint: nil)
                    }
                }
                // Closed sessions, folded into one row by default: click the header to open the list.
                if !store.recent.isEmpty {
                    Section {
                        ForEach(SessionNav.shownRecent(store.recent, expanded: recentExpanded, selected: store.selectedId)) { s in
                            SessionRow(session: s).modifier(SelectableRow(id: s.id)).contextMenu { rowMenu(s) }
                        }
                    } header: {
                        Button { withAnimation(.snappy) { recentExpanded.toggle() } } label: {
                            HStack(spacing: 6) {
                                SectionHeader(title: "Recent", count: store.recent.count, tint: nil)
                                Image(systemName: recentExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.deckPlain)
                        .help(recentExpanded ? "Hide closed sessions" : "Show sessions closed in the last 7 days")
                    }
                }
                if !store.routines.routines.isEmpty {
                    Section {
                        ForEach(store.routines.routines) { r in
                            RoutineSidebarRow(routine: r)
                                .modifier(SelectableRow(id: "routine:" + r.id))
                                .contextMenu {
                                    Button("Run Now") { store.routines.runNow(r) }
                                    Toggle("On", isOn: Binding(get: { r.enabled }, set: { store.routines.setEnabled(r, $0) }))
                                    Divider()
                                    Button("Manage Routines…") { store.showRoutines = true }
                                }
                        }
                    } header: {
                        HStack {
                            SectionHeader(title: "Routines", count: nil, tint: nil)
                            Spacer()
                            Button { store.showRoutines = true } label: { Image(systemName: "plus").font(.caption.weight(.semibold)) }
                                .buttonStyle(.deckBorderless)
                                .help("New or manage routines (⇧⌘R)")
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            VStack(spacing: 8) {
                if !store.hookInstalled {
                    HookSetupCard { confirmHook = true }
                }
                UsageStrip { store.showUsage = true }
            }
            .padding(10)
        }
        .modifier(ThemedSidebar())
        .toolbar {
            ToolbarItem {
                Button {
                    store.showSwitcher = true
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                .help("Jump to a session, search everything, or ask a question (⌘K)")
            }
            ToolbarItem {
                Button {
                    store.showHistory = true
                } label: {
                    Label("Activity History", systemImage: "clock.arrow.circlepath")
                }
                .help("Every PR, ticket and screenshot your sessions touched (⇧⌘H)")
            }
            ToolbarItem {
                Button {
                    store.showPolicies = true
                } label: {
                    Label("Policies", systemImage: "checkmark.shield")
                }
                .help("Rules checked before every tool call in every session (⇧⌘P)")
            }
            ToolbarItem {
                Button {
                    store.showRoutines = true
                } label: {
                    Label("Routines", systemImage: "alarm")
                        .overlay(alignment: .topTrailing) {
                            if store.routines.unread > 0 {
                                Circle().fill(Theme.accent).frame(width: 7, height: 7).offset(x: 3, y: -2)
                            }
                        }
                }
                .help(store.routines.unread > 0
                      ? "Routines: \(store.routines.unread) new \(store.routines.unread == 1 ? "run" : "runs") (⇧⌘R)"
                      : "Prompts Claude runs on a schedule on this Mac (⇧⌘R)")
            }
            ToolbarItem {
                Button {
                    store.showNewSession = true
                } label: {
                    Label("New Session", systemImage: "plus")
                }
                .help("Start Claude in a folder (⌘N)")
            }
        }
        .navigationSplitViewColumnWidth(min: 260, ideal: 360, max: 480)
    }

    @ViewBuilder
    private var historyOverlay: some View {
        if store.showHistory {
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                        .onTapGesture { store.showHistory = false }
                    HistoryPanel()
                        .frame(width: min(980, geo.size.width - 60), height: max(320, geo.size.height - 70))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var switcherOverlay: some View {
        if store.showSwitcher {
            ZStack(alignment: .top) {
                Color.black.opacity(0.08).ignoresSafeArea()
                    .onTapGesture { store.showSwitcher = false }
                CommandPalette().padding(.top, 60)
            }
            .transition(.opacity)
        }
    }
}

/// The rename prompt and error alert.
/// The window's sheets and the hook setup question.
private struct AppSheets: ViewModifier {
    @Environment(SessionStore.self) private var store
    @Binding var confirmHook: Bool

    func body(content: Content) -> some View {
        @Bindable var store = store
        return content
        .sheet(isPresented: $store.showNewSession) { NewSessionSheet() }
        .sheet(item: $store.forkTarget) { NewSessionSheet(forking: $0) }
        .sheet(item: $store.startDraft) { StartDraftSheet(draft: $0) }
        .sheet(isPresented: $store.showUsage) { UsageSheet() }
        .sheet(item: $store.commandPanel) { CommandPanelSheet(target: $0) }
        .sheet(isPresented: $store.showPolicies) { PoliciesSheet() }
        .sheet(isPresented: $store.showRoutines) { RoutinesSheet() }
        .sheet(item: Binding(get: { SnippetStore.shared.sheet }, set: { SnippetStore.shared.sheet = $0 })) { SnippetsSheet(target: $0) }
        .sheet(item: $store.viewing) { file in
            if FileLinks.kind(of: file.url) == .markdown { MarkdownEditor(url: file.url) } else { FileViewer(url: file.url) }
        }
        .confirmationDialog("Show what each permission prompt is asking?", isPresented: $confirmHook) {
            Button("Add Hook to ~/.claude/settings.json") { store.installHook() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deck adds a small PermissionRequest hook that saves each request (tool and command) to a file Deck reads. It never answers prompts itself. Your current settings are backed up to settings.json.claudedeck-backup first, and running sessions pick it up without a restart.")
        }
    }
}

private struct Dialogs: ViewModifier {
    @Environment(SessionStore.self) private var store
    @Binding var newName: String

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { store.modeAsk }, set: { if $0 == nil { store.modeAsk = nil } })) { ask in
                ModeAskSheet(ask: ask)
            }
            .sheet(isPresented: Binding(get: { !store.resumeOffer.isEmpty }, set: { if !$0 { store.answerResumeOffer(resume: false) } })) {
                ResumeOfferSheet()
            }
            .alert("Rename Session", isPresented: renaming) {
                TextField("Name", text: $newName)
                Button("Rename") {
                    if let s = store.renameTarget { store.rename(s, to: newName) }
                    store.renameTarget = nil
                }
                Button("Cancel", role: .cancel) { store.renameTarget = nil }
            } message: {
                Text(store.renameTarget?.isLive == true
                     ? "Sends /rename to the session, so the name also shows in Claude Code and /resume."
                     : "Saves the name to the session's transcript, so it also shows in /resume.")
            }
            .sheet(item: Binding(get: { store.iconTarget }, set: { store.iconTarget = $0 })) { s in
                SessionIconSheet(session: s)
            }
            .onChange(of: store.renameTarget?.id) {
                newName = store.renameTarget?.displayTitle ?? ""
            }
            .alert("End this session?", isPresented: confirmingEnd) {
                Button("End Session", role: .destructive) {
                    if let s = store.endTarget { store.end(s) }
                    store.endTarget = nil
                }
                Button("Cancel", role: .cancel) { store.endTarget = nil }
            } message: {
                Text(store.endTarget?.status == .waiting
                     ? "Claude is waiting on a prompt. Ending dismisses it, quits Claude and closes its terminal. You can resume it later."
                     : store.endTarget?.status == .background
                     ? "A background task Claude started is still running. Ending stops it, quits Claude and closes its terminal. You can resume the session later."
                     : "Claude is still working. Ending stops this step, quits Claude and closes its terminal. You can resume it later.")
            }
            .alert(closeBusyTitle, isPresented: confirmingClose) {
                if let (h, plan) = store.closeRequest {
                    Button(plan.ready.isEmpty ? "End Anyway" : "End All \(plan.ready.count + plan.busy.count) Anyway",
                           role: .destructive) {
                        store.closeRequest = nil
                        store.close(h, plan.ready + plan.busy)
                    }
                    if !plan.ready.isEmpty {
                        Button("Close Only " + plan.ready.map(\.displayTitle).joined(separator: ", ")) {
                            store.closeRequest = nil
                            store.close(h, plan.ready)
                        }
                    }
                }
                Button("Cancel", role: .cancel) { store.closeRequest = nil }
            } message: {
                Text((store.closeRequest?.plan.busy ?? []).map { "\($0.displayTitle) is \(ClosePlan.doing($0))." }
                    .joined(separator: "\n")
                    + "\nEnding cuts that short, quits Claude and closes its terminal. You can resume it later.")
            }
            .alert("Remove this background session?", isPresented: confirmingRemove) {
                Button("Remove", role: .destructive) {
                    if let s = store.removeTarget { store.removeBackground(s) }
                    store.removeTarget = nil
                }
                Button("Cancel", role: .cancel) { store.removeTarget = nil }
            } message: {
                Text("Runs claude rm \(store.removeTarget?.jobId ?? ""): takes \(store.removeTarget?.displayTitle ?? "it") off the list and deletes its worktree, if that's safe. Claude Code refuses if work would be lost, and says why. Its conversation is kept.")
            }
            .alert("Couldn't reach the terminal", isPresented: failed) {
                Button("OK") { store.lastError = nil }
            } message: {
                Text(store.lastError ?? "")
            }
    }

    private var confirmingRemove: Binding<Bool> {
        Binding(get: { store.removeTarget != nil }, set: { if !$0 { store.removeTarget = nil } })
    }

    private var confirmingClose: Binding<Bool> {
        Binding(get: { store.closeRequest != nil }, set: { if !$0 { store.closeRequest = nil } })
    }

    private var closeBusyTitle: String {
        let n = store.closeRequest?.plan.busy.count ?? 0
        return n == 1 ? "End a busy session?" : "End \(n) busy sessions?"
    }

    private var confirmingEnd: Binding<Bool> {
        Binding(get: { store.endTarget != nil }, set: { if !$0 { store.endTarget = nil } })
    }

    private var renaming: Binding<Bool> {
        Binding(get: { store.renameTarget != nil }, set: { if !$0 { store.renameTarget = nil } })
    }

    private var failed: Binding<Bool> {
        Binding(get: { store.lastError != nil }, set: { if !$0 { store.lastError = nil } })
    }
}

extension ContentView {
    @ViewBuilder
    func sessionRow(_ s: Session, number: Int) -> some View {
        if s.status == .waiting {
            ApprovalRow(session: s, number: number)
        } else if s.isBackground && !s.canDrive {
            SessionRow(session: s, number: number) {
                BackgroundOpenButton(session: s).labelStyle(.titleOnly).buttonStyle(.deck(.secondary, size: .mini))
            }
        } else {
            SessionRow(session: s, number: number)
        }
    }

    @ViewBuilder
    func rowMenu(_ s: Session) -> some View {
        if s.status == .waiting && PromptGuard.canAnswerHere(s) && !store.isAnswered(s) {
            Button("Allow") { store.respond(s, key: "enter") }
            if !s.isDeckRun || !s.pendingRules.isEmpty {
                Button(s.isDeckRun ? "Always Allow" : "Always Allow (option 2)") { store.respond(s, key: "2") }
            }
            Button("Deny") { store.respond(s, key: "escape") }
            Divider()
        }
        if s.isBackground {
            if s.isLive {
                Button(s.attached ? "Show Its Window" : "Open (claude attach)") { store.openBackground(s) }
                Button("Stop (claude stop)") { store.stopBackground(s) }
                    .disabled(store.backgroundBusy.contains(s.sessionId))
            }
            Button("Remove… (claude rm)") { store.removeTarget = s }
                .disabled(s.jobId == nil || store.backgroundBusy.contains(s.sessionId))
            Divider()
        }
        // A background session has no terminal of its own: nothing here may type into one.
        if !s.isBackground {
            Button("Rename…") { store.renameTarget = s }
            Button("Fork…") { store.forkTarget = s }
        }
        Button(store.icon(s) == nil ? "Set Icon…" : "Change Icon…") { store.iconTarget = s }
        if s.isLive {
            Menu("CI & Deploy") { CIMenuItems(session: s) }
            if !s.isBackground {
                Toggle("Coordinator", isOn: Binding(get: { store.coordinatorId == s.sessionId },
                                                    set: { store.coordinatorId = $0 ? s.sessionId : nil }))
            }
            Toggle("Mute", isOn: Binding(get: { store.mutedIds.contains(s.sessionId) }, set: { store.setMuted(s, $0) }))
                .disabled(store.focusOnCoordinator && s.sessionId != store.coordinatorId)
            if !s.isBackground && !s.isDeckRun {
                Toggle("Remote Control", isOn: Binding(get: { store.isRemote(s) }, set: { store.setRemote(s, on: $0) }))
            }
            if let url = s.remoteURL {
                Button("Open on claude.ai") { NSWorkspace.shared.open(url) }
            }
            if s.isDeckRun {
                Button("Move to Ghostty") { store.moveToGhostty(s) }
                    .disabled(s.status != .idle)
            } else if !s.isBackground {
                Button("Open Terminal") { store.openTerminal(s) }
                Button("Move into Deck") { store.moveIntoDeck(s) }
                    .disabled(s.status != .idle)
            }
            if !s.isBackground {
                Button("Restart Session") { store.restart(s) }
                    .disabled(s.status != .idle || store.restarting != nil)
                Button("End Session") { store.requestEnd(s) }
                    .disabled(store.ending.contains(s.sessionId))
            }
        }
        Divider()
        Button("Copy Session ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s.sessionId, forType: .string)
        }
    }
}

/// A sidebar row for one of Deck's own views (Needs You, messages between sessions).
private struct CoordinationRow: View {
    let title: String
    let systemImage: String
    let count: Int?
    let tint: Color?
    let help: String

    var body: some View {
        // Lined up with session rows: the number's column, then the icon where the status icon is.
        HStack(spacing: 8) {
            Color.clear.frame(width: 12, height: 1)
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.caption2.weight(.bold)).monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(tint ?? Theme.accent))
            }
        }
        .padding(.vertical, 3)
        .help(help)
    }
}

struct HookSetupCard: View {
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("See what you're approving", systemImage: "eye")
                .font(.callout.weight(.semibold))
            Text("Show the exact command behind each permission prompt, here and in notifications.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Set Up…", action: action).buttonStyle(.deck(.secondary, size: .small))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous).fill(Theme.accent.opacity(0.1)))
    }
}

/// A waiting session in the sidebar, answerable without opening it.
struct ApprovalRow: View {
    let session: Session
    var number: Int? = nil

    /// A waiting session, the same size as any other row: the request in the subtitle and
    /// small Allow / Deny buttons where the time usually is.
    var body: some View {
        SessionRow(session: session, number: number) { QuickApproval(session: session) }
    }
}

struct SectionHeader: View {
    let title: String
    let count: Int?
    let tint: Color?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.caption2.weight(.semibold)).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill((tint ?? .secondary).opacity(0.18)))
                    .foregroundStyle(tint ?? .secondary)
            }
        }
    }
}

/// A working session that has written nothing for a while: "Stuck 12m", in orange.
struct StuckBadge: View {
    let since: Date
    let now: Date

    var body: some View {
        Text("Stuck \(FleetDigest.minutes(since: since, now: now))m")
            .font(.caption2.weight(.bold)).monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Theme.waiting))
            .help("Working, but nothing new in its transcript for \(FleetDigest.minutes(since: since, now: now)) minutes and no background command running. Open it, or check its terminal.")
    }
}

struct SessionRow<Accessory: View>: View {
    @Environment(ActivityStore.self) private var activity
    @Environment(SessionStore.self) private var store
    let session: Session
    /// The session's fixed number (⌘1–9 opens it), shown for running sessions.
    var number: Int? = nil
    /// Shown instead of the time (e.g. Allow / Deny for a waiting session).
    var accessory: Accessory?

    init(session: Session, number: Int? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.session = session
        self.number = number
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(number.map(String.init) ?? "")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.tertiary)
                .frame(width: 12, alignment: .trailing)
            StatusIcon(status: session.status)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(store.iconTitle(session))
                        .font(.body.weight(session.status == .waiting || unread > 0 ? .semibold : .regular))
                        .lineLimit(1)
                    if session.isLive && session.sessionId == store.coordinatorId { CoordinatorBadge() }
                    if session.isLive && store.isMuted(session) {
                        Image(systemName: "bell.slash")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help(store.mutedIds.contains(session.sessionId) ? "Muted" : "Muted while you focus on the coordinator")
                    }
                    Spacer(minLength: 4)
                    if accessory == nil, session.isLive, session.status == .busy {
                        TimelineView(.periodic(from: .now, by: 30)) { ctx in
                            if let since = store.stuckSince(session, now: ctx.date) { StuckBadge(since: since, now: ctx.date) }
                        }
                    }
                    if !session.background.isEmpty && accessory == nil {
                        Image(systemName: session.onlyServers ? "server.rack" : "terminal")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help(session.background.map(\.command).joined(separator: "\n") + " running in the background")
                    }
                    if session.isLive && store.isRemote(session) && accessory == nil {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .help("Connected with Remote Control")
                    }
                    if unread > 0 && accessory == nil {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            .font(.caption2.weight(.bold)).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Theme.accent))
                            .help("\(unread) new \(unread == 1 ? "reply" : "replies") from Claude")
                    }
                    if let accessory {
                        accessory
                    } else {
                        TimelineView(.periodic(from: .now, by: 30)) { ctx in
                            Text(Theme.ago(session.updatedAt, now: ctx.date))
                                .font(.caption).monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                HStack(spacing: 6) {
                    // On this line, not beside the title, so the Open button can't squeeze it to "Background ·…".
                    if session.isBackground { BackgroundBadge(session: session).fixedSize() }
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.vertical, 4)
        // Running sessions get their task named again when you send them a new message.
        .task(id: session.isLive ? activity.lastAsk(session.sessionId) : nil) {
            if session.isLive { activity.nameTask(session.sessionId) }
        }
    }

    private var unread: Int { store.unread(session) }

    private var subtitle: String {
        // What it's on (ticket · PR) when known, then the project. The orange hand and ✓ / ✕
        // already say it's waiting (hover ✓ for the request).
        // The task it's on (named from your latest messages), else its ticket and PR, then the project.
        if let task = activity.task(for: session.sessionId) { return "\(task) · \(session.projectName)" }
        guard let work = activity.current(for: session.sessionId) else { return session.projectName }
        let refs = [work.ticket, work.pr?.ref].compactMap { $0 }
        return (refs + [session.projectName]).joined(separator: " · ")
    }
}

extension SessionRow where Accessory == EmptyView {
    init(session: Session, number: Int? = nil) {
        self.session = session
        self.number = number
        self.accessory = nil
    }
}

/// Deck's own selection: click to open, and one steady highlight for the open session.
struct SelectableRow: ViewModifier {
    @Environment(SessionStore.self) private var store
    let id: String
    @State private var hovering = false

    func body(content: Content) -> some View {
        let selected = store.selectedId == id
        let fill: Color = selected ? Theme.accent.opacity(0.16) : hovering ? Color.primary.opacity(0.05) : Color.clear
        content
            .contentShape(Rectangle())
            .onTapGesture { store.selectedId = id }
            .onHover { hovering = $0 }
            .pointingHand()
            .listRowBackground(
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .fill(fill)
                    .padding(.horizontal, 10)
            )
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

/// A session Deck opened a terminal for that isn't running yet. After a moment that means Claude
/// Code is asking something in the terminal first (trust this folder, sign in), so it says so,
/// with the terminal one click away. It turns into the session's row once Claude is running.
private struct StartingRow: View {
    @Environment(SessionStore.self) private var store
    let start: StartingSession

    var body: some View {
        TimelineView(.periodic(from: start.at, by: 1)) { context in
            let waiting = start.phase(now: context.date) != .loading
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: waiting ? "terminal.fill" : "hourglass")
                    .foregroundStyle(waiting ? Theme.waiting : .secondary)
                    .frame(width: 16)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(start.title).lineLimit(1)
                    Text(waiting ? "Needs your input in the terminal" : "Starting…")
                        .font(.caption.weight(waiting ? .semibold : .regular))
                        .foregroundStyle(waiting ? Theme.waiting : .secondary)
                    if waiting {
                        Text("Claude asks before it starts (trust this folder, sign in). Answer there; Deck opens the session once it runs.")
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Button("Open Terminal") { store.openStartingTerminal() }
                                .buttonStyle(.deck(.primary))
                                .controlSize(.small)
                                .disabled(start.terminal == nil)
                            Button("Dismiss") { store.forgetStarting() }
                                .buttonStyle(.deck(.secondary))
                                .controlSize(.small)
                                .help("Stop waiting for it, if you closed the terminal or answered no")
                        }
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
        }
        .help("\(start.title) in \(Theme.shortPath(start.folder))")
    }
}
