import AppKit

/// One message per line; `pad` makes lines long, like real transcripts.
private func message(_ i: Int, pad: Int = 0, twoTexts: Bool = false) -> [String: Any] {
    if twoTexts {
        return ["type": "assistant", "uuid": "u\(i)", "message": ["content": [["type": "text", "text": "a\(i)"], ["type": "text", "text": "b\(i)"]]]]
    }
    return ["type": i % 2 == 0 ? "user" : "assistant", "uuid": "u\(i)",
            "message": ["content": (i % 2 == 0 ? "question \(i) " : "answer \(i) ") + String(repeating: "x", count: pad)]]
}

private func firstUUID(_ p: TranscriptParser) -> String { String(p.items.first!.id.split(separator: "-")[0]) }

func historyTests() {
    test("lines before a point, reading further back for long lines") {
        let box = Sandbox(); defer { box.cleanup() }
        let url = box.write("t.jsonl", "first\n" + String(repeating: "y", count: 500) + "\nthird\nfourth\n")
        let (all, _) = TailReader.readLines(url, from: nil, maxBytes: 10_000)
        expectEqual(all.map(\.offset), [0, 6, 507, 513])
        let text = try String(contentsOf: url, encoding: .utf8)
        for line in all {
            let start = text.utf8.index(text.utf8.startIndex, offsetBy: Int(line.offset))
            expect(text.utf8[start...].starts(with: line.data))
        }
        // 10 bytes back from "fourth" finds "third"; from "third" it keeps doubling past the long line.
        expectEqual(TailReader.lines(before: 513, in: url, chunk: 10).map(\.offset), [507])
        expectEqual(TailReader.lines(before: 507, in: url, chunk: 10).map(\.offset), [0, 6])
        expectEqual(TailReader.lines(before: 6, in: url, chunk: 10).map(\.offset), [0])
        expectEqual(TailReader.lines(before: 513, in: url, chunk: 10_000).count, 3)
        expect(TailReader.lines(before: 5, in: box.root.appendingPathComponent("missing"), chunk: 10).isEmpty)
        expectEqual(TailReader.lines(before: 10_000, in: url, chunk: 10).count, 4) // past the end: the whole file
    }
    test("a long session: the latest part first, earlier history on demand") {
        let box = Sandbox(); defer { box.cleanup() }
        var records: [[String: Any]] = [
            ["type": "ai-title", "aiTitle": "Old title"],
            ["type": "queue-operation", "operation": "enqueue", "content": "old queued"],
        ]
        records += (0..<2000).map { message($0, pad: 3000) } // ~6MB: more than the first read
        records.append(["type": "ai-title", "aiTitle": "New title"])
        let url = box.jsonl("t.jsonl", records)
        let p = TranscriptParser(url: url)
        p.refresh()
        expectEqual(p.items.count, TranscriptParser.maxItems)
        expect(p.hasEarlier)
        expectEqual(firstUUID(p), "u1400")
        expect(p.loadEarlier(minItems: 150, chunk: 100_000))
        expect(p.items.count >= 750)
        let ids = p.items.map { Int($0.id.split(separator: "-")[0].dropFirst())! }
        expect(ids == Array(ids.first!...1999), "no gaps or repeats")
        // Following new messages doesn't drop the history you loaded.
        let h = try FileHandle(forWritingTo: url); h.seekToEndOfFile()
        h.write(try JSONSerialization.data(withJSONObject: message(2000))); h.write(Data("\n".utf8)); try h.close()
        p.refresh()
        expectEqual(p.items.count, ids.count + 1)
        // All the way back: the old title and queue are history, not the current state.
        p.loadEarlier(minItems: 100_000, chunk: 1_000_000)
        expectEqual(p.items.count, 2001)
        expect(!p.hasEarlier)
        expect(!p.loadEarlier())
        expectEqual(p.title, "New title")
        expectEqual(p.queued, [])
    }
    test("huge lines: the first load reads further back for enough messages") {
        let box = Sandbox(); defer { box.cleanup() }
        let url = box.jsonl("t.jsonl", (0..<420).map { message($0, pad: $0 < 400 ? 6_000 : 300_000) })
        let p = TranscriptParser(url: url)
        p.refresh()
        expect(p.items.count >= TranscriptParser.minFirstLoad)
        expect(p.hasEarlier)
        expectEqual(p.items.last.map { String($0.id.split(separator: "-")[0]) }, "u419")
    }
    test("trimming cuts at a line boundary") {
        let box = Sandbox(); defer { box.cleanup() }
        let url = box.jsonl("t.jsonl", (0..<1000).map { message($0, twoTexts: true) } + [message(1000)])
        let p = TranscriptParser(url: url)
        p.refresh()
        expectEqual(p.items.count, TranscriptParser.maxItems - 1) // not half of line 700
        expectEqual(firstUUID(p), "u701")
        p.loadEarlier(minItems: 1, chunk: 60)
        expectEqual(p.items.count, TranscriptParser.maxItems + 1) // line 700, both halves
        expectEqual(firstUUID(p), "u700")
    }
    test("nothing but blank lines before") {
        let box = Sandbox(); defer { box.cleanup() }
        let body = (0..<700).map { String(decoding: try! JSONSerialization.data(withJSONObject: message($0)), as: UTF8.self) }
        let url = box.write("t.jsonl", "\n\n\n" + body.joined(separator: "\n") + "\n")
        let p = TranscriptParser(url: url)
        p.refresh()
        p.loadEarlier(minItems: 1_000)
        expectEqual(p.items.count, 700)
        expect(!p.hasEarlier)
        let empty = TranscriptParser(url: box.write("e.jsonl", ""))
        empty.refresh()
        expect(!empty.hasEarlier)
    }
    test("transcript view: the top row, loading on scroll up, keeping your place") {
        var asked = 0
        let ctl = TranscriptTextController(openURL: { _ in true })
        ctl.onReachTop = { asked += 1 }
        let scroll = ctl.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.tile()
        let tv = ctl.textView!
        func content(_ range: ClosedRange<Int>, earlier: Bool) -> TranscriptContent {
            TranscriptContent(blocks: range.map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:], queued: [],
                              outgoing: [], cwd: "", status: .idle, openToolId: nil, loaded: true, hasEarlier: earlier)
        }
        ctl.content = content(50...99, earlier: true)
        ctl.render(force: false)
        expect(tv.string.hasPrefix("↑ Earlier messages load as you scroll up"))
        expect(ctl.textView(tv, clickedOnLink: TranscriptRenderer.earlierLink, at: 0))
        expectEqual(asked, 1)
        // Scroll to the top: asks for more, and reading position survives the insert above.
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 100)); scroll.reflectScrolledClipView(clip)
        ctl.userScrolled()
        expectEqual(asked, 2)
        let y = clip.bounds.minY
        let probe = tv.layoutManager!.characterIndexForGlyph(at: tv.layoutManager!.glyphIndex(for: NSPoint(x: 40, y: y + 40), in: tv.textContainer!))
        let reading = (tv.string as NSString).substring(with: (tv.string as NSString).lineRange(for: NSRange(location: probe, length: 0)))
        ctl.content = content(0...99, earlier: false)
        ctl.render(force: false)
        expect(!tv.string.contains("Earlier messages"))
        let after = tv.layoutManager!.characterIndexForGlyph(at: tv.layoutManager!.glyphIndex(for: NSPoint(x: 40, y: clip.bounds.minY + 40), in: tv.textContainer!))
        expectEqual((tv.string as NSString).substring(with: (tv.string as NSString).lineRange(for: NSRange(location: after, length: 0))), reading)
        // Nothing earlier: scrolling up doesn't ask.
        clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
        ctl.userScrolled()
        expectEqual(asked, 2)
    }
    test("transcript view: switching away and back keeps your reading place") {
        TranscriptTextController.places = [:]
        func content(_ range: ClosedRange<Int>, focus: String? = nil) -> TranscriptContent {
            TranscriptContent(blocks: range.map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:], queued: [],
                              outgoing: [], cwd: "", status: .idle, openToolId: nil, loaded: true, focus: focus)
        }
        func open(_ c: TranscriptContent, key: String? = "s") -> (TranscriptTextController, NSScrollView) {
            let ctl = TranscriptTextController(openURL: { _ in true })
            ctl.placeKey = key
            let scroll = ctl.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
            scroll.tile()
            ctl.content = c
            ctl.render(force: false)
            return (ctl, scroll)
        }
        func topLine(_ ctl: TranscriptTextController, _ scroll: NSScrollView) -> String {
            let tv = ctl.textView!, lm = tv.layoutManager!
            let i = lm.characterIndexForGlyph(at: lm.glyphIndex(for: NSPoint(x: 40, y: scroll.contentView.bounds.minY + 30), in: tv.textContainer!))
            return (tv.string as NSString).substring(with: (tv.string as NSString).lineRange(for: NSRange(location: i, length: 0)))
        }
        // Read partway up, then leave.
        let (first, scroll) = open(content(0...59))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
        first.userScrolled()
        let reading = topLine(first, scroll)
        // Back, with new messages below: the same text at the top.
        let (back, scroll2) = open(content(0...69))
        expectEqual(topLine(back, scroll2), reading)
        // More arrives, and layout settles afterwards: still the same line.
        back.content = content(0...79)
        back.render(force: false)
        _ = waitUntil(0.4) { false }
        expectEqual(topLine(back, scroll2), reading)
        // At the bottom: forgotten, so it follows the latest again.
        let clip = scroll2.contentView
        clip.scroll(to: NSPoint(x: 0, y: back.textView!.frame.height)); scroll2.reflectScrolledClipView(clip)
        back.userScrolled()
        expect(TranscriptTextController.places["s"] == nil)
        let (latest, scroll3) = open(content(0...69))
        expect(scroll3.contentView.bounds.maxY >= latest.textView!.frame.height - 40, "at the bottom")
        // Text no longer there, opened from search, or no key: nothing to restore.
        TranscriptTextController.places["s"] = ("gone", 0, 0)
        let (_, scroll4) = open(content(0...69))
        expect(scroll4.contentView.bounds.minY > 0, "falls back to the bottom")
        TranscriptTextController.places["s"] = (reading, 0, 0)
        _ = open(content(0...69, focus: "message 3"))
        let (none, _) = open(content(0...9), key: nil)
        none.userScrolled()
        let (empty, _) = open(TranscriptContent(blocks: [], results: [:], queued: [], outgoing: [], cwd: "", status: .idle,
                                                openToolId: nil, loaded: true))
        empty.userScrolled()
        TranscriptTextController.places = [:]
    }
    test("transcript view: sending jumps to the bottom, however the message shows") {
        TranscriptTextController.places = [:]
        func content(_ count: Int = 60, queued: [String] = [], outgoing: [OutgoingMessage] = [], sends: Int) -> TranscriptContent {
            var c = TranscriptContent(blocks: (0..<count).map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:],
                                      queued: queued, outgoing: outgoing, cwd: "", status: .busy, openToolId: nil, loaded: true)
            c.sends = sends
            return c
        }
        func open(_ c: TranscriptContent) -> (TranscriptTextController, NSScrollView) {
            let ctl = TranscriptTextController(openURL: { _ in true })
            ctl.placeKey = "s"
            let scroll = ctl.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
            scroll.tile()
            ctl.content = c
            ctl.render(force: false)
            return (ctl, scroll)
        }
        let (ctl, scroll) = open(content(sends: 0))
        let clip = scroll.contentView
        func atBottom() -> Bool { clip.bounds.maxY >= ctl.textView!.frame.height - 1 }
        func scrollUp() {
            clip.scroll(to: NSPoint(x: 0, y: 200)); scroll.reflectScrolledClipView(clip)
            ctl.userScrolled()
            expect(!atBottom(), "scrolled up")
            expect(TranscriptTextController.places["s"] != nil, "place remembered")
        }
        func show(_ c: TranscriptContent) { ctl.content = c; ctl.render(force: false) }
        // Held while Claude works (a session Deck runs): it shows as queued, never as "Sending…".
        scrollUp()
        show(content(queued: ["next"], sends: 1))
        expect(atBottom(), "a held message jumps to the bottom")
        expect(TranscriptTextController.places["s"] == nil, "and forgets where you were")
        // Claude's reply arrives: followed.
        show(content(62, queued: ["next"], sends: 1))
        expect(atBottom(), "follows the reply")
        // The last "Sending…" landed and a new one replaced it before a render: the count of
        // bubbles is the same, but it's a new message.
        show(content(62, outgoing: [OutgoingMessage(text: "a", images: [])], sends: 2))
        scrollUp()
        show(content(62, outgoing: [OutgoingMessage(text: "b", images: [])], sends: 3))
        expect(atBottom(), "a new message, with as many bubbles as before, jumps to the bottom")
        // Nothing visible changed, but you sent (e.g. it landed at once): still jumps.
        let same = content(62, sends: 3)
        show(same)
        scrollUp()
        show(content(62, sends: 4))
        expect(atBottom(), "a send with nothing else new jumps to the bottom")
        // New content without a send leaves you where you were reading.
        scrollUp()
        let reading = clip.bounds.minY
        show(content(64, sends: 4))
        expectEqual(clip.bounds.minY, reading)
        // Opening a conversation you'd sent in before (and scrolled up in since) keeps your place.
        let (back, scroll2) = open(content(64, sends: 4))
        expect(scroll2.contentView.bounds.maxY < back.textView!.frame.height - 1, "back where you were reading")
        TranscriptTextController.places = [:]
    }
    test("transcript view: go to bottom hides once the latest message is in view, however it got there") {
        TranscriptTextController.places = [:]
        func content(_ count: Int, live: String? = nil, status: SessionStatus = .busy) -> TranscriptContent {
            var c = TranscriptContent(blocks: (0..<count).map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:],
                                      queued: [], outgoing: [], cwd: "", status: status, openToolId: nil, loaded: true)
            c.live = live
            return c
        }
        let ctl = TranscriptTextController(openURL: { _ in true })
        var reported: [Bool] = []
        ctl.onAwayChange = { reported.append($0) }
        let scroll = ctl.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.tile()
        // Claude's reply streaming in, long.
        ctl.content = content(60, live: String(repeating: "streaming words ", count: 60))
        ctl.render(force: false)
        let clip = scroll.contentView
        let tv = ctl.textView!
        func scrollUp() {
            clip.scroll(to: NSPoint(x: 0, y: tv.frame.height - clip.bounds.height - 150)); scroll.reflectScrolledClipView(clip)
            ctl.userScrolled()
        }
        func lastLineInView() -> Bool {
            let lm = tv.layoutManager!
            return clip.bounds.maxY >= lm.usedRect(for: tv.textContainer!).maxY + tv.textContainerOrigin.y - 40
        }
        scrollUp()
        expect(ctl.away)
        // The reply lands as a shorter message and a new turn starts: the text gets shorter than
        // where you'd scrolled, so the view ends up at the bottom with the last message showing.
        // The text view's height only settles after the render, which used to leave the button up.
        ctl.content = content(61, status: .idle)
        ctl.render(force: false)
        _ = waitUntil(0.3) { false }
        expect(lastLineInView())
        expect(!ctl.away, "last message in view: hidden")
        expectEqual(reported, [true, false])
        // Moved to the bottom by something other than your scrolling (no userScrolled): hidden too.
        scrollUp()
        expect(ctl.away)
        clip.scroll(to: NSPoint(x: 0, y: tv.frame.height - clip.bounds.height)); scroll.reflectScrolledClipView(clip)
        expect(!ctl.away)
        // The view gets taller (a prompt card goes) and shows the end: hidden.
        scrollUp()
        expect(ctl.away)
        scroll.frame.size.height = 500
        scroll.tile()
        expect(!ctl.away)
        expectEqual(reported, [true, false, true, false, true, false])
        // At the bottom with no button means following: new output scrolls into view.
        ctl.content = content(70, status: .busy)
        ctl.render(force: false)
        expect(!ctl.away)
        expect(lastLineInView(), "new messages followed")
        expectEqual(reported, [true, false, true, false, true, false])
    }
    test("transcript view: new output is followed once the latest message is back in view, however it got there") {
        TranscriptTextController.places = [:]
        func content(_ count: Int, live: String? = nil) -> TranscriptContent {
            var c = TranscriptContent(blocks: (0..<count).map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:],
                                      queued: [], outgoing: [], cwd: "", status: .busy, openToolId: nil, loaded: true)
            c.live = live
            return c
        }
        let ctl = TranscriptTextController(openURL: { _ in true })
        ctl.placeKey = "s"
        let scroll = ctl.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.tile()
        let clip = scroll.contentView
        let tv = ctl.textView!
        func lastLineInView() -> Bool {
            clip.bounds.maxY >= tv.layoutManager!.usedRect(for: tv.textContainer!).maxY + tv.textContainerOrigin.y - 1
        }
        func scrollUp() {
            clip.scroll(to: NSPoint(x: 0, y: tv.frame.height - clip.bounds.height - 150)); scroll.reflectScrolledClipView(clip)
            ctl.userScrolled()
            expect(ctl.away, "scrolled up")
        }
        var count = 40
        func arrives(_ why: String) {
            count += 3
            ctl.content = content(count)
            ctl.render(force: false)
            expect(lastLineInView(), "new output followed after \(why)")
            expect(!ctl.away)
        }
        ctl.content = content(count)
        ctl.render(force: false)
        arrives("opening")
        // A streamed reply lands as a shorter message: the text shrinks under where you'd scrolled.
        scrollUp()
        ctl.content = content(count, live: String(repeating: "streaming words ", count: 80))
        ctl.render(force: false)
        scrollUp()
        ctl.content = content(count)
        ctl.render(force: false)
        _ = waitUntil(0.3) { false }
        arrives("the text got shorter")
        // Back down without a live scroll (keyboard, End, a wheel that doesn't track).
        scrollUp()
        expect(TranscriptTextController.places["s"] != nil)
        clip.scroll(to: NSPoint(x: 0, y: tv.frame.height - clip.bounds.height)); scroll.reflectScrolledClipView(clip)
        expect(TranscriptTextController.places["s"] == nil, "the place you'd scrolled to is forgotten")
        arrives("scrolling down without a live scroll")
        // The view gets taller (a prompt card goes) and shows the end.
        scroll.frame.size.height = 200
        scroll.tile()
        scrollUp()
        scroll.frame.size.height = 500
        scroll.tile()
        arrives("the view got taller")
        // Scrolled up and still up: new output leaves you where you were reading.
        scroll.frame.size.height = 300
        scroll.tile()
        scrollUp()
        let reading = clip.bounds.minY
        ctl.content = content(count + 3)
        ctl.render(force: false)
        expectEqual(clip.bounds.minY, reading)
        expect(ctl.away)
        TranscriptTextController.places = [:]
    }
    test("transcript view: go to bottom shows when you scroll up, and takes you back") {
        TranscriptTextController.places = [:]
        func content(_ count: Int) -> TranscriptContent {
            TranscriptContent(blocks: (0..<count).map { .item(item(.assistant("message \($0)"), "m\($0)")) }, results: [:],
                              queued: [], outgoing: [], cwd: "", status: .busy, openToolId: nil, loaded: true)
        }
        let ctl = TranscriptTextController(openURL: { _ in true })
        ctl.placeKey = "s"
        var reported: [Bool] = []
        ctl.onAwayChange = { reported.append($0) }
        let scroll = ctl.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.tile()
        ctl.content = content(60)
        ctl.render(force: false)
        let clip = scroll.contentView
        let tv = ctl.textView!
        func atBottom() -> Bool { clip.bounds.maxY >= tv.frame.height - 1 }
        func scrollTo(fromBottom gap: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: tv.frame.height - clip.bounds.height - gap)); scroll.reflectScrolledClipView(clip)
            ctl.userScrolled()
        }
        expect(!ctl.away, "at the bottom: hidden")
        expectEqual(reported, [])
        // Within isAtBottom's slack still counts as the bottom: no button, still following.
        scrollTo(fromBottom: 30)
        expect(!ctl.away)
        expectEqual(reported, [])
        // Scrolled up: shown, once.
        scrollTo(fromBottom: 400)
        expect(ctl.away)
        scrollTo(fromBottom: 500)
        expectEqual(reported, [true])
        // New messages while you read: still shown, and you stay where you were.
        let reading = clip.bounds.minY
        ctl.content = content(62)
        ctl.render(force: false)
        expectEqual(clip.bounds.minY, reading)
        expect(ctl.away)
        // A prompt card takes space under the conversation (it gets shorter): still away, not re-reported.
        scroll.frame.size.height = 200
        scroll.tile()
        expect(ctl.away)
        expectEqual(reported, [true])
        // The button: to the last message, place forgotten, following new messages again.
        expect(TranscriptTextController.places["s"] != nil)
        ctl.goToBottom()
        expect(atBottom(), "at the latest message")
        expect(!ctl.away)
        expectEqual(reported, [true, false])
        expect(TranscriptTextController.places["s"] == nil, "forgets where you were")
        ctl.content = content(64)
        ctl.render(force: false)
        expect(atBottom(), "follows new messages")
        // The card goes and the conversation grows again: still at the bottom, still hidden.
        scroll.frame.size.height = 300
        scroll.tile()
        expect(atBottom())
        expectEqual(reported, [true, false])
        // Scrolling back down yourself hides it too.
        scrollTo(fromBottom: 400)
        scrollTo(fromBottom: 0)
        expectEqual(reported, [true, false, true, false])
        // Opened from search: the message you searched for, with the way back to the latest.
        var found = content(64)
        found.focus = "message 3"
        ctl.content = found
        ctl.render(force: false)
        expect(ctl.away, "a search result away from the bottom shows it")
        // Back in a conversation you'd scrolled up in: shown straight away.
        let back = TranscriptTextController(openURL: { _ in true })
        back.placeKey = "s"
        let scroll2 = back.makeScrollView()
        scroll2.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll2.tile()
        ctl.goToBottom()
        scrollTo(fromBottom: 400)
        back.content = content(64)
        back.render(force: false)
        expect(back.away, "restored place shows it")
        TranscriptTextController.places = [:]
    }
}