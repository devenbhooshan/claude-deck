import AppKit
import PDFKit

/// Small pictures of files for the conversation: an image itself, a PDF's first page, a video's
/// opening frame with a play mark. Read once per version of the file (replies re-render often).
enum Thumbnails {
    /// A frame from a video. The app sets it (AVFoundation); without it videos get no thumbnail.
    nonisolated(unsafe) static var videoFrame: (URL) -> NSImage? = { _ in nil }

    nonisolated(unsafe) private static var cache: [String: (date: Date, image: NSImage)] = [:]

    /// The picture for `file`, or nil when there is none (missing, unreadable or not a picture).
    /// Anything that isn't a PDF or a video is read as an image, as a markdown image may be any file.
    static func image(for file: URL) -> NSImage? {
        // From the disk each time: a URL keeps the dates it has read, so it could miss a rewrite.
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return nil }
        if let hit = cache[file.path], hit.date == date { return hit.image }
        let image: NSImage?
        switch FileLinks.kind(of: file) {
        case .pdf: image = PDFDocument(url: file)?.page(at: 0)?.thumbnail(of: NSSize(width: 900, height: 900), for: .cropBox)
        case .video: image = videoFrame(file).map(withPlayMark)
        default: image = NSImage(contentsOf: file)
        }
        guard let image, image.size.width >= 1, image.size.height >= 1 else { return nil }
        cache[file.path] = (date, image)
        return image
    }

    /// A video's frame with a round play mark in the middle, so it reads as a video.
    static func withPlayMark(_ frame: NSImage) -> NSImage {
        NSImage(size: frame.size, flipped: false) { rect in
            frame.draw(in: rect)
            let d = min(max(min(rect.width, rect.height) * 0.22, 28), 96)
            let circle = NSRect(x: rect.midX - d / 2, y: rect.midY - d / 2, width: d, height: d)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(ovalIn: circle).fill()
            let t = NSBezierPath()
            t.move(to: NSPoint(x: circle.minX + d * 0.38, y: circle.minY + d * 0.28))
            t.line(to: NSPoint(x: circle.minX + d * 0.38, y: circle.maxY - d * 0.28))
            t.line(to: NSPoint(x: circle.maxX - d * 0.26, y: circle.midY))
            t.close()
            NSColor.white.setFill()
            t.fill()
            return true
        }
    }
}
