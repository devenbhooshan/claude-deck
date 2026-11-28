import Foundation

func sessionIconTests() {
    test("an icon is the first emoji typed or pasted, and nothing else") {
        expectEqual(SessionIcon.normalize("🚀"), "🚀")
        expectEqual(SessionIcon.normalize("  🐛 bugs"), "🐛")  // text around it is dropped
        expectEqual(SessionIcon.normalize("🦊🐙"), "🦊")  // only one
        expectEqual(SessionIcon.normalize("☕️"), "☕️")  // with its variation selector
        expectEqual(SessionIcon.normalize("👩🏽‍💻"), "👩🏽‍💻")  // a skin tone and joiners stay one icon
        expectEqual(SessionIcon.normalize("🇮🇳"), "🇮🇳")  // flags
        expectEqual(SessionIcon.normalize("1️⃣"), "1️⃣")  // a digit drawn as emoji
        expectEqual(SessionIcon.normalize("abc 1 # ©"), nil)  // plain letters, digits and symbols aren't icons
        expectEqual(SessionIcon.normalize(""), nil)
        expect(SessionIcon.suggestions.allSatisfy { SessionIcon.normalize($0) == $0 }, "every suggestion is a valid icon")
        expectEqual(Set(SessionIcon.suggestions).count, SessionIcon.suggestions.count)  // no repeats
    }
    test("the icon goes before the name") {
        expectEqual(SessionIcon.titled("api", icon: "🚀"), "🚀 api")
        expectEqual(SessionIcon.titled("api", icon: nil), "api")
        expectEqual(SessionIcon.titled("api", icon: ""), "api")
        let s = session("a", status: .waiting, cwd: "/p/app", title: "Fix", waitingFor: "question")
        expectEqual(NotificationText(for: s, icon: "🐛").title, "🐛 Fix")  // banners show it too
        expectEqual(NotificationText(for: s).title, "Fix")
    }
}
