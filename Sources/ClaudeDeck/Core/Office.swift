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
}

/// The office for a moment: who sits where, and how big it is.
struct OfficePlan: Equatable {
    var rooms: [OfficeRoom] = []
    var desks: [OfficeDesk] = []
    var back: [OfficeDesk] = []
    var placements: [String: OfficePlacement] = [:]
    /// The desk each solo session is at, to keep next time (sessions keep their desk).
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
        /// The desks solo sessions were at last time.
        var deskOf: [String: Int] = [:]
        /// Each session's new-session cards you haven't acted on.
        var ghosts: [String: [Handoff]] = [:]
    }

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

        var x = 0.0
        for (i, lead) in leads.enumerated() {
            let members = office.filter { input.spawnedBy[$0.sessionId] == lead.sessionId && !leadIds.contains($0.sessionId) }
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

        // Solo sessions keep last time's desk while it's free; newcomers take the lowest free one.
        let solo = office.filter { placements[$0.sessionId] == nil }
        var taken: [Int: String] = [:]
        for s in solo {
            if let d = input.deskOf[s.sessionId], d >= 0, taken[d] == nil { taken[d] = s.sessionId }
        }
        for s in solo where !taken.values.contains(s.sessionId) {
            taken[(0...).first { taken[$0] == nil }!] = s.sessionId
        }
        // Room for everyone and at least one empty desk, in whole rows.
        let needed = max((taken.keys.max() ?? -1) + 1, taken.count + 1)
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
