import Foundation

private func live(_ id: String, _ status: SessionStatus = .idle, bg: Bool = false, pid: Int32? = 1,
                  handoffs: [Handoff] = []) -> Session {
    var s = session(id, status: status, pid: pid)
    s.isBackground = bg
    s.handoffs = handoffs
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

    test("a session keeps its desk; ended sessions free theirs, and newcomers take the lowest free one") {
        let plan = OfficePlan(.init(live: [live("new"), live("b"), live("a")], deskOf: ["a": 5, "b": 1, "gone": 0]))
        expectEqual(plan.deskOf, ["a": 5, "b": 1, "new": 0])
        expectEqual(plan.desks.count, 8)
        // Two sessions remembering one desk: the first keeps it.
        let clash = OfficePlan(.init(live: [live("a"), live("b")], deskOf: ["a": 0, "b": 0, "x": -1]))
        expectEqual(clash.deskOf, ["a": 0, "b": 1])
        // A remembered desk far along keeps the rows up to it.
        expectEqual(OfficePlan(.init(live: [live("a")], deskOf: ["a": 3])).desks.count, 4)
        expectEqual(OfficePlan(.init(live: [live("a")], deskOf: ["a": 4])).desks.count, 8)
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
