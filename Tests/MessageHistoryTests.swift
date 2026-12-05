import Foundation

func messageHistoryTests() {
    test("history: kept per session, newest last, blank skipped, a repeat moves up") {
        let box = Sandbox(); defer { box.cleanup() }
        expectEqual(MessageHistory.entries(for: "a"), [])
        MessageHistory.record("  first\n", for: "a")
        MessageHistory.record("second", for: "a")
        MessageHistory.record(" \n ", for: "a")
        MessageHistory.record("elsewhere", for: "b")
        expectEqual(MessageHistory.entries(for: "a"), ["first", "second"])
        MessageHistory.record("first", for: "a")
        expectEqual(MessageHistory.entries(for: "a"), ["second", "first"])
        expectEqual(MessageHistory.all(), ["a": ["second", "first"], "b": ["elsewhere"]])
    }
    test("history: the last 100 per session survive, read back from disk") {
        let box = Sandbox(); defer { box.cleanup() }
        for i in 0..<130 { MessageHistory.record("m\(i)", for: "a") }
        let kept = MessageHistory.entries(for: "a")
        expectEqual(kept.count, MessageHistory.limit)
        expectEqual(kept.first, "m30")
        expectEqual(kept.last, "m129")
        expect(FileManager.default.fileExists(atPath: MessageHistory.fileURL.path))
        box.write("history/history.json", "{not json")
        expectEqual(MessageHistory.all(), [:])
    }
    test("history: search is any case, newest first, everything for no query") {
        let entries = ["Fix the build", "run tests", "fix café typo", "deploy"]
        expectEqual(MessageHistory.matches("FIX", in: entries), ["fix café typo", "Fix the build"])
        expectEqual(MessageHistory.matches("cafe", in: entries), ["fix café typo"])
        expectEqual(MessageHistory.matches(" ", in: entries), ["deploy", "fix café typo", "run tests", "Fix the build"])
        expectEqual(MessageHistory.matches("nope", in: entries), [])
    }
    test("history: ↑ steps back keeping your text, ↓ past the newest brings it back") {
        let entries = ["one", "two", "three"]
        var b = HistoryBrowser()
        expectEqual(b.newer(in: entries), nil)                        // already on your text
        expectEqual(b.older(in: entries, current: "my draft"), "three")
        expectEqual(b.older(in: entries, current: "three"), "two")
        expectEqual(b.older(in: entries, current: "two"), "one")
        expectEqual(b.older(in: entries, current: "one"), nil)        // the oldest: stays
        expectEqual(b.index, 0)
        expectEqual(b.newer(in: entries), "two")
        expectEqual(b.newer(in: entries), "three")
        expectEqual(b.newer(in: entries), "my draft")
        expectEqual(b.index, nil)
        expectEqual(b.newer(in: entries), nil)
        // Reset after typing: the next ↑ starts from the newest again, keeping the new text.
        _ = b.older(in: entries, current: "x"); _ = b.older(in: entries, current: "x")
        b.reset()
        expectEqual(b, HistoryBrowser())
        expectEqual(b.older(in: entries, current: "edited"), "three")
        expectEqual(b.draft, "edited")
        // No history: nothing to recall.
        var empty = HistoryBrowser()
        expectEqual(empty.older(in: [], current: "x"), nil)
        // History that shrank under it: carries on from the oldest that's left.
        var shrunk = HistoryBrowser()
        _ = shrunk.older(in: entries, current: "")
        expectEqual(shrunk.older(in: ["only"], current: ""), "only")
    }
    test("history: ↑ only from the first line or an empty box, ↓ only from the last") {
        func at(_ i: Int, _ length: Int = 0) -> NSRange { NSRange(location: i, length: length) }
        let text = "line one\nline two"
        expect(HistoryKeys.recallsOlder("", selection: at(0)))
        expect(HistoryKeys.recallsOlder(text, selection: at(3)))
        expect(HistoryKeys.recallsOlder(text, selection: at(8)))    // end of the first line
        expect(!HistoryKeys.recallsOlder(text, selection: at(9)))   // start of the second
        expect(!HistoryKeys.recallsOlder(text, selection: at(0, 4)), "a selection: the cursor moves")
        expect(HistoryKeys.recallsOlder("short", selection: at(99))) // past the end is clamped
        expect(HistoryKeys.recallsNewer(text, selection: at(9)))
        expect(HistoryKeys.recallsNewer(text, selection: at(17)))
        expect(!HistoryKeys.recallsNewer(text, selection: at(8)))
        expect(!HistoryKeys.recallsNewer(text, selection: at(10, 2)))
        expect(HistoryKeys.recallsNewer("", selection: at(0)))
        expect(HistoryKeys.recallsNewer(text, selection: at(99)))
        // Multi-byte text counts in UTF-16, as NSTextView does.
        expect(HistoryKeys.recallsOlder("😀😀\nx", selection: at(4)))
        expect(!HistoryKeys.recallsOlder("😀😀\nx", selection: at(5)))
    }
    test("history: the cursor lands where the same key keeps browsing") {
        expectEqual(HistoryKeys.caret(in: "first\nsecond", older: true), 5)
        expectEqual(HistoryKeys.caret(in: "one line", older: true), 8)
        expectEqual(HistoryKeys.caret(in: "first\nsecond", older: false), 12)
        expectEqual(HistoryKeys.caret(in: "😀", older: false), 2)
    }
}
