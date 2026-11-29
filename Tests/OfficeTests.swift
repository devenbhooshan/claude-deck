import Foundation

private func live(_ id: String, _ status: SessionStatus = .idle, bg: Bool = false, pid: Int32? = 1,
                  handoffs: [Handoff] = [], name: String? = nil, peers: [PeerMessage] = []) -> Session {
    var s = session(id, status: status, pid: pid, name: name)
    s.isBackground = bg
    s.handoffs = handoffs
    s.peers = peers
    return s
}

private func card(_ name: String, _ text: String = "Do the thing.") -> Handoff {
    Handoff(target: name, text: text, newSession: true)
}

func officeTests() {
    test("projection is 2:1 isometric, and depth runs back to front") {
        expectEqual(Office.project(CGPoint(x: 1, y: 0), tile: 64), CGPoint(x: 32, y: 16))
        expectEqual(Office.project(CGPoint(x: 0, y: 1), tile: 64), CGPoint(x: -32, y: 16))
        expectEqual(Office.project(CGPoint(x: 1, y: 1), z: 1, tile: 64), CGPoint(x: 0, y: 0))
        expect(Office.depth(CGPoint(x: 2, y: 3)) > Office.depth(CGPoint(x: 1, y: 1)))
    }

    test("each folder has its own steady hue") {
        let a = Office.hue(for: "/code/orbit-api")
        expectEqual(a, Office.hue(for: "/code/orbit-api"))
        expect(a >= 0 && a < 1)
        expect(a != Office.hue(for: "/code/orbit-web"))
    }

    test("poses follow status") {
        expectEqual(OfficePose(.busy), .typing)
        expectEqual(OfficePose(.waiting), .handRaised)
        expectEqual(OfficePose(.background), .leaningBack)
        expectEqual(OfficePose(.idle), .relaxed)
        expectEqual(OfficePose(.ended), .relaxed)
    }

    test("solo sessions get desks in order, with an empty desk always left") {
        let plan = OfficePlan(.init(live: [live("a"), live("b"), live("c"), live("d")]))
        expectEqual(plan.desks.count, 8)
        expectEqual(plan.desks.prefix(4).map(\.occupant), ["a", "b", "c", "d"])
        expectEqual(plan.deskOf, ["a": 0, "b": 1, "c": 2, "d": 3])
        expectEqual(plan.placements["c"], OfficePlacement(place: .desk(2), seat: plan.desks[2].seat))
        expectEqual(plan.desks[2].seat.facing, .away)
        // Pairs of desks, with an aisle between them; the next row further down.
        expect(plan.desks[2].origin.x - plan.desks[1].origin.x > plan.desks[1].origin.x - plan.desks[0].origin.x)
        expect(plan.desks[4].origin.y > plan.desks[0].origin.y)
        expectEqual(OfficePlan(.init(live: [])).desks.count, 4)
    }

    test("desks fill from the left: when a session ends, the ones after it move up and the empties stay on the right") {
        let before = OfficePlan(.init(live: [live("a"), live("b"), live("c")]))
        expectEqual(before.deskOf, ["a": 0, "b": 1, "c": 2])
        expectEqual(before.nextDesk, 3)
        let after = OfficePlan(.init(live: [live("a"), live("c")]))
        expectEqual(after.deskOf, ["a": 0, "c": 1])
        expectEqual(after.desks.map { $0.occupant != nil }, [true, true, false, false])
        expectEqual(after.nextDesk, 2)
        // A full row grows another, so there's always a next desk.
        expectEqual(OfficePlan(.init(live: (0..<4).map { live("s\($0)") })).nextDesk, 4)
        var full = OfficePlan(.init(live: []))
        full.desks = []
        expectEqual(full.nextDesk, nil)
    }

    test("only running sessions are in the office") {
        let plan = OfficePlan(.init(live: [live("a"), live("ended", pid: nil)]))
        expectEqual(Set(plan.placements.keys), ["a"])
    }

    test("the coordinator heads its room, with the sessions it started around the table") {
        let plan = OfficePlan(.init(live: [live("m1"), live("lead"), live("m2"), live("solo")], coordinator: "lead",
                                    spawnedBy: ["m1": "lead", "m2": "lead"]))
        expectEqual(plan.rooms.count, 2)
        let room = plan.rooms[0]
        expectEqual(room.lead, "lead")
        expectEqual(room.members, ["m1", "m2"])
        expectEqual(plan.placements["lead"], OfficePlacement(place: .room(0, lead: true), seat: room.headSeat))
        expectEqual(room.headSeat.facing, .right)
        expectEqual(plan.placements["m1"]?.seat, room.seat(0))
        expectEqual(room.seat(0).facing, .toward)
        expectEqual(room.seat(1).facing, .away)
        expectEqual(room.seat(2).at.x, room.seat(0).at.x + 2)
        expectEqual(plan.deskOf, ["solo": 0])
        // The spare room, to start a team in.
        expectEqual(plan.rooms[1].lead, nil)
        expectEqual(plan.rooms[1].origin.x, room.size.width)
        expect(room.table.minX > room.headSeat.at.x && room.table.maxX > room.seat(2).at.x)
    }

    test("ghost chairs: a lead's new-session cards, after its members; a room widens to fit") {
        let cards = [card("search"), card("docs"), card("bench")]
        let plan = OfficePlan(.init(live: [live("lead"), live("m1")], spawnedBy: ["m1": "lead"], ghosts: ["lead": cards]))
        let room = plan.rooms[0]
        expectEqual(room.ghosts, cards)
        expectEqual(room.perSide, 2)
        expectEqual(room.size.width, 8)
        expectEqual(OfficeRoom.width(for: 5), 10)
        expectEqual(OfficeRoom.perSide(0), 2)
    }

    test("who leads a room") {
        // Someone you started a team with, even alone.
        expectEqual(OfficePlan(.init(live: [live("a")], leads: ["a", "gone"])).rooms.map(\.lead), ["a", nil])
        // A session started by one that has ended goes to a desk; one claiming itself too.
        let orphan = OfficePlan(.init(live: [live("a"), live("b")], spawnedBy: ["a": "gone", "b": "b"]))
        expectEqual(orphan.deskOf, ["a": 0, "b": 1])
        // No cards, no room; a background session's cards don't make it a lead.
        let quiet = OfficePlan(.init(live: [live("a"), live("bg", bg: true)], ghosts: ["a": [], "bg": [card("x")]]))
        expectEqual(quiet.rooms.count, 1)
        // The coordinator's room comes first, then the others in the order they started.
        let order = OfficePlan(.init(live: [live("x"), live("c")], coordinator: "c", leads: ["x"]))
        expectEqual(order.rooms.map(\.lead), ["c", "x", nil])
        // A member who leads a team of its own sits in its own room.
        let nested = OfficePlan(.init(live: [live("c"), live("m"), live("n")], coordinator: "c", spawnedBy: ["m": "c", "n": "m"]))
        expectEqual(nested.rooms.map(\.lead), ["c", "m", nil])
        expectEqual(nested.rooms[1].members, ["n"])
        // A coordinator that's a background session gets no room.
        expectEqual(OfficePlan(.init(live: [live("bg", bg: true)], coordinator: "bg")).rooms.count, 1)
    }

    test("background sessions work in the back office") {
        let plan = OfficePlan(.init(live: [live("a"), live("bg1", .busy, bg: true), live("bg2", bg: true)]))
        expectEqual(plan.back.map(\.occupant), ["bg1", "bg2"])
        expectEqual(plan.placements["bg2"]?.place, .back(1))
        expect(plan.back[0].origin.x > plan.desks[3].origin.x)
        expect(plan.size.width > OfficePlan(.init(live: [live("a")])).size.width)
        // Its column can run deeper than the open plan.
        let deep = OfficePlan(.init(live: (0..<3).map { live("bg\($0)", bg: true) }))
        expectEqual(deep.size.height, Office.openY + 3 * Office.deskPitch.height + 0.6)
    }

    test("hit testing finds people, ghosts, empty desks and the empty room") {
        let tile = 64.0
        let h = card("search")
        let plan = OfficePlan(.init(live: [live("lead"), live("solo")], ghosts: ["lead": [h]]))
        func at(_ p: CGPoint, up: Double = 0.4) -> CGPoint {
            let s = Office.project(p, tile: tile)
            return CGPoint(x: s.x, y: s.y - tile * up)
        }
        expectEqual(plan.hit(at(plan.placements["solo"]!.seat.at), tile: tile), .session("solo"))
        expectEqual(plan.hit(at(plan.placements["lead"]!.seat.at), tile: tile), .session("lead"))
        expectEqual(plan.hit(at(plan.rooms[0].seat(0).at), tile: tile), .ghost(h))
        let empty = plan.desks[1]
        expectEqual(plan.hit(at(CGPoint(x: empty.origin.x + 1, y: empty.origin.y + 0.5), up: 0), tile: tile), .desk(1))
        let spare = plan.rooms[1]
        expectEqual(plan.hit(at(CGPoint(x: spare.origin.x + 3, y: 3), up: 0), tile: tile), .room(1))
        expectEqual(plan.hit(CGPoint(x: -10_000, y: 0), tile: tile), nil)
        // In front wins: the person sitting at a desk, not the desk behind them.
        let two = OfficePlan(.init(live: [live("a")]))
        expectEqual(two.hit(at(two.desks[0].seat.at, up: 0.1), tile: tile), .session("a"))
        // Where two empty desks' boxes overlap, the one in front.
        let open = OfficePlan(.init(live: []))
        expectEqual(open.hit(at(CGPoint(x: 3.3, y: Office.openY + 0.5), up: 0), tile: tile), .desk(1))
    }

    test("the floor's box on screen") {
        let r = OfficePlan.floor(.zero, CGSize(width: 2, height: 2), tile: 64)
        expectEqual(r, CGRect(x: -64, y: 0, width: 128, height: 64))
        let plan = OfficePlan(.init(live: []))
        let b = plan.bounds(tile: 64)
        expect(b.contains(OfficePlan.floor(.zero, plan.size, tile: 64)))
        expect(b.minY < 0)
    }

    test("ghost chairs come from cards you haven't acted on") {
        let a = card("search"), b = card("docs"), copyOnly = card("flags", "-p hello"), message = Handoff(target: "x", text: "hi")
        let lead = live("lead", handoffs: [a, b, copyOnly, message])
        expectEqual(Office.ghosts(live: [lead, live("other")], done: [b.key]), ["lead": [a]])
        expectEqual(Office.ghosts(live: [lead], done: [a.key, b.key]), [:])
    }

    test("captions") {
        let now = Date(timeIntervalSince1970: 1000)
        var s = session("a", status: .busy, statusSince: now.addingTimeInterval(-65))
        expectEqual(Office.caption(s, now: now), "Working · 1m")
        s.statusSince = now.addingTimeInterval(-20)
        expectEqual(Office.caption(s, now: now), "Working")
        s.statusSince = nil
        expectEqual(Office.caption(s, now: now), "Working")
        s.status = .waiting
        expectEqual(Office.caption(s, now: now), "Needs you")
        s.pendingTool = ToolCall(id: "t", name: "Bash", summary: "npm run migrate")
        expectEqual(Office.caption(s, now: now), "Bash: npm run migrate")
        s.status = .background
        expectEqual(Office.caption(s, now: now), "Background task")
        s.status = .idle
        expectEqual(Office.caption(s, now: now), nil)
        s.status = .ended
        expectEqual(Office.caption(s), nil)
    }
}

func officeLabelTests() {
    let r = CGRect(x: 0, y: 100, width: 80, height: 20)
    test("labels keep their own spot when it's free") {
        let far = r.offsetBy(dx: 200, dy: 0)
        expectEqual(OfficeLabels.place([.init(rect: r, priority: 0), .init(rect: far, priority: 1)]), [r, far])
    }
    test("a later label moves to the nearest free spot: up for one over a head, down for one under feet") {
        let up = OfficeLabels.place([.init(rect: r, priority: 0), .init(rect: r, priority: 1)])
        expectEqual(up[1], r.offsetBy(dx: 0, dy: -23))
        let down = OfficeLabels.place([.init(rect: r, priority: 0), .init(rect: r, priority: 1, prefersUp: false)])
        expectEqual(down[1], r.offsetBy(dx: 0, dy: 23))
        // Importance, not order given, decides who moves.
        let swapped = OfficeLabels.place([.init(rect: r, priority: 1), .init(rect: r, priority: 0)])
        expectEqual(swapped[1], r)
        expectEqual(swapped[0], r.offsetBy(dx: 0, dy: -23))
    }
    test("with nowhere free, an optional label is left out and a needed one takes the least covered spot") {
        let wall = (-3...3).map { OfficeLabels.Box(rect: r.offsetBy(dx: 0, dy: Double($0) * 23), priority: 0) }
        let optional = OfficeLabels.place(wall + [.init(rect: r, priority: 1, optional: true)])
        expectEqual(optional.last!, nil)
        // Everything's taken but the spot two steps down is only half covered.
        let partial = [OfficeLabels.Box(rect: r, priority: 0), .init(rect: r.offsetBy(dx: 0, dy: -23), priority: 0),
                       .init(rect: r.offsetBy(dx: 0, dy: 23), priority: 0), .init(rect: r.offsetBy(dx: 0, dy: -46), priority: 0),
                       .init(rect: r.offsetBy(dx: 40, dy: 46), priority: 0)]
        let needed = OfficeLabels.place(partial + [.init(rect: r, priority: 1)])
        expectEqual(needed.last!, r.offsetBy(dx: 0, dy: 46))
    }
}

func officeMovementTests() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func msg(_ name: String, pid: Int32? = nil, ago: TimeInterval, _ text: String = "Please look at this") -> PeerMessage {
        PeerMessage(name: name, pid: pid, at: now.addingTimeInterval(-ago), text: text)
    }

    test("every name tag sits over its own session: the anchor is the person's seat, or where they stood up") {
        let plan = OfficePlan(.init(live: [live("cos", pid: 10, name: "chief-of-staff"), live("a"), live("b"), live("c"), live("d")],
                                    coordinator: "cos"))
        for (id, p) in plan.placements {
            expectEqual(p.spot(standing: false), p.seat.at)
            let up = p.spot(standing: true)
            if p.seat.facing == .away {
                // Beside the chair, never as far as the next desk.
                expect(abs(up.x - p.seat.at.x) <= 0.5 + 1e-9 && abs(up.y - p.seat.at.y) <= 0.15 + 1e-9, "\(id) stood too far from its seat")
            } else {
                expectEqual(up, p.seat.at)
            }
        }
        // Each desk's occupant is the one whose placement is that desk.
        for desk in plan.desks { if let id = desk.occupant { expectEqual(plan.placements[id]?.seat, desk.seat) } }
    }

    test("a coordinator's room holds the sessions it messaged in the last day, by process or by name") {
        let cos = live("cos", pid: 10, name: "chief-of-staff")
        let viaPid = live("supergrow", pid: 20, name: "supergrow", peers: [msg("old-name", pid: 10, ago: 3600)])
        let viaName = live("warmdogo", pid: 21, peers: [msg("chief-of-staff", ago: 7200)])
        let stale = live("agents-lab", pid: 22, peers: [msg("chief-of-staff", pid: 10, ago: OfficePlan.directedFor + 1)])
        let stranger = live("x", pid: 23, peers: [msg("someone-else", pid: 99, ago: 60)])
        let plan = OfficePlan(.init(live: [cos, viaPid, viaName, stale, stranger], coordinator: "cos", now: now))
        expectEqual(plan.rooms[0].lead, "cos")
        expectEqual(plan.rooms[0].members, ["supergrow", "warmdogo"])
        expectEqual(plan.deskOf, ["agents-lab": 0, "x": 1])
        // Without a coordinator (or once it ends), nobody is in a room.
        let alone = OfficePlan(.init(live: [viaPid, viaName], now: now))
        expectEqual(alone.rooms.count, 1)
        // Messaged by two leads: the newer message wins; started by one: that one, whatever the messages say.
        let lead2 = live("lead2", pid: 11, name: "lead2")
        let both = live("both", pid: 24, peers: [msg("chief-of-staff", pid: 10, ago: 600), msg("lead2", pid: 11, ago: 60)])
        let started = live("started", pid: 25, peers: [msg("lead2", pid: 11, ago: 60)])
        let two = OfficePlan(.init(live: [cos, lead2, both, started], coordinator: "cos", leads: ["lead2"],
                                   spawnedBy: ["started": "cos"], now: now))
        expectEqual(two.rooms.first { $0.lead == "lead2" }?.members, ["both"])
        expectEqual(two.rooms.first { $0.lead == "cos" }?.members, ["started"])
    }

    test("peer messages: the newest from each sender, with its first line, kept across the tail") {
        func line(_ name: String, _ pid: Int?, _ ts: String, _ body: String, queued: Bool = false) -> Data {
            var origin: [String: Any] = ["kind": "peer", "name": name, "body": body]
            if let pid { origin["verifiedPeerPid"] = pid }
            let obj: [String: Any] = queued
                ? ["type": "attachment", "timestamp": ts, "attachment": ["type": "queued_command", "origin": origin]]
                : ["type": "user", "isMeta": true, "timestamp": ts, "origin": origin]
            return try! JSONSerialization.data(withJSONObject: obj)
        }
        let lines = [
            line("cos", 10, "2026-11-29T03:00:00.000Z", "First\nsecond line"),
            line("cos", 10, "2026-11-29T04:00:00.000Z", "Newer one"),
            line("cos", 10, "2026-11-29T02:00:00.000Z", "Out of order, older"),
            line("lab", nil, "2026-11-29T05:00:00.000Z", "From the lab", queued: true),
            Data(#"{"type":"user","origin":{"kind":"peer","name":"x"},"timestamp":"not a date"}"#.utf8),
            Data(#"{"kind":"peer" broken"#.utf8),
            Data(#"{"type":"user","origin":{"kind":"human","name":"me","body":"\"kind\":\"peer\""},"timestamp":"2026-11-29T05:00:00.000Z"}"#.utf8),
        ]
        let found = PeerMessage.all(in: lines)
        expectEqual(found.map(\.name), ["cos", "lab"])
        expectEqual(found[0].text, "Newer one")
        expectEqual(found[0].pid, 10)
        expectEqual(found[1].pid, nil)
        expectEqual(PeerMessage.all(in: [line("cos", 10, "2026-11-29T03:00:00.000Z", "")]).first?.text, "")
        let noBody = Data(#"{"type":"user","isMeta":true,"timestamp":"2026-11-29T03:00:00.000Z","origin":{"kind":"peer","name":"quiet"}}"#.utf8)
        expectEqual(PeerMessage.all(in: [noBody]).first?.text, "")
        // Kept ones the tail no longer reaches stay; a newer one replaces an older.
        let kept = [PeerMessage(name: "old", pid: 5, at: Date(timeIntervalSince1970: 1), text: "long ago"),
                    PeerMessage(name: "cos", pid: 10, at: Date(timeIntervalSince1970: 2), text: "stale")]
        let merged = PeerMessage.merge(found, kept)
        expectEqual(merged.map(\.name), ["old", "cos", "lab"])
        expectEqual(merged[1].text, "Newer one")
    }

    test("walking routes go round furniture, by the aisles, the corridor and room doors") {
        let plan = OfficePlan(.init(live: [live("cos"), live("m"), live("a")], coordinator: "cos", spawnedBy: ["m": "cos"]))
        let desk = plan.placements["a"]!.seat.at
        let toHub = OfficeRoute.toHub(desk, in: plan)
        expectEqual(toHub.first, desk)
        expectEqual(toHub.last, OfficeRoute.hub)
        expectEqual(toHub[1], CGPoint(x: desk.x, y: desk.y + 0.75))
        // From the far side of the table: behind the chairs, to the door, out to the corridor.
        let far = plan.placements["m"]!.seat.at
        let out = OfficeRoute.toHub(far, in: plan)
        let room = plan.rooms[0]
        expect(out[1].y < room.table.minY, "goes behind the far chairs")
        expectEqual(out[2].x, room.origin.x + room.size.width - 0.875)
        expect(out.contains(CGPoint(x: out[2].x, y: OfficeRoute.corridor)))
        // From the head of the table: round its end first.
        let head = OfficeRoute.toHub(plan.placements["cos"]!.seat.at, in: plan)
        expectEqual(head[1], CGPoint(x: room.origin.x + 0.6, y: room.headSeat.at.y))
        expect(head[2].y > room.table.maxY, "then in front of the near chairs")
        // Near side: in front of the chairs.
        let near = OfficeRoute.toHub(room.seat(1).at, in: plan)
        expect(near[1].y > room.table.maxY)
        // Joined up, without repeats.
        let move = OfficeRoute.between(desk, far, in: plan)
        expectEqual(move.first, desk)
        expectEqual(move.last, far)
        expectEqual(move.filter { $0 == OfficeRoute.hub }.count, 1)
        // Within a room they meet at its door, without going out to the lobby.
        let inRoom = OfficeRoute.between(far, room.seat(1).at, in: plan)
        expect(!inRoom.contains(OfficeRoute.hub) && !inRoom.contains { $0.y >= OfficeRoute.corridor }, "stays in the room")
        // Along one aisle, straight there.
        let two = OfficePlan(.init(live: [live("x"), live("y")]))
        let a = two.placements["x"]!.seat.at, b = two.placements["y"]!.seat.at
        expectEqual(OfficeRoute.between(a, b, in: two), [a, CGPoint(x: a.x, y: a.y + 0.75), CGPoint(x: b.x, y: b.y + 0.75), b])
        expectEqual(OfficeRoute.arriving(at: desk, in: plan).first, OfficeRoute.outside)
        expectEqual(OfficeRoute.arriving(at: desk, in: plan).last, desk)
        expectEqual(OfficeRoute.leaving(from: desk, in: plan).last, OfficeRoute.outside)
        expectEqual(OfficeRoute.tidy([.zero, .zero, CGPoint(x: 1, y: 0)]), [.zero, CGPoint(x: 1, y: 0)])
    }

    test("a walk moves at an even pace and faces the way it's going") {
        let start = Date(timeIntervalSince1970: 0)
        let walk = OfficeWalk(points: [.zero, CGPoint(x: 2.2, y: 0), CGPoint(x: 2.2, y: -2.2)], start: start)
        expectEqual(walk.length, 4.4)
        expectEqual(walk.duration, 2)
        expectEqual(walk.end, start.addingTimeInterval(2))
        let early = walk.at(start.addingTimeInterval(-1))
        expectEqual(early.point, .zero)
        expectEqual(early.facing, .right)
        let half = walk.at(start.addingTimeInterval(0.5))
        expectEqual(half.point, CGPoint(x: 1.1, y: 0))
        expect(!half.done)
        expectEqual(walk.at(start.addingTimeInterval(1.5)).facing, .away)
        let end = walk.at(start.addingTimeInterval(9))
        expectEqual(end.point, CGPoint(x: 2.2, y: -2.2))
        expect(end.done)
        expectEqual(end.facing, .away)
        expectEqual(OfficeWalk(points: [.zero], start: start).at(start).facing, .toward)
        expectEqual(OfficeWalk.facing(from: .zero, to: CGPoint(x: 0, y: 1)), .toward)
        expectEqual(OfficeWalk.facing(from: .zero, to: CGPoint(x: -1, y: 0)), .toward)
    }

    test("a new message between running sessions is a visit; old ones, unknown senders and new receivers aren't") {
        let cos = live("cos", pid: 10, name: "chief-of-staff")
        let before: [String: [PeerMessage]] = ["sg": [msg("chief-of-staff", pid: 10, ago: 600)], "self": []]
        let sg = live("sg", pid: 20, peers: [msg("chief-of-staff", pid: 10, ago: 30, "Ship the fix\nmore"), msg("ghost", pid: 99, ago: 20)])
        let same = live("sg2", pid: 21, peers: [msg("chief-of-staff", pid: 10, ago: 600)])
        let fresh = live("new", pid: 22, peers: [msg("chief-of-staff", pid: 10, ago: 5)])
        let selfie = live("self", pid: 23, name: "self", peers: [msg("self", pid: 23, ago: 5)])
        let visits = OfficeVisit.new(before: before.merging(["sg2": same.peers]) { a, _ in a }, live: [cos, sg, same, fresh, selfie])
        expectEqual(visits, [OfficeVisit(from: "cos", to: "sg", text: "Ship the fix\nmore", at: now.addingTimeInterval(-30))])
        let older = OfficeVisit.new(before: ["sg": [], "b": []], live: [cos, sg, live("b", pid: 30, peers: [msg("chief-of-staff", pid: 10, ago: 300)])])
        expectEqual(older.map(\.to), ["b", "sg"])
        let seat = OfficeSeat(at: CGPoint(x: 2, y: 10), facing: .away)
        expectEqual(OfficeVisit.spot(beside: seat), CGPoint(x: 2.55, y: 10.45))
    }
}
