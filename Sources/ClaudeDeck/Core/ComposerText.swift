import AppKit

/// What a session's message box says when it's empty.
enum ComposerText {
    /// Short enough for one line in the narrowest message box (about 300pt: the window's minimum
    /// width less the widest sidebar, the box's buttons and padding). A longer one wrapped there,
    /// so the box grew while Claude worked and the conversation above it got shorter.
    static func placeholder(_ status: SessionStatus) -> String {
        switch status {
        case .busy: "Queued until this step finishes"
        case .waiting: "Answer the prompt above first…"
        default: "Message Claude…"
        }
    }

    /// How wide a placeholder is in the message box's font.
    static func width(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
    }
}
