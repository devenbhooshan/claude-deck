import SwiftUI

/// Deck's office: every running session as someone at a desk, a coordinator's team around its
/// meeting table, background jobs in the back office. Click someone to chat with them in the panel
/// beside it; click an empty desk to start a session there, or the empty room to start a team.
struct OfficeView<Menu: View>: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Inactive: Deck isn't the app in front. The office stops animating then (unless someone's walking).
    @Environment(\.controlActiveState) private var activeState
    /// Asks to install the permission-request hook, while it isn't (the card the sidebar showed).
    var setupHook: (() -> Void)?
    /// The sidebar's menu for a session, for a right-click on someone.
    @ViewBuilder let menu: (Session) -> Menu
    @State private var hover: OfficeTarget?
    @State private var pointer: CGPoint = .zero
    /// The ghost chair you clicked: its card, to start or put off.
    @State private var asking: Handoff?
    @State private var zoom = 1.0
    /// Who's walking where, and messages being delivered.
    @State private var motion = OfficeMotion()
    /// Bumped when the last walk ends, so the frame rate drops back.
    @State private var settled = 0

    private static var topBar: Double { 12 }

    var body: some View {
        let plan = store.officePlan
        HSplitView {
            floor(plan)
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            if let id = store.officeChatId, let s = store.session(id) {
                chat(s).frame(minWidth: 420, idealWidth: 540, maxWidth: 760)
            }
        }
        // No sidebar here (ContentView hides it): the toolbar has what the sidebar had.
        .navigationTitle("Office")
        .navigationSubtitle(summary)
        .toolbar { toolbar }
        .onExitCommand { if asking != nil { asking = nil } else { store.officeChatId = nil } }
        .onChange(of: plan, initial: true) { move(plan) }
        .onChange(of: store.live) { move(store.officePlan) }
        .task(id: motion.busyUntil) {
            // Once everyone has arrived, redraw so the frame rate drops back.
            let wait = motion.busyUntil.timeIntervalSinceNow
            guard wait > 0 else { return }
            try? await Task.sleep(for: .seconds(wait + 0.1))
            settled += 1
        }
    }

    private func move(_ plan: OfficePlan) {
        motion.update(plan, live: store.live, now: Date(), still: reduceMotion)
    }

    // MARK: The floor

    private func floor(_ plan: OfficePlan) -> some View {
        let pal = OfficePalette.of(scheme)
        return GeometryReader { geo in
            // The floor can run under the window's toolbar: keep the header and the office below it.
            let inset = geo.safeAreaInsets.top
            let frame = OfficeFrame(plan: plan, in: geo.size, top: inset + Self.topBar, zoom: zoom)
            let snapshot = OfficeSnapshot(
                plan: plan, sessions: Dictionary(store.live.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a }),
                icons: store.live.reduce(into: [:]) { $0[$1.sessionId] = store.icon($1) },
                unread: store.live.reduce(into: [:]) { $0[$1.sessionId] = store.unread($1) },
                muted: Set(store.live.filter(store.isMuted).map(\.sessionId)), coordinator: store.coordinatorId,
                hover: hover, open: store.officeChatId, now: Date())
            // Smooth only while someone walks; otherwise a few frames a second for the small motions
            // (typing, a raised hand), and none while Deck isn't in front.
            let moving = motion.busyUntil > Date() && settled >= 0
            TimelineView(.animation(minimumInterval: moving ? 1.0 / 30 : 1.0 / 6,
                                    paused: !moving && (reduceMotion || activeState == .inactive))) { timeline in
                let now = timeline.date
                let frameNow = motion.frame(at: now)
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, _ in
                        var live = snapshot
                        live.now = now
                        live.walking = frameNow.walking
                        live.leaving = frameNow.leaving
                        OfficeRenderer(pen: OfficePen(ctx: ctx, f: frame), s: live, pal: pal,
                                       t: reduceMotion ? 0 : now.timeIntervalSinceReferenceDate).draw()
                    }
                    if let talk = frameNow.talk { talkBubble(talk, frame) }
                }
            }
            .background(pal.backdrop)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    pointer = p
                    let hit = plan.hit(frame.local(p), tile: frame.tile)
                    if hit != hover { hover = hit }
                case .ended:
                    hover = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { tap($0.location, plan, frame) })
            .gesture(MagnifyGesture().onChanged { zoom = min(2, max(0.6, $0.magnification)) })
            .contextMenu {
                if case .session(let id) = hover, let s = store.session(id) {
                    Button("Open Chat") { store.officeChatId = id }
                    Button("Open Full Window") { store.selectedId = s.id }
                    Divider()
                    menu(s)
                }
            }
            .overlay(alignment: .topLeading) { hoverCard(plan, frame, top: inset + Self.topBar) }
            .overlay(alignment: .topLeading) { ghostCard(plan, frame) }
            .overlay(alignment: .bottomLeading) {
                if let setupHook { HookSetupCard(action: setupHook).frame(width: 300).padding(12) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Office")
            .accessibilityChildren { accessibilityPeople(plan) }
        }
    }

    /// What one session is telling another, over the visitor's head: click it to read it in full
    /// (in the conversation of the session it went to).
    private func talkBubble(_ talk: OfficeTalk, _ frame: OfficeFrame) -> some View {
        let head = frame.pt(talk.point, 2.35)
        let from = store.session(talk.visit.from).map(store.iconTitle) ?? "A session"
        let to = store.session(talk.visit.to).map(store.iconTitle) ?? "another session"
        return Button { store.officeChatId = talk.visit.to } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(from) → \(to)").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                Text(talk.visit.text.isEmpty ? "…" : talk.visit.text).font(.caption).lineLimit(2)
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .frame(maxWidth: 240, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Palette.Radius.medium).fill(Theme.panel)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2))
            .overlay(RoundedRectangle(cornerRadius: Palette.Radius.medium).stroke(Theme.accent.opacity(0.6), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("Read the whole message")
        .fixedSize()
        .alignmentGuide(.leading) { $0.width / 2 - head.x }
        .alignmentGuide(.top) { $0.height - head.y }
        .transition(.opacity)
    }

    private func tap(_ location: CGPoint, _ plan: OfficePlan, _ frame: OfficeFrame) {
        asking = nil
        switch plan.hit(frame.local(location), tile: frame.tile) {
        case .session(let id):
            store.officeChatId = store.officeChatId == id ? nil : id
        case .ghost(let h):
            asking = h
        case .desk:
            // The new session takes the next desk (they fill from the left).
            store.officeStartsTeam = false
            store.showNewSession = true
        case .room:
            store.officeStartsTeam = true
            store.showNewSession = true
        case nil:
            break
        }
    }

    // MARK: Overlays

    /// "3 working · 2 need you · 4 idle", under the title.
    private var summary: String {
        let live = store.live
        let working = live.filter { $0.status == .busy }.count
        let waiting = live.filter { $0.status == .waiting }.count
        let idle = live.filter { $0.status == .idle }.count
        return "\(working) working · \(waiting) need\(waiting == 1 ? "s" : "") you · \(idle) idle"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // What the sidebar used to offer, now that the office has no sidebar.
        ToolbarItemGroup(placement: .navigation) {
            let needs = store.inbox.filter(\.needsAction).count
            Button { store.selectedId = SessionStore.inboxId } label: {
                Label(needs > 0 ? "Needs You (\(needs))" : "Needs You", systemImage: needs > 0 ? "tray.full.fill" : "tray")
            }
            .help("Prompts, questions, errors and messages drafted for other sessions, answered in one place (⇧⌘I)")
            Button { store.selectedId = SessionStore.commsId } label: {
                Label("Messages Between Sessions", systemImage: "bubble.left.and.bubble.right")
            }
            .help("Everything sessions sent each other, and you sent from Deck (⇧⌘M)")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.showSwitcher = true } label: { Label("Search", systemImage: "magnifyingglass") }
                .help("Jump to a session, search everything, or ask a question (⌘K)")
            Button { store.showHistory = true } label: { Label("Activity History", systemImage: "clock.arrow.circlepath") }
                .help("Every PR, ticket and screenshot your sessions touched (⇧⌘H)")
            Button { store.showRoutines = true } label: {
                Label("Routines", systemImage: "alarm")
                    .overlay(alignment: .topTrailing) {
                        if store.routines.unread > 0 {
                            Circle().fill(Theme.accent).frame(width: 7, height: 7).offset(x: 3, y: -2)
                        }
                    }
            }
            .help("Prompts Claude runs on a schedule on this Mac (⇧⌘R)")
            Button { store.showPolicies = true } label: { Label("Policies", systemImage: "checkmark.shield") }
                .help("Rules checked before every tool call in every session (⇧⌘P)")
            Button { store.showUsage = true } label: { Label("Usage", systemImage: "gauge.with.dots.needle.33percent") }
                .help("Your plan usage")
            Button { store.officeStartsTeam = false; store.showNewSession = true } label: { Label("New Session", systemImage: "plus") }
                .help("Start Claude in a folder (⌘N)")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            let waiting = store.live.filter { $0.status == .waiting }
            if let next = waiting.first(where: { $0.sessionId != store.officeChatId }) ?? waiting.first {
                Button { store.officeChatId = next.sessionId } label: {
                    Label("Next Waiting", systemImage: "hand.raised.fill")
                }
                .help("Open the next session that needs you (\(store.iconTitle(next)))")
            }
            // The chat panel's own controls (its session's title and buttons take the rest of the toolbar).
            if let id = store.officeChatId, let s = store.session(id) {
                Button { store.selectedId = s.id; store.officeChatId = nil } label: {
                    Label("Open Full Window", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .help("Open \(store.iconTitle(s)) in the full window")
                Button { store.officeChatId = nil } label: { Label("Close Chat", systemImage: "sidebar.trailing") }
                    .help("Close the chat and see the whole office (Esc)")
            }
            if zoom != 1 {
                Button { zoom = 1 } label: { Label("Fit", systemImage: "arrow.down.right.and.arrow.up.left") }
                    .help("Fit the whole office")
            }
        }
    }

    @ViewBuilder
    private func hoverCard(_ plan: OfficePlan, _ frame: OfficeFrame, top: Double) -> some View {
        if asking == nil, case .session(let id) = hover, let s = store.session(id), let p = plan.placements[id] {
            let foot = frame.pt(p.seat.at)
            OfficePersonCard(session: s, title: store.iconTitle(s), unread: store.unread(s), lead: plan.rooms.first { $0.lead == id })
                .fixedSize()
                .offset(x: foot.x + frame.tile * 0.45, y: max(top + 6, foot.y - frame.tile * 1.5))
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func ghostCard(_ plan: OfficePlan, _ frame: OfficeFrame) -> some View {
        if let h = asking, let room = plan.rooms.first(where: { $0.ghosts.contains(h) }), let k = room.ghosts.firstIndex(of: h),
           let lead = room.lead.flatMap(store.session) {
            let seat = room.seat(room.members.count + k)
            let foot = frame.pt(seat.at)
            VStack(alignment: .leading, spacing: 8) {
                Text("Start \u{201C}\(h.target)\u{201D}?").font(.headline)
                Text("\(store.iconTitle(lead)) asked for this session, in \(Theme.shortPath(h.startFolder(fallback: lead.cwd))). Its first message:")
                    .font(.caption).foregroundStyle(.secondary)
                Text(h.text).font(.callout).lineLimit(6)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Palette.Radius.small).fill(Color.primary.opacity(0.05)))
                HStack {
                    Button("Not Now") {
                        store.dismiss(.handoff(from: lead, h))
                        asking = nil
                    }
                    Spacer()
                    Button("Edit First…") { store.editHandoff(h); asking = nil }
                    Button("Start Session") { store.sendHandoff(h); asking = nil }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
            }
            .padding(14)
            .frame(width: 320)
            .background(RoundedRectangle(cornerRadius: Palette.Radius.large).fill(Theme.panel).shadow(color: .black.opacity(0.18), radius: 12, y: 4))
            .offset(x: foot.x - 160, y: foot.y + frame.tile * 0.45)
        }
    }

    private func accessibilityPeople(_ plan: OfficePlan) -> some View {
        ForEach(store.live) { s in
            if plan.placements[s.sessionId] != nil {
                Button(store.iconTitle(s)) { store.officeChatId = s.sessionId }
                    .accessibilityValue(Office.caption(s) ?? s.status.label)
            }
        }
    }

    // MARK: Chat

    private func chat(_ s: Session) -> some View {
        SessionDetailView(session: s).id(s.id)
            .background(Theme.surface)
    }
}

/// The card by someone you point at: who they are and what they're up to.
private struct OfficePersonCard: View {
    let session: Session
    let title: String
    let unread: Int
    let lead: OfficeRoom?

    private var tint: Color {
        switch session.status {
        case .waiting: Theme.waiting
        case .busy: Theme.busy
        case .background: Theme.accent
        case .idle, .ended: Theme.idle
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold)).lineLimit(1)
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(session.status.label + (session.statusSince.map { " · \(Format.ago($0))" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
                if unread > 0 { Text("· \(unread) unread").font(.caption).foregroundStyle(Theme.accent) }
            }
            Text(Theme.shortPath(session.cwd)).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
            if let lead {
                Text("Leads a team of \(lead.members.count)" + (lead.ghosts.isEmpty ? "" : ", \(lead.ghosts.count) waiting to start"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let tool = session.pendingTool, session.status == .waiting {
                Text("\(tool.name): \(tool.summary)").font(.caption.monospaced()).lineLimit(2)
            } else if let reply = session.lastReply {
                Text(reply).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("Click to chat").font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: 260, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Palette.Radius.medium).fill(Theme.panel).shadow(color: .black.opacity(0.15), radius: 8, y: 3))
    }
}
