import SwiftUI

/// What the office shows at one moment, gathered from the store so drawing never reaches into it.
struct OfficeSnapshot {
    var plan: OfficePlan
    var sessions: [String: Session]
    var icons: [String: String]
    var unread: [String: Int]
    var muted: Set<String>
    var coordinator: String?
    var hover: OfficeTarget?
    var open: String?
    var now: Date
    /// Who's walking this frame (to a new seat, in, or delivering a message), and where.
    var walking: [String: OfficeWalker] = [:]
    /// Who's on their way out.
    var leaving: [OfficeLeaver] = []
}

/// Draws the office: floors, walls and furniture back to front, then people, then the labels
/// and bubbles over everything so they're always readable.
struct OfficeRenderer {
    var pen: OfficePen
    let s: OfficeSnapshot
    let pal: OfficePalette
    /// Seconds, for the little motions (still when Reduce Motion is on).
    let t: Double
    var f: OfficeFrame { pen.f }
    var u: Double { pen.u }
    var plan: OfficePlan { s.plan }

    private var openWidth: Double { 1 + Double(Office.desksPerRow) * Office.deskPitch.width + 0.8 }
    private var roomsWidth: Double { plan.rooms.last.map { $0.origin.x + $0.size.width } ?? 0 }

    func draw() {
        floors()
        backWalls()
        // Everything standing on the floor, back to front.
        var items: [(depth: Double, draw: () -> Void)] = []
        func add(_ d: Double, _ draw: @escaping () -> Void) { items.append((d, draw)) }
        for room in plan.rooms { roomItems(room, add) }
        for desk in plan.desks { deskItems(desk, add) }
        for desk in plan.back { deskItems(desk, add, back: true) }
        decor(add)
        for (id, w) in s.walking {
            guard let session = s.sessions[id] else { continue }
            add(Office.depth(w.point)) { person(session, OfficeSeat(at: w.point, facing: w.facing), walking: true) }
        }
        for leaver in s.leaving {
            add(Office.depth(leaver.walker.point)) {
                var faded = self
                var ctx = pen.ctx
                ctx.opacity = leaver.alpha
                faded.pen = OfficePen(ctx: ctx, f: f)
                faded.person(leaver.session, OfficeSeat(at: leaver.walker.point, facing: leaver.walker.facing), walking: true)
            }
        }
        for item in items.sorted(by: { $0.depth < $1.depth }) { item.draw() }
        labels()
    }

    // MARK: Floors and walls

    private func floors() {
        let W = plan.size.width, D = plan.size.height
        pen.floor(0, 0, W, D, pal.wood)
        // Planks run along x across the open plan.
        var y = Office.openY - 1.5
        while y < D {
            var p = Path()
            p.move(to: f.pt(0, y)); p.addLine(to: f.pt(W, y))
            pen.ctx.stroke(p, with: .color(pal.plank), lineWidth: 1)
            y += 0.5
        }
        pen.floor(0, Office.roomDepth, W, Office.openY - Office.roomDepth - 0.6, pal.corridor)
        for room in plan.rooms {
            let carpet = room.lead == nil ? pal.spareCarpet : pal.carpets[room.index % pal.carpets.count]
            pen.floor(room.origin.x, 0, room.size.width, room.size.height, carpet)
            if room.lead == nil {
                pen.floorOutline(room.origin.x + 0.6, 0.6, room.size.width - 1.2, room.size.height - 1.2,
                                 pal.labelText.opacity(s.hover == .room(room.index) ? 0.55 : 0.18), width: 1.5, dash: [6, 5])
            }
        }
        // The lounge beyond the meeting rooms.
        if roomsWidth < W { pen.floor(roomsWidth, 0, W - roomsWidth, Office.roomDepth, pal.lounge) }
        // The back office's concrete.
        if !plan.back.isEmpty { pen.floor(openWidth + 0.6, Office.openY - 0.6, W - openWidth - 0.6, D - Office.openY + 0.6, pal.concrete) }
        // A doormat at the lobby door.
        pen.floor(0, Office.openY - 0.5, 0.9, 1.4, pal.dark ? Color.black.opacity(0.25) : Color(nsColor: Palette.hex(0xB9A58C)))
        // Under people: a ring for whoever needs you, and for what you're pointing at.
        for (id, p) in plan.placements {
            guard let session = s.sessions[id] else { continue }
            let at = anchor(session, p).point
            if session.status == .waiting {
                let pulse = 0.5 + 0.5 * sin(t * 4)
                ring(at, Theme.waiting.opacity(0.35 + 0.35 * pulse), r: 0.5 + 0.06 * pulse)
            }
            if s.hover == .session(id) || s.open == id { ring(at, Theme.accent.opacity(0.8), r: 0.48, width: 2.5) }
        }
        // Pointing at any empty desk lights up the one a new session takes: the next, after everyone.
        for desk in plan.desks where desk.index == plan.nextDesk && isDeskHover {
            pen.floor(desk.origin.x - 0.2, desk.origin.y - 0.2, 2.4, 2.3, Theme.accent.opacity(0.14))
            pen.floorOutline(desk.origin.x - 0.2, desk.origin.y - 0.2, 2.4, 2.3, Theme.accent.opacity(0.7), width: 1.5, dash: [5, 4])
        }
    }

    private var isDeskHover: Bool { if case .desk = s.hover { true } else { false } }

    /// Where someone's name tag and rings go: over them as they walk, else their seat (or the spot
    /// beside it where they stood up to ask you something). Whether they're on their feet.
    private func anchor(_ session: Session, _ p: OfficePlacement) -> (point: CGPoint, standing: Bool) {
        if let w = s.walking[session.sessionId] { return (w.point, true) }
        let up = session.status == .waiting
        return (p.spot(standing: up), up)
    }

    private func ring(_ at: CGPoint, _ color: Color, r: Double, width: Double = 3) {
        let c = f.pt(at)
        let rect = CGRect(x: c.x - r * u, y: c.y - r * u * 0.5, width: r * u * 2, height: r * u)
        pen.ctx.stroke(Path(ellipseIn: rect), with: .color(color), lineWidth: width)
    }

    private func backWalls() {
        let W = plan.size.width, D = plan.size.height, h = 2.4, t = 0.22
        // The back wall, with windows over each room and the lounge.
        pen.box(-t, -t, W + t, t, h: h, pal.wall)
        pen.box(-t, 0, t, D, h: h, pal.wall)
        var x = 0.8
        while x + 1.6 < W {
            window(x, 1.6)
            x += 2.4
        }
        // The lobby door, on the left wall at the open plan.
        let y0 = Office.openY - 0.4, y1 = y0 + 1.2
        pen.poly([f.pt(0, y0, 0), f.pt(0, y1, 0), f.pt(0, y1, 1.8), f.pt(0, y0, 1.8)], pal.dark ? Color(nsColor: Palette.hex(0x5C4A3A)) : Color(nsColor: Palette.hex(0x9C7752)))
        pen.poly([f.pt(0, y0 + 0.08, 0.05), f.pt(0, y1 - 0.08, 0.05), f.pt(0, y1 - 0.08, 1.72), f.pt(0, y0 + 0.08, 1.72)],
                 pal.window.opacity(0.55))
        // A clock on the left wall, by the rooms.
        let c = f.pt(0, 3.0, 1.75)
        pen.ctx.fill(Path(ellipseIn: CGRect(x: c.x - u * 0.13, y: c.y - u * 0.16, width: u * 0.26, height: u * 0.32)), with: .color(pal.counter.top))
        pen.ctx.stroke(Path(ellipseIn: CGRect(x: c.x - u * 0.13, y: c.y - u * 0.16, width: u * 0.26, height: u * 0.32)), with: .color(pal.ink.opacity(0.6)), lineWidth: 1.2)
        var hand = Path(); hand.move(to: c); hand.addLine(to: CGPoint(x: c.x + u * 0.04, y: c.y - u * 0.1))
        pen.ctx.stroke(hand, with: .color(pal.ink), lineWidth: 1.2)
    }

    /// A window on the back wall (its face is the wall's +y face, at y = 0).
    private func window(_ x: Double, _ w: Double) {
        pen.poly([f.pt(x, 0, 0.95), f.pt(x + w, 0, 0.95), f.pt(x + w, 0, 2.05), f.pt(x, 0, 2.05)], pal.dark ? pal.ink : pal.wall.side)
        pen.poly([f.pt(x + 0.06, 0, 1.0), f.pt(x + w - 0.06, 0, 1.0), f.pt(x + w - 0.06, 0, 2.0), f.pt(x + 0.06, 0, 2.0)], pal.window)
        // A glint, and the mullion.
        pen.poly([f.pt(x + 0.2, 0, 1.15), f.pt(x + 0.45, 0, 1.15), f.pt(x + 0.75, 0, 1.85), f.pt(x + 0.5, 0, 1.85)], Color.white.opacity(pal.dark ? 0.06 : 0.35))
        var p = Path(); p.move(to: f.pt(x + w / 2, 0, 1.0)); p.addLine(to: f.pt(x + w / 2, 0, 2.0))
        pen.ctx.stroke(p, with: .color(pal.wall.side), lineWidth: 2)
        if pal.dark {
            // Stars in the evening.
            for i in 0..<3 {
                let s = f.pt(x + 0.3 + Double(i) * 0.45, 0, 1.4 + Double(i % 2) * 0.3)
                pen.ctx.fill(Path(ellipseIn: CGRect(x: s.x, y: s.y, width: 1.6, height: 1.6)), with: .color(.white.opacity(0.6)))
            }
        }
    }

    // MARK: Meeting rooms

    private func roomItems(_ room: OfficeRoom, _ add: (Double, @escaping () -> Void) -> Void) {
        let x = room.origin.x, w = room.size.width, d = room.size.height
        // A glass divider on the room's right, and a glass front with a door gap.
        add(x + w + d / 2) { glassWall(x + w - 0.05, 0, 0.1, d) }
        add(x + w * 0.35 + d + 0.3) { glassWall(x, d - 0.05, w - 1.4, 0.1) }
        add(x + w - 0.2 + d + 0.3) { glassWall(x + w - 0.35, d - 0.05, 0.35, 0.1) }
        // A whiteboard on the back wall.
        add(x + 1) { whiteboard(x + w - 2.6, room) }
        guard room.lead != nil else {
            // The spare room: a table waiting for a team.
            let table = room.table
            add(Office.depth(CGPoint(x: table.midX, y: table.midY))) { pen.box(table.minX, table.minY, table.width, table.height, h: 0.72, pal.table) }
            return
        }
        let table = room.table
        add(Office.depth(CGPoint(x: table.midX, y: table.midY))) {
            pen.shadow(CGPoint(x: table.midX, y: table.midY + 0.2), table.width * 0.35, pal.shadow)
            pen.box(table.minX, table.minY, table.width, table.height, h: 0.72, pal.table)
        }
        var seats: [(OfficeSeat, String?)] = [(room.headSeat, room.lead)]
        seats += room.members.enumerated().map { (room.seat($0.offset), $0.element) }
        for (seat, id) in seats {
            guard let id, let session = s.sessions[id] else { continue }
            add(Office.depth(seat.at) - 0.3) { chair(seat) }
            if s.walking[id] == nil { add(Office.depth(seat.at)) { person(session, seat) } }
            add(Office.depth(seat.at) + (seat.facing == .away ? -0.9 : 0.25)) { laptop(seat, session.status) }
        }
        for (k, _) in room.ghosts.enumerated() {
            let seat = room.seat(room.members.count + k)
            add(Office.depth(seat.at)) { ghost(seat) }
        }
    }

    private func glassWall(_ x: Double, _ y: Double, _ w: Double, _ d: Double) {
        pen.box(x, y, w, d, h: 0.3, pal.wall)
        // The pane: mostly see-through, with a frame along its top.
        let z0 = 0.3, z1 = 1.8
        pen.poly([f.pt(x, y + d, z0), f.pt(x + w, y + d, z0), f.pt(x + w, y + d, z1), f.pt(x, y + d, z1)], pal.glass)
        var top = Path()
        top.move(to: f.pt(x, y + d, z1)); top.addLine(to: f.pt(x + w, y + d, z1)); top.addLine(to: f.pt(x + w, y, z1))
        pen.ctx.stroke(top, with: .color(pal.wall.side), lineWidth: 2)
    }

    private func whiteboard(_ x: Double, _ room: OfficeRoom) {
        pen.poly([f.pt(x, 0.02, 1.0), f.pt(x + 1.8, 0.02, 1.0), f.pt(x + 1.8, 0.02, 2.0), f.pt(x, 0.02, 2.0)], pal.dark ? Color(nsColor: Palette.hex(0xD8D8D2)) : .white)
        guard room.lead != nil else { return }
        // Scribbles: the team's plan.
        for i in 0..<3 {
            let z = 1.8 - Double(i) * 0.25
            var p = Path()
            p.move(to: f.pt(x + 0.2, 0.02, z)); p.addLine(to: f.pt(x + 0.5 + Double((i * 5 + room.index) % 4) * 0.25, 0.02, z))
            pen.ctx.stroke(p, with: .color([Theme.accent, Theme.busy, Theme.idle][i]), lineWidth: 1.5)
        }
    }

    private func laptop(_ seat: OfficeSeat, _ status: SessionStatus) {
        let (lx, ly): (Double, Double) = switch seat.facing {
        case .toward: (seat.at.x - 0.25, seat.at.y + 0.55)
        case .away: (seat.at.x - 0.25, seat.at.y - 0.8)
        case .right: (seat.at.x + 0.75, seat.at.y - 0.25)
        }
        let base = OfficePalette.Faces(0xB8BCC6)
        pen.box(lx, ly, seat.facing == .right ? 0.32 : 0.5, seat.facing == .right ? 0.5 : 0.32, z: 0.72, h: 0.03, base)
        let glow = screen(status)
        switch seat.facing {
        case .away:
            // Its screen faces the person, and you.
            pen.box(lx, ly - 0.02, 0.5, 0.04, z: 0.75, h: 0.36, base, top: false)
            pen.poly([f.pt(lx + 0.03, ly + 0.02, 0.78), f.pt(lx + 0.47, ly + 0.02, 0.78), f.pt(lx + 0.47, ly + 0.02, 1.08), f.pt(lx + 0.03, ly + 0.02, 1.08)], glow)
        case .toward:
            pen.box(lx, ly + 0.3, 0.5, 0.04, z: 0.75, h: 0.36, base)
            if status == .busy || status == .waiting { pen.shadow(CGPoint(x: lx + 0.25, y: ly), 0.28, glow.opacity(0.35)) }
        case .right:
            pen.box(lx + 0.3, ly, 0.04, 0.5, z: 0.75, h: 0.36, base)
            if status == .busy || status == .waiting { pen.shadow(CGPoint(x: lx + 0.1, y: ly + 0.25), 0.28, glow.opacity(0.35)) }
        }
    }

    private func screen(_ status: SessionStatus) -> Color {
        switch status {
        case .busy: Theme.busy.opacity(pal.dark ? 0.95 : 0.85)
        case .waiting: Theme.waiting
        case .background: Theme.idle.opacity(0.7)
        case .idle, .ended: pal.screenOff
        }
    }

    // MARK: Desks

    private func deskItems(_ desk: OfficeDesk, _ add: (Double, @escaping () -> Void) -> Void, back: Bool = false) {
        let o = desk.origin
        add(Office.depth(CGPoint(x: o.x + 1, y: o.y + 0.5))) { deskBody(desk, back: back) }
        let seat = desk.seat
        if let id = desk.occupant, let session = s.sessions[id] {
            add(Office.depth(seat.at) - 0.05) { chair(seat) }
            if s.walking[id] == nil { add(Office.depth(seat.at)) { person(session, seat) } }
        } else {
            add(Office.depth(seat.at) - 0.05) { chair(OfficeSeat(at: CGPoint(x: seat.at.x, y: seat.at.y - 0.3), facing: .away), empty: true) }
        }
        if back {
            // A server rack beside each desk in the back office, lights blinking while its job runs.
            add(Office.depth(CGPoint(x: o.x + 2.6, y: o.y + 0.4))) { rack(o.x + 2.3, o.y, busy: desk.occupant.flatMap { s.sessions[$0] }?.status != .idle) }
        }
    }

    private func deskBody(_ desk: OfficeDesk, back: Bool) {
        let o = desk.origin
        pen.shadow(CGPoint(x: o.x + 1.05, y: o.y + 0.65), 0.95, pal.shadow)
        // Two legs panels and the top.
        pen.box(o.x + 0.05, o.y + 0.1, 0.08, 0.85, h: 0.68, pal.desk)
        pen.box(o.x + 1.87, o.y + 0.1, 0.08, 0.85, h: 0.68, pal.desk)
        pen.box(o.x, o.y, 2, 1, z: 0.68, h: 0.08, pal.desk)
        let session = desk.occupant.flatMap { s.sessions[$0] }
        // The monitor: a stand, and a screen facing the chair (and you).
        pen.box(o.x + 0.93, o.y + 0.28, 0.14, 0.1, z: 0.76, h: 0.2, pal.monitor)
        pen.box(o.x + 0.5, o.y + 0.22, 1.0, 0.07, z: 0.92, h: 0.62, pal.monitor)
        monitorScreen(o.x + 0.55, o.y + 0.29, 0.9, 0.97, 1.49, session)
        // A keyboard, and on an empty desk, a sticky note saying you can sit here.
        pen.box(o.x + 0.62, o.y + 0.55, 0.76, 0.22, z: 0.76, h: 0.03, OfficePalette.Faces(pal.dark ? 0x4A4F5C : 0xE7E3DC))
        if let session {
            // The mug's on the desk unless they're holding it.
            if OfficePose(session.status) != .relaxed { mug(CGPoint(x: o.x + 1.7, y: o.y + 0.5), z: 0.76) }
            if let n = s.unread[session.sessionId], n > 0 { papers(o.x + 0.12, o.y + 0.45, n) }
        } else {
            pen.box(o.x + 1.55, o.y + 0.55, 0.28, 0.28, z: 0.76, h: 0.01, OfficePalette.Faces(0xF6D77A))
        }
        if desk.index % 3 == 1 && !back { plant(CGPoint(x: o.x + 0.25, y: o.y + 0.3), z: 0.76, size: 0.5) }
    }

    private func monitorScreen(_ x: Double, _ y: Double, _ w: Double, _ z0: Double, _ z1: Double, _ session: Session?) {
        let status = session?.status ?? .idle
        let base = session == nil ? pal.ink.opacity(0.85) : screen(status)
        pen.poly([f.pt(x, y, z0), f.pt(x + w, y, z0), f.pt(x + w, y, z1), f.pt(x, y, z1)], base)
        guard let session else { return }
        let ink = Color.white.opacity(0.75)
        switch status {
        case .busy:
            // Code scrolling by.
            let step = Int(t * 3)
            for i in 0..<5 {
                let len = [0.55, 0.35, 0.7, 0.45, 0.25, 0.6, 0.4][(i + step) % 7]
                let indent = [0.0, 0.12, 0.12, 0.24, 0.0, 0.12, 0.0][(i + step) % 7]
                let z = z1 - 0.1 - Double(i) * 0.09
                var p = Path()
                p.move(to: f.pt(x + 0.08 + indent, y, z)); p.addLine(to: f.pt(x + 0.08 + indent + len * (w - 0.2), y, z))
                pen.ctx.stroke(p, with: .color(ink), lineWidth: max(1, u * 0.025))
            }
        case .waiting:
            let c = f.pt(x + w / 2, y, (z0 + z1) / 2)
            pen.ctx.draw(Text("?").font(.system(size: u * 0.2, weight: .heavy, design: .rounded)).foregroundColor(.white), at: c)
        case .background:
            // A progress bar creeping along.
            let p = (t * 0.15).truncatingRemainder(dividingBy: 1)
            let zc = (z0 + z1) / 2
            pen.poly([f.pt(x + 0.1, y, zc - 0.04), f.pt(x + w - 0.1, y, zc - 0.04), f.pt(x + w - 0.1, y, zc + 0.04), f.pt(x + 0.1, y, zc + 0.04)], .white.opacity(0.3))
            pen.poly([f.pt(x + 0.1, y, zc - 0.04), f.pt(x + 0.1 + (w - 0.2) * p, y, zc - 0.04), f.pt(x + 0.1 + (w - 0.2) * p, y, zc + 0.04), f.pt(x + 0.1, y, zc + 0.04)], .white.opacity(0.9))
        case .idle, .ended:
            // A calm wallpaper: two soft hills in the project's colour.
            let hue = Office.hue(for: session.cwd)
            pen.poly([f.pt(x, y, z0), f.pt(x + w * 0.45, y, z0 + 0.25), f.pt(x + w, y, z0 + 0.08), f.pt(x + w, y, z0)],
                     Color(hue: hue, saturation: 0.35, brightness: pal.dark ? 0.45 : 0.7))
        }
    }

    private func papers(_ x: Double, _ y: Double, _ n: Int) {
        for i in 0..<min(n, 3) {
            pen.box(x + Double(i) * 0.03, y - Double(i) * 0.02, 0.36, 0.26, z: 0.76 + Double(i) * 0.012, h: 0.01, OfficePalette.Faces(0xFFFFFF))
        }
    }

    private func chair(_ seat: OfficeSeat, empty: Bool = false) {
        let x = seat.at.x - 0.24, y = seat.at.y - 0.24
        pen.shadow(seat.at, 0.3, pal.shadow)
        pen.box(seat.at.x - 0.04, seat.at.y - 0.04, 0.08, 0.08, h: 0.42, pal.monitor)
        pen.box(x, y, 0.48, 0.48, z: 0.42, h: 0.1, pal.chair)
        // The backrest, behind the person (none for those with their back to you: it would hide them).
        switch seat.facing {
        case .toward: pen.box(x, y - 0.02, 0.48, 0.08, z: 0.52, h: 0.62, pal.chair)
        case .right: pen.box(x - 0.02, y, 0.08, 0.48, z: 0.52, h: 0.62, pal.chair)
        case .away: if empty { pen.box(x, y + 0.42, 0.48, 0.08, z: 0.52, h: 0.55, pal.chair) }
        }
    }

    private func ghost(_ seat: OfficeSeat) {
        // A chair waiting for someone you haven't started yet: a glowing ring on the floor, the chair
        // outlined, their shape in the accent colour, and a "+" over it.
        let pulse = 0.5 + 0.5 * sin(t * 2.2)
        let accent = Theme.accent
        let c = f.pt(seat.at)
        let ring = CGRect(x: c.x - u * 0.42, y: c.y - u * 0.21, width: u * 0.84, height: u * 0.42)
        pen.ctx.fill(Path(ellipseIn: ring), with: .color(accent.opacity(0.14 + 0.1 * pulse)))
        pen.ctx.stroke(Path(ellipseIn: ring), with: .color(accent.opacity(0.55 + 0.35 * pulse)), style: StrokeStyle(lineWidth: 1.8, dash: [4, 3]))
        let x = seat.at.x - 0.24, y = seat.at.y - 0.24
        let dashed = StrokeStyle(lineWidth: 1.6, dash: [3, 2.5])
        var p = Path()
        p.addLines([f.pt(x, y, 0.5), f.pt(x + 0.48, y, 0.5), f.pt(x + 0.48, y + 0.48, 0.5), f.pt(x, y + 0.48, 0.5)])
        p.closeSubpath()
        pen.ctx.fill(p, with: .color(accent.opacity(0.22)))
        pen.ctx.stroke(p, with: .color(accent.opacity(0.9)), style: dashed)
        let foot = f.pt(seat.at, 0.55)
        let body = CGRect(x: foot.x - u * 0.135, y: foot.y - u * 0.31, width: u * 0.27, height: u * 0.31)
        let head = CGRect(x: foot.x - u * 0.115, y: foot.y - u * 0.54, width: u * 0.23, height: u * 0.23)
        for shape in [Path(roundedRect: body, cornerRadius: u * 0.1), Path(ellipseIn: head)] {
            pen.ctx.fill(shape, with: .color(accent.opacity(0.28 + 0.14 * pulse)))
            pen.ctx.stroke(shape, with: .color(accent), style: dashed)
        }
        // The "+": start them.
        let badge = CGRect(x: head.midX - u * 0.09, y: head.minY - u * 0.24, width: u * 0.18, height: u * 0.18)
        pen.ctx.fill(Path(ellipseIn: badge), with: .color(accent))
        var plus = Path()
        plus.move(to: CGPoint(x: badge.midX - badge.width * 0.27, y: badge.midY)); plus.addLine(to: CGPoint(x: badge.midX + badge.width * 0.27, y: badge.midY))
        plus.move(to: CGPoint(x: badge.midX, y: badge.midY - badge.height * 0.27)); plus.addLine(to: CGPoint(x: badge.midX, y: badge.midY + badge.height * 0.27))
        pen.ctx.stroke(plus, with: .color(.white), style: StrokeStyle(lineWidth: max(1.2, u * 0.025), lineCap: .round))
    }

    // MARK: People

    private func person(_ session: Session, _ seat: OfficeSeat, walking: Bool = false) {
        let pose = OfficePose(session.status)
        let hash = session.sessionId.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFFFF }
        let skin = Color(nsColor: Palette.hex(OfficePalette.skins[hash % OfficePalette.skins.count]))
        let hair = Color(nsColor: Palette.hex(OfficePalette.hairs[(hash / 7) % OfficePalette.hairs.count]))
        let shirt = pal.shirt(Office.hue(for: session.cwd))
        // Someone who needs you stands up beside their chair and turns to you.
        let standing = pose == .handRaised || walking
        let at = pose == .handRaised && !walking && seat.facing == .away ? CGPoint(x: seat.at.x + 0.5, y: seat.at.y + 0.15) : seat.at
        let facing: OfficeFacing = walking ? seat.facing : standing ? .toward : seat.facing
        // A gentle stride while walking.
        let stride = walking ? sin(t * 9) : 0
        let foot = f.pt(at)
        if standing { pen.shadow(at, 0.24, pal.shadow) }
        let bob = walking ? -abs(stride) * u * 0.012 : pose == .typing ? sin(t * 14 + Double(hash % 10)) * u * 0.006 : 0
        let hipZ = standing ? 0.62 : 0.52
        let torsoH = 0.62
        let lean = pose == .leaningBack && !walking ? -0.12 : 0
        var g = pen.ctx
        g.translateBy(x: foot.x, y: foot.y)
        let hip = CGPoint(x: 0, y: -hipZ * u / 2)
        let bw = u * 0.27, bh = torsoH * u / 2
        // Legs: standing, two; sitting, a lap toward where they face.
        let trousers = pal.dark ? Color(nsColor: Palette.hex(0x2A2E3A)) : Color(nsColor: Palette.hex(0x45506A))
        if standing {
            // Walking, the legs take turns (each lifts a little).
            let lift = u * 0.035
            g.fill(Path(roundedRect: CGRect(x: -bw * 0.38, y: hip.y, width: bw * 0.32, height: -hip.y - max(0, stride) * lift), cornerRadius: 2), with: .color(trousers))
            g.fill(Path(roundedRect: CGRect(x: bw * 0.06, y: hip.y, width: bw * 0.32, height: -hip.y - max(0, -stride) * lift), cornerRadius: 2), with: .color(trousers))
        } else if facing != .away {
            let dx = facing == .right ? u * 0.18 : 0, dy = facing == .toward ? u * 0.08 : u * 0.04
            g.fill(Path(roundedRect: CGRect(x: -bw * 0.45 + dx * 0.3, y: hip.y - u * 0.02, width: bw * 0.9 + dx, height: u * 0.1 + dy), cornerRadius: 4), with: .color(trousers))
        }
        // Torso.
        var torso = g
        torso.translateBy(x: hip.x, y: hip.y + bob)
        torso.rotate(by: .radians(lean))
        let body = CGRect(x: -bw / 2, y: -bh, width: bw, height: bh)
        torso.fill(Path(roundedRect: body, cornerRadius: bw * 0.42), with: .color(facing == .away ? shirt.front : shirt.top))
        // The shaded side.
        torso.fill(Path(roundedRect: CGRect(x: bw * 0.12, y: -bh, width: bw * 0.38, height: bh), cornerRadius: bw * 0.3), with: .color(shirt.side.opacity(0.55)))
        // Head.
        let r = u * 0.125
        let headC = CGPoint(x: 0, y: -bh - r * 0.82)
        let headRect = CGRect(x: headC.x - r, y: headC.y - r, width: r * 2, height: r * 2)
        // Arms by pose.
        let sleeve = shirt.front
        if walking {
            // Arms swinging with the stride.
            for side in [-1.0, 1.0] {
                var arm = torso
                arm.translateBy(x: side * bw * 0.5, y: -bh * 0.85)
                arm.rotate(by: .radians(stride * side * 0.35))
                arm.fill(Path(roundedRect: CGRect(x: -u * 0.04, y: 0, width: u * 0.08, height: bh * 0.62), cornerRadius: u * 0.04), with: .color(sleeve))
            }
        } else {
        switch pose {
        case .handRaised:
            let wave = sin(t * 6) * 0.25
            var arm = torso
            arm.translateBy(x: bw * 0.42, y: -bh * 0.82)
            arm.rotate(by: .radians(-0.25 + wave))
            arm.fill(Path(roundedRect: CGRect(x: -u * 0.045, y: -u * 0.34, width: u * 0.09, height: u * 0.36), cornerRadius: u * 0.045), with: .color(sleeve))
            arm.fill(Path(ellipseIn: CGRect(x: -u * 0.055, y: -u * 0.42, width: u * 0.11, height: u * 0.11)), with: .color(skin))
        case .leaningBack:
            // Hands behind the head.
            for side in [-1.0, 1.0] {
                var p = Path()
                p.move(to: CGPoint(x: side * bw * 0.45, y: -bh * 0.85))
                p.addQuadCurve(to: CGPoint(x: side * r * 0.6, y: headC.y - r * 0.2), control: CGPoint(x: side * bw * 0.95, y: headC.y - r * 0.6))
                torso.stroke(p, with: .color(sleeve), style: StrokeStyle(lineWidth: u * 0.07, lineCap: .round))
            }
        case .relaxed:
            // Holding a mug.
            let hx = facing == .right ? bw * 0.55 : bw * 0.5
            torso.fill(Path(roundedRect: CGRect(x: hx - u * 0.04, y: -bh * 0.8, width: u * 0.08, height: bh * 0.55), cornerRadius: u * 0.04), with: .color(sleeve))
            torso.fill(Path(roundedRect: CGRect(x: hx - u * 0.02, y: -bh * 0.45, width: u * 0.1, height: u * 0.11), cornerRadius: 2), with: .color(pal.dark ? Color(nsColor: Palette.hex(0xD8D2C8)) : .white))
            // Steam.
            var steam = Path()
            let sx = hx + u * 0.03, sy = -bh * 0.48
            steam.move(to: CGPoint(x: sx, y: sy)); steam.addQuadCurve(to: CGPoint(x: sx, y: sy - u * 0.12), control: CGPoint(x: sx + u * 0.05 * sin(t * 2), y: sy - u * 0.06))
            torso.stroke(steam, with: .color((pal.dark ? Color.white : pal.ink).opacity(0.25)), lineWidth: 1)
        case .typing:
            // Elbows out, hands at the keyboard.
            for side in [-1.0, 1.0] where facing != .away {
                torso.fill(Path(roundedRect: CGRect(x: side * bw * 0.5 - u * 0.04, y: -bh * 0.7, width: u * 0.08, height: bh * 0.5), cornerRadius: u * 0.04), with: .color(sleeve))
            }
            if facing == .away {
                for side in [-1.0, 1.0] {
                    let tap = sin(t * 18 + side) * u * 0.008
                    torso.fill(Path(roundedRect: CGRect(x: side * bw * 0.5 - u * 0.045, y: -bh * 0.78 + tap, width: u * 0.09, height: bh * 0.42), cornerRadius: u * 0.04), with: .color(shirt.side))
                }
            }
        }
        }
        torso.fill(Path(roundedRect: CGRect(x: -u * 0.04, y: -bh - u * 0.03, width: u * 0.08, height: u * 0.05), cornerRadius: 1), with: .color(skin))
        torso.fill(Path(ellipseIn: headRect), with: .color(skin))
        switch facing {
        case .away:
            // The back of the head: mostly hair.
            torso.fill(Path(ellipseIn: headRect.insetBy(dx: -r * 0.04, dy: -r * 0.04).offsetBy(dx: 0, dy: -r * 0.02)), with: .color(hair))
        case .toward:
            var cap = Path()
            cap.addArc(center: headC, radius: r * 1.04, startAngle: .degrees(195), endAngle: .degrees(-15), clockwise: false)
            cap.closeSubpath()
            torso.fill(cap, with: .color(hair))
            let blink = (t.truncatingRemainder(dividingBy: 4.0) < 0.12) ? 0.25 : 1
            for side in [-1.0, 1.0] {
                torso.fill(Path(ellipseIn: CGRect(x: headC.x + side * r * 0.38 - r * 0.1, y: headC.y + r * 0.05 - r * 0.13 * blink,
                                                  width: r * 0.2, height: r * 0.26 * blink)), with: .color(pal.ink))
            }
            torso.fill(Path(ellipseIn: CGRect(x: headC.x - r * 0.62, y: headC.y + r * 0.35, width: r * 0.3, height: r * 0.16)), with: .color(Color.pink.opacity(0.35)))
            torso.fill(Path(ellipseIn: CGRect(x: headC.x + r * 0.32, y: headC.y + r * 0.35, width: r * 0.3, height: r * 0.16)), with: .color(Color.pink.opacity(0.35)))
        case .right:
            var cap = Path()
            cap.addArc(center: headC, radius: r * 1.04, startAngle: .degrees(100), endAngle: .degrees(-40), clockwise: false)
            cap.closeSubpath()
            torso.fill(cap, with: .color(hair))
            torso.fill(Path(ellipseIn: CGRect(x: headC.x + r * 0.45, y: headC.y - r * 0.05, width: r * 0.2, height: r * 0.26)), with: .color(pal.ink))
        }
        // Headphones on a muted session.
        if s.muted.contains(session.sessionId) {
            var band = Path()
            band.addArc(center: headC, radius: r * 1.15, startAngle: .degrees(200), endAngle: .degrees(-20), clockwise: false)
            torso.stroke(band, with: .color(pal.ink.opacity(0.85)), lineWidth: max(1.5, u * 0.03))
            for side in [-1.0, 1.0] {
                torso.fill(Path(roundedRect: CGRect(x: headC.x + side * r * 1.05 - r * 0.2, y: headC.y - r * 0.2, width: r * 0.4, height: r * 0.5), cornerRadius: r * 0.15), with: .color(pal.ink.opacity(0.85)))
            }
        }
    }

    private func mug(_ at: CGPoint, z: Double) {
        pen.box(at.x - 0.07, at.y - 0.07, 0.14, 0.14, z: z, h: 0.16, OfficePalette.Faces(pal.dark ? 0xC9C2B6 : 0xFFFFFF))
    }

    private func plant(_ at: CGPoint, z: Double = 0, size: Double = 1) {
        pen.box(at.x - 0.15 * size, at.y - 0.15 * size, 0.3 * size, 0.3 * size, z: z, h: 0.3 * size, pal.pot)
        let c = f.pt(at, z + 0.3 * size)
        for (dx, dy, r, color) in [(-0.1, -0.22, 0.2, pal.leafDark), (0.1, -0.3, 0.2, pal.leaf), (0, -0.45, 0.17, pal.leaf), (-0.12, -0.4, 0.13, pal.leafDark)] {
            let rr = r * u * size
            pen.ctx.fill(Path(ellipseIn: CGRect(x: c.x + dx * u * size - rr / 2, y: c.y + dy * u * size - rr / 2, width: rr, height: rr)), with: .color(color))
        }
    }

    private func rack(_ x: Double, _ y: Double, busy: Bool) {
        pen.shadow(CGPoint(x: x + 0.35, y: y + 0.45), 0.45, pal.shadow)
        pen.box(x, y, 0.7, 0.8, h: 2.0, pal.rack)
        for i in 0..<6 {
            let z = 0.3 + Double(i) * 0.28
            let on = busy && (Int(t * 4) + i * 3) % 5 != 0
            let p = f.pt(x + 0.7, y + 0.2 + Double(i % 2) * 0.3, z)
            pen.ctx.fill(Path(ellipseIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)),
                         with: .color(on ? Theme.idle : pal.screenOff))
        }
    }

    private func decor(_ add: (Double, @escaping () -> Void) -> Void) {
        let W = plan.size.width
        // The lounge: a coffee counter and plants, beyond the meeting rooms.
        if W - roomsWidth >= 3 {
            let x = roomsWidth + 0.6
            add(Office.depth(CGPoint(x: x + 1, y: 0.8))) {
                pen.box(x, 0.2, 2.2, 0.8, h: 0.9, pal.counter)
                pen.box(x + 0.3, 0.3, 0.45, 0.4, z: 0.9, h: 0.5, pal.monitor)
                mug(CGPoint(x: x + 1.3, y: 0.6), z: 0.9)
            }
            add(Office.depth(CGPoint(x: x + 2.4, y: 4))) { plant(CGPoint(x: min(W - 0.6, x + 2.4), y: 4.2), size: 1.3) }
            add(Office.depth(CGPoint(x: x + 0.5, y: 4.6))) { sofa(x + 0.2, 3.4) }
        }
        // Plants in the corridor corners.
        add(Office.depth(CGPoint(x: 0.5, y: Office.roomDepth + 0.9))) { plant(CGPoint(x: 0.5, y: Office.roomDepth + 0.9), size: 1.2) }
        add(Office.depth(CGPoint(x: W - 0.5, y: Office.roomDepth + 0.9))) { plant(CGPoint(x: W - 0.5, y: Office.roomDepth + 0.9), size: 1.1) }
    }

    private func sofa(_ x: Double, _ y: Double) {
        let c = OfficePalette.Faces(pal.dark ? 0x5B4B6E : 0x8E7BB0)
        pen.box(x, y, 1.8, 0.8, h: 0.4, c)
        pen.box(x, y, 1.8, 0.22, z: 0.4, h: 0.45, c)
        pen.box(x, y, 0.2, 0.8, z: 0.4, h: 0.22, c)
        pen.box(x + 1.6, y, 0.2, 0.8, z: 0.4, h: 0.22, c)
    }

    // MARK: Labels

    private var font: Font { .system(size: max(9, min(13, u * 0.19)), weight: .semibold, design: .rounded) }
    private var small: Font { .system(size: max(8.5, min(12, u * 0.17)), weight: .medium, design: .rounded) }

    /// A label to place: where it would like to be, how it looks, and how much it matters.
    private struct Label {
        var text: Text
        /// Its bottom centre (`above`), or its centre.
        var at: CGPoint
        var above = true
        var fill: Color
        var stroke: Color? = nil
        var dash: [CGFloat] = []
        var padding = 5.0
        /// See OfficeLabels.Box.
        var priority: Int
        var optional = false
        var prefersUp = true
        /// A speech-bubble tail under it, in this colour.
        var tail: Color? = nil
        /// Moved off its spot (to keep clear of another), a thin line leads back to `at`: whose it is stays plain.
        var leader = false
        /// Not drawn: only keeps other labels off something (a lead, so they never cover them).
        var keepClear: CGRect? = nil
    }

    /// Small enough (a chat open beside the office) that labels go short and ghost tags give way.
    private var compact: Bool { u < 48 }

    private func short(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// Every label, placed so none covers another (OfficeLabels), most important on top.
    private func labels() {
        var all: [Label] = []
        for room in plan.rooms { all.append(roomPlate(room)) }
        for (id, p) in plan.placements {
            guard let session = s.sessions[id] else { continue }
            let spot = anchor(session, p)
            var labels = personLabels(session, at: spot.point, standing: spot.standing)
            // A team's lead stays in view: nothing else's labels cover them, and their tag goes first.
            if case .room(_, lead: true) = p.place {
                let foot = f.pt(spot.point)
                let body = CGRect(x: foot.x - u * 0.3, y: foot.y - u * (spot.standing ? 1.02 : 0.9), width: u * 0.6, height: u * (spot.standing ? 1.02 : 0.9))
                all.append(Label(text: Text(""), at: foot, fill: .clear, priority: -3, keepClear: body))
                for i in labels.indices { labels[i].priority -= 3 }
            }
            all += labels
        }
        for room in plan.rooms {
            for (k, h) in room.ghosts.enumerated() {
                let seat = room.seat(room.members.count + k)
                let at = f.pt(seat.at)
                let hovered = s.hover == .ghost(h)
                all.append(Label(text: Text("+ " + short(h.target, compact ? 10 : 18)).font(font).foregroundColor(Theme.accent),
                                 at: CGPoint(x: at.x, y: at.y + u * 0.22), above: false, fill: pal.label.opacity(hovered ? 1 : 0.92),
                                 stroke: Theme.accent, dash: [3, 2], priority: hovered ? -1 : 2, optional: !hovered, prefersUp: false))
                if hovered {
                    all.append(Label(text: Text("Click to start").font(small).foregroundColor(.white), at: f.pt(seat.at, 1.45),
                                     fill: Theme.accent, priority: -1))
                }
            }
        }
        for desk in plan.desks where desk.index == plan.nextDesk && isDeskHover {
            all.append(Label(text: Text("+ New session").font(font).foregroundColor(.white),
                             at: f.pt(desk.origin.x + 1, desk.origin.y + 0.5, 1.7), fill: Theme.accent, priority: -1))
        }
        let sizes = all.map { pen.measure($0.text, padding: $0.padding) }
        let boxes = zip(all, sizes).map { label, size in
            OfficeLabels.Box(rect: label.keepClear ?? CGRect(x: label.at.x - size.width / 2, y: label.above ? label.at.y - size.height : label.at.y - size.height / 2,
                                                             width: size.width, height: size.height),
                             priority: label.priority, optional: label.optional, prefersUp: label.prefersUp)
        }
        let placed = OfficeLabels.place(boxes)
        // Lines first, so the labels sit over them.
        for (i, label) in all.enumerated() where label.leader {
            guard let rect = placed[i], rect != boxes[i].rect else { continue }
            var line = Path()
            line.move(to: CGPoint(x: rect.midX, y: rect.minY > label.at.y ? rect.minY : rect.maxY))
            line.addLine(to: label.at)
            pen.ctx.stroke(line, with: .color(pal.labelText.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            pen.ctx.fill(Path(ellipseIn: CGRect(x: label.at.x - 2, y: label.at.y - 2, width: 4, height: 4)), with: .color(pal.labelText.opacity(0.55)))
        }
        // Least important first, so the most important end up on top.
        for i in all.indices.sorted(by: { (all[$0].priority, $0) > (all[$1].priority, $1) }) {
            guard let rect = placed[i], all[i].keepClear == nil else { continue }
            let label = all[i]
            pen.pill(label.text, in: rect, fill: label.fill, stroke: label.stroke, dash: label.dash)
            // The tail points at its owner only from its own spot; moved, the dotted line does that.
            if let color = label.tail, rect == boxes[i].rect { tail(CGPoint(x: rect.midX, y: rect.maxY), color) }
        }
    }

    private func statusTint(_ status: SessionStatus) -> Color {
        switch status {
        case .waiting: Theme.waiting
        case .busy: Theme.busy
        case .background: Theme.accent
        case .idle, .ended: Theme.idle
        }
    }

    /// Someone's name tag, with a status dot (and how long they've been at it), over their head
    /// (`spot`: their feet), so it always sits on them; over that, for whoever needs you, what they're asking.
    private func personLabels(_ session: Session, at spot: CGPoint, standing: Bool) -> [Label] {
        let at = f.pt(spot)
        let headTop = at.y - u * (standing ? 1.02 : 0.9)
        let icon = s.icons[session.sessionId].map { "\($0) " } ?? ""
        let title = short(session.displayTitle, compact ? 11 : u < 60 ? 14 : 20)
        let pulse = session.status == .busy ? 0.55 + 0.45 * sin(t * 5) : 1
        var text = Text("● ").font(.system(size: max(7, u * 0.11))).foregroundColor(statusTint(session.status).opacity(pulse))
            + Text(icon + title).font(font).foregroundColor(pal.labelText)
        if session.status == .busy, let since = session.statusSince, Format.ago(since, now: s.now) != "now" {
            text = text + Text(" \(Format.ago(since, now: s.now))").font(small).foregroundColor(Theme.busy)
        }
        if let n = s.unread[session.sessionId], n > 0 {
            text = text + Text("  ✉︎ \(n)").font(small).foregroundColor(Theme.accent)
        }
        let open = s.open == session.sessionId || s.hover == .session(session.sessionId)
        // Whoever needs you: what they're asking and their name in one amber label, so the two can
        // never be pulled apart (and the request never looks like a neighbour's).
        if session.status == .waiting, let caption = Office.caption(session, now: s.now) {
            let lift = sin(t * 4) * u * 0.02
            let label = Text("!  ").font(font.weight(.heavy)).foregroundColor(.white)
                + Text(short(caption, compact ? 16 : 30)).font(small.weight(.semibold)).foregroundColor(.white)
                + Text("\n" + icon + title).font(font).foregroundColor(.white)
            return [Label(text: label, at: CGPoint(x: at.x, y: headTop + lift), fill: Theme.waiting, padding: 7, priority: 0,
                          tail: Theme.waiting, leader: true)]
        }
        let out = [Label(text: text, at: CGPoint(x: at.x, y: headTop), fill: pal.label, stroke: open ? Theme.accent : nil, priority: 1,
                         leader: true)]
        return out
    }

    private func roomPlate(_ room: OfficeRoom) -> Label {
        if let lead = room.lead.flatMap({ s.sessions[$0] }) {
            // On the back wall, over the room.
            let who = lead.sessionId == s.coordinator ? (compact ? "★ Team" : "★ Coordinator's team") : "Team"
            let ghosts = room.ghosts.isEmpty ? "" : " · \(room.ghosts.count) to start"
            let count = compact ? " · \(room.members.count + 1)" : " · \(room.members.count + 1) in the room"
            return Label(text: Text(who).font(small.weight(.semibold)).foregroundColor(pal.labelText)
                         + Text(count + ghosts).font(small).foregroundColor(pal.labelText.opacity(0.65)),
                         at: f.pt(room.origin.x + 1.6, 0, 2.25), above: false, fill: pal.label.opacity(0.9), priority: 3, optional: true)
        }
        let hovered = s.hover == .room(room.index)
        return Label(text: Text("+ Start a team here").font(font).foregroundColor(hovered ? .white : pal.labelText.opacity(0.7)),
                     at: f.pt(room.origin.x + room.size.width / 2, room.size.height / 2, 1.3),
                     fill: hovered ? Theme.accent : pal.label.opacity(0.8), stroke: hovered ? nil : pal.labelText.opacity(0.25),
                     dash: [4, 3], priority: hovered ? -1 : 3, optional: !hovered)
    }

    private func tail(_ at: CGPoint, _ color: Color) {
        var p = Path()
        p.move(to: CGPoint(x: at.x - 4, y: at.y - 0.5)); p.addLine(to: CGPoint(x: at.x + 4, y: at.y - 0.5)); p.addLine(to: CGPoint(x: at.x, y: at.y + 5))
        p.closeSubpath()
        pen.ctx.fill(p, with: .color(color))
    }

}
