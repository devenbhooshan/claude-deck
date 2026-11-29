import Foundation

/// Someone walking (or delivering a message), where they are this frame.
struct OfficeWalker: Equatable {
    var point: CGPoint
    var facing: OfficeFacing
}

/// Someone on their way out, drawn as they were, fading at the door.
struct OfficeLeaver {
    var session: Session
    var walker: OfficeWalker
    var alpha: Double
}

/// A message being delivered: the visitor has arrived and is saying its first line.
struct OfficeTalk: Equatable {
    var visit: OfficeVisit
    var point: CGPoint
}

/// What moves in the office: people walking to a new seat, coming in, going out, and going over
/// to another session's desk to deliver a message (one at a time, so it stays readable). Each walk
/// is timed when it starts, so a frame is just a question of where everyone is at that moment.
struct OfficeMotion {
    private var seats: [String: CGPoint] = [:]
    private var sessions: [String: Session] = [:]
    private var peers: [String: [PeerMessage]] = [:]
    private var walks: [String: OfficeWalk] = [:]
    private var leaving: [String: (session: Session, walk: OfficeWalk)] = [:]
    private var visits: [(visit: OfficeVisit, there: OfficeWalk, talkEnds: Date, back: OfficeWalk)] = []
    private var started = false

    /// Until when something moves (the frame rate drops back after it).
    private(set) var busyUntil = Date.distantPast

    /// Catches up with the office: walks for whoever's spot changed, and visits for new messages.
    /// The first call only takes note, so opening the office doesn't replay everything.
    mutating func update(_ plan: OfficePlan, live: [Session], now: Date, still: Bool) {
        let spots = plan.placements.mapValues(\.seat.at)
        let byId = Dictionary(live.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        defer {
            seats = spots
            sessions = byId.filter { spots[$0.key] != nil }
            peers = byId.mapValues(\.peers)
            started = !spots.isEmpty
            walks = walks.filter { $0.value.end > now }
            leaving = leaving.filter { $0.value.walk.end > now }
            visits = visits.filter { $0.back.end > now }
            busyUntil = ([busyUntil] + walks.values.map(\.end) + leaving.values.map(\.walk.end) + visits.map(\.back.end)).max()!
        }
        // Nothing to compare with yet (the office just opened, or sessions are still loading): take note.
        guard started, !seats.isEmpty else { return }
        if still { walks = [:]; leaving = [:] }
        for (id, target) in spots where !still {
            if let from = seats[id] {
                guard from != target else { continue }
                let here = walks[id]?.at(now).point ?? from
                walks[id] = OfficeWalk(points: OfficeRoute.between(here, target, in: plan), start: now)
            } else {
                walks[id] = OfficeWalk(points: OfficeRoute.arriving(at: target, in: plan), start: now)
            }
        }
        for (id, from) in seats where spots[id] == nil && !still {
            guard let session = sessions[id] else { continue }
            let here = walks[id]?.at(now).point ?? from
            leaving[id] = (session, OfficeWalk(points: OfficeRoute.leaving(from: here, in: plan), start: now))
            walks[id] = nil
        }
        // Messages: each visit starts once the one before is over (and its walkers have sat down).
        var next = max(now, visits.last?.back.end ?? now, walks.values.map(\.end).max() ?? now)
        for visit in OfficeVisit.new(before: peers, live: live) {
            guard let from = plan.placements[visit.from]?.seat.at, let seat = plan.placements[visit.to]?.seat else { continue }
            let spot = still ? from : OfficeVisit.spot(beside: seat)
            let there = OfficeWalk(points: still ? [from] : OfficeRoute.between(from, spot, in: plan), start: next)
            let talkEnds = there.end.addingTimeInterval(OfficeVisit.talk)
            let back = OfficeWalk(points: still ? [from] : OfficeRoute.between(spot, from, in: plan), start: talkEnds)
            visits.append((visit, there, talkEnds, back))
            next = back.end.addingTimeInterval(0.4)
        }
    }

    /// Who's walking, who's leaving, and who's talking at `date`.
    func frame(at date: Date) -> (walking: [String: OfficeWalker], leaving: [OfficeLeaver], talk: OfficeTalk?) {
        var walking: [String: OfficeWalker] = [:]
        for (id, walk) in walks where walk.end > date {
            let p = walk.at(date)
            walking[id] = OfficeWalker(point: p.point, facing: p.facing)
        }
        var talk: OfficeTalk?
        for v in visits where v.there.start <= date && v.back.end > date {
            let walk = date < v.talkEnds ? v.there : v.back
            let p = walk.at(date)
            // While talking they face the person they're talking to.
            let talking = date >= v.there.end && date < v.talkEnds
            walking[v.visit.from] = OfficeWalker(point: p.point, facing: talking ? .away : p.facing)
            if talking { talk = OfficeTalk(visit: v.visit, point: p.point) }
        }
        let leavers = leaving.values.compactMap { entry -> OfficeLeaver? in
            guard entry.walk.end > date else { return nil }
            let p = entry.walk.at(date)
            // Fade over the last second, through the door.
            let alpha = min(1, max(0, entry.walk.end.timeIntervalSince(date)))
            return OfficeLeaver(session: entry.session, walker: OfficeWalker(point: p.point, facing: p.facing), alpha: alpha)
        }
        return (walking, leavers, talk)
    }
}
