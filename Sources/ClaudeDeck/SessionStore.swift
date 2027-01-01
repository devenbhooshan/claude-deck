import AppKit
import SwiftUI
import Foundation
import Observation
import UniformTypeIdentifiers
import UserNotifications

@MainActor
@Observable
final class SessionStore {
    private(set) var live: [Session] = []
    private(set) var recent: [Session] = []
    /// Background sessions (`claude --bg`) that have exited, newest first: their job's state, and
    /// their conversation to read.
    private(set) var backgroundEnded: [Session] = []
    var selectedId: String? {
        didSet { markSeen() }
    }
    /// Conversation or Activity, for the open session.
    var detailTab: DetailTab = .conversation
    /// A place to open a session at (from search): consumed by the session view.
    var focus: FocusTarget?
    /// Older sessions opened from search (not running, not in Recent).
    private(set) var opened: [Session] = []
    /// The Activity History & search panel over the main window.
    var showHistory = false
    var showSwitcher = false
    var showNewSession = false
    var showUsage = false
    var showPolicies = false
    var showRoutines = false
    let routines = RoutineStore()
    /// A PDF, image, web page or markdown file opened from the transcript, shown over the session.
    var viewing: ViewedFile?
    /// An attachment in a message box, not sent yet, shown full size over the window (click it to
    /// preview; Esc or a click outside closes it, and it stays attached).
    var previewing: Attachment?
    private var removingQueued = false
    /// A session we just started (and the terminal it's in): selected, and Deck brought back, once
    /// Claude Code registers it. Until then the sidebar shows it waiting on you in the terminal.
    private(set) var starting: StartingSession?
    /// A session being restarted, and the start times that keep restarted sessions in their slot.
    private(set) var restarting: RestartTicket?
    private var slots: [String: Date] = [:]
    /// Text to drop into the message box (e.g. a skill's command), consumed by the composer.
    var composerInsert: String?
    var lastError: String?
    /// Opens (or re-opens) the main window; set by the window scene.
    var openMainWindow: (() -> Void)?

    /// Session being renamed (drives the rename sheet).
    var renameTarget: Session?
    /// The session the Fork sheet is copying.
    var forkTarget: Session?
    /// The command panel that's open (/mcp, /permissions…).
    var commandPanel: PanelTarget?
    /// Forks Deck started, by id: the conversation they copied. Claude Code writes a fork's own
    /// file only once you send it something, so until then that's what it shows.
    private(set) var forkedFrom: [String: URL] = [:]
    /// Session to end once you confirm (asked only while Claude is mid-step or at a prompt).
    var endTarget: Session?
    /// Sessions being ended, by session id.
    private(set) var ending: Set<String> = []
    /// Names you've just set, shown until the transcript records them.
    private var pendingNames: [String: String] = [:]
    var hookInstalled = PendingRequests.isInstalled
    /// Messages sessions sent each other, and you sent from Deck.
    let comms = CommsStore()
    /// Each running session's PR checks and deploy state.
    let ci = CIStore()
    /// The session whose repo's deploy-status command is being edited.
    var deployCommandTarget: Session?

    // MARK: Sessions Deck runs

    /// The sessions Deck runs itself (`claude -p` with stream-json), not in a terminal.
    let deckRuns = DeckRunHost.shared
    /// Sessions that were running in Deck when it last quit, offered back once at launch.
    var resumeOffer: [DeckRun] = []
    /// Tool calls one of Deck's policies allowed without asking (any session): call id → policy name.
    private(set) var policyAllowed: [String: String] = [:]
    private var policyLogDate: Date?
    /// The mode New Session last started a session in Deck with (Auto unless you've chosen another).
    var newSessionMode: PermissionMode = PermissionMode(claudeCode: UserDefaults.standard.string(forKey: "newSessionMode")) ?? .auto {
        didSet { UserDefaults.standard.set(newSessionMode.rawValue, forKey: "newSessionMode") }
    }
    /// Resuming (or moving) a session into Deck waits on this: which mode to run it in.
    var modeAsk: ModeAsk?
    /// Where New Session starts Claude: in Deck (the default) or in a Ghostty window.
    var newSessionInDeck = UserDefaults.standard.object(forKey: "newSessionInDeck") as? Bool ?? true {
        didSet { UserDefaults.standard.set(newSessionInDeck, forKey: "newSessionInDeck") }
    }

    // MARK: Coordinating sessions

    /// Sidebar ids of the Needs You list and the messages between sessions.
    static let inboxId = "deck:inbox"
    static let commsId = "deck:comms"

    // MARK: The office

    /// The office view's sidebar id (⇧⌘O).
    static let officeId = "deck:office"
    /// The session open in the chat panel beside the office.
    var officeChatId: String? {
        didSet { markSeen() }
    }
    /// The office shows when it's picked, and when nothing is.
    var showsOffice: Bool { selectedId == nil || selectedId == Self.officeId }
    /// The session you're reading: the one selected, or the office's chat panel's.
    var openId: String? { showsOffice ? officeChatId : selectedId }
    /// Session → the session whose new-session card started it: they sit together in its meeting room.
    private(set) var spawnedBy = UserDefaults.standard.dictionary(forKey: "officeSpawnedBy") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(spawnedBy, forKey: "officeSpawnedBy") }
    }
    /// Sessions you started a team with, from the office's empty meeting room.
    private(set) var officeLeads = UserDefaults.standard.stringArray(forKey: "officeLeads") ?? [] {
        didSet { UserDefaults.standard.set(officeLeads, forKey: "officeLeads") }
    }
    /// A session you start next leads a team, when you started it from the office's empty meeting
    /// room. (From an empty desk it simply takes the next desk: desks fill from the left.)
    var officeStartsTeam = false

    /// Who sits where in the office now.
    var officePlan: OfficePlan {
        OfficePlan(.init(live: live, coordinator: coordinatorId, leads: officeLeads, spawnedBy: spawnedBy,
                         ghosts: Office.ghosts(live: live, done: sentHandoffs.union(dismissed))))
    }

    /// A session just started: into the office's chat panel when that's where you are, else opened.
    private func showStarted(_ id: String) {
        if showsOffice { officeChatId = id } else { selectedId = id }
    }

    /// A session started from the empty meeting room leads a team there.
    private func claimSeat(for id: String) {
        if officeStartsTeam { officeLeads = officeLeads.filter { lead in lead != id && live.contains { $0.sessionId == lead } } + [id] }
        officeStartsTeam = false
    }

    /// The session that coordinates the others (your chief of staff): marked in the sidebar,
    /// ⌘0 opens it, and its handoffs come first in Needs You.
    var coordinatorId: String? = UserDefaults.standard.string(forKey: "coordinatorId") {
        didSet { UserDefaults.standard.set(coordinatorId, forKey: "coordinatorId") }
    }
    var coordinator: Session? { live.first { $0.sessionId == coordinatorId } }

    /// Sessions you've muted: their replies don't count as unread and their prompts make no
    /// banner or sound (they still show in the sidebar and Needs You, since they're stuck until answered).
    private(set) var mutedIds = Set(UserDefaults.standard.stringArray(forKey: "mutedSessions") ?? []) {
        didSet { UserDefaults.standard.set(Array(mutedIds), forKey: "mutedSessions"); updateBadge() }
    }
    /// Hear only from the coordinator: every other session is muted.
    var focusOnCoordinator = UserDefaults.standard.bool(forKey: "focusOnCoordinator") {
        didSet { UserDefaults.standard.set(focusOnCoordinator, forKey: "focusOnCoordinator"); updateBadge() }
    }

    func isMuted(_ s: Session) -> Bool {
        if mutedIds.contains(s.sessionId) { return true }
        return focusOnCoordinator && coordinatorId != nil && s.sessionId != coordinatorId
    }

    func setMuted(_ s: Session, _ on: Bool) {
        if on { mutedIds.insert(s.sessionId) } else { mutedIds.remove(s.sessionId) }
    }

    /// The emoji you gave each session, by session id (see `SessionIcon`).
    private(set) var icons = UserDefaults.standard.dictionary(forKey: "sessionIcons") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(icons, forKey: "sessionIcons") }
    }
    /// The session whose icon is being picked.
    var iconTarget: Session?

    func icon(_ s: Session) -> String? { icons[s.sessionId] }

    /// The session's name with its icon in front, for anywhere it's listed.
    func iconTitle(_ s: Session) -> String { SessionIcon.titled(s.displayTitle, icon: icon(s)) }

    /// Sets the icon to the first emoji in `text`, or clears it when there's none.
    func setIcon(_ s: Session, _ text: String?) {
        icons[s.sessionId] = text.flatMap(SessionIcon.normalize)
    }

    /// Handoffs you've sent, and handoffs and questions you've dismissed, by key (kept across launches).
    private(set) var sentHandoffs = Set(UserDefaults.standard.stringArray(forKey: "sentHandoffs") ?? []) {
        didSet { UserDefaults.standard.set(Array(sentHandoffs.suffix(300)), forKey: "sentHandoffs") }
    }
    private(set) var dismissed = Set(UserDefaults.standard.stringArray(forKey: "dismissedInbox") ?? []) {
        didSet { UserDefaults.standard.set(Array(dismissed.suffix(300)), forKey: "dismissedInbox") }
    }
    /// A handoff you're editing before sending: sent once you send it to its session.
    private var editing: Handoff?

    /// Everything waiting on you, across sessions, and finished replies you haven't read.
    var inbox: [Inbox.Item] {
        Inbox.items(live: live, sent: sentHandoffs, dismissed: dismissed, coordinator: coordinatorId,
                    ci: ci.alerts.values.sorted { $0.at > $1.at }, isAnswered: isAnswered,
                    failures: failures, isUnread: { self.unread($0) > 0 })
    }

    func dismiss(_ item: Inbox.Item) {
        if let key = item.dismissKey { dismissed.insert(key) }
        if case .ci(_, let a) = item { ci.dismiss(a) }
        updateBadge()
    }

    /// Types a message into another session as you, as its own message box would.
    func send(_ text: String, attachments: [Attachment] = [], to target: Session) async throws {
        let message = AttachmentStore.message(text, files: attachments.filter { !$0.isImage })
        do {
            try await Ghostty.send(text: message, images: attachments.filter(\.isImage).map(\.url), to: target)
        } catch {
            noteDetached(target, error)
            throw error
        }
        comms.record(CommsMessage(from: "You", to: target.displayTitle, summary: nil, text: message, at: Date()))
        if let h = editing, SessionAddress.token(h.target) == SessionAddress.token(target.displayTitle) {
            sentHandoffs.insert(h.key)
            editing = nil
            confirm(Handoff(target: target.displayTitle, text: message), from: source(of: h), unless: target)
        }
        HUD.show("Sent to \(target.displayTitle)", detail: SessionLoader.oneLine(text), symbol: "paperplane.fill", tint: Theme.accent)
        updateBadge()
    }

    /// A handoff card's Send (or Start Session): types its text into the session it names, or
    /// starts that session with it as your first message, once you click.
    func sendHandoff(_ h: Handoff) {
        guard h.isTypeable else { return }
        if h.closeSession { return requestClose(h) }
        if h.newSession {
            let from = source(of: h)
            guard let folder = from.map({ h.startFolder(fallback: $0.cwd) }) ?? h.folder.map({ h.startFolder(fallback: $0) }) else {
                lastError = "Deck can't tell which folder to start \u{201C}\(h.target)\u{201D} in. Use Edit First to pick one."
                return
            }
            startHandoff(h, name: h.target, folder: folder, prompt: h.text)
            return
        }
        guard let target = SessionAddress.resolve(h.target, in: live) else {
            lastError = "There's no running session called \u{201C}\(h.target)\u{201D}. Copy the message, or rename the session to match."
            return
        }
        let from = source(of: h)
        Task {
            do {
                try await send(h.text, to: target)
                sentHandoffs.insert(h.key)
                confirm(Handoff(target: target.displayTitle, text: h.text), from: from, unless: target)
                updateBadge()
            } catch { lastError = error.localizedDescription }
        }
    }

    /// A close-session card waiting on you because some of its sessions are busy.
    var closeRequest: (handoff: Handoff, plan: ClosePlan)?

    /// A close-session card's Close: refuses the whole card if any name is wrong, asks first if
    /// any session is busy, and otherwise ends them all.
    func requestClose(_ h: Handoff) {
        let plan = ClosePlan(h, live: live, source: source(of: h), closed: h.closedNames(sent: sentHandoffs))
        guard plan.problems.isEmpty else {
            lastError = "Deck didn't close anything.\n" + plan.problems.joined(separator: "\n")
            return
        }
        guard !plan.ready.isEmpty || !plan.busy.isEmpty else { return }
        if plan.busy.isEmpty { close(h, plan.ready) } else { closeRequest = (h, plan) }
    }

    /// Ends `sessions` for a close-session card, then tells the session that asked which ones ended.
    func close(_ h: Handoff, _ sessions: [Session]) {
        let from = source(of: h)
        Task {
            var closed: [String] = []
            for s in sessions where await endNow(s) { closed.append(s.displayTitle) }
            refresh()
            guard !closed.isEmpty else { return }
            // By name, only for the sessions that ended: the card shows "Closed" from these, and
            // only while nothing running has its names (a new session can take one later).
            sentHandoffs.formUnion(closed.map(h.closedRecord))
            confirm(Handoff(target: closed.joined(separator: " "), text: h.text, closeSession: true), from: from)
            updateBadge()
        }
    }

    /// A new-session card, ready to change before starting (Edit First).
    var startDraft: StartDraft?

    /// Starts the session a new-session card asks for, as you typed or changed it.
    func startHandoff(_ h: Handoff, name: String, folder: String, prompt: String) {
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &dir), dir.boolValue else {
            lastError = "There's no folder at \(folder). Use Edit First to pick another."
            return
        }
        let from = source(of: h)
        let id = startSession(in: folder, SessionLaunch(name: name, prompt: prompt))
        // It joins its lead's meeting room in the office.
        if let from {
            spawnedBy = spawnedBy.filter { child, _ in live.contains { $0.sessionId == child } }
            spawnedBy[id] = from.sessionId
        }
        sentHandoffs.insert(h.key)
        confirm(Handoff(target: name, text: prompt, newSession: true), from: from)
        updateBadge()
    }

    /// The session that drafted a handoff: the one whose replies hold it, else the one open.
    private func source(of h: Handoff) -> Session? {
        live.first { $0.handoffs.contains(h) } ?? session(selectedId).flatMap { $0.isLive ? $0 : nil }
    }

    /// Receipts waiting a moment, by the session they're for, to send together.
    private var receipts: [String: [Receipt]] = [:]

    /// Tells the session that drafted a handoff you acted on: it can't see the other session, so
    /// otherwise it keeps reminding you.
    private func confirm(_ done: Handoff, from source: Session?, unless target: Session? = nil) {
        guard let source, source.id != target?.id else { return }
        queueReceipt(.handoff(done), for: source)
    }

    /// Types a receipt into a session a moment later, in one message with any others made meanwhile.
    private func queueReceipt(_ receipt: Receipt, for target: Session) {
        let first = receipts[target.id] == nil
        receipts[target.id, default: []].append(receipt)
        guard first else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard let done = receipts.removeValue(forKey: target.id), let s = session(target.id), s.isLive else { return }
            do { try await Ghostty.send(text: Receipt.text(for: done), images: [], to: s) } catch {
                // A fleet update is only news: no alert if that's all it was; the next change brings a new one.
                if done.allSatisfy(\.isFleet) {
                    DebugLog.write("fleet line not typed: \(error.localizedDescription)")
                } else {
                    lastError = "Couldn't tell \(s.displayTitle) what you did: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: Task board

    /// Your changes to the coordinator's board, snoozes and its decisions log.
    let board = BoardStore()

    /// A task control (Mark done, I did it, an answer…): typed to the coordinator as one line,
    /// batched with any others, and shown as sent until its next board reflects it.
    func editTask(_ task: TaskItem, _ action: BoardEdit.Action) {
        guard let c = coordinator else {
            lastError = "The coordinator isn't running, so Deck can't tell it."
            return
        }
        let edit = BoardEdit(task: task.title, action: action, at: Date())
        board.record(edit, coordinator: c.sessionId)
        queueReceipt(.board(edit), for: c)
        HUD.show(edit.pendingLabel, detail: task.title, symbol: "checklist", tint: Theme.accent)
    }

    // MARK: Fleet feed

    /// Type a line into the coordinator when something changes in the fleet.
    var fleetFeedOn = UserDefaults.standard.object(forKey: "fleetFeed") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(fleetFeedOn, forKey: "fleetFeed")
            if !fleetFeedOn { fleetBatch = [] }
        }
    }
    /// How long a working session can go without writing anything before it counts as stuck.
    var stuckMinutes = UserDefaults.standard.object(forKey: "stuckMinutes") as? Int ?? FleetDigest.defaultStuckMinutes {
        didSet { UserDefaults.standard.set(stuckMinutes, forKey: "stuckMinutes") }
    }
    private var stuckThreshold: TimeInterval { TimeInterval(max(1, stuckMinutes)) * 60 }

    /// The fleet at the last poll, what's waiting to be typed, and when the last line went.
    private var fleetSnapshot: FleetSnapshot?
    private var fleetBatch: [FleetEvent] = []
    private var fleetSentAt: Date?
    /// Background sessions' job states at the last look (nil before the first).
    private var agentStates: [String: AgentState]?
    /// Deck's own ends and restarts, so they read as such rather than as crashes or new sessions.
    private var endedByDeck: Set<String> = []
    private var restartedByDeck: Set<String> = []
    private var replacedByRestart: Set<String> = []
    /// Sessions that ended while working or at a prompt (Needs You's errors), newest last.
    private(set) var failures: [Inbox.Failure] = []

    /// Since when a working session has written nothing, once that's past the stuck threshold.
    func stuckSince(_ s: Session, now: Date = Date()) -> Date? {
        FleetDigest.stuckSince(s, now: now, threshold: stuckThreshold)
    }

    /// A session's CI or deploy changed ("CI failed on #412"): told to the coordinator with the rest.
    func reportCI(_ s: Session, _ text: String) {
        guard s.sessionId != coordinatorId, !isMuted(s) else { return }
        queueFleet([.ciFlipped(s, text)])
    }

    /// Compares this poll with the last, records sessions that died mid-work, and queues the rest.
    private func updateFleet(_ live: [Session], exited: [Session]) {
        let now = Date()
        let snapshot = FleetDigest.snapshot(live, now: now, threshold: stuckThreshold)
        let known = (fleetSnapshot?.sessions ?? []) + live + exited
        var context = FleetDigest.Context(endedByDeck: endedByDeck, restartedByDeck: restartedByDeck, replaced: replacedByRestart)
        // Every session's unexpected end is an error in Needs You, the coordinator's and muted ones' too.
        for case .ended(let s, true) in FleetDigest.events(from: fleetSnapshot, to: snapshot, now: now, threshold: stuckThreshold, context: context) {
            failures = (failures + [Inbox.Failure(session: s, at: now)]).suffix(20)
        }
        context.excluded = Set(known.filter { $0.sessionId == coordinatorId || isMuted($0) }.map(\.sessionId))
        var events = FleetDigest.events(from: fleetSnapshot, to: snapshot, now: now, threshold: stuckThreshold, context: context)
        // Background sessions' jobs: done, failed or blocked.
        let background = live.filter(\.isBackground) + exited
        events += BackgroundAgents.events(from: agentStates, to: background, excluded: context.excluded)
        agentStates = BackgroundAgents.states(background)
        fleetSnapshot = snapshot
        let ids = Set(live.map(\.sessionId))
        endedByDeck = endedByDeck.filter(ids.contains)
        restartedByDeck = []
        replacedByRestart = []
        queueFleet(events)
    }

    private func queueFleet(_ events: [FleetEvent]) {
        guard fleetFeedOn, coordinator != nil else { fleetBatch = []; return }
        fleetBatch = FleetDigest.merge(fleetBatch, events)
        deliverFleet()
    }

    /// Types the batch into the coordinator, as one line, when it's at its prompt and the last
    /// line went two minutes ago or more. Not in the screenshot copy, whose sessions are made up.
    private func deliverFleet() {
        let now = Date()
        fleetBatch = FleetDigest.current(fleetBatch, live: live + backgroundEnded, now: now, threshold: stuckThreshold)
        guard Bundle.main.bundleIdentifier?.hasSuffix(".demo") != true,
              FleetDigest.shouldDeliver(fleetBatch, coordinator: coordinator, lastSent: fleetSentAt, now: now),
              let c = coordinator, let line = FleetDigest.line(fleetBatch, now: now) else { return }
        fleetBatch = []
        fleetSentAt = now
        DebugLog.write("fleet → \(c.displayTitle): \(line)")
        queueReceipt(.fleet(line), for: c)
    }

    /// A handoff card's Edit First: into the open message box, addressed to its session, or
    /// (from Needs You) into that session's own message box. A new session's opens a sheet.
    func editHandoff(_ h: Handoff) {
        if h.newSession {
            let folder = source(of: h).map { h.startFolder(fallback: $0.cwd) } ?? h.startFolder(fallback: NSHomeDirectory())
            startDraft = StartDraft(handoff: h, folder: folder)
            return
        }
        editing = h
        if let open = session(selectedId), open.isLive, SessionAddress.resolve(h.target, in: live)?.id != open.id {
            composerInsert = "@\(SessionAddress.token(h.target)) \(h.text)"
        } else if let target = SessionAddress.resolve(h.target, in: live) {
            selectedId = target.id
            composerInsert = h.text
        } else {
            lastError = "There's no running session called \u{201C}\(h.target)\u{201D}."
        }
    }

    /// Puts a message in a session's message box for you to edit and send (the CI chip's
    /// Fix Failing Checks, Push and Merge When Green); never sends it.
    func draftMessage(_ text: String, in s: Session) {
        guard s.isLive else { return }
        selectedId = s.id
        detailTab = .conversation
        composerInsert = text
    }

    func installHook() {
        do {
            try PendingRequests.install()
            hookInstalled = true
        } catch {
            lastError = "Couldn't update ~/.claude/settings.json: \(error.localizedDescription)"
        }
    }

    /// Renames via Claude Code's own /rename for running sessions, so the name shows everywhere.
    /// Ended sessions get the same custom-title record appended to their transcript.
    func rename(_ s: Session, to raw: String) {
        guard !refuseBackground(s) else { return }
        if s.isLive && s.status == .waiting {
            lastError = "Claude is showing a prompt. Answer it first, then rename."
            return
        }
        guard let name = TranscriptWriter.normalizedName(raw) else { return }
        pendingNames[s.id] = name
        applyNames()
        Task {
            do {
                if s.isLive {
                    try await Ghostty.send(text: "/rename \(name)", to: s)
                } else if let url = s.transcriptURL {
                    try TranscriptWriter.appendCustomTitle(name, sessionId: s.sessionId, to: url)
                }
            } catch {
                pendingNames[s.id] = nil
                applyNames()
                lastError = error.localizedDescription
            }
        }
    }

    private func applyNames() {
        guard !pendingNames.isEmpty else { return }
        let applied = SessionNav.applyPendingNames(live: live, recent: recent, pending: pendingNames)
        live = applied.live
        recent = applied.recent
        pendingNames = applied.pending
    }

    /// Prompts you've just answered, keyed by session id, hidden until Claude's status catches up.
    private(set) var answered: [String: Date] = [:]

    var waitingCount: Int { live.filter { $0.status == .waiting }.count }

    // MARK: Unread replies

    /// When you last looked at each session (had it open with Deck in front), by session id.
    private var seenAt: [String: Date] = {
        let raw = UserDefaults.standard.dictionary(forKey: "seenAt") as? [String: Double] ?? [:]
        return raw.mapValues { Date(timeIntervalSince1970: $0) }
    }()
    /// Replies from before Deck started counting aren't unread.
    private let countingSince: Date = {
        if let t = UserDefaults.standard.object(forKey: "unreadSince") as? Double { return Date(timeIntervalSince1970: t) }
        let now = Date()
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "unreadSince")
        return now
    }()

    /// Claude's replies you haven't seen in this session.
    func unread(_ s: Session) -> Int {
        guard s.isLive, !isMuted(s) else { return 0 }
        return SessionNav.unread(s, seen: max(seenAt[s.sessionId] ?? countingSince, countingSince))
    }

    var unreadTotal: Int { live.reduce(0) { $0 + unread($1) } }

    /// Opens a session at the first reply you haven't read (or as usual when there's none).
    func openAtUnread(_ s: Session) {
        if s.isLive, let text = SessionNav.firstUnread(s, seen: max(seenAt[s.sessionId] ?? countingSince, countingSince)) {
            focus = FocusTarget(sessionId: s.sessionId, offset: nil, text: text)
        }
        selectedId = s.id
        bringToFront()
    }

    /// `--open <id>` and `--policies` start Deck on that screen, and `--chat <id>` opens a session in the
    /// office's chat panel (for scripts/screenshots.py).
    func openFromArguments() {
        let args = CommandLine.arguments
        guard args.contains("--open") || args.contains("--policies") || args.contains("--deck-session") else { return }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            if let i = args.firstIndex(of: "--open"), args.indices.contains(i + 1) { selectedId = args[i + 1] }
            if let i = args.firstIndex(of: "--chat"), args.indices.contains(i + 1) { officeChatId = args[i + 1] }
            showPolicies = args.contains("--policies")
        }
        // The screenshot copy can draw its own window to a file, where screencapture isn't allowed.
        if Bundle.main.bundleIdentifier?.hasSuffix(".demo") == true, let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { Self.snapshot(to: args[i + 1]) }
        }
        // `--deck-session <folder>` starts a session in Deck there, and each `--type <text>` is then typed
        // into its message box and sent, five seconds apart: a command's whole path, for trying it out.
        if Bundle.main.bundleIdentifier?.hasSuffix(".demo") == true, let i = args.firstIndex(of: "--deck-session"), args.indices.contains(i + 1) {
            // `--shots <folder>`: a picture 3 seconds after each, of the sheet if one is open.
            let shots = args.firstIndex(of: "--shots").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            let texts = args.indices.filter { args[$0] == "--type" && args.indices.contains($0 + 1) }.map { args[$0 + 1] }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                _ = startSession(in: args[i + 1], SessionLaunch(name: "demo"), inDeck: true, mode: .ask)
                for (k, text) in texts.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4 + Double(k) * 5) { [self] in
                        // "@click x y": a click in the open sheet, from its top left.
                        let click = text.split(separator: " ").compactMap { Double($0) }
                        if text.hasPrefix("@click "), click.count == 2 {
                            Self.click(x: click[0], y: click[1])
                        } else {
                            commandPanel = nil
                            composerInsert = text
                        }
                        if !text.hasPrefix("@") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Self.pressReturn() } }
                        if let shots {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) { Self.snapshot(to: "\(shots)/\(k).png", sheet: true) }
                        }
                    }
                }
            }
        }
        // And record frames (four a second, for about 24s) into a folder, for a short video.
        if Bundle.main.bundleIdentifier?.hasSuffix(".demo") == true, let i = args.firstIndex(of: "--frames"), args.indices.contains(i + 1) {
            let dir = args[i + 1]
            for k in 0..<96 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(k) * 0.25) {
                    Self.snapshot(to: "\(dir)/frame\(String(format: "%03d", k)).png")
                }
            }
        }
    }

    private static func click(x: Double, y: Double) {
        guard let main = NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else { return }
        let window = main.attachedSheet ?? main
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: window.frame.height - y), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
        }
    }

    private static func pressReturn() {
        guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                        isARepeat: false, keyCode: 36) { NSApp.postEvent(e, atStart: false) }
        }
    }

    /// Draws the main window's content into a PNG (scripts/screenshots.py's `--snapshot`).
    private static func snapshot(to path: String, sheet: Bool = false) {
        guard let main = NSApp.windows.filter(\.isVisible).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              case let window = sheet ? main.attachedSheet ?? main : main, let view = window.contentView else { return }
        // The window as it is on screen (an app may always capture its own windows); else drawn again,
        // which leaves out the sidebar's and toolbar's vibrancy.
        let rep: NSBitmapImageRep
        if let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
            rep = NSBitmapImageRep(cgImage: image)
        } else if let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: drawn)
            rep = drawn
        } else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Opens a routine in the main window, at its newest run.
    func openRoutine(_ id: String) {
        showRoutines = false
        selectedId = "routine:\(id)"
        bringToFront()
    }

    /// The open session counts as read while Deck is in front.
    func markSeen() {
        guard NSApp?.isActive == true, let s = session(openId), s.isLive, unread(s) > 0 || seenAt[s.sessionId] == nil else { return }
        seenAt[s.sessionId] = Date()
        // Keep the newest few hundred.
        if seenAt.count > 400 { seenAt = Dictionary(uniqueKeysWithValues: seenAt.sorted { $0.value > $1.value }.prefix(300).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(seenAt.mapValues(\.timeIntervalSince1970), forKey: "seenAt")
        updateBadge()
    }

    private func updateBadge() {
        let n = waitingCount + unreadTotal + routines.unread
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    /// Sessions in sidebar order, for keyboard navigation.
    var ordered: [Session] { SessionNav.ordered(live: live, recent: backgroundEnded + recent) }

    func isAnswered(_ s: Session) -> Bool { SessionNav.isAnswered(at: answered[s.id]) }

    /// Answers a session's prompt by pressing a key in its terminal (enter = allow, escape = deny),
    /// only if it's still the prompt you saw (`expectedSince` defaults to the one on screen).
    func respond(_ s: Session, key: String, expectedSince: Double? = nil) {
        guard !refuseBackground(s) else { return }
        answered[s.id] = Date()
        let since = expectedSince ?? s.statusStamp
        Task {
            do {
                try await Ghostty.press(key: key, on: s, expectedSince: since)
            } catch {
                noteDetached(s, error)
                answered[s.id] = nil
                lastError = error.localizedDescription
            }
        }
    }

    /// Answers a permission prompt from the keyboard, from any app: the selected session if it's
    /// waiting, otherwise the one that has waited longest. Repeat to work through the queue.
    func respondToNext(allow: Bool) {
        guard let (target, remaining) = SessionNav.approvalTarget(live: live, selected: selectedId,
                                                                   isAnswered: isAnswered) else {
            HUD.show("Nothing waiting", symbol: "checkmark.circle", tint: Color.secondary)
            return
        }
        guard target.canDrive else {
            HUD.show("Open this one to answer", detail: "\(target.displayTitle) is a background session with no terminal",
                     symbol: "moon.stars", tint: Theme.waiting)
            return
        }
        // Never approve blind: Deck must know exactly what's being asked.
        guard PromptGuard.canAnswerHere(target) else {
            HUD.show("Answer this one in the terminal", detail: "\(target.displayTitle): Deck can't see what it's asking",
                     symbol: "exclamationmark.triangle.fill", tint: Theme.waiting)
            return
        }
        respond(target, key: allow ? "enter" : "escape")
        let message = SessionNav.approvalMessage(for: target, allow: allow, remaining: remaining)
        HUD.show(message.title, detail: message.detail,
                 symbol: allow ? "checkmark.circle.fill" : "xmark.circle.fill",
                 tint: allow ? Theme.success : Theme.danger)
    }

    /// Folders you've run Claude in (running first, then recent), that still exist.
    var projectFolders: [String] {
        SessionNav.projectFolders(live: live, recent: recent)
            .filter { var dir: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &dir) && dir.boolValue }
    }

    /// Starts Claude in a folder, new or as a fork of `source`: in Deck (`inDeck`, else your New
    /// Session default) or in a Ghostty window. Remote Control needs a terminal, so it's always Ghostty.
    @discardableResult
    func startSession(in folder: String, _ options: SessionLaunch, forking source: Session? = nil, inDeck: Bool? = nil,
                      mode: PermissionMode? = nil) -> String {
        var launch = options
        launch.sessionId = UUID().uuidString.lowercased()
        claimSeat(for: launch.sessionId!)
        launch.fork = source?.sessionId
        if let url = source?.transcriptURL { forkedFrom[launch.sessionId!] = url }
        if (inDeck ?? newSessionInDeck) && !launch.remoteControl {
            let headless = HeadlessLaunch(sessionId: launch.sessionId!, fork: launch.fork, name: launch.name,
                                          addDirs: [AttachmentStore.dir.path], mode: mode ?? newSessionMode)
            do {
                try deckRuns.start(in: folder, headless, firstMessage: launch.prompt)
                showStarted(launch.sessionId!)
                HUD.show(source.map { "Forked \($0.displayTitle)" } ?? "Started Claude in Deck", detail: Theme.shortPath(folder),
                         symbol: source != nil ? "arrow.triangle.branch" : "plus.circle.fill", tint: Theme.accent)
                refresh()
            } catch {
                lastError = error.localizedDescription
            }
            return launch.sessionId!
        }
        let start = StartingSession(sessionId: launch.sessionId!, folder: folder, name: launch.name, at: Date())
        starting = start
        Task {
            do {
                let terminal = try await Ghostty.newSession(in: folder, launch)
                guard starting?.sessionId == start.sessionId else { return }
                starting?.terminal = terminal
                // The new Ghostty window has the focus, and keeps it until Claude is running: it may
                // first ask something there (trust this folder, sign in). Deck comes back once
                // Claude Code registers the session (see `apply`).
                HUD.show(source.map { "Forking \($0.displayTitle)" } ?? (launch.remoteControl ? "Starting Claude with Remote Control" : "Starting Claude"),
                         detail: "\(Theme.shortPath(folder)) · answer any question in the terminal",
                         symbol: source != nil ? "arrow.triangle.branch" : launch.remoteControl ? "iphone.radiowaves.left.and.right" : "plus.circle.fill",
                         tint: Theme.accent)
                refresh()
                // Re-check once it should have started, so the sidebar shows it's waiting on you.
                try? await Task.sleep(for: .seconds(StartingSession.loadingFor + 0.2))
                refresh()
            } catch {
                starting = nil
                lastError = error.localizedDescription
            }
        }
        return launch.sessionId!
    }

    /// Stops the session's current step.
    func interrupt(_ s: Session) {
        guard !refuseBackground(s) else { return }
        // A session Deck runs sends what you'd queued once the turn stops.
        let queued = s.isDeckRun ? held(s).count : 0
        Task {
            do {
                try await Ghostty.interrupt(s)
                HUD.show("Stopped", detail: queued == 0 ? s.displayTitle : queued == 1 ? "Sending your queued message next"
                         : "Sending your \(queued) queued messages next", symbol: "stop.circle.fill", tint: Theme.danger)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Takes one message back out of Claude's queue.
    func removeQueued(_ text: String, in s: Session, model: TranscriptModel) {
        guard !removingQueued else { return }
        removingQueued = true
        let queued = model.queued, pullBacks = model.pullBacks
        Task {
            defer { removingQueued = false }
            do {
                try await Ghostty.removeQueued(text, from: queued, in: s) { model.pullBacks > pullBacks }
                HUD.show("Removed from the queue", detail: s.displayTitle, symbol: "xmark.circle.fill", tint: Theme.accent)
            } catch { lastError = error.localizedDescription }
        }
    }

    /// Moves what Claude is waiting on to the background, so it can carry on.
    func background(_ s: Session) {
        guard !refuseBackground(s) else { return }
        Task {
            do {
                try await Ghostty.background(s)
                HUD.show("Moved to the background", detail: s.displayTitle, symbol: "arrow.down.right.square.fill", tint: Theme.accent)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Quits and resumes the session in its terminal so new skills and MCP servers load. It keeps
    /// its place in the list (and its ⌘ number) throughout.
    func restart(_ s: Session) {
        guard !s.isBackground else { lastError = Self.backgroundRefusal; return }
        guard restarting == nil else {
            lastError = "Another session is restarting. Try again in a moment."
            return
        }
        restarting = RestartTicket(session: s, at: Date())
        HUD.show("Restarting", detail: s.displayTitle, symbol: "arrow.clockwise.circle.fill", tint: Theme.accent)
        Task {
            do {
                try await Ghostty.restart(s)
            } catch {
                restarting = nil
                lastError = error.localizedDescription
                refresh()
            }
        }
    }

    /// `/cd`: carries the conversation on in another folder. Claude Code has no request for it, so the
    /// session restarts there, in its place in the list.
    func move(_ s: Session, to folder: String) {
        guard restarting == nil else { lastError = "Another session is restarting. Try again in a moment."; return }
        restarting = RestartTicket(session: s, at: Date())
        HUD.show("Moving to \(Theme.shortPath(folder))", detail: s.displayTitle, symbol: "folder.fill", tint: Theme.accent)
        Task {
            do { try await DeckRunDriver.restart(s, in: folder) } catch {
                restarting = nil
                lastError = error.localizedDescription
            }
            refresh()
        }
    }

    /// Ends the session: asks first if Claude is working or waiting on you, since that's cut short.
    func requestEnd(_ s: Session) {
        if s.status == .busy || s.status == .waiting || s.status == .background { endTarget = s } else { end(s) }
    }

    /// Quits Claude in its terminal and closes the terminal. The session stays resumable.
    func end(_ s: Session) {
        Task {
            await endNow(s)
            refresh()
        }
    }

    /// Ends the session and waits for it. True once it has ended.
    @discardableResult
    private func endNow(_ s: Session) async -> Bool {
        guard !s.isBackground else { lastError = Self.backgroundRefusal; return false }
        guard s.isLive, !ending.contains(s.sessionId) else { return false }
        ending.insert(s.sessionId)
        endedByDeck.insert(s.sessionId)
        HUD.show("Ending session", detail: s.displayTitle, symbol: "xmark.circle.fill", tint: Theme.accent)
        defer { ending.remove(s.sessionId) }
        do {
            try await Ghostty.end(s)
            HUD.show("Session ended", detail: s.displayTitle, symbol: "checkmark.circle.fill", tint: Theme.accent)
            return true
        } catch {
            endedByDeck.remove(s.sessionId)
            lastError = error.localizedDescription
            return false
        }
    }

    static let backgroundRefusal = "This is a background session (claude --bg). It has no terminal, so Deck can't do that here. Click Open to attach a window to it first."

    /// A background session has no terminal: says so instead of acting. True when refused.
    private func refuseBackground(_ s: Session) -> Bool {
        guard !s.canDrive else { return false }
        lastError = Self.backgroundRefusal
        return true
    }

    /// Stops a command Claude left running in the background (and everything it started).
    func stopTask(_ task: BackgroundTask, in s: Session) {
        Task.detached {
            let stopped = BackgroundTasks.stop(task)
            await MainActor.run {
                if stopped {
                    HUD.show("Stopped", detail: task.command, symbol: "stop.circle.fill", tint: Theme.danger)
                } else {
                    self.lastError = "\(task.command) had already stopped."
                }
                self.refresh()
            }
        }
    }

    /// Stops a command or agent a session Deck runs has in the background (Claude Code's `stop_task`).
    func stopDeckTask(_ task: DeckTask, in s: Session) {
        do {
            try DeckRunDriver.stopTask(task.id, in: s)
            HUD.show("Stopping", detail: task.description.isEmpty ? s.displayTitle : task.description,
                     symbol: "stop.circle.fill", tint: Theme.danger)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Remote Control you've just switched, by session id, shown until the session's record agrees.
    private(set) var remoteSwitching: [String: Bool] = [:]

    /// Whether the session is (or is about to be) connected with Remote Control.
    func isRemote(_ s: Session) -> Bool { remoteSwitching[s.sessionId] ?? (s.remoteURL != nil) }

    /// Connects or disconnects a running session with Remote Control, so you can drive it from the
    /// Claude app or claude.ai. Checks the session's record afterwards and says if it didn't take.
    func setRemote(_ s: Session, on: Bool) {
        guard !refuseBackground(s), remoteSwitching[s.sessionId] == nil else { return }
        remoteSwitching[s.sessionId] = on
        Task {
            do {
                try await Ghostty.setRemoteControl(on, for: s)
                for _ in 0..<16 {
                    try? await Task.sleep(for: .milliseconds(500))
                    refresh()
                    if session(s.sessionId).map({ ($0.remoteURL != nil) == on }) ?? true { break }
                }
                if let now = session(s.sessionId), (now.remoteURL != nil) != on {
                    lastError = "Remote Control didn't turn \(on ? "on" : "off"). Check the session's terminal."
                } else {
                    HUD.show(on ? "Remote Control on" : "Remote Control off", detail: s.displayTitle,
                             symbol: on ? "iphone.radiowaves.left.and.right" : "iphone.slash", tint: Theme.accent)
                }
            } catch {
                lastError = error.localizedDescription
            }
            remoteSwitching[s.sessionId] = nil
        }
    }

    /// Picks a markdown, PDF, image or web page to open in Deck, starting in the open session's folder.
    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["md", "markdown", "pdf", "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "html", "htm"]
            .compactMap { UTType(filenameExtension: $0) }
        if let s = session(selectedId) { panel.directoryURL = URL(fileURLWithPath: s.cwd) }
        panel.prompt = "Open in Deck"
        bringToFront()
        if panel.runModal() == .OK, let url = panel.url { viewing = ViewedFile(url: url) }
    }

    /// Brings up the terminal of a session that's still starting, to answer what it's asking.
    func openStartingTerminal() {
        guard let id = starting?.terminal else { return }
        Task {
            do { try await Ghostty.focus(terminal: id) } catch {
                starting = nil
                lastError = "That terminal was closed, so the session didn't start. Start it again from New Session."
            }
        }
    }

    /// Stops waiting for a session that won't start (its terminal was closed or answered "no").
    func forgetStarting() { starting = nil }

    func openTerminal(_ s: Session) {
        // A session Deck runs has no terminal: its place is here.
        if s.isDeckRun {
            selectedId = s.id
            bringToFront()
            return
        }
        guard !refuseBackground(s) else { return }
        Task {
            do { try await Ghostty.focus(s) } catch { noteDetached(s, error); lastError = error.localizedDescription }
        }
    }

    /// Your answer to a prompt in a session Deck runs: a question's picks, a plan decision, or a
    /// deny with a reason. Only from what you clicked.
    func answer(_ s: Session, _ answer: PermissionAnswer) {
        answered[s.id] = Date()
        do {
            try DeckRunDriver.answer(answer, for: s)
        } catch {
            answered[s.id] = nil
            lastError = error.localizedDescription
        }
    }

    /// The messages you sent while Claude was working that it hasn't read yet.
    func held(_ s: Session) -> [String] {
        deckRuns.run(for: s.sessionId)?.state.queued.map(\.text) ?? []
    }

    /// Ends a session Deck runs and resumes it in a Ghostty window. Only between turns.
    func moveToGhostty(_ s: Session) {
        guard s.isDeckRun, s.isLive else { return }
        guard s.status == .idle else { lastError = "Claude is working or waiting on you. Move it once it's idle."; return }
        HUD.show("Moving to Ghostty", detail: s.displayTitle, symbol: "apple.terminal", tint: Theme.accent)
        Task {
            await DeckRunDriver.end(s)
            DeckRuns.forget(s.sessionId)
            var inTerminal = s
            inTerminal.isDeckRun = false
            do { try await Ghostty.resume(inTerminal) } catch { lastError = error.localizedDescription }
            lastRecentScan = .distantPast
            refresh()
        }
    }

    /// Ends a session running in Ghostty and resumes it in Deck. Only between turns. Asks first
    /// which mode to run it in.
    func moveIntoDeck(_ s: Session) {
        guard !s.isDeckRun, s.isLive, !s.isBackground else { return }
        guard s.status == .idle else { lastError = "Claude is working or waiting on you. Move it once it's idle."; return }
        modeAsk = ModeAsk(session: s, moving: true, suggested: SessionLoader.lastPermissionMode(s.transcriptURL) ?? newSessionMode)
    }

    /// Resumes an ended session in Deck, once you've said which mode to run it in.
    func resumeInDeck(_ s: Session) {
        modeAsk = ModeAsk(session: s, moving: false, suggested: SessionLoader.lastPermissionMode(s.transcriptURL) ?? newSessionMode)
    }

    /// The mode sheet's answer: does the resume or move it was asked for.
    func answerModeAsk(_ mode: PermissionMode?) {
        guard let ask = modeAsk else { return }
        modeAsk = nil
        guard let mode else { return }
        let s = ask.session
        if ask.moving {
            HUD.show("Moving into Deck", detail: s.displayTitle, symbol: "rectangle.stack", tint: Theme.accent)
            Task {
                guard await endNow(s) else { return }
                resume(s, inDeckWith: mode)
            }
        } else {
            resume(s, inDeckWith: mode)
        }
    }

    private func resume(_ s: Session, inDeckWith mode: PermissionMode) {
        var ours = s
        ours.isDeckRun = true
        do {
            try DeckRunDriver.resume(ours, mode: mode)
            selectedId = s.id
            refresh()
        } catch { lastError = error.localizedDescription }
    }

    /// Switches a running Deck session's mode (Auto, Ask…).
    func setMode(_ s: Session, _ mode: PermissionMode) {
        guard let run = deckRuns.run(for: s.sessionId), run.running else { return }
        run.setMode(mode)
        HUD.show("Mode: \(mode.label)", detail: s.displayTitle, symbol: "hand.raised", tint: Theme.accent)
    }

    /// Resumes an ended session in a Ghostty window, even one Deck ran.
    func resumeInGhostty(_ s: Session) {
        var inTerminal = s
        inTerminal.isDeckRun = false
        DeckRuns.forget(s.sessionId)
        Task {
            do { try await Ghostty.resume(inTerminal) } catch { lastError = error.localizedDescription }
        }
    }

    /// Resumes the sessions that were running in Deck when it last quit (or forgets them): in
    /// `mode`, or each in the one it last ran in when nil.
    func answerResumeOffer(resume: Bool, mode: PermissionMode? = nil) {
        let offer = resumeOffer
        resumeOffer = []
        DeckRuns.setResumeOnLaunch([])
        guard resume else { return }
        for run in offer {
            do {
                let last = SessionLoader.lastPermissionMode(ClaudePaths.transcript(for: run.sessionId, cwd: run.cwd))
                try deckRuns.start(in: run.cwd, HeadlessLaunch(sessionId: run.sessionId, resume: true, name: run.name ?? "",
                                                               addDirs: [AttachmentStore.dir.path], mode: mode ?? last))
            } catch { lastError = error.localizedDescription }
        }
        refresh()
    }

    func select(offset: Int) {
        // Only the rows the sidebar shows: a closed Recent section is stepped over.
        let expanded = UserDefaults.standard.bool(forKey: SessionNav.recentExpandedKey)
        let shown = SessionNav.shownRecent(recent, expanded: expanded, selected: selectedId)
        let rows = SessionNav.ordered(live: live, recent: backgroundEnded + shown)
        if let id = SessionNav.step(rows, from: selectedId, by: offset) { selectedId = id }
    }

    func selectNextWaiting() {
        if let id = SessionNav.nextWaiting(live, after: selectedId, unread: { self.unread($0) }) { selectedId = id }
    }

    /// Shows a file in Deck's viewer, in front (a `claudedeck://preview` link).
    func preview(_ file: URL) {
        bringToFront()
        viewing = ViewedFile(url: file)
    }

    func bringToFront(switcher: Bool = false) {
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
        if switcher { showSwitcher = true }
    }

    func session(_ id: String?) -> Session? {
        guard let id else { return nil }
        return live.first { $0.id == id } ?? backgroundEnded.first { $0.id == id } ?? recent.first { $0.id == id }
            ?? opened.first { $0.id == id }
    }

    /// Opens a session at a moment (or its latest part when there's no offset), bringing Deck forward.
    /// `stub` stands in for a session that's neither running nor recent.
    func open(_ target: FocusTarget, stub: Session?) {
        if session(target.sessionId) == nil, let stub { opened.append(stub) }
        guard session(target.sessionId) != nil else { return }
        focus = target.offset == nil ? nil : target
        detailTab = .conversation
        showHistory = false
        selectedId = target.sessionId
        bringToFront()
    }

    private var titleCache: [String: TitleInfo] = [:]
    private var previousStatus: [String: SessionStatus] = [:]
    private var lastRecentScan = Date.distantPast
    private var timer: Timer?
    private var watcher: FileWatcher?
    /// One watcher per live session record; Claude Code rewrites these in place on status changes.
    private var recordWatchers: [Int32: FileWatcher] = [:]
    private var refreshPending = false

    private func askForNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            DebugLog.write("notifications granted=\(granted) error=\(String(describing: error))")
            if CommandLine.arguments.contains("--test-notification") {
                let c = UNMutableNotificationContent()
                c.title = "Claude Deck test"
                c.body = "If you see this, notifications work."
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "test", content: c, trigger: nil)) { err in
                    DebugLog.write("test notification add error=\(String(describing: err))")
                }
            }
        }
    }

    func start() {
        AttachmentStore.purge()
        startDeckRuns()
        routines.onChange = { [weak self] in
            guard let self else { return }
            updateBadge()
            RoutinePopup.shared.update(store: self)
        }
        // A flip to red or green (or a deploy) goes to the coordinator with the rest of the fleet's news.
        ci.onAlert = { [weak self] alert in
            guard let self, let s = live.first(where: { $0.cwd == alert.folder }) else { return }
            reportCI(s, FleetDigest.ciText(alert.flip, pr: alert.status.pr?.number))
            updateBadge()
        }
        routines.isOpen = { [weak self] in NSApp?.isActive == true && self?.selectedId == "routine:\($0)" }
        routines.start()
        // scripts/screenshots.py runs a copy under its own bundle id, which mustn't ask for anything.
        if Bundle.main.bundleIdentifier?.hasSuffix(".demo") != true { askForNotifications() }
        refresh()
        // The directory changes when sessions start or exit.
        watcher = FileWatcher(url: ClaudePaths.sessions, events: [.write]) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        listAgents()
        agentTimer = Timer.scheduledTimer(withTimeInterval: BackgroundAgents.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.listAgents() }
        }
        // Coming back to Deck counts as reading the open session.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.markSeen() }
        }
    }

    /// Re-reads which calls a policy allowed, when the policy log has changed.
    private func refreshPolicyAllowed() {
        let date = try? Policies.logURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard date != policyLogDate else { return }
        policyLogDate = date
        Task.detached(priority: .utility) {
            let allowed = Policies.allowedCalls(Policies.recent(limit: 2000), settings: Policies.load())
            await MainActor.run { if self.policyAllowed != allowed { self.policyAllowed = allowed } }
        }
    }

    /// Hooks up the sessions Deck runs, and offers back any that were running when Deck last quit.
    /// The session's terminal: opens (starting your shell) or hides the drawer.
    func toggleTerminal(_ s: Session) {
        let hub = TerminalHub.shared
        if hub.open.contains(s.sessionId) {
            hub.open.remove(s.sessionId)
        } else {
            _ = hub.terminal(for: s)
            hub.open.insert(s.sessionId)
        }
    }

    /// `!command` in the message box: runs it in the session's terminal (not sent to Claude).
    func runInTerminal(_ command: String, for s: Session) {
        let t = TerminalHub.shared.terminal(for: s)
        TerminalHub.shared.open.insert(s.sessionId)
        Task {
            let readyBy = Date().addingTimeInterval(10)
            while !t.ready && Date() < readyBy { try? await Task.sleep(for: .milliseconds(100)) }
            t.runForYou(command)
        }
    }

    /// A finished command and what it printed, sent to Claude as your message.
    func sendTerminalOutput(_ b: TerminalBlock, to s: Session) {
        let output = b.output.count > TerminalReport.limit ? "… (earlier output cut)\n" + String(b.output.suffix(TerminalReport.limit)) : b.output
        let text = "\(b.by == .claude ? "You ran this in my terminal" : "I ran this in my terminal"):\n$ \(b.command)\n```\n\(output)\n```\n(exit code \(b.exitCode ?? 0))"
        Task {
            do { try await send(text, to: s) } catch { lastError = error.localizedDescription }
        }
    }

    private func startDeckRuns() {
        TerminalHub.shared.listen()
        TerminalHub.shared.onYourTurn = { [weak self] sessionId, command in
            HUD.show("Your turn in the terminal", detail: "\(command) is waiting for you", symbol: "hand.point.down.fill", tint: Theme.waiting)
            if self?.selectedId != sessionId { NSSound(named: "Ping")?.play() }
        }
        TerminalHub.shared.onPreview = { [weak self] sessionId, file in
            guard let self else { return }
            // On screen: open it, as `open` would. Elsewhere it waits, as a thumbnail in that conversation.
            if selectedId == sessionId && NSApp.isActive {
                viewing = ViewedFile(url: file)
            } else {
                let name = session(sessionId)?.displayTitle ?? "A session"
                HUD.show("\(name) is showing you \(file.lastPathComponent)", detail: "It's in that conversation",
                         symbol: "eye", tint: Theme.accent)
            }
        }
        deckRuns.onChange = { [weak self] in self?.scheduleRefresh() }
        deckRuns.onExited = { [weak self] in
            // Straight into Recent, rather than at the next scan.
            self?.lastRecentScan = .distantPast
            self?.scheduleRefresh()
        }
        deckRuns.onCrash = { [weak self] name, detail in
            self?.lastError = "\(name) stopped unexpectedly. \(detail)"
        }
        deckRuns.onFailure = { [weak self] message in
            self?.lastError = message
        }
        resumeOffer = DeckRuns.toResume
        // Reading your shell's PATH takes a moment: do it now, not when the first session starts.
        Task.detached(priority: .utility) { _ = DeckRunHost.path }
    }

    /// Coalesces bursts of file events into one refresh.
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshPending = false
                self?.refresh()
            }
        }
    }

    func refresh() {
        let scanRecent = Date().timeIntervalSince(lastRecentScan) > 20
        if scanRecent { lastRecentScan = Date() }
        let cache = titleCache
        let agents = agents, attached = attached
        // Sessions Deck runs: their state from Deck's own connection to them, read here on the main actor.
        let runs = deckRuns.snapshots
        refreshPolicyAllowed()
        Task.detached(priority: .utility) {
            let (loaded, liveUpdates) = SessionLoader.loadLive(cache: cache)
            let (terminal, exited, exitedUpdates) = BackgroundAgents.merge(live: loaded, agents: agents, cache: cache, attached: attached)
            var updates = liveUpdates.merging(exitedUpdates) { a, _ in a }
            var ours: [Session] = []
            for run in runs {
                let (s, update) = SessionLoader.deckRun(run, cache: cache)
                if let update, let path = s.transcriptURL?.path { updates[path] = update }
                ours.append(s)
            }
            let live = (terminal + ours).sorted(by: SessionLoader.startOrder)
            let recent = scanRecent
                ? SessionLoader.loadRecent(excluding: Set(live.map(\.sessionId)), cache: cache, deckRuns: DeckRuns.ids) : nil
            let allUpdates = updates
            await MainActor.run {
                self.apply(live: live, recent: recent, exited: exited, cacheUpdates: allUpdates)
            }
        }
    }

    // MARK: Background sessions

    /// The last `claude agents --json --all`: every session, background ones with their job state.
    private var agents: [AgentEntry] = []
    /// Background sessions Deck opened a window for (`claude attach`): driven through that window.
    private var attached: Set<String> = []
    /// The background session whose Remove is being confirmed.
    var removeTarget: Session?
    /// Background sessions being stopped or removed, by id.
    private(set) var backgroundBusy: Set<String> = []

    /// Opens a new Ghostty window in the session's folder running `claude attach <id>`. Once it's
    /// attached, its prompts are answered and messages typed through that window, and only that one.
    func openBackground(_ s: Session) {
        guard s.isBackground, s.isLive, let job = s.jobId, BackgroundAgents.isJobId(job) else {
            lastError = "This background session isn't running, so there's nothing to open."
            return
        }
        Task {
            // Already open: bring that window forward rather than attach a second one.
            if attached.contains(s.sessionId), (try? await Ghostty.focus(s)) != nil { return }
            do {
                _ = try await Ghostty.attach(s)
                attached.insert(s.sessionId)
                refresh()
                HUD.show("Opening \(s.displayTitle)", detail: "claude attach \(job)", symbol: "rectangle.portrait.and.arrow.forward",
                         tint: Theme.accent)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// `claude stop <id>`: stops the job; its conversation is kept.
    func stopBackground(_ s: Session) {
        runBackground(s, BackgroundAgents.stopArguments, done: "Stopped", symbol: "stop.circle.fill", tint: Theme.danger)
    }

    /// `claude rm <id>`: takes it off the list (Claude Code refuses if that would lose work, and says why).
    func removeBackground(_ s: Session) {
        runBackground(s, BackgroundAgents.removeArguments, done: "Removed", symbol: "trash.fill", tint: Theme.accent)
    }

    private func runBackground(_ s: Session, _ arguments: (String) -> [String]?, done: String, symbol: String, tint: Color) {
        guard let job = s.jobId, let args = arguments(job), !backgroundBusy.contains(s.sessionId) else { return }
        backgroundBusy.insert(s.sessionId)
        let folder = s.cwd
        Task.detached(priority: .userInitiated) {
            let result = ClaudeRunner.runWithStatus(args, in: folder)
            await MainActor.run {
                self.backgroundBusy.remove(s.sessionId)
                if result.status == 0 {
                    HUD.show(done, detail: s.displayTitle, symbol: symbol, tint: tint)
                } else {
                    let said = Safety.stripANSI(result.output).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.lastError = "claude \(args.joined(separator: " ")) didn't work" + (said.isEmpty ? "." : ":\n\n\(said)")
                }
                self.listAgents()
            }
        }
    }

    /// An attached background session's window has gone (closed, not just still starting `claude attach`):
    /// it can't be driven until it's opened again.
    private func noteDetached(_ s: Session, _ error: Error) {
        guard s.isBackground, attached.contains(s.sessionId), case Ghostty.Failure.background = error else { return }
        Task {
            guard await !Ghostty.attachWindowIsOpen(for: s.sessionId) else { return }
            attached.remove(s.sessionId)
            refresh()
        }
    }
    private var listingAgents = false
    private var agentTimer: Timer?

    /// scripts/screenshots.py's made-up `claude agents` output (`-demoAgents '[…]'`), only in its demo copy.
    nonisolated private static let demoAgents: String? = {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".demo") == true else { return nil }
        let args = CommandLine.arguments
        return args.firstIndex(of: "-demoAgents").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }()

    /// Lists the background sessions with `claude agents` off the main thread, and refreshes when
    /// the list changed. Without the command (or with an older one), there's simply nothing listed.
    func listAgents() {
        guard !listingAgents else { return }
        listingAgents = true
        Task.detached(priority: .utility) {
            let output: String? = if let demo = Self.demoAgents { demo } else {
                try? ClaudeRunner.run(BackgroundAgents.listArguments, in: NSHomeDirectory(), timeout: 10).get()
            }
            let entries = output.flatMap(BackgroundAgents.parse)
            await MainActor.run {
                self.listingAgents = false
                guard let entries, entries != self.agents else { return }
                self.agents = entries
                self.refresh()
            }
        }
    }

    private func apply(live newLive: [Session], recent newRecent: [Session]?, exited: [Session], cacheUpdates: [String: TitleInfo]) {
        for (k, v) in cacheUpdates { titleCache[k] = v }
        if exited != backgroundEnded { backgroundEnded = exited }
        for s in newLive where s.status == .waiting && previousStatus[s.id] != nil && previousStatus[s.id] != .waiting {
            notify(s)
        }
        previousStatus = Dictionary(newLive.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        // Keep an optimistic rename until the transcript reports it.
        let named = SessionNav.applyPendingNames(live: newLive, recent: newRecent ?? recent, pending: pendingNames)
        pendingNames = named.pending
        if let t = restarting {
            if let back = SessionNav.restarted(t, in: named.live) {
                if back.sessionId != t.session.sessionId {
                    restartedByDeck.insert(back.sessionId)
                    replacedByRestart.insert(t.session.sessionId)
                }
                slots[back.sessionId] = t.session.startedAt
                if selectedId == t.session.id { selectedId = back.id }
                restarting = nil
            } else if Date().timeIntervalSince(t.at) > 60 {
                restarting = nil
            }
        }
        slots = slots.filter { id, _ in named.live.contains { $0.sessionId == id } }
        let newLive = SessionNav.keepSlots(live: named.live, slots: slots, restarting: restarting)
        if newLive != live { live = newLive }
        updateFleet(newLive, exited: exited)
        // Select a session we just started (by the id it was given) once Claude Code registers it.
        // Wait for Ghostty to report the new terminal, so the session is bound to it.
        if let start = starting, let terminal = start.terminal {
            if let s = newLive.first(where: { $0.sessionId == start.sessionId }) {
                Ghostty.adopt(terminal, for: s.sessionId)
                showStarted(s.id)
                starting = nil
                // It's running: back to Deck, unless you've since moved on to another app.
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Ghostty.bundleId { bringToFront() }
            } else if start.phase() == .abandoned {
                starting = nil
            }
        }
        // Forget answers once the session has moved on (or after a timeout).
        answered = SessionNav.pruneAnswered(answered, live: newLive)
        // Captured requests hold full commands; delete them once their prompt is gone.
        let waitingIds = Set(newLive.filter { $0.status == .waiting }.map(\.sessionId))
        DispatchQueue.global(qos: .utility).async { PendingRequests.prune(keeping: waitingIds) }
        syncRecordWatchers(Set(newLive.compactMap(\.pid)))
        // A background session is listed as one (running, or under Background once it has exited), never
        // as a recent session to resume: resuming it would start a copy.
        let backgroundIds = Set(agents.filter(\.isBackground).compactMap(\.sessionId))
        if let newRecent {
            let liveIds = Set(newLive.map(\.id))
            recent = newRecent.filter { !liveIds.contains($0.id) && !backgroundIds.contains($0.id) }
            applyNames()
        } else if recent.contains(where: { backgroundIds.contains($0.id) }) {
            recent.removeAll { backgroundIds.contains($0.id) }
        }
        markSeen()
        updateBadge()
        comms.refresh(sessions: newLive)
        ci.refresh(sessions: newLive)
        board.refresh(coordinator: coordinator) { [weak self] in self?.lastError = $0 }
    }

    private func syncRecordWatchers(_ pids: Set<Int32>) {
        for pid in recordWatchers.keys where !pids.contains(pid) { recordWatchers[pid] = nil }
        for pid in pids where recordWatchers[pid] == nil {
            let url = ClaudePaths.sessions.appendingPathComponent("\(pid).json")
            recordWatchers[pid] = FileWatcher(url: url, events: [.write, .extend, .rename, .delete]) { [weak self] in
                MainActor.assumeIsolated {
                    // A rename/delete leaves this watcher on a dead file; drop it so the next sync re-creates it.
                    self?.recordWatchers[pid] = nil
                    self?.scheduleRefresh()
                }
            }
        }
    }

    private func notify(_ s: Session) {
        guard !isMuted(s) else { return }
        let text = NotificationText(for: s, icon: icon(s))
        let content = UNMutableNotificationContent()
        content.title = text.title
        if let subtitle = text.subtitle { content.subtitle = subtitle }
        content.body = text.body
        content.sound = .default
        // Identify the exact prompt, so a stale banner can't answer a newer one.
        content.userInfo = ["sessionId": s.sessionId, "since": s.statusStamp ?? 0]
        if text.isApproval && PromptGuard.canAnswerHere(s) { content.categoryIdentifier = Notifications.approvalCategory }
        DebugLog.write("notify \(s.displayTitle) approval=\(text.isApproval) buttons=\(content.categoryIdentifier == Notifications.approvalCategory) tool=\(s.pendingTool?.name ?? "unknown")")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: s.sessionId + "-\(Date().timeIntervalSince1970)", content: content, trigger: nil)) { err in
            if let err { DebugLog.write("notify add error=\(err)") }
        }
    }

}

/// A small diagnostic log at ~/Library/Caches/com.devenbhooshan.claudedeck/debug.log (last 200 lines).
enum DebugLog {
    static func write(_ message: String) {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.devenbhooshan.claudedeck/debug.log")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let lines = (old.split(separator: "\n").suffix(199).map(String.init)) + ["\(Date()) \(message)"]
        try? lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Where to open a session: the line of a message or event, and its text to point out.
struct FocusTarget: Equatable {
    let sessionId: String
    let offset: UInt64?
    let text: String?
    var id = UUID()
}

/// A session waiting to be resumed (or moved) into Deck until you pick its mode.
struct ModeAsk: Identifiable {
    let session: Session
    /// Moving a running Ghostty session (ends it there first), rather than resuming an ended one.
    let moving: Bool
    /// What it last ran in, else your New Session choice.
    let suggested: PermissionMode
    var id: String { session.id }
}
