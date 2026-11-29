import Foundation

/// The office view: running sessions as people in an isometric office. Solo sessions sit at desks in
/// the open plan, a coordinator and the sessions it started share a meeting room, and background
/// sessions (`claude --bg`) work in the back office. This is the floor plan only (where everyone and
/// everything is, in tiles); OfficeView draws it.
///
/// Tiles: `x` runs to the right and down the screen, `y` to the left and down; `z` is height.
enum Office {
    /// The open plan has this many desks to a row.
    static let desksPerRow = 4
    /// Where the open plan starts, below the meeting rooms and the corridor.
    static let openY: Double = 9
    static let roomDepth: Double = 6
    static let deskPitch = CGSize(width: 2.6, height: 3.2)

    /// A point on the floor (or `z` above it), on screen, for tiles `tile` points wide (2:1 isometric).
    static func project(_ p: CGPoint, z: Double = 0, tile: Double) -> CGPoint {
        CGPoint(x: (p.x - p.y) * tile / 2, y: (p.x + p.y) * tile / 4 - z * tile / 2)
    }

    /// Back to front: things with a larger depth are drawn later, over the ones behind.
    static func depth(_ p: CGPoint) -> Double { p.x + p.y }

    /// Each project folder's own hue (0…1), so sessions in the same repo dress alike.
    static func hue(for folder: String) -> Double {
        let sum = folder.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        return Double(sum % 360) / 360
    }
}

/// How someone looks, from what their session is doing.
enum OfficePose: Equatable {
    /// Working: at the keyboard.
    case typing
    /// Needs you: up, turned to you, hand raised.
    case handRaised
    /// A background task is running: leaning back, waiting on it.
    case leaningBack
    /// Idle: relaxed, with a mug.
    case relaxed

    init(_ status: SessionStatus) {
        switch status {
        case .busy: self = .typing
        case .waiting: self = .handRaised
        case .background: self = .leaningBack
        case .idle, .ended: self = .relaxed
        }
    }
}

/// Which way someone sits: `away` from you (looking up the screen), `toward` you, or `right` (the
/// head of a meeting table, looking along it).
enum OfficeFacing: Equatable { case away, toward, right }

/// A seat someone sits in, or a ghost chair waits at.
struct OfficeSeat: Equatable {
    let at: CGPoint
    let facing: OfficeFacing
}

struct OfficeDesk: Equatable {
    let index: Int
    /// Its back-left corner; a desk is 2 × 1 tiles, its chair in front (+y).
    let origin: CGPoint
    var occupant: String?

    var seat: OfficeSeat { OfficeSeat(at: CGPoint(x: origin.x + 1, y: origin.y + 1.55), facing: .away) }
}

/// A meeting room: a team's lead at the head of the table, the sessions it started around it, and a
/// ghost chair for each session it has asked you to start.
struct OfficeRoom: Equatable {
    let index: Int
    let origin: CGPoint
    let size: CGSize
    var lead: String?
    var members: [String]
    var ghosts: [Handoff]

    /// Chairs down each side of the table.
    var perSide: Int { Self.perSide(members.count + ghosts.count) }
    static func perSide(_ people: Int) -> Int { max(2, (people + 1) / 2) }
    static func width(for people: Int) -> Double { Double(perSide(people) * 2 + 4) }

    /// The table: from the head's end to the far end, between the two rows of chairs.
    var table: CGRect { CGRect(x: origin.x + 2, y: origin.y + 2.4, width: Double(perSide * 2), height: 1.2) }

    var headSeat: OfficeSeat { OfficeSeat(at: CGPoint(x: origin.x + 1.3, y: origin.y + 3), facing: .right) }

    /// The `k`th chair after the head: far side and near side in turn, from the head's end.
    func seat(_ k: Int) -> OfficeSeat {
        let far = k % 2 == 0
        let x = origin.x + 3 + Double(k / 2) * 2
        return far ? OfficeSeat(at: CGPoint(x: x, y: origin.y + 1.9), facing: .toward)
                   : OfficeSeat(at: CGPoint(x: x, y: origin.y + 4.25), facing: .away)
    }
}

/// Something in the office you can click.
enum OfficeTarget: Equatable {
    case session(String)
    /// An empty desk: start a session there.
    case desk(Int)
    /// A session a lead asked you to start: start it.
    case ghost(Handoff)
    /// The empty meeting room: start a team there.
    case room(Int)
}

/// Where someone is.
struct OfficePlacement: Equatable {
    enum Place: Equatable { case desk(Int), room(Int, lead: Bool), back(Int) }
    let place: Place
    let seat: OfficeSeat

    /// Where they stand when they've got up to ask you something: beside the chair at a desk
    /// (the desk is in front of them), on the spot elsewhere.
    var standing: CGPoint { seat.facing == .away ? CGPoint(x: seat.at.x + 0.5, y: seat.at.y + 0.15) : seat.at }

    /// Where their feet are, which their name tag sits over: their chair, or where they stood up.
    func spot(standing up: Bool) -> CGPoint { up ? standing : seat.at }
}

/// The office for a moment: who sits where, and how big it is.
struct OfficePlan: Equatable {
    var rooms: [OfficeRoom] = []
    var desks: [OfficeDesk] = []
    var back: [OfficeDesk] = []
    var placements: [String: OfficePlacement] = [:]
    /// The desk each solo session is at.
    var deskOf: [String: Int] = [:]
    /// The floor, in tiles.
    var size: CGSize = .zero

    struct Input {
        var live: [Session]
        var coordinator: String? = nil
        /// Sessions you started a team with (they get a room even before anyone joins).
        var leads: [String] = []
        /// Session → the session that started it (from a new-session card).
        var spawnedBy: [String: String] = [:]
        /// Each session's new-session cards you haven't acted on.
        var ghosts: [String: [Handoff]] = [:]
        var now = Date()
    }

    /// A lead's message keeps the session it sent it to in its room this long.
    static let directedFor: TimeInterval = 86400

    init(_ input: Input) {
        let live = input.live.filter { $0.isLive }
        let back = live.filter(\.isBackground)
        let office = live.filter { !$0.isBackground }
        let officeIds = Set(office.map(\.sessionId))
        func isMember(_ s: Session) -> Bool {
            input.spawnedBy[s.sessionId].map { $0 != s.sessionId && officeIds.contains($0) } ?? false
        }
        // A lead: the coordinator, anyone you started a team with, anyone with a session it started
        // still running, and anyone with a new-session card waiting on you.
        var leadIds = Set(input.leads.filter(officeIds.contains))
        if let c = input.coordinator, officeIds.contains(c) { leadIds.insert(c) }
        for s in office where isMember(s) { leadIds.insert(input.spawnedBy[s.sessionId]!) }
        for (id, cards) in input.ghosts where officeIds.contains(id) && !cards.isEmpty { leadIds.insert(id) }
        // The coordinator's room first, then in the order they started; a lead is never also a member.
        let leads = office.filter { $0.sessionId == input.coordinator && leadIds.contains($0.sessionId) }
            + office.filter { $0.sessionId != input.coordinator && leadIds.contains($0.sessionId) }
        // Who directs each other session: the lead that started it, else the lead that last sent it a
        // message (by process, or by name) in the last day. Nobody else directs anyone.
        var director: [String: String] = [:]
        for s in office where !leadIds.contains(s.sessionId) {
            if isMember(s) { director[s.sessionId] = input.spawnedBy[s.sessionId]; continue }
            let recent = s.peers.filter { input.now.timeIntervalSince($0.at) < Self.directedFor }
            let latest = leads.compactMap { lead in recent.filter { $0.sent(by: lead) }.map(\.at).max().map { (lead.sessionId, $0) } }
                .max { $0.1 < $1.1 }
            director[s.sessionId] = latest?.0
        }

        var x = 0.0
        for (i, lead) in leads.enumerated() {
            let members = office.filter { director[$0.sessionId] == lead.sessionId }
            let ghosts = input.ghosts[lead.sessionId] ?? []
            let width = OfficeRoom.width(for: members.count + ghosts.count)
            let room = OfficeRoom(index: i, origin: CGPoint(x: x, y: 0), size: CGSize(width: width, height: Office.roomDepth),
                                  lead: lead.sessionId, members: members.map(\.sessionId), ghosts: ghosts)
            placements[lead.sessionId] = OfficePlacement(place: .room(i, lead: true), seat: room.headSeat)
            for (k, m) in room.members.enumerated() {
                placements[m] = OfficePlacement(place: .room(i, lead: false), seat: room.seat(k))
            }
            rooms.append(room)
            x += width
        }
        // Always one empty room, to start a team in.
        let spare = OfficeRoom.width(for: 0)
        rooms.append(OfficeRoom(index: leads.count, origin: CGPoint(x: x, y: 0), size: CGSize(width: spare, height: Office.roomDepth),
                                lead: nil, members: [], ghosts: []))
        x += spare

        // Solo sessions fill the desks from the left, in the order they started; the empty desks
        // stay together after them (when a session ends, the ones after it move up).
        let solo = office.filter { placements[$0.sessionId] == nil }
        let taken = Dictionary(uniqueKeysWithValues: solo.enumerated().map { ($0.offset, $0.element.sessionId) })
        // Room for everyone and at least one empty desk, in whole rows.
        let needed = taken.count + 1
        let count = (needed + Office.desksPerRow - 1) / Office.desksPerRow * Office.desksPerRow
        for i in 0..<count {
            let col = i % Office.desksPerRow, row = i / Office.desksPerRow
            // Desks come in pairs, with an aisle between the pairs.
            let origin = CGPoint(x: 1 + Double(col) * Office.deskPitch.width + (col >= 2 ? 0.8 : 0),
                                 y: Office.openY + Double(row) * Office.deskPitch.height)
            let desk = OfficeDesk(index: i, origin: origin, occupant: taken[i])
            if let id = taken[i] {
                placements[id] = OfficePlacement(place: .desk(i), seat: desk.seat)
                deskOf[id] = i
            }
            desks.append(desk)
        }
        let openWidth = 1 + Double(Office.desksPerRow) * Office.deskPitch.width + 0.8
        // The back office, beside the open plan, only when something runs there.
        for (i, s) in back.enumerated() {
            let desk = OfficeDesk(index: i, origin: CGPoint(x: openWidth + 1.5, y: Office.openY + Double(i) * Office.deskPitch.height),
                                  occupant: s.sessionId)
            placements[s.sessionId] = OfficePlacement(place: .back(i), seat: desk.seat)
            self.back.append(desk)
        }
        let rows = Double(count / Office.desksPerRow)
        let width = max(x, openWidth + (back.isEmpty ? 0 : 4.5))
        let depth = Office.openY + max(rows, Double(back.count)) * Office.deskPitch.height + 0.6
        size = CGSize(width: width, height: depth)
    }

    /// What's under a point on screen (relative to the floor's top corner, for tiles `tile` wide):
    /// the frontmost person, ghost chair, empty desk or empty room there.
    func hit(_ point: CGPoint, tile: Double) -> OfficeTarget? {
        var found: [(depth: Double, rank: Int, target: OfficeTarget)] = []
        func person(_ seat: OfficeSeat) -> CGRect {
            let foot = Office.project(seat.at, tile: tile)
            return CGRect(x: foot.x - tile * 0.32, y: foot.y - tile * 0.95, width: tile * 0.64, height: tile * 1.05)
        }
        for (id, p) in placements where person(p.seat).contains(point) {
            found.append((Office.depth(p.seat.at), 0, .session(id)))
        }
        for room in rooms {
            for (k, h) in room.ghosts.enumerated() {
                let seat = room.seat(room.members.count + k)
                if person(seat).contains(point) { found.append((Office.depth(seat.at), 0, .ghost(h))) }
            }
            if room.lead == nil, Self.floor(room.origin, room.size, tile: tile).contains(point) {
                found.append((Office.depth(room.origin), 2, .room(room.index)))
            }
        }
        for desk in desks where desk.occupant == nil {
            if Self.floor(desk.origin, CGSize(width: 2, height: 2), tile: tile).contains(point) {
                found.append((Office.depth(desk.origin), 1, .desk(desk.index)))
            }
        }
        // People and ghosts over desks over rooms; within those, the one in front.
        return found.min { ($0.rank, -$0.depth) < ($1.rank, -$1.depth) }?.target
    }

    /// The box on screen around a patch of floor.
    static func floor(_ origin: CGPoint, _ size: CGSize, tile: Double) -> CGRect {
        let corners = [origin, CGPoint(x: origin.x + size.width, y: origin.y), CGPoint(x: origin.x, y: origin.y + size.height),
                       CGPoint(x: origin.x + size.width, y: origin.y + size.height)].map { Office.project($0, tile: tile) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    /// The whole floor on screen, with headroom above for walls and people.
    func bounds(tile: Double) -> CGRect {
        Self.floor(.zero, size, tile: tile).insetBy(dx: -tile * 0.5, dy: 0).offsetBy(dx: 0, dy: -tile * 0.9)
            .union(Self.floor(.zero, size, tile: tile))
    }
}

extension Office {
    /// Each running session's new-session cards you haven't started or dismissed: its ghost chairs.
    /// A card Deck would only offer to copy (its text starts with `-`) gets no chair to start it from.
    static func ghosts(live: [Session], done: Set<String>) -> [String: [Handoff]] {
        var out: [String: [Handoff]] = [:]
        for s in live {
            let cards = s.handoffs.filter { $0.newSession && $0.isTypeable && !done.contains($0.key) }
            if !cards.isEmpty { out[s.sessionId] = cards }
        }
        return out
    }

    /// The line over someone's head, when there's something to say.
    static func caption(_ s: Session, now: Date = Date()) -> String? {
        switch s.status {
        case .waiting:
            return s.pendingTool.map { "\($0.name): \($0.summary)" } ?? "Needs you"
        case .busy:
            // Minutes, not seconds: it shouldn't tick.
            let since = s.statusSince.map { Format.ago($0, now: now) }
            return since.map { $0 == "now" ? "Working" : "Working · \($0)" } ?? "Working"
        case .background:
            return "Background task"
        case .idle, .ended:
            return nil
        }
    }
}

/// Keeps the office's labels from covering each other: each, in order of importance, takes its
/// own spot or the nearest free one a step up or down; one that's optional and finds none is left out.
enum OfficeLabels {
    struct Box: Equatable {
        /// Where it would like to be.
        var rect: CGRect
        /// Lower goes first (and is drawn on top).
        var priority: Int
        /// Left out rather than drawn over another.
        var optional = false
        /// Try moving up before down (labels over heads; tags under feet move down first).
        var prefersUp = true
    }

    /// Each box's final place, in the order given; nil for one left out.
    static func place(_ boxes: [Box], gap: Double = 3) -> [CGRect?] {
        var out = [CGRect?](repeating: nil, count: boxes.count)
        var placed: [CGRect] = []
        let order = boxes.indices.sorted { (boxes[$0].priority, $0) < (boxes[$1].priority, $1) }
        for i in order {
            let box = boxes[i]
            let step = box.rect.height + gap
            let moves: [Double] = box.prefersUp ? [0, -1, 1, -2, 2] : [0, 1, -1, 2, -2]
            let candidates = moves.map { box.rect.offsetBy(dx: 0, dy: $0 * step) }
            func overlap(_ r: CGRect) -> Double {
                placed.reduce(0) { sum, p in
                    let x = r.intersection(p)
                    return x.isNull ? sum : sum + x.width * x.height
                }
            }
            if let free = candidates.first(where: { overlap($0) == 0 }) {
                out[i] = free
            } else if !box.optional {
                out[i] = candidates.min { overlap($0) < overlap($1) }
            }
            if let r = out[i] { placed.append(r) }
        }
        return out
    }
}

extension PeerMessage {
    /// The newest message from each sender in transcript lines: Claude Code records another
    /// session's message with an origin of kind "peer" (on a meta user message, or a queued command
    /// when it arrived mid-turn), naming the sender and, when it verified it, the sender's process.
    static func all(in lines: [Data]) -> [PeerMessage] {
        var newest: [String: PeerMessage] = [:]
        for line in lines where line.range(of: Data(#""kind":"peer""#.utf8)) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let origin = (obj["origin"] ?? (obj["attachment"] as? [String: Any])?["origin"]) as? [String: Any],
                  origin["kind"] as? String == "peer", let name = origin["name"] as? String,
                  let at = (obj["timestamp"] as? String).flatMap(ISO8601DateFormatter.withFractions.date(from:)) else { continue }
            let body = (origin["body"] as? String ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let message = PeerMessage(name: name, pid: (origin["verifiedPeerPid"] as? NSNumber)?.int32Value, at: at,
                                      text: String(body.prefix(120)))
            if newest[name].map({ $0.at < at }) ?? true { newest[name] = message }
        }
        return newest.values.sorted { $0.at < $1.at }
    }

    /// `found` (from the transcript's tail) over `kept` (from before): newest per sender.
    static func merge(_ found: [PeerMessage], _ kept: [PeerMessage]) -> [PeerMessage] {
        var newest: [String: PeerMessage] = [:]
        for m in kept + found where newest[m.name].map({ $0.at < m.at }) ?? true { newest[m.name] = m }
        return newest.values.sorted { $0.at < $1.at }
    }
}

extension OfficePlan {
    /// The empty desk the next session sits at: the first one after everyone (they fill from the left).
    var nextDesk: Int? { desks.first { $0.occupant == nil }?.index }
}

/// How people get around: along the open plan's aisles, the corridor and through meeting-room
/// doors, by way of a hub inside the lobby door, so nobody walks through a desk, a table or glass.
enum OfficeRoute {
    /// Just inside the lobby door.
    static let hub = CGPoint(x: 0.6, y: Office.openY + 0.2)
    /// Outside the door: where newcomers come from and leavers go.
    static let outside = CGPoint(x: -0.8, y: Office.openY + 0.2)
    /// The corridor between the meeting rooms and the open plan.
    static let corridor = Office.roomDepth + 1.2

    /// From a spot in the office out to the hub.
    static func toHub(_ p: CGPoint, in plan: OfficePlan) -> [CGPoint] {
        if let room = plan.rooms.first(where: { p.y < Office.roomDepth && p.x >= $0.origin.x && p.x < $0.origin.x + $0.size.width }) {
            // Out of the room: along the lane behind the far chairs or in front of the near ones
            // (from the head of the table, round its end), to the door, into the corridor.
            let door = room.origin.x + room.size.width - 0.875
            let table = room.table
            var path: [CGPoint] = [p]
            if p.x < table.minX { path.append(CGPoint(x: room.origin.x + 0.6, y: p.y)) }
            let lane = p.y < table.midY && p.x >= table.minX ? table.minY - 1.0 : table.maxY + 1.15
            path.append(CGPoint(x: path.last!.x, y: lane))
            path += [CGPoint(x: door, y: lane), CGPoint(x: door, y: Office.roomDepth - 0.4), CGPoint(x: door, y: corridor),
                     CGPoint(x: hub.x, y: corridor), hub]
            return path
        }
        // From a desk: into the aisle in front of the chair, along it to the wall, up to the door.
        let aisle = p.y + 0.75
        return [p, CGPoint(x: p.x, y: aisle), CGPoint(x: hub.x, y: aisle), hub]
    }

    /// From one spot to another: out along a's way to the hub until it meets b's way, then in
    /// along b's (so within a room they meet at its door, not the lobby; along one aisle, directly).
    static func between(_ a: CGPoint, _ b: CGPoint, in plan: OfficePlan) -> [CGPoint] {
        var out = toHub(a, in: plan), back = toHub(b, in: plan)
        if out.count > 1, back.count > 1, out[1].y == back[1].y, out[1].y > Office.roomDepth {
            return tidy([a, out[1], back[1], b])
        }
        var meet = hub
        while out.count > 1, back.count > 1, out.last == back.last {
            meet = out.removeLast()
            back.removeLast()
        }
        return tidy(out + [meet] + back.reversed())
    }

    /// In from outside, to a spot.
    static func arriving(at p: CGPoint, in plan: OfficePlan) -> [CGPoint] { tidy([outside] + toHub(p, in: plan).reversed()) }

    /// From a spot out of the office.
    static func leaving(from p: CGPoint, in plan: OfficePlan) -> [CGPoint] { tidy(toHub(p, in: plan) + [outside]) }

    /// Without repeated points.
    static func tidy(_ points: [CGPoint]) -> [CGPoint] {
        points.reduce(into: []) { out, p in if out.last != p { out.append(p) } }
    }
}

/// Someone walking a route, at an unhurried pace.
struct OfficeWalk: Equatable {
    let points: [CGPoint]
    let start: Date
    /// Tiles a second.
    static let speed = 2.2

    var length: Double { zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } }
    var duration: TimeInterval { length / Self.speed }
    var end: Date { start.addingTimeInterval(duration) }

    /// Where they are at `date`, which way they face, and whether they've arrived.
    func at(_ date: Date) -> (point: CGPoint, facing: OfficeFacing, done: Bool) {
        var left = max(0, date.timeIntervalSince(start)) * Self.speed
        for (a, b) in zip(points, points.dropFirst()) {
            let d = hypot(b.x - a.x, b.y - a.y)
            if left < d {
                let f = left / d
                return (CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f), Self.facing(from: a, to: b), false)
            }
            left -= d
        }
        let last = points.last!
        let facing = points.count > 1 ? Self.facing(from: points[points.count - 2], to: last) : .toward
        return (last, facing, true)
    }

    /// Up the screen (-y) is away from you; along +x, to the right; otherwise toward you.
    static func facing(from a: CGPoint, to b: CGPoint) -> OfficeFacing {
        let dx = b.x - a.x, dy = b.y - a.y
        if abs(dy) >= abs(dx) { return dy < 0 ? .away : .toward }
        return dx > 0 ? .right : .toward
    }
}

/// One session going over to another's desk to deliver a message, shown one at a time.
struct OfficeVisit: Equatable {
    let from: String
    let to: String
    /// The message's first line.
    let text: String
    let at: Date

    /// How long they stand there talking.
    static let talk: TimeInterval = 3.5

    /// Where the visitor stands: beside the person they're talking to, on the side toward you.
    static func spot(beside seat: OfficeSeat) -> CGPoint { CGPoint(x: seat.at.x + 0.55, y: seat.at.y + 0.45) }

    /// Messages that arrived since `before`, between running sessions, oldest first: for each
    /// receiver, a message from a sender newer than the last one seen from them.
    static func new(before: [String: [PeerMessage]], live: [Session]) -> [OfficeVisit] {
        var out: [OfficeVisit] = []
        for receiver in live {
            guard let old = before[receiver.sessionId] else { continue }
            for m in receiver.peers where old.first(where: { $0.name == m.name }).map({ $0.at < m.at }) ?? true {
                guard let sender = live.first(where: { m.sent(by: $0) }), sender.sessionId != receiver.sessionId else { continue }
                out.append(OfficeVisit(from: sender.sessionId, to: receiver.sessionId, text: m.text, at: m.at))
            }
        }
        return out.sorted { $0.at < $1.at }
    }
}

extension PeerMessage {
    /// Whether `session` sent it: by process when Claude Code verified it, else by name.
    func sent(by session: Session) -> Bool {
        if let pid, let sender = session.pid { return pid == sender }
        let token = SessionAddress.token(name)
        return [session.name, session.displayTitle].compactMap { $0 }.contains { SessionAddress.token($0) == token }
    }
}
