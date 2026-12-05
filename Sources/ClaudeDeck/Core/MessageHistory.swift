import Foundation

/// The messages you've sent from a session's message box, oldest first, kept on disk so ↑ and
/// ⌃R find them after Deck restarts. Only what you typed there: not replies sent from cards.
enum MessageHistory {
    /// Tests point this at a temporary folder.
    nonisolated(unsafe) static var dir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ClaudeDeck")
    static var fileURL: URL { dir.appendingPathComponent("history.json") }
    /// Kept per session; older ones are dropped.
    static let limit = 100

    static func all() -> [String: [String]] {
        guard let data = try? Data(contentsOf: fileURL),
              let history = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return history
    }

    static func entries(for session: String) -> [String] { all()[session] ?? [] }

    /// Adds a sent message as the newest. Sending the same text again moves it up rather than
    /// listing it twice; blank text isn't kept.
    static func record(_ text: String, for session: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var history = all()
        var entries = history[session] ?? []
        entries.removeAll { $0 == text }
        entries.append(text)
        history[session] = Array(entries.suffix(limit))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(history).write(to: fileURL, options: .atomic)
    }

    /// ⌃R: the entries containing `query` (any case), newest first; all of them for an empty query.
    static func matches(_ query: String, in entries: [String]) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.reversed().filter { q.isEmpty || $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// Stepping through a session's history with ↑/↓, as a shell does. The text in the box when you
/// first step back is kept, and stepping forward past the newest message brings it back.
struct HistoryBrowser: Equatable {
    /// The entry showing, or nil for your own text.
    private(set) var index: Int?
    private(set) var draft = ""

    /// The next older entry, or nil if there isn't one (the box stays as it is).
    mutating func older(in entries: [String], current: String) -> String? {
        let i: Int
        if let index { i = min(index, entries.count) - 1 } else { i = entries.count - 1; draft = current }
        guard i >= 0 else { return nil }
        index = i
        return entries[i]
    }

    /// The next newer entry, or your own text after the newest; nil when already showing it.
    mutating func newer(in entries: [String]) -> String? {
        guard let index else { return nil }
        if index + 1 < entries.count {
            self.index = index + 1
            return entries[index + 1]
        }
        self.index = nil
        return draft
    }

    /// Typing, sending or switching sessions: back to your own text.
    mutating func reset() { self = HistoryBrowser() }
}

/// When ↑ and ↓ browse history instead of moving the cursor. Offsets are UTF-16, as NSTextView's.
enum HistoryKeys {
    /// ↑: the box is empty, or the cursor (nothing selected) is on its first line.
    static func recallsOlder(_ text: String, selection: NSRange) -> Bool {
        if text.isEmpty { return true }
        guard selection.length == 0 else { return false }
        let ns = text as NSString
        return ns.range(of: "\n", range: NSRange(location: 0, length: min(selection.location, ns.length))).location == NSNotFound
    }

    /// ↓: the cursor (nothing selected) is on the box's last line.
    static func recallsNewer(_ text: String, selection: NSRange) -> Bool {
        guard selection.length == 0 else { return false }
        let ns = text as NSString
        let from = min(selection.location, ns.length)
        return ns.range(of: "\n", range: NSRange(location: from, length: ns.length - from)).location == NSNotFound
    }

    /// Where the cursor goes after a recall: the end of the first line going back (so ↑ again keeps
    /// going back), the end going forward (so ↓ again keeps going forward).
    static func caret(in text: String, older: Bool) -> Int {
        let ns = text as NSString
        guard older else { return ns.length }
        let newline = ns.range(of: "\n")
        return newline.location == NSNotFound ? ns.length : newline.location
    }
}
