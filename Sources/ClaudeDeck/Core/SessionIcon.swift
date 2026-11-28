import Foundation

/// An emoji you give a session so you can spot it at a glance: in the sidebar, the session's
/// title, the dock, the menu bar, ⌘K and notifications. Deck keeps it; Claude Code never sees it.
enum SessionIcon {
    /// Offered in the picker; any other emoji can be typed or picked from Emoji & Symbols.
    static let suggestions = ["🚀", "🐛", "🧪", "🔧", "🎨", "📝", "🔍", "📦",
                              "🛡️", "📊", "🌐", "🗄️", "🤖", "💬", "⚡️", "🔥",
                              "⭐️", "🍀", "🐙", "🦊", "🐝", "🌙", "☕️", "🧭"]

    /// The first emoji in `text`, or nil when there's none. Letters, digits and symbols such as
    /// # or © count only when drawn as emoji (1️⃣, ©️), so a typo can't become an icon.
    static func normalize(_ text: String) -> String? {
        text.first(where: isEmoji).map(String.init)
    }

    static func isEmoji(_ c: Character) -> Bool {
        guard let first = c.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && c.unicodeScalars.count > 1)
    }

    /// "🚀 name", or the name alone when there's no icon.
    static func titled(_ name: String, icon: String?) -> String {
        guard let icon, !icon.isEmpty else { return name }
        return "\(icon) \(name)"
    }
}
