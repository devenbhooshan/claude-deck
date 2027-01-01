import Foundation

/// The sessions Deck has run itself (`claude -p` with stream-json), kept in Application Support.
///
/// Claude Code marks their transcripts as headless (entrypoint "sdk-cli"), the same as scripts and
/// Deck's own one-off checks, which Deck leaves out of Recent. This list is how Deck knows which of
/// those are your conversations, and which were still running when Deck quit, to offer them back.
struct DeckRun: Codable, Equatable {
    let sessionId: String
    let cwd: String
    var name: String?
    let startedAt: Date
    /// It was running when Deck quit: Deck offers to resume it at the next launch.
    var resumeOnLaunch = false
}

enum DeckRuns {
    /// Tests point this at a temporary folder.
    nonisolated(unsafe) static var dir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ClaudeDeck")
    static var fileURL: URL { dir.appendingPathComponent("deck-runs.json") }
    /// Older entries are dropped beyond this many; Recent only goes back a week anyway.
    nonisolated(unsafe) static var limit = 500

    static func all() -> [DeckRun] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([DeckRun].self, from: data)) ?? []
    }

    static var ids: Set<String> { Set(all().map(\.sessionId)) }

    /// Adds a session, or updates it (keeping when it first started).
    static func record(_ run: DeckRun) {
        change { runs in
            if let i = runs.firstIndex(where: { $0.sessionId == run.sessionId }) {
                runs[i].name = run.name ?? runs[i].name
                runs[i].resumeOnLaunch = run.resumeOnLaunch
            } else {
                runs.append(run)
            }
        }
    }

    /// Marks which sessions to offer back at the next launch (and clears the rest).
    static func setResumeOnLaunch(_ ids: Set<String>) {
        change { runs in
            for i in runs.indices { runs[i].resumeOnLaunch = ids.contains(runs[i].sessionId) }
        }
    }

    /// No longer Deck's (you moved it to a terminal): it's listed and resumed as any other session.
    static func forget(_ sessionId: String) {
        change { runs in runs.removeAll { $0.sessionId == sessionId } }
    }

    /// The sessions to offer back, newest first.
    static var toResume: [DeckRun] {
        all().filter(\.resumeOnLaunch).sorted { $0.startedAt > $1.startedAt }
    }

    private static func change(_ body: (inout [DeckRun]) -> Void) {
        var runs = all()
        body(&runs)
        if runs.count > limit {
            runs = Array(runs.sorted { $0.startedAt > $1.startedAt }.prefix(limit))
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? enc.encode(runs).write(to: fileURL, options: .atomic)
    }
}

/// A running session Deck runs, as its connection to it stands right now.
struct DeckRunSnapshot {
    let sessionId: String
    let pid: Int32?
    let cwd: String
    let name: String?
    /// The title Claude Code gave it, until its transcript has one.
    let title: String?
    let startedAt: Date
    /// "busy", "waiting" or "idle" (`HeadlessState.status`).
    let status: String
    let statusSince: Date?
    /// The oldest prompt waiting for you.
    let ask: PermissionAsk?
    /// Its permission mode, as Claude Code last reported it.
    var mode: String? = nil
    /// Claude's tasks that are running, or ran in the background (`HeadlessState.tasks`).
    var tasks: [DeckTask] = []
    /// The claude.ai session it's connected to with Remote Control, if it is.
    var remoteId: String? = nil
}
